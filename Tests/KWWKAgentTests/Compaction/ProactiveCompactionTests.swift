import Foundation
import Testing
@testable import KWWKAI
@testable import KWWKAgent

@Suite("Proactive compaction", .serialized)
struct ProactiveCompactionTests {

    // MARK: - Helpers

    private static func makeModel(
        id: String = "proactive-test",
        contextWindow: Int = 2_000,
        promptCache: PromptCacheTTL? = PromptCacheTTL(short: 300, long: 3_600)
    ) -> Model {
        Model(
            id: id,
            api: "test",
            provider: "test",
            contextWindow: contextWindow,
            maxTokens: 400,
            promptCache: promptCache
        )
    }

    private static func makeHistory(
        model: Model,
        usageTokens: Int,
        lastReplyAt: Date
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

    private static func replyStream(_ text: String, model: Model, usage: Usage = Usage()) -> AssistantMessageStream {
        let stream = AssistantMessageStream()
        stream.end(AssistantMessage(
            content: [.text(TextContent(text: text))],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: usage
        ))
        return stream
    }

    private static func isSummaryRequest(_ context: Context) -> Bool {
        context.systemPrompt?.contains("durable working-state summary") == true
    }

    private static func hasCompactionRecap(_ messages: [Message]) -> Bool {
        messages.contains { message in
            if case .user(let user) = message { return user.source == .compaction }
            return false
        }
    }

    // MARK: - 1. Default switches & subagent inheritance

    @Test("default AgentCompactionOptions enables only preflight at 75% and keeps background/cold triggers off")
    func defaultsOnlyCompactOnPreflightAtThreshold() async throws {
        let model = Self.makeModel(contextWindow: 2_000)
        // 10 minutes ago (cold cache), 1,200 / 2,000 = 60% (above 50% opportunistic, below 75% hard).
        let oldHistory = Self.makeHistory(
            model: model,
            usageTokens: 1_200,
            lastReplyAt: Date().addingTimeInterval(-600)
        )
        let tracker = CallTracker()
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: model, messages: oldHistory),
            streamFn: { model, context, _ in
                if Self.isSummaryRequest(context) {
                    await tracker.recordSummary()
                    return Self.replyStream("summary", model: model)
                }
                await tracker.recordTurn()
                return Self.replyStream("turn reply", model: model)
            },
            compaction: AgentCompactionOptions()
        ))
        defer { agent.retire() }

        #expect(agent.compaction?.preflight == true)
        #expect(agent.compaction?.threshold == 0.75)
        #expect(agent.compaction?.coldCacheOnWake == false)
        #expect(agent.compaction?.postRun == nil)
        #expect(agent.compaction?.idle == nil)
        #expect(!agent.idleCompactionTimer.isArmed)

        // Even with a 10-minute-old cold cache at 60% usage, default options must NOT compact.
        try await agent.prompt("next question")
        #expect(await tracker.summaryCount == 0)
        #expect(await tracker.turnCount == 1)
        #expect(!Self.hasCompactionRecap(agent.state.messages))

        // Crossing 75% threshold DOES compact on the next request.
        let fullHistory = Self.makeHistory(
            model: model,
            usageTokens: 1_600,
            lastReplyAt: Date()
        )
        _ = agent.state.replaceMessages(fullHistory, ifRevision: agent.state.snapshotModelContext().revision)
        try await agent.prompt("push over hard threshold")
        #expect(await tracker.summaryCount == 1)
        #expect(Self.hasCompactionRecap(agent.state.messages))
    }

    @Test("forSubagent keeps preflight and strategy while stripping coldCacheOnWake, postRun, idle, and canCompact")
    func forSubagentStripsBackgroundAndColdTriggers() {
        let parent = AgentCompactionOptions(
            threshold: 0.8,
            preflight: false,
            coldCacheOnWake: true,
            postRun: AgentPostRunCompaction(debounce: 3),
            idle: AgentIdleCompactionPolicy(
                schedule: .beforeCacheExpiry(leadTime: 45, maxDelay: 240)
            ),
            promptCache: AgentPromptCachePolicy(ttl: .modelDefault(retention: .long)),
            nativePolicy: .always,
            canCompact: { false }
        )
        let subagent = parent.forSubagent()
        #expect(subagent.preflight == false)
        #expect(subagent.threshold == 0.8)
        #expect(subagent.nativePolicy == .always)
        #expect(subagent.promptCache == parent.promptCache)
        #expect(subagent.coldCacheOnWake == false)
        #expect(subagent.postRun == nil)
        #expect(subagent.idle == nil)
        #expect(subagent.canCompact == nil)
    }

    // MARK: - 2. Model-driven Prompt Cache TTL

    @Test("coldCacheOnWake follows model.promptCache short vs long TTL")
    func modelDrivenPromptCacheTTL() async throws {
        let model = Self.makeModel(
            contextWindow: 2_000,
            promptCache: PromptCacheTTL(short: 300, long: 3_600)
        )
        // 600s old: cold under .short (300 + 30s), still warm under .long (3600 + 30s).
        let history = Self.makeHistory(
            model: model,
            usageTokens: 1_200,
            lastReplyAt: Date().addingTimeInterval(-600)
        )

        let longTracker = CallTracker()
        let longAgent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: model, messages: history),
            streamFn: { model, context, _ in
                if Self.isSummaryRequest(context) {
                    await longTracker.recordSummary()
                    return Self.replyStream("summary", model: model)
                }
                return Self.replyStream("reply", model: model)
            },
            compaction: AgentCompactionOptions(
                coldCacheOnWake: true,
                promptCache: AgentPromptCachePolicy(ttl: .modelDefault(retention: .long), expiryMargin: 30)
            )
        ))
        defer { longAgent.retire() }
        try await longAgent.prompt("continue")
        #expect(await longTracker.summaryCount == 0)

        let shortTracker = CallTracker()
        let shortAgent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: model, messages: history),
            streamFn: { model, context, _ in
                if Self.isSummaryRequest(context) {
                    await shortTracker.recordSummary()
                    return Self.replyStream("summary", model: model)
                }
                return Self.replyStream("reply", model: model)
            },
            compaction: AgentCompactionOptions(
                coldCacheOnWake: true,
                promptCache: AgentPromptCachePolicy(ttl: .modelDefault(retention: .short), expiryMargin: 30)
            )
        ))
        defer { shortAgent.retire() }
        try await shortAgent.prompt("continue")
        #expect(await shortTracker.summaryCount == 1)
        #expect(Self.hasCompactionRecap(shortAgent.state.messages))
    }

    // MARK: - 3. Post-run trailing compaction & unified canCompact veto

    @Test("postRun compacts immediately after a run ends above threshold and honors top-level canCompact veto")
    func postRunCompactsAndHonorsCanCompact() async throws {
        let model = Self.makeModel(contextWindow: 2_000)
        let seed: [Message] = [
            .user(UserMessage(text: "start task")),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "working"))],
                api: model.api, provider: model.provider, model: model.id,
                usage: Usage(input: 400, output: 1)
            )),
            .user(UserMessage(text: "step 2")),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "done step 2"))],
                api: model.api, provider: model.provider, model: model.id,
                usage: Usage(input: 500, output: 1)
            )),
        ]
        let allowCompact = FlagTracker(initial: false)
        let tracker = CallTracker()
        let events = EventRecorder()
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: model, messages: seed),
            streamFn: { model, context, _ in
                if Self.isSummaryRequest(context) {
                    await tracker.recordSummary()
                    return Self.replyStream("post-run summary", model: model)
                }
                let turn = await tracker.recordTurn()
                // First turn pushes usage to 1,600 / 2,000 = 80% (>= 75% hard).
                let usage = turn == 1 ? Usage(input: 1_600, output: 1) : Usage(input: 300, output: 1)
                return Self.replyStream("turn \(turn) answer", model: model, usage: usage)
            },
            compaction: AgentCompactionOptions(
                coldCacheOnWake: true,
                postRun: AgentPostRunCompaction(debounce: 0.03),
                idle: AgentIdleCompactionPolicy(schedule: .beforeCacheExpiry(leadTime: 45)),
                canCompact: { await allowCompact.value }
            )
        ))
        defer { agent.retire() }
        _ = agent.subscribe { event, _ in events.record(event.type) }

        try await agent.prompt("do heavy work")
        // While canCompact returns false, postRun must defer.
        try await Task.sleep(nanoseconds: 120_000_000)
        #expect(!Self.hasCompactionRecap(agent.state.messages))
        #expect(await tracker.summaryCount == 0)

        // Once the veto clears and activity settles, postRun compacts immediately.
        await allowCompact.set(true)
        agent.noteIdleActivity()
        #expect(await awaitUntil(5_000) { Self.hasCompactionRecap(agent.state.messages) })
        #expect(await tracker.summaryCount == 1)
        #expect(events.compactionEvents == ["compact_start", "compact_end"])

        // Next prompt starts already compacted — zero extra summary calls.
        try await agent.prompt("quick follow-up")
        #expect(await tracker.summaryCount == 1)
        #expect(await tracker.turnCount == 2)
    }

    // MARK: - 4. Preemption (Warm) vs Single-Flight Join (Cold & Startup Race)

    @Test("warm-cache foreground prompt cancels in-flight idle compaction immediately without waiting or tripping breaker")
    func warmCachePromptPreemptsInFlightIdleCompaction() async throws {
        let model = Self.makeModel(contextWindow: 2_000, promptCache: PromptCacheTTL(short: 60, long: 3_600))
        let history = Self.makeHistory(
            model: model,
            usageTokens: 1_200,
            lastReplyAt: Date().addingTimeInterval(-5) // warm for 55s more
        )
        let gate = AsyncGate()
        let summaryStarted = AsyncGate()
        let summaryCancelled = FlagTracker()
        let tracker = CallTracker()

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: model, messages: history),
            streamFn: { model, context, streamOptions in
                if Self.isSummaryRequest(context) {
                    await tracker.recordSummary()
                    let stream = AssistantMessageStream()
                    let reg = streamOptions?.cancellation?.onCancel { _ in
                        Task {
                            await summaryCancelled.set(true)
                            await gate.open()
                        }
                    }
                    await summaryStarted.open()
                    Task {
                        await gate.wait()
                        reg?.cancel()
                        if streamOptions?.cancellation?.isCancelled == true {
                            stream.end(AssistantMessage(
                                content: [],
                                api: model.api,
                                provider: model.provider,
                                model: model.id,
                                stopReason: .aborted,
                                errorMessage: "cancelled"
                            ))
                        } else {
                            stream.end(AssistantMessage(
                                content: [.text(TextContent(text: "slow summary"))],
                                api: model.api, provider: model.provider, model: model.id
                            ))
                        }
                    }
                    return stream
                }
                await tracker.recordTurn()
                return Self.replyStream("instant warm reply", model: model)
            },
            compaction: AgentCompactionOptions(
                coldCacheOnWake: true,
                idle: AgentIdleCompactionPolicy(schedule: .beforeCacheExpiry(leadTime: 58))
            )
        ))
        defer { agent.retire() }

        await summaryStarted.wait()
        #expect(agent.hasInFlightBackgroundCompaction)

        // Foreground prompt on warm cache MUST NOT block on `gate` — it cancels the in-flight job!
        try await agent.prompt("quick warm follow-up")
        #expect(await awaitUntil(2_000) { await summaryCancelled.value })
        #expect(!Self.hasCompactionRecap(agent.state.messages))
        #expect(await tracker.turnCount == 1)
        #expect(agent.autoCompactionBreakerState == nil)
    }

    @Test("cold-cache foreground prompt single-flight joins in-flight background compaction without duplicate summary call")
    func coldCachePromptJoinsInFlightBackgroundCompaction() async throws {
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
                    let stream = AssistantMessageStream()
                    Task {
                        await releaseSummary.wait()
                        stream.end(AssistantMessage(
                            content: [.text(TextContent(text: "single-flight summary"))],
                            api: model.api, provider: model.provider, model: model.id
                        ))
                    }
                    return stream
                }
                await tracker.recordTurn()
                return Self.replyStream("joined reply", model: model)
            },
            compaction: AgentCompactionOptions(
                coldCacheOnWake: true,
                postRun: AgentPostRunCompaction(),
                idle: AgentIdleCompactionPolicy()
            )
        ))
        defer { agent.retire() }

        await summaryStarted.wait()
        #expect(agent.hasInFlightBackgroundCompaction)

        let promptTask = Task {
            try await agent.prompt("wake up message")
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        await releaseSummary.open()
        try await promptTask.value

        #expect(await tracker.summaryCount == 1)
        #expect(await tracker.turnCount == 1)
        #expect(Self.hasCompactionRecap(agent.state.messages))
        let hasUserPrompt = agent.state.messages.contains { msg in
            if case .user(let u) = msg {
                return u.content.contains { block in
                    if case .text(let t) = block { return t.text == "wake up message" }
                    return false
                }
            }
            return false
        }
        #expect(hasUserPrompt)
    }

    @Test("background compaction completing during foreground prompt startup is retained for preflight (no duplicate LLM call)")
    func backgroundCompletionDuringForegroundStartupIsAdopted() async throws {
        let model = Self.makeModel(contextWindow: 2_000, promptCache: PromptCacheTTL(short: 300, long: 3_600))
        let history = Self.makeHistory(
            model: model,
            usageTokens: 1_200,
            lastReplyAt: Date().addingTimeInterval(-600)
        )
        let summaryStarted = AsyncGate()
        let releaseSummary = AsyncGate()
        let inSubmitHook = AsyncGate()
        let releaseSubmitHook = AsyncGate()
        let tracker = CallTracker()

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: model, messages: history),
            streamFn: { model, context, _ in
                if Self.isSummaryRequest(context) {
                    await tracker.recordSummary()
                    await summaryStarted.open()
                    let stream = AssistantMessageStream()
                    Task {
                        await releaseSummary.wait()
                        stream.end(AssistantMessage(
                            content: [.text(TextContent(text: "adopted startup summary"))],
                            api: model.api, provider: model.provider, model: model.id
                        ))
                    }
                    return stream
                }
                await tracker.recordTurn()
                return Self.replyStream("reply after adopt", model: model)
            },
            userPromptSubmit: { _, _ in
                // Pause inside AgentLoop.run AFTER acquireRun() and BEFORE .preflight!
                await inSubmitHook.open()
                await releaseSubmitHook.wait()
                return nil
            },
            compaction: AgentCompactionOptions(
                coldCacheOnWake: true,
                idle: AgentIdleCompactionPolicy()
            )
        ))
        defer { agent.retire() }

        await summaryStarted.wait()
        let promptTask = Task { try await agent.prompt("hello during finish") }
        await inSubmitHook.wait()

        // Let the background summary complete while `activeCancellation != nil`,
        // BEFORE `performAutomaticCompaction` even begins!
        await releaseSummary.open()
        try await Task.sleep(nanoseconds: 50_000_000)

        // Now let foreground proceed into `.preflight`.
        await releaseSubmitHook.open()
        try await promptTask.value

        #expect(await tracker.summaryCount == 1)
        #expect(await tracker.turnCount == 1)
        #expect(Self.hasCompactionRecap(agent.state.messages))
    }

    @Test("claimForPreflight rejects stale background compaction when systemPrompt changed")
    func preflightRejectsStaleSystemPromptBackgroundCompaction() async throws {
        let model = Self.makeModel(contextWindow: 2_000, promptCache: PromptCacheTTL(short: 300, long: 3_600))
        let history = Self.makeHistory(
            model: model,
            usageTokens: 1_200,
            lastReplyAt: Date().addingTimeInterval(-600)
        )
        let summaryStarted = AsyncGate()
        let releaseFirst = AsyncGate()
        let tracker = CallTracker()

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(systemPrompt: "prompt-v1", model: model, messages: history),
            streamFn: { model, context, _ in
                if Self.isSummaryRequest(context) {
                    let count = await tracker.recordSummary()
                    if count == 1 {
                        await summaryStarted.open()
                        let stream = AssistantMessageStream()
                        Task {
                            await releaseFirst.wait()
                            stream.end(AssistantMessage(
                                content: [.text(TextContent(text: "stale summary"))],
                                api: model.api, provider: model.provider, model: model.id
                            ))
                        }
                        return stream
                    }
                    return Self.replyStream("fresh summary for v2", model: model)
                }
                await tracker.recordTurn()
                return Self.replyStream("reply", model: model)
            },
            compaction: AgentCompactionOptions(
                coldCacheOnWake: true,
                idle: AgentIdleCompactionPolicy()
            )
        ))
        defer { agent.retire() }

        await summaryStarted.wait()
        // Mutate systemPrompt while idle compaction is in flight.
        agent.state.systemPrompt = "prompt-v2"
        await releaseFirst.open()

        try await agent.prompt("wake with new system prompt")
        #expect(await tracker.summaryCount == 2)
        #expect(agent.state.messages.contains { msg in
            if case .user(let u) = msg {
                return u.content.contains { block in
                    if case .text(let t) = block { return t.text.contains("fresh summary for v2") }
                    return false
                }
            }
            return false
        })
    }

    // MARK: - 5. Retirement, timer shorter-delay wake, and re-compaction loop prevention

    @Test("retire() blocks background compaction across canCompact await and waitForIdle() drains cancelled work")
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
                    idle: AgentIdleCompactionPolicy(),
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

        // Case B: retire(); await waitForIdle() waits for in-flight cancelled background compaction to unwind.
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
                        // Simulate non-instant teardown (e.g. closing provider
                        // session) on the background compaction task itself;
                        // Task.sleep would throw immediately under Task.cancel().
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
                compaction: AgentCompactionOptions(idle: AgentIdleCompactionPolicy())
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
        // Re-arm with a much shorter deadline: must NOT stay asleep for 3600s!
        timer.arm(after: 0.03) {
            await fired.set(true)
        }
        #expect(await awaitUntil(2_000) { await fired.value })
    }

    @Test("committed idle compaction does not re-trigger in a loop even when post-compaction usage stays above threshold")
    func committedIdleCompactionDoesNotLoop() async throws {
        let model = Self.makeModel(contextWindow: 2_000, promptCache: PromptCacheTTL(short: 300, long: 3_600))
        // Restored cold session with an extremely low absolute token threshold (.tokens(1))
        // so the compacted transcript is still >= 1 token.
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
                idle: AgentIdleCompactionPolicy(),
                config: AgentContextCompactionConfig(minMessages: 2)
            )
        ))
        defer { agent.retire() }

        #expect(await awaitUntil(5_000) { Self.hasCompactionRecap(agent.state.messages) })
        // Give any accidental re-arm loop plenty of time to fire.
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(await tracker.summaryCount == 1)
    }

    // MARK: - 6. Native Compaction Policy & threshold: nil overflow recovery

    @Test("warmCacheOnly uses native compaction while warm, and local summary when cold or promptCache is .none")
    func nativePolicyWarmColdAndNone() async throws {
        let model = Self.makeModel(contextWindow: 2_000, promptCache: PromptCacheTTL(short: 300, long: 3_600))

        // Warm cache: post-run compaction uses native compaction!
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

        // promptCache.ttl == .none: warmCacheOnly must NOT treat it as warm!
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
            usageTokens: 1_550, // 77.5% (above 75%, below inputBudget)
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
        // Ratio preflight skipped before turn 1; providerOverflow triggered compaction and retried turn 2!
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

private final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var types: [String] = []

    func record(_ type: String) {
        lock.withLock { types.append(type) }
    }

    var compactionEvents: [String] {
        lock.withLock { types.filter { $0 == "compact_start" || $0 == "compact_end" } }
    }
}
