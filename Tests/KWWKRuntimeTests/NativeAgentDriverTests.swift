import Foundation
import KWWKAgent
@testable import KWWKAI
import KWWKMCP
import KWWKRuntime
import NIOConcurrencyHelpers
import Testing

@Suite("NativeAgentDriver and RuntimeToolBridge")
struct NativeAgentDriverTests {
    private func makeTestModel(id: String = "mock-model") -> Model {
        Model(
            id: id,
            name: id,
            api: "anthropic-messages",
            provider: "mock",
            baseURL: "https://example.invalid",
            reasoning: false,
            input: [.text],
            cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
            contextWindow: 128_000,
            maxTokens: 4_096
        )
    }

    @Test("NativeAgentDriver bridges streaming text, tool calls, images, steer, and setModel")
    func nativeAgentDriverBridging() async throws {
        let callCount = NIOLockedValueBox(0)
        let mockStreamFn: StreamFn = { model, context, _ in
            let stream = AssistantMessageStream()
            let turn = callCount.withLockedValue { count -> Int in
                count += 1
                return count
            }
            Task {
                if turn == 1 {
                    let toolCall = ToolCall(
                        id: "tc_1",
                        name: "make_badge",
                        arguments: .object(["label": "ready"])
                    )
                    let msg = AssistantMessage(
                        content: [.toolCall(toolCall)],
                        api: model.api,
                        provider: model.provider,
                        model: model.id,
                        usage: Usage(input: 10, output: 5, totalTokens: 15),
                        stopReason: .toolUse
                    )
                    stream.push(.start(partial: msg))
                    stream.push(.toolCallEnd(contentIndex: 0, toolCall: toolCall, partial: msg))
                    stream.push(.done(reason: .toolUse, message: msg))
                    stream.end(msg)
                } else {
                    let reply = "Badge generated with \(model.id)!"
                    let msg = AssistantMessage(
                        content: [.text(TextContent(text: reply))],
                        api: model.api,
                        provider: model.provider,
                        model: model.id,
                        usage: Usage(input: 20, output: 10, totalTokens: 30),
                        stopReason: .stop
                    )
                    stream.push(.start(partial: msg))
                    stream.push(.textStart(contentIndex: 0, partial: msg))
                    stream.push(.textDelta(contentIndex: 0, delta: reply, partial: msg))
                    stream.push(.textEnd(contentIndex: 0, content: reply, partial: msg))
                    stream.push(.done(reason: .stop, message: msg))
                    stream.end(msg)
                }
            }
            return stream
        }

        let badgeTool = AgentTool(
            name: "make_badge",
            label: "Badge",
            description: "Creates a badge image.",
            parameters: .object([
                "type": "object",
                "properties": .object(["label": .object(["type": "string"])]),
            ])
        ) { _, args, _, _ in
            let label: String = if case .string(let s)? = args["label"] { s } else { "" }
            return AgentToolResult(content: [
                .text(TextContent(text: "badge:\(label)")),
                .image(ImageContent(data: "AAAA", mimeType: "image/png")),
            ])
        }

        let driver = NativeAgentDriver(
            modelResolver: { id in makeTestModel(id: id) },
            agentFactory: { config, model in
                Agent(options: AgentOptions(
                    initialState: AgentInitialState(
                        systemPrompt: config.systemPrompt ?? "",
                        model: model,
                        tools: config.tools
                    ),
                    streamFn: mockStreamFn,
                    sessionId: config.sessionId,
                    cwd: config.cwd
                ))
            }
        )

        #expect(await driver.isAvailable())
        let session = try await driver.openSession(RuntimeSessionConfig(
            sessionId: "native-test-1",
            model: "mock-v1",
            tools: [badgeTool]
        ))

        let collected = NIOLockedValueBox<[RuntimeEvent]>([])
        let consumer = Task {
            do {
                for try await event in session.events {
                    collected.withLockedValue { $0.append(event) }
                }
            } catch {}
        }

        try await session.sendPrompt("Generate a badge")
        #expect(await session.idleCheck().isIdle)

        try await session.setModel("mock-v2")
        #expect(await session.currentModel == "mock-v2")
        try await session.sendPrompt("Confirm")

        await session.close()
        await consumer.value

        let events = collected.withLockedValue { $0 }
        // Multi-step tool run (turn 1) + second prompt (turn 2) must emit balanced 1:1 turnStart/turnEnd.
        let turnStarts = events.filter { if case .turnStart = $0 { return true }; return false }.count
        let turnEnds = events.filter { if case .turnEnd = $0 { return true }; return false }.count
        #expect(turnStarts == 2)
        #expect(turnEnds == 2)
        #expect(!events.contains(where: { if case .noticeFailure = $0 { return true }; return false }))
        #expect(events.contains(where: { if case .toolCallStart(_, "make_badge", _) = $0 { return true }; return false }))
        #expect(events.contains(where: { if case .toolCallEnd(_, "make_badge", _, false) = $0 { return true }; return false }))
        #expect(events.contains(where: { if case .imageOutput(let img) = $0 { return img.data == "AAAA" }; return false }))
        let text = events.compactMap { if case .textDelta(let d) = $0 { return d }; return nil }.joined()
        #expect(text.contains("Badge generated with mock-v1!"))
        #expect(text.contains("Badge generated with mock-v2!"))
    }

    @Test("RuntimeToolBridge filters built-in coding tools, preserves image + structured details, and honors RuntimeToolPolicy")
    func toolBridgeFilteringAndPolicy() async throws {
        let bash = AgentTool(name: "bash", label: "bash", description: "shell", parameters: .object(["type": "object"])) { _, _, _, _ in
            AgentToolResult(content: [.text(TextContent(text: "sh"))])
        }
        let read = AgentTool(name: "read", label: "read", description: "read", parameters: .object(["type": "object"])) { _, _, _, _ in
            AgentToolResult(content: [.text(TextContent(text: "rd"))])
        }
        let custom = AgentTool(name: "send_item", label: "Send Item", description: "Send outbound item", parameters: .object(["type": "object"])) { _, _, _, _ in
            AgentToolResult(
                content: [
                    .text(TextContent(text: "item sent")),
                    .image(ImageContent(data: "iVBORw0KGgo=", mimeType: "image/png")),
                ],
                details: .object(["status": .string("queued")])
            )
        }

        let filtered = RuntimeToolBridge.filterForExternalRuntime([bash, read, custom])
        #expect(filtered.map(\.name) == ["send_item"])

        let policy = RuntimeToolPolicy(lane: .serial(laneKey: "outbound"), priority: 50, pinDirect: true)
        let registered = RuntimeToolBridge.makeRegisteredTool(from: custom, policy: policy)
        #expect(registered.lane == .serial(laneKey: "outbound"))
        #expect(registered.priority == 50)
        #expect(registered.pinDirect)

        let result = try await registered.handler(.object([:]))
        #expect(!result.isError)
        #expect(result.structuredContent == .object(["status": .string("queued")]))
        #expect(result.content == [
            .text("item sent"),
            .image(data: "iVBORw0KGgo=", mimeType: "image/png"),
        ])
    }

    @Test("NativeAgentSession invokes onTurnStart at the beginning of every turn")
    func nativeSessionOnTurnStart() async throws {
        let turnStartCount = NIOLockedValueBox(0)
        let mockStreamFn: StreamFn = { model, _, _ in
            let stream = AssistantMessageStream()
            Task {
                let msg = AssistantMessage(
                    content: [.text(TextContent(text: "ok"))],
                    api: model.api,
                    provider: model.provider,
                    model: model.id,
                    usage: Usage(input: 1, output: 1, totalTokens: 2),
                    stopReason: .stop
                )
                stream.push(.start(partial: msg))
                stream.push(.textStart(contentIndex: 0, partial: msg))
                stream.push(.textDelta(contentIndex: 0, delta: "ok", partial: msg))
                stream.push(.textEnd(contentIndex: 0, content: "ok", partial: msg))
                stream.push(.done(reason: .stop, message: msg))
                stream.end(msg)
            }
            return stream
        }

        let driver = NativeAgentDriver(
            modelResolver: { id in makeTestModel(id: id) },
            agentFactory: { config, model in
                Agent(options: AgentOptions(
                    initialState: AgentInitialState(model: model, tools: config.tools),
                    streamFn: mockStreamFn,
                    sessionId: config.sessionId,
                    cwd: config.cwd
                ))
            }
        )

        let session = try await driver.openSession(RuntimeSessionConfig(
            sessionId: "native-turn-hook",
            model: "mock-v1",
            onTurnStart: {
                turnStartCount.withLockedValue { $0 += 1 }
            }
        ))
        try await session.sendPrompt("turn 1")
        try await session.sendPrompt("turn 2")
        await session.close()

        #expect(turnStartCount.withLockedValue({ $0 }) == 2)
    }

    @Test("Ordinary .native session has zero extra tools and writes zero .kept.jsonl / .chain.json files")
    func ordinaryNativeSessionHasZeroExtraToolsAndZeroSidecars() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-native-ordinary-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let chain = RuntimeSessionChain(directory: dir, sessionId: "ordinary-bot")
        let callerTool = AgentTool(
            name: "caller_tool",
            label: "Caller Tool",
            description: "Domain tool provided by caller",
            parameters: .object(["type": "object"])
        ) { _, _, _, _ in
            AgentToolResult(content: [.text(TextContent(text: "ok"))])
        }

        let mockStreamFn: StreamFn = { model, _, _ in
            let stream = AssistantMessageStream()
            Task {
                let msg = AssistantMessage(
                    content: [.text(TextContent(text: "reply from \(model.id)"))],
                    api: model.api,
                    provider: model.provider,
                    model: model.id,
                    usage: Usage(input: 5, output: 5, totalTokens: 10),
                    stopReason: .stop
                )
                stream.push(.start(partial: msg))
                stream.push(.textStart(contentIndex: 0, partial: msg))
                stream.push(.textDelta(contentIndex: 0, delta: "reply from \(model.id)", partial: msg))
                stream.push(.textEnd(contentIndex: 0, content: "reply from \(model.id)", partial: msg))
                stream.push(.done(reason: .stop, message: msg))
                stream.end(msg)
            }
            return stream
        }

        let driver = NativeAgentDriver(
            modelResolver: { id in makeTestModel(id: id) },
            agentFactory: { config, model in
                Agent(options: AgentOptions(
                    initialState: AgentInitialState(
                        systemPrompt: config.systemPrompt ?? "",
                        model: model,
                        tools: config.tools
                    ),
                    streamFn: mockStreamFn,
                    sessionId: config.sessionId,
                    cwd: config.cwd
                ))
            },
            sessionChainFactory: { _ in chain }
        )

        let session = try await driver.openSession(RuntimeSessionConfig(
            sessionId: "ordinary-bot",
            cwd: dir.path,
            model: "mock-v1",
            tools: [callerTool]
        ))
        let nativeSession = try #require(session as? NativeAgentSession)

        // Exact caller tool list only: zero `session_history`, zero `host_tool`, zero `tool_search`.
        let toolNames = nativeSession.agent.state.tools.map(\.name)
        #expect(toolNames == ["caller_tool"])
        #expect(!toolNames.contains("session_history"))
        #expect(!toolNames.contains("host_tool"))
        #expect(!toolNames.contains("tool_search"))

        // Run multiple turns and a same-engine model switch (both directly and via chain).
        for turn in 1...5 {
            try await session.sendPrompt("turn \(turn)")
        }
        try await session.setModel("mock-v2")
        let switched = try await chain.switchRuntimeOrModel(
            to: .native,
            model: "mock-v3",
            currentSession: session
        ) { _, _, _ in
            Issue.record("same-engine native switch must not open a new session")
            return session
        }
        #expect(switched.rolledSegment == nil)
        try await session.sendPrompt("turn 6")
        await session.close()

        // Zero sidecar files on disk; chain stays dormant with zero history.
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: chain.chainFileURL.path))
        #expect(!FileManager.default.fileExists(atPath: chain.sessionFileURL.path))
        #expect(try await !chain.isActive())
        #expect(try await !chain.hasPriorHistory())
        #expect(try await chain.loadNativeContextMessages().isEmpty)
        #expect(try await chain.buildExternalHandoffPrompt() == nil)
    }

    @Test("Native maxTurns preserves reachedMaxTurns, stopReason, errorMessage, turns, and avoids synthetic ProviderFailure")
    func nativeMaxTurnsAndProviderFailureFidelity() async throws {
        // 1. Max-turns exhaustion: model keeps requesting a tool beyond `maxTurns: 2`.
        let pingTool = AgentTool(
            name: "ping",
            label: "Ping",
            description: "Returns pong",
            parameters: .object(["type": "object"])
        ) { _, _, _, _ in
            AgentToolResult(content: [.text(TextContent(text: "pong"))])
        }

        let stepCounter = NIOLockedValueBox(0)
        let loopingStreamFn: StreamFn = { model, _, _ in
            let stream = AssistantMessageStream()
            let step = stepCounter.withLockedValue { count -> Int in
                count += 1
                return count
            }
            Task {
                let toolCall = ToolCall(id: "tc_\(step)", name: "ping", arguments: .object([:]))
                let msg = AssistantMessage(
                    content: [.toolCall(toolCall)],
                    api: model.api,
                    provider: model.provider,
                    model: model.id,
                    usage: Usage(input: 10, output: 4, totalTokens: 14),
                    stopReason: .toolUse
                )
                stream.push(.start(partial: msg))
                stream.push(.toolCallEnd(contentIndex: 0, toolCall: toolCall, partial: msg))
                stream.push(.done(reason: .toolUse, message: msg))
                stream.end(msg)
            }
            return stream
        }

        let cappedAgent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                systemPrompt: "",
                model: makeTestModel(id: "mock-max-turns"),
                tools: [pingTool]
            ),
            streamFn: loopingStreamFn,
            sessionId: "max-turns-session",
            maxTurns: 2
        ))
        let cappedSession = NativeAgentDriver().wrap(agent: cappedAgent)
        let recordedEnds = NIOLockedValueBox<[RuntimeTurnEndInfo]>([])
        let unsub = cappedSession.subscribe { event in
            if case .turnEnd(let info) = event {
                recordedEnds.withLockedValue { $0.append(info) }
            }
        }
        defer { unsub() }

        try await cappedSession.sendPrompt("Loop forever")
        await cappedSession.close()

        let ends = recordedEnds.withLockedValue { $0 }
        #expect(ends.count == 1)
        let info = try #require(ends.first)
        #expect(info.stopReason == .error)
        #expect(info.reachedMaxTurns == true)
        #expect(info.failure == nil)
        #expect(info.errorMessage == "Maximum turn limit (2) reached")
        #expect(info.turns == 2)

        // 2. Real structured ProviderFailure is still preserved intact with `reachedMaxTurns == false`.
        let quotaFailure = ProviderFailure(
            message: "Rate limit exceeded",
            httpStatus: 429,
            providerCode: "rate_limit_exceeded",
            shouldRetry: false
        )
        let failingStreamFn: StreamFn = { model, _, _ in
            let stream = AssistantMessageStream()
            Task {
                let msg = AssistantMessage(
                    content: [],
                    api: model.api,
                    provider: model.provider,
                    model: model.id,
                    usage: Usage(),
                    stopReason: .error,
                    errorMessage: quotaFailure.message,
                    failure: quotaFailure
                )
                stream.push(.start(partial: msg))
                stream.push(.error(reason: .error, error: msg))
                stream.end(msg)
            }
            return stream
        }

        let failingAgent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                systemPrompt: "",
                model: makeTestModel(id: "mock-quota-fail"),
                tools: []
            ),
            streamFn: failingStreamFn,
            sessionId: "provider-failure-session",
            maxTurns: 5
        ))
        let failingSession = NativeAgentDriver().wrap(agent: failingAgent)
        let failureEnds = NIOLockedValueBox<[RuntimeTurnEndInfo]>([])
        let unsubFail = failingSession.subscribe { event in
            if case .turnEnd(let info) = event {
                failureEnds.withLockedValue { $0.append(info) }
            }
        }
        defer { unsubFail() }

        try await failingSession.sendPrompt("Trigger quota")
        await failingSession.close()

        let failInfo = try #require(failureEnds.withLockedValue { $0.first })
        #expect(failInfo.stopReason == .error)
        #expect(failInfo.reachedMaxTurns == false)
        #expect(failInfo.failure == quotaFailure)
        #expect(failInfo.errorMessage == "Rate limit exceeded")
    }

    @Test("Deterministic event-before-return ordering across 100 rapid native turns")
    func deterministicEventOrderingAcross100RapidTurns() async throws {
        let turnCounter = NIOLockedValueBox(0)
        let rapidStreamFn: StreamFn = { model, _, _ in
            let stream = AssistantMessageStream()
            let turn = turnCounter.withLockedValue { n -> Int in
                n += 1
                return n
            }
            Task {
                let text = "reply-\(turn)"
                let msg = AssistantMessage(
                    content: [.text(TextContent(text: text))],
                    api: model.api,
                    provider: model.provider,
                    model: model.id,
                    usage: Usage(input: 1, output: 1, totalTokens: 2),
                    stopReason: .stop
                )
                stream.push(.start(partial: msg))
                stream.push(.textStart(contentIndex: 0, partial: msg))
                stream.push(.textDelta(contentIndex: 0, delta: text, partial: msg))
                stream.push(.textEnd(contentIndex: 0, content: text, partial: msg))
                stream.push(.done(reason: .stop, message: msg))
                stream.end(msg)
            }
            return stream
        }

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                systemPrompt: "",
                model: makeTestModel(id: "rapid-model"),
                tools: []
            ),
            streamFn: rapidStreamFn,
            sessionId: "rapid-100"
        ))
        let session = NativeAgentDriver().wrap(agent: agent)

        // 1. Register synchronous-await subscriber with an async hop inside.
        let subTurnEndTexts = NIOLockedValueBox<[String]>([])
        let unsub = session.subscribe { event in
            await Task.yield()
            if case .turnEnd(let info) = event {
                subTurnEndTexts.withLockedValue { $0.append(info.finalText ?? "") }
            }
        }
        defer { unsub() }

        // 2. Start `events` AsyncThrowingStream consumer and synchronize deterministically
        // via a warmup turn (zero sleep flakiness under Linux CI load).
        let streamTurnEndTexts = NIOLockedValueBox<[String]>([])
        let warmupArrived = NIOLockedValueBox<CheckedContinuation<Void, Never>?>(nil)
        let warmupSeen = NIOLockedValueBox(false)
        let consumer = Task {
            for try await event in session.events {
                await Task.yield()
                if case .turnEnd(let info) = event {
                    let text = info.finalText ?? ""
                    streamTurnEndTexts.withLockedValue { $0.append(text) }
                    if text == "reply-1" {
                        let cont = warmupArrived.withLockedValue { box -> CheckedContinuation<Void, Never>? in
                            warmupSeen.withLockedValue { $0 = true }
                            let c = box
                            box = nil
                            return c
                        }
                        cont?.resume()
                    }
                }
            }
        }
        try await session.sendPrompt("prompt-warmup")
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let alreadySeen = warmupArrived.withLockedValue { box -> Bool in
                if warmupSeen.withLockedValue({ $0 }) { return true }
                box = cont
                return false
            }
            if alreadySeen { cont.resume() }
        }
        // Now the `events` consumer is guaranteed to be actively iterating.
        // Stress-test 100 consecutive rapid turns: immediately after EVERY `sendPrompt`
        // returns (zero sleep/yield!), BOTH `subscribe` AND `events` consumers MUST
        // already have processed that turn's `.turnEnd` in strict order!
        for i in 2...101 {
            try await session.sendPrompt("prompt-\(i)")

            let subSeen = subTurnEndTexts.withLockedValue { $0 }
            let streamSeen = streamTurnEndTexts.withLockedValue { $0 }
            #expect(subSeen.count == i, "subscribe missed turnEnd before return on turn \(i)")
            #expect(subSeen.last == "reply-\(i)")
            #expect(streamSeen.count == i, "events stream missed turnEnd before return on turn \(i)")
            #expect(streamSeen.last == "reply-\(i)")
        }

        await session.close()
        try await consumer.value

        // 3. Verify breaking out of `for try await event in session.events` on `.turnEnd`
        // does not deadlock, and calling `sendPrompt` with zero consumers does not deadlock.
        let singleAgent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                systemPrompt: "",
                model: makeTestModel(id: "single-model"),
                tools: []
            ),
            streamFn: rapidStreamFn,
            sessionId: "single-break"
        ))
        let singleSession = NativeAgentDriver().wrap(agent: singleAgent)
        // Zero consumers: must return promptly without deadlocking.
        try await singleSession.sendPrompt("no-consumer")

        // Break on the second `.turnEnd`: first turn guarantees consumer is iterating,
        // second turn triggers `break` and proves `drainEvents()` unblocks immediately.
        let breakCount = NIOLockedValueBox(0)
        let firstBreakTurnSeen = NIOLockedValueBox(false)
        let firstBreakTurnCont = NIOLockedValueBox<CheckedContinuation<Void, Never>?>(nil)
        let breakTask = Task {
            for try await event in singleSession.events {
                if case .turnEnd = event {
                    let count = breakCount.withLockedValue { c -> Int in
                        c += 1
                        return c
                    }
                    if count == 1 {
                        let cont = firstBreakTurnCont.withLockedValue { box -> CheckedContinuation<Void, Never>? in
                            firstBreakTurnSeen.withLockedValue { $0 = true }
                            let c = box
                            box = nil
                            return c
                        }
                        cont?.resume()
                    } else {
                        break
                    }
                }
            }
        }
        try await singleSession.sendPrompt("break-warmup")
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let done = firstBreakTurnCont.withLockedValue { box -> Bool in
                if firstBreakTurnSeen.withLockedValue({ $0 }) { return true }
                box = cont
                return false
            }
            if done { cont.resume() }
        }
        try await singleSession.sendPrompt("break-on-end")
        try await breakTask.value
        #expect(breakCount.withLockedValue { $0 } == 2)
        await singleSession.close()
    }

    @Test("NativeAgentSession.steer forwards images and audios both when idle and while streaming")
    func nativeSteerForwardsMedia() async throws {
        let seenUserMessages = NIOLockedValueBox<[UserMessage]>([])
        let (streamStarted, streamStartedCont) = AsyncStream.makeStream(of: Void.self)
        let (releaseFirstTurn, releaseFirstTurnCont) = AsyncStream.makeStream(of: Void.self)
        let turnCounter = NIOLockedValueBox(0)

        let slowTool = AgentTool(
            name: "pause_tool",
            label: "Pause",
            description: "Blocks until released",
            parameters: .object(["type": .string("object")]),
            execute: { _, _, _, _ in
                streamStartedCont.yield(())
                streamStartedCont.finish()
                for await _ in releaseFirstTurn { break }
                return AgentToolResult(content: [.text(TextContent(text: "resumed"))])
            }
        )

        let mockStreamFn: StreamFn = { model, context, _ in
            for msg in context.messages {
                if case .user(let u) = msg {
                    seenUserMessages.withLockedValue { list in
                        if !list.contains(u) { list.append(u) }
                    }
                }
            }
            let step = turnCounter.withLockedValue { c -> Int in
                c += 1
                return c
            }
            let stream = AssistantMessageStream()
            Task {
                if step == 1 {
                    let call = ToolCall(id: "p1", name: "pause_tool", arguments: .object([:]))
                    let msg = AssistantMessage(
                        content: [.toolCall(call)],
                        api: model.api,
                        provider: model.provider,
                        model: model.id,
                        stopReason: .toolUse
                    )
                    stream.push(.start(partial: msg))
                    stream.push(.done(reason: .toolUse, message: msg))
                    stream.end(msg)
                } else {
                    let msg = AssistantMessage(
                        content: [.text(TextContent(text: "ok-\(step)"))],
                        api: model.api,
                        provider: model.provider,
                        model: model.id,
                        stopReason: .stop
                    )
                    stream.push(.start(partial: msg))
                    stream.push(.done(reason: .stop, message: msg))
                    stream.end(msg)
                }
            }
            return stream
        }

        let driver = NativeAgentDriver(
            modelResolver: { id in makeTestModel(id: id) },
            agentFactory: { config, model in
                Agent(options: AgentOptions(
                    initialState: AgentInitialState(
                        systemPrompt: config.systemPrompt ?? "",
                        model: model,
                        tools: config.tools
                    ),
                    streamFn: mockStreamFn,
                    sessionId: config.sessionId,
                    cwd: config.cwd
                ))
            }
        )

        let session = try await driver.openSession(RuntimeSessionConfig(
            sessionId: "native-media-steer",
            cwd: FileManager.default.temporaryDirectory.path,
            model: "mock-v1",
            tools: [slowTool]
        ))

        let img = ImageContent(data: "iVBORw0KGgo=", mimeType: "image/png")
        let audio = AudioContent(data: "UklGRg==", mimeType: "audio/wav")

        // 1. Mid-turn steer while streaming forwards images & audios.
        let running = Task { try await session.sendPrompt("start") }
        for await _ in streamStarted { break }
        try await session.steer("mid-turn media", options: RuntimePromptOptions(images: [img], audios: [audio]))
        releaseFirstTurnCont.yield(())
        releaseFirstTurnCont.finish()
        try await running.value

        // 2. Idle steer also forwards images & audios.
        try await session.steer("idle media", options: RuntimePromptOptions(images: [img], audios: [audio]))
        await session.close()

        let users = seenUserMessages.withLockedValue { $0 }
        let midTurn = try #require(users.first { user in
            user.content.contains { block in
                if case .text(let t) = block { return t.text == "mid-turn media" }
                return false
            }
        })
        #expect(midTurn.content.contains(.image(img)))
        #expect(midTurn.content.contains(.audio(audio)))

        let idleTurn = try #require(users.first { user in
            user.content.contains { block in
                if case .text(let t) = block { return t.text == "idle media" }
                return false
            }
        })
        #expect(idleTurn.content.contains(.image(img)))
        #expect(idleTurn.content.contains(.audio(audio)))
    }
}
