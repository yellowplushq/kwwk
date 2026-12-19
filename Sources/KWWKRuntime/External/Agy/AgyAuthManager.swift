import Dispatch
import Foundation
import KWWKAI
import NIOConcurrencyHelpers

/// Local on-disk state directories managed by `kwwk` for standalone `agy` auth.
public struct AgyAuthPaths: Sendable, Hashable {
    public var rootDir: URL
    public var appDataDir: URL
    public var geminiDir: URL
    public var markerFile: URL

    public init(rootDir: URL) {
        self.rootDir = rootDir
        self.appDataDir = rootDir.appendingPathComponent("app-data", isDirectory: true)
        self.geminiDir = rootDir.appendingPathComponent("gemini", isDirectory: true)
        self.markerFile = rootDir.appendingPathComponent("auth.json")
    }

    /// Cross-platform fallback for the current user's home directory
    /// (`FileManager.homeDirectoryForCurrentUser` is unavailable on iOS/Catalyst).
    static func currentUserHomePath() -> String {
        #if os(iOS)
        return NSHomeDirectory()
        #else
        return FileManager.default.homeDirectoryForCurrentUser.path
        #endif
    }

    /// Default standalone root (`~/.kwwk/runtimes/agy`, overridable via `KWWK_AGY_HOME`).
    public static func defaultRoot(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["KWWK_AGY_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        let home = environment["HOME"] ?? currentUserHomePath()
        return URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent(".kwwk", isDirectory: true)
            .appendingPathComponent("runtimes", isDirectory: true)
            .appendingPathComponent("agy", isDirectory: true)
    }

    public static func defaultManaged(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AgyAuthPaths {
        AgyAuthPaths(rootDir: defaultRoot(environment: environment))
    }

    /// Create the managed directory tree with restrictive `0o700` permissions.
    public func ensureDirectories() throws {
        let fm = FileManager.default
        for dir in [rootDir, appDataDir, geminiDir] {
            try fm.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
    }

    /// Unified-login OAuth token filename written by `agy 1.5.30+`.
    public static let unifiedTokenFilename = "antigravity-oauth-token-unified"
    /// Unified-login session marker written by `agy 1.5.30+` alongside the unified token.
    public static let unifiedSessionMarkerFilename = "antigravity-oauth-token-unified-session"
    /// Legacy OAuth token filename written by pre-1.5.30 `agy`.
    public static let legacyTokenFilename = "antigravity-oauth-token"

    /// Candidate unified-login session marker paths written by `agy 1.5.30+` inside `rootDir`.
    public var unifiedSessionMarkerPaths: [URL] {
        [
            appDataDir.appendingPathComponent(Self.unifiedSessionMarkerFilename),
            geminiDir.appendingPathComponent(Self.unifiedSessionMarkerFilename),
            geminiDir.appendingPathComponent(".gemini/\(Self.unifiedSessionMarkerFilename)"),
        ]
    }

    /// Candidate credential file paths written by official `agy` inside `rootDir`.
    ///
    /// Includes both `agy 1.5.30+` unified-login token files (`antigravity-oauth-token-unified`)
    /// and legacy pre-1.5.30 token files (`antigravity-oauth-token`), plus Gemini CLI OAuth creds.
    public var credentialSearchPaths: [URL] {
        [
            appDataDir.appendingPathComponent(Self.unifiedTokenFilename),
            appDataDir.appendingPathComponent(Self.legacyTokenFilename),
            geminiDir.appendingPathComponent(Self.unifiedTokenFilename),
            geminiDir.appendingPathComponent(Self.legacyTokenFilename),
            geminiDir.appendingPathComponent(".gemini/\(Self.unifiedTokenFilename)"),
            geminiDir.appendingPathComponent(".gemini/\(Self.legacyTokenFilename)"),
            geminiDir.appendingPathComponent("oauth_creds.json"),
            geminiDir.appendingPathComponent(".gemini/oauth_creds.json"),
        ]
    }

    /// True when an `agy 1.5.30+` unified-login session marker exists inside `rootDir`.
    public func hasUnifiedSessionMarker() -> Bool {
        let fm = FileManager.default
        return unifiedSessionMarkerPaths.contains { fm.fileExists(atPath: $0.path) }
    }

    /// Resolve the active non-empty credential file inside `rootDir`, if any.
    ///
    /// Matches `agy 1.5.30+` / `1.6.1` selection semantics:
    /// - When a unified session marker (`antigravity-oauth-token-unified-session`) is present,
    ///   prefers `antigravity-oauth-token-unified` over legacy `antigravity-oauth-token`.
    /// - When no unified session marker is present, checks legacy `antigravity-oauth-token`
    ///   first and still accepts `antigravity-oauth-token-unified` as a fallback if present.
    public func resolvedCredentialFile() -> URL? {
        let fm = FileManager.default
        let isNonEmptyFile: (URL) -> Bool = { url in
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? NSNumber else {
                return false
            }
            return size.intValue > 0
        }

        let orderedCandidates: [URL]
        if hasUnifiedSessionMarker() {
            orderedCandidates = [
                appDataDir.appendingPathComponent(Self.unifiedTokenFilename),
                geminiDir.appendingPathComponent(Self.unifiedTokenFilename),
                geminiDir.appendingPathComponent(".gemini/\(Self.unifiedTokenFilename)"),
                appDataDir.appendingPathComponent(Self.legacyTokenFilename),
                geminiDir.appendingPathComponent(Self.legacyTokenFilename),
                geminiDir.appendingPathComponent(".gemini/\(Self.legacyTokenFilename)"),
                geminiDir.appendingPathComponent("oauth_creds.json"),
                geminiDir.appendingPathComponent(".gemini/oauth_creds.json"),
            ]
        } else {
            orderedCandidates = [
                appDataDir.appendingPathComponent(Self.legacyTokenFilename),
                geminiDir.appendingPathComponent(Self.legacyTokenFilename),
                geminiDir.appendingPathComponent(".gemini/\(Self.legacyTokenFilename)"),
                appDataDir.appendingPathComponent(Self.unifiedTokenFilename),
                geminiDir.appendingPathComponent(Self.unifiedTokenFilename),
                geminiDir.appendingPathComponent(".gemini/\(Self.unifiedTokenFilename)"),
                geminiDir.appendingPathComponent("oauth_creds.json"),
                geminiDir.appendingPathComponent(".gemini/oauth_creds.json"),
            ]
        }
        return orderedCandidates.first(where: isNonEmptyFile)
    }

    /// True when `kwwk`-managed standalone `agy` credentials exist on disk.
    public func hasStoredCredentials() -> Bool {
        if FileManager.default.fileExists(atPath: markerFile.path) {
            return true
        }
        return resolvedCredentialFile() != nil
    }

    /// Restrict permissions on any credential files written inside `rootDir` to `0o600`.
    public func tightenCredentialPermissions() {
        let fm = FileManager.default
        for candidate in credentialSearchPaths + unifiedSessionMarkerPaths where fm.fileExists(atPath: candidate.path) {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: candidate.path)
        }
        if fm.fileExists(atPath: markerFile.path) {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: markerFile.path)
        }
    }
}

/// Where standalone `agy` credentials are sourced from.
public enum AgyAuthSource: Sendable, Hashable {
    /// Isolated credentials managed by `kwwk` under `~/.kwwk/runtimes/agy/`.
    case kwwkManaged(AgyAuthPaths)
    /// Existing host `agy` credentials (e.g. `~/.gemini/`).
    case hostDefault
    /// No local `agy` credentials detected.
    case unauthenticated
}

/// Snapshot of standalone `agy` authentication state on this machine.
public struct AgyAuthStatus: Sendable, Hashable {
    public var source: AgyAuthSource

    public init(source: AgyAuthSource) {
        self.source = source
    }

    public var isAuthenticated: Bool {
        if case .unauthenticated = source { return false }
        return true
    }
}

/// Completed standalone `agy` login result (credentials stay strictly on disk).
public struct AgyLoginResult: Sendable, Hashable {
    public var paths: AgyAuthPaths
    public var method: String
    public var authenticateResult: JSONValue?

    public init(paths: AgyAuthPaths, method: String, authenticateResult: JSONValue? = nil) {
        self.paths = paths
        self.method = method
        self.authenticateResult = authenticateResult
    }
}

/// Pending out-of-band login session (`SSH_CONNECTION=1 agy acp --login`).
public struct AgyPendingOOBLogin: Sendable, Hashable {
    public var loginId: String
    public var authorizeURL: URL
    public var paths: AgyAuthPaths

    public init(loginId: String, authorizeURL: URL, paths: AgyAuthPaths) {
        self.loginId = loginId
        self.authorizeURL = authorizeURL
        self.paths = paths
    }
}

/// Model advertised by `agy models` (or curated defaults when offline).
public struct AgyModelDescriptor: Sendable, Hashable {
    public var id: String
    public var displayName: String

    public init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }
}

/// Passive usage snapshot read strictly from `agy -p /usage --output-format json`.
public struct AgyUsageReport: Sendable, Hashable {
    public var rawJSON: JSONValue
    public var rawOutput: String

    public init(rawJSON: JSONValue, rawOutput: String) {
        self.rawJSON = rawJSON
        self.rawOutput = rawOutput
    }
}

/// Drives official unmodified `agy` standalone local authentication, model
/// discovery, and usage queries without ever storing Google OAuth client
/// secrets, extracting raw token bytes, or calling Google OAuth / Code Assist
/// HTTP endpoints directly.
///
/// Login flows:
/// 1. Desktop browser login (`loginWithBrowser`): launches `agy acp`, invokes
///    ACP `authenticate` (`oauth-personal`) with a temporary `open` / `xdg-open`
///    PATH shim that captures `authorizeURL` for display + browser launch while
///    `agy` itself listens on its local loopback port to complete PKCE directly
///    on disk inside `managedPaths`.
/// 2. SSH / headless OOB fallback (`startOOBLogin` + `submitOOBCode`): launches
///    `SSH_CONNECTION=1 agy acp --login` writing credentials directly into
///    `managedPaths` when the user pastes the authorization code.
/// 3. Passive usage (`queryUsage`): executes `agy -p /usage --output-format json`.
public actor AgyAuthManager {
    /// Environment variables stripped from `agy` subprocesses so ambient Gemini
    /// API keys or ADC credentials do not interfere with `agy`'s own OAuth auth.
    public static let conflictingAuthEnvKeys: Set<String> = [
        "GEMINI_API_KEY",
        "GOOGLE_APPLICATION_CREDENTIALS",
        "GOOGLE_CLOUD_PROJECT",
        "AGY_ADC_AUTH",
    ]

    /// Sensible fallback models shown when `agy models` cannot be queried.
    public static let defaultModels: [AgyModelDescriptor] = [
        AgyModelDescriptor(id: "gemini-4-neon-high", displayName: "Gemini 4 Neon (High)"),
        AgyModelDescriptor(id: "gemini-4-neon-medium", displayName: "Gemini 4 Neon (Medium)"),
        AgyModelDescriptor(id: "gemini-4-carbon-high", displayName: "Gemini 4 Carbon (High)"),
        AgyModelDescriptor(id: "gemini-4-hydrogen-high", displayName: "Gemini 4 Hydrogen (High)"),
        AgyModelDescriptor(id: "claude-opus-5-5-high", displayName: "Claude Opus 5.5 (High)"),
        AgyModelDescriptor(id: "claude-sonnet-5-5-high", displayName: "Claude Sonnet 5.5 (High)"),
    ]

    public let binary: String
    public let managedPaths: AgyAuthPaths

    #if os(macOS) || os(Linux)
    private struct ActiveOOBLogin {
        let supervisor: StdioProcessSupervisor
        let paths: AgyAuthPaths
    }

    private var activeOOBLogins: [String: ActiveOOBLogin] = [:]
    #endif

    public init(
        binary: String = "agy",
        managedPaths: AgyAuthPaths = .defaultManaged()
    ) {
        self.binary = binary
        self.managedPaths = managedPaths
    }

    /// True when the current environment looks like an SSH or headless terminal
    /// where opening a local desktop browser is unavailable.
    public static func shouldUseOOBLogin(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if let conn = environment["SSH_CONNECTION"], !conn.trimmingCharacters(in: .whitespaces).isEmpty {
            return true
        }
        if let tty = environment["SSH_TTY"], !tty.trimmingCharacters(in: .whitespaces).isEmpty {
            return true
        }
        #if os(Linux)
        let hasDisplay = !(environment["DISPLAY"] ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        let hasWayland = !(environment["WAYLAND_DISPLAY"] ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        if !hasDisplay && !hasWayland {
            return true
        }
        #endif
        return false
    }

    /// True when existing host `agy` credentials/state are present outside
    /// `~/.kwwk/runtimes/agy/`, allowing `AgyDriver` to work with zero setup.
    public static func hasHostDefaultCredentials(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        let home = environment["HOME"] ?? AgyAuthPaths.currentUserHomePath()
        let homeURL = URL(fileURLWithPath: home, isDirectory: true)
        let candidates = [
            homeURL.appendingPathComponent(".gemini/\(AgyAuthPaths.unifiedTokenFilename)"),
            homeURL.appendingPathComponent(".gemini/\(AgyAuthPaths.legacyTokenFilename)"),
            homeURL.appendingPathComponent(".gemini/oauth_creds.json"),
            homeURL.appendingPathComponent(".gemini/antigravity-cli/\(AgyAuthPaths.unifiedTokenFilename)"),
            homeURL.appendingPathComponent(".gemini/antigravity-cli/\(AgyAuthPaths.legacyTokenFilename)"),
            homeURL.appendingPathComponent(".gemini/antigravity-cli/installation_id"),
            homeURL.appendingPathComponent(".gemini/antigravity-cli/jetski_state.pbtxt"),
        ]
        let fm = FileManager.default
        for candidate in candidates {
            if let attrs = try? fm.attributesOfItem(atPath: candidate.path),
               let size = attrs[.size] as? NSNumber,
               size.intValue > 0 {
                return true
            }
        }
        return false
    }

    /// Inspect current standalone `agy` auth state on disk.
    public func authStatus(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AgyAuthStatus {
        if managedPaths.hasStoredCredentials() {
            return AgyAuthStatus(source: .kwwkManaged(managedPaths))
        }
        if Self.hasHostDefaultCredentials(environment: environment) {
            return AgyAuthStatus(source: .hostDefault)
        }
        return AgyAuthStatus(source: .unauthenticated)
    }

    /// Resolve the `--app-data-dir` and `--gemini-dir` arguments that `AgyDriver`
    /// should pass:
    /// 1. Explicit caller overrides win.
    /// 2. If `kwwk`-managed `~/.kwwk/runtimes/agy/` has stored credentials, use it.
    /// 3. Otherwise return `(nil, nil)` so `agy` uses existing host credentials seamlessly.
    public static func resolveEffectiveStatePaths(
        configuredAppDataDir: String?,
        configuredGeminiDir: String?,
        managedPaths: AgyAuthPaths = .defaultManaged()
    ) -> (appDataDir: String?, geminiDir: String?) {
        if configuredAppDataDir != nil || configuredGeminiDir != nil {
            return (configuredAppDataDir, configuredGeminiDir)
        }
        if managedPaths.hasStoredCredentials() {
            return (managedPaths.appDataDir.path, managedPaths.geminiDir.path)
        }
        return (nil, nil)
    }

    /// Desktop browser login via official `agy acp` `authenticate`.
    ///
    /// Captures the `authorizeURL` via a temporary `open` / `xdg-open` shim so
    /// the caller can display it and open the system browser, while `agy` itself
    /// listens on its local loopback port and writes credentials directly to
    /// `managedPaths` on disk.
    public func loginWithBrowser(
        methodId: String = "oauth-personal",
        extraArgs: [String] = [],
        authorizeURLTimeoutMs: Int = 20_000,
        completionTimeoutMs: Int = 300_000,
        onAuthorizeURL: @escaping @Sendable (URL) async -> Void
    ) async throws -> AgyLoginResult {
        #if os(macOS) || os(Linux)
        let executable = AgyBinaryManager.resolveBinary(explicit: binary) ?? binary
        try managedPaths.ensureDirectories()

        let loginId = UUID().uuidString.lowercased()
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-agy-shim-\(loginId)", isDirectory: true)
        let shimDir = tempRoot.appendingPathComponent("bin", isDirectory: true)
        let captureFile = tempRoot.appendingPathComponent("authorize_url.txt")

        try FileManager.default.createDirectory(
            at: shimDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        try Self.installBrowserShim(in: shimDir, captureFile: captureFile)

        let existingPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin"
        let shimPath = "\(shimDir.path):\(existingPath)"

        var args = [
            "acp",
            "--app-data-dir", managedPaths.appDataDir.path,
            "--gemini-dir", managedPaths.geminiDir.path,
        ]
        args.append(contentsOf: extraArgs)

        let env: [String: String] = [
            "PATH": shimPath,
            "DISPLAY": ":0",
            "BROWSER": shimDir.appendingPathComponent("xdg-open").path,
            "AGY_APP_DATA_DIR": managedPaths.appDataDir.path,
            "GEMINI_CLI_HOME": managedPaths.geminiDir.path,
        ]

        let client = ACPClient(config: ACPClientConfig(
            process: StdioProcessConfig(
                command: executable,
                args: args,
                environment: env,
                envRemovals: Self.conflictingAuthEnvKeys
            ),
            requestTimeoutMs: max(5_000, authorizeURLTimeoutMs)
        ))

        try client.start()

        let authTask = Task<JSONValue, Error> {
            _ = try await client.initialize()
            return try await client.authenticate(methodId: methodId, timeoutMs: max(30_000, completionTimeoutMs))
        }

        // Poll for authorizeURL while also detecting early completion (e.g. cached auth) or cancellation.
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(500, authorizeURLTimeoutMs)) * 1_000_000
        var capturedURL: URL?
        let authFinishedBox = NIOLockedValueBox<Result<JSONValue, Error>?>(nil)
        let watcher = Task {
            do {
                let res = try await authTask.value
                authFinishedBox.withLockedValue { $0 = .success(res) }
            } catch {
                authFinishedBox.withLockedValue { $0 = .failure(error) }
            }
        }

        while DispatchTime.now().uptimeNanoseconds < deadline {
            if Task.isCancelled {
                authTask.cancel()
                watcher.cancel()
                await client.close()
                throw CancellationError()
            }
            if let content = try? String(contentsOf: captureFile, encoding: .utf8) {
                let firstLine = content
                    .split(whereSeparator: \.isNewline)
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty }
                if let firstLine, let url = URL(string: firstLine) {
                    capturedURL = url
                    break
                }
            }
            if authFinishedBox.withLockedValue({ $0 != nil }) {
                break
            }
            if !client.isRunning {
                break
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }

        if let capturedURL {
            await onAuthorizeURL(capturedURL)
        } else if authFinishedBox.withLockedValue({ $0 == nil }) {
            authTask.cancel()
            watcher.cancel()
            await client.close()
            throw RuntimeError.authFailed(
                "Failed to capture Antigravity sign-in URL within \(authorizeURLTimeoutMs)ms"
            )
        }

        let authResult: JSONValue
        do {
            authResult = try await withTaskCancellationHandler {
                try await authTask.value
            } onCancel: {
                authTask.cancel()
                Task { await client.close() }
            }
        } catch {
            watcher.cancel()
            await client.close()
            throw error
        }

        watcher.cancel()
        await client.close()
        try Self.writeAuthMarker(at: managedPaths, method: methodId)
        managedPaths.tightenCredentialPermissions()
        return AgyLoginResult(paths: managedPaths, method: methodId, authenticateResult: authResult)
        #else
        throw RuntimeError.unsupportedPlatform(runtime: "agy-auth")
        #endif
    }

    /// Out-of-band login fallback for SSH / headless terminals using official
    /// `SSH_CONNECTION=1 agy acp --login`.
    public func startOOBLogin(
        timeoutMs: Int = 20_000
    ) async throws -> AgyPendingOOBLogin {
        #if os(macOS) || os(Linux)
        let executable = AgyBinaryManager.resolveBinary(explicit: binary) ?? binary
        try managedPaths.ensureDirectories()
        let loginId = UUID().uuidString.lowercased()

        let args = [
            "acp",
            "--login",
            "--app-data-dir", managedPaths.appDataDir.path,
            "--gemini-dir", managedPaths.geminiDir.path,
        ]
        let env: [String: String] = [
            "SSH_CONNECTION": "1",
            "AGY_APP_DATA_DIR": managedPaths.appDataDir.path,
            "GEMINI_CLI_HOME": managedPaths.geminiDir.path,
        ]

        let supervisor = StdioProcessSupervisor(config: StdioProcessConfig(
            command: executable,
            args: args,
            environment: env,
            envRemovals: Self.conflictingAuthEnvKeys
        ))
        let lines = try supervisor.start()

        let urlBox = NIOLockedValueBox<URL?>(nil)
        let readerTask = Task {
            do {
                for try await line in lines {
                    let text = String(decoding: line, as: UTF8.self)
                    if let found = Self.extractFirstHTTPURL(in: text) {
                        urlBox.withLockedValue { if $0 == nil { $0 = found } }
                        break
                    }
                }
            } catch {}
        }

        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(500, timeoutMs)) * 1_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if Task.isCancelled {
                readerTask.cancel()
                await supervisor.terminate()
                throw CancellationError()
            }
            if urlBox.withLockedValue({ $0 != nil }) { break }
            if let stderrURL = Self.extractFirstHTTPURL(in: supervisor.stderrTail) {
                urlBox.withLockedValue { if $0 == nil { $0 = stderrURL } }
                break
            }
            if !supervisor.isRunning { break }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        readerTask.cancel()

        guard let authorizeURL = urlBox.withLockedValue({ $0 }) else {
            await supervisor.terminate()
            throw RuntimeError.authFailed("Failed to capture OOB authorize URL from agy acp --login")
        }

        activeOOBLogins[loginId] = ActiveOOBLogin(supervisor: supervisor, paths: managedPaths)
        return AgyPendingOOBLogin(loginId: loginId, authorizeURL: authorizeURL, paths: managedPaths)
        #else
        throw RuntimeError.unsupportedPlatform(runtime: "agy-auth")
        #endif
    }

    /// Submit a pasted authorization code to an active OOB login process so
    /// official `agy` finishes authentication and writes credentials to disk.
    public func submitOOBCode(
        loginId: String,
        code: String,
        timeoutMs: Int = 30_000
    ) async throws -> AgyLoginResult {
        #if os(macOS) || os(Linux)
        guard let active = activeOOBLogins.removeValue(forKey: loginId) else {
            throw RuntimeError.authFailed("No pending OOB Antigravity login for id '\(loginId)'")
        }

        do {
            try active.supervisor.writeLine(Data(code.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        } catch {
            await active.supervisor.terminate()
            throw error
        }

        let exitStatus = await Self.waitForExitWithTimeout(
            active.supervisor,
            timeoutMs: timeoutMs,
            graceMs: 500
        )

        if Task.isCancelled {
            await active.supervisor.terminate()
            throw CancellationError()
        }
        guard let exitStatus else {
            await active.supervisor.terminate()
            throw RuntimeError.timeout("agy OOB login timed out after \(timeoutMs)ms")
        }
        guard exitStatus.code == 0 && !exitStatus.signaled else {
            let errTail = active.supervisor.stderrTail
            await active.supervisor.terminate()
            throw RuntimeError.authFailed("agy OOB login exited with status \(exitStatus.code): \(errTail)")
        }

        await active.supervisor.terminate()
        try Self.writeAuthMarker(at: active.paths, method: "oob")
        active.paths.tightenCredentialPermissions()
        return AgyLoginResult(paths: active.paths, method: "oob", authenticateResult: nil)
        #else
        throw RuntimeError.unsupportedPlatform(runtime: "agy-auth")
        #endif
    }

    /// Cancel an active OOB login and terminate its child process.
    public func cancelOOBLogin(loginId: String) async {
        #if os(macOS) || os(Linux)
        if let oob = activeOOBLogins.removeValue(forKey: loginId) {
            await oob.supervisor.terminate()
        }
        #endif
    }

    /// Wipe `kwwk`-managed standalone `agy` credentials (`~/.kwwk/runtimes/agy/`).
    /// Returns `true` if the managed directory existed and was removed.
    @discardableResult
    public func logout() throws -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: managedPaths.rootDir.path) else {
            return false
        }
        try fm.removeItem(at: managedPaths.rootDir)
        return true
    }

    /// Query Antigravity subscription usage exclusively by running official
    /// unmodified `agy -p /usage --output-format json` with a strict timeout.
    public func queryUsage(
        appDataDir: String? = nil,
        geminiDir: String? = nil,
        timeoutMs: Int = 15_000
    ) async throws -> AgyUsageReport {
        #if os(macOS) || os(Linux)
        let executable = AgyBinaryManager.resolveBinary(explicit: binary) ?? binary
        let effective = Self.resolveEffectiveStatePaths(
            configuredAppDataDir: appDataDir,
            configuredGeminiDir: geminiDir,
            managedPaths: managedPaths
        )
        var args = ["-p", "/usage", "--output-format", "json"]
        var env: [String: String] = [:]
        if let dir = effective.appDataDir, !dir.isEmpty {
            args.append(contentsOf: ["--app-data-dir", dir])
            env["AGY_APP_DATA_DIR"] = dir
        }
        if let dir = effective.geminiDir, !dir.isEmpty {
            args.append(contentsOf: ["--gemini-dir", dir])
            env["GEMINI_CLI_HOME"] = dir
        }

        let supervisor = StdioProcessSupervisor(config: StdioProcessConfig(
            command: executable,
            args: args,
            environment: env,
            envRemovals: Self.conflictingAuthEnvKeys
        ))
        let lines = try supervisor.start()
        supervisor.closeStdin()

        let outputBox = NIOLockedValueBox<[String]>([])
        let collectorTask = Task {
            do {
                for try await line in lines {
                    outputBox.withLockedValue { $0.append(String(decoding: line, as: UTF8.self)) }
                }
            } catch {}
        }

        let exitStatus = await Self.waitForExitWithTimeout(
            supervisor,
            timeoutMs: timeoutMs,
            graceMs: 500
        )

        if Task.isCancelled {
            await supervisor.terminate(graceMs: 500)
            collectorTask.cancel()
            throw CancellationError()
        }
        guard let exitStatus else {
            await supervisor.terminate(graceMs: 500)
            collectorTask.cancel()
            throw RuntimeError.timeout("agy -p /usage timed out after \(timeoutMs)ms")
        }
        await collectorTask.value

        let rawOutput = outputBox.withLockedValue { $0.joined(separator: "\n") }
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard exitStatus.code == 0 && !exitStatus.signaled else {
            let detail = supervisor.stderrTail.isEmpty ? rawOutput : supervisor.stderrTail
            throw RuntimeError.processFailed("agy usage exited \(exitStatus.code): \(detail)")
        }

        if let data = rawOutput.data(using: .utf8),
           let parsed = try? JSONDecoder().decode(JSONValue.self, from: data) {
            return AgyUsageReport(rawJSON: parsed, rawOutput: rawOutput)
        }
        for line in rawOutput.split(whereSeparator: \.isNewline).reversed() {
            if let data = String(line).data(using: .utf8),
               let parsed = try? JSONDecoder().decode(JSONValue.self, from: data) {
                return AgyUsageReport(rawJSON: parsed, rawOutput: rawOutput)
            }
        }
        throw RuntimeError.protocolError("agy -p /usage did not output valid JSON: \(rawOutput.prefix(200))")
        #else
        throw RuntimeError.unsupportedPlatform(runtime: "agy-usage")
        #endif
    }

    /// Discover available Antigravity models via official `agy models`,
    /// falling back to `defaultModels` if the command fails or returns none.
    public func listModels(
        appDataDir: String? = nil,
        geminiDir: String? = nil,
        timeoutMs: Int = 10_000
    ) async -> [AgyModelDescriptor] {
        #if os(macOS) || os(Linux)
        guard let executable = AgyBinaryManager.resolveBinary(explicit: binary) else {
            return Self.defaultModels
        }
        let effective = Self.resolveEffectiveStatePaths(
            configuredAppDataDir: appDataDir,
            configuredGeminiDir: geminiDir,
            managedPaths: managedPaths
        )
        var env: [String: String] = [:]
        if let dir = effective.appDataDir, !dir.isEmpty {
            env["AGY_APP_DATA_DIR"] = dir
        }
        if let dir = effective.geminiDir, !dir.isEmpty {
            env["GEMINI_CLI_HOME"] = dir
        }

        let supervisor = StdioProcessSupervisor(config: StdioProcessConfig(
            command: executable,
            args: ["models"],
            environment: env,
            envRemovals: Self.conflictingAuthEnvKeys
        ))
        guard let lines = try? supervisor.start() else {
            return Self.defaultModels
        }
        supervisor.closeStdin()

        let outputBox = NIOLockedValueBox<[String]>([])
        let collectorTask = Task {
            do {
                for try await line in lines {
                    outputBox.withLockedValue { $0.append(String(decoding: line, as: UTF8.self)) }
                }
            } catch {}
        }

        let exitStatus = await Self.waitForExitWithTimeout(
            supervisor,
            timeoutMs: timeoutMs,
            graceMs: 300
        )

        guard let exitStatus, exitStatus.code == 0, !exitStatus.signaled else {
            await supervisor.terminate(graceMs: 300)
            collectorTask.cancel()
            return Self.defaultModels
        }
        await collectorTask.value
        let parsed = Self.parseModelsOutput(outputBox.withLockedValue { $0 })
        return parsed.isEmpty ? Self.defaultModels : parsed
        #else
        return Self.defaultModels
        #endif
    }

    /// Parse `agy models` stdout (`<model-id>\t<display-name>` or bare `<model-id>`).
    public static func parseModelsOutput(_ lines: [String]) -> [AgyModelDescriptor] {
        var result: [AgyModelDescriptor] = []
        var seen: Set<String> = []
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            if lower.hasPrefix("fetching ") || lower.hasPrefix("available models") {
                continue
            }
            let parts = trimmed.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: true)
            guard let first = parts.first else { continue }
            let id = String(first).trimmingCharacters(in: .whitespaces)
            // Model IDs never contain spaces.
            guard !id.isEmpty, !id.contains(" "), seen.insert(id).inserted else { continue }
            let display = parts.count > 1
                ? String(parts[1]).trimmingCharacters(in: .whitespaces)
                : id
            result.append(AgyModelDescriptor(id: id, displayName: display.isEmpty ? id : display))
        }
        return result
    }

    // MARK: - Helpers

    #if os(macOS) || os(Linux)
    private static func waitForExitWithTimeout(
        _ supervisor: StdioProcessSupervisor,
        timeoutMs: Int,
        graceMs: Int = 500
    ) async -> StdioProcessExitStatus? {
        let timedOut = NIOLockedValueBox<Bool>(false)
        return await withTaskCancellationHandler {
            let result = await withTaskGroup(of: StdioProcessExitStatus?.self) { group in
                group.addTask { await supervisor.waitForExit() }
                group.addTask {
                    try? await Task.sleep(nanoseconds: UInt64(max(500, timeoutMs)) * 1_000_000)
                    if !Task.isCancelled {
                        timedOut.withLockedValue { $0 = true }
                        await supervisor.terminate(graceMs: graceMs)
                    }
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            return timedOut.withLockedValue({ $0 }) ? nil : result
        } onCancel: {
            Task { await supervisor.terminate(graceMs: graceMs) }
        }
    }
    #endif

    private static func writeAuthMarker(at paths: AgyAuthPaths, method: String) throws {
        try paths.ensureDirectories()
        let payload: JSONValue = .object([
            "authenticatedAt": .int(Int(Timestamp.now())),
            "method": .string(method),
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(payload)
        try data.write(to: paths.markerFile, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.markerFile.path)
    }

    /// Install executable `open` and `xdg-open` shim scripts that capture the
    /// first `http://` or `https://` argument (falling back to `$1`) atomically
    /// to `captureFile` without launching a real browser.
    private static func installBrowserShim(in directory: URL, captureFile: URL) throws {
        let escapedTarget = captureFile.path.replacingOccurrences(of: "'", with: "'\\''")
        let script = """
        #!/bin/sh
        target=""
        for arg in "$@"; do
          case "$arg" in
            http://*|https://*)
              target="$arg"
              break
              ;;
          esac
        done
        if [ -z "$target" ]; then
          target="$1"
        fi
        printf '%s\\n' "$target" > '\(escapedTarget).tmp'
        mv '\(escapedTarget).tmp' '\(escapedTarget)'
        exit 0
        """
        for name in ["open", "xdg-open"] {
            let shimURL = directory.appendingPathComponent(name)
            try script.write(to: shimURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shimURL.path)
        }
    }

    private static func extractFirstHTTPURL(in text: String) -> URL? {
        guard let regex = try? NSRegularExpression(pattern: #"https?://[^\s"'<>]+"#) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let swiftRange = Range(match.range, in: text) else {
            return nil
        }
        return URL(string: String(text[swiftRange]))
    }
}
