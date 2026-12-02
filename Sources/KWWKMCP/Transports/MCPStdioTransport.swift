import Foundation
import KWWKAI
import NIOConcurrencyHelpers
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Spawns an MCP server and exchanges newline-delimited JSON-RPC messages
/// over its stdin/stdout. Stderr is drained continuously; its tail is kept
/// for error messages (`diagnostics`).
///
/// Only available on macOS and Linux; elsewhere `start()` throws
/// `MCPError.unsupportedTransport`.
public final class MCPStdioTransport: MCPTransport, @unchecked Sendable {
    /// Bytes of stderr kept for error messages.
    public static let stderrTailLimit = 4_000
    /// Grace period between SIGTERM and SIGKILL on close.
    public static let terminateGraceSeconds: Double = 2
    /// How long a server may take to exit after stdin closes before it is
    /// sent SIGTERM.
    public static let stdinCloseGraceSeconds: Double = 1
    /// How long a failure report waits for the stderr reader to catch up
    /// with a server that already exited, so the error can quote it.
    static let stderrDrainGraceSeconds: Double = 2

    public let command: String
    public let args: [String]
    public let env: [String: String]
    public let cwd: String?

    private struct State {
        var stderrBuffer = Data()
        /// The stderr reader saw EOF: every byte the server wrote is in
        /// `stderrBuffer`.
        var stderrDrained = false
        var continuation: AsyncThrowingStream<JSONRPCMessage, Error>.Continuation?
        var closing = false
        var started = false
        #if os(macOS) || os(Linux)
        var process: Process?
        var stdinHandle: FileHandle?
        #endif
    }

    private let state = NIOLockedValueBox(State())
    #if os(macOS) || os(Linux)
    private let writeLock = NIOLock()
    #endif

    /// - Parameters:
    ///   - env: Added to the inherited environment.
    ///   - cwd: Server working directory; nil inherits the process's.
    public init(command: String, args: [String] = [], env: [String: String] = [:], cwd: String? = nil) {
        self.command = command
        self.args = args
        self.env = env
        self.cwd = cwd
    }

    public var diagnostics: String? {
        let tail = state.withLockedValue { $0.stderrBuffer }
        let text = String(decoding: tail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private var stderrDrained: Bool {
        state.withLockedValue { $0.stderrDrained }
    }

    #if os(macOS) || os(Linux)

    public func start() async throws -> AsyncThrowingStream<JSONRPCMessage, Error> {
        try state.withLockedValue { state in
            guard !state.started else { throw MCPError.protocolError("transport already started") }
            state.started = true
        }
        Self.ignoreSIGPIPEOnce

        var environment = ProcessInfo.processInfo.environment
        for (key, value) in env { environment[key] = value }

        let directory = Self.resolvePath(cwd ?? ".", relativeTo: FileManager.default.currentDirectoryPath)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw MCPError.spawnFailed("working directory does not exist: \(directory)")
        }
        guard let executable = Self.findExecutable(command, path: environment["PATH"], relativeTo: directory) else {
            throw MCPError.spawnFailed("command not found: \(command)")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        let (stream, continuation) = AsyncThrowingStream<JSONRPCMessage, Error>.makeStream()
        state.withLockedValue { state in
            state.continuation = continuation
            state.process = process
            state.stdinHandle = stdin.fileHandleForWriting
        }
        process.terminationHandler = { [weak self] _ in
            // stdout EOF normally finishes the stream first. A grandchild that
            // inherited stdout can keep it open, so finish after a grace period
            // regardless.
            guard let transport = self else { return }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                transport.finishAfterExit()
            }
        }
        do {
            try process.run()
        } catch {
            state.withLockedValue { state in
                state.continuation = nil
                state.process = nil
                state.stdinHandle = nil
            }
            continuation.finish()
            throw MCPError.spawnFailed("\(command): \(error.localizedDescription)")
        }
        #if canImport(Darwin)
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        #endif

        let stdoutReader = stdout.fileHandleForReading
        let stderrReader = stderr.fileHandleForReading
        Thread.detachNewThread { [self] in
            var framer = NewlineFramer()
            while true {
                let data = stdoutReader.availableData
                if data.isEmpty { break }
                for line in framer.append(data) { deliver(line: line) }
            }
            if let rest = framer.finish() { deliver(line: rest) }
            // Wait briefly for the exit status so the close error can name it.
            for _ in 0..<20 where process.isRunning {
                Thread.sleep(forTimeInterval: 0.05)
            }
            finishAfterExit()
        }
        Thread.detachNewThread { [self] in
            while true {
                let data = stderrReader.availableData
                if data.isEmpty { break }
                appendStderr(data)
            }
            state.withLockedValue { $0.stderrDrained = true }
        }
        return stream
    }

    public func send(_ message: JSONRPCMessage) async throws {
        var data = try message.encoded()
        data.append(UInt8(ascii: "\n"))
        guard let handle = state.withLockedValue({ $0.closing ? nil : $0.stdinHandle }) else {
            throw MCPError.connectionClosed(details: diagnostics)
        }
        do {
            try writeLock.withLock { try handle.write(contentsOf: data) }
        } catch {
            // A write fails (EPIPE) once the server has exited, which can be
            // before the stderr reader thread has read what it printed on
            // the way out. Give the reader a bounded moment to reach EOF so
            // the error quotes the server's last words.
            let deadline = Date().addingTimeInterval(Self.stderrDrainGraceSeconds)
            while !stderrDrained && Date() < deadline {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            throw MCPError.connectionClosed(details: diagnostics ?? error.localizedDescription)
        }
    }

    public func close() async {
        let (process, stdin, continuation): (
            Process?,
            FileHandle?,
            AsyncThrowingStream<JSONRPCMessage, Error>.Continuation?
        ) = state.withLockedValue { state in
            if state.closing { return (nil, nil, nil) }
            state.closing = true
            let result = (state.process, state.stdinHandle, state.continuation)
            state.stdinHandle = nil
            state.continuation = nil
            return result
        }
        continuation?.finish()
        try? stdin?.close()
        guard let process else { return }
        // MCP stdio shutdown: close stdin and let the server exit on its own
        // first. Wrappers such as `npx` only reach their child through that
        // EOF; signalling the wrapper right away can orphan the real server.
        func waitForExit(_ seconds: Double) async {
            let deadline = Date().addingTimeInterval(seconds)
            while process.isRunning && Date() < deadline {
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
        }
        await waitForExit(Self.stdinCloseGraceSeconds)
        guard process.isRunning else { return }
        process.terminate()
        await waitForExit(Self.terminateGraceSeconds)
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
    }

    private func deliver(line: Data) {
        let messages: [JSONRPCMessage]
        do {
            messages = try JSONRPCMessage.decodeAll(line)
        } catch {
            // Servers sometimes log to stdout; keep the line for diagnostics
            // instead of failing the connection.
            appendStderr(line + Data("\n".utf8))
            return
        }
        guard let continuation = state.withLockedValue({ $0.continuation }) else { return }
        for message in messages { continuation.yield(message) }
    }

    private func appendStderr(_ data: Data) {
        state.withLockedValue { state in
            state.stderrBuffer.append(data)
            if state.stderrBuffer.count > Self.stderrTailLimit {
                state.stderrBuffer = Data(state.stderrBuffer.suffix(Self.stderrTailLimit))
            }
        }
    }

    private func finishAfterExit() {
        let (continuation, process) = state.withLockedValue { state -> (
            AsyncThrowingStream<JSONRPCMessage, Error>.Continuation?,
            Process?
        ) in
            let result = (state.continuation, state.process)
            state.continuation = nil
            return result
        }
        guard let continuation else { return }
        // stdout can close before the stderr reader has read the server's
        // final output; wait for it briefly so the close error carries it.
        let deadline = Date().addingTimeInterval(Self.stderrDrainGraceSeconds)
        while !stderrDrained && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        var details: [String] = []
        if let process, !process.isRunning {
            details.append("server exited with status \(process.terminationStatus)")
        }
        if let tail = diagnostics { details.append(tail) }
        continuation.finish(
            throwing: MCPError.connectionClosed(details: details.isEmpty ? nil : details.joined(separator: "\n"))
        )
    }

    /// Ignore SIGPIPE on Linux, where a pipe cannot opt out per descriptor;
    /// writing to a server that exited must fail with EPIPE, not kill kwwk.
    private static let ignoreSIGPIPEOnce: Void = {
        #if os(Linux)
        _ = signal(SIGPIPE, SIG_IGN)
        #endif
    }()

    #else

    public func start() async throws -> AsyncThrowingStream<JSONRPCMessage, Error> {
        throw MCPError.unsupportedTransport("The stdio MCP transport is not supported on this platform")
    }

    public func send(_ message: JSONRPCMessage) async throws {
        throw MCPError.unsupportedTransport("The stdio MCP transport is not supported on this platform")
    }

    public func close() async {}

    #endif

    // MARK: - Paths

    static func resolvePath(_ path: String, relativeTo base: String) -> String {
        if path.hasPrefix("/") { return URL(fileURLWithPath: path).standardizedFileURL.path }
        return URL(fileURLWithPath: base).appendingPathComponent(path).standardizedFileURL.path
    }

    /// Resolve `command` like a shell would: paths containing `/` are used
    /// as-is (relative to `relativeTo`), bare names are looked up on `PATH`.
    static func findExecutable(_ command: String, path: String?, relativeTo base: String) -> String? {
        let fileManager = FileManager.default
        if command.contains("/") {
            let resolved = resolvePath(command, relativeTo: base)
            return fileManager.isExecutableFile(atPath: resolved) ? resolved : nil
        }
        let searchPath = path ?? "/usr/local/bin:/usr/bin:/bin"
        for directory in searchPath.split(separator: ":") where !directory.isEmpty {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent(command).path
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: candidate, isDirectory: &isDirectory),
               !isDirectory.boolValue,
               fileManager.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}
