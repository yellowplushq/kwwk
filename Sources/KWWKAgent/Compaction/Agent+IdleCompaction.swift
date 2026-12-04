import Foundation
import KWWKAI
import NIOConcurrencyHelpers

enum BackgroundCompactionTrigger: Sendable, Equatable {
    case postRun
    case idlePreExpiry
    case idleColdCache
    case idleAfterDelay
    case explicitIdle
}

extension Agent {
    /// Restart or update the background compaction schedule. The agent calls
    /// this itself whenever it becomes idle; hosts call it for activity the
    /// agent cannot see (typing, navigating a dialog) so a session in active
    /// use is not compacted under the user. Cheap enough to call per
    /// keystroke. No-op while neither `postRun` nor `idle` triggers are active.
    public func noteIdleActivity() {
        // O(1) fast path when background triggers are off, the agent is busy /
        // retired / holding queued work, or this revision was already attempted.
        guard isAvailableForBackgroundCompaction,
              !hasQueuedMessages(),
              let options = compaction,
              options.postRun != nil || options.idle != nil else { return }

        guard idleCompactionTimer.lastAttemptedRevision != state.contextRevision else {
            return
        }

        // Fast path for pure `.afterIdle(delay)` with no `postRun`: avoid
        // scanning transcript tokens per keystroke; threshold is checked when
        // the deadline fires.
        if options.postRun == nil, case .afterIdle(let delay)? = options.idle {
            guard delay.isFinite else { return }
            idleCompactionTimer.arm(after: max(0, delay)) { [weak self] in
                await self?.runScheduledBackgroundCompaction(trigger: .idleAfterDelay)
            }
            return
        }

        let snapshot = state.snapshotModelContext()
        guard idleCompactionTimer.lastAttemptedRevision != snapshot.revision else {
            return
        }
        guard let scheduled = nextBackgroundSchedule(options: options, snapshot: snapshot) else {
            return
        }
        let trigger = scheduled.trigger
        idleCompactionTimer.arm(after: scheduled.delay) { [weak self] in
            await self?.runScheduledBackgroundCompaction(trigger: trigger)
        }
    }

    /// Run one background idle compaction now if every idle condition holds,
    /// without waiting for the delay. Returns `nil` when skipped — idle
    /// compaction is off, the context is below `opportunisticThreshold`, work
    /// is queued or running, background tasks are active, or `canCompact`
    /// vetoed it — and the compaction outcome otherwise.
    @discardableResult
    public func compactIfIdle() async -> AgentContextCompactionOutcome? {
        await performBackgroundCompaction(trigger: .explicitIdle)
    }

    // MARK: - Cache Warmth & Native Policy Helpers

    static func lastAssistantDate(in messages: [Message]) -> Date? {
        guard case .assistant(let last)? = messages.last(where: {
            if case .assistant = $0 { return true }
            return false
        }) else {
            return nil
        }
        return Date(timeIntervalSince1970: Double(last.timestamp) / 1_000)
    }

    /// True only when a prompt-cache TTL exists, at least one assistant reply
    /// established a cached prefix, and the cache has not yet passed `ttl`.
    func isPromptCacheWarm(
        in context: AgentContext,
        model: Model,
        policy: AgentPromptCachePolicy
    ) -> Bool {
        guard let ttl = policy.resolvedTTLSeconds(for: model),
              let lastAt = Self.lastAssistantDate(in: context.messages) else {
            return false
        }
        return wallClock().timeIntervalSince(lastAt) <= ttl
    }

    /// True when a prompt-cache TTL exists and elapsed time since the last
    /// assistant reply exceeds `ttl + expiryMargin`.
    func isPromptCacheCold(
        in context: AgentContext,
        model: Model,
        policy: AgentPromptCachePolicy
    ) -> Bool {
        guard let coldThreshold = policy.coldThresholdSeconds(for: model),
              let lastAt = Self.lastAssistantDate(in: context.messages) else {
            return false
        }
        return wallClock().timeIntervalSince(lastAt) > coldThreshold
    }

    func resolvedCompactionConfig(
        _ base: AgentContextCompactionConfig,
        nativePolicy: AgentNativeCompactionPolicy,
        cacheIsWarm: Bool
    ) -> AgentContextCompactionConfig {
        var config = base
        switch nativePolicy {
        case .always:
            break
        case .never:
            config.useNativeCompaction = false
        case .warmCacheOnly:
            if !cacheIsWarm {
                config.useNativeCompaction = false
            }
        }
        return config
    }

    // MARK: - Private Scheduling & Execution

    private struct ScheduledBackgroundWork {
        let trigger: BackgroundCompactionTrigger
        let delay: TimeInterval
    }

    private func nextBackgroundSchedule(
        options: AgentCompactionOptions,
        snapshot: (revision: UInt64, modelRevision: UInt64, thinkingRevision: UInt64, context: AgentContext, model: Model)
    ) -> ScheduledBackgroundWork? {
        let minMessages = max(1, options.config.minMessages)
        guard snapshot.context.messages.count >= minMessages else {
            return nil
        }

        let usage = AgentContextCompactor.currentUsage(
            context: snapshot.context,
            model: snapshot.model
        )

        // Priority 1: post-run compaction when the transcript already crossed
        // the hard threshold (so the next turn would be forced to compact anyway).
        if let postRun = options.postRun,
           postRun.debounce.isFinite,
           options.isHardThresholdReached(by: usage) {
            return ScheduledBackgroundWork(
                trigger: .postRun,
                delay: max(0, postRun.debounce)
            )
        }

        // Priority 2: idle compaction once opportunisticThreshold is reached.
        guard let idle = options.idle,
              options.isOpportunisticThresholdReached(by: usage) else {
            return nil
        }

        switch idle {
        case .afterIdle(let delay):
            guard delay.isFinite else { return nil }
            return ScheduledBackgroundWork(
                trigger: .idleAfterDelay,
                delay: max(0, delay)
            )
        case .beforeCacheExpiry(let leadTime, let maxDelay):
            if let ttl = options.promptCache.resolvedTTLSeconds(for: snapshot.model),
               let lastAssistantAt = Self.lastAssistantDate(in: snapshot.context.messages) {
                let now = wallClock()
                let cacheExpiresAt = lastAssistantAt.addingTimeInterval(ttl)
                let coldAt = cacheExpiresAt.addingTimeInterval(max(0, options.promptCache.expiryMargin))
                if now >= coldAt {
                    return ScheduledBackgroundWork(trigger: .idleColdCache, delay: 0)
                }
                let safeLead = leadTime.isFinite ? max(0, leadTime) : 0
                let targetComputeAt = cacheExpiresAt.addingTimeInterval(-safeLead)
                let untilPreExpiry = max(0, targetComputeAt.timeIntervalSince(now))
                let delay: TimeInterval
                if let maxDelay, maxDelay.isFinite {
                    delay = min(untilPreExpiry, max(0, maxDelay))
                } else {
                    delay = untilPreExpiry
                }
                return ScheduledBackgroundWork(trigger: .idlePreExpiry, delay: delay)
            }
            if let maxDelay, maxDelay.isFinite {
                return ScheduledBackgroundWork(trigger: .idleAfterDelay, delay: max(0, maxDelay))
            }
            return nil
        }
    }

    private func runScheduledBackgroundCompaction(trigger: BackgroundCompactionTrigger) async {
        guard idleCompactionTimer.lastAttemptedRevision != state.contextRevision else { return }
        _ = await performBackgroundCompaction(trigger: trigger)
    }

    @discardableResult
    private func performBackgroundCompaction(
        trigger: BackgroundCompactionTrigger
    ) async -> AgentContextCompactionOutcome? {
        let isPostRun = (trigger == .postRun)
        guard isAvailableForBackgroundCompaction,
              !hasQueuedMessages(),
              let options = compaction,
              (isPostRun ? options.postRun != nil : options.idle != nil) else {
            return nil
        }

        let preSnapshot = state.snapshotModelContext()
        guard meetsBackgroundThreshold(options: options, isPostRun: isPostRun, snapshot: preSnapshot) else {
            return nil
        }

        // Evaluate the shared breaker BEFORE awaiting background tasks, veto
        // hooks, or acquiring `withMaintenance`. Entering `withMaintenance`
        // calls `noteIdleActivity()` on exit, which would otherwise loop while
        // the breaker is tripped.
        let preCacheIsWarm = isPromptCacheWarm(
            in: preSnapshot.context,
            model: preSnapshot.model,
            policy: options.promptCache
        )
        let preConfig = resolvedCompactionConfig(
            options.config,
            nativePolicy: options.nativePolicy,
            cacheIsWarm: preCacheIsWarm
        )
        let preSummaryModel = options.summaryModel ?? preSnapshot.model
        let preTargetTokens = sharedBreakerTargetTokens(model: preSnapshot.model, compaction: options)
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
        if let backgroundManager = options.backgroundManager,
           let sessionId, !sessionId.isEmpty,
           !(await backgroundManager.activeTaskIds(sessionId: sessionId)).isEmpty {
            return nil
        }

        // Unified host veto for both idle and postRun background compaction.
        if let canCompact = options.canCompact, !(await canCompact()) {
            return nil
        }

        // Re-check availability after the awaits above before acquiring maintenance.
        guard isAvailableForBackgroundCompaction, !hasQueuedMessages() else {
            return nil
        }

        let outcome: AgentContextCompactionOutcome?
        do {
            outcome = try await withMaintenance { [self] cancellation -> AgentContextCompactionOutcome? in
                guard !hasQueuedMessages(),
                      let liveOptions = compaction,
                      (isPostRun ? liveOptions.postRun != nil : liveOptions.idle != nil) else {
                    return nil as AgentContextCompactionOutcome?
                }

                let snapshot = state.snapshotModelContext()
                guard meetsBackgroundThreshold(options: liveOptions, isPostRun: isPostRun, snapshot: snapshot) else {
                    return nil as AgentContextCompactionOutcome?
                }

                let cacheIsWarm = isPromptCacheWarm(
                    in: snapshot.context,
                    model: snapshot.model,
                    policy: liveOptions.promptCache
                )
                let effectiveConfig = resolvedCompactionConfig(
                    liveOptions.config,
                    nativePolicy: liveOptions.nativePolicy,
                    cacheIsWarm: cacheIsWarm
                )
                let summaryModel = liveOptions.summaryModel ?? snapshot.model
                let summaryModelKey = Self.summaryModelKey(for: summaryModel)
                let breakerTargetTokens = sharedBreakerTargetTokens(
                    model: snapshot.model,
                    compaction: liveOptions
                )
                var cachedPrefixSignature: String??
                let computePrefixSignature: () -> String? = {
                    if let cached = cachedPrefixSignature { return cached }
                    let computed = Self.compactedPrefixSignature(
                        context: snapshot.context,
                        reservedMessages: [],
                        model: snapshot.model,
                        config: effectiveConfig,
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

                let usage = AgentContextCompactor.currentUsage(
                    context: snapshot.context,
                    model: snapshot.model
                )
                await emitIdleCompaction(.compactStart(
                    messagesCount: snapshot.context.messages.count,
                    usage: usage
                ), cancellation: cancellation)

                let attempt = await AgentContextCompactor.compactAgentContextDetailed(
                    agent: self,
                    context: snapshot.context,
                    model: snapshot.model,
                    summaryModel: summaryModel,
                    expectedContextRevision: snapshot.revision,
                    backgroundManager: liveOptions.backgroundManager,
                    sessionId: sessionId,
                    config: effectiveConfig,
                    targetTokens: breakerTargetTokens,
                    respectMinimumMessages: true,
                    cancellation: cancellation
                )
                let outcome = attempt.outcome
                if case .failed(let reason) = outcome,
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

                // Record the resulting revision BEFORE leaving maintenance so
                // `finishMaintenance() -> noteIdleActivity()` never loops on a
                // compacted or failed revision.
                if !cancellation.isCancelled {
                    idleCompactionTimer.lastAttemptedRevision = state.contextRevision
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
            // A run, retirement, or another maintenance owner won the race.
            return nil
        }

        // Prompts steered in while maintenance was held have no idle waiter.
        resumeQueuedWork()
        return outcome
    }

    private func meetsBackgroundThreshold(
        options: AgentCompactionOptions,
        isPostRun: Bool,
        snapshot: (revision: UInt64, modelRevision: UInt64, thinkingRevision: UInt64, context: AgentContext, model: Model)
    ) -> Bool {
        let minMessages = max(1, options.config.minMessages)
        guard snapshot.context.messages.count >= minMessages else { return false }
        let usage = AgentContextCompactor.currentUsage(
            context: snapshot.context,
            model: snapshot.model
        )
        return isPostRun
            ? options.isHardThresholdReached(by: usage)
            : options.isOpportunisticThresholdReached(by: usage)
    }
}

/// One re-armable deadline. `arm` only moves the deadline while a timer task
/// is already sleeping on an earlier-or-equal deadline, so per-keystroke
/// activity that pushes the deadline back costs a lock, not a Task. When a
/// caller re-arms with a *shorter* deadline, the sleeping task is replaced so
/// the shorter deadline wakes on time.
final class IdleCompactionTimer: Sendable {
    /// Upper bound for a single sleep interval (365 days), preventing `UInt64`
    /// nanosecond conversion overflow on huge finite `TimeInterval` values.
    private static let maxSleepSeconds: TimeInterval = 365 * 86_400

    private struct State {
        var deadline: TimeInterval?
        var sleepingUntil: TimeInterval?
        var action: (@Sendable () async -> Void)?
        var task: Task<Void, Never>?
        var generation: UInt64 = 0
        var lastAttemptedRevision: UInt64?
    }

    private let state = NIOLockedValueBox(State())
    private let clock: @Sendable () -> TimeInterval

    init(clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
    }

    /// Transcript revision left behind by the last background compaction attempt.
    var lastAttemptedRevision: UInt64? {
        get { state.withLockedValue { $0.lastAttemptedRevision } }
        set { state.withLockedValue { $0.lastAttemptedRevision = newValue } }
    }

    func arm(after delay: TimeInterval, action: @escaping @Sendable () async -> Void) {
        let safeDelay = delay.isFinite ? min(max(0, delay), Self.maxSleepSeconds) : Self.maxSleepSeconds
        let newDeadline = clock() + safeDelay
        state.withLockedValue { state in
            state.deadline = newDeadline
            state.action = action
            // If a task is sleeping past `newDeadline`, cancel and respawn it
            // so shorter deadlines (e.g. postRun 3s replacing a 255s idle wait)
            // wake promptly.
            if let existingTask = state.task {
                if let wakeAt = state.sleepingUntil, newDeadline < wakeAt {
                    existingTask.cancel()
                    state.task = nil
                    state.sleepingUntil = nil
                } else {
                    return
                }
            }
            state.generation &+= 1
            let generation = state.generation
            state.task = Task { [weak self] in await self?.run(generation) }
        }
    }

    func cancel() {
        state.withLockedValue { state in
            state.deadline = nil
            state.sleepingUntil = nil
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
            let now = clock()
            let step: Step = state.withLockedValue { state in
                guard state.generation == generation,
                      let deadline = state.deadline,
                      let action = state.action
                else { return .stop }
                let remaining = deadline - now
                if remaining > 0 {
                    state.sleepingUntil = deadline
                    return .sleep(min(remaining, Self.maxSleepSeconds))
                }
                // Release the slot before firing so activity during the
                // (long) action arms a fresh countdown instead of being lost.
                state.deadline = nil
                state.sleepingUntil = nil
                state.action = nil
                state.task = nil
                return .fire(action)
            }
            switch step {
            case .stop:
                return
            case .sleep(let seconds):
                let nanos = UInt64(max(0, min(seconds, Self.maxSleepSeconds)) * 1_000_000_000)
                do { try await Task.sleep(nanoseconds: nanos) } catch { return }
            case .fire(let action):
                await action()
                return
            }
        }
    }
}
