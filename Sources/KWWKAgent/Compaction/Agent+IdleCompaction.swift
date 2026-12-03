import Foundation
import KWWKAI
import NIOConcurrencyHelpers

extension Agent {
    /// Restart the idle countdown. The agent calls this itself whenever it
    /// becomes idle; hosts call it for activity the agent cannot see (typing,
    /// navigating a dialog) so a session in active use is never compacted
    /// under the user. Cheap enough to call per keystroke. No-op while
    /// `idleCompact` is nil.
    public func noteIdleActivity() {
        guard let options = idleCompact, options.delay.isFinite else { return }
        idleCompactionTimer.arm(after: max(0, options.delay)) { [weak self] in
            await self?.runScheduledIdleCompaction()
        }
    }

    /// Timer entry point. Ending the compaction's own maintenance window
    /// re-arms the countdown, so a failed summary would otherwise be retried
    /// (and billed) every `delay` for as long as the session sits untouched.
    /// One attempt per transcript revision is enough.
    private func runScheduledIdleCompaction() async {
        let revision = state.snapshotModelContext().revision
        guard idleCompactionTimer.lastAttemptedRevision != revision else { return }
        guard await compactIfIdle() != nil else { return }
        idleCompactionTimer.lastAttemptedRevision = state.snapshotModelContext().revision
    }

    /// Run one idle compaction now if every idle condition holds, without
    /// waiting for the delay. Returns nil when skipped — idle compaction is
    /// off, the context is below the threshold, work is queued or running, or
    /// the host vetoed it — and the compaction outcome otherwise.
    @discardableResult
    public func compactIfIdle() async -> AgentContextCompactionOutcome? {
        guard let options = idleCompact,
              !state.isStreaming,
              !hasQueuedMessages(),
              isAboveIdleThreshold(options) else { return nil }

        let autoCompact = autoCompact
        let backgroundManager = autoCompact?.backgroundManager

        // Evaluate the shared breaker BEFORE awaiting background tasks, veto
        // hooks, or acquiring `withMaintenance`. Entering `withMaintenance`
        // unconditionally calls `noteIdleActivity()` on exit, which would
        // re-arm the idle timer into a loop whenever a breaker is tripped.
        let preSnapshot = state.snapshotModelContext()
        let preSummaryModel = compactionModel ?? preSnapshot.model
        let preConfig = autoCompact?.config ?? .init()
        let preTargetTokens = sharedBreakerTargetTokens(
            model: preSnapshot.model,
            autoCompact: autoCompact
        )
        let preEvaluation = evaluateAutoCompactionBreaker(
            summaryModelKey: Self.summaryModelKey(for: preSummaryModel),
            modelRevision: preSnapshot.modelRevision,
            thinkingRevision: preSnapshot.thinkingRevision,
            prefixSignature: {
                Self.compactedPrefixSignature(
                    context: preSnapshot.context,
                    reservedMessages: [],
                    model: preSnapshot.model,
                    config: preConfig,
                    targetTokens: preTargetTokens
                )
            },
            isBlockingPreflight: false,
            forced: false,
            clearOnPrefixMismatch: false
        )
        switch preEvaluation.decision {
        case .allow:
            break
        case .skip, .failPreflight:
            return nil
        }

        // Waiting on a background task is not idle: its completion is about to
        // continue this conversation and should find the context it left.
        if let backgroundManager, let sessionId, !sessionId.isEmpty,
           !(await backgroundManager.activeTaskIds(sessionId: sessionId)).isEmpty {
            return nil
        }
        if let canCompact = options.canCompact, !(await canCompact()) { return nil }

        let outcome: AgentContextCompactionOutcome?
        do {
            outcome = try await withMaintenance { [self] cancellation -> AgentContextCompactionOutcome? in
                // The awaits above may have let a run append or a prompt queue.
                guard !hasQueuedMessages(), isAboveIdleThreshold(options) else {
                    return nil as AgentContextCompactionOutcome?
                }
                let snapshot = state.snapshotModelContext()
                let summaryModel = compactionModel ?? snapshot.model
                let config = autoCompact?.config ?? .init()
                let summaryModelKey = Self.summaryModelKey(for: summaryModel)
                let breakerTargetTokens = sharedBreakerTargetTokens(
                    model: snapshot.model,
                    autoCompact: autoCompact
                )
                var cachedPrefixSignature: String??
                let computePrefixSignature: () -> String? = {
                    if let cached = cachedPrefixSignature { return cached }
                    let computed = Self.compactedPrefixSignature(
                        context: snapshot.context,
                        reservedMessages: [],
                        model: snapshot.model,
                        config: config,
                        targetTokens: breakerTargetTokens
                    )
                    cachedPrefixSignature = computed
                    return computed
                }

                let evaluation = evaluateAutoCompactionBreaker(
                    summaryModelKey: summaryModelKey,
                    modelRevision: snapshot.modelRevision,
                    thinkingRevision: snapshot.thinkingRevision,
                    prefixSignature: computePrefixSignature,
                    isBlockingPreflight: false,
                    forced: false,
                    clearOnPrefixMismatch: false
                )
                switch evaluation.decision {
                case .allow:
                    break
                case .skip, .failPreflight:
                    return nil as AgentContextCompactionOutcome?
                }

                await emitIdleCompaction(.compactStart(
                    messagesCount: snapshot.context.messages.count,
                    usage: AgentContextCompactor.currentUsage(
                        context: snapshot.context,
                        model: snapshot.model
                    )
                ), cancellation: cancellation)
                let attempt = await AgentContextCompactor.compactAgentContextDetailed(
                    agent: self,
                    context: snapshot.context,
                    model: snapshot.model,
                    summaryModel: summaryModel,
                    expectedContextRevision: snapshot.revision,
                    backgroundManager: backgroundManager,
                    sessionId: sessionId,
                    config: config,
                    cancellation: cancellation
                )
                let outcome = attempt.outcome
                if case .failed(let reason) = outcome,
                   !cancellation.isCancelled,
                   !Task.isCancelled,
                   reason != AgentContextCompactionError.cancelled.localizedDescription,
                   reason != AgentContextCompactionError.contextChanged.localizedDescription,
                   attempt.failure?.category != .cancelled {
                    recordAutoCompactionFailure(
                        failure: attempt.failure,
                        summaryModelKey: summaryModelKey,
                        modelRevision: snapshot.modelRevision,
                        thinkingRevision: snapshot.thinkingRevision,
                        prefixSignature: computePrefixSignature,
                        outcome: outcome,
                        expectedGeneration: evaluation.generation
                    )
                }
                // Listeners persist and render the replacement here, still
                // under maintenance ownership, before any queued turn appends.
                await emitIdleCompaction(.compactEnd(outcome: outcome), cancellation: cancellation)
                if case .compacted = outcome,
                   let coordinator = routeCoordinator,
                   let sid = sessionId, !sid.isEmpty {
                    await coordinator.notifyCompaction(sessionId: sid)
                }
                return outcome
            }
        } catch {
            // A run or another maintenance owner won the race; not idle.
            return nil
        }
        // Prompts steered in while maintenance was held have no idle waiter.
        resumeQueuedWork()
        return outcome
    }

    private func isAboveIdleThreshold(_ options: AgentIdleCompactOptions) -> Bool {
        let snapshot = state.snapshotModelContext()
        guard snapshot.context.messages.count >= agentCompactMinMessages else { return false }
        return options.threshold.isReached(by: AgentContextCompactor.currentUsage(
            context: snapshot.context,
            model: snapshot.model
        ))
    }
}

/// One re-armable deadline. `arm` only moves the deadline while a timer task
/// is already sleeping, so per-keystroke activity costs a lock, not a Task.
/// The action runs at most once per arm, after the deadline has passed with
/// no further `arm` or `cancel`.
final class IdleCompactionTimer: Sendable {
    private struct State {
        var deadline: TimeInterval?
        var action: (@Sendable () async -> Void)?
        var task: Task<Void, Never>?
        var generation: UInt64 = 0
        var lastAttemptedRevision: UInt64?
    }

    private let state = NIOLockedValueBox(State())

    /// Transcript revision left behind by the last scheduled attempt.
    var lastAttemptedRevision: UInt64? {
        get { state.withLockedValue { $0.lastAttemptedRevision } }
        set { state.withLockedValue { $0.lastAttemptedRevision = newValue } }
    }

    func arm(after delay: TimeInterval, action: @escaping @Sendable () async -> Void) {
        state.withLockedValue { state in
            state.deadline = ProcessInfo.processInfo.systemUptime + delay
            state.action = action
            guard state.task == nil else { return }
            state.generation &+= 1
            let generation = state.generation
            state.task = Task { [weak self] in await self?.run(generation) }
        }
    }

    func cancel() {
        state.withLockedValue { state in
            state.deadline = nil
            state.action = nil
            state.generation &+= 1
            state.task?.cancel()
            state.task = nil
        }
    }

    var isArmed: Bool { state.withLockedValue { $0.deadline != nil } }

    private enum Step {
        case stop
        case sleep(TimeInterval)
        case fire(@Sendable () async -> Void)
    }

    private func run(_ generation: UInt64) async {
        while true {
            let step: Step = state.withLockedValue { state in
                guard state.generation == generation,
                      let deadline = state.deadline,
                      let action = state.action
                else { return .stop }
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining > 0 { return .sleep(remaining) }
                // Release the slot before firing so activity during the
                // (long) action arms a fresh countdown instead of being lost.
                state.deadline = nil
                state.action = nil
                state.task = nil
                return .fire(action)
            }
            switch step {
            case .stop:
                return
            case .sleep(let seconds):
                do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) } catch { return }
            case .fire(let action):
                await action()
                return
            }
        }
    }
}
