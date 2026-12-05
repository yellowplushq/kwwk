import Foundation
import KWWKMCP
import NIOConcurrencyHelpers
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// Configuration for launching a supervised stdio child process.
public struct StdioProcessConfig: Sendable, Hashable {
    public var command: String
    public var args: [String]
    public var cwd: String?
    /// Additional environment variables merged over the base environment.
    public var environment: [String: String]
    /// When true (default), inherits the current process environment before
    /// applying `envRemovals` and `environment` overrides.
    public var inheritEnvironment: Bool
    /// Environment variable keys explicitly stripped before launching.
    public var envRemovals: Set<String>
    /// Maximum bytes kept in `stderrTail`.
    public var stderrTailLimit: Int

    public init(
        command: String,
        args: [String] = [],
        cwd: String? = nil,
        environment: [String: String] = [:],
        inheritEnvironment: Bool = true,
        envRemovals: Set<String> = [],
        stderrTailLimit: Int = 8_192
    ) {
        self.command = command
        self.args = args
        self.cwd = cwd
        self.environment = environment
        self.inheritEnvironment = inheritEnvironment
        self.envRemovals = envRemovals
        self.stderrTailLimit = max(512, stderrTailLimit)
    }
}

/// Process exit outcome reported when a supervised child terminates.
public struct StdioProcessExitStatus: Sendable, Hashable {
    public var code: Int32
    public var signaled: Bool

    public init(code: Int32, signaled: Bool) {
        self.code = code
        self.signaled = signaled
    }
}

/// Supervises an external CLI subprocess using `posix_spawn` in its own
/// process group (`POSIX_SPAWN_SETPGROUP`), with newline-framed stdout,
/// bounded concurrent stderr capture, serialized stdin writes, and
/// guaranteed process-group teardown (`SIGTERM` -> grace -> `SIGKILL`).
///
/// Only supported on macOS and Linux. On iOS and Mac Catalyst, all launch
/// operations throw `RuntimeError.unsupportedPlatform`.
public final class StdioProcessSupervisor: Sendable {
    public let config: StdioProcessConfig

    #if os(macOS) || os(Linux)
    private struct State {
        var pid: pid_t = 0
        var started = false
        var stopped = false
        var exited = false
        var exitStatus: StdioProcessExitStatus?
        var stdinFd: Int32 = -1
        var stderrBuffer = Data()
        var lineContinuation: AsyncThrowingStream<Data, Error>.Continuation?
        var exitWaiters: [CheckedContinuation<StdioProcessExitStatus, Never>] = []
    }

    private let state = NIOLockedValueBox(State())
    private let writeLock = NIOLock()

    public init(config: StdioProcessConfig) {
        self.config = config
    }

    deinit {
        let (pid, stdinFd) = state.withLockedValue { state -> (pid_t, Int32) in
            let p = state.exited ? 0 : state.pid
            let fd = state.stdinFd
            state.stdinFd = -1
            return (p, fd)
        }
        if stdinFd >= 0 { _ = close(stdinFd) }
        if pid > 0 {
            let isLeader = getpgid(pid) == pid
            _ = isLeader ? killpg(pid, SIGKILL) : kill(pid, SIGKILL)
        }
    }

    /// Child process ID (0 before `start()` succeeds).
    public var pid: Int32 {
        state.withLockedValue { Int32($0.pid) }
    }

    /// Whether the child process has started and has not yet been reaped.
    public var isRunning: Bool {
        state.withLockedValue { $0.started && !$0.exited }
    }

    /// Bounded tail of captured stderr output.
    public var stderrTail: String {
        let data = state.withLockedValue { $0.stderrBuffer }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Launch the subprocess and return a stream of complete stdout lines
    /// framed via `NewlineFramer`.
    public func start() throws -> AsyncThrowingStream<Data, Error> {
        try state.withLockedValue { state in
            guard !state.started else {
                throw RuntimeError.invalidState("StdioProcessSupervisor already started")
            }
            state.started = true
        }
        var didSpawn = false
        defer {
            if !didSpawn {
                state.withLockedValue { $0.started = false }
            }
        }
        Self.ignoreSIGPIPEOnce

        var env = config.inheritEnvironment ? ProcessInfo.processInfo.environment : [:]
        for removed in config.envRemovals { env.removeValue(forKey: removed) }
        for (k, v) in config.environment { env[k] = v }

        let baseDir = FileManager.default.currentDirectoryPath
        let resolvedCwd: String?
        if let rawCwd = config.cwd {
            let dir = Self.resolvePath(rawCwd, relativeTo: baseDir)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
                throw RuntimeError.processFailed("Working directory does not exist: \(dir)")
            }
            resolvedCwd = dir
        } else {
            resolvedCwd = nil
        }

        guard let executable = Self.findExecutable(
            config.command,
            path: env["PATH"],
            relativeTo: resolvedCwd ?? baseDir
        ) else {
            throw RuntimeError.unavailable(runtime: config.command, reason: "Executable not found: \(config.command)")
        }

        var stdinPipe: [Int32] = [-1, -1]
        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        guard pipe(&stdinPipe) == 0, pipe(&stdoutPipe) == 0, pipe(&stderrPipe) == 0 else {
            Self.closeIfOpen(stdinPipe[0]); Self.closeIfOpen(stdinPipe[1])
            Self.closeIfOpen(stdoutPipe[0]); Self.closeIfOpen(stdoutPipe[1])
            Self.closeIfOpen(stderrPipe[0]); Self.closeIfOpen(stderrPipe[1])
            throw RuntimeError.processFailed("Failed to create stdio pipes: \(String(cString: strerror(errno)))")
        }

        // Prevent leaked descriptors on exec in unrelated child spawns.
        for fd in [stdinPipe[0], stdinPipe[1], stdoutPipe[0], stdoutPipe[1], stderrPipe[0], stderrPipe[1]] {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
        #if canImport(Darwin)
        _ = fcntl(stdinPipe[1], F_SETNOSIGPIPE, 1)
        #endif

        #if os(Linux)
        var actions = posix_spawn_file_actions_t()
        #else
        var actions: posix_spawn_file_actions_t? = nil
        #endif
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }

        do {
            try Self.checkFileAction(posix_spawn_file_actions_adddup2(&actions, stdinPipe[0], STDIN_FILENO))
            try Self.checkFileAction(posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], STDOUT_FILENO))
            try Self.checkFileAction(posix_spawn_file_actions_adddup2(&actions, stderrPipe[1], STDERR_FILENO))
            for fd in [stdinPipe[0], stdinPipe[1], stdoutPipe[0], stdoutPipe[1], stderrPipe[0], stderrPipe[1]] where fd > STDERR_FILENO {
                try Self.checkFileAction(posix_spawn_file_actions_addclose(&actions, fd))
            }
        } catch {
            Self.closeIfOpen(stdinPipe[0]); Self.closeIfOpen(stdinPipe[1])
            Self.closeIfOpen(stdoutPipe[0]); Self.closeIfOpen(stdoutPipe[1])
            Self.closeIfOpen(stderrPipe[0]); Self.closeIfOpen(stderrPipe[1])
            throw error
        }

        #if os(Linux)
        var attr = posix_spawnattr_t()
        #else
        var attr: posix_spawnattr_t? = nil
        #endif
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }

        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attr, &emptyMask)
        var defaultSignals = Self.catchableSignals()
        posix_spawnattr_setsigdefault(&attr, &defaultSignals)
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
        posix_spawnattr_setflags(&attr, flags)
        posix_spawnattr_setpgroup(&attr, 0)

        // Portable cwd support across Darwin, Linux glibc, and Linux musl:
        // when cwd is requested, `exec "$@"` via `/bin/sh` replaces the shell
        // process in-place with the exact target executable, preserving PID,
        // PGID, and verbatim argument boundaries without shell interpolation.
        let spawnPath: String
        let argvStrings: [String]
        if let resolvedCwd {
            spawnPath = "/bin/sh"
            argvStrings = ["/bin/sh", "-c", "cd \"$1\" && shift && exec \"$@\"", "--", resolvedCwd, executable] + config.args
        } else {
            spawnPath = executable
            argvStrings = [executable] + config.args
        }

        var argv = argvStrings.map { strdup($0) }
        argv.append(nil)
        defer { argv.compactMap { $0 }.forEach { free($0) } }

        var envp = env.map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer { envp.compactMap { $0 }.forEach { free($0) } }

        var childPid: pid_t = 0
        let spawnResult = spawnPath.withCString { path in
            argv.withUnsafeMutableBufferPointer { argvBuffer in
                envp.withUnsafeMutableBufferPointer { envBuffer in
                    posix_spawn(
                        &childPid,
                        path,
                        &actions,
                        &attr,
                        argvBuffer.baseAddress!,
                        envBuffer.baseAddress!
                    )
                }
            }
        }

        // Parent closes child-side ends immediately.
        Self.closeIfOpen(stdinPipe[0])
        Self.closeIfOpen(stdoutPipe[1])
        Self.closeIfOpen(stderrPipe[1])

        guard spawnResult == 0 else {
            Self.closeIfOpen(stdinPipe[1])
            Self.closeIfOpen(stdoutPipe[0])
            Self.closeIfOpen(stderrPipe[0])
            throw RuntimeError.processFailed("posix_spawn(\(config.command)) failed: \(String(cString: strerror(spawnResult)))")
        }

        let spawnedPid = childPid
        didSpawn = true
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        state.withLockedValue { state in
            state.pid = spawnedPid
            state.stdinFd = stdinPipe[1]
            state.lineContinuation = continuation
        }

        let stdoutFd = stdoutPipe[0]
        let stderrFd = stderrPipe[0]

        // Dedicated stderr drain thread so child never blocks on stderr pipe.
        Thread.detachNewThread { [self] in
            defer { _ = close(stderrFd) }
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = read(stderrFd, &buf, buf.count)
                if n > 0 {
                    appendStderr(Data(buf[0..<n]))
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }

        // Dedicated stdout framing thread + waitpid reaper.
        Thread.detachNewThread { [self] in
            defer { _ = close(stdoutFd) }
            var framer = NewlineFramer()
            var buf = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = read(stdoutFd, &buf, buf.count)
                if n > 0 {
                    let chunk = Data(buf[0..<n])
                    for line in framer.append(chunk) {
                        yieldLine(line)
                    }
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            if let remainder = framer.finish() {
                yieldLine(remainder)
            }
            // Reap the child once stdout closes so no zombie remains.
            let exitStatus = Self.waitForChild(pid: spawnedPid)
            finishProcess(status: exitStatus)
        }

        return stream
    }

    /// Write raw bytes to the child's stdin.
    ///
    /// Lock ordering invariant: always acquire `writeLock` before `state` so
    /// `stdinFd` can never be closed and reused by the OS mid-write.
    public func write(_ data: Data) throws {
        try writeLock.withLock {
            let fd = state.withLockedValue { $0.stopped ? -1 : $0.stdinFd }
            guard fd >= 0 else {
                throw RuntimeError.notConnected
            }
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var written = 0
                while written < rawBuffer.count {
                    let n = DarwinOrLinuxWrite(fd, base.advanced(by: written), rawBuffer.count - written)
                    if n > 0 {
                        written += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        throw RuntimeError.processFailed("stdin write failed: \(String(cString: strerror(errno)))")
                    }
                }
            }
        }
    }

    /// Write one line (appending `\n` if missing) to stdin.
    public func writeLine(_ data: Data) throws {
        if data.last == UInt8(ascii: "\n") {
            try write(data)
        } else {
            var framed = data
            framed.append(UInt8(ascii: "\n"))
            try write(framed)
        }
    }

    /// Write a `JSONRPCMessage` as a single compact NDJSON line.
    public func send(_ message: JSONRPCMessage) throws {
        try writeLine(try message.encoded())
    }

    /// Close stdin to signal EOF without forcibly killing the child yet.
    public func closeStdin() {
        writeLock.withLock {
            let fd = state.withLockedValue { state -> Int32 in
                let current = state.stdinFd
                state.stdinFd = -1
                return current
            }
            if fd >= 0 {
                _ = close(fd)
            }
        }
    }

    /// Await process exit and return its exit status.
    public func waitForExit() async -> StdioProcessExitStatus {
        await withCheckedContinuation { continuation in
            let existing: StdioProcessExitStatus? = state.withLockedValue { state in
                if let status = state.exitStatus { return status }
                if !state.started { return StdioProcessExitStatus(code: 0, signaled: false) }
                state.exitWaiters.append(continuation)
                return nil
            }
            if let existing {
                continuation.resume(returning: existing)
            }
        }
    }

    /// Cleanly terminate the entire child process group:
    /// close stdin -> `SIGTERM` to `-pgid` -> wait up to `graceMs` -> `SIGKILL` to `-pgid`.
    public func terminate(graceMs: Int = 1_500) async {
        let (pid, alreadyExited): (pid_t, Bool) = state.withLockedValue { state in
            state.stopped = true
            return (state.pid, state.exited)
        }
        closeStdin()

        guard pid > 0, !alreadyExited else {
            finishStreamIfNeeded()
            return
        }

        let isLeader = getpgid(pid) == pid
        Self.signalProcess(pid, SIGTERM, group: isLeader)

        let graceNs = UInt64(max(50, graceMs)) * 1_000_000
        let deadline = DispatchTime.now().uptimeNanoseconds + graceNs
        while !state.withLockedValue({ $0.exited }) && DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }

        if !state.withLockedValue({ $0.exited }) {
            Self.signalProcess(pid, SIGKILL, group: isLeader)
            let killDeadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            while !state.withLockedValue({ $0.exited }) && DispatchTime.now().uptimeNanoseconds < killDeadline {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        } else if isLeader && killpg(pid, 0) == 0 {
            // Even after leader exits, sweep any stubborn grandchildren in the group.
            _ = killpg(pid, SIGKILL)
        }

        finishStreamIfNeeded()
    }

    private func yieldLine(_ line: Data) {
        let continuation = state.withLockedValue { $0.lineContinuation }
        continuation?.yield(line)
    }

    private func appendStderr(_ chunk: Data) {
        let limit = config.stderrTailLimit
        state.withLockedValue { state in
            state.stderrBuffer.append(chunk)
            if state.stderrBuffer.count > limit {
                state.stderrBuffer = Data(state.stderrBuffer.suffix(limit))
            }
        }
    }

    private func finishProcess(status: StdioProcessExitStatus) {
        // Close stdin under `writeLock` before publishing exit so no concurrent
        // writer can ever write to a closed/reused file descriptor.
        closeStdin()
        let (continuation, waiters) = state.withLockedValue { state -> (
            AsyncThrowingStream<Data, Error>.Continuation?,
            [CheckedContinuation<StdioProcessExitStatus, Never>]
        ) in
            state.exited = true
            state.exitStatus = status
            let cont = state.lineContinuation
            state.lineContinuation = nil
            let w = state.exitWaiters
            state.exitWaiters.removeAll()
            return (cont, w)
        }
        continuation?.finish()
        for waiter in waiters {
            waiter.resume(returning: status)
        }
    }

    private func finishStreamIfNeeded() {
        let cont = state.withLockedValue { state -> AsyncThrowingStream<Data, Error>.Continuation? in
            let c = state.lineContinuation
            state.lineContinuation = nil
            return c
        }
        cont?.finish()
    }

    private static func waitForChild(pid: pid_t) -> StdioProcessExitStatus {
        var rawStatus: Int32 = 0
        while waitpid(pid, &rawStatus, 0) == -1 {
            if errno == EINTR { continue }
            return StdioProcessExitStatus(code: 1, signaled: false)
        }
        let sig = rawStatus & 0x7f
        if sig != 0 {
            return StdioProcessExitStatus(code: sig, signaled: true)
        }
        return StdioProcessExitStatus(code: (rawStatus >> 8) & 0xff, signaled: false)
    }

    @discardableResult
    private static func signalProcess(_ pid: pid_t, _ sig: Int32, group: Bool) -> Int32 {
        guard pid > 0 else { return -1 }
        return group ? killpg(pid, sig) : kill(pid, sig)
    }

    private static func closeIfOpen(_ fd: Int32) {
        if fd >= 0 { _ = close(fd) }
    }

    private static func checkFileAction(_ code: Int32) throws {
        guard code == 0 else {
            throw RuntimeError.processFailed("posix_spawn file action failed: \(String(cString: strerror(code)))")
        }
    }

    private static func catchableSignals() -> sigset_t {
        var set = sigset_t()
        sigfillset(&set)
        sigdelset(&set, SIGKILL)
        sigdelset(&set, SIGSTOP)
        return set
    }

    private static let ignoreSIGPIPEOnce: Void = {
        _ = signal(SIGPIPE, SIG_IGN)
    }()

    private func DarwinOrLinuxWrite(_ fd: Int32, _ buf: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.write(fd, buf, count)
        #elseif canImport(Musl)
        return Musl.write(fd, buf, count)
        #elseif canImport(Glibc)
        return Glibc.write(fd, buf, count)
        #endif
    }

    /// Resolve a command name against `PATH` or a relative path against `relativeTo`.
    public static func findExecutable(
        _ command: String,
        path: String? = ProcessInfo.processInfo.environment["PATH"],
        relativeTo base: String = FileManager.default.currentDirectoryPath
    ) -> String? {
        let fm = FileManager.default
        if command.contains("/") {
            let resolved = resolvePath(command, relativeTo: base)
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: resolved, isDirectory: &isDir)
                && !isDir.boolValue
                && fm.isExecutableFile(atPath: resolved)
                ? resolved
                : nil
        }
        let searchPath = path ?? "/usr/local/bin:/usr/bin:/bin"
        for dir in searchPath.split(separator: ":") where !dir.isEmpty {
            let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent(command).path
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate, isDirectory: &isDir),
               !isDir.boolValue,
               fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    public static func resolvePath(_ path: String, relativeTo base: String) -> String {
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path).standardizedFileURL.path
        }
        return URL(fileURLWithPath: base).appendingPathComponent(path).standardizedFileURL.path
    }

    #else

    public init(config: StdioProcessConfig) {
        self.config = config
    }

    public var pid: Int32 { 0 }
    public var isRunning: Bool { false }
    public var stderrTail: String { "" }

    public func start() throws -> AsyncThrowingStream<Data, Error> {
        throw RuntimeError.unsupportedPlatform(runtime: "stdio-process")
    }

    public func write(_ data: Data) throws {
        throw RuntimeError.unsupportedPlatform(runtime: "stdio-process")
    }

    public func writeLine(_ data: Data) throws {
        throw RuntimeError.unsupportedPlatform(runtime: "stdio-process")
    }

    public func send(_ message: JSONRPCMessage) throws {
        throw RuntimeError.unsupportedPlatform(runtime: "stdio-process")
    }

    public func closeStdin() {}

    public func waitForExit() async -> StdioProcessExitStatus {
        StdioProcessExitStatus(code: -1, signaled: false)
    }

    public func terminate(graceMs: Int = 1_500) async {}

    public static func findExecutable(
        _ command: String,
        path: String? = nil,
        relativeTo base: String = ""
    ) -> String? {
        nil
    }

    public static func resolvePath(_ path: String, relativeTo base: String) -> String {
        path
    }

    #endif
}
