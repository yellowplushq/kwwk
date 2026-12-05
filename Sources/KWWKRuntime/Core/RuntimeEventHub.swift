import Foundation
import KWWKAgent
import NIOConcurrencyHelpers

/// Ordered event hub powering `RuntimeSession.events`, `RuntimeSession.subscribe(_:)`,
/// and `RuntimeSession.drainEvents()`.
///
/// Guarantees:
/// - All `subscribe(_:)` listeners execute in strict FIFO event order and are
///   awaited to completion before `emit(_:)` or `drainEvents()` returns.
/// - Every actively iterating `events` (`AsyncThrowingStream`) consumer is tracked
///   through its `next()` lifecycle: when the consumer advances past an event
///   (calling `next()` again or exiting/cancelling the loop), `drainEvents()`
///   observes completion deterministically with zero sleep/polling races.
/// - Sessions with zero active `events` consumers never block or deadlock.
public final class RuntimeEventHub: Sendable {
    private static let maxPreAttachBufferCount = 4096

    private struct FIFOQueue<Element: Sendable>: Sendable {
        private var storage: [Element] = []
        private var head = 0

        var isEmpty: Bool { head >= storage.count }
        var count: Int { storage.count - head }

        mutating func append(_ element: Element) {
            storage.append(element)
        }

        mutating func popFirst() -> Element? {
            guard head < storage.count else { return nil }
            let element = storage[head]
            head += 1
            if head >= 64 && head * 2 >= storage.count {
                storage.removeFirst(head)
                head = 0
            } else if head == storage.count {
                storage.removeAll(keepingCapacity: true)
                head = 0
            }
            return element
        }

        mutating func removeAll() {
            storage.removeAll()
            head = 0
        }
    }

    private struct StreamConsumer: Sendable {
        var buffer = FIFOQueue<SequencedEvent>()
        var startedIterating = false
        var lastDeliveredSeq: UInt64 = 0
        var lastCompletedSeq: UInt64 = 0
        var waitingNext: CheckedContinuation<RuntimeEvent?, Error>?
        var finished = false
    }

    private struct SequencedEvent: Sendable {
        let seq: UInt64
        let event: RuntimeEvent
    }

    private struct ListenerEntry: Sendable {
        let id: UUID
        let handler: RuntimeEventListener
    }

    private struct Waiter: Sendable {
        let id: UUID
        let targetSeq: UInt64
        let continuation: CheckedContinuation<Void, Never>
    }

    private struct State: Sendable {
        var nextSeq: UInt64 = 1
        var closed = false
        var closeError: (any Error)?

        var listeners: [ListenerEntry] = []
        var listenerQueue = FIFOQueue<SequencedEvent>()
        var listenerPumpRunning = false
        var lastListenerCompletedSeq: UInt64 = 0

        var hasEverCreatedStreamConsumer = false
        var preAttachBuffer: [SequencedEvent] = []
        var streamConsumers: [UUID: StreamConsumer] = [:]

        var listenerWaiters: [Waiter] = []
        var drainWaiters: [Waiter] = []
    }

    private final class ConsumerLifecycleToken: Sendable {
        private let onDeinit: @Sendable () -> Void

        init(onDeinit: @escaping @Sendable () -> Void) {
            self.onDeinit = onDeinit
        }

        deinit {
            onDeinit()
        }
    }

    private let state = NIOLockedValueBox(State())

    public init() {}

    deinit {
        finish()
    }

    /// Register a synchronous-await listener invoked in strict FIFO event order.
    @discardableResult
    public func subscribe(_ handler: @escaping RuntimeEventListener) -> Unsubscribe {
        let id = UUID()
        state.withLockedValue { state in
            guard !state.closed else { return }
            state.listeners.append(ListenerEntry(id: id, handler: handler))
        }
        return { [weak self] in
            self?.state.withLockedValue { state in
                state.listeners.removeAll { $0.id == id }
            }
        }
    }

    /// Create an `AsyncThrowingStream` consumer attached to this hub.
    ///
    /// The first stream created receives any buffered events emitted before
    /// attachment; additional streams multicast all subsequent events.
    public func makeStream() -> AsyncThrowingStream<RuntimeEvent, Error> {
        let consumerId = UUID()
        state.withLockedValue { state in
            var consumer = StreamConsumer()
            if !state.hasEverCreatedStreamConsumer {
                state.hasEverCreatedStreamConsumer = true
                for item in state.preAttachBuffer {
                    consumer.buffer.append(item)
                }
                state.preAttachBuffer.removeAll()
            }
            if state.closed {
                consumer.finished = true
            }
            state.streamConsumers[consumerId] = consumer
        }

        let token = ConsumerLifecycleToken { [weak self] in
            self?.detachStreamConsumer(consumerId)
        }
        return AsyncThrowingStream<RuntimeEvent, Error>(
            unfolding: { [weak self, token] in
                _ = token
                guard let self else { return nil }
                return try await self.nextEvent(for: consumerId)
            }
        )
    }

    /// Synchronously enqueue an event in strict order (safe to call from
    /// synchronous wire callbacks such as `ACPClient.setUpdateHandler`).
    @discardableResult
    public func enqueue(_ event: RuntimeEvent) -> UInt64 {
        let work = state.withLockedValue { state -> (
            seq: UInt64,
            shouldStartPump: Bool,
            resumedConsumers: [(CheckedContinuation<RuntimeEvent?, Error>, RuntimeEvent)],
            satisfiedListeners: [CheckedContinuation<Void, Never>],
            satisfiedDrains: [CheckedContinuation<Void, Never>]
        ) in
            guard !state.closed else {
                return (0, false, [], [], [])
            }

            let seq = state.nextSeq
            state.nextSeq &+= 1

            let sequenced = SequencedEvent(seq: seq, event: event)
            var shouldStartPump = false
            if !state.listeners.isEmpty || state.listenerPumpRunning {
                state.listenerQueue.append(sequenced)
                if !state.listenerPumpRunning {
                    state.listenerPumpRunning = true
                    shouldStartPump = true
                }
            } else {
                state.lastListenerCompletedSeq = seq
            }

            var resumedConsumers: [(CheckedContinuation<RuntimeEvent?, Error>, RuntimeEvent)] = []
            if !state.hasEverCreatedStreamConsumer {
                state.preAttachBuffer.append(sequenced)
                if state.preAttachBuffer.count > Self.maxPreAttachBufferCount {
                    state.preAttachBuffer.removeFirst(state.preAttachBuffer.count - Self.maxPreAttachBufferCount)
                }
            } else {
                for id in state.streamConsumers.keys {
                    guard var consumer = state.streamConsumers[id], !consumer.finished else { continue }
                    if let waiting = consumer.waitingNext {
                        consumer.waitingNext = nil
                        consumer.lastDeliveredSeq = seq
                        state.streamConsumers[id] = consumer
                        resumedConsumers.append((waiting, event))
                    } else {
                        consumer.buffer.append(sequenced)
                        state.streamConsumers[id] = consumer
                    }
                }
            }

            let satisfiedListeners = Self.popSatisfiedListenerWaitersLocked(&state)
            let satisfiedDrains = Self.popSatisfiedDrainWaitersLocked(&state)
            return (seq, shouldStartPump, resumedConsumers, satisfiedListeners, satisfiedDrains)
        }

        for (cont, ev) in work.resumedConsumers {
            cont.resume(returning: ev)
        }
        for cont in work.satisfiedListeners {
            cont.resume()
        }
        for cont in work.satisfiedDrains {
            cont.resume()
        }
        if work.shouldStartPump {
            Task { [weak self] in
                await self?.runListenerPump()
            }
        }
        return work.seq
    }

    /// Enqueue `event` and wait until all registered `subscribe` listeners have
    /// processed it in strict FIFO order.
    public func emit(_ event: RuntimeEvent) async {
        let seq = enqueue(event)
        guard seq > 0 else { return }
        await waitForListeners(through: seq)
    }

    /// Wait until all events emitted so far have been processed by every
    /// registered `subscribe` listener and every actively iterating `events`
    /// stream consumer.
    public func drainEvents() async {
        let targetSeq = state.withLockedValue { state -> UInt64 in
            guard !state.closed, state.nextSeq > 1 else { return 0 }
            return state.nextSeq &- 1
        }
        guard targetSeq > 0 else { return }

        let waiterId = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = state.withLockedValue { state -> Bool in
                    if Task.isCancelled || Self.isDrainedLocked(state, targetSeq: targetSeq) {
                        return true
                    }
                    state.drainWaiters.append(Waiter(
                        id: waiterId,
                        targetSeq: targetSeq,
                        continuation: continuation
                    ))
                    return false
                }
                if resumeNow {
                    continuation.resume()
                }
            }
        } onCancel: {
            let cancelled = state.withLockedValue { state -> CheckedContinuation<Void, Never>? in
                guard let idx = state.drainWaiters.firstIndex(where: { $0.id == waiterId }) else {
                    return nil
                }
                return state.drainWaiters.remove(at: idx).continuation
            }
            cancelled?.resume()
        }
    }

    /// Close the hub, completing all `events` streams and releasing any waiters.
    public func finish(throwing error: Error? = nil) {
        let work = state.withLockedValue { state -> (
            waitingConsumers: [CheckedContinuation<RuntimeEvent?, Error>],
            closeError: Error?,
            listenerWaiters: [CheckedContinuation<Void, Never>],
            drainWaiters: [CheckedContinuation<Void, Never>]
        ) in
            if state.closed {
                return ([], nil, [], [])
            }
            state.closed = true
            state.closeError = error

            var waitingConsumers: [CheckedContinuation<RuntimeEvent?, Error>] = []
            for id in Array(state.streamConsumers.keys) {
                guard var consumer = state.streamConsumers[id] else { continue }
                consumer.finished = true
                if let waiting = consumer.waitingNext {
                    consumer.waitingNext = nil
                    waitingConsumers.append(waiting)
                    state.streamConsumers.removeValue(forKey: id)
                } else {
                    state.streamConsumers[id] = consumer
                }
            }

            let listenerWaiters = state.listenerWaiters.map(\.continuation)
            state.listenerWaiters.removeAll()
            let drainWaiters = state.drainWaiters.map(\.continuation)
            state.drainWaiters.removeAll()
            return (waitingConsumers, error, listenerWaiters, drainWaiters)
        }

        for cont in work.waitingConsumers {
            if let error = work.closeError {
                cont.resume(throwing: error)
            } else {
                cont.resume(returning: nil)
            }
        }
        for cont in work.listenerWaiters {
            cont.resume()
        }
        for cont in work.drainWaiters {
            cont.resume()
        }
    }

    // MARK: - Internal delivery loops

    private func waitForListeners(through targetSeq: UInt64) async {
        let waiterId = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = state.withLockedValue { state -> Bool in
                    if Task.isCancelled
                        || state.closed
                        || state.lastListenerCompletedSeq >= targetSeq
                        || (!state.listenerPumpRunning && state.listenerQueue.isEmpty) {
                        return true
                    }
                    state.listenerWaiters.append(Waiter(
                        id: waiterId,
                        targetSeq: targetSeq,
                        continuation: continuation
                    ))
                    return false
                }
                if resumeNow {
                    continuation.resume()
                }
            }
        } onCancel: {
            let cancelled = state.withLockedValue { state -> CheckedContinuation<Void, Never>? in
                guard let idx = state.listenerWaiters.firstIndex(where: { $0.id == waiterId }) else {
                    return nil
                }
                return state.listenerWaiters.remove(at: idx).continuation
            }
            cancelled?.resume()
        }
    }

    private func runListenerPump() async {
        while true {
            let next = state.withLockedValue { state -> (
                item: SequencedEvent?,
                handlers: [RuntimeEventListener],
                satisfiedListeners: [CheckedContinuation<Void, Never>],
                satisfiedDrains: [CheckedContinuation<Void, Never>]
            ) in
                guard let item = state.listenerQueue.popFirst() else {
                    state.listenerPumpRunning = false
                    if state.nextSeq > 1 {
                        state.lastListenerCompletedSeq = max(state.lastListenerCompletedSeq, state.nextSeq &- 1)
                    }
                    let satisfiedListeners = Self.popSatisfiedListenerWaitersLocked(&state)
                    let satisfiedDrains = Self.popSatisfiedDrainWaitersLocked(&state)
                    return (nil, [], satisfiedListeners, satisfiedDrains)
                }
                let handlers = state.listeners.map(\.handler)
                return (item, handlers, [], [])
            }

            guard let item = next.item else {
                for cont in next.satisfiedListeners { cont.resume() }
                for cont in next.satisfiedDrains { cont.resume() }
                return
            }

            for handler in next.handlers {
                await handler(item.event)
            }

            let waiters = state.withLockedValue { state -> (
                [CheckedContinuation<Void, Never>],
                [CheckedContinuation<Void, Never>]
            ) in
                state.lastListenerCompletedSeq = max(state.lastListenerCompletedSeq, item.seq)
                let satisfiedListeners = Self.popSatisfiedListenerWaitersLocked(&state)
                let satisfiedDrains = Self.popSatisfiedDrainWaitersLocked(&state)
                return (satisfiedListeners, satisfiedDrains)
            }
            for cont in waiters.0 { cont.resume() }
            for cont in waiters.1 { cont.resume() }
        }
    }

    private func nextEvent(for consumerId: UUID) async throws -> RuntimeEvent? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RuntimeEvent?, Error>) in
                enum Decision {
                    case yield(RuntimeEvent)
                    case finish(Error?)
                    case parked
                }

                let (decision, satisfiedDrains) = state.withLockedValue { state -> (Decision, [CheckedContinuation<Void, Never>]) in
                    guard var consumer = state.streamConsumers[consumerId] else {
                        return (.finish(nil), Self.popSatisfiedDrainWaitersLocked(&state))
                    }

                    consumer.startedIterating = true
                    consumer.lastCompletedSeq = max(consumer.lastCompletedSeq, consumer.lastDeliveredSeq)

                    if Task.isCancelled {
                        state.streamConsumers.removeValue(forKey: consumerId)
                        return (.finish(nil), Self.popSatisfiedDrainWaitersLocked(&state))
                    }

                    if let nextItem = consumer.buffer.popFirst() {
                        consumer.lastDeliveredSeq = nextItem.seq
                        state.streamConsumers[consumerId] = consumer
                        return (.yield(nextItem.event), Self.popSatisfiedDrainWaitersLocked(&state))
                    }

                    if consumer.finished || state.closed {
                        state.streamConsumers.removeValue(forKey: consumerId)
                        return (.finish(state.closeError), Self.popSatisfiedDrainWaitersLocked(&state))
                    }

                    consumer.waitingNext = continuation
                    state.streamConsumers[consumerId] = consumer
                    return (.parked, Self.popSatisfiedDrainWaitersLocked(&state))
                }

                for cont in satisfiedDrains {
                    cont.resume()
                }

                switch decision {
                case .yield(let event):
                    continuation.resume(returning: event)
                case .finish(let error):
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: nil)
                    }
                case .parked:
                    break
                }
            }
        } onCancel: {
            detachStreamConsumer(consumerId)
        }
    }

    private func detachStreamConsumer(_ consumerId: UUID) {
        let (waiting, satisfiedDrains) = state.withLockedValue { state -> (
            CheckedContinuation<RuntimeEvent?, Error>?,
            [CheckedContinuation<Void, Never>]
        ) in
            let removed = state.streamConsumers.removeValue(forKey: consumerId)
            return (removed?.waitingNext, Self.popSatisfiedDrainWaitersLocked(&state))
        }
        waiting?.resume(returning: nil)
        for cont in satisfiedDrains {
            cont.resume()
        }
    }

    private static func isDrainedLocked(_ state: State, targetSeq: UInt64) -> Bool {
        if state.closed { return true }
        let listenersDone = state.lastListenerCompletedSeq >= targetSeq
            || (!state.listenerPumpRunning && state.listenerQueue.isEmpty)
        guard listenersDone else { return false }
        for consumer in state.streamConsumers.values where consumer.startedIterating {
            if consumer.lastCompletedSeq < targetSeq {
                return false
            }
        }
        return true
    }

    private static func popSatisfiedListenerWaitersLocked(_ state: inout State) -> [CheckedContinuation<Void, Never>] {
        guard !state.listenerWaiters.isEmpty else { return [] }
        var ready: [CheckedContinuation<Void, Never>] = []
        var remaining: [Waiter] = []
        remaining.reserveCapacity(state.listenerWaiters.count)
        for waiter in state.listenerWaiters {
            if state.closed
                || state.lastListenerCompletedSeq >= waiter.targetSeq
                || (!state.listenerPumpRunning && state.listenerQueue.isEmpty) {
                ready.append(waiter.continuation)
            } else {
                remaining.append(waiter)
            }
        }
        state.listenerWaiters = remaining
        return ready
    }

    private static func popSatisfiedDrainWaitersLocked(_ state: inout State) -> [CheckedContinuation<Void, Never>] {
        guard !state.drainWaiters.isEmpty else { return [] }
        var ready: [CheckedContinuation<Void, Never>] = []
        var remaining: [Waiter] = []
        remaining.reserveCapacity(state.drainWaiters.count)
        for waiter in state.drainWaiters {
            if isDrainedLocked(state, targetSeq: waiter.targetSeq) {
                ready.append(waiter.continuation)
            } else {
                remaining.append(waiter)
            }
        }
        state.drainWaiters = remaining
        return ready
    }
}
