import Foundation
@testable import KWWKAI
@testable import KWWKAgent
import Testing

@Suite("Proactive compaction", .serialized)
struct ProactiveCompactionTests {
    private static func makeModel(
        id: String = "test-model",
        contextWindow: Int = 2_000,
        maxTokens: Int = 400,
        promptCache: PromptCacheTTL? = nil
    ) -> Model {
        Model(
            id: id,
            api: "test",
            provider: "test",
            contextWindow: contextWindow,
            maxTokens: maxTokens,
            promptCache: promptCache
        )
    }

    private static func makeHistory(
        model: Model,
        usageTokens: Int,
        lastReplyAt: Date = Date()
    ) -> [Message] {
        let lastMs = Int64((lastReplyAt.timeIntervalSince1970 * 1_000).rounded())
        func reply(_ text: String, usage: Usage = Usage(), at ms: Int64) -> Message {
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: text))],
                api: model.api,
                provider: model.provider,
                model: model.id,
                usage: usage,
                timestamp: ms
            ))
        }
        return [
            .user(UserMessage(text: "please build feature X", timestamp: lastMs - 4_000)),
            reply("starting feature X", at: lastMs - 3_000),
            .user(UserMessage(text: "how is step 1?", timestamp: lastMs - 2_000)),
            reply("step 1 done", at: lastMs - 1_000),
            .user(UserMessage(text: "continue to step 2", timestamp: lastMs - 500)),
            reply("step 2 done", usage: Usage(input: usageTokens, output: 1), at: lastMs),
        ]
    }

    private static func isSummaryRequest(_ context: Context) -> Bool {
        context.systemPrompt?.contains("durable working-state summary") == true
    }

    private static func replyStream(_ text: String, model: Model) -> AssistantMessageStream {
        let stream = AssistantMessageStream()
        stream.end(AssistantMessage(
            content: [.text(TextContent(text: text))],
            api: model.api, provider: model.provider, model: model.id
        ))
        return stream
    }

    private static func hasCompactionRecap(_ messages: [Message]) -> Bool {
        messages.contains { msg in
            if case .user(let u) = msg { return u.source == .compaction }
            return false
        }
    }

    // MARK: - 1. Conservative defaults & subagent derivation

    @Test("default AgentCompactionOptions enables only preflight at 75% and keeps background/cold triggers off")
    func defaultOptionsAreConservative() async throws {
        let defaults = AgentCompactionOptions()
        #expect(defaults.threshold == 0.75)
        #expect(defaults.preflight == true)
        #expect(defaults.coldCacheOnWake == false)
        #expect(defaults.postRun == nil)
        #expect(defaults.idle == nil)
        #expect(defaults.nativePolicy == .warmCacheOnly)

        // With defaults, a cold session at 60% does NOT compact on wake or in background.
        let model = Self.makeModel(contextWindow: 2_000, promptCache: PromptCacheTTL(short: 300, long: 3_600))
        let coldHistory = Self.makeHistory(
            model: model,
            usageTokens: 1_200,
            lastReplyAt: Date().addingTimeInterval(-600)
        )
        let tracker = CallTracker()
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: model, messages: coldHistory),
            streamFn: { model, context, _ in
                if Self.isSummaryRequest(context) {
                    await tracker.recordSummary()
                    return Self.replyStream("summary", model: model)
                }
                await tracker.recordTurn()
                return Self.replyStream("reply", model: model)
            }
        ))
        defer { agent.retire() }

        #expect(!agent.idleCompactionTimer.isArmed)
        try await agent.prompt("hello")
        #expect(await tracker.summaryCount == 0)
        #expect(await tracker.turnCount == 1)
    }

    @Test("forSubagent keeps preflight and strategy while stripping coldCacheOnWake, postRun, idle, and canCompact")
    func forSubagentStripsProactiveTriggers() {
        let summaryModel = Self.makeModel(id: "fast-summary")
        let parent = AgentCompactionOptions(
            threshold: 0.8,
            opportunisticThreshold: .tokens(40_000),
            preflight: true,
            coldCacheOnWake: true,
            postRun: AgentPostRunCompaction(debounce: 2),
            idle: .beforeCacheExpiry(leadTime: 45, maxDelay: 240),
            promptCache: AgentPromptCachePolicy(ttl: .fixed(600), expiryMargin: 20),
            nativePolicy: .always,
            summaryModel: summaryModel,
            canCompact: { false }
        )

        let child = parent.forSubagent()
        #expect(child.threshold == 0.8)
        #expect(child.opportunisticThreshold == .tokens(40_000))
        #expect(child.preflight == true)
        #expect(child.coldCacheOnWake == false)
        #expect(child.postRun == nil)
        #expect(child.idle == nil)
        #expect(child.canCompact == nil)
        #expect(child.promptCache == parent.promptCache)
        #expect(child.nativePolicy == .always)
        #expect(child.summaryModel?.id == "fast-summary")
    }

    // MARK: - 2. Cold-cache wake following model.promptCache TTL

    @Test("coldCacheOnWake follows model.promptCache short vs long TTL")
    func coldCacheOnWakeFollowsModelPromptCacheTTL() async throws {
        let model = Self.makeModel(
            contextWindow: 2_000,
            promptCache: PromptCacheTTL(short: 300, long: 3_600)
        )

        // 10 minutes elapsed with short retention (300 + 30 = 330s) -> cold -> compacts!
        do {
            let tracker = CallTracker()
            let history = Self.makeHistory(
                model: model,
                usageTokens: 1_100, // 55%: >= 50% opportunistic, < 75% hard
                lastReplyAt: Date().addingTimeInterval(-600)
            )
            let agent = Agent(options: AgentOptions(
                initialState: AgentInitialState(model: model, messages: history),
                streamFn: { model, context, _ in
                    if Self.isSummaryRequest(context) {
                        await tracker.recordSummary()
                        return Self.replyStream("cold wake summary", model: model)
                    }
                    await tracker.recordTurn()
                    return Self.replyStream("reply", model: model)
                },
                compaction: AgentCompactionOptions(
                    coldCacheOnWake: true,
                    promptCache: AgentPromptCachePolicy(ttl: .modelDefault(retention: .short))
                )
            ))
            defer { agent.retire() }

            try await agent.prompt("wake up")
            #expect(await tracker.summaryCount == 1)
            #expect(Self.hasCompactionRecap(agent.state.messages))
        }

        // Same 10 minutes elapsed with long retention (3600 + 30 = 3630s) -> still warm -> skips!
        do {
            let tracker = CallTracker()
            let history = Self.makeHistory(
                model: model,
                usageTokens: 1_100,
                lastReplyAt: Date().addingTimeInterval(-600)
            )
            let agent = Agent(options: AgentOptions(
                initialState: AgentInitialState(model: model, messages: history),
                streamFn: { model, context, _ in
                    if Self.isSummaryRequest(context) {
                        await tracker.recordSummary()
                        return Self.replyStream("unexpected summary", model: model)
                    }
                    await tracker.recordTurn()
                    return Self.replyStream("reply", model: model)
                },
                compaction: AgentCompactionOptions(
                    coldCacheOnWake: true,
                    promptCache: AgentPromptCachePolicy(ttl: .modelDefault(retention: .long))
                )
            ))
            defer { agent.retire() }

            try await agent.prompt("still warm")
            #expect(await tracker.summaryCount == 0)
            #expect(!Self.hasCompactionRecap(agent.state.messages))
        }
    }

    // MARK: - 3. Post-run compaction, unified canCompact veto, and queued steering

    @Test("postRun compacts after crossing threshold and honors top-level canCompact veto")
    func postRunCompactionAndVeto() async throws {
        let model = Self.makeModel(contextWindow: 2_000, promptCache: PromptCacheTTL(short: 300, long: 3_600))
        let history = Self.makeHistory(
            model: model,
            usageTokens: 1_600, // 80% >= 75% hard threshold
            lastReplyAt: Date()
        )
        let allowCompact = FlagTracker(initial: false)
        let tracker = CallTracker()

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: model, messages: history),
            streamFn: { model, context, _ in
                if Self.isSummaryRequest(context) {
                    await tracker.recordSummary()
                    return Self.replyStream("post-run summary", model: model)
                }
                return Self.replyStream("reply", model: model)
            },
            compaction: AgentCompactionOptions(
                postRun: AgentPostRunCompaction(debounce: 0.02),
                idle: .beforeCacheExpiry(leadTime: 45),
                canCompact: { await allowCompact.value }
            )
        ))
        defer { agent.retire() }

        // First fire is vetoed by top-level canCompact.
        try await Task.sleep(nanoseconds: 80_000_000)
        #expect(await tracker.summaryCount == 0)

        // Lifting the veto and nudging activity allows postRun to compact.
        await allowCompact.set(true)
        agent.noteIdleActivity()
        #expect(await awaitUntil(5_000) { Self.hasCompactionRecap(agent.state.messages) })
        #expect(await tracker.summaryCount == 1)
    }

    @Test("steered prompt arriving during background compaction waits and runs on compacted context without duplicate summary")
    func steeredPromptDuringBackgroundCompactionAvoidsDuplicateSummary() async throws {
        let model = Self.makeModel(contextWindow: 2_000, promptCache: PromptCacheTTL(short: 300, long: 3_600))
        let history = Self.makeHistory(
            model: model,
            usageTokens: 1_200,
            lastReplyAt: Date().addingTimeInterval(-600)
        )
        let summaryStarted = AsyncGate()
        let releaseSummary = AsyncGate()
        let tracker = CallTracker()

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: model, messages: history),
            streamFn: { model, context, _ in
                if Self.isSummaryRequest(context) {
                    await tracker.recordSummary()
                    await summaryStarted.open()
                    await releaseSummary.wait()
                    return Self.replyStream("shared background summary", model: model)
                }
                await tracker.recordTurn()
                return Self.replyStream("reply after compaction", model: model)
            },
            compaction: AgentCompactionOptions(
                coldCacheOnWake: true,
                idle: .beforeCacheExpiry()
            )
        ))
        defer { agent.retire() }

        await summaryStarted.wait()

        // Hosted agents deliver messages via steer + resumeQueuedWork().
        agent.steer(.user(UserMessage(text: "wake while compacting")))
        agent.resumeQueuedWork()

        await releaseSummary.open()
        #expect(await awaitUntil(5_000) { await tracker.turnCount == 1 })
        await agent.waitForIdle()

        #expect(await tracker.summaryCount == 1)
        #expect(Self.hasCompactionRecap(agent.state.messages))
    }

    // MARK: - 4. Retirement, shorter-deadline timer, and anti-loop

    @Test("retire() blocks background compaction across canCompact await and waitForIdle() drains cancelled maintenance")
    func retireBlocksAndDrainsBackgroundCompaction() async throws {
        let model = Self.makeModel(contextWindow: 2_000, promptCache: PromptCacheTTL(short: 300, long: 3_600))
        let history = Self.makeHistory(
            model: model,
            usageTokens: 1_200,
            lastReplyAt: Date().addingTimeInterval(-600)
        )

        // Case A: retire() during `await canCompact()` prevents any LLM summary call.
        do {
            let inCanCompact = AsyncGate()
            let releaseCanCompact = AsyncGate()
            let tracker = CallTracker()
            let agent = Agent(options: AgentOptions(
                initialState: AgentInitialState(model: model, messages: history),
                streamFn: { model, context, _ in
                    if Self.isSummaryRequest(context) {
                        await tracker.recordSummary()
                    }
                    return Self.replyStream("should never run", model: model)
                },
                compaction: AgentCompactionOptions(
                    idle: .beforeCacheExpiry(),
                    canCompact: {
                        await inCanCompact.open()
                        await releaseCanCompact.wait()
                        return true
                    }
                )
            ))
            await inCanCompact.wait()
            agent.retire()
            await releaseCanCompact.open()
            try await Task.sleep(nanoseconds: 50_000_000)
            #expect(await tracker.summaryCount == 0)
            #expect(!agent.idleCompactionTimer.isArmed)
        }

        // Case B: retire(); await waitForIdle() waits for in-flight maintenance compaction to unwind.
        do {
            let summaryStarted = AsyncGate()
            let summaryUnwound = FlagTracker()
            let agent = Agent(options: AgentOptions(
                initialState: AgentInitialState(model: model, messages: history),
                streamFn: { model, context, streamOptions in
                    if Self.isSummaryRequest(context) {
                        await summaryStarted.open()
                        let cancelledGate = AsyncGate()
                        let reg = streamOptions?.cancellation?.onCancel { _ in
                            Task { await cancelledGate.open() }
                        }
                        await cancelledGate.wait()
                        reg?.cancel()
                        await withCheckedContinuation { cont in
                            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(60)) {
                                cont.resume()
                            }
                        }
                        await summaryUnwound.set(true)
                        let stream = AssistantMessageStream()
                        stream.end(AssistantMessage(
                            content: [],
                            api: model.api, provider: model.provider, model: model.id,
                            stopReason: .aborted, errorMessage: "retired"
                        ))
                        return stream
                    }
                    return Self.replyStream("reply", model: model)
                },
                compaction: AgentCompactionOptions(idle: .beforeCacheExpiry())
            ))
            await summaryStarted.wait()
            agent.retire()
            await agent.waitForIdle()
            #expect(await summaryUnwound.value == true)
        }
    }

    @Test("IdleCompactionTimer wakes promptly when re-armed with a shorter deadline")
    func timerReArmShorterDeadlineWakesPromptly() async throws {
        let fired = FlagTracker()
        let timer = IdleCompactionTimer()
        defer { timer.cancel() }

        timer.arm(after: 3_600) {
            await fired.set(true)
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        timer.arm(after: 0.03) {
            await fired.set(true)
        }
        #expect(await awaitUntil(2_000) { await fired.value })
    }

    @Test("committed idle compaction does not re-trigger in a loop even when post-compaction usage stays above threshold")
    func committedIdleCompactionDoesNotLoop() async throws {
        let model = Self.makeModel(contextWindow: 2_000, promptCache: PromptCacheTTL(short: 300, long: 3_600))
        let history = Self.makeHistory(
            model: model,
            usageTokens: 1_200,
            lastReplyAt: Date().addingTimeInterval(-600)
        )
        let tracker = CallTracker()
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: model, messages: history),
            streamFn: { model, context, _ in
                if Self.isSummaryRequest(context) {
                    await tracker.recordSummary()
                    return Self.replyStream("compact once", model: model)
                }
                return Self.replyStream("reply", model: model)
            },
            compaction: AgentCompactionOptions(
                opportunisticThreshold: .tokens(1),
                idle: .beforeCacheExpiry(),
                config: AgentContextCompactionConfig(minMessages: 2)
            )
        ))
        defer { agent.retire() }

        #expect(await awaitUntil(5_000) { Self.hasCompactionRecap(agent.state.messages) })
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(await tracker.summaryCount == 1)
    }

    // MARK: - 5. Native policy & threshold: nil overflow recovery

    @Test("warmCacheOnly uses native compaction while warm, and local summary when cold or promptCache is .none")
    func nativePolicyWarmColdAndNone() async throws {
        let model = Self.makeModel(contextWindow: 2_000, promptCache: PromptCacheTTL(short: 300, long: 3_600))

        // Warm cache: post-run compaction uses native compaction.
        do {
            let nativeCalls = CallTracker()
            let summaryCalls = CallTracker()
            let warmHistory = Self.makeHistory(
                model: model,
                usageTokens: 1_600,
                lastReplyAt: Date().addingTimeInterval(-10)
            )
            let agent = Agent(options: AgentOptions(
                initialState: AgentInitialState(model: model, messages: warmHistory),
                streamFn: { model, _, _ in
                    await summaryCalls.recordSummary()
                    return Self.replyStream("fallback summary", model: model)
                },
                compaction: AgentCompactionOptions(
                    postRun: AgentPostRunCompaction(debounce: 0.02),
                    nativePolicy: .warmCacheOnly,
                    config: AgentContextCompactionConfig(
                        keepRecentTokens: 40,
                        nativeCompaction: { model, context, _, _ in
                            await nativeCalls.recordTurn()
                            return NativeCompactionResult(
                                summary: "warm native summary",
                                payload: .init(model: model, items: [["type": "compaction"]], fallbackMessages: context.messages)
                            )
                        }
                    )
                )
            ))
            defer { agent.retire() }

            #expect(await awaitUntil(5_000) { Self.hasCompactionRecap(agent.state.messages) })
            #expect(await nativeCalls.turnCount == 1)
            #expect(await summaryCalls.summaryCount == 0)
        }

        // promptCache.ttl == .none: warmCacheOnly must fall back to local summary.
        do {
            let nativeCalls = CallTracker()
            let summaryCalls = CallTracker()
            let recentHistory = Self.makeHistory(
                model: model,
                usageTokens: 1_600,
                lastReplyAt: Date().addingTimeInterval(-5)
            )
            let agent = Agent(options: AgentOptions(
                initialState: AgentInitialState(model: model, messages: recentHistory),
                streamFn: { model, context, _ in
                    if Self.isSummaryRequest(context) {
                        await summaryCalls.recordSummary()
                        return Self.replyStream("local summary for no-cache", model: model)
                    }
                    return Self.replyStream("reply", model: model)
                },
                compaction: AgentCompactionOptions(
                    postRun: AgentPostRunCompaction(debounce: 0.02),
                    promptCache: AgentPromptCachePolicy(ttl: .none),
                    nativePolicy: .warmCacheOnly,
                    config: AgentContextCompactionConfig(
                        keepRecentTokens: 40,
                        nativeCompaction: { _, _, _, _ in
                            await nativeCalls.recordTurn()
                            Issue.record("native compaction must not run when promptCache.ttl is .none under warmCacheOnly")
                            return nil
                        }
                    )
                )
            ))
            defer { agent.retire() }

            #expect(await awaitUntil(5_000) { Self.hasCompactionRecap(agent.state.messages) })
            #expect(await nativeCalls.turnCount == 0)
            #expect(await summaryCalls.summaryCount == 1)
        }
    }

    @Test("preflight: true with threshold: nil disables ratio preflight but still recovers from providerOverflow")
    func preflightTrueWithNilThresholdStillRecoversOverflow() async throws {
        let model = Self.makeModel(contextWindow: 2_000)
        let history = Self.makeHistory(
            model: model,
            usageTokens: 1_550,
            lastReplyAt: Date()
        )
        let tracker = CallTracker()
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: model, messages: history),
            streamFn: { model, context, _ in
                if Self.isSummaryRequest(context) {
                    await tracker.recordSummary()
                    return Self.replyStream("overflow summary", model: model)
                }
                let turn = await tracker.recordTurn()
                if turn == 1 {
                    let stream = AssistantMessageStream()
                    stream.end(AssistantMessage(
                        content: [],
                        api: model.api, provider: model.provider, model: model.id,
                        stopReason: .error,
                        errorMessage: "maximum context length exceeded"
                    ))
                    return stream
                }
                return Self.replyStream("recovered reply", model: model)
            },
            compaction: AgentCompactionOptions(
                threshold: nil,
                preflight: true
            )
        ))
        defer { agent.retire() }

        try await agent.prompt("trigger overflow")
        #expect(await tracker.turnCount == 2)
        #expect(await tracker.summaryCount == 1)
        #expect(Self.hasCompactionRecap(agent.state.messages))
    }
}

// MARK: - Test Support

private actor CallTracker {
    var summaryCount = 0
    var turnCount = 0

    @discardableResult
    func recordSummary() -> Int {
        summaryCount += 1
        return summaryCount
    }

    @discardableResult
    func recordTurn() -> Int {
        turnCount += 1
        return turnCount
    }
}

private actor FlagTracker {
    var value: Bool
    init(initial: Bool = false) { self.value = initial }
    func set(_ newValue: Bool) { value = newValue }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for w in pending { w.resume() }
    }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { cont in
            if isOpen {
                cont.resume()
            } else {
                waiters.append(cont)
            }
        }
    }
}
