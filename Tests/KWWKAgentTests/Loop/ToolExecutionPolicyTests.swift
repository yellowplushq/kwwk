import Foundation
import KWWKAI
import NIOConcurrencyHelpers
import Testing
@testable import KWWKAgent

@Suite("ToolExecutionPolicy FIFO concurrency and runtime task_poll wake")
struct ToolExecutionPolicyTests {

    @Test("different tools sharing a serial lane acquire the lock FIFO without blocking parallel or other-lane siblings")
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
        #expect(await tracker.maxOverlap(forLane: "outbound") == 1)
        let draftEnd = try #require(log.firstIndex(of: "end:draft-1"))
        let sendStart = try #require(log.firstIndex(of: "start:send-2"))
        #expect(draftEnd < sendStart)

        let readStart = try #require(log.firstIndex(of: "start:read-3"))
        let statusStart = try #require(log.firstIndex(of: "start:status-4"))
        #expect(readStart < draftEnd)
        #expect(statusStart < draftEnd)

        let resultIds = toolResultMessages(in: agent.state.messages).map(\.toolCallId)
        #expect(resultIds == ["draft-1", "send-2", "read-3", "status-4"])
    }

    @Test("sequential mode strictly follows model emission order with zero reordering")
    func sequentialModeNeverReorders() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        let manager = BackgroundTaskManager()
        let (taskId, _) = await manager.spawn(runner: ImmediateDoneTestRunner(), sessionId: "s-seq")
        defer { Task { await manager.killAll(sessionId: nil) } }
        try await Task.sleep(nanoseconds: 50_000_000)

        faux.setResponses([
            .message(fauxAssistantMessage(
                blocks: [
                    fauxToolCall(name: "task_poll", arguments: ["task_ids": .array([.string(taskId)])], id: "poll-1"),
                    fauxToolCall(name: "after_tool", arguments: [:], id: "after-2"),
                ],
                stopReason: .toolUse
            )),
            .message(fauxAssistantMessage("done")),
        ])

        let tracker = ExecutionOverlapTracker()
        let afterTool = AgentTool(
            name: "after_tool",
            label: "after",
            description: "after",
            parameters: ["type": "object"],
            execute: { id, _, _, _ in
                await tracker.enter(id, lane: nil)
                await tracker.exit(id, lane: nil)
                return AgentToolResult(content: [.text(TextContent(text: "after"))])
            }
        )

        let taskTools = createTaskTools(manager: manager, sessionId: "s-seq")
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: faux.getModel(),
                tools: taskTools + [afterTool]
            ),
            toolExecution: .sequential
        ))

        let endedOrder = NIOLockedValueBox<[String]>([])
        let unsub = agent.subscribe { event, _ in
            if case .toolExecutionEnd(let id, _, _, _) = event {
                endedOrder.withLockedValue { $0.append(id) }
            }
        }
        defer { unsub() }

        try await agent.prompt("poll then after")

        #expect(endedOrder.withLockedValue { $0 } == ["poll-1", "after-2"])
        #expect(toolResultMessages(in: agent.state.messages).map(\.toolCallId) == ["poll-1", "after-2"])
    }

    @Test("task_poll waits normally when siblings succeed in the same batch (status + send + task_poll)")
    func taskPollCompletesWhenSiblingsSucceed() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        let manager = BackgroundTaskManager()
        let (taskId, _) = await manager.spawn(runner: DelayedDoneTestRunner(delayNs: 180_000_000), sessionId: "s-ok")
        defer { Task { await manager.killAll(sessionId: nil) } }

        faux.setResponses([
            .message(fauxAssistantMessage(
                blocks: [
                    fauxToolCall(name: "set_status", arguments: [:], id: "s1"),
                    fauxToolCall(name: "send_msg", arguments: [:], id: "m1"),
                    fauxToolCall(name: "task_poll", arguments: [
                        "task_ids": .array([.string(taskId)]),
                        "timeout_seconds": .int(5),
                    ], id: "p1"),
                ],
                stopReason: .toolUse
            )),
            .message(fauxAssistantMessage("done")),
        ])

        let setStatus = AgentTool(
            name: "set_status",
            label: "status",
            description: "status",
            parameters: ["type": "object"],
            executionPolicy: .serial(lane: "imStatus"),
            execute: { _, _, _, _ in
                AgentToolResult(content: [.text(TextContent(text: "ok"))])
            }
        )
        let sendMsg = AgentTool(
            name: "send_msg",
            label: "send",
            description: "send",
            parameters: ["type": "object"],
            executionPolicy: .serial(lane: "imOutbound"),
            execute: { _, _, _, _ in
                AgentToolResult(content: [.text(TextContent(text: "sent"))])
            }
        )

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: faux.getModel(),
                tools: [setStatus, sendMsg] + createTaskTools(manager: manager, sessionId: "s-ok")
            ),
            toolExecution: .parallel
        ))

        try await agent.prompt("notify and wait")

        let results = toolResultMessages(in: agent.state.messages)
        #expect(results.map(\.toolCallId) == ["s1", "m1", "p1"])
        let pollResult = try #require(results.first { $0.toolCallId == "p1" })
        #expect(!pollResult.isError)
        #expect(resultText(pollResult).contains("completed"))
    }

    @Test("task_poll wakes promptly when a sibling fails instead of blocking until timeout")
    func taskPollWakesOnSiblingError() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        let manager = BackgroundTaskManager()
        let (taskId, _) = await manager.spawn(runner: NeverFinishingTestRunner(), sessionId: "s-err")
        defer { Task { await manager.killAll(sessionId: nil) } }

        faux.setResponses([
            .message(fauxAssistantMessage(
                blocks: [
                    fauxToolCall(name: "failing_bash", arguments: [:], id: "b1"),
                    fauxToolCall(name: "task_poll", arguments: [
                        "task_ids": .array([.string(taskId)]),
                        "timeout_seconds": .int(30),
                    ], id: "p1"),
                ],
                stopReason: .toolUse
            )),
            .message(fauxAssistantMessage("handled error")),
        ])

        let failingBash = AgentTool(
            name: "failing_bash",
            label: "bash",
            description: "fails",
            parameters: ["type": "object"],
            execute: { _, _, _, _ in
                try await Task.sleep(nanoseconds: 80_000_000)
                throw PolicyTestError.failedSend
            }
        )

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: faux.getModel(),
                tools: [failingBash] + createTaskTools(manager: manager, sessionId: "s-err")
            ),
            toolExecution: .parallel
        ))

        let started = Date()
        try await agent.prompt("run and wait")
        let elapsed = Date().timeIntervalSince(started)

        #expect(elapsed < 15.0)
        let results = toolResultMessages(in: agent.state.messages)
        #expect(results.map(\.toolCallId) == ["b1", "p1"])
        let pollResult = try #require(results.first { $0.toolCallId == "p1" })
        #expect(!pollResult.isError)
        #expect(resultText(pollResult).contains("interrupted"))
    }

    @Test("task_poll wakes promptly when a sibling returns a held draft")
    func taskPollWakesOnSiblingHeldDraft() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        let manager = BackgroundTaskManager()
        let (taskId, _) = await manager.spawn(runner: NeverFinishingTestRunner(), sessionId: "s-held")
        defer { Task { await manager.killAll(sessionId: nil) } }

        faux.setResponses([
            .message(fauxAssistantMessage(
                blocks: [
                    fauxToolCall(name: "bot_send_message", arguments: [:], id: "m1"),
                    fauxToolCall(name: "task_poll", arguments: [
                        "task_ids": .array([.string(taskId)]),
                        "timeout_seconds": .int(30),
                    ], id: "p1"),
                ],
                stopReason: .toolUse
            )),
            .message(fauxAssistantMessage("handled held")),
        ])

        let heldSend = AgentTool(
            name: "bot_send_message",
            label: "send",
            description: "returns held draft",
            parameters: ["type": "object"],
            executionPolicy: .serial(lane: "imOutbound"),
            execute: { _, _, _, _ in
                try await Task.sleep(nanoseconds: 80_000_000)
                return AgentToolResult(
                    content: [.text(TextContent(text: "held due to unread"))],
                    details: .object(["status": .string("held"), "held": .bool(true)])
                )
            }
        )

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: faux.getModel(),
                tools: [heldSend] + createTaskTools(manager: manager, sessionId: "s-held")
            ),
            toolExecution: .parallel
        ))

        let started = Date()
        try await agent.prompt("send and wait")
        let elapsed = Date().timeIntervalSince(started)

        #expect(elapsed < 15.0)
        let pollResult = try #require(toolResultMessages(in: agent.state.messages).first { $0.toolCallId == "p1" })
        #expect(!pollResult.isError)
        #expect(resultText(pollResult).contains("interrupted"))
    }

    @Test("multiple task_poll calls run strictly FIFO on shared lane without single-in-turn rejection")
    func backgroundTaskToolsRunFIFOInEmissionOrder() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        let manager = BackgroundTaskManager()
        let (h1, _) = await manager.spawn(runner: DelayedDoneTestRunner(delayNs: 80_000_000), sessionId: "s-fifo")
        let (h2, _) = await manager.spawn(runner: DelayedDoneTestRunner(delayNs: 120_000_000), sessionId: "s-fifo")
        defer { Task { await manager.killAll(sessionId: nil) } }

        faux.setResponses([
            .message(fauxAssistantMessage(
                blocks: [
                    fauxToolCall(name: "task_poll", arguments: ["task_ids": .array([.string(h1)]), "timeout_seconds": .int(5)], id: "p1"),
                    fauxToolCall(name: "task_poll", arguments: ["task_ids": .array([.string(h2)]), "timeout_seconds": .int(5)], id: "p2"),
                ],
                stopReason: .toolUse
            )),
            .message(fauxAssistantMessage("both done")),
        ])

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: faux.getModel(),
                tools: createTaskTools(manager: manager, sessionId: "s-fifo")
            ),
            toolExecution: .parallel
        ))

        let endedOrder = NIOLockedValueBox<[String]>([])
        let unsub = agent.subscribe { event, _ in
            if case .toolExecutionEnd(let id, _, _, _) = event {
                endedOrder.withLockedValue { $0.append(id) }
            }
        }
        defer { unsub() }

        try await agent.prompt("poll both in order")

        #expect(endedOrder.withLockedValue { $0 } == ["p1", "p2"])
        let results = toolResultMessages(in: agent.state.messages)
        #expect(results.map(\.toolCallId) == ["p1", "p2"])
        #expect(results.allSatisfy { !$0.isError })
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

private struct DelayedDoneTestRunner: BackgroundTaskRunner {
    let delayNs: UInt64
    let spec = BackgroundTaskSpec(
        kind: "test",
        label: "delayed",
        description: nil,
        hardTimeoutSeconds: 60
    )

    func run(
        taskId _: String,
        outputFile _: URL,
        cancellation _: CancellationHandle,
        onDone: @escaping @Sendable (BackgroundTaskOutcome) -> Void
    ) {
        let delay = delayNs
        Task {
            try? await Task.sleep(nanoseconds: delay)
            onDone(BackgroundTaskOutcome(success: true, summary: "done", details: nil, errorMessage: nil))
        }
    }
}

private enum PolicyTestError: Error {
    case failedSend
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
