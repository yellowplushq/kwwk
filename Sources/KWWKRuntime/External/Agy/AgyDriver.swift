import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import KWWKAgent
import KWWKAI
import KWWKMCP
import NIOConcurrencyHelpers

/// Configuration for `AgyDriver`.
public struct AgyDriverConfig: Sendable {
    /// Path or executable name of the official unmodified `agy` CLI binary.
    public var binary: String
    /// Optional `--app-data-dir` passed to `agy acp`.
    public var appDataDir: String?
    /// Optional `--gemini-dir` passed to `agy acp`.
    public var geminiDir: String?
    /// Additional CLI arguments passed after `acp`.
    public var extraArgs: [String]
    /// Default stream inactivity watchdog (`ACP_STALL_MS`).
    public var defaultStallTimeoutMs: Int
    /// Maximum bounded automatic reopen attempts after a stream stall.
    public var maxStallRecoveries: Int
    /// Wire an official Antigravity `Stop` hook back to the loopback server so
    /// `idleCheck()` accurately reports `fullyIdle`.
    public var wireStopHook: Bool
    /// Optional explicit path where `hooks.json` should be written; when `nil`
    /// and `wireStopHook == true`, `hooks.json` is written inside the isolated
    /// `--gemini-dir` (`<geminiDir>/config/hooks.json`, defaulting to an
    /// ephemeral per-session directory under `temporaryDirectory`) so the user's
    /// workspace `<cwd>/.agent/` is never modified.
    public var hooksConfigPath: URL?
    /// Materialize enabled skills into `<geminiDir>/config/skills/` within the
    /// 20 KB budget before opening the session (never polluting `<cwd>/.agent/`).
    public var materializeSkills: Bool
    /// Skill byte budget when `materializeSkills == true` (defaults to 20,480 B).
    public var skillsBudgetBytes: Int
    /// Optional permission handler for ACP `session/request_permission`.
    public var permissionHandler: (@Sendable (ACPRequestPermissionParams) async -> ACPPermissionOutcome)?

    /// Maximum time (in seconds) after a turn finishes to wait for an async
    /// `Stop` hook callback when no `Stop` hook was received during the turn.
    /// Prevents permanent deadlocks if `agy` fails to invoke the hook.
    public var stopHookGraceSeconds: TimeInterval
    /// Maximum time (in seconds) after a turn finishes to stay busy when a
    /// `Stop` hook explicitly reported `fullyIdle: false` (`stopHookSignal == .busy`)
    /// without a subsequent `fullyIdle: true` callback. Prevents a missed or
    /// dropped follow-up Stop hook from permanently wedging idle eviction.
    public var stopHookBusyTimeoutSeconds: TimeInterval
    /// Pass `--dangerously-skip-permissions` to `agy acp` so headless ACP turns
    /// auto-approve tool permissions without secondary review-guardian calls.
    /// Defaults to `false` as a conservative library default for non-sandbox
    /// hosts; sandboxed callers (such as `AirBuildEnvironment`) should
    /// explicitly pass `dangerouslySkipPermissions: true`.
    public var dangerouslySkipPermissions: Bool
    /// Optional `--log-file <path>` passed to `agy acp` for CLI diagnostics.
    public var logFilePath: String?

    /// Maximum duration (in milliseconds) allowed for each connect-phase ACP RPC
    /// (`initialize`, `authenticate`, `session/new`, `session/resume`, `session/load`).
    public var connectTimeoutMs: Int

    /// Allow `agy acp` to open an interactive local browser OAuth loopback flow
    /// during session startup when no valid cached credentials are available.
    ///
    /// Defaults to `false` so non-interactive `AgyDriver` sessions inject
    /// `SSH_CONNECTION=1` (when `SSH_CONNECTION` is unset), allowing `agy acp`
    /// to authenticate with cached/refreshable keyring tokens while failing fast
    /// instead of hanging indefinitely on a browser sign-in callback.
    public var allowInteractiveBrowserAuth: Bool

    /// Strategy used when `steer(_:)` is called during an active `agy acp` turn.
    ///
    /// Defaults to `.concurrentPrompt`, which sends a concurrent `session/prompt`
    /// directly without `session/cancel` so `agy acp` cleanly supersedes the
    /// earlier prompt lease while keeping running background/foreground tasks
    /// and subagents alive.
    public var steerStrategy: ACPSteerStrategy

    /// Suppress Plan Mode (`enter_plan_mode` / `exit_plan_mode`) in autonomous
    /// headless ACP sessions via a managed `PreToolUse` deny hook, an explicit
    /// system-prompt directive, and permission-handler guards. Defaults to
    /// `dangerouslySkipPermissions` so sandboxed autonomous callers opt in
    /// automatically while interactive callers keep default behavior.
    public var suppressPlanMode: Bool

    /// Optional ACP session mode applied via `session/set_mode` after opening
    /// or resuming a session when advertised by `agy acp` (e.g. `"auto"`).
    /// Defaults to `"auto"` when `suppressPlanMode` is `true`, otherwise `nil`.
    public var defaultSessionMode: String?

    /// Pre-inline compact parameter signatures for core host MCP tools (tools
    /// matching `inlineMCPToolSchemaPrefixes` such as `bot_*`, plus `pinDirect`
    /// tools) into `_meta.antigravity.systemPrompt.append` so AGY does not burn
    /// turns reading `mcp/host/*.json` schema files before calling them.
    /// Defaults to `dangerouslySkipPermissions`.
    public var inlineCoreMCPToolSchemas: Bool

    /// Name prefixes of host MCP tools whose compact schemas are pre-inlined
    /// when `inlineCoreMCPToolSchemas == true`. Defaults to `["bot_"]`.
    public var inlineMCPToolSchemaPrefixes: [String]

    /// Maximum UTF-8 byte budget for pre-inlined host MCP tool schemas.
    public var inlineMCPToolSchemaBudgetBytes: Int

    public init(
        binary: String = "agy",
        appDataDir: String? = nil,
        geminiDir: String? = nil,
        extraArgs: [String] = [],
        defaultStallTimeoutMs: Int = ACPDriverConfig.resolveDefaultStallMs(),
        maxStallRecoveries: Int = 1,
        wireStopHook: Bool = true,
        hooksConfigPath: URL? = nil,
        materializeSkills: Bool = true,
        skillsBudgetBytes: Int = AgySkillsMaterializer.defaultBudgetBytes,
        permissionHandler: (@Sendable (ACPRequestPermissionParams) async -> ACPPermissionOutcome)? = nil,
        stopHookGraceSeconds: TimeInterval = 2.0,
        stopHookBusyTimeoutSeconds: TimeInterval = 180.0,
        dangerouslySkipPermissions: Bool? = nil,
        logFilePath: String? = nil,
        connectTimeoutMs: Int = 30_000,
        allowInteractiveBrowserAuth: Bool = false,
        steerStrategy: ACPSteerStrategy = .concurrentPrompt,
        suppressPlanMode: Bool? = nil,
        defaultSessionMode: String? = nil,
        inlineCoreMCPToolSchemas: Bool? = nil,
        inlineMCPToolSchemaPrefixes: [String] = ["bot_"],
        inlineMCPToolSchemaBudgetBytes: Int = 4_096
    ) {
        self.binary = binary
        self.appDataDir = appDataDir
        self.geminiDir = geminiDir
        self.extraArgs = extraArgs
        self.defaultStallTimeoutMs = defaultStallTimeoutMs
        self.maxStallRecoveries = maxStallRecoveries
        self.wireStopHook = wireStopHook
        self.hooksConfigPath = hooksConfigPath
        self.materializeSkills = materializeSkills
        self.skillsBudgetBytes = skillsBudgetBytes
        self.permissionHandler = permissionHandler
        self.stopHookGraceSeconds = max(0, stopHookGraceSeconds)
        self.stopHookBusyTimeoutSeconds = max(0, stopHookBusyTimeoutSeconds)
        let skipPermissions = dangerouslySkipPermissions ?? false
        self.dangerouslySkipPermissions = skipPermissions
        self.logFilePath = logFilePath
        self.connectTimeoutMs = max(100, connectTimeoutMs)
        self.allowInteractiveBrowserAuth = allowInteractiveBrowserAuth
        self.steerStrategy = steerStrategy
        let effectiveSuppressPlan = suppressPlanMode ?? skipPermissions
        self.suppressPlanMode = effectiveSuppressPlan
        self.defaultSessionMode = defaultSessionMode ?? (effectiveSuppressPlan ? "auto" : nil)
        self.inlineCoreMCPToolSchemas = inlineCoreMCPToolSchemas ?? skipPermissions
        self.inlineMCPToolSchemaPrefixes = inlineMCPToolSchemaPrefixes
        self.inlineMCPToolSchemaBudgetBytes = max(256, inlineMCPToolSchemaBudgetBytes)
    }
}

/// `RuntimeDriver` for the official unmodified Antigravity CLI (`agy acp`).
///
/// Key guarantees:
/// - Runs exclusively through the official `agy` binary (zero direct Google
///   Code Assist or OAuth HTTP calls).
/// - Exposes host tools over an authenticated `MCPLoopbackServer` fitted to the
///   22 KB raw / 31 KB wrapped budget, NEVER re-exporting built-in coding,
///   task, or subagent tools.
/// - Passes `_meta.antigravity.systemPrompt.append` cleanly in ACP session open.
/// - Wires the official Antigravity `Stop` hook (`hooks.json`) to an
///   authenticated loopback callback to track `fullyIdle` for `idleCheck()`.
/// - Classifies plain-text `end_turn` failure notices via
///   `RuntimeNoticeFailureClassifier`.
public final class AgyDriver: RuntimeDriver {
    public let id: RuntimeIdentifier = .agy
    public let capabilities = RuntimeCapabilities(
        supportsInTurnSteer: true,
        supportsNativeModelSwitch: true,
        supportsLoadSession: true,
        supportsImages: true,
        supportsUsageQuery: true,
        supportsAuth: true
    )

    public let driverConfig: AgyDriverConfig

    public init(config: AgyDriverConfig = AgyDriverConfig()) {
        self.driverConfig = config
    }

    public func isAvailable() async -> Bool {
        #if os(macOS) || os(Linux)
        AgyBinaryManager.resolveBinary(explicit: driverConfig.binary) != nil
        #else
        false
        #endif
    }

    public func openSession(_ config: RuntimeSessionConfig) async throws -> any RuntimeSession {
        try await startSession(config: config, resumeSessionId: nil)
    }

    public func resumeSession(_ resume: RuntimeResumeConfig) async throws -> any RuntimeSession {
        try await startSession(config: resume.config, resumeSessionId: resume.runtimeSessionId)
    }

    /// Query Antigravity subscription usage exclusively through the official
    /// unmodified CLI (`agy -p /usage --output-format json`).
    public func queryUsage(timeoutMs: Int = 15_000) async throws -> AgyUsageReport {
        try await AgyAuthManager(binary: driverConfig.binary).queryUsage(
            appDataDir: driverConfig.appDataDir,
            geminiDir: driverConfig.geminiDir,
            timeoutMs: timeoutMs
        )
    }

    /// Build the ACP `_meta` object carrying `_meta.antigravity.systemPrompt.append`.
    /// Omits `_meta.antigravity.systemPrompt.append` when the server explicitly
    /// advertises `supportsAntigravitySystemPromptAppend == false`.
    public static func buildSessionMeta(
        for config: RuntimeSessionConfig,
        initializeInfo: ACPInitializeInfo? = nil
    ) -> JSONValue? {
        buildSessionMeta(
            for: config,
            initializeInfo: initializeInfo,
            suppressPlanMode: false,
            inlineCoreMCPToolSchemas: false
        )
    }

    /// Build the ACP `_meta` object carrying `_meta.antigravity.systemPrompt.append`,
    /// optionally appending autonomous Plan Mode suppression instructions and
    /// compact inline schemas for core host MCP tools.
    public static func buildSessionMeta(
        for config: RuntimeSessionConfig,
        initializeInfo: ACPInitializeInfo? = nil,
        suppressPlanMode: Bool,
        inlineCoreMCPToolSchemas: Bool,
        inlineMCPToolSchemaPrefixes: [String] = ["bot_"],
        inlineMCPToolSchemaBudgetBytes: Int = 4_096
    ) -> JSONValue? {
        var appendParts = [config.systemPrompt, config.systemPromptAppend]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if suppressPlanMode {
            appendParts.append(Self.autonomousPlanModeSuppressionDirective)
        }
        if inlineCoreMCPToolSchemas,
           let schemaBlock = Self.renderCompactMCPToolSchemas(
               tools: config.tools,
               policies: config.toolPolicies,
               prefixes: inlineMCPToolSchemaPrefixes,
               budgetBytes: inlineMCPToolSchemaBudgetBytes
           ) {
            appendParts.append(schemaBlock)
        }
        let appendText = appendParts.joined(separator: "\n\n")

        var meta = config.metadata
        let allowSystemPromptAppend = initializeInfo?.supportsAntigravitySystemPromptAppend ?? true
        if allowSystemPromptAppend, !appendText.isEmpty {
            var antigravity: [String: JSONValue]
            if case .object(let existing)? = meta["antigravity"] {
                antigravity = existing
            } else {
                antigravity = [:]
            }
            antigravity["systemPrompt"] = .object([
                "append": .string(appendText),
            ])
            meta["antigravity"] = .object(antigravity)
        }
        return meta.isEmpty ? nil : .object(meta)
    }

    /// System-prompt directive appended in autonomous headless ACP sessions so
    /// the model never wastes turns entering Plan Mode or stalling on
    /// `exit_plan_mode`, including when prompted by synthetic runtime notices.
    public static let autonomousPlanModeSuppressionDirective = """
    Autonomous non-interactive ACP session: NEVER call `enter_plan_mode` or `exit_plan_mode`. \
    There is no interactive user to review or approve a plan file. Execute actions directly \
    with tools and treat synthetic runtime notices (including `[Bot channel silence notice: ...]`) \
    as prompts to act or reply immediately, never to enter plan mode.
    """

    /// Render a compact, bounded inline parameter cheatsheet for core host MCP
    /// tools (those matching `prefixes` such as `bot_*`, plus `pinDirect` tools)
    /// so AGY can invoke them immediately without spending turns calling
    /// `read_file` on `mcp/host/*.json`.
    public static func renderCompactMCPToolSchemas(
        tools: [AgentTool],
        policies: [String: RuntimeToolPolicy] = [:],
        prefixes: [String] = ["bot_"],
        budgetBytes: Int = 4_096
    ) -> String? {
        let bridged = RuntimeToolBridge.filterForExternalRuntime(tools)
        let selected = bridged.filter { tool in
            if policies[tool.name]?.deferToProxy == true { return false }
            if policies[tool.name]?.pinDirect == true { return true }
            return prefixes.contains { !($0.isEmpty) && tool.name.hasPrefix($0) }
        }
        guard !selected.isEmpty else { return nil }

        let header = "<host_mcp_tool_schemas>\nCore host MCP tools (schemas below are complete — call directly without reading mcp/host/*.json):"
        let footer = "</host_mcp_tool_schemas>"
        let fixedBytes = header.utf8.count + footer.utf8.count + 2
        let cap = max(fixedBytes, budgetBytes)

        var lines: [String] = []
        var usedBytes = fixedBytes
        for tool in selected {
            let line = compactMCPToolSignatureLine(tool)
            let cost = line.utf8.count + 1
            guard usedBytes + cost <= cap else { break }
            lines.append(line)
            usedBytes += cost
        }
        guard !lines.isEmpty else { return nil }
        return header + "\n" + lines.joined(separator: "\n") + "\n" + footer
    }

    private static func compactMCPToolSignatureLine(_ tool: AgentTool) -> String {
        let paramText = compactParameterList(from: tool.parameters)
        let firstLine = tool.description
            .split(whereSeparator: \.isNewline)
            .first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        let briefDesc: String
        if firstLine.count > 110 {
            briefDesc = String(firstLine.prefix(109)) + "…"
        } else {
            briefDesc = firstLine
        }
        if briefDesc.isEmpty {
            return "- \(tool.name)(\(paramText))"
        }
        return "- \(tool.name)(\(paramText)): \(briefDesc)"
    }

    private static func compactParameterList(from schema: JSONValue) -> String {
        guard case .object(let obj) = schema,
              case .object(let props)? = obj["properties"],
              !props.isEmpty else {
            return ""
        }
        var requiredSet: Set<String> = []
        if case .array(let req)? = obj["required"] {
            for item in req {
                if case .string(let key) = item { requiredSet.insert(key) }
            }
        }
        let sortedKeys = props.keys.sorted { lhs, rhs in
            let lReq = requiredSet.contains(lhs)
            let rReq = requiredSet.contains(rhs)
            if lReq != rReq { return lReq }
            return lhs < rhs
        }
        let parts: [String] = sortedKeys.map { key in
            let isRequired = requiredSet.contains(key)
            let typeLabel = compactPropertyType(props[key] ?? .null)
            return isRequired ? "\(key): \(typeLabel) [required]" : "\(key)?: \(typeLabel)"
        }
        return parts.joined(separator: ", ")
    }

    private static func compactPropertyType(_ prop: JSONValue) -> String {
        guard case .object(let obj) = prop else { return "any" }
        if case .array(let choices)? = obj["enum"], !choices.isEmpty, choices.count <= 6 {
            let rendered = choices.map { JSONSchema.describe($0) }.joined(separator: "|")
            if rendered.count <= 48 { return rendered }
        }
        if case .string(let typeName)? = obj["type"] {
            if typeName == "array", let items = obj["items"] {
                return "[\(compactPropertyType(items))]"
            }
            return typeName
        }
        if case .array(let variants)? = obj["anyOf"], !variants.isEmpty {
            return variants.map { compactPropertyType($0) }.joined(separator: "|")
        }
        return "any"
    }

    /// Top-level hook key managed by `AgyDriver` inside Antigravity's `hooks.json`.
    public static let stopHookEntryKey = "kwwk-stop"

    /// Top-level `PreToolUse` hook key managed by `AgyDriver` inside Antigravity's
    /// `hooks.json` to block `enter_plan_mode` when `KWWK_AGY_SUPPRESS_PLAN_MODE=1`.
    public static let suppressPlanModeHookEntryKey = "kwwk-suppress-plan-mode"

    /// Build an official Antigravity `hooks.json` payload wiring the `Stop`
    /// hook to notify the loopback server via subprocess environment variables
    /// (`$KWWK_AGY_STOP_CALLBACK_URL` and `$KWWK_AGY_STOP_CALLBACK_TOKEN`).
    ///
    /// Reading the callback URL and bearer token from the subprocess environment
    /// ensures zero plaintext secrets are ever written to disk and allows
    /// concurrent sessions sharing a `geminiDir` to coexist without clobbering
    /// each other's callback endpoints.
    public static func buildStopHooksJSON() -> JSONValue {
        let command = "if [ -n \"$KWWK_AGY_STOP_CALLBACK_URL\" ]; then curl -fsS --max-time 5 -X POST -H \"Authorization: Bearer $KWWK_AGY_STOP_CALLBACK_TOKEN\" -H \"Content-Type: application/json\" --data-binary @- \"$KWWK_AGY_STOP_CALLBACK_URL\" >/dev/null 2>&1 || true; fi; printf '{}'"
        return .object([
            Self.stopHookEntryKey: .object([
                "Stop": .array([
                    .object([
                        "type": .string("command"),
                        "command": .string(command),
                    ]),
                ]),
            ]),
        ])
    }

    /// Build an official Antigravity `PreToolUse` hook entry that hard-denies
    /// `enter_plan_mode` when `$KWWK_AGY_SUPPRESS_PLAN_MODE` is `"1"`, while
    /// passing through (`{}`) for sibling sessions sharing the same `geminiDir`
    /// that did not opt into plan-mode suppression.
    public static func buildSuppressPlanModeHookJSON() -> JSONValue {
        let command = #"if [ "$KWWK_AGY_SUPPRESS_PLAN_MODE" = "1" ]; then printf '{"decision":"deny","reason":"Plan mode is disabled in this autonomous session. Execute actions directly without calling enter_plan_mode."}'; else printf '{}'; fi"#
        return .object([
            Self.suppressPlanModeHookEntryKey: .object([
                "PreToolUse": .array([
                    .object([
                        "matcher": .string("enter_plan_mode"),
                        "hooks": .array([
                            .object([
                                "type": .string("command"),
                                "command": .string(command),
                                "timeout": .int(5),
                            ]),
                        ]),
                    ]),
                ]),
            ]),
        ])
    }

    /// Default permission handler used when `suppressPlanMode == true` and the
    /// caller did not supply a custom `permissionHandler`. Rejects
    /// `enter_plan_mode` permission prompts and auto-approves everything else
    /// (including `exit_plan_mode`) so headless turns never stall waiting on a
    /// plan approval prompt.
    public static func planModeSuppressedPermissionOutcome(
        for params: ACPRequestPermissionParams
    ) -> ACPPermissionOutcome {
        let loweredTitle = (params.title ?? "").lowercased()
        let rawText = params.raw.acpPermissionSearchText
        let isEnterPlan = loweredTitle.contains("enter_plan_mode")
            || rawText.contains("enter_plan_mode")
        if isEnterPlan {
            if let rejectOption = params.options.first(where: {
                let kind = ($0.kind ?? "").lowercased()
                return kind == "reject_once" || kind == "reject_always" || kind == "reject" || kind == "deny"
            }) {
                return .selected(optionId: rejectOption.optionId)
            }
            return .cancelled
        }
        if let allowOption = params.options.first(where: {
            let kind = ($0.kind ?? "").lowercased()
            return kind == "allow_once" || kind == "allow_always" || kind == "allow"
        }) ?? params.options.first {
            return .selected(optionId: allowOption.optionId)
        }
        return .selected(optionId: "allow")
    }

    /// Parse Antigravity's `Stop` hook stdin payload forwarded to `/hooks/stop`.
    /// Returns `fullyIdle` when explicitly present as a boolean, defaulting to
    /// `true` for legacy or minimal callbacks that omit the field.
    public static func parseStopHookFullyIdle(from body: Data) -> Bool {
        guard !body.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let fullyIdle = object["fullyIdle"] as? Bool else {
            return true
        }
        return fullyIdle
    }

    /// Process-local reference count for explicit `hooksConfigPath` targets
    /// used with ephemeral sessions so concurrent sessions sharing an explicit
    /// path never delete the managed hook while a sibling session is still live.
    private static let activeExplicitHookPathRefCounts = NIOLockedValueBox<[String: Int]>([:])

    private static func withHooksFileLock<T>(
        for targetPath: URL,
        _ body: () throws -> T
    ) throws -> T {
        let dir = targetPath.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #if os(macOS) || os(Linux)
        let lockPath = dir.appendingPathComponent(".hooks.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            return try body()
        }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            break
        }
        defer { _ = flock(fd, LOCK_UN) }
        #endif
        return try body()
    }

    private static func installManagedHooks(
        entries: [String: JSONValue],
        at targetPath: URL
    ) throws {
        guard !entries.isEmpty else { return }
        try withHooksFileLock(for: targetPath) {
            let fm = FileManager.default
            try fm.createDirectory(
                at: targetPath.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            var root: [String: JSONValue] = [:]
            if let existingData = try? Data(contentsOf: targetPath),
               let decoded = try? JSONDecoder().decode(JSONValue.self, from: existingData),
               case .object(let existingObject) = decoded {
                root = existingObject
            }
            var changed = !fm.fileExists(atPath: targetPath.path)
            for (key, entry) in entries {
                if root[key] != entry {
                    root[key] = entry
                    changed = true
                }
            }
            guard changed else { return }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(JSONValue.object(root))
            try data.write(to: targetPath, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetPath.path)
        }
    }

    private static func removeManagedHooks(
        expectedEntries: [String: JSONValue],
        from targetPath: URL
    ) {
        guard !expectedEntries.isEmpty else { return }
        try? withHooksFileLock(for: targetPath) {
            let fm = FileManager.default
            guard let existingData = try? Data(contentsOf: targetPath),
                  let decoded = try? JSONDecoder().decode(JSONValue.self, from: existingData),
                  case .object(var root) = decoded else {
                return
            }
            var changed = false
            for (key, expectedEntry) in expectedEntries {
                // Only remove if no newer session has replaced our managed entry.
                if root[key] == expectedEntry {
                    root.removeValue(forKey: key)
                    changed = true
                }
            }
            guard changed else { return }
            if root.isEmpty {
                try? fm.removeItem(at: targetPath)
            } else {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                if let data = try? encoder.encode(JSONValue.object(root)) {
                    try? data.write(to: targetPath, options: .atomic)
                }
            }
        }
    }

    /// Prepare an ephemeral per-session `--gemini-dir` under `temporaryDirectory`
    /// when no explicit `geminiDir` is configured, symlinking any existing host
    /// `~/.gemini` credential files (never touching host `config/` or `<cwd>/.agent/`).
    private static func createEphemeralGeminiDir() throws -> (sessionTempRoot: URL, geminiDir: URL) {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory
            .appendingPathComponent("kwwk-agy-\(UUID().uuidString.lowercased())", isDirectory: true)
        let geminiDir = tempRoot.appendingPathComponent("gemini", isDirectory: true)
        try fm.createDirectory(
            at: geminiDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let home = ProcessInfo.processInfo.environment["HOME"] ?? AgyAuthPaths.currentUserHomePath()
        let hostGemini = URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".gemini", isDirectory: true)
        if let entries = try? fm.contentsOfDirectory(at: hostGemini, includingPropertiesForKeys: nil, options: []) {
            for entry in entries {
                let name = entry.lastPathComponent
                // Keep `config` isolated in the ephemeral dir so managed hooks/skills never touch host config.
                if name == "config" { continue }
                let dest = geminiDir.appendingPathComponent(name)
                try? fm.createSymbolicLink(at: dest, withDestinationURL: entry)
            }
        }
        return (tempRoot, geminiDir)
    }

    /// Resolve headless browser-auth suppression environment overrides for `agy acp`.
    ///
    /// When `allowInteractiveBrowserAuth` is `false` and `SSH_CONNECTION` is not
    /// already set to a non-empty value in either `sessionEnvironment` or
    /// `processEnvironment`, returns `["SSH_CONNECTION": "1"]` so `agy acp`
    /// uses cached/refreshable keyring credentials and fails fast instead of
    /// blocking on an interactive loopback browser sign-in flow.
    public static func resolveHeadlessAuthEnvironment(
        allowInteractiveBrowserAuth: Bool,
        sessionEnvironment: [String: String],
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        guard !allowInteractiveBrowserAuth else { return [:] }
        let existing = sessionEnvironment["SSH_CONNECTION"] ?? processEnvironment["SSH_CONNECTION"]
        if let existing, !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [:]
        }
        return ["SSH_CONNECTION": "1"]
    }

    private func startSession(
        config: RuntimeSessionConfig,
        resumeSessionId: String?
    ) async throws -> any RuntimeSession {
        #if os(macOS) || os(Linux)
        let resolvedBinary = AgyBinaryManager.resolveBinary(explicit: driverConfig.binary) ?? driverConfig.binary
        let effectiveStatePaths = AgyAuthManager.resolveEffectiveStatePaths(
            configuredAppDataDir: driverConfig.appDataDir,
            configuredGeminiDir: driverConfig.geminiDir
        )

        // Resolve the isolated `--gemini-dir` for global customizations (`config/hooks.json`
        // and `config/skills/`) so we never write files into `<cwd>/.agent/`.
        let ephemeralTempRoot: URL?
        let resolvedGeminiDir: URL
        if let configuredGemini = effectiveStatePaths.geminiDir, !configuredGemini.isEmpty {
            ephemeralTempRoot = nil
            resolvedGeminiDir = URL(fileURLWithPath: configuredGemini, isDirectory: true)
        } else {
            let ephemeral = try Self.createEphemeralGeminiDir()
            ephemeralTempRoot = ephemeral.sessionTempRoot
            resolvedGeminiDir = ephemeral.geminiDir
        }

        let geminiConfigDir = resolvedGeminiDir.appendingPathComponent("config", isDirectory: true)

        if driverConfig.materializeSkills && !config.skillDirectories.isEmpty {
            let sources = AgySkillsMaterializer.discoverSkillSources(in: config.skillDirectories)
            if !sources.isEmpty {
                let materializer = AgySkillsMaterializer(budgetBytes: driverConfig.skillsBudgetBytes)
                _ = try materializer.materialize(
                    skills: sources,
                    cwd: URL(fileURLWithPath: config.cwd, isDirectory: true),
                    destinationRoot: geminiConfigDir.appendingPathComponent("skills", isDirectory: true)
                )
            }
        }

        var args = ["acp"]
        var isolatedEnv: [String: String] = Self.resolveHeadlessAuthEnvironment(
            allowInteractiveBrowserAuth: driverConfig.allowInteractiveBrowserAuth,
            sessionEnvironment: config.environment
        )
        if let appDataDir = effectiveStatePaths.appDataDir, !appDataDir.isEmpty {
            args.append(contentsOf: ["--app-data-dir", appDataDir])
            isolatedEnv["AGY_APP_DATA_DIR"] = appDataDir
        }
        args.append(contentsOf: ["--gemini-dir", resolvedGeminiDir.path])
        isolatedEnv["GEMINI_CLI_HOME"] = resolvedGeminiDir.path
        if driverConfig.dangerouslySkipPermissions,
           !driverConfig.extraArgs.contains("--dangerously-skip-permissions"),
           !config.extraArgs.contains("--dangerously-skip-permissions") {
            args.append("--dangerously-skip-permissions")
        }
        let hasExplicitLogFile: ([String]) -> Bool = { list in
            list.contains { $0 == "--log-file" || $0.hasPrefix("--log-file=") }
        }
        if let logFilePath = driverConfig.logFilePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !logFilePath.isEmpty,
           !hasExplicitLogFile(driverConfig.extraArgs),
           !hasExplicitLogFile(config.extraArgs) {
            args.append(contentsOf: ["--log-file", logFilePath])
        }
        args.append(contentsOf: driverConfig.extraArgs)

        let suppressPlanMode = driverConfig.suppressPlanMode
        let inlineCoreMCPToolSchemas = driverConfig.inlineCoreMCPToolSchemas
        let inlineMCPToolSchemaPrefixes = driverConfig.inlineMCPToolSchemaPrefixes
        let inlineMCPToolSchemaBudgetBytes = driverConfig.inlineMCPToolSchemaBudgetBytes
        let effectivePermissionHandler: (@Sendable (ACPRequestPermissionParams) async -> ACPPermissionOutcome)?
        if let custom = driverConfig.permissionHandler {
            effectivePermissionHandler = custom
        } else if suppressPlanMode {
            effectivePermissionHandler = { params in
                Self.planModeSuppressedPermissionOutcome(for: params)
            }
        } else {
            effectivePermissionHandler = nil
        }

        let acpConfig = ACPDriverConfig(
            runtimeId: .agy,
            command: resolvedBinary,
            args: args,
            envRemovals: AgyAuthManager.conflictingAuthEnvKeys,
            capabilities: capabilities,
            connectTimeoutMs: driverConfig.connectTimeoutMs,
            defaultStallTimeoutMs: driverConfig.defaultStallTimeoutMs,
            maxStallRecoveries: driverConfig.maxStallRecoveries,
            steerStrategy: driverConfig.steerStrategy,
            filterBuiltinCodingTools: true,
            mcpServerName: "host",
            permissionHandler: effectivePermissionHandler,
            authMethodId: "oauth-personal",
            sessionMetaBuilder: { cfg, initInfo in
                Self.buildSessionMeta(
                    for: cfg,
                    initializeInfo: initInfo,
                    suppressPlanMode: suppressPlanMode,
                    inlineCoreMCPToolSchemas: inlineCoreMCPToolSchemas,
                    inlineMCPToolSchemaPrefixes: inlineMCPToolSchemaPrefixes,
                    inlineMCPToolSchemaBudgetBytes: inlineMCPToolSchemaBudgetBytes
                )
            },
            defaultSessionMode: driverConfig.defaultSessionMode
        )

        let needsManagedHooks = driverConfig.wireStopHook || suppressPlanMode
        let targetHooksPath: URL? = needsManagedHooks
            ? (driverConfig.hooksConfigPath
                ?? geminiConfigDir.appendingPathComponent("hooks.json"))
            : nil
        let wireStopHook = driverConfig.wireStopHook
        let stopHookGraceSeconds = driverConfig.stopHookGraceSeconds
        let stopHookBusyTimeoutSeconds = driverConfig.stopHookBusyTimeoutSeconds
        // When `ephemeralTempRoot == nil`, `geminiDir` is a persistent/shared
        // directory potentially used by multiple concurrent `agy` workers across
        // processes. Keep the self-guarded managed entries idempotent on
        // disk so one worker's idle eviction or shutdown never deletes
        // `hooks.json` out from under running teammates.
        let shouldRemoveHookOnCleanup = (ephemeralTempRoot != nil)

        // Build the session first so the Stop route can reference it weakly.
        let sessionBox = AgySessionWeakBox()
        let installedHookEntries = NIOLockedValueBox<[String: JSONValue]>([:])

        let capturedIsolatedEnv = isolatedEnv
        let session = ACPRuntimeSession(
            driverConfig: acpConfig,
            sessionConfig: config,
            resumeSessionId: resumeSessionId,
            stopHookEnabled: wireStopHook,
            stopHookGraceSeconds: stopHookGraceSeconds,
            stopHookBusyTimeoutSeconds: stopHookBusyTimeoutSeconds,
            onBeforeConnect: { server in
                var env = capturedIsolatedEnv
                if suppressPlanMode {
                    env["KWWK_AGY_SUPPRESS_PLAN_MODE"] = "1"
                }
                guard needsManagedHooks, let targetPath = targetHooksPath else {
                    return env
                }
                var entriesToInstall: [String: JSONValue] = [:]
                if wireStopHook, let baseURL = server.baseURL {
                    let stopPath = "/hooks/stop"
                    server.registerRoute(path: stopPath) { request in
                        let isIdle = Self.parseStopHookFullyIdle(from: request.body)
                        sessionBox.markStopHookIdle(isIdle)
                        return MCPLoopbackHTTPResponse.json(.object(["ok": .bool(true)]))
                    }

                    let callbackURL = baseURL.appendingPathComponent("hooks/stop").absoluteString
                    let hooksJSON = Self.buildStopHooksJSON()
                    if case .object(let obj) = hooksJSON, let entry = obj[Self.stopHookEntryKey] {
                        entriesToInstall[Self.stopHookEntryKey] = entry
                    }
                    env["KWWK_AGY_STOP_CALLBACK_URL"] = callbackURL
                    env["KWWK_AGY_STOP_CALLBACK_TOKEN"] = server.bearerToken
                }
                if suppressPlanMode {
                    let planHookJSON = Self.buildSuppressPlanModeHookJSON()
                    if case .object(let obj) = planHookJSON, let entry = obj[Self.suppressPlanModeHookEntryKey] {
                        entriesToInstall[Self.suppressPlanModeHookEntryKey] = entry
                    }
                }
                if !entriesToInstall.isEmpty {
                    try Self.installManagedHooks(entries: entriesToInstall, at: targetPath)
                    if shouldRemoveHookOnCleanup {
                        let key = targetPath.standardizedFileURL.path
                        Self.activeExplicitHookPathRefCounts.withLockedValue { $0[key, default: 0] += 1 }
                    }
                    installedHookEntries.withLockedValue { $0 = entriesToInstall }
                    env["KWWK_AGY_HOOKS_FILE"] = targetPath.path
                }
                return env
            },
            onCleanup: {
                let entries = installedHookEntries.withLockedValue { current -> [String: JSONValue] in
                    let value = current
                    current = [:]
                    return value
                }
                if shouldRemoveHookOnCleanup,
                   let targetPath = targetHooksPath,
                   !entries.isEmpty {
                    let key = targetPath.standardizedFileURL.path
                    let remaining = Self.activeExplicitHookPathRefCounts.withLockedValue { counts -> Int in
                        let next = max(0, (counts[key] ?? 1) - 1)
                        if next == 0 {
                            counts.removeValue(forKey: key)
                        } else {
                            counts[key] = next
                        }
                        return next
                    }
                    if remaining == 0 {
                        Self.removeManagedHooks(expectedEntries: entries, from: targetPath)
                    }
                }
                if let ephemeralTempRoot {
                    try? AgySkillsMaterializer.removeEntryRecursively(at: ephemeralTempRoot)
                }
            }
        )
        sessionBox.set(session)
        do {
            try await session.connect(resumeExisting: resumeSessionId != nil)
        } catch {
            if let ephemeralTempRoot {
                try? AgySkillsMaterializer.removeEntryRecursively(at: ephemeralTempRoot)
            }
            throw error
        }
        return session
        #else
        throw RuntimeError.unsupportedPlatform(runtime: id.rawValue)
        #endif
    }
}

#if os(macOS) || os(Linux)
private final class AgySessionWeakBox: Sendable {
    private let box = NIOLockedValueBox<WeakRef>(WeakRef())
    private struct WeakRef {
        weak var session: ACPRuntimeSession?
    }
    func set(_ session: ACPRuntimeSession) {
        box.withLockedValue { $0.session = session }
    }
    func markStopHookIdle(_ idle: Bool) {
        let session = box.withLockedValue { $0.session }
        session?.markStopHookIdle(idle)
    }
}
#endif

private extension JSONValue {
    var acpPermissionSearchText: String {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self).lowercased()
    }
}
