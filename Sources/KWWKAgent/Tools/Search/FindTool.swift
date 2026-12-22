import Foundation
import KWWKAI

public struct FindToolOptions: Sendable {
    public var operations: FindOperations
    public init(
        operations: FindOperations = LocalFindOperations()
    ) {
        self.operations = operations
    }
}

public struct LocalFindOperations: FindOperations {
    public init() {}

    public func find(pattern: String, cwd: String, limit: Int?) async throws -> [String] {
        Glob.expand(root: cwd, pattern: pattern, limit: limit)
    }

    public func find(
        pattern: String,
        cwd: String,
        limit: Int?,
        timeBudget: Double?,
        cancellation: CancellationHandle?
    ) async throws -> FindSearchResult {
        try cancellation?.throwIfCancelled()
        let budget = Self.timeBudget(timeBudget)
        let outcome = await Glob.expandBounded(
            root: cwd,
            pattern: pattern,
            limit: limit,
            timeBudget: budget,
            cancellation: cancellation
        )
        if outcome.cancelled {
            try cancellation?.throwIfCancelled()
            throw CancellationError()
        }
        return FindSearchResult(
            files: outcome.files,
            timedOut: outcome.timedOut,
            timeoutSeconds: outcome.timedOut ? budget : nil
        )
    }

    static func timeBudget(_ requested: Double?) -> Double {
        guard let requested, requested.isFinite, requested > 0 else {
            return Truncate.findDefaultTimeBudgetSeconds
        }
        return min(requested, Truncate.findMaxTimeBudgetSeconds)
    }
}

public func createFindTool(
    cwd: String,
    options: FindToolOptions = .init(),
    fileAccessPolicy: FileAccessPolicy = .unrestricted
) -> AgentTool {
    let parameters: JSONValue = [
        "type": "object",
        "properties": [
            "pattern": ["type": "string"],
            "path": ["type": "string"],
            "limit": ["type": "number"],
            "timeoutSeconds": ["type": "number"],
        ],
        "required": ["pattern"],
    ]
    let ops = options.operations
    let defaultBudget = Int(Truncate.findDefaultTimeBudgetSeconds)
    let maxBudget = Int(Truncate.findMaxTimeBudgetSeconds)
    var tool = AgentTool(
        name: "find",
        label: "find",
        description: """
        Find files matching a glob pattern. A pattern without a slash matches the file \
        name at any depth, so `*.swift` finds every Swift file in the tree. Use a slash \
        to scope it: `Sources/*.swift` matches only that directory's top level, and \
        `Sources/**/*.swift` recurses under it. \
        Skips `.git`, `node_modules`, `.build`, `.airbuild/worktree`, and `.engine/session-store` \
        during recursive walks unless `path` targets inside them. \
        Stops after `timeoutSeconds` (default \(defaultBudget), at most \(maxBudget)) and returns partial matches.
        """,
        parameters: parameters,
        execute: { _, args, cancellation, _ in
            try cancellation?.throwIfCancelled()
            guard case .object(let obj) = args,
                  case .string(let pattern) = obj["pattern"] ?? .null else {
                throw CodingToolError.invalidArgument("find: `pattern` is required")
            }
            let rawRoot: String
            if case .string(let p) = obj["path"] ?? .null {
                rawRoot = p.isEmpty ? "." : p
            } else {
                rawRoot = "."
            }
            // Authorize the traversal root before handing it to the recursive
            // operation. This is canonical containment, not an OS sandbox.
            let root = try PathUtils.resolveForAccess(
                rawRoot,
                cwd: cwd,
                policy: fileAccessPolicy,
                intent: .read
            )
            let limit: Int? = {
                if case .int(let v) = obj["limit"] ?? .null { return v }
                if case .double(let v) = obj["limit"] ?? .null { return clampedToolInt(v) }
                return nil
            }()
            let timeBudget: Double? = {
                if case .int(let v) = obj["timeoutSeconds"] ?? .null { return Double(v) }
                if case .double(let v) = obj["timeoutSeconds"] ?? .null { return v }
                return nil
            }()

            let cap = max(0, limit ?? Truncate.findDefaultLimit)
            // One past the cap tells whether more matches exist.
            let search = try await ops.find(
                pattern: pattern,
                cwd: root,
                limit: min(cap, Int.max - 1) + 1,
                timeBudget: timeBudget,
                cancellation: cancellation
            )
            let found = search.files
            if found.isEmpty {
                if search.timedOut {
                    let secondsText = formatTimeoutSeconds(search.timeoutSeconds ?? LocalFindOperations.timeBudget(timeBudget))
                    return AgentToolResult(
                        content: [.text(TextContent(
                            text: "No files matching \(pattern) found before timeout.\n\n[timed out after \(secondsText)s: partial walk stopped early; narrow the path or pattern, or pass a larger timeoutSeconds]"
                        ))],
                        details: .object(["files": .array([]), "timedOut": .bool(true)])
                    )
                }
                return AgentToolResult(
                    content: [.text(TextContent(text: "No files match \(pattern)"))],
                    details: .object(["files": .array([])])
                )
            }
            var (text, matches) = cappedListing(found, limit: cap)
            var details: [String: JSONValue] = ["files": .array(matches.map { .string($0) })]
            if search.timedOut {
                let secondsText = formatTimeoutSeconds(search.timeoutSeconds ?? LocalFindOperations.timeBudget(timeBudget))
                text += "\n\n[timed out after \(secondsText)s: showing \(matches.count) partial match\(matches.count == 1 ? "" : "es"); narrow the path or pattern, or pass a larger timeoutSeconds]"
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
    tool.codingToolCapabilities = .find
    return tool
}

func formatTimeoutSeconds(_ seconds: Double) -> String {
    if seconds.rounded() == seconds {
        return String(Int(seconds))
    }
    return String(format: "%.1f", seconds)
}

/// The first `limit` entries within `Truncate.defaultMaxBytes`, with a notice
/// when any were left out. Shared by `find` and `ls`.
func cappedListing(_ entries: [String], limit: Int) -> (text: String, shown: [String]) {
    var shown: [String] = []
    var bytes = 0
    for entry in entries.prefix(limit) {
        bytes += entry.utf8.count + 1
        if bytes > Truncate.defaultMaxBytes { break }
        shown.append(entry)
    }
    var text = shown.joined(separator: "\n")
    if shown.count < entries.count {
        text += "\n\n[truncated: showing the first \(shown.count) entries; pass a larger limit or narrow the pattern or path]"
    }
    return (text, shown)
}
