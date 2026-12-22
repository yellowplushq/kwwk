import Foundation
import KWWKAI

/// Directory names pruned during recursive tool walks (find, grep). Mirrors
/// pi's fd/ripgrep defaults, which skip VCS metadata and dependency/build
/// trees. `.build` matters especially now that a slashless `find` pattern
/// recurses the whole tree — without it `find "*.swift"` drowns in SwiftPM's
/// vendored checkouts and generated sources.
let ignoredWalkDirectoryNames: Set<String> = [".git", ".hg", ".svn", "node_modules", ".build"]

/// Multi-segment directory suffixes pruned during recursive tool walks unless
/// the user's explicit traversal root is already inside one of them. Prevents
/// JuiceFS walks from descending into thousands of worktrees or session stores.
let ignoredWalkDirectorySuffixes: [String] = [
    ".airbuild/worktree",
    ".engine/session-store",
]

public enum Glob {

    /// Match a path against a glob pattern supporting `*`, `?`, and `**`.
    public static func matches(path: String, pattern: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: patternToRegex(pattern)) else {
            return false
        }
        return matches(path: path, compiled: regex)
    }

    private static func matches(path: String, compiled: NSRegularExpression) -> Bool {
        let ns = path as NSString
        return compiled.firstMatch(in: path, options: [], range: NSRange(location: 0, length: ns.length)) != nil
    }

    /// Translate a glob pattern into an anchored regex string.
    public static func patternToRegex(_ pattern: String) -> String {
        var out = "^"
        var i = pattern.startIndex
        while i < pattern.endIndex {
            let ch = pattern[i]
            if ch == "*" {
                let next = pattern.index(after: i)
                if next < pattern.endIndex && pattern[next] == "*" {
                    // `**` — match any characters including slashes
                    out += ".*"
                    i = pattern.index(after: next)
                    if i < pattern.endIndex && pattern[i] == "/" {
                        i = pattern.index(after: i)
                    }
                    continue
                }
                out += "[^/]*"
            } else if ch == "?" {
                out += "[^/]"
            } else if "[]().+|^$\\{}".contains(ch) {
                // Escape regex metacharacters (including `[` and `]`) so a glob
                // like `file[1].txt` matches those literal brackets instead of
                // being read as a regex character class.
                out += "\\\(ch)"
            } else {
                out.append(ch)
            }
            i = pattern.index(after: i)
        }
        out += "$"
        return out
    }

    /// Canonicalize a directory path with a real filesystem resolve. The
    /// `FileManager` enumerator yields fully-resolved paths (on macOS a
    /// `/var/…` root surfaces as `/private/var/…` because `/var` is a
    /// firmlink that neither `resolvingSymlinksInPath` nor
    /// `standardizedFileURL` traverse — only `realpath` does). Any walk that
    /// slices enumerated paths relative to its root must measure the prefix
    /// against this canonical form. Returns the input unchanged when it
    /// doesn't resolve (nonexistent path) — the enumerator then yields
    /// nothing anyway.
    public static func canonicalDirectoryPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Whether a descendant directory encountered during a recursive walk should
    /// be pruned. Checking only descendants below the traversal root means an
    /// explicit target inside `.git`, `node_modules`, `.airbuild/worktree`, or
    /// `.engine/session-store` is still walked normally.
    public static func shouldPruneDirectory(path: String, name: String) -> Bool {
        if ignoredWalkDirectoryNames.contains(name) {
            return true
        }
        for suffix in ignoredWalkDirectorySuffixes {
            if path == suffix || path.hasSuffix("/" + suffix) {
                return true
            }
        }
        return false
    }

    /// Walk `root` recursively and return absolute file paths matching `pattern`.
    /// The pattern is compiled once, and well-known VCS/dependency/worktree
    /// directories are pruned during the walk.
    ///
    /// Matching mirrors the grep tool's `--glob` semantics (and fd/ripgrep/omp):
    /// a pattern **without** a slash filters on the basename at any depth, so
    /// `*.swift` finds every Swift file in the tree — not just top-level ones.
    /// A pattern **with** a slash matches the path relative to `root`, so
    /// `Sources/*.swift` scopes to that directory and `**/*.swift` recurses
    /// explicitly.
    public static func expand(root: String, pattern: String, limit: Int? = nil) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: patternToRegex(pattern)) else {
            return []
        }
        let matchesRelative = pattern.contains("/")
        let fm = FileManager.default
        // Canonicalize the root before enumerating so the relative-path
        // prefix below strips the right number of leading characters (see
        // `canonicalDirectoryPath`) — otherwise a slash-anchored pattern like
        // `src/*.swift` under a firmlinked root matches nothing.
        let base = canonicalDirectoryPath(root)
        guard let enumerator = fm.enumerator(
            at: URL(fileURLWithPath: base),
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey]
        ) else {
            return []
        }
        var results: [String] = []
        let prefix = base.hasSuffix("/") ? base.count : base.count + 1
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            if values?.isDirectory == true {
                if shouldPruneDirectory(path: url.path, name: url.lastPathComponent) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values?.isRegularFile == true else { continue }
            let candidate: String
            if matchesRelative {
                var relative = url.path
                if relative.count > prefix { relative = String(relative.dropFirst(prefix)) }
                candidate = relative
            } else {
                candidate = url.lastPathComponent
            }
            if matches(path: candidate, compiled: regex) {
                results.append(url.path)
                if let limit, results.count >= limit { break }
            }
        }
        return results
    }

    /// Time- and cancellation-bounded recursive walk off Swift's cooperative
    /// pool. Uses POSIX `opendir`/`readdir` (`GrepScan.listDirectory`) on a
    /// private thread with an independent deadline watchdog so blocking
    /// filesystem syscalls (e.g. JuiceFS under gVisor) return partial matches
    /// when `timeBudget` expires instead of hanging indefinitely.
    static func expandBounded(
        root: String,
        pattern: String,
        limit: Int?,
        timeBudget: TimeInterval,
        cancellation: CancellationHandle?
    ) async -> (files: [String], timedOut: Bool, cancelled: Bool) {
        guard let regex = try? NSRegularExpression(pattern: patternToRegex(pattern)) else {
            return ([], false, false)
        }
        let scan = BoundedFindScan(
            root: root,
            regex: regex,
            matchesRelative: pattern.contains("/"),
            limit: limit,
            timeBudget: timeBudget
        )
        return await scan.run(cancellation: cancellation)
    }
}

private final class BoundedFindScan: @unchecked Sendable {
    private let root: String
    private let regex: NSRegularExpression
    private let matchesRelative: Bool
    private let limit: Int?
    private let timeBudget: TimeInterval

    private let condition = NSCondition()
    private var results: [String] = []
    private var finished = false
    private var timedOut = false
    private var cancelled = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(
        root: String,
        regex: NSRegularExpression,
        matchesRelative: Bool,
        limit: Int?,
        timeBudget: TimeInterval
    ) {
        self.root = root
        self.regex = regex
        self.matchesRelative = matchesRelative
        self.limit = limit
        self.timeBudget = timeBudget
    }

    func run(cancellation: CancellationHandle?) async -> (files: [String], timedOut: Bool, cancelled: Bool) {
        let reg = cancellation?.onCancel { [self] _ in halt(timedOut: false, cancelled: true) }
        defer { reg?.cancel() }

        if cancellation?.isCancelled == true || Task.isCancelled {
            return ([], false, true)
        }

        let walker = Thread { [self] in walk() }
        walker.name = "kwwk.find.walk"
        walker.start()

        let deadline = Date(timeIntervalSinceNow: timeBudget)
        let watchdog = Thread { [self] in watch(until: deadline) }
        watchdog.name = "kwwk.find.deadline"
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

    private func outcome() -> (files: [String], timedOut: Bool, cancelled: Bool) {
        condition.lock()
        defer { condition.unlock() }
        return (results, timedOut, cancelled)
    }

    private func isFinished() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return finished
    }

    private func halt(timedOut: Bool, cancelled: Bool) {
        condition.lock()
        if !finished {
            self.timedOut = timedOut
            self.cancelled = cancelled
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

    private func walk() {
        defer { halt(timedOut: false, cancelled: false) }
        let base = Glob.canonicalDirectoryPath(root)
        let prefix = base.hasSuffix("/") ? base.count : base.count + 1
        var stack: [String] = [base]

        while let dir = stack.popLast() {
            if isFinished() { return }
            guard let entries = GrepScan.listDirectory(dir) else { continue }
            var subdirectories: [String] = []
            let keepGoing = drainingAutoreleasePool { () -> Bool in
                for entry in entries {
                    if isFinished() { return false }
                    let path = dir.hasSuffix("/") ? dir + entry.name : dir + "/" + entry.name
                    switch entry.kind {
                    case .directory:
                        if Glob.shouldPruneDirectory(path: path, name: entry.name) {
                            continue
                        }
                        subdirectories.append(path)
                    case .file:
                        let candidate: String
                        if matchesRelative {
                            candidate = path.count > prefix ? String(path.dropFirst(prefix)) : path
                        } else {
                            candidate = entry.name
                        }
                        let ns = candidate as NSString
                        if regex.firstMatch(in: candidate, options: [], range: NSRange(location: 0, length: ns.length)) != nil {
                            condition.lock()
                            if finished {
                                condition.unlock()
                                return false
                            }
                            results.append(path)
                            let reachedCap = limit.map { results.count >= $0 } ?? false
                            condition.unlock()
                            if reachedCap { return false }
                        }
                    }
                }
                return true
            }
            if !keepGoing { return }
            stack.append(contentsOf: subdirectories.reversed())
        }
    }
}
