import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// One enabled skill directory to materialize into `<cwd>/.agent/skills/<name>/`.
public struct AgySkillSource: Sendable, Hashable {
    public var name: String
    /// Directory containing `SKILL.md` (and optional companion assets).
    /// May itself be a symlink pointing outside `cwd`; `AgySkillsMaterializer`
    /// resolves it into real files inside `<cwd>/.agent/skills/<name>/`.
    public var sourceDirectory: URL

    public init(name: String, sourceDirectory: URL) {
        self.name = name
        self.sourceDirectory = sourceDirectory
    }
}

/// Summary of a skill materialization pass.
public struct AgySkillsMaterializeReport: Sendable, Hashable {
    public var destinationRoot: URL
    public var materialized: [String]
    public var skippedOverBudget: [String]
    public var removedStale: [String]
    public var totalBytes: Int

    public init(
        destinationRoot: URL,
        materialized: [String] = [],
        skippedOverBudget: [String] = [],
        removedStale: [String] = [],
        totalBytes: Int = 0
    ) {
        self.destinationRoot = destinationRoot
        self.materialized = materialized
        self.skippedOverBudget = skippedOverBudget
        self.removedStale = removedStale
        self.totalBytes = totalBytes
    }
}

/// Materializes enabled skill directories into `<cwd>/.agent/skills/<name>/`
/// for Antigravity (`agy`).
///
/// Why materialization is required:
/// - `agy` ignores symlinks that resolve outside the workspace `cwd`.
/// - `agy` shares a ~58 KB declaration pool between MCP tools and skills;
///   capping materialized skills at `20_480` UTF-8 bytes (20 KB) prevents
///   skills from silently evicting MCP tool declarations.
///
/// Files are materialized via hardlink (`linkItem`) first, falling back
/// cleanly to recursive copy (`copyItem`) across filesystems or when hardlinks
/// are unavailable. A lightweight `.kwwk-materialized.json` manifest tracks
/// managed directories so stale skills are pruned cleanly without deleting
/// user-authored skills in `.agent/skills/`.
public struct AgySkillsMaterializer: Sendable {
    /// Default total UTF-8 byte budget across all materialized skills (20 KB).
    public static let defaultBudgetBytes = 20_480
    public static let manifestFilename = ".kwwk-materialized.json"

    public var budgetBytes: Int

    public init(budgetBytes: Int = AgySkillsMaterializer.defaultBudgetBytes) {
        self.budgetBytes = max(0, budgetBytes)
    }

    /// Materialize `skills` into `<cwd>/.agent/skills/` (or `destinationRoot`
    /// when overridden) within `budgetBytes`, cleaning up stale managed skills.
    @discardableResult
    public func materialize(
        skills: [AgySkillSource],
        cwd: URL,
        destinationRoot: URL? = nil
    ) throws -> AgySkillsMaterializeReport {
        let fm = FileManager.default
        let root = (destinationRoot ?? cwd
            .appendingPathComponent(".agent", isDirectory: true)
            .appendingPathComponent("skills", isDirectory: true))
            .standardizedFileURL

        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let canonicalRootPrefix = root.resolvingSymlinksInPath().standardizedFileURL.path + "/"

        let manifestURL = root.appendingPathComponent(Self.manifestFilename)
        let previouslyManaged = Self.readManifest(at: manifestURL)

        // Sort deterministically by raw name and deduplicate AFTER sanitizing
        // directory names so two colliding names never overwrite each other.
        var seenSafeNames = Set<String>()
        var prepared: [(safeName: String, rawName: String, source: URL)] = []
        for skill in skills.sorted(by: { $0.name < $1.name }) {
            let safeName = Self.sanitizeDirectoryName(skill.name)
            guard !safeName.isEmpty, seenSafeNames.insert(safeName).inserted else { continue }
            prepared.append((safeName: safeName, rawName: skill.name, source: skill.sourceDirectory))
        }

        var materialized: [String] = []
        var skippedOverBudget: [String] = []
        var totalBytes = 0

        for item in prepared {
            let resolvedSource = item.source.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: resolvedSource.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }

            let skillSize = Self.skillDeclarationBytes(at: resolvedSource)
            if totalBytes + skillSize > budgetBytes {
                skippedOverBudget.append(item.rawName)
                continue
            }

            let targetDir = root.appendingPathComponent(item.safeName, isDirectory: true).standardizedFileURL
            guard Self.isSafeDirectChild(targetDir, ofRootPrefix: canonicalRootPrefix, name: item.safeName) else {
                continue
            }
            // Remove existing entry recursively without relying on FileManager.removeItem's
            // fts leaf optimization, which fails with EISDIR on Linux FUSE filesystems
            // (e.g. JuiceFS) where subdirectories report st_nlink == 2.
            try Self.removeEntryRecursively(at: targetDir)
            var visited: Set<String> = []
            try Self.materializeDirectory(from: resolvedSource, to: targetDir, visited: &visited)

            totalBytes += skillSize
            materialized.append(item.safeName)
        }

        // Remove stale directories that were previously materialized by us,
        // validating every manifest entry against path traversal first.
        let currentSet = Set(materialized)
        var removedStale: [String] = []
        for oldName in previouslyManaged.sorted() where !currentSet.contains(oldName) {
            guard Self.isValidManagedEntryName(oldName) else { continue }
            let staleURL = root.appendingPathComponent(oldName, isDirectory: true).standardizedFileURL
            guard staleURL.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/"),
                  Self.isSafeDirectChild(staleURL, ofRootPrefix: canonicalRootPrefix, name: oldName) else {
                continue
            }
            if (try? fm.attributesOfItem(atPath: staleURL.path)) != nil {
                try? Self.removeEntryRecursively(at: staleURL)
                removedStale.append(oldName)
            }
        }

        try Self.writeManifest(materialized, to: manifestURL)

        return AgySkillsMaterializeReport(
            destinationRoot: root,
            materialized: materialized,
            skippedOverBudget: skippedOverBudget,
            removedStale: removedStale,
            totalBytes: totalBytes
        )
    }

    /// Discover skill directories containing `SKILL.md` under `searchDirectories`.
    public static func discoverSkillSources(in searchDirectories: [String]) -> [AgySkillSource] {
        let fm = FileManager.default
        var sources: [AgySkillSource] = []
        for rawDir in searchDirectories {
            let dirURL = URL(fileURLWithPath: rawDir).resolvingSymlinksInPath()
            guard let entries = try? fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for entry in entries {
                let resolved = entry.resolvingSymlinksInPath()
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue else {
                    continue
                }
                let skillDoc = resolved.appendingPathComponent("SKILL.md")
                if fm.fileExists(atPath: skillDoc.path) {
                    sources.append(AgySkillSource(name: entry.lastPathComponent, sourceDirectory: entry))
                }
            }
        }
        return sources
    }

    /// Recursively materialize a directory tree using hardlinks for regular files
    /// and falling back to file copy when hardlinking fails (e.g. EXDEV).
    /// Tracks canonical visited directory paths to avoid infinite recursion on symlink cycles.
    private static func materializeDirectory(
        from source: URL,
        to destination: URL,
        visited: inout Set<String>
    ) throws {
        let canonical = source.resolvingSymlinksInPath().standardizedFileURL.path
        guard visited.insert(canonical).inserted else { return }

        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let children = try fm.contentsOfDirectory(
            at: source,
            includingPropertiesForKeys: nil,
            options: []
        )
        for child in children {
            let name = child.lastPathComponent
            let resolvedChild = child.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: resolvedChild.path, isDirectory: &isDir) else { continue }
            let target = destination.appendingPathComponent(name)
            if isDir.boolValue {
                try materializeDirectory(from: resolvedChild, to: target, visited: &visited)
            } else {
                do {
                    try fm.linkItem(at: resolvedChild, to: target)
                } catch {
                    try fm.copyItem(at: resolvedChild, to: target)
                }
            }
        }
    }

    /// Compute the UTF-8 byte footprint of the skill's `SKILL.md` declaration
    /// loaded into `agy`'s prompt declaration pool. Companion assets, scripts,
    /// and reference files are read on demand rather than injected into the
    /// declaration pool, so counting the entire directory tree against the
    /// 20 KB declaration budget would wrongly evict skills that ship helper
    /// assets. Falls back to `directoryFileBytes(at:)` only when no regular
    /// `SKILL.md` file exists.
    public static func skillDeclarationBytes(at directory: URL) -> Int {
        let fm = FileManager.default
        let skillDoc = directory.appendingPathComponent("SKILL.md").resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: skillDoc.path, isDirectory: &isDir),
           !isDir.boolValue,
           let attrs = try? fm.attributesOfItem(atPath: skillDoc.path),
           let size = attrs[.size] as? NSNumber {
            return size.intValue
        }
        return directoryFileBytes(at: directory)
    }

    /// Compute total UTF-8 / byte size of all regular files under `directory`
    /// (following symlinks while guarding against symlink cycles).
    public static func directoryFileBytes(at directory: URL) -> Int {
        var visited: Set<String> = []
        return directoryFileBytes(at: directory, visited: &visited)
    }

    private static func directoryFileBytes(at directory: URL, visited: inout Set<String>) -> Int {
        let canonical = directory.resolvingSymlinksInPath().standardizedFileURL.path
        guard visited.insert(canonical).inserted else { return 0 }

        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return 0
        }
        var total = 0
        for child in children {
            let resolved = child.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                total += directoryFileBytes(at: resolved, visited: &visited)
            } else if let attrs = try? fm.attributesOfItem(atPath: resolved.path),
                      let size = attrs[.size] as? NSNumber {
                total += size.intValue
            }
        }
        return total
    }

    private static func sanitizeDirectoryName(_ raw: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
        if !isValidManagedEntryName(cleaned) { return "" }
        return cleaned
    }

    private static func isValidManagedEntryName(_ name: String) -> Bool {
        guard !name.isEmpty,
              name != ".",
              name != "..",
              name != Self.manifestFilename,
              !name.contains("/"),
              !name.contains("\\"),
              !name.contains("\0") else {
            return false
        }
        return true
    }

    private static func isSafeDirectChild(_ url: URL, ofRootPrefix canonicalRootPrefix: String, name: String) -> Bool {
        guard isValidManagedEntryName(name) else { return false }
        let parentCanonical = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard parentCanonical == canonicalRootPrefix else { return false }
        return (parentCanonical + url.lastPathComponent).hasPrefix(canonicalRootPrefix)
    }

    private static func readManifest(at url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url),
              let names = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return names.filter(isValidManagedEntryName)
    }

    /// Recursively remove a file, symlink, or directory tree without relying on
    /// `FileManager.removeItem` / `fts` leaf-directory `st_nlink == 2` assumptions.
    /// Safe on Linux FUSE filesystems (such as JuiceFS) where directories containing
    /// subdirectories report `st_nlink == 2`, and never follows symlinks into targets.
    package static func removeEntryRecursively(at url: URL) throws {
        let path = url.path
        var st = stat()
        if lstat(path, &st) != 0 {
            let err = errno
            if err == ENOENT { return }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [
                NSFilePathErrorKey: path,
            ])
        }
        if (st.st_mode & S_IFMT) == S_IFDIR {
            let children = try FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: []
            )
            for child in children {
                try removeEntryRecursively(at: child)
            }
            if rmdir(path) != 0 {
                let err = errno
                if err != ENOENT {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [
                        NSFilePathErrorKey: path,
                    ])
                }
            }
        } else {
            if unlink(path) != 0 {
                let err = errno
                if err != ENOENT {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [
                        NSFilePathErrorKey: path,
                    ])
                }
            }
        }
    }

    private static func writeManifest(_ names: [String], to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(names)
        try data.write(to: url, options: .atomic)
    }
}
