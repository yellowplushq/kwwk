import Foundation
import KWWKAI
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public struct LSToolOptions: Sendable {
    public var operations: LSOperations
    public init(
        operations: LSOperations = LocalLSOperations()
    ) {
        self.operations = operations
    }
}

public struct LocalLSOperations: LSOperations {
    public init() {}

    public func list(path: String) async throws -> [LSEntry] {
        let result = try await list(
            path: path,
            limit: nil,
            timeBudget: Truncate.lsDefaultTimeBudgetSeconds,
            cancellation: nil
        )
        return result.entries
    }

    public func list(
        path: String,
        limit: Int?,
        timeBudget: Double?,
        cancellation: CancellationHandle?
    ) async throws -> LSListResult {
        try cancellation?.throwIfCancelled()
        let budget = Self.timeBudget(timeBudget)
        let scan = BoundedLSScan(path: path, limit: limit, timeBudget: budget)
        let outcome = await scan.run(cancellation: cancellation)
        if outcome.cancelled {
            try cancellation?.throwIfCancelled()
            throw CancellationError()
        }
        if let error = outcome.error {
            throw error
        }
        return LSListResult(
            entries: outcome.entries,
            timedOut: outcome.timedOut,
            timeoutSeconds: outcome.timedOut ? budget : nil
        )
    }

    static func timeBudget(_ requested: Double?) -> Double {
        guard let requested, requested.isFinite, requested > 0 else {
            return Truncate.lsDefaultTimeBudgetSeconds
        }
        return min(requested, Truncate.lsMaxTimeBudgetSeconds)
    }
}

private final class BoundedLSScan: @unchecked Sendable {
    private let path: String
    private let limit: Int?
    private let timeBudget: TimeInterval

    private let condition = NSCondition()
    private var entries: [LSEntry] = []
    private var error: Error?
    private var finished = false
    private var timedOut = false
    private var cancelled = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(path: String, limit: Int?, timeBudget: TimeInterval) {
        self.path = path
        self.limit = limit
        self.timeBudget = timeBudget
    }

    func run(cancellation: CancellationHandle?) async -> (entries: [LSEntry], error: Error?, timedOut: Bool, cancelled: Bool) {
        let reg = cancellation?.onCancel { [self] _ in halt(timedOut: false, cancelled: true) }
        defer { reg?.cancel() }

        if cancellation?.isCancelled == true || Task.isCancelled {
            return ([], nil, false, true)
        }

        let worker = Thread { [self] in execute() }
        worker.name = "kwwk.ls.read"
        worker.start()

        let deadline = Date(timeIntervalSinceNow: timeBudget)
        let watchdog = Thread { [self] in watch(until: deadline) }
        watchdog.name = "kwwk.ls.deadline"
        watchdog.start()

        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                wait(with: cont)
            }
        } onCancel: { [self] in
            halt(timedOut: false, cancelled: true)
        }

        return outcome()
    }

    private func wait(with cont: CheckedContinuation<Void, Never>) {
        condition.lock()
        if finished {
            condition.unlock()
            cont.resume()
        } else {
            continuation = cont
            condition.unlock()
        }
    }

    private func outcome() -> (entries: [LSEntry], error: Error?, timedOut: Bool, cancelled: Bool) {
        condition.lock()
        defer { condition.unlock() }
        return (entries, error, timedOut, cancelled)
    }

    private func isFinished() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return finished
    }

    private func halt(timedOut: Bool, cancelled: Bool, error: Error? = nil) {
        condition.lock()
        if !finished {
            self.timedOut = timedOut
            self.cancelled = cancelled
            if let error { self.error = error }
            finished = true
            condition.broadcast()
            let pending = continuation
            continuation = nil
            condition.unlock()
            pending?.resume()
            return
        }
        condition.unlock()
    }

    private func watch(until deadline: Date) {
        condition.lock()
        defer { condition.unlock() }
        while !finished {
            if !condition.wait(until: deadline) && !finished && Date() >= deadline {
                timedOut = true
                finished = true
                condition.broadcast()
                let pending = continuation
                continuation = nil
                condition.unlock()
                pending?.resume()
                condition.lock()
                return
            }
        }
    }

    private func execute() {
        var dirStat = stat()
        guard stat(path, &dirStat) == 0 else {
            halt(timedOut: false, cancelled: false, error: CodingToolError.fileNotFound(path))
            return
        }
        guard let dir = opendir(path) else {
            let code = errno
            let err: Error = (code == ENOENT)
                ? CodingToolError.fileNotFound(path)
                : NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            halt(timedOut: false, cancelled: false, error: err)
            return
        }
        var names: [String] = []
        while true {
            if isFinished() {
                closedir(dir)
                return
            }
            errno = 0
            guard let entry = readdir(dir) else {
                if errno == EINTR { continue }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: entry.pointee.d_name)) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            names.append(name)
        }
        closedir(dir)

        names.sort()
        let namesToStat: ArraySlice<String>
        if let limit, limit >= 0 {
            namesToStat = names.prefix(limit)
        } else {
            namesToStat = names[...]
        }

        let base = path.hasSuffix("/") ? path : path + "/"
        for name in namesToStat {
            if isFinished() { return }
            let full = base + name
            var info = stat()
            guard lstat(full, &info) == 0 else { continue }
            let mode = Int(info.st_mode) & Int(S_IFMT)
            let kind: LSEntry.Kind
            switch mode {
            case Int(S_IFDIR): kind = .directory
            case Int(S_IFLNK): kind = .symlink
            default: kind = .file
            }
            let entry = LSEntry(name: name, kind: kind, size: Int64(info.st_size))
            condition.lock()
            if finished {
                condition.unlock()
                return
            }
            entries.append(entry)
            condition.unlock()
        }
        halt(timedOut: false, cancelled: false)
    }
}

public func createLSTool(
    cwd: String,
    options: LSToolOptions = .init(),
    fileAccessPolicy: FileAccessPolicy = .unrestricted
) -> AgentTool {
    let parameters: JSONValue = [
        "type": "object",
        "properties": [
            "path": ["type": "string"],
            "limit": ["type": "number"],
            "timeoutSeconds": ["type": "number"],
        ],
    ]
    let ops = options.operations
    let defaultBudget = Int(Truncate.lsDefaultTimeBudgetSeconds)
    let maxBudget = Int(Truncate.lsMaxTimeBudgetSeconds)
    var tool = AgentTool(
        name: "ls",
        label: "ls",
        description: "List the contents of a directory. Stops after `timeoutSeconds` (default \(defaultBudget), at most \(maxBudget)) and returns partial entries.",
        parameters: parameters,
        execute: { _, args, cancellation, _ in
            try cancellation?.throwIfCancelled()
            let rawPath: String
            if case .object(let obj) = args, case .string(let p) = obj["path"] ?? .null {
                rawPath = p.isEmpty ? "." : p
            } else {
                rawPath = "."
            }
            let path = try PathUtils.resolveForAccess(
                rawPath,
                cwd: cwd,
                policy: fileAccessPolicy,
                intent: .read
            )
            let limit: Int? = {
                if case .object(let obj) = args {
                    if case .int(let v) = obj["limit"] ?? .null { return v }
                    if case .double(let v) = obj["limit"] ?? .null { return clampedToolInt(v) }
                }
                return nil
            }()
            let timeBudget: Double? = {
                if case .object(let obj) = args {
                    if case .int(let v) = obj["timeoutSeconds"] ?? .null { return Double(v) }
                    if case .double(let v) = obj["timeoutSeconds"] ?? .null { return v }
                }
                return nil
            }()

            let cap = max(0, limit ?? Truncate.lsDefaultLimit)
            let listed = try await ops.list(
                path: path,
                limit: min(cap, Int.max - 1) + 1,
                timeBudget: timeBudget,
                cancellation: cancellation
            )
            let all = listed.entries
            let lines = all.map { entry -> String in
                switch entry.kind {
                case .directory: return "\(entry.name)/"
                case .symlink: return "\(entry.name)@"
                case .file: return "\(entry.name)"
                }
            }
            var (text, shown) = cappedListing(lines, limit: cap)
            let entries = all.prefix(shown.count)
            var details: [String: JSONValue] = [
                "entries": .array(entries.map { e in
                    .object([
                        "name": .string(e.name),
                        "kind": .string(kindName(e.kind)),
                        "size": .int(Int(e.size)),
                    ])
                }),
            ]
            if listed.timedOut {
                let secondsText = formatTimeoutSeconds(listed.timeoutSeconds ?? LocalLSOperations.timeBudget(timeBudget))
                if shown.isEmpty {
                    text = "[timed out after \(secondsText)s before listing entries; narrow the path or pass a larger timeoutSeconds]"
                } else {
                    text += "\n\n[timed out after \(secondsText)s: showing \(shown.count) partial entr\(shown.count == 1 ? "y" : "ies"); narrow the path or pass a larger timeoutSeconds]"
                }
                details["timedOut"] = .bool(true)
            }
            return AgentToolResult(
                content: [.text(TextContent(text: text))],
                details: .object(details)
            )
        }
    )
    tool.fileAccessPolicy = fileAccessPolicy
    tool.fileAccessCwd = cwd
    tool.codingToolCapabilities = .ls
    return tool
}

private func kindName(_ kind: LSEntry.Kind) -> String {
    switch kind {
    case .file: return "file"
    case .directory: return "directory"
    case .symlink: return "symlink"
    }
}
