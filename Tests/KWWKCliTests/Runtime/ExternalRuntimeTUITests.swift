import Dispatch
import Foundation
import KWWKAI
import KWWKAgent
import KWWKRuntime
import Testing
@testable import KWWKCli
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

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

    /// Writes through an `O_CLOEXEC` descriptor rather than Foundation's
    /// atomic write, whose temp-file descriptor is inheritable on Linux: a
    /// child process another test spawns meanwhile keeps it open for writing,
    /// and exec'ing the script then fails with ETXTBSY ("Text file busy").
    private func writeExecutableScript(_ body: String, name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o755)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let bytes = Array(body.utf8)
        var offset = 0
        while offset < bytes.count {
            let n = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            offset += n
        }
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
        #expect(try await controller.sessionChain.hasPriorHistory())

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

    @MainActor
    @Test("/new reopens active external runtime (or falls back to native on reopen failure) and /resume returns to native")
    func newAndResumeResetExternalRuntime() async throws {
        guard let python = Self.pythonPath else { return }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("kwwk-tui-new-resume-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let sessionCounterFile = tmp.appendingPathComponent("counter.txt")
        let fakeAgyScript = """
        #!\(python)
        import json, os, sys

        counter_path = \(String(reflecting: sessionCounterFile.path))
        n = 1
        if os.path.exists(counter_path):
            with open(counter_path) as f:
                n = int(f.read().strip()) + 1
        with open(counter_path, "w") as f:
            f.write(str(n))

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
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
            elif method == "session/new":
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": f"agy-sess-{n}", "modelId": "gemini-4-neon-high"}})
        """
        let fakeAgy = try writeExecutableScript(fakeAgyScript, name: "fake-agy-new", in: tmp)

        let nativeAgent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: makeDummyModel(), tools: []),
            sessionId: "sess-1",
            cwd: tmp.path
        ))

        let shouldFailOpen = TestFlagBox()
        let controller = ExternalRuntimeController(
            cwd: tmp.path,
            sessionDirectory: tmp,
            sessionId: "sess-1",
            driverFactory: { _, bin in
                if shouldFailOpen.get() {
                    return FailingOpenRuntimeDriver(id: .agy)
                }
                return AgyDriver(config: AgyDriverConfig(
                    binary: bin ?? fakeAgy.path,
                    wireStopHook: false,
                    materializeSkills: false
                ))
            },
            ensureAgyInstalled: { _ in fakeAgy.path },
            agyAuthStatus: { AgyAuthStatus(source: .hostDefault) }
        )

        _ = try await controller.switchRuntime(
            to: .agy,
            nativeAgent: nativeAgent,
            hostTools: [],
            onEvent: { _ in },
            onStatus: { _ in }
        )
        let firstSid = await controller.activeSession?.runtimeSessionId
        #expect(firstSid == "agy-sess-1")
        #expect(controller.activeRuntime == .agy)

        // 1. `/new` while `.agy` is active closes old session, resets chain to sess-2, and reopens fresh `.agy`.
        let notice1 = await controller.resetForNewSession(
            sessionDirectory: tmp,
            sessionId: "sess-2",
            nativeAgent: nativeAgent,
            hostTools: [],
            onEvent: { _ in },
            onStatus: { _ in }
        )
        #expect(notice1 == nil)
        #expect(controller.activeRuntime == .agy)
        #expect(controller.sessionChain.sessionId == "sess-2")
        let secondSid = await controller.activeSession?.runtimeSessionId
        #expect(secondSid == "agy-sess-2")

        // 2. `/new` when reopening `.agy` fails falls back cleanly to `.native` with a notice.
        shouldFailOpen.set(true)
        let notice2 = await controller.resetForNewSession(
            sessionDirectory: tmp,
            sessionId: "sess-3",
            nativeAgent: nativeAgent,
            hostTools: [],
            onEvent: { _ in },
            onStatus: { _ in }
        )
        #expect(notice2 != nil)
        #expect(controller.activeRuntime == .native)
        #expect(controller.activeSession == nil)
        #expect(controller.sessionChain.sessionId == "sess-3")

        // 3. `/resume` while `.agy` is active closes `.agy` and switches back to `.native`.
        shouldFailOpen.set(false)
        _ = try await controller.switchRuntime(
            to: .agy,
            nativeAgent: nativeAgent,
            hostTools: [],
            onEvent: { _ in },
            onStatus: { _ in }
        )
        #expect(controller.activeRuntime == .agy)
        #expect(controller.activeSession != nil)

        await controller.resetForResumedNativeSession(
            sessionDirectory: tmp,
            sessionId: "resumed-native-id",
            nativeModelId: nativeAgent.state.model.id
        )
        #expect(controller.activeRuntime == .native)
        #expect(controller.activeSession == nil)
        #expect(controller.sessionChain.sessionId == "resumed-native-id")

        await controller.close()
    }

    @MainActor
    @Test("Multi-hop native <-> agy <-> native <-> agy preserves canonical SessionStore turns in FIFO order and keeps zero-footprint on failed unavailable switch")
    func multiHopCanonicalSessionContinuity() async throws {
        guard let python = Self.pythonPath else { return }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("kwwk-tui-multihop-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let receivedPromptsFile = tmp.appendingPathComponent("prompts.jsonl")
        let fakeAgyScript = """
        #!\(python)
        import json, sys

        prompts_path = \(String(reflecting: receivedPromptsFile.path))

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
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "agy-hop-1", "modelId": "gemini-4-neon-high"}})
            elif method == "session/prompt":
                blocks = params.get("prompt") or []
                text = " ".join(b.get("text", "") for b in blocks if b.get("type") == "text")
                with open(prompts_path, "a") as f:
                    f.write(json.dumps(text) + "\\n")
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Agy hop reply"}}
                }})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        """
        let fakeAgy = try writeExecutableScript(fakeAgyScript, name: "fake-agy-hop", in: tmp)

        let nativeAgent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: makeDummyModel(), tools: []),
            sessionId: "hop-sess",
            cwd: tmp.path
        ))
        nativeAgent.state.messages = [
            .user(UserMessage(content: [.text(TextContent(text: "Hop 1 native prompt"))])),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "Hop 1 native answer"))],
                api: "anthropic-messages",
                provider: "mock",
                model: "mock-native",
                stopReason: .stop
            )),
        ]
        let controller = ExternalRuntimeController(
            cwd: tmp.path,
            sessionDirectory: tmp,
            sessionId: "hop-sess",
            driverFactory: { runtime, bin in
                if runtime == .codex {
                    return UnavailableRuntimeDriver(id: .codex)
                }
                return AgyDriver(config: AgyDriverConfig(
                    binary: bin ?? fakeAgy.path,
                    wireStopHook: false,
                    materializeSkills: false
                ))
            },
            ensureAgyInstalled: { _ in fakeAgy.path },
            agyAuthStatus: { AgyAuthStatus(source: .hostDefault) }
        )

        // Failed switch from `.native` to an unavailable runtime must preserve zero-footprint.
        await #expect(throws: RuntimeError.self) {
            _ = try await controller.switchRuntime(
                to: .codex,
                nativeAgent: nativeAgent,
                hostTools: [],
                onEvent: { _ in },
                onStatus: { _ in }
            )
        }
        #expect(try await !controller.sessionChain.isActive())

        // Hop 1 -> 2: switch native -> agy and run one agy turn.
        let renderer = TranscriptRenderer()
        var turnCount = 0
        _ = try await controller.switchRuntime(
            to: .agy,
            nativeAgent: nativeAgent,
            hostTools: [],
            onEvent: { event in
                controller.applyRuntimeEvent(event, to: renderer)
                if case .turnEnd = event { turnCount += 1 }
            },
            onStatus: { _ in }
        )
        controller.submit(
            text: "Hop 2 agy prompt",
            images: [],
            renderer: renderer,
            onUpdateUI: {},
            onError: { msg in Issue.record("unexpected agy error: \(msg)") }
        )
        let deadline1 = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        while turnCount < 1 && DispatchTime.now().uptimeNanoseconds < deadline1 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(turnCount == 1)

        // Hop 2 -> 3: switch agy -> native immediately; switchRuntime flushes pending
        // FIFO chain writes before loading canonical messages back into nativeAgent.
        _ = try await controller.switchRuntime(
            to: .native,
            nativeAgent: nativeAgent,
            hostTools: [],
            onEvent: { _ in },
            onStatus: { _ in }
        )
        #expect(try await controller.sessionChain.isActive())
        #expect(nativeAgent.state.messages.count == 4)

        // Simulate a subsequent native turn on hop 3.
        nativeAgent.state.messages.append(contentsOf: [
            .user(UserMessage(content: [.text(TextContent(text: "Hop 3 native prompt"))])),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "Hop 3 native answer"))],
                api: "anthropic-messages",
                provider: "mock",
                model: "mock-native",
                stopReason: .stop
            )),
        ])

        // Hop 3 -> 4: switch native -> agy again; syncNativeMessages flushes hop 3
        // delta and handoff prompt includes all prior native + agy turns without duplicates.
        _ = try await controller.switchRuntime(
            to: .agy,
            nativeAgent: nativeAgent,
            hostTools: [],
            onEvent: { event in
                controller.applyRuntimeEvent(event, to: renderer)
                if case .turnEnd = event { turnCount += 1 }
            },
            onStatus: { _ in }
        )
        controller.submit(
            text: "Hop 4 agy prompt",
            images: [],
            renderer: renderer,
            onUpdateUI: {},
            onError: { msg in Issue.record("unexpected agy error: \(msg)") }
        )
        let deadline2 = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        while turnCount < 2 && DispatchTime.now().uptimeNanoseconds < deadline2 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(turnCount == 2)
        await controller.flushPendingChainRecords()

        let canonical = try await controller.sessionChain.loadNativeContextMessages()
        #expect(canonical.count == 8)

        let rawPrompts = try String(contentsOf: receivedPromptsFile, encoding: .utf8)
            .split(separator: "\n")
            .map { try JSONDecoder().decode(String.self, from: Data($0.utf8)) }
        #expect(rawPrompts.count == 2)
        #expect(rawPrompts[1].contains("Hop 1 native prompt"))
        #expect(rawPrompts[1].contains("Hop 2 agy prompt"))
        #expect(rawPrompts[1].contains("Agy hop reply"))
        #expect(rawPrompts[1].contains("Hop 3 native prompt"))
        #expect(rawPrompts[1].contains("Hop 3 native answer"))

        await controller.close()
    }

    @MainActor
    @Test("Atomic /runtime switch preserves live session on unavailable target and falls back to native when openSession fails")
    func atomicRuntimeSwitchFailureHandling() async throws {
        guard let python = Self.pythonPath else { return }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("kwwk-tui-atomic-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let fakeAgyScript = """
        #!\(python)
        import json, sys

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
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
            elif method == "session/new":
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "agy-live-1", "modelId": "gemini-4-neon-high"}})
        """
        let fakeAgy = try writeExecutableScript(fakeAgyScript, name: "fake-agy-atomic", in: tmp)

        let nativeAgent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: makeDummyModel(), tools: []),
            sessionId: "atomic-sess",
            cwd: tmp.path
        ))
        let controller = ExternalRuntimeController(
            cwd: tmp.path,
            sessionDirectory: tmp,
            sessionId: "atomic-sess",
            driverFactory: { runtime, bin in
                switch runtime {
                case .agy:
                    return AgyDriver(config: AgyDriverConfig(
                        binary: bin ?? fakeAgy.path,
                        wireStopHook: false,
                        materializeSkills: false
                    ))
                case .codex:
                    return UnavailableRuntimeDriver(id: .codex)
                case .claudeCode:
                    return FailingOpenRuntimeDriver(id: .claudeCode)
                default:
                    return NativeAgentDriver()
                }
            },
            ensureAgyInstalled: { _ in fakeAgy.path },
            agyAuthStatus: { AgyAuthStatus(source: .hostDefault) }
        )

        // Start on `.agy`.
        _ = try await controller.switchRuntime(
            to: .agy,
            nativeAgent: nativeAgent,
            hostTools: [],
            onEvent: { _ in },
            onStatus: { _ in }
        )
        #expect(controller.activeRuntime == .agy)
        #expect(await controller.activeSession?.runtimeSessionId == "agy-live-1")

        // 1. Switching to unavailable `.codex` must fail BEFORE closing the live `.agy` session.
        await #expect(throws: RuntimeError.self) {
            _ = try await controller.switchRuntime(
                to: .codex,
                nativeAgent: nativeAgent,
                hostTools: [],
                onEvent: { _ in },
                onStatus: { _ in }
            )
        }
        #expect(controller.activeRuntime == .agy)
        #expect(await controller.activeSession?.runtimeSessionId == "agy-live-1")

        // 2. Switching to available `.claudeCode` whose openSession fails must leave `.native` active (never stranded).
        await #expect(throws: RuntimeError.self) {
            _ = try await controller.switchRuntime(
                to: .claudeCode,
                nativeAgent: nativeAgent,
                hostTools: [],
                onEvent: { _ in },
                onStatus: { _ in }
            )
        }
        #expect(controller.activeRuntime == .native)
        #expect(controller.activeSession == nil)

        await controller.close()
    }

    @MainActor
    @Test("/logout agy closes active agy session and switches back to native")
    func logoutAgyClosesActiveSession() async throws {
        guard let python = Self.pythonPath else { return }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("kwwk-tui-logout-agy-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let fakeAgyScript = """
        #!\(python)
        import json, sys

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
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
            elif method == "session/new":
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "agy-logout-1", "modelId": "gemini-4-neon-high"}})
        """
        let fakeAgy = try writeExecutableScript(fakeAgyScript, name: "fake-agy-logout", in: tmp)
        let managedPaths = AgyAuthPaths(rootDir: tmp.appendingPathComponent("runtimes/agy", isDirectory: true))
        try managedPaths.ensureDirectories()
        try Data("{\"authenticated\":true}".utf8).write(to: managedPaths.markerFile)

        let nativeAgent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: makeDummyModel(), tools: []),
            sessionId: "logout-sess",
            cwd: tmp.path
        ))
        let controller = ExternalRuntimeController(
            cwd: tmp.path,
            sessionDirectory: tmp,
            sessionId: "logout-sess",
            driverFactory: { _, bin in
                AgyDriver(config: AgyDriverConfig(
                    binary: bin ?? fakeAgy.path,
                    wireStopHook: false,
                    materializeSkills: false
                ))
            },
            ensureAgyInstalled: { _ in fakeAgy.path },
            agyAuthStatus: { AgyAuthStatus(source: .kwwkManaged(managedPaths)) }
        )

        _ = try await controller.switchRuntime(
            to: .agy,
            nativeAgent: nativeAgent,
            hostTools: [],
            onEvent: { _ in },
            onStatus: { _ in }
        )
        #expect(controller.activeRuntime == .agy)
        #expect(controller.activeSession != nil)

        let modal = ModalHost(renderModalLines: { _ in }, restoreTranscript: {}, requestRender: {})
        var notifications: [String] = []
        let ctx = SlashContext(
            agent: nativeAgent,
            modal: modal,
            backgroundManager: BackgroundTaskManager(),
            sessionId: "logout-sess",
            notifyBlock: { notifications.append(contentsOf: $0) },
            commitScrollback: { _ in },
            refreshTranscript: {}
        )
        ctx.externalRuntime = controller

        let store = try OAuthStore(url: tmp.appendingPathComponent("oauth.json"))
        await performLogout(ctx, "agy", store: store, agyAuthPaths: managedPaths)

        #expect(controller.activeRuntime == .native)
        #expect(controller.activeSession == nil)
        #expect(!managedPaths.hasStoredCredentials())
        #expect(notifications.joined(separator: "\n").contains("switched back to native"))

        await controller.close()
    }

    @MainActor
    @Test("Cancelling AskTool aborts an active streaming external runtime turn")
    func askAbortCancelsExternalStreamingTurn() async throws {
        guard let python = Self.pythonPath else { return }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("kwwk-tui-ask-abort-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let cancelFlagFile = tmp.appendingPathComponent("cancelled.flag")
        let fakeAgyScript = """
        #!\(python)
        import json, sys, threading

        cancel_flag = \(String(reflecting: cancelFlagFile.path))
        cancelled = threading.Event()

        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        def handle_prompt(mid):
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "working..."}}
            }})
            cancelled.wait(timeout=10)
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "cancelled"}})

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            mid = msg.get("id")
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
            elif method == "session/new":
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "agy-abort-1", "modelId": "gemini-4-neon-high"}})
            elif method == "session/prompt":
                threading.Thread(target=handle_prompt, args=(mid,), daemon=True).start()
            elif method == "session/cancel":
                with open(cancel_flag, "w") as f:
                    f.write("1")
                cancelled.set()
        """
        let fakeAgy = try writeExecutableScript(fakeAgyScript, name: "fake-agy-abort", in: tmp)

        let nativeAgent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: makeDummyModel(), tools: []),
            sessionId: "abort-sess",
            cwd: tmp.path
        ))
        let controller = ExternalRuntimeController(
            cwd: tmp.path,
            sessionDirectory: tmp,
            sessionId: "abort-sess",
            driverFactory: { _, bin in
                AgyDriver(config: AgyDriverConfig(
                    binary: bin ?? fakeAgy.path,
                    wireStopHook: false,
                    materializeSkills: false
                ))
            },
            ensureAgyInstalled: { _ in fakeAgy.path },
            agyAuthStatus: { AgyAuthStatus(source: .hostDefault) }
        )

        let renderer = TranscriptRenderer()
        var turnEnded = false
        _ = try await controller.switchRuntime(
            to: .agy,
            nativeAgent: nativeAgent,
            hostTools: [],
            onEvent: { event in
                controller.applyRuntimeEvent(event, to: renderer)
                if case .turnEnd = event {
                    turnEnded = true
                }
            },
            onStatus: { _ in }
        )

        controller.submit(
            text: "Start slow turn",
            images: [],
            renderer: renderer,
            onUpdateUI: {},
            onError: { _ in }
        )

        let startDeadline = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        while !controller.isStreaming && DispatchTime.now().uptimeNanoseconds < startDeadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(controller.isStreaming)

        let frameStatus = FrameStatusState()
        let retry = TurnRetryState()
        var refreshed = false
        await handleAskAbortRun(
            externalRuntime: controller,
            agent: nativeAgent,
            frameStatus: frameStatus,
            retry: retry,
            onRefresh: { refreshed = true }
        )
        #expect(refreshed)
        if case .aborting = frameStatus.mode {
            // Expected
        } else {
            Issue.record("expected frameStatus.mode == .aborting")
        }

        let endDeadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        while (!turnEnded || !fm.fileExists(atPath: cancelFlagFile.path)) && DispatchTime.now().uptimeNanoseconds < endDeadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(fm.fileExists(atPath: cancelFlagFile.path))
        #expect(turnEnded)

        await controller.close()
    }

    @Test("a prompt sent on turnEnd waits for the ending turn instead of failing", .timeLimit(.minutes(1)))
    @MainActor
    func promptSentOnTurnEndWaitsForTheEndingTurn() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-turn-end-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let session = SlowFinishRuntimeSession()
        let controller = ExternalRuntimeController(
            cwd: tmp.path,
            sessionDirectory: tmp,
            sessionId: "turn-end-1",
            driverFactory: { _, _ in SlowFinishRuntimeDriver(session: session) },
            ensureAgyInstalled: { _ in "/usr/bin/true" },
            agyAuthStatus: { AgyAuthStatus(source: .hostDefault) },
            agyModelList: { _ in [] }
        )
        let nativeAgent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: makeDummyModel(), tools: []),
            sessionId: "turn-end-1",
            cwd: tmp.path
        ))
        let renderer = TranscriptRenderer()
        var errors: [String] = []
        var turnEnds = 0
        func submit(_ text: String) {
            controller.submit(
                text: text, images: [], renderer: renderer, onUpdateUI: {}, onError: { errors.append($0) }
            )
        }
        _ = try await controller.switchRuntime(
            to: .agy,
            model: "mock",
            nativeAgent: nativeAgent,
            hostTools: [],
            onEvent: { event in
                controller.applyRuntimeEvent(event, to: renderer)
                guard case .turnEnd = event else { return }
                turnEnds += 1
                if turnEnds == 1 { submit("second") }
            },
            onStatus: { _ in }
        )

        submit("first")
        while turnEnds < 2, errors.isEmpty {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(errors.isEmpty)
        #expect(session.prompts == ["first", "second"])
        await controller.close()
    }
}

/// Emits `.turnEnd` well before `sendPrompt` returns, and refuses a prompt
/// while one is running, as the ACP session does.
private final class SlowFinishRuntimeSession: RuntimeSession, @unchecked Sendable {
    let runtimeId: RuntimeIdentifier = .agy
    let events: AsyncThrowingStream<RuntimeEvent, Error>
    private let continuation: AsyncThrowingStream<RuntimeEvent, Error>.Continuation
    private let lock = NSLock()
    private var active = false
    private var accepted: [String] = []

    init() {
        (events, continuation) = AsyncThrowingStream<RuntimeEvent, Error>.makeStream()
    }

    var runtimeSessionId: String { get async { "slow-finish" } }
    var currentModel: String { get async { "mock" } }
    var prompts: [String] { lock.withLock { accepted } }

    func sendPrompt(_ text: String, options: RuntimePromptOptions) async throws {
        try lock.withLock {
            if active { throw RuntimeError.invalidState("A prompt turn is already active") }
            active = true
            accepted.append(text)
        }
        continuation.yield(.turnEnd(RuntimeTurnEndInfo(stopReason: .stop)))
        try? await Task.sleep(nanoseconds: 300_000_000)
        lock.withLock { active = false }
    }

    func steer(_ text: String, options: RuntimePromptOptions) async throws {}
    func setModel(_ model: String) async throws {}
    func abort() async {}
    func close() async { continuation.finish() }
    func idleCheck() async -> RuntimeIdleState { RuntimeIdleState(isIdle: true) }
}

private struct SlowFinishRuntimeDriver: RuntimeDriver {
    let id: RuntimeIdentifier = .agy
    let capabilities = RuntimeCapabilities()
    let session: SlowFinishRuntimeSession

    func isAvailable() async -> Bool { true }
    func openSession(_ config: RuntimeSessionConfig) async throws -> any RuntimeSession { session }
    func resumeSession(_ resume: RuntimeResumeConfig) async throws -> any RuntimeSession { session }
}

private final class TestFlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Bool) {
        lock.lock()
        defer { lock.unlock() }
        value = newValue
    }
}

private struct UnavailableRuntimeDriver: RuntimeDriver {
    let id: RuntimeIdentifier
    let capabilities = RuntimeCapabilities()

    func isAvailable() async -> Bool { false }
    func openSession(_ config: RuntimeSessionConfig) async throws -> any RuntimeSession {
        throw RuntimeError.unavailable(runtime: id.rawValue, reason: "unavailable in test")
    }
    func resumeSession(_ resume: RuntimeResumeConfig) async throws -> any RuntimeSession {
        throw RuntimeError.unavailable(runtime: id.rawValue, reason: "unavailable in test")
    }
}

private struct FailingOpenRuntimeDriver: RuntimeDriver {
    let id: RuntimeIdentifier
    let capabilities = RuntimeCapabilities()

    func isAvailable() async -> Bool { true }
    func openSession(_ config: RuntimeSessionConfig) async throws -> any RuntimeSession {
        throw RuntimeError.processFailed("simulated openSession failure")
    }
    func resumeSession(_ resume: RuntimeResumeConfig) async throws -> any RuntimeSession {
        throw RuntimeError.processFailed("simulated resumeSession failure")
    }
}
#endif
