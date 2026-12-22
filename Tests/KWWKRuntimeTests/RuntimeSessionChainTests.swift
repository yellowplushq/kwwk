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
    func steer(_ text: String, options: RuntimePromptOptions) async throws {}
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

@Suite("RuntimeSessionChain and unified SessionStore")
struct RuntimeSessionChainTests {
    @Test("unified SessionStore writes standard v1 .jsonl across runtimes with zero .kept.jsonl sidecars")
    func unifiedSessionStoreV1Compatibility() async throws {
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
        try await chain.recordTurn(role: .assistant, text: "Hi there from agy!", runtimeId: .agy, model: "gemini-4-neon", cwd: dir.path)
        let seg1 = try await chain.rollSegment(
            runtimeId: .agy,
            runtimeSessionId: "agy-1",
            model: "gemini-4-neon"
        )
        #expect(seg1.messageOffset == 2)

        // Only `.jsonl` + `.chain.json` exist; `.kept.jsonl` is completely gone.
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(sessionId).chain.json").path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(sessionId).jsonl").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(sessionId).kept.jsonl").path))

        // SessionStore v1 loads both native and external turns seamlessly!
        let loaded = try await store.load(id: sessionId, scope: .full)
        #expect(loaded.header.id == sessionId)
        #expect(loaded.messages.count == 2)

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

        // Cross-engine switch: rolls a new segment at messageOffset == 2 immediately.
        let crossResult = try await chain.switchRuntimeOrModel(
            to: .agy,
            model: "gemini-3.5-pro",
            currentSession: nativeSession
        ) { runtime, model, messageOffset in
            #expect(runtime == .agy)
            #expect(model == "gemini-3.5-pro")
            #expect(messageOffset == 2)
            return MockRuntimeSession(runtimeId: .agy, sessionId: "agy-42", model: model)
        }
        let rolled = try #require(crossResult.rolledSegment)
        #expect(rolled.runtimeId == .agy)
        #expect(rolled.runtimeSessionId == "agy-42")
        #expect(rolled.messageOffset == 2)

        // Reload from disk to verify persistence.
        let reloaded = RuntimeSessionChain(directory: dir, sessionId: "sess-switch")
        let state = try await reloaded.load()
        #expect(state.segments.count == 2)
        #expect(state.segments[0].model == "claude-opus-4-8")
        #expect(state.segments[1].runtimeId == .agy)
        #expect(state.segments[1].messageOffset == 2)
        #expect(try await reloaded.latestRuntimeSessionId(for: .agy) == "agy-42")
    }

    @Test("RuntimeContextHandoff projects canonical SessionStore messages for external runtimes, tail-truncates tool outputs, and points to .jsonl on budget truncation")
    func runtimeContextHandoffProjectionAndBudgets() async throws {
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

        // 1. Full external inline handoff includes all turns and tail-truncates oversized tool output.
        let inline = try #require(try await chain.buildExternalHandoffPrompt())
        #expect(inline.contains(RuntimeContextHandoff.openTag))
        #expect(inline.contains(RuntimeContextHandoff.closeTag))
        #expect(inline.contains("First question about authentication"))
        #expect(inline.contains("FINAL_VERDICT: BUILD_SUCCEEDED"))
        #expect(inline.contains("[truncated]\n"))
        #expect(inline.contains("Reject active WAL files"))

        // 2. Tight budget omits older turns and points directly to the canonical `<sessionId>.jsonl`.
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
            externalMaxBytes: 1024,
            maxToolOutputBytes: 256,
            maxSingleTurnBytes: 512
        )
        let tightInline = try #require(try await chain.buildExternalHandoffPrompt(budget: tightBudget))
        #expect(tightInline.contains("Latest verdict after WAL check"))
        #expect(!tightInline.contains("First question about authentication"))
        #expect(tightInline.contains(chain.sessionFileURL.path))
        #expect(tightInline.contains("omitted"))

        // 3. Nested `<context_handoff>` blocks are stripped so multi-hop switches never nest.
        let nested = RuntimeContextHandoff.prependInlineHandoff(inline, to: "Real user turn")
        #expect(RuntimeContextHandoff.stripNestedHandoffBlock(nested) == "Real user turn")
    }

    @Test("Switching .native -> external -> .native writes to one canonical SessionStore and reloads .native directly with zero handoff or extra tools")
    func nativeToExternalToNativeUnifiedSessionStore() async throws {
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

        // Before switching: zero `.chain.json` on disk.
        #expect(!FileManager.default.fileExists(atPath: chain.chainFileURL.path))

        // 2. Switch `.native` -> external mock driver (`.agy`): syncs 6 native messages
        // into canonical `<sessionId>.jsonl` and projects `<context_handoff>` for `.agy`.
        let externalHandoff = NIOLockedValueBox<String?>(nil)
        let toExternal = try await chain.switchRuntimeOrModel(
            to: .agy,
            model: "ext-m1",
            currentSession: initialSession
        ) { runtime, model, messageOffset in
            #expect(runtime == .agy)
            // 1 SystemMessage (tool declaration) + 6 conversation messages (3 user + 3 assistant)
            #expect(messageOffset == 7)
            let handoff = try await chain.buildExternalHandoffPrompt()
            externalHandoff.withLockedValue { $0 = handoff }
            return MockRuntimeSession(runtimeId: .agy, sessionId: "ext-1", model: model)
        }
        let inlineHandoff = try #require(externalHandoff.withLockedValue { $0 })
        #expect(inlineHandoff.contains("native-q1"))
        #expect(inlineHandoff.contains("native-answer-3"))
        #expect(toExternal.rolledSegment?.runtimeId == .agy)
        #expect(toExternal.rolledSegment?.messageOffset == 7)
        #expect(FileManager.default.fileExists(atPath: chain.chainFileURL.path))
        #expect(FileManager.default.fileExists(atPath: chain.sessionFileURL.path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("sess-lazy.kept.jsonl").path))

        // External runtime records 2 turns directly into the canonical SessionStore.
        try await chain.recordTurn(role: .user, text: "ext-q1", runtimeId: .agy, model: "ext-m1", cwd: dir.path)
        try await chain.recordTurn(role: .assistant, text: "ext-a1", runtimeId: .agy, model: "ext-m1", cwd: dir.path)

        await initialSession.close()

        // 3. Switch back external -> `.native`: zero extra tools, zero synthetic handoff header;
        // `.native` loads all 8 canonical SessionStore messages directly!
        let backToNative = try await chain.switchRuntimeOrModel(
            to: .native,
            model: "native-m2",
            currentSession: toExternal.session
        ) { runtime, model, messageOffset in
            #expect(runtime == .native)
            #expect(messageOffset == 9)
            return try await nativeDriver.openSession(RuntimeSessionConfig(
                sessionId: "sess-lazy",
                cwd: dir.path,
                model: model,
                tools: [callerTool]
            ))
        }
        let resumedNative = try #require(backToNative.session as? NativeAgentSession)
        #expect(resumedNative.agent.state.tools.map(\.name) == ["caller_tool"])
        #expect(resumedNative.agent.state.messages.count == 9)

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
        #expect(!restoredText.contains("[Context handoff"))
        await resumedNative.close()
    }

    @Test("Switching without live NativeAgentSession reads existing SessionStore .jsonl directly")
    func switchReadsExistingSessionStoreJSONL() async throws {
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
        let switched = try await chain.switchRuntimeOrModel(
            to: .codex,
            model: "codex-v1",
            currentSession: nil
        ) { runtime, model, messageOffset in
            #expect(runtime == .codex)
            #expect(messageOffset == 2)
            return MockRuntimeSession(runtimeId: .codex, sessionId: "codex-1", model: model)
        }
        #expect(switched.rolledSegment?.messageOffset == 2)
        let handoff = try #require(try await chain.buildExternalHandoffPrompt())
        #expect(handoff.contains("persisted user question"))
        #expect(handoff.contains("persisted native answer"))
    }

    #if os(macOS) || os(Linux)
    @Test("ACPDriver prefers session/resume over session/load, probes initialize capabilities, authenticates when advertised, fails loudly on setModel errors, and delivers handoff once on fresh/fallback sessions")
    func acpDriverResumeOrderInitCapabilitiesAndSetModelErrors() async throws {
        let python = ["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
            ?? StdioProcessSupervisor.findExecutable("python3")
        guard let python else { return }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-acp-handoff-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let logFile = dir.appendingPathComponent("rpc_log.jsonl")
        let script = """
        #!\(python)
        import json, os, sys

        allow_resume = os.environ.get("FAKE_ALLOW_RESUME", "1") == "1"
        reject_model = os.environ.get("FAKE_REJECT_MODEL", "0") == "1"
        advertise_auth = os.environ.get("FAKE_ADVERTISE_AUTH", "0") == "1"
        allow_append = os.environ.get("FAKE_ALLOW_APPEND", "1") == "1"
        log_path = os.environ.get("FAKE_LOG_PATH")

        def record(method, params):
            if log_path:
                with open(log_path, "a") as f:
                    f.write(json.dumps({"method": method, "params": params}) + "\\n")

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
            record(method, params)
            if method == "initialize":
                res = {
                    "protocolVersion": 1,
                    "agentInfo": {"name": "fake-acp", "version": "1.6.0"},
                    "agentCapabilities": {
                        "loadSession": True,
                        "sessionCapabilities": {"resume": {}},
                        "_meta": {"antigravity": {"systemPrompt": {"append": allow_append}}},
                    },
                }
                if advertise_auth:
                    res["authMethods"] = [{"id": "oauth-personal", "name": "Google OAuth"}]
                send({"jsonrpc": "2.0", "id": mid, "result": res})
            elif method == "authenticate":
                send({"jsonrpc": "2.0", "id": mid, "result": {"authenticated": True}})
            elif method == "session/new":
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "fresh-1", "modelId": "m"}})
            elif method in ("session/load", "session/resume"):
                if allow_resume:
                    send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": params.get("sessionId", "resumed-1"), "modelId": "m"}})
                else:
                    send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32000, "message": "not found"}})
            elif method == "session/set_model":
                if reject_model:
                    send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": "unknown model"}})
                else:
                    send({"jsonrpc": "2.0", "id": mid, "result": {"ok": True}})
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

        let driver = ACPDriver(config: ACPDriverConfig(
            runtimeId: .agy,
            command: fakeACP.path,
            authMethodId: "oauth-personal",
            sessionMetaBuilder: { cfg, initInfo in
                AgyDriver.buildSessionMeta(for: cfg, initializeInfo: initInfo)
            }
        ))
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

        func readRPCMethods() throws -> [(method: String, params: [String: Any])] {
            guard FileManager.default.fileExists(atPath: logFile.path) else { return [] }
            let raw = try String(contentsOf: logFile, encoding: .utf8)
            return raw.split(separator: "\n").compactMap { line in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let m = obj["method"] as? String else { return nil }
                return (m, obj["params"] as? [String: Any] ?? [:])
            }
        }

        // 1. Fresh session: authenticates when advertised, omits systemPrompt.append when server reports false,
        //    and delivers handoff on turn 1 only.
        let fresh = try await driver.openSession(RuntimeSessionConfig(
            sessionId: "s-fresh",
            cwd: dir.path,
            model: "m",
            systemPromptAppend: "Should be omitted when server advertises false",
            initialContextHandoff: handoff,
            environment: [
                "FAKE_LOG_PATH": logFile.path,
                "FAKE_ADVERTISE_AUTH": "1",
                "FAKE_ALLOW_APPEND": "0",
            ]
        ))
        let t1 = try await runPrompt(fresh, "turn-1")
        let t2 = try await runPrompt(fresh, "turn-2")
        await fresh.close()
        #expect(t1.contains("<context_handoff>"))
        #expect(!t2.contains("<context_handoff>"))

        let rpcs1 = try readRPCMethods()
        #expect(rpcs1.map(\.method).prefix(3) == ["initialize", "authenticate", "session/new"])
        // Explicit clientCapabilities disables fs.writeTextFile and terminal.
        let initCaps = rpcs1[0].params["clientCapabilities"] as? [String: Any]
        let fsCaps = initCaps?["fs"] as? [String: Any]
        #expect(fsCaps?["writeTextFile"] as? Bool == false)
        #expect(initCaps?["terminal"] as? Bool == false)
        // `_meta.antigravity.systemPrompt.append` omitted because server advertised false.
        #expect(rpcs1[2].params["_meta"] == nil)

        // 2. Successful resume: calls `session/resume` FIRST (never `session/load`) and skips handoff.
        try? FileManager.default.removeItem(at: logFile)
        let resumed = try await driver.resumeSession(RuntimeResumeConfig(
            runtimeSessionId: "existing-99",
            config: RuntimeSessionConfig(
                sessionId: "s-resume",
                cwd: dir.path,
                model: "m",
                initialContextHandoff: handoff,
                environment: ["FAKE_ALLOW_RESUME": "1", "FAKE_LOG_PATH": logFile.path]
            )
        ))
        let rt1 = try await runPrompt(resumed, "after-resume")
        await resumed.close()
        #expect(!rt1.contains("<context_handoff>"))
        let rpcs2 = try readRPCMethods().map(\.method)
        #expect(rpcs2.contains("session/resume"))
        #expect(!rpcs2.contains("session/load"))

        // 3. Resume fails and falls back to `session/new`: delivers handoff on turn 1 only.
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
        #expect(!ft2.contains("<context_handoff>"))

        // 4. Rejected `session/set_model` MUST propagate error instead of being silently swallowed.
        await #expect(throws: Error.self) {
            _ = try await driver.openSession(RuntimeSessionConfig(
                sessionId: "s-bad-model",
                cwd: dir.path,
                model: "nonexistent-model",
                environment: ["FAKE_REJECT_MODEL": "1"]
            ))
        }
    }
    #endif
}
