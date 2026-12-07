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

    @Test("RuntimeContextHandoff selects bounded tail, prunes tool outputs, preserves archive path, and enforces alternating native messages")
    func runtimeContextHandoffRenderingAndBudgets() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-handoff-test-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let chain = RuntimeSessionChain(directory: dir, sessionId: "sess-handoff")
        _ = try await chain.rollSegment(runtimeId: .native, runtimeSessionId: "s1", model: "m1")
        try await chain.recordTurn(role: .user, text: "First question about authentication", runtimeId: .native, model: "m1")
        try await chain.recordTurn(role: .assistant, text: "Use PKCE with loopback", runtimeId: .native, model: "m1")
        let hugeLog = String(repeating: "noise line\n", count: 400) + "FINAL_VERDICT: BUILD_SUCCEEDED"
        try await chain.recordTurn(role: .toolResult, text: hugeLog, toolName: "bash", runtimeId: .native, model: "m1")
        try await chain.recordTurn(role: .user, text: "Second question about SQLite WAL", runtimeId: .agy, model: "m2")
        try await chain.recordTurn(role: .assistant, text: "Reject active WAL files", runtimeId: .agy, model: "m2")

        // 1. Full inline handoff includes all turns and tail-truncates oversized tool output.
        let inline = try #require(try await chain.buildInlineHandoffPrompt())
        #expect(inline.contains(RuntimeContextHandoff.openTag))
        #expect(inline.contains(RuntimeContextHandoff.closeTag))
        #expect(inline.contains("First question about authentication"))
        #expect(inline.contains("FINAL_VERDICT: BUILD_SUCCEEDED"))
        #expect(inline.contains("[truncated]\n"))
        #expect(inline.contains("Reject active WAL files"))

        // 2. Tight budget omits older turns and emits archive file path fallback
        //    (populate enough turns to genuinely exceed 1024 bytes).
        for i in 0..<8 {
            try await chain.recordTurn(
                role: i.isMultiple(of: 2) ? .user : .assistant,
                text: "Extra turn \(i): " + String(repeating: "context-detail-", count: 14),
                runtimeId: .agy,
                model: "m2"
            )
        }
        try await chain.recordTurn(role: .assistant, text: "Latest verdict after WAL check", runtimeId: .agy, model: "m2")

        let tightBudget = RuntimeHandoffBudget(
            nativeMaxBytes: 1024,
            externalMaxBytes: 1024,
            maxToolOutputBytes: 256,
            maxSingleTurnBytes: 512
        )
        let tightInline = try #require(try await chain.buildInlineHandoffPrompt(budget: tightBudget))
        #expect(tightInline.contains("Latest verdict after WAL check"))
        #expect(!tightInline.contains("First question about authentication"))
        #expect(tightInline.contains(chain.keptTranscript.fileURL.path))
        #expect(tightInline.contains("omitted"))

        let tightNative = try await chain.buildNativeHandoffMessages(budget: tightBudget)
        let tightNativeText = tightNative.compactMap { msg -> String? in
            switch msg {
            case .user(let u): return u.content.compactMap { if case .text(let t) = $0 { return t.text }; return nil }.joined(separator: "\n")
            case .assistant(let a): return a.content.compactMap { if case .text(let t) = $0 { return t.text }; return nil }.joined(separator: "\n")
            case .toolResult, .system: return nil
            }
        }.joined(separator: "\n")
        #expect(tightNativeText.contains("Latest verdict after WAL check"))
        #expect(tightNativeText.contains(chain.keptTranscript.fileURL.path))
        #expect(tightNativeText.contains("omitted"))

        // 3. Native reconstruction emits strictly alternating .user/.assistant messages with zero orphaned .toolResult.
        let nativeMsgs = try await chain.buildNativeHandoffMessages()
        #expect(!nativeMsgs.isEmpty)
        if case .user = nativeMsgs[0] {} else {
            Issue.record("Native handoff must always begin with a .user message")
        }
        for i in 1..<nativeMsgs.count {
            let prevIsUser: Bool = if case .user = nativeMsgs[i - 1] { true } else { false }
            let currIsUser: Bool = if case .user = nativeMsgs[i] { true } else { false }
            #expect(prevIsUser != currIsUser, "Native handoff messages must strictly alternate user/assistant")
        }
        for msg in nativeMsgs {
            if case .toolResult = msg {
                Issue.record("Native handoff must never emit bare .toolResult messages")
            }
        }
        let flattened = nativeMsgs.compactMap { msg -> String? in
            switch msg {
            case .user(let u): return u.content.compactMap { if case .text(let t) = $0 { return t.text }; return nil }.joined(separator: "\n")
            case .assistant(let a): return a.content.compactMap { if case .text(let t) = $0 { return t.text }; return nil }.joined(separator: "\n")
            case .toolResult, .system: return nil
            }
        }.joined(separator: "\n")
        #expect(flattened.contains("FINAL_VERDICT: BUILD_SUCCEEDED"))
        #expect(flattened.contains("Reject active WAL files"))

        // 4. Nested `<context_handoff>` blocks are stripped so multi-hop switches never nest.
        let nested = RuntimeContextHandoff.prependInlineHandoff(inline, to: "Real user turn")
        #expect(RuntimeContextHandoff.stripNestedHandoffBlock(nested) == "Real user turn")
    }

    @Test("Switching .native -> external mock -> .native lazily seeds bounded history and restores messages natively with zero extra tools")
    func nativeToExternalToNativeLazySeedingAndRuntimeHandoff() async throws {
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
                        tools: config.tools,
                        messages: config.initialMessages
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

        // 2. Switch `.native` -> external mock driver (`.agy`): lazily seeds all 6 turns
        // and builds an inline `<context_handoff>` prompt instead of injecting a tool.
        let externalHandoff = NIOLockedValueBox<String?>(nil)
        let toExternal = try await chain.switchRuntimeOrModel(
            to: .agy,
            model: "ext-m1",
            currentSession: initialSession
        ) { runtime, model, keptOffset in
            #expect(runtime == .agy)
            #expect(keptOffset == 6)
            let handoff = try await chain.buildInlineHandoffPrompt()
            externalHandoff.withLockedValue { $0 = handoff }
            return MockRuntimeSession(runtimeId: .agy, sessionId: "ext-1", model: model)
        }
        let inlineHandoff = try #require(externalHandoff.withLockedValue { $0 })
        #expect(inlineHandoff.contains("native-q1"))
        #expect(inlineHandoff.contains("native-answer-3"))
        #expect(toExternal.rolledSegment?.runtimeId == .agy)
        #expect(toExternal.rolledSegment?.keptOffset == 6)
        #expect(FileManager.default.fileExists(atPath: chain.chainFileURL.path))
        #expect(FileManager.default.fileExists(atPath: chain.keptTranscript.fileURL.path))

        // External runtime records 2 turns into the chain.
        try await chain.recordTurn(role: .user, text: "ext-q1", runtimeId: .agy, model: "ext-m1")
        try await chain.recordTurn(role: .assistant, text: "ext-a1", runtimeId: .agy, model: "ext-m1")

        await initialSession.close()

        // 3. Switch back external -> `.native`: zero extra tools; prior turns are
        // automatically restored into `resumedNative.agent.state.messages`!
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
        #expect(resumedToolNames == ["caller_tool"])
        #expect(!resumedToolNames.contains("session_history"))
        #expect(!resumedToolNames.contains("host_tool"))
        #expect(!resumedToolNames.contains("tool_search"))

        let restoredText = resumedNative.agent.state.messages.compactMap { msg -> String? in
            switch msg {
            case .user(let u): return u.content.compactMap { if case .text(let t) = $0 { return t.text }; return nil }.joined()
            case .assistant(let a): return a.content.compactMap { if case .text(let t) = $0 { return t.text }; return nil }.joined()
            case .toolResult, .system: return nil
            }
        }.joined(separator: "\n")
        #expect(restoredText.contains("native-q1"))
        #expect(restoredText.contains("native-answer-3"))
        #expect(restoredText.contains("ext-q1"))
        #expect(restoredText.contains("ext-a1"))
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
        #expect(try await reloaded.newestIndex() == 19)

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

    #if os(macOS) || os(Linux)
    @Test("ACPDriver delivers initialContextHandoff once on fresh sessions, skips it on successful resume, and falls back to delivering it when resume falls back to session/new")
    func acpDriverHandoffDeliveryAcrossFreshAndResume() async throws {
        let python = ["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
            ?? StdioProcessSupervisor.findExecutable("python3")
        guard let python else { return }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-acp-handoff-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let script = """
        #!\(python)
        import json, os, sys

        allow_resume = os.environ.get("FAKE_ALLOW_RESUME", "1") == "1"

        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            mid = msg.get("id")
            params = msg.get("params") or {}
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
            elif method == "session/new":
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "fresh-1", "modelId": "m"}})
            elif method in ("session/load", "session/resume"):
                if allow_resume:
                    send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": params.get("sessionId", "resumed-1"), "modelId": "m"}})
                else:
                    send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32000, "message": "not found"}})
            elif method == "session/prompt":
                blocks = params.get("prompt") or []
                text = " ".join(b.get("text", "") for b in blocks if b.get("type") == "text")
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"ECHO:{text}"}}
                }})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        """
        let fakeACP = dir.appendingPathComponent("fake-acp.py")
        try script.write(to: fakeACP, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeACP.path)

        let driver = ACPDriver(config: ACPDriverConfig(runtimeId: .agy, command: fakeACP.path))
        let handoff = "<context_handoff>\nPrior context\n</context_handoff>"

        func runPrompt(_ session: any RuntimeSession, _ text: String) async throws -> String {
            let box = NIOLockedValueBox("")
            let unsub = session.subscribe { event in
                if case .textDelta(let chunk) = event {
                    box.withLockedValue { $0 += chunk }
                }
            }
            defer { unsub() }
            try await session.sendPrompt(text)
            return box.withLockedValue { $0 }
        }

        // 1. Fresh session: turn 1 gets handoff, turn 2 does NOT.
        let fresh = try await driver.openSession(RuntimeSessionConfig(
            sessionId: "s-fresh",
            cwd: dir.path,
            model: "m",
            initialContextHandoff: handoff
        ))
        let t1 = try await runPrompt(fresh, "turn-1")
        let t2 = try await runPrompt(fresh, "turn-2")
        await fresh.close()
        #expect(t1.contains("<context_handoff>"))
        #expect(t1.contains("turn-1"))
        #expect(!t2.contains("<context_handoff>"))
        #expect(t2.contains("turn-2"))

        // 2. Successful resume: skips handoff completely.
        let resumed = try await driver.resumeSession(RuntimeResumeConfig(
            runtimeSessionId: "existing-99",
            config: RuntimeSessionConfig(
                sessionId: "s-resume",
                cwd: dir.path,
                model: "m",
                initialContextHandoff: handoff,
                environment: ["FAKE_ALLOW_RESUME": "1"]
            )
        ))
        let rt1 = try await runPrompt(resumed, "after-resume")
        await resumed.close()
        #expect(!rt1.contains("<context_handoff>"))
        #expect(rt1.contains("after-resume"))

        // 3. Resume fails and falls back to `session/new`: delivers handoff on turn 1!
        let fallback = try await driver.resumeSession(RuntimeResumeConfig(
            runtimeSessionId: "missing-99",
            config: RuntimeSessionConfig(
                sessionId: "s-fallback",
                cwd: dir.path,
                model: "m",
                initialContextHandoff: handoff,
                environment: ["FAKE_ALLOW_RESUME": "0"]
            )
        ))
        let ft1 = try await runPrompt(fallback, "after-fallback")
        let ft2 = try await runPrompt(fallback, "after-fallback-2")
        await fallback.close()
        #expect(ft1.contains("<context_handoff>"))
        #expect(ft1.contains("after-fallback"))
        #expect(!ft2.contains("<context_handoff>"))
    }
    #endif
}
