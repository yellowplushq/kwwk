import Foundation
import KWWKAI
import Testing
@testable import KWWKAgent

@Suite("ToolExecutionPolicy scheduling")
struct ToolExecutionPolicyTests {

    @Test("tools sharing a static serial lane run in emission order without blocking parallel siblings")
    func serialLaneOrdersSameLaneAndAllowsParallelSiblings() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        faux.setResponses([
            .message(fauxAssistantMessage(
                blocks: [
                    fauxToolCall(name: "confirm_action", arguments: [:], id: "draft-1"),
                    fauxToolCall(name: "send_message", arguments: [:], id: "send-2"),
                    fauxToolCall(name: "read_file", arguments: [:], id: "read-3"),
                    fauxToolCall(name: "set_status", arguments: [:], id: "status-4"),
                ],
                stopReason: .toolUse
            )),
            .message(fauxAssistantMessage("done")),
        ])

        let tracker = ExecutionOverlapTracker()
        let resolveDraft = AgentTool(
            name: "confirm_action",
            label: "resolve draft",
            description: "resolve draft",
            parameters: ["type": "object"],
            executionPolicy: .serial(lane: "outbound"),
            execute: { id, _, _, _ in
                await tracker.enter(id, lane: "outbound")
                try await Task.sleep(nanoseconds: 140_000_000)
                await tracker.exit(id, lane: "outbound")
                return AgentToolResult(content: [.text(TextContent(text: "resolved"))])
            }
        )
        let sendMessage = AgentTool(
            name: "send_message",
            label: "send message",
            description: "send message",
            parameters: ["type": "object"],
            executionPolicy: .serial(lane: "outbound"),
            execute: { id, _, _, _ in
                await tracker.enter(id, lane: "outbound")
                try await Task.sleep(nanoseconds: 20_000_000)
                await tracker.exit(id, lane: "outbound")
                return AgentToolResult(content: [.text(TextContent(text: "sent"))])
            }
        )
        let readFile = AgentTool(
            name: "read_file",
            label: "read file",
            description: "parallel read",
            parameters: ["type": "object"],
            execute: { id, _, _, _ in
                await tracker.enter(id, lane: nil)
                try await Task.sleep(nanoseconds: 40_000_000)
                await tracker.exit(id, lane: nil)
                return AgentToolResult(content: [.text(TextContent(text: "file"))])
            }
        )
        let setStatus = AgentTool(
            name: "set_status",
            label: "set status",
            description: "distinct serial lane",
            parameters: ["type": "object"],
            executionPolicy: .serial(lane: "status"),
            execute: { id, _, _, _ in
                await tracker.enter(id, lane: "status")
                try await Task.sleep(nanoseconds: 40_000_000)
                await tracker.exit(id, lane: "status")
                return AgentToolResult(content: [.text(TextContent(text: "status"))])
            }
        )

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: faux.getModel(),
                tools: [resolveDraft, sendMessage, readFile, setStatus]
            ),
            toolExecution: .parallel
        ))

        try await agent.prompt("send draft and message in order")

        let log = await tracker.events()
        // Same-lane calls must never overlap and must respect emission order.
        #expect(await tracker.maxOverlap(forLane: "outbound") == 1)
        let draftEnd = try #require(log.firstIndex(of: "end:draft-1"))
        let sendStart = try #require(log.firstIndex(of: "start:send-2"))
        #expect(draftEnd < sendStart)

        // Parallel and distinct-lane siblings ran while draft-1 was still in flight.
        let readStart = try #require(log.firstIndex(of: "start:read-3"))
        let statusStart = try #require(log.firstIndex(of: "start:status-4"))
        #expect(readStart < draftEnd)
        #expect(statusStart < draftEnd)

        // Model-visible tool results keep the original emission order.
        let resultIds = toolResultMessages(in: agent.state.messages).map(\.toolCallId)
        #expect(resultIds == ["draft-1", "send-2", "read-3", "status-4"])
    }

    @Test("exclusive tool acts as an emission-order barrier between concurrent waves")
    func exclusiveToolCreatesWaveBarrier() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        faux.setResponses([
            .message(fauxAssistantMessage(
                blocks: [
                    fauxToolCall(name: "fast", arguments: [:], id: "p1"),
                    fauxToolCall(name: "fast", arguments: [:], id: "p2"),
                    fauxToolCall(name: "barrier", arguments: [:], id: "e1"),
                    fauxToolCall(name: "fast", arguments: [:], id: "p3"),
                    fauxToolCall(name: "fast", arguments: [:], id: "p4"),
                ],
                stopReason: .toolUse
            )),
            .message(fauxAssistantMessage("done")),
        ])

        let tracker = ExecutionOverlapTracker()
        let fast = AgentTool(
            name: "fast",
            label: "fast",
            description: "parallel tool",
            parameters: ["type": "object"],
            execute: { id, _, _, _ in
                await tracker.enter(id, lane: nil)
                try await Task.sleep(nanoseconds: 60_000_000)
                await tracker.exit(id, lane: nil)
                return AgentToolResult(content: [.text(TextContent(text: id))])
            }
        )
        let barrier = AgentTool(
            name: "barrier",
            label: "barrier",
            description: "exclusive tool",
            parameters: ["type": "object"],
            executionPolicy: .exclusive,
            execute: { id, _, _, _ in
                await tracker.enter(id, lane: nil)
                let concurrent = await tracker.currentActiveCount()
                #expect(concurrent == 1)
                try await Task.sleep(nanoseconds: 40_000_000)
                await tracker.exit(id, lane: nil)
                return AgentToolResult(content: [.text(TextContent(text: "barrier"))])
            }
        )

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: faux.getModel(),
                tools: [fast, barrier]
            ),
            toolExecution: .parallel
        ))

        try await agent.prompt("wave barrier")

        let log = await tracker.events()
        let p1End = try #require(log.firstIndex(of: "end:p1"))
        let p2End = try #require(log.firstIndex(of: "end:p2"))
        let e1Start = try #require(log.firstIndex(of: "start:e1"))
        let e1End = try #require(log.firstIndex(of: "end:e1"))
        let p3Start = try #require(log.firstIndex(of: "start:p3"))
        let p4Start = try #require(log.firstIndex(of: "start:p4"))

        #expect(p1End < e1Start)
        #expect(p2End < e1Start)
        #expect(e1End < p3Start)
        #expect(e1End < p4Start)
        #expect(await tracker.maxTotalActive() >= 2)
        #expect(toolResultMessages(in: agent.state.messages).map(\.toolCallId) == ["p1", "p2", "e1", "p3", "p4"])
    }

    @Test("deferred task_poll skips waiting when an earlier sibling fails")
    func deferredTaskPollSkipsOnEarlierError() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        let manager = BackgroundTaskManager()
        let (taskId, _) = await manager.spawn(runner: NeverFinishingTestRunner(), sessionId: "s-err")
        defer { Task { await manager.killAll(sessionId: nil) } }

        faux.setResponses([
            .message(fauxAssistantMessage(
                blocks: [
                    fauxToolCall(name: "send", arguments: [:], id: "send-fail"),
                    fauxToolCall(
                        name: "task_poll",
                        arguments: .object([
                            "task_ids": .array([.string(taskId)]),
                            "timeout_seconds": .int(300),
                        ]),
                        id: "poll-skip"
                    ),
                ],
                stopReason: .toolUse
            )),
            .message(fauxAssistantMessage("handled error")),
        ])

        let failingSend = AgentTool(
            name: "send",
            label: "send",
            description: "fails",
            parameters: ["type": "object"],
            execute: { _, _, _, _ in
                throw PolicyTestError.failedSend
            }
        )
        let pollTool = createTaskPollTool(manager: manager, sessionId: "s-err")

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: faux.getModel(),
                tools: [failingSend, pollTool]
            ),
            toolExecution: .parallel
        ))

        let startedAt = Date()
        try await agent.prompt("send then poll")

        // A poll that was not skipped waits its full 300s (`taskPollMaxTimeoutSeconds`);
        // the result details below prove the skip. This bound only catches
        // that wait, so it leaves room for a loaded runner: 1.5s failed at
        // 4.6s when parallel suites starved the cooperative pool on CI.
        #expect(Date().timeIntervalSince(startedAt) < 60)
        let results = toolResultMessages(in: agent.state.messages)
        #expect(results.map(\.toolCallId) == ["send-fail", "poll-skip"])
        #expect(results[0].isError == true)
        #expect(results[1].isError == false)
        #expect(results[1].details?["skipped"] == .bool(true))
        #expect(resultText(results[1]).contains("Skipped task_poll"))
    }

    @Test("deferred task_poll skips waiting when an earlier sibling sets interruptsDeferredTools")
    func deferredTaskPollSkipsOnInterruption() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        let manager = BackgroundTaskManager()
        let (taskId, _) = await manager.spawn(runner: NeverFinishingTestRunner(), sessionId: "s-held")
        defer { Task { await manager.killAll(sessionId: nil) } }

        faux.setResponses([
            .message(fauxAssistantMessage(
                blocks: [
                    fauxToolCall(name: "send_message", arguments: [:], id: "held-send"),
                    fauxToolCall(
                        name: "task_poll",
                        arguments: .object([
                            "task_ids": .array([.string(taskId)]),
                            "timeout_seconds": .int(300),
                        ]),
                        id: "poll-after-held"
                    ),
                ],
                stopReason: .toolUse
            )),
            .message(fauxAssistantMessage("handled approval gate")),
        ])

        let heldSend = AgentTool(
            name: "send_message",
            label: "send message",
            description: "holds draft on unread",
            parameters: ["type": "object"],
            executionPolicy: .serial(lane: "outbound"),
            execute: { _, _, _, _ in
                AgentToolResult(
                    content: [.text(TextContent(text: "Message held as draft due to unread messages."))],
                    details: ["status": .string("held")],
                    interruptsDeferredTools: true
                )
            }
        )
        let pollTool = createTaskPollTool(manager: manager, sessionId: "s-held")

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: faux.getModel(),
                tools: [heldSend, pollTool]
            ),
            toolExecution: .parallel
        ))

        let startedAt = Date()
        try await agent.prompt("send held message then poll")

        // A poll that was not skipped waits its full 300s (`taskPollMaxTimeoutSeconds`);
        // the result details below prove the skip. This bound only catches
        // that wait, so it leaves room for a loaded runner: 1.5s failed at
        // 4.6s when parallel suites starved the cooperative pool on CI.
        #expect(Date().timeIntervalSince(startedAt) < 60)
        let results = toolResultMessages(in: agent.state.messages)
        #expect(results.map(\.toolCallId) == ["held-send", "poll-after-held"])
        #expect(results[0].isError == false)
        #expect(results[1].isError == false)
        #expect(results[1].details?["skipped"] == .bool(true))
    }

    @Test("afterToolCall can mark a normal result as interrupting deferred tools")
    func afterToolCallHookCanInterruptDeferredTools() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        faux.setResponses([
            .message(fauxAssistantMessage(
                blocks: [
                    fauxToolCall(name: "normal", arguments: [:], id: "n1"),
                    fauxToolCall(name: "deferred_skip", arguments: [:], id: "d1"),
                    fauxToolCall(name: "deferred_run", arguments: [:], id: "d2"),
                ],
                stopReason: .toolUse
            )),
            .message(fauxAssistantMessage("done")),
        ])

        let tracker = ExecutionOverlapTracker()
        let normal = AgentTool(
            name: "normal",
            label: "normal",
            description: "normal",
            parameters: ["type": "object"],
            execute: { id, _, _, _ in
                await tracker.enter(id, lane: nil)
                await tracker.exit(id, lane: nil)
                return AgentToolResult(content: [.text(TextContent(text: "ok"))])
            }
        )
        let deferredSkip = AgentTool(
            name: "deferred_skip",
            label: "deferred_skip",
            description: "deferred skip",
            parameters: ["type": "object"],
            executionPolicy: .afterOthers(onEarlierInterruption: .skip),
            execute: { id, _, _, _ in
                await tracker.enter(id, lane: nil)
                await tracker.exit(id, lane: nil)
                return AgentToolResult(content: [.text(TextContent(text: "should not run"))])
            }
        )
        let deferredRun = AgentTool(
            name: "deferred_run",
            label: "deferred_run",
            description: "deferred run",
            parameters: ["type": "object"],
            executionPolicy: .afterOthers(onEarlierInterruption: .run),
            execute: { id, _, _, _ in
                await tracker.enter(id, lane: nil)
                await tracker.exit(id, lane: nil)
                return AgentToolResult(content: [.text(TextContent(text: "still ran"))])
            }
        )

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: faux.getModel(),
                tools: [normal, deferredSkip, deferredRun]
            ),
            toolExecution: .parallel,
            afterToolCall: { ctx, _ in
                ctx.toolCall.id == "n1" ? AfterToolCallResult(interruptsDeferredTools: true) : nil
            }
        ))

        try await agent.prompt("hook interruption")

        let events = await tracker.events()
        #expect(events.contains("start:n1"))
        #expect(!events.contains("start:d1"))
        #expect(events.contains("start:d2"))

        let results = toolResultMessages(in: agent.state.messages)
        #expect(results.map(\.toolCallId) == ["n1", "d1", "d2"])
        #expect(results[1].details?["skipped"] == .bool(true))
        #expect(resultText(results[2]) == "still ran")
    }

    @Test("multiple singleInTurn calls reject only themselves and let normal siblings succeed")
    func multipleSingleInTurnCallsDoNotRejectUnrelatedSiblings() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        let manager = BackgroundTaskManager()
        let (firstId, _) = await manager.spawn(runner: NeverFinishingTestRunner(), sessionId: "s-dup")
        let (secondId, _) = await manager.spawn(runner: NeverFinishingTestRunner(), sessionId: "s-dup")
        defer { Task { await manager.killAll(sessionId: nil) } }

        faux.setResponses([
            .message(fauxAssistantMessage(
                blocks: [
                    fauxToolCall(name: "send", arguments: [:], id: "send-ok"),
                    fauxToolCall(name: "task_poll", arguments: ["task_ids": .array([.string(firstId)])], id: "p1"),
                    fauxToolCall(name: "task_poll", arguments: ["task_ids": .array([.string(secondId)])], id: "p2"),
                ],
                stopReason: .toolUse
            )),
            .message(fauxAssistantMessage("recovered")),
        ])

        let send = AgentTool(
            name: "send",
            label: "send",
            description: "normal tool",
            parameters: ["type": "object"],
            execute: { _, _, _, _ in
                AgentToolResult(content: [.text(TextContent(text: "message delivered"))])
            }
        )
        let pollTool = createTaskPollTool(manager: manager, sessionId: "s-dup")

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: faux.getModel(),
                tools: [send, pollTool]
            ),
            toolExecution: .parallel
        ))

        let startedAt = Date()
        try await agent.prompt("send plus two polls")

        // A poll that was not skipped waits its full 300s (`taskPollMaxTimeoutSeconds`);
        // the result details below prove the skip. This bound only catches
        // that wait, so it leaves room for a loaded runner: 1.5s failed at
        // 4.6s when parallel suites starved the cooperative pool on CI.
        #expect(Date().timeIntervalSince(startedAt) < 60)
        let results = toolResultMessages(in: agent.state.messages)
        #expect(results.map(\.toolCallId) == ["send-ok", "p1", "p2"])
        #expect(results[0].isError == false)
        #expect(resultText(results[0]) == "message delivered")
        #expect(results[1].isError == true)
        #expect(results[2].isError == true)
        #expect(resultText(results[1]).contains("Multiple task_poll calls"))
        #expect(resultText(results[2]).contains("Multiple task_poll calls"))
    }

    @Test("sequential mode still defers afterOthers tools and publishes normal results before deferred")
    func sequentialModeHonorsAfterOthersPhase() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        faux.setResponses([
            .message(fauxAssistantMessage(
                blocks: [
                    fauxToolCall(name: "deferred", arguments: [:], id: "d1"),
                    fauxToolCall(name: "first", arguments: [:], id: "n1"),
                    fauxToolCall(name: "second", arguments: [:], id: "n2"),
                ],
                stopReason: .toolUse
            )),
            .message(fauxAssistantMessage("done")),
        ])

        let tracker = ExecutionOverlapTracker()
        func makeTool(_ name: String, policy: ToolExecutionPolicy = .default) -> AgentTool {
            AgentTool(
                name: name,
                label: name,
                description: name,
                parameters: ["type": "object"],
                executionPolicy: policy,
                execute: { id, _, _, _ in
                    await tracker.enter(id, lane: nil)
                    await tracker.exit(id, lane: nil)
                    return AgentToolResult(content: [.text(TextContent(text: id))])
                }
            )
        }

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: faux.getModel(),
                tools: [
                    makeTool("deferred", policy: .afterOthers()),
                    makeTool("first"),
                    makeTool("second"),
                ]
            ),
            toolExecution: .sequential
        ))

        try await agent.prompt("sequential deferred")

        #expect(await tracker.events() == ["start:n1", "end:n1", "start:n2", "end:n2", "start:d1", "end:d1"])
        #expect(toolResultMessages(in: agent.state.messages).map(\.toolCallId) == ["n1", "n2", "d1"])
    }

    @Test("task_poll batched with multiple non-blocking siblings executes siblings first then polls cleanly")
    func taskPollWithMultipleNonBlockingSiblingsSucceeds() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        let manager = BackgroundTaskManager()
        let (taskId, _) = await manager.spawn(
            runner: ImmediateDoneTestRunner(),
            sessionId: "s-batch-ok"
        )
        defer { Task { await manager.killAll(sessionId: nil) } }

        faux.setResponses([
            .message(fauxAssistantMessage(
                blocks: [
                    fauxToolCall(name: "bot_set_agent_status", arguments: [:], id: "status-1"),
                    fauxToolCall(
                        name: "task_poll",
                        arguments: .object([
                            "task_ids": .array([.string(taskId)]),
                            "timeout_seconds": .int(30),
                        ]),
                        id: "poll-2"
                    ),
                    fauxToolCall(name: "bot_react_message", arguments: [:], id: "react-3"),
                    fauxToolCall(name: "read", arguments: [:], id: "read-4"),
                ],
                stopReason: .toolUse
            )),
            .message(fauxAssistantMessage("all succeeded")),
        ])

        let tracker = ExecutionOverlapTracker()
        func makeSibling(_ name: String) -> AgentTool {
            AgentTool(
                name: name,
                label: name,
                description: name,
                parameters: ["type": "object"],
                execute: { id, _, _, _ in
                    await tracker.enter(id, lane: nil)
                    try await Task.sleep(nanoseconds: 20_000_000)
                    await tracker.exit(id, lane: nil)
                    return AgentToolResult(content: [.text(TextContent(text: "\(name)-ok"))])
                }
            )
        }
        var pollTool = createTaskPollTool(manager: manager, sessionId: "s-batch-ok")
        let basePoll = pollTool.execute
        pollTool.execute = { id, args, cancellation, onUpdate in
            await tracker.enter(id, lane: nil)
            let res = try await basePoll(id, args, cancellation, onUpdate)
            await tracker.exit(id, lane: nil)
            return res
        }

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: faux.getModel(),
                tools: [
                    makeSibling("bot_set_agent_status"),
                    makeSibling("bot_react_message"),
                    makeSibling("read"),
                    pollTool,
                ]
            ),
            toolExecution: .parallel
        ))

        try await agent.prompt("update status, react, read, and poll")

        let events = await tracker.events()
        let pollStart = try #require(events.firstIndex(of: "start:poll-2"))
        for siblingId in ["status-1", "react-3", "read-4"] {
            let siblingEnd = try #require(events.firstIndex(of: "end:\(siblingId)"))
            #expect(siblingEnd < pollStart, "sibling \(siblingId) must finish before deferred task_poll starts")
        }

        let results = toolResultMessages(in: agent.state.messages)
        #expect(results.map(\.toolCallId) == ["status-1", "react-3", "read-4", "poll-2"])
        #expect(results.allSatisfy { !$0.isError })
        #expect(resultText(results[0]) == "bot_set_agent_status-ok")
        #expect(resultText(results[1]) == "bot_react_message-ok")
        #expect(resultText(results[2]) == "read-ok")
        #expect(resultText(results[3]).contains(taskId))
    }

    @Test("Cursor inline exec serializes calls sharing a static lane")
    func cursorInlineSerializesSameLane() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        let tracker = ExecutionOverlapTracker()
        let calls = [
            ToolCall(id: "c1", name: "send_message", arguments: [:], cursorExecResolved: true),
            ToolCall(id: "c2", name: "send_message", arguments: [:], cursorExecResolved: true),
        ]
        let streamFn: StreamFn = { model, _, options in
            guard let bridge = options?.cursorExecBridge else {
                throw PolicyTestError.missingBridge
            }
            let message = AssistantMessage(
                content: calls.map(AssistantBlock.toolCall),
                api: model.api,
                provider: model.provider,
                model: model.id,
                stopReason: .stop
            )
            let pair = AssistantMessageStream.makeStream()
            Task {
                pair.continuation.push(.start(partial: message))
                async let first = bridge.execute(calls[0])
                async let second = bridge.execute(calls[1])
                _ = await (first, second)
                pair.continuation.push(.done(reason: .stop, message: message))
                pair.continuation.end(message)
            }
            return pair.stream
        }

        let send = AgentTool(
            name: "send_message",
            label: "send message",
            description: "serial lane",
            parameters: ["type": "object"],
            executionPolicy: .serial(lane: "outbound"),
            execute: { id, _, _, _ in
                await tracker.enter(id, lane: "outbound")
                try await Task.sleep(nanoseconds: 80_000_000)
                await tracker.exit(id, lane: "outbound")
                return AgentToolResult(content: [.text(TextContent(text: id))])
            }
        )

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: faux.getModel(), tools: [send]),
            streamFn: streamFn,
            cwd: "/tmp"
        ))

        try await agent.prompt("inline serial lane")

        #expect(await tracker.maxOverlap(forLane: "outbound") == 1)
        let results = toolResultMessages(in: agent.state.messages)
        #expect(results.count == 2)
        #expect(results.allSatisfy { !$0.isError })
    }

    @Test("completed normal sibling toolResult is emitted and persisted to JSONL before deferred task_poll finishes")
    func normalSiblingToolResultPersistsBeforeDeferredPollCompletes() async throws {
        for mode in [ToolExecutionMode.parallel, .sequential] {
            let faux = await registerFauxProvider()
            defer { faux.unregister() }

            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("kwwk-early-persist-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = SessionStore(directory: dir)
            let sessionId = "early-persist-\(mode.rawValue)"
            let recorder = SessionRecorder(store: store, sessionId: sessionId, cwd: dir.path)

            faux.setResponses([
                .message(fauxAssistantMessage(
                    blocks: [
                        fauxToolCall(name: "send_message", arguments: [:], id: "normal-send"),
                        fauxToolCall(name: "slow_poll", arguments: [:], id: "deferred-poll"),
                    ],
                    stopReason: .toolUse
                )),
                .message(fauxAssistantMessage("done")),
            ])

            let (pollStartedStream, pollStartedCont) = AsyncStream.makeStream(of: Void.self)
            let (releasePollStream, releasePollCont) = AsyncStream.makeStream(of: Void.self)

            let sendTool = AgentTool(
                name: "send_message",
                label: "send_message",
                description: "fast normal tool",
                parameters: ["type": "object"],
                execute: { _, _, _, _ in
                    AgentToolResult(content: [.text(TextContent(text: "delivered-before-poll"))])
                }
            )
            let slowPoll = AgentTool(
                name: "slow_poll",
                label: "slow_poll",
                description: "blocking deferred tool",
                parameters: ["type": "object"],
                executionPolicy: .afterOthers(),
                execute: { _, _, _, _ in
                    pollStartedCont.yield(())
                    pollStartedCont.finish()
                    for await _ in releasePollStream { break }
                    return AgentToolResult(content: [.text(TextContent(text: "poll-finished"))])
                }
            )

            let agent = Agent(options: AgentOptions(
                initialState: AgentInitialState(
                    model: faux.getModel(),
                    tools: [sendTool, slowPoll]
                ),
                toolExecution: mode
            ))
            let unsubscribe = recorder.attach(to: agent)
            defer { unsubscribe() }

            let promptTask = Task {
                try await agent.prompt("send then block in poll")
            }

            // Wait until the deferred `slow_poll` has started blocking.
            // Because `SessionRecorder.attach` awaits `flush` inside the `.messageEnd`
            // listener before `afterOthers` begins, `normal-send` is ALREADY in
            // `agent.state.messages` AND persisted on disk in `.jsonl`!
            for await _ in pollStartedStream { break }

            let inMemoryIds = toolResultMessages(in: agent.state.messages).map(\.toolCallId)
            #expect(inMemoryIds == ["normal-send"])

            let loadedMidTurn = try await store.load(id: sessionId)
            let persistedMidTurnIds = toolResultMessages(in: loadedMidTurn.messages).map(\.toolCallId)
            #expect(persistedMidTurnIds == ["normal-send"])

            // Release the blocking deferred tool and finish the turn cleanly.
            releasePollCont.yield(())
            releasePollCont.finish()
            try await promptTask.value

            let loadedFinal = try await store.load(id: sessionId)
            let persistedFinalIds = toolResultMessages(in: loadedFinal.messages).map(\.toolCallId)
            #expect(persistedFinalIds == ["normal-send", "deferred-poll"])
        }
    }
}

private actor ExecutionOverlapTracker {
    private var log: [String] = []
    private var activeTotal = 0
    private var peakTotal = 0
    private var activeByLane: [String: Int] = [:]
    private var peakByLane: [String: Int] = [:]

    func enter(_ id: String, lane: String?) {
        log.append("start:\(id)")
        activeTotal += 1
        peakTotal = max(peakTotal, activeTotal)
        if let lane {
            let count = (activeByLane[lane] ?? 0) + 1
            activeByLane[lane] = count
            peakByLane[lane] = max(peakByLane[lane] ?? 0, count)
        }
    }

    func exit(_ id: String, lane: String?) {
        log.append("end:\(id)")
        activeTotal = max(0, activeTotal - 1)
        if let lane {
            activeByLane[lane] = max(0, (activeByLane[lane] ?? 1) - 1)
        }
    }

    func events() -> [String] { log }
    func currentActiveCount() -> Int { activeTotal }
    func maxTotalActive() -> Int { peakTotal }
    func maxOverlap(forLane lane: String) -> Int { peakByLane[lane] ?? 0 }
}

private struct NeverFinishingTestRunner: BackgroundTaskRunner {
    let spec = BackgroundTaskSpec(
        kind: "test",
        label: "never",
        description: nil,
        hardTimeoutSeconds: 3_600
    )

    func run(
        taskId _: String,
        outputFile _: URL,
        cancellation _: CancellationHandle,
        onDone _: @escaping @Sendable (BackgroundTaskOutcome) -> Void
    ) {}
}

private struct ImmediateDoneTestRunner: BackgroundTaskRunner {
    let spec = BackgroundTaskSpec(
        kind: "test",
        label: "done",
        description: nil,
        hardTimeoutSeconds: 60
    )

    func run(
        taskId _: String,
        outputFile _: URL,
        cancellation _: CancellationHandle,
        onDone: @escaping @Sendable (BackgroundTaskOutcome) -> Void
    ) {
        onDone(BackgroundTaskOutcome(success: true, summary: "done", details: nil, errorMessage: nil))
    }
}

private enum PolicyTestError: Error {
    case failedSend
    case missingBridge
}

private func toolResultMessages(in messages: [Message]) -> [ToolResultMessage] {
    messages.compactMap { message in
        guard case .toolResult(let result) = message else { return nil }
        return result
    }
}

private func resultText(_ result: ToolResultMessage) -> String {
    result.content.compactMap { block -> String? in
        guard case .text(let text) = block else { return nil }
        return text.text
    }.joined(separator: "\n")
}
