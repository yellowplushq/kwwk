import Foundation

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
    private static let manifestFilename = ".kwwk-materialized.json"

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
        let root = destinationRoot ?? cwd
            .appendingPathComponent(".agent", isDirectory: true)
            .appendingPathComponent("skills", isDirectory: true)

        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let manifestURL = root.appendingPathComponent(Self.manifestFilename)
        let previouslyManaged = Self.readManifest(at: manifestURL)

        // Sort deterministically by skill name; keep first entry on duplicate names.
        var seenNames = Set<String>()
        let ordered = skills
            .sorted { $0.name < $1.name }
            .filter { seenNames.insert($0.name).inserted }

        var materialized: [String] = []
        var skippedOverBudget: [String] = []
        var totalBytes = 0

        for skill in ordered {
            let safeName = Self.sanitizeDirectoryName(skill.name)
            guard !safeName.isEmpty else { continue }

            let resolvedSource = skill.sourceDirectory.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: resolvedSource.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }

            let skillSize = Self.directoryFileBytes(at: resolvedSource)
            if totalBytes + skillSize > budgetBytes {
                skippedOverBudget.append(skill.name)
                continue
            }

            let targetDir = root.appendingPathComponent(safeName, isDirectory: true)
            if fm.fileExists(atPath: targetDir.path) {
                try fm.removeItem(at: targetDir)
            }
            try Self.materializeDirectory(from: resolvedSource, to: targetDir)

            totalBytes += skillSize
            materialized.append(safeName)
        }

        // Remove stale directories that were previously materialized by us.
        let currentSet = Set(materialized)
        var removedStale: [String] = []
        for oldName in previouslyManaged.sorted() where !currentSet.contains(oldName) {
            let staleURL = root.appendingPathComponent(oldName, isDirectory: true)
            if fm.fileExists(atPath: staleURL.path) {
                try? fm.removeItem(at: staleURL)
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
    private static func materializeDirectory(from source: URL, to destination: URL) throws {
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
                try materializeDirectory(from: resolvedChild, to: target)
            } else {
                do {
                    try fm.linkItem(at: resolvedChild, to: target)
                } catch {
                    try fm.copyItem(at: resolvedChild, to: target)
                }
            }
        }
    }

    /// Compute total UTF-8 / byte size of all regular files under `directory` (following symlinks).
    public static func directoryFileBytes(at directory: URL) -> Int {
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
                total += directoryFileBytes(at: resolved)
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
        if cleaned == "." || cleaned == ".." { return "" }
        return cleaned
    }

    private static func readManifest(at url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url),
              let names = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return names
    }

    private static func writeManifest(_ names: [String], to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(names)
        try data.write(to: url, options: .atomic)
    }
}
