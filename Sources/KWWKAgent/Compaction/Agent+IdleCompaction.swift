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
        // O(1) fast path: when background triggers are off, or the agent is
        // busy / retired / holding queued work, do not snapshot or scan tokens.
        guard isAvailableForBackgroundCompaction,
              !hasQueuedMessages(),
              let options = compaction,
              options.postRun != nil || options.idle != nil else { return }

        let currentRevision = state.contextRevision
        if backgroundCompaction.lastAttemptedRevision == currentRevision {
            return
        }

        // Fast path for pure `.afterIdle(delay)` with no `postRun`: avoid
        // scanning transcript tokens per keystroke; threshold is checked when
        // the deadline fires.
        if options.postRun == nil,
           case .afterIdle(let delay)? = options.idle?.schedule {
            guard delay.isFinite else { return }
            if backgroundCompaction.hasInFlight(for: currentRevision) { return }
            idleCompactionTimer.arm(after: max(0, delay)) { [weak self] in
                await self?.runScheduledBackgroundCompaction(trigger: .idleAfterDelay)
            }
            return
        }

        let snapshot = state.snapshotModelContext()
        backgroundCompaction.pruneIfStale(
            currentRevision: snapshot.revision,
            modelRevision: snapshot.modelRevision,
            thinkingRevision: snapshot.thinkingRevision
        )
        if backgroundCompaction.hasInFlight(for: snapshot.revision) {
            return
        }
        guard backgroundCompaction.lastAttemptedRevision != snapshot.revision else {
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

    // MARK: - Internal Background Compaction Helpers

    func cancelBackgroundCompaction(reason: String, clearLastAttempted: Bool = false) {
        idleCompactionTimer.cancel()
        backgroundCompaction.cancelInFlight(reason: reason, clearLastAttempted: clearLastAttempted)
    }

    var hasInFlightBackgroundCompaction: Bool {
        backgroundCompaction.hasInFlightAny
    }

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
        // the hard threshold (so the next turn would be forced to compact
        // regardless of prompt-cache warmth).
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

        switch idle.schedule {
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
                    // Cache is already cold (e.g. session resumed after long absence).
                    return ScheduledBackgroundWork(
                        trigger: .idleColdCache,
                        delay: 0
                    )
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
                return ScheduledBackgroundWork(
                    trigger: .idlePreExpiry,
                    delay: delay
                )
            }
            if let maxDelay, maxDelay.isFinite {
                return ScheduledBackgroundWork(
                    trigger: .idleAfterDelay,
                    delay: max(0, maxDelay)
                )
            }
            return nil
        }
    }

    private func runScheduledBackgroundCompaction(trigger: BackgroundCompactionTrigger) async {
        let revision = state.snapshotModelContext().revision
        guard backgroundCompaction.lastAttemptedRevision != revision else { return }
        _ = await performBackgroundCompaction(trigger: trigger)
    }

    @discardableResult
    private func performBackgroundCompaction(
        trigger: BackgroundCompactionTrigger
    ) async -> AgentContextCompactionOutcome? {
        guard isAvailableForBackgroundCompaction,
              !hasQueuedMessages(),
              let options = compaction else { return nil }

        let isPostRun = (trigger == .postRun)
        if isPostRun {
            guard options.postRun != nil else { return nil }
        } else {
            guard options.idle != nil else { return nil }
        }

        let preSnapshot = state.snapshotModelContext()
        let minMessages = max(1, options.config.minMessages)
        guard preSnapshot.context.messages.count >= minMessages else { return nil }

        let preUsage = AgentContextCompactor.currentUsage(
            context: preSnapshot.context,
            model: preSnapshot.model
        )
        let thresholdReached: Bool = isPostRun
            ? options.isHardThresholdReached(by: preUsage)
            : options.isOpportunisticThresholdReached(by: preUsage)
        guard thresholdReached else { return nil }

        let cacheIsWarm = isPromptCacheWarm(
            in: preSnapshot.context,
            model: preSnapshot.model,
            policy: options.promptCache
        )
        let effectiveConfig = resolvedCompactionConfig(
            options.config,
            nativePolicy: options.nativePolicy,
            cacheIsWarm: cacheIsWarm
        )
        let summaryModel = options.summaryModel ?? preSnapshot.model
        let summaryModelKey = Self.summaryModelKey(for: summaryModel)
        let targetTokens = sharedBreakerTargetTokens(
            model: preSnapshot.model,
            compaction: options
        )

        var cachedPrefixSignature: String??
        let computePrefixSignature: () -> String? = {
            if let cached = cachedPrefixSignature { return cached }
            let computed = Self.compactedPrefixSignature(
                context: preSnapshot.context,
                reservedMessages: [],
                model: preSnapshot.model,
                config: effectiveConfig,
                targetTokens: targetTokens
            )
            cachedPrefixSignature = computed
            return computed
        }

        // Evaluate the shared breaker BEFORE awaiting background tasks, veto
        // hooks, or starting any network work.
        let evaluation = evaluateAutoCompactionBreaker(
            summaryModelKey: summaryModelKey,
            modelRevision: preSnapshot.modelRevision,
            thinkingRevision: preSnapshot.thinkingRevision,
            prefixSignature: computePrefixSignature,
            isBlockingPreflight: false,
            forced: false,
            clearOnPrefixMismatch: false
        )
        switch evaluation.decision {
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

        // Re-check every invariant after the awaits above: a run, maintenance
        // window, retirement, thinking/model switch, or config change may have
        // happened while awaiting `activeTaskIds` / `canCompact`.
        guard isAvailableForBackgroundCompaction,
              !hasQueuedMessages(),
              let liveOptions = compaction,
              (isPostRun ? liveOptions.postRun != nil : liveOptions.idle != nil) else {
            return nil
        }
        let postAwaitSnapshot = state.snapshotModelContext()
        guard postAwaitSnapshot.revision == preSnapshot.revision,
              postAwaitSnapshot.modelRevision == preSnapshot.modelRevision,
              postAwaitSnapshot.thinkingRevision == preSnapshot.thinkingRevision else {
            return nil
        }

        let cancellation = CancellationHandle()
        guard let job = backgroundCompaction.startInFlight(
            trigger: trigger,
            expectedRevision: preSnapshot.revision,
            sourceMessages: preSnapshot.context.messages,
            sourceSystemPrompt: preSnapshot.context.systemPrompt,
            sourceTools: preSnapshot.context.tools,
            modelRevision: preSnapshot.modelRevision,
            thinkingRevision: preSnapshot.thinkingRevision,
            summaryModelKey: summaryModelKey,
            breakerGeneration: evaluation.generation,
            usage: preUsage,
            messagesCount: preSnapshot.context.messages.count,
            cancellation: cancellation,
            canStart: { self.isAvailableForBackgroundCompaction && !self.hasQueuedMessages() },
            work: { [self] in
                await AgentContextCompactor.prepareAgentContextCompaction(
                    agent: self,
                    context: preSnapshot.context,
                    model: preSnapshot.model,
                    summaryModel: summaryModel,
                    expectedContextRevision: preSnapshot.revision,
                    backgroundManager: liveOptions.backgroundManager,
                    sessionId: sessionId,
                    config: effectiveConfig,
                    targetTokens: targetTokens,
                    respectMinimumMessages: true,
                    cancellation: cancellation
                )
            }
        ) else {
            return nil
        }

        // Compute runs OFF-LOCK (no `withMaintenance`), so an arriving prompt
        // can either preempt immediately (warm cache) or single-flight join it
        // (cold cache / hard threshold).
        let attempt = await job.task.value

        let disposition = backgroundCompaction.releaseInFlight(
            id: job.id,
            keepForActiveForegroundRun: {
                // If a foreground run started via `acquireRun()` while we were
                // computing and produced a valid prepared replacement, leave
                // the completed job in the slot so `performAutomaticCompaction`
                // adopts it in 0ms (or discards it if warm cache).
                if case .prepared = attempt, self.hasActiveForegroundRun, !self.isRetired {
                    return true
                }
                return false
            }
        )
        switch disposition {
        case .alreadyClaimed, .deferredToForeground:
            return nil
        case .ownedByBackground:
            break
        }

        if isRetired
            || cancellation.isCancelled
            || Task.isCancelled
            || !state.hasContextRevision(preSnapshot.revision) {
            return nil
        }

        switch attempt {
        case .prepared(let ready):
            return await commitPreparedUnderMaintenance(
                ready,
                usage: preUsage,
                messagesCount: preSnapshot.context.messages.count
            )

        case .failed(let failAttempt):
            let outcome = failAttempt.outcome
            if case .failed(let reason) = outcome,
               !cancellation.isCancelled,
               !Task.isCancelled,
               reason != AgentContextCompactionError.cancelled.localizedDescription,
               reason != AgentContextCompactionError.contextChanged.localizedDescription,
               failAttempt.failure?.category != .cancelled {
                recordAutoCompactionFailure(
                    failure: failAttempt.failure,
                    summaryModelKey: summaryModelKey,
                    modelRevision: preSnapshot.modelRevision,
                    thinkingRevision: preSnapshot.thinkingRevision,
                    prefixSignature: computePrefixSignature,
                    outcome: outcome,
                    expectedGeneration: evaluation.generation
                )
            }
            backgroundCompaction.lastAttemptedRevision = preSnapshot.revision

            // Report failure through the standard compactStart/compactEnd pair
            // under brief maintenance ownership so listeners stay consistent.
            _ = try? await withMaintenance { [self] maintCancellation in
                guard !hasQueuedMessages(), state.hasContextRevision(preSnapshot.revision) else {
                    return
                }
                await emitIdleCompaction(.compactStart(
                    messagesCount: preSnapshot.context.messages.count,
                    usage: preUsage
                ), cancellation: maintCancellation)
                await emitIdleCompaction(.compactEnd(outcome: outcome), cancellation: maintCancellation)
            }
            resumeQueuedWork()
            return outcome
        }
    }

    private func commitPreparedUnderMaintenance(
        _ prepared: AgentContextCompactor.PreparedAgentCompaction,
        usage: AgentContextUsage,
        messagesCount: Int
    ) async -> AgentContextCompactionOutcome? {
        let outcome: AgentContextCompactionOutcome?
        do {
            outcome = try await withMaintenance { [self] cancellation -> AgentContextCompactionOutcome? in
                guard !hasQueuedMessages(),
                      state.hasContextRevision(prepared.expectedContextRevision) else {
                    return nil as AgentContextCompactionOutcome?
                }
                await emitIdleCompaction(.compactStart(
                    messagesCount: messagesCount,
                    usage: usage
                ), cancellation: cancellation)
                let applied = AgentContextCompactor.applyPreparedCompaction(
                    prepared,
                    to: self,
                    cancellation: cancellation
                )
                // Record the resulting revision BEFORE releasing maintenance so
                // `finishMaintenance() -> noteIdleActivity()` never re-triggers
                // on the compacted transcript in a loop.
                backgroundCompaction.lastAttemptedRevision = state.contextRevision
                // Listeners persist and render the replacement here, still
                // under maintenance ownership, before any queued turn appends.
                await emitIdleCompaction(.compactEnd(outcome: applied.outcome), cancellation: cancellation)
                if case .compacted = applied.outcome,
                   let coordinator = routeCoordinator,
                   let sid = sessionId, !sid.isEmpty {
                    await coordinator.notifyCompaction(sessionId: sid)
                }
                return applied.outcome
            }
        } catch {
            // A run or another maintenance owner won the race; not idle.
            return nil
        }
        // Prompts steered in while maintenance was held have no idle waiter.
        resumeQueuedWork()
        return outcome
    }
}

/// Tracks at most one in-flight background compaction job. Lock-protected for
/// synchronous inspection from `acquireRun`, `preflight`, `retire`, and
/// `noteIdleActivity`.
final class BackgroundCompactionCoordinator: Sendable {
    struct InFlightJob: Sendable {
        let id: UInt64
        let trigger: BackgroundCompactionTrigger
        let expectedRevision: UInt64
        let sourceMessages: [Message]
        let sourceSystemPrompt: String
        let sourceTools: [AgentTool]
        let modelRevision: UInt64
        let thinkingRevision: UInt64
        let summaryModelKey: String
        let breakerGeneration: UInt64
        let usage: AgentContextUsage
        let messagesCount: Int
        let cancellation: CancellationHandle
        let task: Task<AgentContextCompactor.PreparedAgentCompactionAttempt, Never>
    }

    enum ReleaseDisposition {
        case ownedByBackground
        case deferredToForeground
        case alreadyClaimed
    }

    private struct State {
        var nextId: UInt64 = 0
        var inFlight: InFlightJob?
        var activeTasks: [UInt64: Task<AgentContextCompactor.PreparedAgentCompactionAttempt, Never>] = [:]
        var lastAttemptedRevision: UInt64?
    }

    private let state = NIOLockedValueBox(State())

    private func finishTask(id: UInt64) {
        state.withLockedValue { state in
            _ = state.activeTasks.removeValue(forKey: id)
        }
    }

    var lastAttemptedRevision: UInt64? {
        get { state.withLockedValue { $0.lastAttemptedRevision } }
        set { state.withLockedValue { $0.lastAttemptedRevision = newValue } }
    }

    var hasInFlightAny: Bool {
        state.withLockedValue { $0.inFlight != nil }
    }

    func hasInFlight(for revision: UInt64) -> Bool {
        state.withLockedValue { $0.inFlight?.expectedRevision == revision }
    }

    /// Atomically checks `canStart` + single-slot availability, spawns `work`,
    /// and registers the task in both `activeTasks` and `inFlight` before the
    /// lock releases — eliminating any window where `retire()` or
    /// `waitForIdle()` could miss an already-running background task.
    func startInFlight(
        trigger: BackgroundCompactionTrigger,
        expectedRevision: UInt64,
        sourceMessages: [Message],
        sourceSystemPrompt: String,
        sourceTools: [AgentTool],
        modelRevision: UInt64,
        thinkingRevision: UInt64,
        summaryModelKey: String,
        breakerGeneration: UInt64,
        usage: AgentContextUsage,
        messagesCount: Int,
        cancellation: CancellationHandle,
        canStart: () -> Bool,
        work: @escaping @Sendable () async -> AgentContextCompactor.PreparedAgentCompactionAttempt
    ) -> InFlightJob? {
        state.withLockedValue { state in
            guard state.inFlight == nil, canStart() else { return nil }
            state.nextId &+= 1
            let id = state.nextId
            let task = Task<AgentContextCompactor.PreparedAgentCompactionAttempt, Never> { [self] in
                defer { self.finishTask(id: id) }
                return await work()
            }
            let job = InFlightJob(
                id: id,
                trigger: trigger,
                expectedRevision: expectedRevision,
                sourceMessages: sourceMessages,
                sourceSystemPrompt: sourceSystemPrompt,
                sourceTools: sourceTools,
                modelRevision: modelRevision,
                thinkingRevision: thinkingRevision,
                summaryModelKey: summaryModelKey,
                breakerGeneration: breakerGeneration,
                usage: usage,
                messagesCount: messagesCount,
                cancellation: cancellation,
                task: task
            )
            state.activeTasks[id] = task
            state.inFlight = job
            return job
        }
    }

    func releaseInFlight(
        id: UInt64,
        keepForActiveForegroundRun: () -> Bool
    ) -> ReleaseDisposition {
        state.withLockedValue { state in
            guard state.inFlight?.id == id else { return .alreadyClaimed }
            if keepForActiveForegroundRun() {
                return .deferredToForeground
            }
            state.inFlight = nil
            return .ownedByBackground
        }
    }

    func pruneIfStale(currentRevision: UInt64, modelRevision: UInt64, thinkingRevision: UInt64) {
        let staleJob: InFlightJob? = state.withLockedValue { state in
            guard let job = state.inFlight else { return nil }
            if job.expectedRevision != currentRevision
                || job.modelRevision != modelRevision
                || job.thinkingRevision != thinkingRevision {
                state.inFlight = nil
                return job
            }
            return nil
        }
        if let staleJob {
            staleJob.cancellation.cancel(reason: "transcript or model changed")
            staleJob.task.cancel()
        }
    }

    func cancelInFlight(reason: String, clearLastAttempted: Bool = false) {
        let cancelledJob: InFlightJob? = state.withLockedValue { state in
            if clearLastAttempted {
                state.lastAttemptedRevision = nil
            }
            guard let job = state.inFlight else { return nil }
            state.inFlight = nil
            return job
        }
        if let cancelledJob {
            cancelledJob.cancellation.cancel(reason: reason)
            cancelledJob.task.cancel()
        }
    }

    /// Wait for any in-flight or recently cancelled background compaction tasks
    /// to finish unwinding (used by `Agent.waitForIdle()` after `retire()` so
    /// callers can safely close provider resources).
    func drainActiveTasks() async {
        while true {
            let tasks = state.withLockedValue { Array($0.activeTasks.values) }
            guard !tasks.isEmpty else { return }
            for task in tasks {
                _ = await task.value
            }
        }
    }

    /// Atomically claim a matching in-flight (or freshly completed) background
    /// compaction for a foreground preflight. Matches only when the live
    /// context has the exact same model, thinking level, summary model, system
    /// prompt, tool schemas, and `baseMessages` followed only by zero or more
    /// newly appended `.user` prompt messages. Any non-matching stale job is
    /// cancelled and discarded.
    func claimForPreflight(
        context: AgentContext,
        modelRevision: UInt64,
        thinkingRevision: UInt64,
        summaryModelKey: String
    ) -> (job: InFlightJob, appendingSuffix: [Message])? {
        var staleJobToCancel: InFlightJob?
        let claimed: (InFlightJob, [Message])? = state.withLockedValue { state in
            guard let job = state.inFlight else { return nil }
            state.inFlight = nil
            if job.modelRevision == modelRevision,
               job.thinkingRevision == thinkingRevision,
               job.summaryModelKey == summaryModelKey,
               job.sourceSystemPrompt == context.systemPrompt,
               AgentContextCompactor.toolSchemasMatch(job.sourceTools, context.tools),
               let suffix = Self.trailingUserSuffix(in: context.messages, after: job.sourceMessages) {
                return (job, suffix)
            }
            staleJobToCancel = job
            return nil
        }
        if let staleJobToCancel {
            staleJobToCancel.cancellation.cancel(reason: "preflight context diverged")
            staleJobToCancel.task.cancel()
        }
        return claimed
    }

    private static func trailingUserSuffix(
        in liveMessages: [Message],
        after baseMessages: [Message]
    ) -> [Message]? {
        guard liveMessages.count >= baseMessages.count else { return nil }
        guard Array(liveMessages.prefix(baseMessages.count)) == baseMessages else { return nil }
        let suffix = Array(liveMessages.dropFirst(baseMessages.count))
        guard suffix.allSatisfy({
            if case .user = $0 { return true }
            return false
        }) else {
            return nil
        }
        return suffix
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
    }

    private let state = NIOLockedValueBox(State())
    private let clock: @Sendable () -> TimeInterval

    init(clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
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
