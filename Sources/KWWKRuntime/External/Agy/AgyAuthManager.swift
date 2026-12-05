import Foundation
import KWWKAI
import KWWKAuth
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import NIOConcurrencyHelpers

/// Active non-interactive `agy` OAuth login flow captured via the `open` /
/// `xdg-open` PATH shim while official `agy acp` awaits its loopback callback.
public struct AgyPendingLogin: Sendable, Hashable {
    public var loginId: String
    public var authorizeURL: URL
    public var callbackPort: Int
    public var callbackPath: String

    public init(loginId: String, authorizeURL: URL, callbackPort: Int, callbackPath: String) {
        self.loginId = loginId
        self.authorizeURL = authorizeURL
        self.callbackPort = callbackPort
        self.callbackPath = callbackPath
    }
}

/// Completed `agy` login returning the raw `antigravity-oauth-token` bytes
/// written by the official `agy` CLI binary.
public struct AgyLoginCompletion: Sendable, Hashable {
    public var tokenData: Data
    public var tokenPath: URL
    public var authenticateResult: JSONValue

    public init(tokenData: Data, tokenPath: URL, authenticateResult: JSONValue) {
        self.tokenData = tokenData
        self.tokenPath = tokenPath
        self.authenticateResult = authenticateResult
    }
}

/// Pending out-of-band login session (`SSH_CONNECTION=1 agy acp --login`).
public struct AgyPendingOOBLogin: Sendable, Hashable {
    public var loginId: String
    public var authorizeURL: URL

    public init(loginId: String, authorizeURL: URL) {
        self.loginId = loginId
        self.authorizeURL = authorizeURL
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

/// Drives official unmodified `agy` authentication and usage flows without
/// ever storing Google OAuth client secrets or calling Google OAuth / Code
/// Assist HTTP endpoints directly.
///
/// Login flows:
/// 1. Primary (`startLogin` + `completeLogin`): launches `agy acp`, invokes
///    ACP `authenticate` (`oauth-personal`) with `DISPLAY=:0` and a temporary
///    `open` / `xdg-open` shim prepended to `PATH` to capture `authorizeURL`
///    and `agy`'s internal `127.0.0.1:<port>/auth/callback` listener, then
///    forwards the host's callback URL/query to `127.0.0.1:<port>/auth/callback`
///    so official `agy` finishes PKCE and writes `antigravity-oauth-token`.
/// 2. OOB fallback (`startOOBLogin` + `submitOOBCode`): launches
///    `SSH_CONNECTION=1 agy acp --login --app-data-dir <dir>` and feeds the
///    user's pasted authorization code over stdin.
/// 3. Passive usage (`queryUsage`): executes `agy -p /usage --output-format json`
///    with a strict timeout.
public actor AgyAuthManager {
    public let binary: String

    #if os(macOS) || os(Linux)
    /// Process-lifetime HTTP client with redirects disabled so local loopback
    /// callback forwarding never follows 3xx redirects and avoids Linux
    /// swift-corelibs-foundation `URLSession` EPOLLOUT busy-spin.
    private static let loopbackHTTPClient = URLSessionHTTPClient(redirects: .never)

    private struct ActiveLoopbackLogin {
        let client: ACPClient
        let authTask: Task<JSONValue, Error>
        let tempRoot: URL
        let tokenSearchPaths: [URL]
        let callbackPort: Int
        let callbackPath: String
    }

    private struct ActiveOOBLogin {
        let supervisor: StdioProcessSupervisor
        let tempRoot: URL?
        let tokenSearchPaths: [URL]
    }

    private var activeLogins: [String: ActiveLoopbackLogin] = [:]
    private var activeOOBLogins: [String: ActiveOOBLogin] = [:]
    #endif

    public init(binary: String = "agy") {
        self.binary = binary
    }

    /// Start a non-interactive `agy acp` `authenticate` login and capture its
    /// `authorizeURL` and loopback callback port via a temporary `open` /
    /// `xdg-open` shim prepended to `PATH`.
    public func startLogin(
        methodId: String = "oauth-personal",
        appDataDir: String? = nil,
        geminiDir: String? = nil,
        extraArgs: [String] = [],
        timeoutMs: Int = 20_000
    ) async throws -> AgyPendingLogin {
        #if os(macOS) || os(Linux)
        let loginId = UUID().uuidString.lowercased()
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-agy-auth-\(loginId)", isDirectory: true)
        let shimDir = tempRoot.appendingPathComponent("bin", isDirectory: true)
        let captureFile = tempRoot.appendingPathComponent("authorize_url.txt")
        let effectiveAppDataDir = appDataDir ?? tempRoot.appendingPathComponent("app-data", isDirectory: true).path
        let effectiveGeminiDir = geminiDir ?? tempRoot.appendingPathComponent("gemini", isDirectory: true).path

        try FileManager.default.createDirectory(
            at: tempRoot,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(at: shimDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: effectiveAppDataDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: effectiveGeminiDir, withIntermediateDirectories: true)

        try Self.installBrowserShim(in: shimDir, captureFile: captureFile)

        let existingPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin"
        let shimPath = "\(shimDir.path):\(existingPath)"

        var args = ["acp", "--app-data-dir", effectiveAppDataDir]
        if let geminiDir, !geminiDir.isEmpty {
            args.append(contentsOf: ["--gemini-dir", geminiDir])
        }
        args.append(contentsOf: extraArgs)

        let env: [String: String] = [
            "PATH": shimPath,
            "DISPLAY": ":0",
            "BROWSER": shimDir.appendingPathComponent("xdg-open").path,
            "AGY_APP_DATA_DIR": effectiveAppDataDir,
            "GEMINI_CLI_HOME": effectiveGeminiDir,
        ]

        let client = ACPClient(config: ACPClientConfig(
            process: StdioProcessConfig(
                command: binary,
                args: args,
                environment: env
            ),
            requestTimeoutMs: max(5_000, timeoutMs)
        ))

        do {
            try client.start()
            _ = try await client.initialize()
        } catch {
            await client.close()
            try? FileManager.default.removeItem(at: tempRoot)
            throw error
        }

        let authTask = Task<JSONValue, Error> {
            try await client.authenticate(methodId: methodId, timeoutMs: max(30_000, timeoutMs * 3))
        }

        // Poll captureFile until the shim writes the authorize URL or timeout expires.
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(500, timeoutMs)) * 1_000_000
        var capturedURLString: String?
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if let content = try? String(contentsOf: captureFile, encoding: .utf8) {
                let firstLine = content
                    .split(whereSeparator: \.isNewline)
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty }
                if let firstLine {
                    capturedURLString = firstLine
                    break
                }
            }
            if !client.isRunning {
                break
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }

        guard let capturedURLString,
              let authorizeURL = URL(string: capturedURLString),
              let callback = Self.extractLoopbackCallback(from: authorizeURL) else {
            authTask.cancel()
            await client.close()
            try? FileManager.default.removeItem(at: tempRoot)
            throw RuntimeError.authFailed(
                "Failed to capture Antigravity authorize URL and loopback callback port within \(timeoutMs)ms"
            )
        }

        let tokenPaths = [
            URL(fileURLWithPath: effectiveAppDataDir).appendingPathComponent("antigravity-oauth-token"),
            URL(fileURLWithPath: effectiveGeminiDir).appendingPathComponent("antigravity-oauth-token"),
            URL(fileURLWithPath: effectiveGeminiDir).appendingPathComponent(".gemini/antigravity-oauth-token"),
        ]
        activeLogins[loginId] = ActiveLoopbackLogin(
            client: client,
            authTask: authTask,
            tempRoot: tempRoot,
            tokenSearchPaths: tokenPaths,
            callbackPort: callback.port,
            callbackPath: callback.path
        )

        return AgyPendingLogin(
            loginId: loginId,
            authorizeURL: authorizeURL,
            callbackPort: callback.port,
            callbackPath: callback.path
        )
        #else
        throw RuntimeError.unsupportedPlatform(runtime: "agy-auth")
        #endif
    }

    /// Forward the OAuth callback query parameters to `agy`'s own local
    /// `127.0.0.1:<port><callbackPath>` listener, await `agy`'s `authenticate`
    /// completion, and return the raw `antigravity-oauth-token` bytes.
    public func completeLogin(
        loginId: String,
        callbackURL: URL,
        timeoutMs: Int = 20_000
    ) async throws -> AgyLoginCompletion {
        #if os(macOS) || os(Linux)
        guard let active = activeLogins.removeValue(forKey: loginId) else {
            throw RuntimeError.authFailed("No pending Antigravity login for id '\(loginId)'")
        }

        func cleanupActive(cancelAuthTask: Bool) async {
            if cancelAuthTask {
                active.authTask.cancel()
            }
            await active.client.close()
            try? FileManager.default.removeItem(at: active.tempRoot)
        }

        guard let incomingComponents = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            await cleanupActive(cancelAuthTask: true)
            throw RuntimeError.authFailed("Invalid callback URL")
        }
        var targetComponents = URLComponents()
        targetComponents.scheme = "http"
        targetComponents.host = "127.0.0.1"
        targetComponents.port = active.callbackPort
        targetComponents.path = active.callbackPath
        targetComponents.percentEncodedQuery = incomingComponents.percentEncodedQuery

        guard let localCallbackURL = targetComponents.url else {
            await cleanupActive(cancelAuthTask: true)
            throw RuntimeError.authFailed("Failed to construct local loopback callback URL")
        }

        let authResult: JSONValue
        do {
            let (httpResponse, bodyStream) = try await Self.loopbackHTTPClient.stream(
                url: localCallbackURL,
                method: "GET",
                headers: [:],
                body: nil,
                cancellation: nil,
                timeoutSeconds: Double(max(1_000, timeoutMs)) / 1000.0
            )
            // Drain loopback response body cleanly.
            do {
                for try await _ in bodyStream {}
            } catch {}

            guard (200..<300).contains(httpResponse.statusCode) else {
                await cleanupActive(cancelAuthTask: true)
                throw RuntimeError.authFailed("Local agy callback listener returned HTTP \(httpResponse.statusCode)")
            }

            authResult = try await active.authTask.value
        } catch {
            await cleanupActive(cancelAuthTask: true)
            throw error
        }

        // Read the raw token file written by official `agy` BEFORE removing tempRoot.
        guard let tokenPath = active.tokenSearchPaths.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let tokenData = try? Data(contentsOf: tokenPath),
              !tokenData.isEmpty else {
            await cleanupActive(cancelAuthTask: false)
            throw RuntimeError.authFailed("agy authenticate succeeded but antigravity-oauth-token was not found")
        }

        await cleanupActive(cancelAuthTask: false)

        return AgyLoginCompletion(
            tokenData: tokenData,
            tokenPath: tokenPath,
            authenticateResult: authResult
        )
        #else
        throw RuntimeError.unsupportedPlatform(runtime: "agy-auth")
        #endif
    }

    /// Cancel an in-flight login and clean up its child process and temp files.
    public func cancelLogin(loginId: String) async {
        #if os(macOS) || os(Linux)
        if let active = activeLogins.removeValue(forKey: loginId) {
            active.authTask.cancel()
            await active.client.close()
            try? FileManager.default.removeItem(at: active.tempRoot)
        }
        if let oob = activeOOBLogins.removeValue(forKey: loginId) {
            await oob.supervisor.terminate()
            if let tempRoot = oob.tempRoot {
                try? FileManager.default.removeItem(at: tempRoot)
            }
        }
        #endif
    }

    /// Out-of-band login fallback using official
    /// `SSH_CONNECTION=1 agy acp --login --app-data-dir <dir>`.
    public func startOOBLogin(
        appDataDir: String = "antigravity-cli",
        geminiDir: String? = nil,
        timeoutMs: Int = 20_000
    ) async throws -> AgyPendingOOBLogin {
        #if os(macOS) || os(Linux)
        let loginId = UUID().uuidString.lowercased()
        let tempRoot: URL? = appDataDir.hasPrefix("/") ? nil : FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-agy-oob-\(loginId)", isDirectory: true)
        let effectiveAppDataDir: String
        if let tempRoot {
            try FileManager.default.createDirectory(
                at: tempRoot,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let resolvedURL = tempRoot.appendingPathComponent(appDataDir, isDirectory: true)
            try FileManager.default.createDirectory(
                at: resolvedURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            effectiveAppDataDir = resolvedURL.path
        } else {
            effectiveAppDataDir = appDataDir
        }

        var args = ["acp", "--login", "--app-data-dir", effectiveAppDataDir]
        if let geminiDir, !geminiDir.isEmpty {
            args.append(contentsOf: ["--gemini-dir", geminiDir])
        }
        var env: [String: String] = ["SSH_CONNECTION": "1"]
        if let geminiDir, !geminiDir.isEmpty {
            env["GEMINI_CLI_HOME"] = geminiDir
        }

        let supervisor = StdioProcessSupervisor(config: StdioProcessConfig(
            command: binary,
            args: args,
            environment: env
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
            if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
            throw RuntimeError.authFailed("Failed to capture OOB authorize URL from agy --login")
        }

        var tokenPaths: [URL] = [
            URL(fileURLWithPath: effectiveAppDataDir).appendingPathComponent("antigravity-oauth-token"),
        ]
        if let geminiDir {
            tokenPaths.append(URL(fileURLWithPath: geminiDir).appendingPathComponent("antigravity-oauth-token"))
        }
        activeOOBLogins[loginId] = ActiveOOBLogin(
            supervisor: supervisor,
            tempRoot: tempRoot,
            tokenSearchPaths: tokenPaths
        )
        return AgyPendingOOBLogin(loginId: loginId, authorizeURL: authorizeURL)
        #else
        throw RuntimeError.unsupportedPlatform(runtime: "agy-auth")
        #endif
    }

    /// Submit a pasted authorization code to an active OOB login process.
    public func submitOOBCode(
        loginId: String,
        code: String,
        timeoutMs: Int = 20_000
    ) async throws -> Data {
        #if os(macOS) || os(Linux)
        guard let active = activeOOBLogins.removeValue(forKey: loginId) else {
            throw RuntimeError.authFailed("No pending OOB Antigravity login for id '\(loginId)'")
        }

        func cleanupOOB() async {
            await active.supervisor.terminate()
            if let tempRoot = active.tempRoot {
                try? FileManager.default.removeItem(at: tempRoot)
            }
        }

        do {
            try active.supervisor.writeLine(Data(code.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        } catch {
            await cleanupOOB()
            throw error
        }

        let exitStatus = await withTaskGroup(of: StdioProcessExitStatus?.self) { group in
            group.addTask { await active.supervisor.waitForExit() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(500, timeoutMs)) * 1_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }

        guard let exitStatus else {
            await cleanupOOB()
            throw RuntimeError.timeout("agy OOB login timed out after \(timeoutMs)ms")
        }
        guard exitStatus.code == 0 && !exitStatus.signaled else {
            let errTail = active.supervisor.stderrTail
            await cleanupOOB()
            throw RuntimeError.authFailed("agy OOB login exited with status \(exitStatus.code): \(errTail)")
        }

        let tokenData: Data
        if let tokenPath = active.tokenSearchPaths.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
           let data = try? Data(contentsOf: tokenPath),
           !data.isEmpty {
            tokenData = data
        } else {
            tokenData = Data()
        }
        await cleanupOOB()
        return tokenData
        #else
        throw RuntimeError.unsupportedPlatform(runtime: "agy-auth")
        #endif
    }

    /// Query Antigravity subscription usage exclusively by running official
    /// unmodified `agy -p /usage --output-format json` with a strict timeout.
    public func queryUsage(
        appDataDir: String? = nil,
        geminiDir: String? = nil,
        timeoutMs: Int = 15_000
    ) async throws -> AgyUsageReport {
        #if os(macOS) || os(Linux)
        var args = ["-p", "/usage", "--output-format", "json"]
        if let appDataDir, !appDataDir.isEmpty {
            args.append(contentsOf: ["--app-data-dir", appDataDir])
        }
        if let geminiDir, !geminiDir.isEmpty {
            args.append(contentsOf: ["--gemini-dir", geminiDir])
        }

        let supervisor = StdioProcessSupervisor(config: StdioProcessConfig(
            command: binary,
            args: args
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

        let exitStatus = await withTaskGroup(of: StdioProcessExitStatus?.self) { group in
            group.addTask { await supervisor.waitForExit() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(500, timeoutMs)) * 1_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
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
        // Fallback: look for the last JSON object line in stdout.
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

    // MARK: - Helpers

    /// Install executable `open` and `xdg-open` shim scripts that capture `$1`
    /// atomically to `captureFile` without launching a real browser.
    private static func installBrowserShim(in directory: URL, captureFile: URL) throws {
        let escapedTarget = captureFile.path.replacingOccurrences(of: "'", with: "'\\''")
        let script = """
        #!/bin/sh
        printf '%s\\n' "$1" > '\(escapedTarget).tmp'
        mv '\(escapedTarget).tmp' '\(escapedTarget)'
        exit 0
        """
        for name in ["open", "xdg-open"] {
            let shimURL = directory.appendingPathComponent(name)
            try script.write(to: shimURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shimURL.path)
        }
    }

    /// Parse `redirect_uri` from `authorizeURL` and verify it points to a local
    /// loopback callback (`127.0.0.1` or `localhost`).
    public static func extractLoopbackCallback(from authorizeURL: URL) -> (port: Int, path: String)? {
        guard let comps = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false),
              let redirectRaw = comps.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
              let redirectURL = URL(string: redirectRaw),
              let redirectComps = URLComponents(url: redirectURL, resolvingAgainstBaseURL: false),
              let host = redirectComps.host?.lowercased(),
              (host == "127.0.0.1" || host == "localhost"),
              let port = redirectComps.port,
              port > 0 else {
            return nil
        }
        let path = redirectComps.path.isEmpty ? "/auth/callback" : redirectComps.path
        return (port: port, path: path)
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
