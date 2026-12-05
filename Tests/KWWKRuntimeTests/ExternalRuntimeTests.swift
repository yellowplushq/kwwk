import Foundation
import KWWKAgent
import KWWKAI
import KWWKMCP
import KWWKRuntime
import NIOConcurrencyHelpers
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(SQLite3)
import SQLite3
#endif

@Suite("RuntimeNoticeFailureClassifier")
struct RuntimeNoticeFailureClassifierTests {
    @Test("classifies all six known plain-text upstream failure notices")
    func classifiesAllKnownNotices() throws {
        let individual = try #require(RuntimeNoticeFailureClassifier.classify("⚠ Individual quota reached. Try again later."))
        #expect(individual.category == .quota)
        #expect(individual.outcome == .quotaExhausted)
        #expect(individual.shouldRetry == false)

        let thirdParty = try #require(RuntimeNoticeFailureClassifier.classify("⚠ Third-party quota reached for this model."))
        #expect(thirdParty.category == .quota)
        #expect(thirdParty.outcome == .quotaExhausted)

        let verify = try #require(RuntimeNoticeFailureClassifier.classify("⚠ Verification required before continuing."))
        #expect(verify.category == .authentication)
        #expect(verify.outcome == .accessDenied)

        let unauth = try #require(RuntimeNoticeFailureClassifier.classify("⚠ Unauthenticated (code 401): token expired"))
        #expect(unauth.category == .authentication)
        #expect(unauth.outcome == .signInRequired)

        let region = try #require(RuntimeNoticeFailureClassifier.classify("Error: FAILED_PRECONDITION: User location is not supported for the API use."))
        #expect(region.category == .invalidRequest)
        #expect(region.outcome == .requestRejected)

        let terminated = try #require(RuntimeNoticeFailureClassifier.classify("⚠ Agent execution terminated unexpectedly"))
        #expect(terminated.providerCode == "agent_execution_terminated")
        #expect(terminated.shouldRetry == false)

        // Normal prose and code-fenced examples MUST NOT trigger false positives!
        #expect(RuntimeNoticeFailureClassifier.classify("All tests passed cleanly!") == nil)
        #expect(RuntimeNoticeFailureClassifier.classify("No further verification required.") == nil)
        #expect(RuntimeNoticeFailureClassifier.classify("Show 'Email verification required' on 403 responses.") == nil)
        #expect(RuntimeNoticeFailureClassifier.classify("The docs note that individual quota reached errors return 429.") == nil)
        #expect(RuntimeNoticeFailureClassifier.classify("```\n⚠ Verification required\n```") == nil)
        #expect(RuntimeNoticeFailureClassifier.classify(
            "When explaining Google errors, FAILED_PRECONDITION with user location is not supported means region restriction. "
                + String(repeating: "More prose explanation. ", count: 25)
        ) == nil)
    }
}

#if os(macOS) || os(Linux)

@Suite("External CLI, ACP, Agy, ClaudeCode, and Codex runtimes")
struct ExternalRuntimeTests {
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

    private func isProcessAliveAndNotZombie(_ pid: Int32) -> Bool {
        guard kill(pid, 0) == 0 else { return false }
        #if os(Linux)
        // Inside Linux containers where PID 1 does not reap orphaned zombies,
        // `kill(pid, 0)` still succeeds for dead processes in `Z` (zombie) state.
        if let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
           let closeParen = stat.lastIndex(of: ")") {
            let afterParen = stat[stat.index(after: closeParen)...].trimmingCharacters(in: .whitespaces)
            if afterParen.first == "Z" || afterParen.first == "X" {
                return false
            }
        }
        #endif
        return true
    }

    // MARK: - StdioProcessSupervisor process-group cleanup

    @Test("StdioProcessSupervisor terminates process group including grandchildren with no orphans")
    func stdioProcessSupervisorGroupTermination() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-proc-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let grandchildPidFile = tmp.appendingPathComponent("grandchild.pid")
        let script = """
        #!\(python)
        import os, subprocess, sys, time
        child = subprocess.Popen(["/bin/sleep", "60"])
        with open(\(String(reflecting: grandchildPidFile.path)), "w") as f:
            f.write(str(child.pid))
        sys.stdout.write("READY\\n")
        sys.stdout.flush()
        time.sleep(60)
        """
        let exe = try writeExecutableScript(script, name: "spawn_tree.py", in: tmp)
        let supervisor = StdioProcessSupervisor(config: StdioProcessConfig(command: exe.path, cwd: tmp.path))
        let lines = try supervisor.start()

        var sawReady = false
        for try await line in lines {
            if String(decoding: line, as: UTF8.self) == "READY" {
                sawReady = true
                break
            }
        }
        #expect(sawReady)
        let grandchildPid = try #require(Int32(try String(contentsOf: grandchildPidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(isProcessAliveAndNotZombie(grandchildPid))

        await supervisor.terminate(graceMs: 300)
        #expect(!supervisor.isRunning)

        // Poll briefly for kernel signal teardown under heavy CI CPU load.
        let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        while isProcessAliveAndNotZombie(grandchildPid) && DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(!isProcessAliveAndNotZombie(grandchildPid))
    }

    // MARK: - AgyDriver + ACPClient full lifecycle

    @Test("AgyDriver + ACPClient: streaming, _meta append, MCP filtering, steer takeover, set_model, Stop hook, stall recovery, noticeFailure")
    func agyDriverEndToEnd() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-agy-e2e-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let stateFile = tmp.appendingPathComponent("agy_state.json")
        let fakeAgyScript = """
        #!\(python)
        import json, os, sys, threading, time, urllib.request

        STATE_FILE = \(String(reflecting: stateFile.path))
        args = sys.argv[1:]
        lock = threading.Lock()
        cancelled = threading.Event()
        meta_recorded = {}
        mcp_info = {}
        current_model = "gemini-3.5-pro"

        def load_persisted():
            if os.path.exists(STATE_FILE):
                with open(STATE_FILE) as f:
                    return json.load(f)
            return {"spawns": 0, "stalled_once": False, "models": [], "meta": None, "mcp_tools": []}

        def save_persisted(d):
            with open(STATE_FILE, "w") as f:
                json.dump(d, f)

        persisted = load_persisted()
        persisted["spawns"] += 1
        save_persisted(persisted)

        def send(obj):
            with lock:
                sys.stdout.write(json.dumps(obj) + "\\n")
                sys.stdout.flush()

        def call_mcp(method, params=None):
            if not mcp_info:
                return None
            url = mcp_info["url"]
            headers = {"Content-Type": "application/json"}
            for h in mcp_info.get("headers", []):
                headers[h["name"]] = h["value"]
            payload = {"jsonrpc": "2.0", "id": 1, "method": method}
            if params is not None:
                payload["params"] = params
            req = urllib.request.Request(url, data=json.dumps(payload).encode(), headers=headers, method="POST")
            with urllib.request.urlopen(req, timeout=5) as resp:
                return json.loads(resp.read().decode())

        def fire_stop_hook():
            cb_url = os.environ.get("KWWK_AGY_STOP_CALLBACK_URL")
            cb_tok = os.environ.get("KWWK_AGY_STOP_CALLBACK_TOKEN")
            if cb_url and cb_tok:
                req = urllib.request.Request(
                    cb_url,
                    data=b'{"event":"Stop"}',
                    headers={"Authorization": f"Bearer {cb_tok}", "Content-Type": "application/json"},
                    method="POST"
                )
                try:
                    urllib.request.urlopen(req, timeout=3).read()
                except Exception:
                    pass

        def handle_prompt(mid, params):
            cancelled.clear()
            prompt_blocks = params.get("prompt") or []
            text = " ".join(b.get("text", "") for b in prompt_blocks if b.get("type") == "text")

            if "TRIGGER_STALL" in text:
                p = load_persisted()
                if not p.get("stalled_once"):
                    p["stalled_once"] = True
                    save_persisted(p)
                    # Intentionally hang silently to exercise ACP_STALL_MS watchdog.
                    time.sleep(30)
                    return
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Recovered after stall!"}}
                }})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                fire_stop_hook()
                return

            if "TRIGGER_QUOTA" in text:
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "⚠ Individual quota reached"}}
                }})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                fire_stop_hook()
                return

            if "SLOW_STEERABLE" in text:
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Starting slow task..."}}
                }})
                for _ in range(100):
                    if cancelled.is_set():
                        send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "cancelled"}})
                        return
                    time.sleep(0.02)
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                return

            # Call host MCP server to verify tools/list filtering and tool execution!
            if "CHECK_MCP" in text:
                listed = call_mcp("tools/list")
                names = [t["name"] for t in listed["result"]["tools"]]
                p = load_persisted()
                p["mcp_tools"] = names
                save_persisted(p)
                called = call_mcp("tools/call", {"name": "host_ping", "arguments": {"msg": "hello"}})
                tool_text = called["result"]["content"][0]["text"]
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "checking host tool"}}
                }})
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"MCP={tool_text} MODEL={current_model}"}}
                }})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn", "usage": {"inputTokens": 12, "outputTokens": 7}}})
                fire_stop_hook()
                return

            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"Echo: {text}"}}
            }})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
            fire_stop_hook()

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            mid = msg.get("id")
            params = msg.get("params") or {}
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentInfo": {"name": "fake-agy"}}})
            elif method in ("session/new", "session/load", "session/resume"):
                servers = params.get("mcpServers") or []
                if servers:
                    mcp_info = servers[0]
                p = load_persisted()
                p["meta"] = params.get("_meta")
                save_persisted(p)
                sid = params.get("sessionId") or "agy-sess-1"
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": sid, "modelId": current_model}})
            elif method == "session/set_model":
                current_model = params.get("modelId", current_model)
                p = load_persisted()
                p["models"].append(current_model)
                save_persisted(p)
                send({"jsonrpc": "2.0", "id": mid, "result": {"ok": True}})
            elif method == "session/cancel":
                cancelled.set()
            elif method == "session/prompt":
                threading.Thread(target=handle_prompt, args=(mid, params), daemon=True).start()
        """
        let fakeAgy = try writeExecutableScript(fakeAgyScript, name: "fake-agy", in: tmp)

        let bashTool = AgentTool(name: "bash", label: "bash", description: "built-in bash", parameters: .object(["type": "object"])) { _, _, _, _ in
            AgentToolResult(content: [.text(TextContent(text: "should-not-export"))])
        }
        let hostPing = AgentTool(name: "host_ping", label: "Host Ping", description: "Ping host", parameters: .object(["type": "object"])) { _, args, _, _ in
            let msg: String = if case .string(let s)? = args["msg"] { s } else { "" }
            return AgentToolResult(content: [.text(TextContent(text: "pong:\(msg)"))])
        }

        let driver = AgyDriver(config: AgyDriverConfig(
            binary: fakeAgy.path,
            defaultStallTimeoutMs: 1_500,
            maxStallRecoveries: 2,
            wireStopHook: true,
            materializeSkills: false
        ))
        #expect(await driver.isAvailable())

        let session = try await driver.openSession(RuntimeSessionConfig(
            cwd: tmp.path,
            model: "gemini-3.5-pro",
            systemPromptAppend: "Always be concise.",
            tools: [bashTool, hostPing]
        ))

        let eventsBox = NIOLockedValueBox<[RuntimeEvent]>([])
        let sawSlowStart = NIOLockedValueBox(false)
        let consumer = Task {
            do {
                for try await ev in session.events {
                    eventsBox.withLockedValue { $0.append(ev) }
                    if case .textDelta(let d) = ev, d.contains("Starting slow task") {
                        sawSlowStart.withLockedValue { $0 = true }
                    }
                }
            } catch {}
        }

        // 1. Verify MCP host tool bridge + built-in tool exclusion + _meta.antigravity.systemPrompt.append + Stop hook idle
        try await session.sendPrompt("CHECK_MCP")
        // Poll briefly for Stop hook HTTP callback to land under CI load
        let hookDeadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        while !(await session.idleCheck().isIdle) && DispatchTime.now().uptimeNanoseconds < hookDeadline {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        let idleAfterCheck = await session.idleCheck()
        #expect(idleAfterCheck.isIdle)
        #expect(idleAfterCheck.stopHookIdle == true)

        let persisted1 = try JSONSerialization.jsonObject(with: try Data(contentsOf: stateFile)) as? [String: Any]
        let mcpTools = persisted1?["mcp_tools"] as? [String] ?? []
        #expect(mcpTools == ["host_ping"])
        #expect(!mcpTools.contains("bash"))
        let meta = persisted1?["meta"] as? [String: Any]
        let antigravity = meta?["antigravity"] as? [String: Any]
        let sysPrompt = antigravity?["systemPrompt"] as? [String: Any]
        #expect(sysPrompt?["append"] as? String == "Always be concise.")

        // 2. Same-engine setModel
        try await session.setModel("claude-sonnet-5")
        #expect(await session.currentModel == "claude-sonnet-5")

        // 3. Mid-turn steer (promptTakeover) — wait deterministically for slow task start
        let slowTurn = Task {
            try await session.sendPrompt("SLOW_STEERABLE")
        }
        let steerDeadline = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        while !sawSlowStart.withLockedValue({ $0 }) && DispatchTime.now().uptimeNanoseconds < steerDeadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        // Overlapping sendPrompt during an active turn must be rejected.
        await #expect(throws: RuntimeError.self) {
            try await session.sendPrompt("OVERLAPPING_PROMPT")
        }
        try await session.steer("STEERED_NOW")
        try await slowTurn.value

        // 4. ACP_STALL_MS watchdog recovery
        try await session.sendPrompt("TRIGGER_STALL")

        // 5. Notice failure classification on end_turn
        try await session.sendPrompt("TRIGGER_QUOTA")

        await session.close()
        await consumer.value

        let events = eventsBox.withLockedValue { $0 }
        let fullText = events.compactMap { if case .textDelta(let d) = $0 { return d }; return nil }.joined()
        #expect(fullText.contains("MCP=pong:hello"))
        #expect(fullText.contains("Echo: STEERED_NOW"))
        #expect(fullText.contains("Recovered after stall!"))
        #expect(events.contains(where: { if case .thinkingDelta("checking host tool") = $0 { return true }; return false }))
        #expect(events.contains(where: {
            if case .noticeFailure(let f) = $0 { return f.category == .quota }
            return false
        }))
    }

    // MARK: - AgySkillsMaterializer

    @Test("AgySkillsMaterializer resolves external symlinks, enforces 20_480 B budget, and prunes stale skills")
    func agySkillsMaterializer() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-skills-mat-\(UUID().uuidString.lowercased())", isDirectory: true)
        let externalStore = tmp.appendingPathComponent("external-skills", isDirectory: true)
        let symlinkRoot = tmp.appendingPathComponent("linked-skills", isDirectory: true)
        let workspace = tmp.appendingPathComponent("workspace", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: externalStore, withIntermediateDirectories: true)
        try fm.createDirectory(at: symlinkRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        // Skill A: 12 KB
        let skillASrc = externalStore.appendingPathComponent("alpha", isDirectory: true)
        try fm.createDirectory(at: skillASrc, withIntermediateDirectories: true)
        try String(repeating: "a", count: 12_000).write(to: skillASrc.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let skillALink = symlinkRoot.appendingPathComponent("alpha")
        try fm.createSymbolicLink(at: skillALink, withDestinationURL: skillASrc)

        // Skill B: 12 KB (exceeds 20_480 B combined with alpha)
        let skillBSrc = externalStore.appendingPathComponent("beta", isDirectory: true)
        try fm.createDirectory(at: skillBSrc, withIntermediateDirectories: true)
        try String(repeating: "b", count: 12_000).write(to: skillBSrc.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

        // Skill C: 4 KB (fits alongside alpha -> 16_000 <= 20_480)
        let skillCSrc = externalStore.appendingPathComponent("gamma", isDirectory: true)
        try fm.createDirectory(at: skillCSrc, withIntermediateDirectories: true)
        try String(repeating: "c", count: 4_000).write(to: skillCSrc.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

        // Unmanaged user skill already inside .agent/skills/
        let userSkill = workspace.appendingPathComponent(".agent/skills/user-custom", isDirectory: true)
        try fm.createDirectory(at: userSkill, withIntermediateDirectories: true)
        try "mine".write(to: userSkill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

        let materializer = AgySkillsMaterializer()
        #expect(materializer.budgetBytes == 20_480)

        let report1 = try materializer.materialize(
            skills: [
                AgySkillSource(name: "alpha", sourceDirectory: skillALink),
                AgySkillSource(name: "beta", sourceDirectory: skillBSrc),
                AgySkillSource(name: "gamma", sourceDirectory: skillCSrc),
            ],
            cwd: workspace
        )
        #expect(report1.materialized == ["alpha", "gamma"])
        #expect(report1.skippedOverBudget == ["beta"])
        #expect(report1.totalBytes == 16_000)

        // Materialized alpha must be a real directory/file inside workspace, NOT a symlink!
        let materializedAlpha = workspace.appendingPathComponent(".agent/skills/alpha")
        let attrs = try fm.attributesOfItem(atPath: materializedAlpha.path)
        #expect((attrs[.type] as? FileAttributeType) == .typeDirectory)
        #expect(fm.fileExists(atPath: materializedAlpha.appendingPathComponent("SKILL.md").path))

        // Second pass drops `gamma`: stale `gamma` is removed, `user-custom` is untouched.
        let report2 = try materializer.materialize(
            skills: [AgySkillSource(name: "alpha", sourceDirectory: skillALink)],
            cwd: workspace
        )
        #expect(report2.removedStale == ["gamma"])
        #expect(!fm.fileExists(atPath: workspace.appendingPathComponent(".agent/skills/gamma").path))
        #expect(fm.fileExists(atPath: userSkill.appendingPathComponent("SKILL.md").path))

        // Hardening (B1): poisoned manifest entries cannot delete files outside `.agent/skills/`,
        // symlink cycles do not overflow the stack, and broken symlinks at targetDir are cleanly replaced.
        let outsideFile = workspace.appendingPathComponent(".agent/precious.txt")
        try "keep me".write(to: outsideFile, atomically: true, encoding: .utf8)
        let manifestURL = workspace.appendingPathComponent(".agent/skills/\(AgySkillsMaterializer.manifestFilename)")
        let poisoned = ["../precious.txt", ".", "..", AgySkillsMaterializer.manifestFilename, "sub/dir"]
        try JSONEncoder().encode(poisoned).write(to: manifestURL)

        // Create a symlink cycle inside a skill and a broken symlink at its target path.
        let cyclicSrc = externalStore.appendingPathComponent("cyclic", isDirectory: true)
        try fm.createDirectory(at: cyclicSrc, withIntermediateDirectories: true)
        try "cyclic skill".write(to: cyclicSrc.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: cyclicSrc.appendingPathComponent("loop"), withDestinationURL: cyclicSrc)

        let brokenTarget = workspace.appendingPathComponent(".agent/skills/cyclic")
        try fm.createSymbolicLink(atPath: brokenTarget.path, withDestinationPath: "/nonexistent/dangling/path")

        let report3 = try materializer.materialize(
            skills: [
                AgySkillSource(name: "cyclic", sourceDirectory: cyclicSrc),
                AgySkillSource(name: AgySkillsMaterializer.manifestFilename, sourceDirectory: skillASrc),
            ],
            cwd: workspace
        )
        #expect(report3.materialized == ["cyclic"])
        #expect(fm.fileExists(atPath: outsideFile.path))
        #expect(fm.fileExists(atPath: manifestURL.path))
        #expect(fm.fileExists(atPath: brokenTarget.appendingPathComponent("SKILL.md").path))
    }

    @Test("StdioProcessSupervisor resets started on failure and rejects directories in findExecutable; ACPClient pre-cancelled request does not hang")
    func processStartResetAndACPCancellation() async throws {
        // Directory with +x must not be returned by findExecutable.
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-dir-exe-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        #expect(StdioProcessSupervisor.findExecutable(tmpDir.path) == nil)

        // Failed start() must reset started=false so isRunning is false and waitForExit() returns immediately.
        let badSup = StdioProcessSupervisor(config: StdioProcessConfig(command: "/nonexistent/binary/xyz"))
        #expect(throws: RuntimeError.self) {
            _ = try badSup.start()
        }
        #expect(!badSup.isRunning)
        let exitStatus = await badSup.waitForExit()
        #expect(exitStatus.code == 0)

        // Pre-cancelled ACPClient.request throws CancellationError immediately without hanging.
        let client = ACPClient(config: ACPClientConfig(process: StdioProcessConfig(command: "/bin/cat")))
        let cancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.request(method: "ping", params: nil, timeoutMs: 5_000)
        }
        await #expect(throws: CancellationError.self) {
            _ = try await cancelledTask.value
        }
    }

    // MARK: - AgySessionRebaser

    @Test("AgySessionRebaser updates SQLite cwd safely and refuses active WAL")
    func agySessionRebaser() throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-rebase-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let dbURL = tmp.appendingPathComponent("sessions.db")
        // Seed a SQLite database via python3 (works identically on Darwin & Linux).
        let seed = Process()
        seed.executableURL = URL(fileURLWithPath: python)
        seed.arguments = [
            "-c",
            """
            import sqlite3, sys
            conn = sqlite3.connect(sys.argv[1])
            conn.execute('CREATE TABLE sessions (id TEXT PRIMARY KEY, cwd TEXT)')
            conn.execute('INSERT INTO sessions (id, cwd) VALUES (?, ?)', ('s1', '/old/path'))
            conn.execute('INSERT INTO sessions (id, cwd) VALUES (?, ?)', ('s2', '/other/path'))
            conn.commit()
            conn.close()
            """,
            dbURL.path,
        ]
        try seed.run()
        seed.waitUntilExit()
        #expect(seed.terminationStatus == 0)

        let rebaser = AgySessionRebaser()

        // Active non-empty WAL and rollback journal files must be refused by default.
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        try Data("active-wal-bytes".utf8).write(to: walURL)
        #expect(throws: AgySessionRebaseError.activeWALPresent(walURL.path)) {
            try rebaser.rebaseSQLiteDatabase(at: dbURL, oldCwd: "/old/path", newCwd: "/new/path")
        }
        try FileManager.default.removeItem(at: walURL)

        let journalURL = URL(fileURLWithPath: dbURL.path + "-journal")
        try Data("active-journal-bytes".utf8).write(to: journalURL)
        #expect(throws: AgySessionRebaseError.activeWALPresent(journalURL.path)) {
            try rebaser.rebaseSQLiteDatabase(at: dbURL, oldCwd: "/old/path", newCwd: "/new/path")
        }
        try FileManager.default.removeItem(at: journalURL)

        // Clean rebase updates only the matching row.
        let res = try rebaser.rebaseSQLiteDatabase(at: dbURL, sessionId: "s1", oldCwd: "/old/path", newCwd: "/new/path")
        #expect(res.rowsUpdated == 1)

        // Also verify JSON metadata rebase.
        let metaURL = tmp.appendingPathComponent("meta.json")
        try Data(#"{"cwd":"/old/path","id":"s1"}"#.utf8).write(to: metaURL)
        let jsonRes = try rebaser.rebaseJSONMetadata(in: tmp, oldCwd: "/old/path", newCwd: "/new/path")
        #expect(jsonRes.jsonFilesUpdated == 1)
        let updatedMeta = try String(contentsOf: metaURL, encoding: .utf8)
        #expect(updatedMeta.contains("/new/path"))
    }

    // MARK: - AgyAuthManager & AgyTokenRenewer

    @Test("AgyAuthManager captures authorizeURL via open shim, completes loopback callback, queries usage, and AgyTokenRenewer refreshes token")
    func agyAuthAndTokenRenewer() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-agy-auth-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fakeAgyAuthScript = """
        #!\(python)
        import http.server, json, os, subprocess, sys, threading, urllib.parse

        args = sys.argv[1:]

        # Mode 1: `agy -p /usage --output-format json`
        if "-p" in args and "/usage" in args:
            print(json.dumps({"plan": "pro", "remainingPercent": 87}))
            sys.exit(0)

        # Mode 2: `agy models --gemini-dir <dir>` (token renewer)
        if args and args[0] == "models":
            gdir = args[args.index("--gemini-dir") + 1]
            tok_path = os.path.join(gdir, "antigravity-oauth-token")
            with open(tok_path, "rb") as f:
                old = json.loads(f.read().decode())
            old["access_token"] = "refreshed-by-official-agy"
            old["refreshed"] = True
            with open(tok_path, "wb") as f:
                f.write(json.dumps(old).encode())
            print("gemini-3.5-pro")
            sys.exit(0)

        # Mode 3: `agy acp` (authenticate flow)
        app_data_dir = args[args.index("--app-data-dir") + 1] if "--app-data-dir" in args else os.environ.get("AGY_APP_DATA_DIR", ".")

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
            elif method == "authenticate":
                assert os.environ.get("DISPLAY") == ":0", "DISPLAY=:0 must be set"
                got_code = {}
                done = threading.Event()

                class Handler(http.server.BaseHTTPRequestHandler):
                    def do_GET(self):
                        parsed = urllib.parse.urlparse(self.path)
                        qs = urllib.parse.parse_qs(parsed.query)
                        got_code["code"] = (qs.get("code") or [""])[0]
                        got_code["state"] = (qs.get("state") or [""])[0]
                        self.send_response(200)
                        self.end_headers()
                        self.wfile.write(b"ok")
                        done.set()
                    def log_message(self, *a):
                        pass

                srv = http.server.HTTPServer(("127.0.0.1", 0), Handler)
                port = srv.server_address[1]
                t = threading.Thread(target=srv.handle_request, daemon=True)
                t.start()

                redirect_uri = f"http://127.0.0.1:{port}/auth/callback"
                auth_url = f"https://accounts.example.test/oauth?redirect_uri={urllib.parse.quote(redirect_uri, safe='')}&state=xyz"
                opener = "open" if sys.platform == "darwin" else "xdg-open"
                subprocess.run([opener, auth_url], check=True)

                done.wait(timeout=10)
                srv.server_close()

                tok_path = os.path.join(app_data_dir, "antigravity-oauth-token")
                with open(tok_path, "wb") as f:
                    f.write(json.dumps({"access_token": "tok-" + got_code.get("code", ""), "state": got_code.get("state", "")}).encode())
                send({"jsonrpc": "2.0", "id": mid, "result": {"authenticated": True}})
        """
        let fakeAgy = try writeExecutableScript(fakeAgyAuthScript, name: "fake-agy-auth", in: tmp)

        let authManager = AgyAuthManager(binary: fakeAgy.path)

        // 1. startLogin + completeLogin via open shim & local loopback forwarding
        let pending = try await authManager.startLogin(timeoutMs: 10_000)
        #expect(pending.callbackPort > 0)
        #expect(pending.callbackPath == "/auth/callback")
        #expect(pending.authorizeURL.absoluteString.contains("accounts.example.test/oauth"))

        let callbackURL = try #require(URL(string: "http://127.0.0.1:\(pending.callbackPort)/auth/callback?code=pkce-123&state=xyz"))
        let completion = try await authManager.completeLogin(loginId: pending.loginId, callbackURL: callbackURL)
        let tokenJSON = try JSONDecoder().decode(JSONValue.self, from: completion.tokenData)
        #expect(tokenJSON["access_token"] == .string("tok-pkce-123"))
        #expect(tokenJSON["state"] == .string("xyz"))

        // 2. queryUsage via `agy -p /usage --output-format json`
        let usage = try await authManager.queryUsage(timeoutMs: 10_000)
        #expect(usage.rawJSON["plan"] == .string("pro"))
        #expect(usage.rawJSON["remainingPercent"] == .int(87))

        // 3. AgyTokenRenewer via `agy models --gemini-dir <temp>`
        let renewer = AgyTokenRenewer(binary: fakeAgy.path)
        let renewedData = try await renewer.renew(tokenData: completion.tokenData, timeoutMs: 10_000)
        let renewedJSON = try JSONDecoder().decode(JSONValue.self, from: renewedData)
        #expect(renewedJSON["access_token"] == .string("refreshed-by-official-agy"))
        #expect(renewedJSON["refreshed"] == .bool(true))
    }

    // MARK: - ClaudeCodeDriver & CodexDriver

    @Test("ClaudeCodeDriver streams NDJSON events and injects MCP loopback config")
    func claudeCodeDriver() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-claude-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fakeClaudeScript = """
        #!\(python)
        import json, sys
        args = sys.argv[1:]
        mcp_path = args[args.index("--mcp-config") + 1]
        with open(mcp_path) as f:
            cfg = json.load(f)
        assert "host" in cfg["mcpServers"]
        assert "--" in args, "missing -- separator before prompt"
        prompt_text = args[args.index("--") + 1]
        model = args[args.index("--model") + 1] if "--model" in args else "default"
        print(json.dumps({"type": "system", "subtype": "init", "session_id": "cc-sess-99"}))
        print(json.dumps({"type": "stream_event", "event": {"type": "message_start"}}))
        print(json.dumps({"type": "stream_event", "event": {"delta": {"type": "text_delta", "text": f"Hello from {model} ({prompt_text}) "}}}))
        print(json.dumps({"type": "assistant", "message": {"content": [{"type": "text", "text": "duplicate-should-skip"}, {"type": "tool_use", "id": "t1", "name": "ping", "input": {}}]}}))
        print(json.dumps({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t1", "content": "pong"}]}}))
        print(json.dumps({"type": "assistant", "message": {"content": [{"type": "text", "text": "Second-turn-reply"}]}}))
        print(json.dumps({"type": "result", "is_error": False, "usage": {"input_tokens": 5, "output_tokens": 4}, "total_cost_usd": 0.001}))
        """
        let fakeClaude = try writeExecutableScript(fakeClaudeScript, name: "fake-claude", in: tmp)

        let driver = ClaudeCodeDriver(config: ClaudeCodeDriverConfig(binary: fakeClaude.path))
        #expect(await driver.isAvailable())
        let session = try await driver.openSession(RuntimeSessionConfig(cwd: tmp.path, model: "claude-sonnet-5"))

        let eventsBox = NIOLockedValueBox<[RuntimeEvent]>([])
        let consumer = Task {
            do {
                for try await ev in session.events { eventsBox.withLockedValue { $0.append(ev) } }
            } catch {}
        }

        // Dash-prefixed prompt must pass through `--` cleanly without being parsed as a CLI flag.
        try await session.sendPrompt("-flag-like-prompt")
        #expect(await session.runtimeSessionId == "cc-sess-99")
        try await session.setModel("claude-opus-4-8")
        try await session.sendPrompt("Again")
        await session.close()
        await consumer.value

        let text = eventsBox.withLockedValue { $0 }.compactMap { if case .textDelta(let d) = $0 { return d }; return nil }.joined()
        #expect(text.contains("Hello from claude-sonnet-5 (-flag-like-prompt)"))
        #expect(!text.contains("duplicate-should-skip"))
        #expect(text.contains("Second-turn-reply"))
        #expect(text.contains("Hello from claude-opus-4-8 (Again)"))
    }

    @Test("CodexDriver streams JSONL events and injects MCP loopback config")
    func codexDriver() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-codex-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fakeCodexScript = """
        #!\(python)
        import json, os, sys
        args = sys.argv[1:]
        assert "exec" in args and "--json" in args and "--" in args
        assert os.environ.get("KWWK_CODEX_MCP_BEARER_TOKEN"), "bearer token env missing"
        print(json.dumps({"type": "thread.started", "thread_id": "codex-thr-7"}))
        print(json.dumps({"type": "item.completed", "item": {"type": "reasoning", "text": "thinking"}}))
        print(json.dumps({"type": "item.completed", "item": {"type": "agent_message", "text": "Codex reply ok"}}))
        print(json.dumps({"type": "turn.completed", "usage": {"input_tokens": 9, "output_tokens": 3}}))
        """
        let fakeCodex = try writeExecutableScript(fakeCodexScript, name: "fake-codex", in: tmp)

        let driver = CodexDriver(config: CodexDriverConfig(binary: fakeCodex.path))
        #expect(await driver.isAvailable())
        let session = try await driver.openSession(RuntimeSessionConfig(cwd: tmp.path, model: "gpt-5.4"))

        let eventsBox = NIOLockedValueBox<[RuntimeEvent]>([])
        let consumer = Task {
            do {
                for try await ev in session.events { eventsBox.withLockedValue { $0.append(ev) } }
            } catch {}
        }

        try await session.sendPrompt("Run check")
        #expect(await session.runtimeSessionId == "codex-thr-7")
        await session.close()
        await consumer.value

        let events = eventsBox.withLockedValue { $0 }
        #expect(events.contains(where: { if case .thinkingDelta("thinking") = $0 { return true }; return false }))
        #expect(events.contains(where: { if case .textDelta("Codex reply ok") = $0 { return true }; return false }))
    }
}

#endif
