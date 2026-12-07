import Dispatch
import Foundation
import KWWKAI
import KWWKAgent
import KWWKRuntime
import Testing
@testable import KWWKCli

#if os(macOS) || os(Linux)
@Suite("External runtime TUI bridge, /runtime, /model, and agy /login")
struct ExternalRuntimeTUITests {
    private static var pythonPath: String? {
        for candidate in ["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
        where FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return StdioProcessSupervisor.findExecutable("python3")
    }

    private func writeExecutableScript(_ body: String, name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try body.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func makeDummyModel() -> Model {
        Model(
            id: "mock-native",
            name: "mock-native",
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

    @MainActor
    @Test("ExternalRuntimeController switches native <-> agy, injects one-shot handoff on first turn, and merges external turns back into nativeAgent with zero extra tools")
    func externalRuntimeTUIBridgeAndSwitching() async throws {
        guard let python = Self.pythonPath else { return }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("kwwk-tui-ext-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let fakeAgyScript = """
        #!\(python)
        import json, sys

        current_model = "gemini-4-neon-high"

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
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "agy-tui-1", "modelId": current_model}})
            elif method == "session/set_model":
                current_model = params.get("modelId", current_model)
                send({"jsonrpc": "2.0", "id": mid, "result": {"ok": True}})
            elif method == "session/prompt":
                blocks = params.get("prompt") or []
                text = " ".join(b.get("text", "") for b in blocks if b.get("type") == "text")
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "planning answer"}}
                }})
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"Agy[{current_model}]: {text}\\n"}}
                }})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        """
        let fakeAgy = try writeExecutableScript(fakeAgyScript, name: "fake-agy", in: tmp)

        let nativeAgent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: makeDummyModel(), tools: []),
            sessionId: "tui-chain-1",
            cwd: tmp.path
        ))
        nativeAgent.state.messages = [
            .user(UserMessage(content: [.text(TextContent(text: "Earlier native question"))])),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "Earlier native answer"))],
                api: "anthropic-messages",
                provider: "mock",
                model: "mock-native",
                stopReason: .stop
            )),
        ]

        let controller = ExternalRuntimeController(
            cwd: tmp.path,
            sessionDirectory: tmp,
            sessionId: "tui-chain-1",
            driverFactory: { _, bin in
                AgyDriver(config: AgyDriverConfig(
                    binary: bin ?? fakeAgy.path,
                    wireStopHook: false,
                    materializeSkills: false
                ))
            },
            ensureAgyInstalled: { _ in fakeAgy.path },
            agyAuthStatus: { AgyAuthStatus(source: .hostDefault) },
            agyModelList: { _ in
                [
                    AgyModelDescriptor(id: "gemini-4-neon-high", displayName: "Gemini 4 Neon (High)"),
                    AgyModelDescriptor(id: "claude-opus-5-5-high", displayName: "Claude Opus 5.5 (High)"),
                ]
            }
        )

        let renderer = TranscriptRenderer()
        renderer.setThinkingDisplay(.expanded)
        var committedLines: [String] = []
        var turnEndCount = 0

        let switchedToAgy = try await controller.switchRuntime(
            to: .agy,
            model: "gemini-4-neon-high",
            nativeAgent: nativeAgent,
            hostTools: [],
            onEvent: { event in
                controller.applyRuntimeEvent(event, to: renderer)
                committedLines.append(contentsOf: renderer.drainCommits())
                if case .turnEnd = event {
                    turnEndCount += 1
                }
            },
            onStatus: { _ in }
        )
        #expect(switchedToAgy)
        #expect(controller.activeRuntime == .agy)
        #expect(controller.currentModel == "gemini-4-neon-high")
        #expect(try await controller.sessionChain.hasPriorCrossRuntimeHistory())

        // Switch model via `/model` slash command.
        let modal = ModalHost(
            renderModalLines: { _ in },
            restoreTranscript: {},
            requestRender: {}
        )
        var notifications: [String] = []
        let slashCtx = SlashContext(
            agent: nativeAgent,
            modal: modal,
            backgroundManager: BackgroundTaskManager(),
            sessionId: "tui-chain-1",
            notifyBlock: { notifications.append(contentsOf: $0) },
            commitScrollback: { _ in },
            refreshTranscript: {}
        )
        slashCtx.externalRuntime = controller
        let registry = SlashCommandRegistry()
        registerBuiltinSlashCommands(registry)

        let modelCmd = try #require(registry.find("model"))
        await modelCmd.handler(slashCtx, "claude-opus-5-5-high")
        #expect(controller.currentModel == "claude-opus-5-5-high")

        // Submit a prompt to the external `agy` session and wait for turnEnd.
        controller.submit(
            text: "Hello agy",
            images: [],
            renderer: renderer,
            onUpdateUI: {
                committedLines.append(contentsOf: renderer.drainCommits())
            },
            onError: { err in
                Issue.record("unexpected error: \(err)")
            }
        )

        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        while turnEndCount < 1 && DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(turnEndCount == 1)
        let joined = committedLines.map { ANSI.stripEscapes($0) }.joined(separator: "\n")
        #expect(joined.contains("Hello agy"))
        #expect(joined.contains("Agy[claude-opus-5-5-high]:"))
        // Turn 1 on the fresh external `agy` session must automatically carry
        // the inline `<context_handoff>` with prior native turns.
        #expect(joined.contains("<context_handoff>"))
        #expect(joined.contains("Earlier native question"))
        #expect(joined.contains("Earlier native answer"))

        // Turn 2 on the same `agy` session must NOT resend `<context_handoff>`.
        committedLines.removeAll()
        controller.submit(
            text: "Second turn on agy",
            images: [],
            renderer: renderer,
            onUpdateUI: {
                committedLines.append(contentsOf: renderer.drainCommits())
            },
            onError: { err in
                Issue.record("unexpected error: \(err)")
            }
        )
        let deadline2 = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        while turnEndCount < 2 && DispatchTime.now().uptimeNanoseconds < deadline2 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(turnEndCount == 2)
        let joined2 = committedLines.map { ANSI.stripEscapes($0) }.joined(separator: "\n")
        #expect(joined2.contains("Agy[claude-opus-5-5-high]: Second turn on agy"))
        #expect(!joined2.contains("<context_handoff>"))

        // Switch back to `.native`: zero extra tools, and `.agy` turns are
        // automatically merged into `nativeAgent.state.messages`!
        let switchedBack = try await controller.switchRuntime(
            to: .native,
            nativeAgent: nativeAgent,
            hostTools: [],
            onEvent: { _ in },
            onStatus: { _ in }
        )
        #expect(switchedBack)
        #expect(controller.activeRuntime == .native)
        #expect(!nativeAgent.state.tools.contains(where: { $0.name == "session_history" }))
        let nativeTexts = nativeAgent.state.messages.compactMap { msg -> String? in
            switch msg {
            case .user(let u): return u.content.compactMap { if case .text(let t) = $0 { return t.text }; return nil }.joined()
            case .assistant(let a): return a.content.compactMap { if case .text(let t) = $0 { return t.text }; return nil }.joined()
            case .toolResult, .system: return nil
            }
        }.joined(separator: "\n")
        #expect(nativeTexts.contains("Earlier native question"))
        #expect(nativeTexts.contains("Hello agy"))
        #expect(nativeTexts.contains("Second turn on agy"))

        await controller.close()
    }

    @MainActor
    @Test("agy /login OOB flow via FormModal and /logout agy work cleanly end-to-end")
    func agyLoginOOBAndLogoutInTUI() async throws {
        guard let python = Self.pythonPath else { return }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("kwwk-tui-agy-auth-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let fakeAgyScript = """
        #!\(python)
        import os, sys
        args = sys.argv[1:]
        assert "--login" in args
        app_data_dir = args[args.index("--app-data-dir") + 1]
        print("Open https://accounts.example.test/tui-oob to sign in", flush=True)
        code = sys.stdin.readline().strip()
        assert code == "paste-code-42", f"bad code: {code}"
        with open(os.path.join(app_data_dir, "antigravity-oauth-token"), "wb") as f:
            f.write(b'{"oauth":"ok"}')
        sys.exit(0)
        """
        let fakeAgy = try writeExecutableScript(fakeAgyScript, name: "fake-agy-oob", in: tmp)
        let managedPaths = AgyAuthPaths(rootDir: tmp.appendingPathComponent("runtimes/agy", isDirectory: true))

        var modalOpen = false
        let modal = ModalHost(
            renderModalLines: { lines in modalOpen = !(lines ?? []).isEmpty },
            restoreTranscript: { modalOpen = false },
            requestRender: {}
        )
        var notifications: [String] = []
        var loggedInCallbackFired = false

        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: makeDummyModel(), tools: []),
            sessionId: "login-test",
            cwd: tmp.path
        ))
        let ctx = SlashContext(
            agent: agent,
            modal: modal,
            backgroundManager: BackgroundTaskManager(),
            sessionId: "login-test",
            notifyBlock: { notifications.append(contentsOf: $0) },
            commitScrollback: { _ in },
            refreshTranscript: {}
        )
        ctx.onAgyLoggedIn = { loggedInCallbackFired = true }

        // Verify loginProviders includes the `agy` entry.
        #expect(loginProviders.contains(where: { $0.id == "agy" }))

        await runAgyOOBLoginInTUI(binary: fakeAgy.path, managedPaths: managedPaths, ctx: ctx)
        #expect(modal.isOpen)
        #expect(modalOpen)
        #expect(notifications.joined(separator: "\n").contains("https://accounts.example.test/tui-oob"))

        // Type the authorization code into the FormModal and submit with Enter.
        for ch in "paste-code-42" {
            _ = modal.routeText(String(ch))
        }
        modal.routeConfirm()

        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        while !loggedInCallbackFired && DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(loggedInCallbackFired)
        #expect(managedPaths.hasStoredCredentials())

        // Now verify `/logout` lists `agy` and `/logout agy` removes it cleanly.
        let store = try OAuthStore(url: tmp.appendingPathComponent("oauth.json"))
        notifications.removeAll()
        await performLogout(ctx, "", store: store, agyAuthPaths: managedPaths)
        #expect(notifications.joined(separator: "\n").contains("Antigravity CLI (agy)"))

        notifications.removeAll()
        await performLogout(ctx, "agy", store: store, agyAuthPaths: managedPaths)
        #expect(!managedPaths.hasStoredCredentials())
        #expect(notifications.joined(separator: "\n").contains("removed Antigravity CLI (agy)"))
    }
}
#endif
