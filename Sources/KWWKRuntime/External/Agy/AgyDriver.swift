import Foundation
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
    /// and `wireStopHook == true`, `<cwd>/.agent/hooks.json` is updated
    /// non-destructively (preserving any existing user-defined hook keys).
    public var hooksConfigPath: URL?
    /// Materialize enabled skills into `<cwd>/.agent/skills/` within the 20 KB
    /// budget before opening the session.
    public var materializeSkills: Bool
    /// Skill byte budget when `materializeSkills == true` (defaults to 20,480 B).
    public var skillsBudgetBytes: Int
    /// Optional permission handler for ACP `session/request_permission`.
    public var permissionHandler: (@Sendable (ACPRequestPermissionParams) async -> ACPPermissionOutcome)?

    /// Maximum time (in seconds) after a turn finishes to wait for an async
    /// `Stop` hook callback when no `Stop` hook was received during the turn.
    /// Prevents permanent deadlocks if `agy` fails to invoke the hook.
    public var stopHookGraceSeconds: TimeInterval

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
        stopHookGraceSeconds: TimeInterval = 2.0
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
    public static func buildSessionMeta(for config: RuntimeSessionConfig) -> JSONValue? {
        let appendParts = [config.systemPrompt, config.systemPromptAppend]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let appendText = appendParts.joined(separator: "\n\n")

        var meta = config.metadata
        if !appendText.isEmpty {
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

    /// Top-level hook key managed by `AgyDriver` inside Antigravity's `hooks.json`.
    public static let stopHookEntryKey = "kwwk-stop"

    /// Build an official Antigravity `hooks.json` payload wiring the `Stop`
    /// hook to notify the loopback server with bearer authentication.
    ///
    /// Antigravity's `hooks.json` schema maps top-level named hook keys to
    /// event arrays, with `Stop` taking a flat list of command handlers that
    /// receive hook JSON on stdin (including `fullyIdle`) and print JSON on
    /// stdout.
    public static func buildStopHooksJSON(callbackURL: String, bearerToken: String) -> JSONValue {
        let command = "curl -fsS --max-time 5 -X POST -H \"Authorization: Bearer \(bearerToken)\" -H \"Content-Type: application/json\" --data-binary @- \"\(callbackURL)\" >/dev/null 2>&1 || true; printf '{}'"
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

    private static func installManagedStopHook(
        entry: JSONValue,
        at targetPath: URL
    ) throws {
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
        root[Self.stopHookEntryKey] = entry
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(JSONValue.object(root))
        try data.write(to: targetPath, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetPath.path)
    }

    private static func removeManagedStopHook(
        expectedEntry: JSONValue,
        from targetPath: URL
    ) {
        let fm = FileManager.default
        guard let existingData = try? Data(contentsOf: targetPath),
              let decoded = try? JSONDecoder().decode(JSONValue.self, from: existingData),
              case .object(var root) = decoded else {
            return
        }
        // Only remove if no newer session has replaced our managed entry.
        guard root[Self.stopHookEntryKey] == expectedEntry else { return }
        root.removeValue(forKey: Self.stopHookEntryKey)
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

    private func startSession(
        config: RuntimeSessionConfig,
        resumeSessionId: String?
    ) async throws -> any RuntimeSession {
        #if os(macOS) || os(Linux)
        if driverConfig.materializeSkills && !config.skillDirectories.isEmpty {
            let sources = AgySkillsMaterializer.discoverSkillSources(in: config.skillDirectories)
            if !sources.isEmpty {
                let materializer = AgySkillsMaterializer(budgetBytes: driverConfig.skillsBudgetBytes)
                _ = try materializer.materialize(
                    skills: sources,
                    cwd: URL(fileURLWithPath: config.cwd, isDirectory: true)
                )
            }
        }

        let resolvedBinary = AgyBinaryManager.resolveBinary(explicit: driverConfig.binary) ?? driverConfig.binary
        let effectiveStatePaths = AgyAuthManager.resolveEffectiveStatePaths(
            configuredAppDataDir: driverConfig.appDataDir,
            configuredGeminiDir: driverConfig.geminiDir
        )

        var args = ["acp"]
        var isolatedEnv: [String: String] = [:]
        if let appDataDir = effectiveStatePaths.appDataDir, !appDataDir.isEmpty {
            args.append(contentsOf: ["--app-data-dir", appDataDir])
            isolatedEnv["AGY_APP_DATA_DIR"] = appDataDir
        }
        if let geminiDir = effectiveStatePaths.geminiDir, !geminiDir.isEmpty {
            args.append(contentsOf: ["--gemini-dir", geminiDir])
            isolatedEnv["GEMINI_CLI_HOME"] = geminiDir
        }
        args.append(contentsOf: driverConfig.extraArgs)

        let acpConfig = ACPDriverConfig(
            runtimeId: .agy,
            command: resolvedBinary,
            args: args,
            envRemovals: AgyAuthManager.conflictingAuthEnvKeys,
            capabilities: capabilities,
            defaultStallTimeoutMs: driverConfig.defaultStallTimeoutMs,
            maxStallRecoveries: driverConfig.maxStallRecoveries,
            filterBuiltinCodingTools: true,
            mcpServerName: "host",
            permissionHandler: driverConfig.permissionHandler,
            sessionMetaBuilder: { Self.buildSessionMeta(for: $0) }
        )

        let targetHooksPath: URL? = driverConfig.wireStopHook
            ? (driverConfig.hooksConfigPath
                ?? URL(fileURLWithPath: config.cwd, isDirectory: true)
                    .appendingPathComponent(".agent", isDirectory: true)
                    .appendingPathComponent("hooks.json"))
            : nil
        let wireStopHook = driverConfig.wireStopHook
        let stopHookGraceSeconds = driverConfig.stopHookGraceSeconds

        // Build the session first so the Stop route can reference it weakly.
        let sessionBox = AgySessionWeakBox()
        let installedHookEntry = NIOLockedValueBox<JSONValue?>(nil)

        let capturedIsolatedEnv = isolatedEnv
        let session = ACPRuntimeSession(
            driverConfig: acpConfig,
            sessionConfig: config,
            resumeSessionId: resumeSessionId,
            stopHookEnabled: wireStopHook,
            stopHookGraceSeconds: stopHookGraceSeconds,
            onBeforeConnect: { server in
                var env = capturedIsolatedEnv
                guard wireStopHook, let baseURL = server.baseURL, let targetPath = targetHooksPath else {
                    return env
                }
                let stopPath = "/hooks/stop"
                server.registerRoute(path: stopPath) { request in
                    let isIdle = Self.parseStopHookFullyIdle(from: request.body)
                    sessionBox.markStopHookIdle(isIdle)
                    return MCPLoopbackHTTPResponse.json(.object(["ok": .bool(true)]))
                }

                let callbackURL = baseURL.appendingPathComponent("hooks/stop").absoluteString
                let hooksJSON = Self.buildStopHooksJSON(callbackURL: callbackURL, bearerToken: server.bearerToken)
                if case .object(let obj) = hooksJSON, let entry = obj[Self.stopHookEntryKey] {
                    try Self.installManagedStopHook(entry: entry, at: targetPath)
                    installedHookEntry.withLockedValue { $0 = entry }
                }

                env["KWWK_AGY_HOOKS_FILE"] = targetPath.path
                env["KWWK_AGY_STOP_CALLBACK_URL"] = callbackURL
                env["KWWK_AGY_STOP_CALLBACK_TOKEN"] = server.bearerToken
                return env
            },
            onCleanup: {
                if let targetPath = targetHooksPath,
                   let entry = installedHookEntry.withLockedValue({ $0 }) {
                    Self.removeManagedStopHook(expectedEntry: entry, from: targetPath)
                }
            }
        )
        sessionBox.set(session)
        try await session.connect(resumeExisting: resumeSessionId != nil)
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
