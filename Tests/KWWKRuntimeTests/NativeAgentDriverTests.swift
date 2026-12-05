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

    @Test("RuntimeToolBridge propagates releasesHoldOnSuccess for in-turn hold resolution")
    func toolBridgeReleasesHoldOnSuccess() async throws {
        let holdTool = AgentTool(name: "hold_action", label: "Hold", description: "Holds", parameters: .object(["type": "object"])) { _, _, _, _ in
            AgentToolResult(
                content: [.text(TextContent(text: "held"))],
                details: .object(["held": .bool(true), "heldReason": .string("draft_pending")])
            )
        }
        let resolveTool = AgentTool(name: "resolve_action", label: "Resolve", description: "Resolves", parameters: .object(["type": "object"])) { _, _, _, _ in
            AgentToolResult(content: [.text(TextContent(text: "resolved"))])
        }
        let followTool = AgentTool(name: "follow_action", label: "Follow", description: "Follows", parameters: .object(["type": "object"])) { _, _, _, _ in
            AgentToolResult(content: [.text(TextContent(text: "followed"))])
        }

        let policies: [String: RuntimeToolPolicy] = [
            "resolve_action": RuntimeToolPolicy(allowWhileHeld: true, releasesHoldOnSuccess: true),
        ]
        let regHold = RuntimeToolBridge.makeRegisteredTool(from: holdTool)
        let regResolve = RuntimeToolBridge.makeRegisteredTool(from: resolveTool, policy: policies["resolve_action"]!)
        let regFollow = RuntimeToolBridge.makeRegisteredTool(from: followTool)
        #expect(regResolve.releasesHoldOnSuccess)

        let guardActor = MCPToolExecutionGuard()
        _ = try await guardActor.execute(toolName: regHold.descriptor.name) { try await regHold.handler(.object([:])) }
        #expect(await guardActor.isHeld)

        let blocked = try await guardActor.execute(toolName: regFollow.descriptor.name) { try await regFollow.handler(.object([:])) }
        #expect(blocked.isHeld)

        _ = try await guardActor.execute(
            toolName: regResolve.descriptor.name,
            allowWhileHeld: regResolve.allowWhileHeld,
            releasesHoldOnSuccess: regResolve.releasesHoldOnSuccess
        ) { try await regResolve.handler(.object([:])) }
        #expect(!(await guardActor.isHeld))

        let allowed = try await guardActor.execute(toolName: regFollow.descriptor.name) { try await regFollow.handler(.object([:])) }
        #expect(!allowed.isHeld)
        #expect(allowed.result.content == [.text("followed")])
    }

    @Test("RuntimeToolBridge filters built-in coding tools and preserves image + held details")
    func toolBridgeFilteringAndHoldDetection() async throws {
        let bash = AgentTool(name: "bash", label: "bash", description: "shell", parameters: .object(["type": "object"])) { _, _, _, _ in
            AgentToolResult(content: [.text(TextContent(text: "sh"))])
        }
        let read = AgentTool(name: "read", label: "read", description: "read", parameters: .object(["type": "object"])) { _, _, _, _ in
            AgentToolResult(content: [.text(TextContent(text: "rd"))])
        }
        let custom = AgentTool(name: "send_draft", label: "Send Draft", description: "Draft reply", parameters: .object(["type": "object"])) { _, _, _, _ in
            AgentToolResult(
                content: [
                    .text(TextContent(text: "draft held")),
                    .image(ImageContent(data: "iVBORw0KGgo=", mimeType: "image/png")),
                ],
                details: .object(["held": .bool(true), "heldReason": .string("needs approval")])
            )
        }

        let filtered = RuntimeToolBridge.filterForExternalRuntime([bash, read, custom])
        #expect(filtered.map(\.name) == ["send_draft"])

        let registered = RuntimeToolBridge.makeRegisteredTool(from: custom)
        let outcome = try await registered.handler(.object([:]))
        #expect(outcome.isHeld)
        #expect(outcome.interruptsDeferredTools)
        #expect(outcome.heldReason == "needs approval")
        #expect(outcome.result.content == [
            .text("draft held"),
            .image(data: "iVBORw0KGgo=", mimeType: "image/png"),
        ])
    }
}
