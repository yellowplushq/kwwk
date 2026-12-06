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
    /// and `wireStopHook == true`, a per-session temporary directory is used
    /// and exported via `AGY_HOOKS_FILE` / `hooks.json`.
    public var hooksConfigPath: URL?
    /// Materialize enabled skills into `<cwd>/.agent/skills/` within the 20 KB
    /// budget before opening the session.
    public var materializeSkills: Bool
    /// Skill byte budget when `materializeSkills == true` (defaults to 20,480 B).
    public var skillsBudgetBytes: Int
    /// Optional permission handler for ACP `session/request_permission`.
    public var permissionHandler: (@Sendable (ACPRequestPermissionParams) async -> ACPPermissionOutcome)?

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
        permissionHandler: (@Sendable (ACPRequestPermissionParams) async -> ACPPermissionOutcome)? = nil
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

    /// Build an official Antigravity `hooks.json` payload wiring the `Stop`
    /// hook to notify the loopback server with bearer authentication.
    public static func buildStopHooksJSON(callbackURL: String, bearerToken: String) -> JSONValue {
        let command = "curl -fsS -X POST -H \"Authorization: Bearer \(bearerToken)\" -H \"Content-Type: application/json\" -d '{\"event\":\"Stop\"}' \"\(callbackURL)\" >/dev/null 2>&1 || true"
        return .object([
            "hooks": .object([
                "Stop": .array([
                    .object([
                        "hooks": .array([
                            .object([
                                "type": .string("command"),
                                "command": .string(command),
                            ]),
                        ]),
                    ]),
                ]),
            ]),
        ])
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

        let tempHooksDir: URL? = (driverConfig.wireStopHook && driverConfig.hooksConfigPath == nil)
            ? FileManager.default.temporaryDirectory
                .appendingPathComponent("kwwk-agy-hooks-\(UUID().uuidString.lowercased())", isDirectory: true)
            : nil
        let explicitHooksPath = driverConfig.hooksConfigPath
        let wireStopHook = driverConfig.wireStopHook

        // Build the session first so the Stop route can reference it weakly.
        let sessionBox = AgySessionWeakBox()

        let capturedIsolatedEnv = isolatedEnv
        let session = ACPRuntimeSession(
            driverConfig: acpConfig,
            sessionConfig: config,
            resumeSessionId: resumeSessionId,
            stopHookEnabled: wireStopHook,
            onBeforeConnect: { server in
                var env = capturedIsolatedEnv
                guard wireStopHook, let baseURL = server.baseURL else { return env }
                let stopPath = "/hooks/stop"
                server.registerRoute(path: stopPath) { _ in
                    sessionBox.markStopHookIdle(true)
                    return MCPLoopbackHTTPResponse.json(.object(["ok": .bool(true)]))
                }

                let callbackURL = baseURL.appendingPathComponent("hooks/stop").absoluteString
                let hooksJSON = Self.buildStopHooksJSON(callbackURL: callbackURL, bearerToken: server.bearerToken)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                let data = try encoder.encode(hooksJSON)

                let targetPath: URL
                if let explicitHooksPath {
                    try FileManager.default.createDirectory(
                        at: explicitHooksPath.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    targetPath = explicitHooksPath
                } else if let tempHooksDir {
                    try FileManager.default.createDirectory(
                        at: tempHooksDir,
                        withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700]
                    )
                    targetPath = tempHooksDir.appendingPathComponent("hooks.json")
                } else {
                    return env
                }
                try data.write(to: targetPath, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetPath.path)

                env["KWWK_AGY_HOOKS_FILE"] = targetPath.path
                env["KWWK_AGY_STOP_CALLBACK_URL"] = callbackURL
                env["KWWK_AGY_STOP_CALLBACK_TOKEN"] = server.bearerToken
                return env
            },
            onCleanup: {
                if let tempHooksDir {
                    try? FileManager.default.removeItem(at: tempHooksDir)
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
