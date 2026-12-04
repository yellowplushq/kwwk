import Foundation
import KWWKAI
import Testing
@testable import KWWKAgent

@Suite("Auto-compaction circuit breaker")
struct AutoCompactionBreakerTests {
    @Test("non-blocking preflight refusal fires once and suppresses subsequent turns with unchanged prefix")
    func nonBlockingRefusalFiresOnce() async throws {
        let model = testModel(id: "breaker-refusal", contextWindow: 4_000, maxTokens: 500)
        let router = BreakerStreamRouter(summaryAction: .fail(refusalFailure()))
        let events = BreakerEventLog()
        let agent = makeAgent(
            model: model,
            initial: largePrefix(model: model, repeatCount: 600),
            router: router,
            threshold: 0.5
        )
        let unsubscribe = agent.subscribe { event, _ in await events.record(event) }
        defer { unsubscribe() }

        try await agent.prompt("turn 1")
        try await agent.prompt("turn 2")
        try await agent.prompt("turn 3")

        let snapshot = await router.snapshot()
        let eventSnapshot = await events.snapshot()
        #expect(snapshot.summaryCalls == 1)
        #expect(snapshot.mainCalls == 3)
        #expect(eventSnapshot.compactStarts == 1)
        #expect(eventSnapshot.compactEnds == 1)
        #expect(agent.autoCompactionBreakerState?.category == .refusal)
    }

    @Test("blocking preflight with unchanged model and prefix throws immediately without upstream retry")
    func blockingPreflightShortCircuitsTrippedBreaker() async throws {
        for failure in [refusalFailure(), invalidRequestFailure(), authFailure(), quotaFailure()] {
            let model = testModel(id: "breaker-blocking-\(failure.category.rawValue)", contextWindow: 4_000, maxTokens: 500)
            // Input budget is 3_500. Initial prefix is ~3_000 tokens (above 50% threshold, below 3_500).
            // Turn 1 main response adds ~650 tokens, pushing Turn 2 over 3_500 (`isBlockingPreflight == true`)
            // while still fitting in `initialRecentTokenBudget` (~1_150) so the planned prefix stays identical.
            let router = BreakerStreamRouter(
                summaryAction: .fail(failure),
                mainResponseText: String(repeating: "reply ", count: 440)
            )
            let events = BreakerEventLog()
            let initial = largePrefix(model: model, repeatCount: 750)
            let inputBudget = AgentRequestBudget.inputTokens(for: model)
            let initialUsage = AgentContextCompactor.currentUsage(
                context: AgentContext(systemPrompt: "main-system", messages: initial, tools: []),
                model: model
            )
            #expect(initialUsage.ratio >= 0.5)
            #expect(initialUsage.tokens < inputBudget)

            let agent = makeAgent(
                model: model,
                initial: initial,
                router: router,
                threshold: 0.5
            )
            let unsubscribe = agent.subscribe { event, _ in await events.record(event) }
            defer { unsubscribe() }

            // Turn 1: non-blocking preflight triggers summary failure once, then main model replies.
            try await agent.prompt("turn 1")
            let afterTurn1 = await router.snapshot()
            #expect(afterTurn1.summaryCalls == 1)
            #expect(afterTurn1.mainCalls == 1)
            let postTurn1Usage = AgentContextCompactor.currentUsage(
                context: AgentContext(systemPrompt: "main-system", messages: agent.state.messages, tools: []),
                model: model
            )
            #expect(postTurn1Usage.tokens >= inputBudget)

            // Turn 2: total usage now exceeds inputBudget (`isBlockingPreflight == true`) with same prefix.
            // Breaker must throw immediately without sending another summary or main call.
            try await agent.prompt("turn 2")
            let afterTurn2 = await router.snapshot()
            let eventSnapshot = await events.snapshot()
            #expect(afterTurn2.summaryCalls == 1)
            #expect(afterTurn2.mainCalls == 1)
            #expect(eventSnapshot.compactStarts == 1)
            #expect(eventSnapshot.compactEnds == 1)
            #expect(agent.state.errorMessage?.contains("context is too large and compaction failed:") == true)
        }
    }

    @Test("switching model, manual compact, reset, or successful compaction clears the breaker")
    func resetTriggersClearBreaker() async throws {
        let modelA = testModel(id: "breaker-model-a", contextWindow: 4_000, maxTokens: 500)
        let modelB = testModel(id: "breaker-model-b", contextWindow: 4_000, maxTokens: 500)
        let summaryModelB = testModel(id: "breaker-summary-b", contextWindow: 8_000, maxTokens: 500)

        // 1. Switching `state.model` clears breaker.
        do {
            let router = BreakerStreamRouter(summaryAction: .fail(refusalFailure()))
            let agent = makeAgent(model: modelA, initial: largePrefix(model: modelA, repeatCount: 600), router: router, threshold: 0.5)
            try await agent.prompt("turn 1")
            #expect(await router.snapshot().summaryCalls == 1)

            agent.state.model = modelB
            await router.setSummaryAction(.succeed)
            try await agent.prompt("turn 2")
            #expect(await router.snapshot().summaryCalls == 2)
            #expect(agent.autoCompactionBreakerState == nil)
        }

        // 2. Switching `compactionModel` clears breaker.
        do {
            let router = BreakerStreamRouter(summaryAction: .fail(refusalFailure()))
            let agent = makeAgent(model: modelA, initial: largePrefix(model: modelA, repeatCount: 600), router: router, threshold: 0.5)
            try await agent.prompt("turn 1")
            #expect(await router.snapshot().summaryCalls == 1)

            agent.compaction?.summaryModel = summaryModelB
            #expect(agent.autoCompactionBreakerState == nil)
            await router.setSummaryAction(.succeed)
            try await agent.prompt("turn 2")
            #expect(await router.snapshot().summaryCalls == 2)
            #expect(agent.autoCompactionBreakerState == nil)
        }

        // 3. Manual `/compact` (`AgentContextCompactor.compactAgent`) clears breaker.
        do {
            let router = BreakerStreamRouter(summaryAction: .fail(refusalFailure()))
            let agent = makeAgent(model: modelA, initial: largePrefix(model: modelA, repeatCount: 600), router: router, threshold: 0.5)
            try await agent.prompt("turn 1")
            #expect(agent.autoCompactionBreakerState != nil)

            await router.setSummaryAction(.succeed)
            let manualOutcome = await AgentContextCompactor.compactAgent(
                agent: agent,
                sessionId: "manual-reset",
                config: AgentContextCompactionConfig(minMessages: 1, useNativeCompaction: false)
            )
            guard case .compacted = manualOutcome else {
                Issue.record("expected manual compact to succeed, got \(manualOutcome)")
                return
            }
            #expect(agent.autoCompactionBreakerState == nil)
        }

        // 4. `agent.reset()` clears breaker.
        do {
            let router = BreakerStreamRouter(summaryAction: .fail(refusalFailure()))
            let agent = makeAgent(model: modelA, initial: largePrefix(model: modelA, repeatCount: 600), router: router, threshold: 0.5)
            try await agent.prompt("turn 1")
            #expect(agent.autoCompactionBreakerState != nil)

            agent.reset()
            #expect(agent.autoCompactionBreakerState == nil)
        }

        // 5. Rewriting the compacted prefix (e.g. via `/shake`) allows a fresh attempt.
        do {
            let router = BreakerStreamRouter(summaryAction: .fail(refusalFailure()))
            let agent = makeAgent(model: modelA, initial: largePrefix(model: modelA, repeatCount: 600), router: router, threshold: 0.5)
            try await agent.prompt("turn 1")
            #expect(await router.snapshot().summaryCalls == 1)

            var rewritten = agent.state.messages
            rewritten[0] = .user(UserMessage(text: "rewritten prefix " + String(repeating: "clean ", count: 600)))
            agent.state.messages = rewritten
            await router.setSummaryAction(.succeed)
            try await agent.prompt("turn 2")
            #expect(await router.snapshot().summaryCalls == 2)
            #expect(agent.autoCompactionBreakerState == nil)
        }
    }

    @Test("transient failures back off exponentially (30s -> 60s -> 120s) and retry after cooldown")
    func transientFailuresBackOffExponentially() async throws {
        for transient in [rateLimitFailure(), serverFailure()] {
            let model = testModel(id: "breaker-transient-\(transient.category.rawValue)", contextWindow: 4_000, maxTokens: 500)
            let clock = TestMonotonicClock(initial: 1_000)
            let router = BreakerStreamRouter(summaryAction: .fail(transient))
            let agent = makeAgent(
                model: model,
                initial: largePrefix(model: model, repeatCount: 600),
                router: router,
                threshold: 0.5
            )
            agent.monotonicClock = { clock.now() }

            // Failure 1 at t = 1000 -> cooldown 30s (blockedUntil = 1030).
            try await agent.prompt("turn 1")
            #expect(await router.snapshot().summaryCalls == 1)
            #expect(agent.autoCompactionBreakerState?.consecutiveFailures == 1)
            #expect(agent.autoCompactionBreakerState?.blockedUntil == 1_030)

            // At t = 1029 (inside 30s cooldown) -> skipped, zero summary calls.
            clock.advance(by: 29)
            try await agent.prompt("turn 2")
            #expect(await router.snapshot().summaryCalls == 1)

            // At t = 1030 (cooldown expired) -> retries and fails -> cooldown 60s (blockedUntil = 1090).
            clock.advance(by: 1)
            try await agent.prompt("turn 3")
            #expect(await router.snapshot().summaryCalls == 2)
            #expect(agent.autoCompactionBreakerState?.consecutiveFailures == 2)
            #expect(agent.autoCompactionBreakerState?.blockedUntil == 1_090)

            // At t = 1089 (inside 60s cooldown) -> skipped.
            clock.advance(by: 59)
            try await agent.prompt("turn 4")
            #expect(await router.snapshot().summaryCalls == 2)

            // At t = 1090 (cooldown expired) -> retries and fails -> cooldown 120s (blockedUntil = 1210).
            clock.advance(by: 1)
            try await agent.prompt("turn 5")
            #expect(await router.snapshot().summaryCalls == 3)
            #expect(agent.autoCompactionBreakerState?.consecutiveFailures == 3)
            #expect(agent.autoCompactionBreakerState?.blockedUntil == 1_210)

            // At t = 1209 (inside 120s cooldown) -> skipped.
            clock.advance(by: 119)
            try await agent.prompt("turn 6")
            #expect(await router.snapshot().summaryCalls == 3)

            // At t = 1210 (cooldown expired) -> provider recovers -> compaction succeeds and clears breaker.
            clock.advance(by: 1)
            await router.setSummaryAction(.succeed)
            try await agent.prompt("turn 7")
            #expect(await router.snapshot().summaryCalls == 4)
            #expect(agent.autoCompactionBreakerState == nil)
        }
    }

    @Test("idle compaction honors an already-tripped breaker and records failures into the shared breaker")
    func idleCompactionSharesBreaker() async throws {
        let model = testModel(id: "breaker-idle", contextWindow: 4_000, maxTokens: 500)
        let router = BreakerStreamRouter(summaryAction: .fail(refusalFailure()))
        let events = BreakerEventLog()
        let initial: [Message] = [
            .user(UserMessage(text: "old 1 " + String(repeating: "history ", count: 400))),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "resp 1 " + String(repeating: "history ", count: 400)))],
                api: model.api,
                provider: model.provider,
                model: model.id
            )),
            .user(UserMessage(text: "old 2")),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "resp 2"))],
                api: model.api,
                provider: model.provider,
                model: model.id
            )),
        ]
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(systemPrompt: "main-system", model: model, messages: initial),
            streamFn: { model, context, _ in
                let message = await router.response(model: model, context: context)
                let pair = AssistantMessageStream.makeStream()
                pair.continuation.end(message)
                return pair.stream
            },
            compaction: AgentCompactionOptions(
                threshold: 0.5,
                opportunisticThreshold: .ratio(0.01),
                idle: AgentIdleCompactionPolicy(schedule: .afterIdle(3_600)),
                config: AgentContextCompactionConfig(
                    minMessages: 1,
                    summaryRetryPolicy: ProviderRetryPolicy(maxAttempts: 1, baseDelayMs: 0),
                    useNativeCompaction: false
                )
            )
        ))
        defer { agent.retire() }
        let unsubscribe = agent.subscribe { event, _ in await events.record(event) }
        defer { unsubscribe() }

        // First idle compaction fails with `.refusal` and trips the shared breaker.
        let firstOutcome = await agent.compactIfIdle()
        guard case .failed = firstOutcome else {
            Issue.record("expected idle compaction failure, got \(String(describing: firstOutcome))")
            return
        }
        #expect(await router.snapshot().summaryCalls == 1)
        #expect(await events.snapshot().compactStarts == 1)
        #expect(await events.snapshot().compactEnds == 1)
        #expect(agent.autoCompactionBreakerState?.category == .refusal)

        // Second idle compaction skips silently with zero network calls and zero compactStart/compactEnd events.
        let secondOutcome = await agent.compactIfIdle()
        #expect(secondOutcome == nil)
        #expect(await router.snapshot().summaryCalls == 1)
        #expect(await events.snapshot().compactStarts == 1)
        #expect(await events.snapshot().compactEnds == 1)

        // Subsequent automatic preflight also honors the breaker tripped by idle compaction.
        try await agent.prompt("turn after idle refusal")
        #expect(await router.snapshot().summaryCalls == 1)
        #expect(await router.snapshot().mainCalls == 1)
        #expect(await events.snapshot().compactStarts == 1)
        #expect(await events.snapshot().compactEnds == 1)
    }

    @Test("invalidRequest blocks providerOverflow retries on identical prefix")
    func invalidRequestBlocksForcedProviderOverflow() async throws {
        let model = testModel(id: "breaker-invalid-overflow", contextWindow: 4_000, maxTokens: 500)
        let router = BreakerStreamRouter(
            summaryAction: .fail(invalidRequestFailure()),
            mainOverflowOnCall: 2
        )
        let agent = makeAgent(
            model: model,
            initial: largePrefix(model: model, repeatCount: 600),
            router: router,
            threshold: 0.5
        )

        // Turn 1: non-blocking preflight trips `.invalidRequest` breaker once; main succeeds.
        try await agent.prompt("turn 1")
        let afterTurn1 = await router.snapshot()
        #expect(afterTurn1.summaryCalls == 1)
        #expect(afterTurn1.mainCalls == 1)
        #expect(agent.autoCompactionBreakerState?.category == .invalidRequest)

        // Turn 2: main returns provider overflow (forced compaction) with the exact same prefix.
        // Breaker must suppress another redundant compaction call and avoid extra main retries.
        try await agent.prompt("turn 2")
        let afterTurn2 = await router.snapshot()
        #expect(afterTurn2.summaryCalls == 1)
        #expect(afterTurn2.mainCalls == 2)
    }

    @Test("authentication and quota are decoupled from prefix and recover after cooldown or resetsAt")
    func accountFailuresDecoupledFromPrefixAndRecoverAfterCooldown() async throws {
        // 1. `.quota` with future `resetsAt` stays blocked across prefix rewrites until `resetsAt` passes.
        do {
            let model = testModel(id: "breaker-quota-resets", contextWindow: 4_000, maxTokens: 500)
            let mono = TestMonotonicClock(initial: 500)
            let wallNow: TimeInterval = 1_700_000_000
            let quota = ProviderFailure(
                message: "usage limit reached",
                httpStatus: 402,
                resetsAt: wallNow + 90
            )
            let router = BreakerStreamRouter(summaryAction: .fail(quota))
            let agent = makeAgent(
                model: model,
                initial: largePrefix(model: model, repeatCount: 600),
                router: router,
                threshold: 0.5
            )
            agent.monotonicClock = { mono.now() }
            agent.wallClock = { Date(timeIntervalSince1970: wallNow) }

            try await agent.prompt("turn 1")
            #expect(await router.snapshot().summaryCalls == 1)
            #expect(agent.autoCompactionBreakerState?.compactedPrefixSignature == nil)
            #expect(agent.autoCompactionBreakerState?.blockedUntil == 590)

            // Rewriting the prefix must NOT bypass an active `.quota` breaker.
            var rewritten = agent.state.messages
            rewritten[0] = .user(UserMessage(text: "rewritten " + String(repeating: "different ", count: 600)))
            agent.state.messages = rewritten
            mono.advance(by: 89)
            try await agent.prompt("turn 2")
            #expect(await router.snapshot().summaryCalls == 1)

            // Advancing past `resetsAt` (90s) allows a fresh probe and recovers.
            mono.advance(by: 1)
            await router.setSummaryAction(.succeed)
            try await agent.prompt("turn 3")
            #expect(await router.snapshot().summaryCalls == 2)
            #expect(agent.autoCompactionBreakerState == nil)
        }

        // 2. `.authentication` uses finite cooldown (60s) and also clears immediately on `authResolver` change.
        do {
            let model = testModel(id: "breaker-auth-cooldown", contextWindow: 4_000, maxTokens: 500)
            let mono = TestMonotonicClock(initial: 100)
            let router = BreakerStreamRouter(summaryAction: .fail(authFailure()))
            let agent = makeAgent(
                model: model,
                initial: largePrefix(model: model, repeatCount: 600),
                router: router,
                threshold: 0.5
            )
            agent.monotonicClock = { mono.now() }

            try await agent.prompt("turn 1")
            #expect(await router.snapshot().summaryCalls == 1)
            #expect(agent.autoCompactionBreakerState?.compactedPrefixSignature == nil)
            #expect(agent.autoCompactionBreakerState?.blockedUntil == 160)

            // Prefix rewrite inside cooldown still skips.
            var rewritten = agent.state.messages
            rewritten[0] = .user(UserMessage(text: "other " + String(repeating: "text ", count: 600)))
            agent.state.messages = rewritten
            mono.advance(by: 30)
            try await agent.prompt("turn 2")
            #expect(await router.snapshot().summaryCalls == 1)

            // Replacing `authResolver` clears breaker immediately without waiting for cooldown.
            agent.authResolver = { _, _ in nil }
            #expect(agent.autoCompactionBreakerState == nil)
            await router.setSummaryAction(.succeed)
            try await agent.prompt("turn 3")
            #expect(await router.snapshot().summaryCalls == 2)
        }
    }

    @Test("breakerGeneration prevents stale in-flight failure from overwriting a concurrent reset")
    func staleInFlightFailureDoesNotOverwriteReset() async throws {
        let model = testModel(id: "breaker-stale-gen", contextWindow: 4_000, maxTokens: 500)
        let gate = AsyncGate()
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                systemPrompt: "main-system",
                model: model,
                messages: largePrefix(model: model, repeatCount: 600)
            ),
            streamFn: { model, context, _ in
                let pair = AssistantMessageStream.makeStream()
                if context.systemPrompt?.contains("durable working-state summary") == true {
                    await gate.enterAndWait()
                    let failure = ProviderFailure(message: "content blocked by safety refusal", rawStopReason: "refusal")
                    pair.continuation.end(AssistantMessage(
                        content: [],
                        api: model.api,
                        provider: model.provider,
                        model: model.id,
                        stopReason: .error,
                        errorMessage: failure.message,
                        failure: failure
                    ))
                    return pair.stream
                }
                pair.continuation.end(AssistantMessage(
                    content: [.text(TextContent(text: "ok"))],
                    api: model.api,
                    provider: model.provider,
                    model: model.id
                ))
                return pair.stream
            },
            compaction: AgentCompactionOptions(
                threshold: 0.5,
                config: AgentContextCompactionConfig(
                    minMessages: 1,
                    summaryRetryPolicy: ProviderRetryPolicy(maxAttempts: 1, baseDelayMs: 0),
                    useNativeCompaction: false
                )
            )
        ))

        let promptTask = Task { try await agent.prompt("turn 1") }
        await gate.waitUntilEntered()
        // Simulate a fresh login / authResolver update / explicit reset while compaction is in flight.
        agent.resetAutoCompactionBreaker()
        await gate.release()
        try await promptTask.value

        #expect(agent.autoCompactionBreakerState == nil)
    }

    @Test("unclassified emptySummary failures apply transient 30s -> 60s -> 120s backoff")
    func emptySummaryUsesTransientBackoff() async throws {
        let model = testModel(id: "breaker-empty-summary", contextWindow: 4_000, maxTokens: 500)
        let clock = TestMonotonicClock(initial: 2_000)
        let router = BreakerStreamRouter(summaryAction: .emptyText)
        let agent = makeAgent(
            model: model,
            initial: largePrefix(model: model, repeatCount: 600),
            router: router,
            threshold: 0.5
        )
        agent.monotonicClock = { clock.now() }

        // First emptySummary fails and enters 30s cooldown (note: chunker may shrink before failing once).
        try await agent.prompt("turn 1")
        let callsAfterFirst = await router.snapshot().summaryCalls
        #expect(callsAfterFirst >= 1)
        #expect(agent.autoCompactionBreakerState?.consecutiveFailures == 1)
        #expect(agent.autoCompactionBreakerState?.blockedUntil == 2_030)

        // Inside 30s cooldown: zero additional summary calls.
        clock.advance(by: 29)
        try await agent.prompt("turn 2")
        #expect(await router.snapshot().summaryCalls == callsAfterFirst)

        // After 30s cooldown: retries and escalates to 60s cooldown.
        clock.advance(by: 1)
        try await agent.prompt("turn 3")
        #expect(await router.snapshot().summaryCalls > callsAfterFirst)
        #expect(agent.autoCompactionBreakerState?.consecutiveFailures == 2)
        #expect(agent.autoCompactionBreakerState?.blockedUntil == 2_090)
    }

    @Test("thinkingLevel and autoCompact updates clear prefix-bound deterministic breaker")
    func thinkingLevelAndAutoCompactResetBreaker() async throws {
        let model = testModel(id: "breaker-thinking-reset", contextWindow: 4_000, maxTokens: 500)
        let router = BreakerStreamRouter(summaryAction: .fail(refusalFailure()))
        let agent = makeAgent(
            model: model,
            initial: largePrefix(model: model, repeatCount: 600),
            router: router,
            threshold: 0.5
        )

        try await agent.prompt("turn 1")
        #expect(await router.snapshot().summaryCalls == 1)
        #expect(agent.autoCompactionBreakerState?.category == .refusal)

        // Changing `thinkingLevel` invalidates prefix-bound deterministic breaker.
        agent.state.thinkingLevel = .high
        try await agent.prompt("turn 2")
        #expect(await router.snapshot().summaryCalls == 2)
        #expect(agent.autoCompactionBreakerState?.category == .refusal)

        // Reassigning `compaction` clears breaker immediately.
        agent.compaction = agent.compaction
        #expect(agent.autoCompactionBreakerState == nil)
    }

    @Test("cancellation does not write breaker and rejected manual compactAgent does not clear it")
    func cancellationDoesNotWriteBreakerAndRejectedCompactPreservesIt() async throws {
        let model = testModel(id: "breaker-cancel", contextWindow: 4_000, maxTokens: 500)
        let gate = AsyncGate()
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                systemPrompt: "main-system",
                model: model,
                messages: largePrefix(model: model, repeatCount: 600)
            ),
            streamFn: { model, context, _ in
                let pair = AssistantMessageStream.makeStream()
                if context.systemPrompt?.contains("durable working-state summary") == true {
                    await gate.enterAndWait()
                    pair.continuation.end(AssistantMessage(
                        content: [],
                        api: model.api,
                        provider: model.provider,
                        model: model.id,
                        stopReason: .aborted,
                        errorMessage: "Request was aborted"
                    ))
                    return pair.stream
                }
                pair.continuation.end(AssistantMessage(
                    content: [.text(TextContent(text: "ok"))],
                    api: model.api,
                    provider: model.provider,
                    model: model.id
                ))
                return pair.stream
            },
            compaction: AgentCompactionOptions(
                threshold: 0.5,
                config: AgentContextCompactionConfig(
                    minMessages: 1,
                    summaryRetryPolicy: ProviderRetryPolicy(maxAttempts: 1, baseDelayMs: 0),
                    useNativeCompaction: false
                )
            )
        ))

        let task = Task { try await agent.prompt("cancel me") }
        await gate.waitUntilEntered()
        agent.abort()
        await gate.release()
        try await task.value

        #expect(agent.autoCompactionBreakerState == nil)

        // Also verify Nit #1: a cancelled `compactAgent` call does not clear a tripped breaker.
        let router = BreakerStreamRouter(summaryAction: .fail(refusalFailure()))
        let tripped = makeAgent(
            model: model,
            initial: largePrefix(model: model, repeatCount: 600),
            router: router,
            threshold: 0.5
        )
        try await tripped.prompt("trip")
        #expect(tripped.autoCompactionBreakerState?.category == .refusal)

        let cancelled = CancellationHandle()
        cancelled.cancel(reason: "already cancelled")
        let rejected = await AgentContextCompactor.compactAgent(
            agent: tripped,
            sessionId: "rejected-manual",
            cancellation: cancelled
        )
        guard case .failed = rejected else {
            Issue.record("expected cancelled manual compact failure")
            return
        }
        #expect(tripped.autoCompactionBreakerState?.category == .refusal)
    }

    @Test("model A -> B -> A switch resets and re-evaluates breaker cleanly")
    func modelABASwitchResetsBreaker() async throws {
        let modelA = testModel(id: "breaker-aba-a", contextWindow: 4_000, maxTokens: 500)
        let modelB = testModel(id: "breaker-aba-b", contextWindow: 4_000, maxTokens: 500)
        let router = BreakerStreamRouter(summaryAction: .fail(refusalFailure()))
        let agent = makeAgent(
            model: modelA,
            initial: largePrefix(model: modelA, repeatCount: 600),
            router: router,
            threshold: 0.5
        )

        // Trip breaker on Model A.
        try await agent.prompt("turn 1")
        #expect(await router.snapshot().summaryCalls == 1)
        #expect(agent.autoCompactionBreakerState?.category == .refusal)

        // Switch A -> B -> A (same summaryModelKey as before, but modelRevision advanced).
        agent.state.model = modelB
        agent.state.model = modelA
        await router.setSummaryAction(.succeed)
        try await agent.prompt("turn 2")
        #expect(await router.snapshot().summaryCalls == 2)
        #expect(agent.autoCompactionBreakerState == nil)
    }

    @Test("prefixSignature nil fallback for refusal and invalidRequest honors cooldown and escalates without wiping breaker")
    func prefixSignatureNilFallbackHonorsAndEscalatesCooldown() {
        for failure in [refusalFailure(), invalidRequestFailure()] {
            let model = testModel(id: "breaker-nil-sig-\(failure.category.rawValue)", contextWindow: 4_000, maxTokens: 500)
            let clock = TestMonotonicClock(initial: 1_000)
            let wall = TestMonotonicClock(initial: 1_700_000_000)
            let agent = Agent(initialState: AgentInitialState(model: model, messages: largePrefix(model: model, repeatCount: 600)))
            agent.monotonicClock = { clock.now() }
            agent.wallClock = { Date(timeIntervalSince1970: wall.now()) }

            let key = Agent.summaryModelKey(for: model)
            let snapshot = agent.state.snapshotModelContext()

            // Failure 1 with nil prefixSignature -> 30s fallback cooldown.
            let eval0 = agent.evaluateAutoCompactionBreaker(
                summaryModelKey: key,
                modelRevision: snapshot.modelRevision,
                thinkingRevision: snapshot.thinkingRevision,
                prefixSignature: { nil },
                isBlockingPreflight: false,
                forced: false
            )
            agent.recordAutoCompactionFailure(
                failure: failure,
                summaryModelKey: key,
                modelRevision: snapshot.modelRevision,
                thinkingRevision: snapshot.thinkingRevision,
                prefixSignature: { nil },
                outcome: .failed(failure.message),
                expectedGeneration: eval0.generation
            )
            #expect(agent.autoCompactionBreakerState?.category == failure.category)
            #expect(agent.autoCompactionBreakerState?.compactedPrefixSignature == nil)
            #expect(agent.autoCompactionBreakerState?.consecutiveFailures == 1)
            #expect(agent.autoCompactionBreakerState?.blockedUntil == 1_030)

            // Inside 30s cooldown: must return `.skip` and MUST NOT wipe the breaker.
            clock.advance(by: 15)
            wall.advance(by: 15)
            let duringCooldown = agent.evaluateAutoCompactionBreaker(
                summaryModelKey: key,
                modelRevision: snapshot.modelRevision,
                thinkingRevision: snapshot.thinkingRevision,
                prefixSignature: { "some-sig" },
                isBlockingPreflight: false,
                forced: false
            )
            if case .skip = duringCooldown.decision {} else {
                Issue.record("expected .skip during encoding-fallback cooldown")
            }
            #expect(agent.autoCompactionBreakerState != nil)

            // After 30s cooldown: allows retry, and 2nd nil-signature failure escalates to 60s.
            clock.advance(by: 15)
            wall.advance(by: 15)
            let after30 = agent.evaluateAutoCompactionBreaker(
                summaryModelKey: key,
                modelRevision: snapshot.modelRevision,
                thinkingRevision: snapshot.thinkingRevision,
                prefixSignature: { nil },
                isBlockingPreflight: false,
                forced: false
            )
            if case .allow = after30.decision {} else {
                Issue.record("expected .allow after 30s cooldown expired")
            }
            agent.recordAutoCompactionFailure(
                failure: failure,
                summaryModelKey: key,
                modelRevision: snapshot.modelRevision,
                thinkingRevision: snapshot.thinkingRevision,
                prefixSignature: { nil },
                outcome: .failed(failure.message),
                expectedGeneration: after30.generation
            )
            #expect(agent.autoCompactionBreakerState?.consecutiveFailures == 2)
            #expect(agent.autoCompactionBreakerState?.blockedUntil == 1_090)

            // After 60s cooldown: 3rd nil-signature failure escalates to 120s.
            clock.advance(by: 60)
            wall.advance(by: 60)
            agent.recordAutoCompactionFailure(
                failure: failure,
                summaryModelKey: key,
                modelRevision: snapshot.modelRevision,
                thinkingRevision: snapshot.thinkingRevision,
                prefixSignature: { nil },
                outcome: .failed(failure.message),
                expectedGeneration: after30.generation
            )
            #expect(agent.autoCompactionBreakerState?.consecutiveFailures == 3)
            #expect(agent.autoCompactionBreakerState?.blockedUntil == 1_210)
        }
    }

    @Test("scheduled idle compaction with tripped breaker does not loop or re-arm the idle timer")
    func scheduledIdleCompactionWithTrippedBreakerDoesNotLoop() async throws {
        let model = testModel(id: "breaker-idle-no-loop", contextWindow: 4_000, maxTokens: 500)
        let router = BreakerStreamRouter(summaryAction: .fail(refusalFailure()))
        let canCompactCalls = TestCounter()
        let initial: [Message] = [
            .user(UserMessage(text: "old 1 " + String(repeating: "history ", count: 600))),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "resp 1 " + String(repeating: "history ", count: 600)))],
                api: model.api,
                provider: model.provider,
                model: model.id
            )),
            .user(UserMessage(text: "old 2")),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "resp 2"))],
                api: model.api,
                provider: model.provider,
                model: model.id
            )),
        ]
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(systemPrompt: "main-system", model: model, messages: initial),
            streamFn: { model, context, _ in
                let message = await router.response(model: model, context: context)
                let pair = AssistantMessageStream.makeStream()
                pair.continuation.end(message)
                return pair.stream
            },
            compaction: AgentCompactionOptions(
                threshold: 0.5,
                opportunisticThreshold: .ratio(0.01),
                idle: AgentIdleCompactionPolicy(schedule: .afterIdle(0.01)),
                config: AgentContextCompactionConfig(
                    minMessages: 1,
                    summaryRetryPolicy: ProviderRetryPolicy(maxAttempts: 1, baseDelayMs: 0),
                    useNativeCompaction: false
                ),
                canCompact: {
                    canCompactCalls.increment()
                    return true
                }
            )
        ))
        defer { agent.retire() }

        // Preflight trips the `.refusal` breaker first; finishRun() then arms the 10ms idle timer.
        try await agent.prompt("turn 1")
        #expect(await router.snapshot().summaryCalls == 1)
        #expect(agent.autoCompactionBreakerState?.category == .refusal)

        // Wait well beyond the 10ms idle delay: the scheduled timer fires once, skips BEFORE
        // `canCompact`/`withMaintenance`, does NOT re-arm, and preserves the preflight breaker.
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(await router.snapshot().summaryCalls == 1)
        #expect(canCompactCalls.value == 0)
        #expect(!agent.idleCompactionTimer.isArmed)
        #expect(agent.autoCompactionBreakerState?.category == .refusal)

        // Subsequent preflight still sees the aligned breaker (no preflight <-> idle ping-pong).
        try await agent.prompt("turn 2")
        #expect(await router.snapshot().summaryCalls == 1)
    }

    @Test("quota resetsAt caps huge/ms/past timestamps, releases after sleep wall-clock advance, and auth re-probes after cooldown")
    func quotaBoundsSleepReleaseAndAuthCooldownReprobe() async throws {
        let wallBase: TimeInterval = 1_700_000_000

        // 1. 7-day `resetsAt` is capped at 300s, and sleep (wall-clock advance while monotonic freezes) releases it.
        do {
            let model = testModel(id: "breaker-quota-cap-sleep", contextWindow: 4_000, maxTokens: 500)
            let mono = TestMonotonicClock(initial: 500)
            let wall = TestMonotonicClock(initial: wallBase)
            let sevenDayQuota = ProviderFailure(
                message: "weekly quota spent",
                httpStatus: 402,
                resetsAt: wallBase + 7 * 86_400
            )
            let router = BreakerStreamRouter(summaryAction: .fail(sevenDayQuota))
            let agent = makeAgent(
                model: model,
                initial: largePrefix(model: model, repeatCount: 600),
                router: router,
                threshold: 0.5
            )
            agent.monotonicClock = { mono.now() }
            agent.wallClock = { Date(timeIntervalSince1970: wall.now()) }

            try await agent.prompt("turn 1")
            #expect(await router.snapshot().summaryCalls == 1)
            #expect(agent.autoCompactionBreakerState?.blockedUntil == 800) // capped at 300s
            #expect(agent.autoCompactionBreakerState?.blockedUntilWall == wallBase + 300)

            // Simulate system sleep: monotonic clock stays frozen at 500, wall clock advances by 301s.
            wall.advance(by: 301)
            await router.setSummaryAction(.succeed)
            try await agent.prompt("turn 2")
            #expect(await router.snapshot().summaryCalls == 2)
            #expect(agent.autoCompactionBreakerState == nil)
        }

        // 2. Millisecond `resetsAt` (~1.7e12) is normalized to seconds (120s cooldown), and bogus huge value caps at 300s.
        do {
            let model = testModel(id: "breaker-quota-ms", contextWindow: 4_000, maxTokens: 500)
            let mono = TestMonotonicClock(initial: 100)
            let wall = TestMonotonicClock(initial: wallBase)
            let msQuota = ProviderFailure(
                message: "ms resetsAt",
                httpStatus: 402,
                resetsAt: (wallBase + 120) * 1_000
            )
            let router = BreakerStreamRouter(summaryAction: .fail(msQuota))
            let agent = makeAgent(
                model: model,
                initial: largePrefix(model: model, repeatCount: 600),
                router: router,
                threshold: 0.5
            )
            agent.monotonicClock = { mono.now() }
            agent.wallClock = { Date(timeIntervalSince1970: wall.now()) }

            try await agent.prompt("turn 1")
            #expect(agent.autoCompactionBreakerState?.blockedUntil == 220) // 100 + 120

            // Past `resetsAt` falls back to finite 60s cooldown.
            agent.resetAutoCompactionBreaker()
            await router.setSummaryAction(.fail(ProviderFailure(
                message: "past resetsAt",
                httpStatus: 402,
                resetsAt: wallBase - 30
            )))
            try await agent.prompt("turn 2")
            #expect(agent.autoCompactionBreakerState?.blockedUntil == 160) // 100 + 60

            // Huge bogus `resetsAt` caps at 300s.
            agent.resetAutoCompactionBreaker()
            await router.setSummaryAction(.fail(ProviderFailure(
                message: "huge resetsAt",
                httpStatus: 402,
                resetsAt: 9e15
            )))
            try await agent.prompt("turn 3")
            #expect(agent.autoCompactionBreakerState?.blockedUntil == 400) // 100 + 300
        }

        // 3. `.authentication` naturally re-probes after 60s cooldown expiry (e.g. background OAuth refresh).
        do {
            let model = testModel(id: "breaker-auth-reprobe", contextWindow: 4_000, maxTokens: 500)
            let mono = TestMonotonicClock(initial: 100)
            let wall = TestMonotonicClock(initial: wallBase)
            let router = BreakerStreamRouter(summaryAction: .fail(authFailure()))
            let agent = makeAgent(
                model: model,
                initial: largePrefix(model: model, repeatCount: 600),
                router: router,
                threshold: 0.5
            )
            agent.monotonicClock = { mono.now() }
            agent.wallClock = { Date(timeIntervalSince1970: wall.now()) }

            try await agent.prompt("turn 1")
            #expect(await router.snapshot().summaryCalls == 1)
            #expect(agent.autoCompactionBreakerState?.blockedUntil == 160)

            // Inside 60s cooldown: skipped.
            mono.advance(by: 59)
            wall.advance(by: 59)
            try await agent.prompt("turn 2")
            #expect(await router.snapshot().summaryCalls == 1)

            // At 60s: cooldown expired -> re-probes and succeeds without explicit authResolver reset.
            mono.advance(by: 1)
            wall.advance(by: 1)
            await router.setSummaryAction(.succeed)
            try await agent.prompt("turn 3")
            #expect(await router.snapshot().summaryCalls == 2)
            #expect(agent.autoCompactionBreakerState == nil)
        }
    }

    @Test("cancelled Task calling compactAgent without CancellationHandle preserves tripped breaker")
    func cancelledTaskCompactAgentPreservesBreaker() async throws {
        let model = testModel(id: "breaker-task-cancelled", contextWindow: 4_000, maxTokens: 500)
        let router = BreakerStreamRouter(summaryAction: .fail(refusalFailure()))
        let agent = makeAgent(
            model: model,
            initial: largePrefix(model: model, repeatCount: 600),
            router: router,
            threshold: 0.5
        )

        try await agent.prompt("trip")
        #expect(agent.autoCompactionBreakerState?.category == .refusal)

        let outcome: AgentContextCompactionOutcome = await withTaskGroup(of: AgentContextCompactionOutcome.self) { group in
            group.cancelAll()
            group.addTask {
                await AgentContextCompactor.compactAgent(agent: agent, sessionId: "cancelled-task")
            }
            return await group.next()!
        }
        guard case .failed = outcome else {
            Issue.record("expected cancelled failure outcome")
            return
        }
        #expect(agent.autoCompactionBreakerState?.category == .refusal)
    }

    // MARK: - Helpers

    private func testModel(id: String, contextWindow: Int, maxTokens: Int) -> Model {
        Model(
            id: id,
            api: "breaker-api",
            provider: "breaker-provider",
            contextWindow: contextWindow,
            maxTokens: maxTokens
        )
    }

    private func largePrefix(model: Model, repeatCount: Int) -> [Message] {
        let payload = String(repeating: "history ", count: repeatCount)
        return [
            .user(UserMessage(text: "old request \(payload)")),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "old response \(payload)"))],
                api: model.api,
                provider: model.provider,
                model: model.id
            )),
        ]
    }

    private func makeAgent(
        model: Model,
        initial: [Message],
        router: BreakerStreamRouter,
        threshold: Double
    ) -> Agent {
        Agent(options: AgentOptions(
            initialState: AgentInitialState(
                systemPrompt: "main-system",
                model: model,
                messages: initial
            ),
            streamFn: { model, context, _ in
                let message = await router.response(model: model, context: context)
                let pair = AssistantMessageStream.makeStream()
                pair.continuation.end(message)
                return pair.stream
            },
            compaction: AgentCompactionOptions(
                threshold: threshold,
                config: AgentContextCompactionConfig(
                    minMessages: 1,
                    summaryRetryPolicy: ProviderRetryPolicy(maxAttempts: 1, baseDelayMs: 0),
                    useNativeCompaction: false
                )
            )
        ))
    }

    private func refusalFailure() -> ProviderFailure {
        ProviderFailure(message: "content blocked by safety refusal", rawStopReason: "refusal")
    }

    private func invalidRequestFailure() -> ProviderFailure {
        ProviderFailure(message: "bad request parameters", httpStatus: 400)
    }

    private func authFailure() -> ProviderFailure {
        ProviderFailure(message: "invalid api key", httpStatus: 401)
    }

    private func quotaFailure() -> ProviderFailure {
        ProviderFailure(message: "insufficient credits", httpStatus: 402)
    }

    private func rateLimitFailure() -> ProviderFailure {
        ProviderFailure(message: "too many requests", httpStatus: 429)
    }

    private func serverFailure() -> ProviderFailure {
        ProviderFailure(message: "service unavailable", httpStatus: 503)
    }
}

private final class TestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

private final class TestMonotonicClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval

    init(initial: TimeInterval) {
        self.current = initial
    }

    func now() -> TimeInterval {
        lock.withLock { current }
    }

    func advance(by delta: TimeInterval) {
        lock.withLock { current += delta }
    }
}

private enum SummaryAction: Sendable {
    case succeed
    case emptyText
    case fail(ProviderFailure)
}

private actor AsyncGate {
    private var entered = false
    private var released = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        entered = true
        for waiter in enterWaiters { waiter.resume() }
        enterWaiters.removeAll()
        if released { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            enterWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        for waiter in releaseWaiters { waiter.resume() }
        releaseWaiters.removeAll()
    }
}

private actor BreakerStreamRouter {
    private var summaryAction: SummaryAction
    private let mainResponseText: String
    private let mainOverflowOnCall: Int?
    private var summaryCalls = 0
    private var mainCalls = 0

    init(
        summaryAction: SummaryAction,
        mainResponseText: String = "ok",
        mainOverflowOnCall: Int? = nil
    ) {
        self.summaryAction = summaryAction
        self.mainResponseText = mainResponseText
        self.mainOverflowOnCall = mainOverflowOnCall
    }

    func setSummaryAction(_ action: SummaryAction) {
        self.summaryAction = action
    }

    func response(model: Model, context: Context) -> AssistantMessage {
        if context.systemPrompt?.contains("durable working-state summary") == true ||
            context.systemPrompt?.contains("evicted prefix") == true {
            summaryCalls += 1
            switch summaryAction {
            case .succeed:
                return AssistantMessage(
                    content: [.text(TextContent(text: "## Goal\nCompacted summary \(summaryCalls)"))],
                    api: model.api,
                    provider: model.provider,
                    model: model.id
                )
            case .emptyText:
                return AssistantMessage(
                    content: [.text(TextContent(text: "   "))],
                    api: model.api,
                    provider: model.provider,
                    model: model.id
                )
            case .fail(let failure):
                return AssistantMessage(
                    content: [],
                    api: model.api,
                    provider: model.provider,
                    model: model.id,
                    stopReason: .error,
                    errorMessage: failure.message,
                    failure: failure
                )
            }
        }

        mainCalls += 1
        if mainOverflowOnCall == mainCalls {
            return AssistantMessage(
                content: [],
                api: model.api,
                provider: model.provider,
                model: model.id,
                stopReason: .error,
                errorMessage: "HTTP 400 context_length_exceeded: maximum context length exceeded"
            )
        }
        return AssistantMessage(
            content: [.text(TextContent(text: mainResponseText))],
            api: model.api,
            provider: model.provider,
            model: model.id
        )
    }

    func snapshot() -> (summaryCalls: Int, mainCalls: Int) {
        (summaryCalls, mainCalls)
    }
}

private actor BreakerEventLog {
    private var compactStarts = 0
    private var compactEnds = 0

    func record(_ event: AgentEvent) {
        switch event {
        case .compactStart: compactStarts += 1
        case .compactEnd: compactEnds += 1
        default: break
        }
    }

    func snapshot() -> (compactStarts: Int, compactEnds: Int) {
        (compactStarts, compactEnds)
    }
}
