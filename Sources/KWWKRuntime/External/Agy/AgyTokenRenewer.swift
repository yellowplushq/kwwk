import Foundation
import NIOConcurrencyHelpers

/// Refreshes an expiring raw `antigravity-oauth-token` file strictly through
/// the official unmodified `agy` CLI binary (`agy models`), with ZERO embedded
/// OAuth `clientID` / `clientSecret` and ZERO direct Google OAuth HTTP calls.
///
/// How it works:
/// 1. Creates a clean isolated temporary directory (`0o700`).
/// 2. Copies the raw `antigravity-oauth-token` bytes (`0o600`) into that
///    temporary `--gemini-dir` (and `antigravity-oauth-token` root path).
/// 3. Executes official `agy models --gemini-dir <tempDir>` with isolated
///    environment so `agy` itself refreshes the token file on disk.
/// 4. Reads back the updated raw `antigravity-oauth-token` bytes and wipes the
///    temporary directory before returning.
public struct AgyTokenRenewer: Sendable {
    public var binary: String
    public var tokenFilename: String

    public init(
        binary: String = "agy",
        tokenFilename: String = "antigravity-oauth-token"
    ) {
        self.binary = binary
        self.tokenFilename = tokenFilename
    }

    /// Refresh raw `antigravity-oauth-token` bytes using official `agy models`.
    public func renew(
        tokenData: Data,
        extraArgs: [String] = [],
        timeoutMs: Int = 20_000
    ) async throws -> Data {
        #if os(macOS) || os(Linux)
        guard !tokenData.isEmpty else {
            throw RuntimeError.authFailed("Cannot renew empty antigravity-oauth-token")
        }

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
            .appendingPathComponent("kwwk-agy-renew-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: tempDir) }

        let tokenURL = tempDir.appendingPathComponent(tokenFilename)
        try tokenData.write(to: tokenURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)

        let args = ["models", "--gemini-dir", tempDir.path] + extraArgs
        let supervisor = StdioProcessSupervisor(config: StdioProcessConfig(
            command: binary,
            args: args,
            environment: [
                "HOME": tempDir.path,
                "GEMINI_CLI_HOME": tempDir.path,
            ],
            envRemovals: [
                "GOOGLE_APPLICATION_CREDENTIALS",
                "GEMINI_API_KEY",
                "AGY_ADC_AUTH",
            ]
        ))

        let lines = try supervisor.start()
        supervisor.closeStdin()
        let drainTask = Task {
            do {
                for try await _ in lines {}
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
            drainTask.cancel()
            throw RuntimeError.timeout("agy models token renewal timed out after \(timeoutMs)ms")
        }
        await drainTask.value

        guard exitStatus.code == 0 && !exitStatus.signaled else {
            throw RuntimeError.authFailed(
                "agy models token renewal failed (exit \(exitStatus.code)): \(supervisor.stderrTail)"
            )
        }

        guard let updatedData = try? Data(contentsOf: tokenURL), !updatedData.isEmpty else {
            throw RuntimeError.authFailed("Updated \(tokenFilename) missing after agy models")
        }
        return updatedData
        #else
        throw RuntimeError.unsupportedPlatform(runtime: "agy-token-renewer")
        #endif
    }
}
