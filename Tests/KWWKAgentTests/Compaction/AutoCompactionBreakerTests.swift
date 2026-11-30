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
        for failure in [refusalFailure(), authFailure(), quotaFailure()] {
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

            agent.compactionModel = summaryModelB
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
            autoCompact: AgentAutoCompactOptions(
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
    case fail(ProviderFailure)
}

private actor BreakerStreamRouter {
    private var summaryAction: SummaryAction
    private let mainResponseText: String
    private var summaryCalls = 0
    private var mainCalls = 0

    init(summaryAction: SummaryAction, mainResponseText: String = "ok") {
        self.summaryAction = summaryAction
        self.mainResponseText = mainResponseText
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
