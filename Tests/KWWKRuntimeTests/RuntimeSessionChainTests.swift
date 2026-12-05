import Foundation
import KWWKAgent
@testable import KWWKAI
import KWWKMCP
import KWWKRuntime
import NIOConcurrencyHelpers
import Testing

/// Lightweight stub `RuntimeSession` for testing `RuntimeSessionChain`
/// same-engine vs cross-engine switching behavior.
private final class MockRuntimeSession: RuntimeSession {
    let runtimeId: RuntimeIdentifier
    let events: AsyncThrowingStream<RuntimeEvent, Error>

    private let state: NIOLockedValueBox<State>
    private struct State {
        var sessionId: String
        var model: String
        var setModelCalls: [String] = []
    }

    init(runtimeId: RuntimeIdentifier, sessionId: String, model: String) {
        self.runtimeId = runtimeId
        let (stream, cont) = AsyncThrowingStream<RuntimeEvent, Error>.makeStream()
        self.events = stream
        cont.finish()
        self.state = NIOLockedValueBox(State(sessionId: sessionId, model: model))
    }

    var runtimeSessionId: String { get async { state.withLockedValue { $0.sessionId } } }
    var currentModel: String { get async { state.withLockedValue { $0.model } } }
    var setModelCalls: [String] { state.withLockedValue { $0.setModelCalls } }

    func sendPrompt(_ text: String, options: RuntimePromptOptions) async throws {}
    func steer(_ text: String) async throws {}
    func setModel(_ model: String) async throws {
        state.withLockedValue {
            $0.model = model
            $0.setModelCalls.append(model)
        }
    }
    func abort() async {}
    func close() async {}
    func idleCheck() async -> RuntimeIdleState { RuntimeIdleState(isIdle: true) }
}

@Suite("RuntimeSessionChain and KeptTranscript")
struct RuntimeSessionChainTests {
    @Test("sidecars .chain.json and .kept.jsonl preserve SessionStore v1 compatibility")
    func sidecarsPreserveSessionStoreV1() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-chain-test-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionId = "sess-v1-compat"
        let store = SessionStore(directory: dir)
        try await store.create(id: sessionId, cwd: dir.path, model: "claude-sonnet-5", provider: "anthropic")
        try await store.append(
            id: sessionId,
            cwd: dir.path,
            message: .user(UserMessage(text: "Hello from v1")),
            model: "claude-sonnet-5",
            provider: "anthropic"
        )

        let chain = RuntimeSessionChain(directory: dir, sessionId: sessionId)
        try await chain.recordTurn(role: .user, text: "Hello from v1", runtimeId: .native, model: "claude-sonnet-5")
        try await chain.recordTurn(role: .assistant, text: "Hi there!", runtimeId: .native, model: "claude-sonnet-5")
        let seg1 = try await chain.rollSegment(
            runtimeId: .native,
            runtimeSessionId: sessionId,
            model: "claude-sonnet-5"
        )
        #expect(seg1.keptOffset == 2)

        // Verify sidecar files exist next to `<id>.jsonl`.
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(sessionId).chain.json").path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(sessionId).kept.jsonl").path))

        // SessionStore v1 MUST still load and list cleanly with zero undecodableEntry errors!
        let loaded = try await store.load(id: sessionId, scope: .full)
        #expect(loaded.header.id == sessionId)
        #expect(loaded.messages.count == 1)

        let listed = await store.list()
        #expect(listed.count == 1)
        #expect(listed[0].id == sessionId)
    }

    @Test("same-engine switch updates in place; cross-engine switch rolls a new segment immediately")
    func sameEngineVsCrossEngineSwitch() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-switch-test-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let chain = RuntimeSessionChain(directory: dir, sessionId: "sess-switch")
        let nativeSession = MockRuntimeSession(runtimeId: .native, sessionId: "nat-1", model: "claude-sonnet-5")
        _ = try await chain.rollSegment(runtimeId: .native, runtimeSessionId: "nat-1", model: "claude-sonnet-5")
        try await chain.recordTurn(role: .user, text: "Turn 0", runtimeId: .native, model: "claude-sonnet-5")
        try await chain.recordTurn(role: .assistant, text: "Reply 0", runtimeId: .native, model: "claude-sonnet-5")

        // Same-engine switch: stays on nativeSession and calls setModel in-place.
        let sameResult = try await chain.switchRuntimeOrModel(
            to: .native,
            model: "claude-opus-4-8",
            currentSession: nativeSession
        ) { _, _, _ in
            Issue.record("same-engine switch must not open a new session")
            return MockRuntimeSession(runtimeId: .native, sessionId: "unexpected", model: "")
        }
        #expect(sameResult.rolledSegment == nil)
        #expect(nativeSession.setModelCalls == ["claude-opus-4-8"])
        #expect(try await chain.segments().count == 1)
        #expect(try await chain.activeSegment()?.model == "claude-opus-4-8")

        // Cross-engine switch: rolls a new segment at keptOffset == 2 immediately.
        let crossResult = try await chain.switchRuntimeOrModel(
            to: .agy,
            model: "gemini-3.5-pro",
            currentSession: nativeSession
        ) { runtime, model, keptOffset in
            #expect(runtime == .agy)
            #expect(model == "gemini-3.5-pro")
            #expect(keptOffset == 2)
            return MockRuntimeSession(runtimeId: .agy, sessionId: "agy-42", model: model)
        }
        let rolled = try #require(crossResult.rolledSegment)
        #expect(rolled.runtimeId == .agy)
        #expect(rolled.runtimeSessionId == "agy-42")
        #expect(rolled.keptOffset == 2)

        // Reload from disk to verify persistence.
        let reloaded = RuntimeSessionChain(directory: dir, sessionId: "sess-switch")
        let state = try await reloaded.load()
        #expect(state.segments.count == 2)
        #expect(state.segments[0].model == "claude-opus-4-8")
        #expect(state.segments[1].runtimeId == .agy)
        #expect(state.segments[1].keptOffset == 2)
    }

    @Test("session_history tool paginates, tails, searches, and reports segments")
    func sessionHistoryTool() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-history-tool-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let chain = RuntimeSessionChain(directory: dir, sessionId: "sess-hist")
        _ = try await chain.rollSegment(runtimeId: .native, runtimeSessionId: "s1", model: "m1")
        try await chain.recordTurn(role: .user, text: "First question about authentication", runtimeId: .native, model: "m1")
        try await chain.recordTurn(role: .assistant, text: "Use PKCE with loopback", runtimeId: .native, model: "m1")
        try await chain.recordTurn(role: .user, text: "Second question about SQLite WAL", runtimeId: .agy, model: "m2")
        try await chain.recordTurn(role: .assistant, text: "Reject active WAL files", runtimeId: .agy, model: "m2")

        let tool = SessionHistoryTool.makeAgentTool(transcript: chain.keptTranscript, chain: chain)

        // Paginate forward
        let page1 = try await tool.execute("c1", .object(["offset": 0, "limit": 2]), nil, nil)
        let page1Text = page1.content.compactMap { if case .text(let t) = $0 { return t.text } else { return nil } }.joined()
        #expect(page1Text.contains("showing turns 0–1 of 4"))
        #expect(page1Text.contains("hasMore: true"))
        #expect(page1Text.contains("First question"))
        #expect(!page1Text.contains("SQLite WAL"))

        // Tail
        let tailRes = try await tool.execute("c2", .object(["tail": 1, "include_segments": true]), nil, nil)
        let tailText = tailRes.content.compactMap { if case .text(let t) = $0 { return t.text } else { return nil } }.joined()
        #expect(tailText.contains("[3] assistant"))
        #expect(tailText.contains("Segments:"))
        #expect(tailText.contains("model=m1"))

        // Query search
        let queryRes = try await tool.execute("c3", .object(["query": "PKCE"]), nil, nil)
        let queryText = queryRes.content.compactMap { if case .text(let t) = $0 { return t.text } else { return nil } }.joined()
        #expect(queryText.contains("Use PKCE with loopback"))
        #expect(!queryText.contains("SQLite WAL"))
    }

    @Test("Switching .native -> external mock -> .native lazily seeds bounded history and exposes session_history only after switch")
    func nativeToExternalToNativeLazySeedingAndConditionalTool() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-lazy-switch-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let chain = RuntimeSessionChain(directory: dir, sessionId: "sess-lazy")
        let callerTool = AgentTool(
            name: "caller_tool",
            label: "Caller",
            description: "Caller domain tool",
            parameters: .object(["type": "object"])
        ) { _, _, _, _ in
            AgentToolResult(content: [.text(TextContent(text: "ok"))])
        }

        let makeModel: @Sendable (String) -> Model = { id in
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

        let replyIndex = NIOLockedValueBox(0)
        let mockStreamFn: StreamFn = { model, _, _ in
            let stream = AssistantMessageStream()
            let idx = replyIndex.withLockedValue { n -> Int in
                n += 1
                return n
            }
            Task {
                let text = "native-answer-\(idx)"
                let msg = AssistantMessage(
                    content: [.text(TextContent(text: text))],
                    api: model.api,
                    provider: model.provider,
                    model: model.id,
                    usage: Usage(input: 4, output: 4, totalTokens: 8),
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

        let nativeDriver = NativeAgentDriver(
            modelResolver: { id in makeModel(id) },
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

        // 1. Open ordinary `.native` session and run 3 turns.
        let initialSession = try await nativeDriver.openSession(RuntimeSessionConfig(
            sessionId: "sess-lazy",
            cwd: dir.path,
            model: "native-m1",
            tools: [callerTool]
        ))
        let initialNative = try #require(initialSession as? NativeAgentSession)
        #expect(initialNative.agent.state.tools.map(\.name) == ["caller_tool"])

        try await initialSession.sendPrompt("native-q1")
        try await initialSession.sendPrompt("native-q2")
        try await initialSession.sendPrompt("native-q3")

        // Before switching: zero sidecars on disk, no session_history tool.
        #expect(!FileManager.default.fileExists(atPath: chain.chainFileURL.path))
        #expect(!FileManager.default.fileExists(atPath: chain.keptTranscript.fileURL.path))
        #expect(try await !chain.hasPriorCrossRuntimeHistory())

        // 2. Switch `.native` -> external mock driver (`.agy`): must lazily seed all 6 turns.
        let externalSawHistoryTool = NIOLockedValueBox(false)
        let toExternal = try await chain.switchRuntimeOrModel(
            to: .agy,
            model: "ext-m1",
            currentSession: initialSession
        ) { runtime, model, keptOffset in
            #expect(runtime == .agy)
            #expect(keptOffset == 6)
            let mcpTool = try await chain.makeSessionHistoryMCPToolIfNeeded()
            externalSawHistoryTool.withLockedValue { $0 = (mcpTool != nil) }
            return MockRuntimeSession(runtimeId: .agy, sessionId: "ext-1", model: model)
        }
        #expect(externalSawHistoryTool.withLockedValue { $0 })
        #expect(toExternal.rolledSegment?.runtimeId == .agy)
        #expect(toExternal.rolledSegment?.keptOffset == 6)
        #expect(FileManager.default.fileExists(atPath: chain.chainFileURL.path))
        #expect(FileManager.default.fileExists(atPath: chain.keptTranscript.fileURL.path))

        // External runtime records 2 turns into the chain.
        try await chain.recordTurn(role: .user, text: "ext-q1", runtimeId: .agy, model: "ext-m1")
        try await chain.recordTurn(role: .assistant, text: "ext-a1", runtimeId: .agy, model: "ext-m1")

        await initialSession.close()

        // 3. Switch back external -> `.native`: now `session_history` IS exposed (and still zero host_tool/tool_search).
        let backToNative = try await chain.switchRuntimeOrModel(
            to: .native,
            model: "native-m2",
            currentSession: toExternal.session
        ) { runtime, model, keptOffset in
            #expect(runtime == .native)
            #expect(keptOffset == 8)
            return try await nativeDriver.openSession(RuntimeSessionConfig(
                sessionId: "sess-lazy-2",
                cwd: dir.path,
                model: model,
                tools: [callerTool]
            ))
        }
        let resumedNative = try #require(backToNative.session as? NativeAgentSession)
        let resumedToolNames = resumedNative.agent.state.tools.map(\.name)
        #expect(resumedToolNames == ["caller_tool", SessionHistoryTool.toolName])
        #expect(!resumedToolNames.contains("host_tool"))
        #expect(!resumedToolNames.contains("tool_search"))

        // Query `session_history` on the resumed `.native` session: sees both lazily seeded native turns and external turns.
        let historyTool = try #require(resumedNative.agent.state.tools.first(where: { $0.name == SessionHistoryTool.toolName }))
        let result = try await historyTool.execute("h1", .object(["offset": 0, "limit": 20, "include_segments": true]), nil, nil)
        let text = result.content.compactMap { if case .text(let t) = $0 { return t.text }; return nil }.joined()
        #expect(text.contains("native-q1"))
        #expect(text.contains("native-answer-3"))
        #expect(text.contains("ext-q1"))
        #expect(text.contains("ext-a1"))
        await resumedNative.close()
    }

    @Test("Lazy seeding from SessionStore canonical .jsonl works when switching without live NativeAgentSession")
    func lazySeedFromSessionStoreJSONL() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-store-seed-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionId = "sess-from-store"
        let store = SessionStore(directory: dir)
        try await store.create(id: sessionId, cwd: dir.path, model: "native-v1", provider: "mock")
        try await store.append(id: sessionId, cwd: dir.path, message: .user(UserMessage(text: "persisted user question")))
        try await store.append(id: sessionId, cwd: dir.path, message: .assistant(AssistantMessage(
            content: [.text(TextContent(text: "persisted native answer"))],
            api: "anthropic-messages",
            provider: "mock",
            model: "native-v1",
            usage: Usage(),
            stopReason: .stop
        )))

        let chain = RuntimeSessionChain(directory: dir, sessionId: sessionId)
        #expect(!FileManager.default.fileExists(atPath: chain.keptTranscript.fileURL.path))

        let switched = try await chain.switchRuntimeOrModel(
            to: .codex,
            model: "codex-v1",
            currentSession: nil
        ) { runtime, model, keptOffset in
            #expect(runtime == .codex)
            #expect(keptOffset == 2)
            return MockRuntimeSession(runtimeId: .codex, sessionId: "codex-1", model: model)
        }
        #expect(switched.rolledSegment?.keptOffset == 2)
        let turns = try await chain.keptTranscript.read(offset: 0, limit: 10)
        #expect(turns.count == 2)
        #expect(turns[0].text == "persisted user question")
        #expect(turns[1].text == "persisted native answer")
    }

    @Test("KeptTranscript enforces maxTurns, maxBytes, and maxTurnTextBytes atomically")
    func keptTranscriptBoundedRetention() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-bounded-kept-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. maxTurns cap + maxTurnTextBytes truncation.
        let turnCapLimits = KeptTranscriptLimits(maxTurns: 5, maxBytes: 16_384, maxTurnTextBytes: 160)
        let transcript = KeptTranscript(directory: dir, sessionId: "bounded-turns", limits: turnCapLimits)
        for i in 0..<20 {
            let body = (i == 19) ? String(repeating: "X", count: 500) : "message-\(i)"
            try await transcript.append(role: i.isMultiple(of: 2) ? .user : .assistant, text: body, runtimeId: .agy, model: "m")
        }

        #expect(try await transcript.count() == 5)
        let retained = try await transcript.read(offset: 0, limit: 20)
        #expect(retained.map(\.index) == [15, 16, 17, 18, 19])
        #expect(retained.last!.text.utf8.count <= 160)
        #expect(retained.last!.text.hasSuffix("… [truncated]"))

        // Reload fresh reader from disk to prove atomic rewrite persisted cleanly.
        let reloaded = KeptTranscript(directory: dir, sessionId: "bounded-turns", limits: turnCapLimits)
        #expect(try await reloaded.count() == 5)
        #expect(try await reloaded.read(offset: 0, limit: 20).map(\.index) == [15, 16, 17, 18, 19])

        // Verify SessionHistoryTool `hasMore` remains accurate after oldest entries were evicted.
        let tool = SessionHistoryTool.makeAgentTool(transcript: reloaded)
        let page1 = try await tool.execute("p1", .object(["offset": 0, "limit": 2]), nil, nil)
        let page1Text = page1.content.compactMap { if case .text(let t) = $0 { return t.text }; return nil }.joined()
        #expect(page1Text.contains("showing turns 15–16 of 5 total (hasMore: true)"))
        let page2 = try await tool.execute("p2", .object(["offset": 2, "limit": 10]), nil, nil)
        let page2Text = page2.content.compactMap { if case .text(let t) = $0 { return t.text }; return nil }.joined()
        #expect(page2Text.contains("showing turns 17–19 of 5 total (hasMore: false)"))

        // 2. maxBytes cap: file never grows past `maxBytes`.
        let byteCapLimits = KeptTranscriptLimits(maxTurns: 100, maxBytes: 1024, maxTurnTextBytes: 400)
        let byteBounded = KeptTranscript(directory: dir, sessionId: "bounded-bytes", limits: byteCapLimits)
        for i in 0..<15 {
            let payload = "turn-\(i)-" + String(repeating: "A", count: 220)
            try await byteBounded.append(role: .user, text: payload, runtimeId: .codex, model: "m")
            #expect(byteBounded.fileByteSize() <= 1024)
        }
        let newest = try await byteBounded.tail(limit: 1)
        #expect(newest.count == 1)
        #expect(newest[0].index == 14)
        #expect(newest[0].text.hasPrefix("turn-14-"))
        #expect(try await byteBounded.count() < 15)
    }
}
