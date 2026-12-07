import Foundation
import KWWKAI
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// Bounded retention limits for `<sessionId>.kept.jsonl`.
public struct KeptTranscriptLimits: Sendable, Hashable {
    /// Maximum number of turns retained in `<sessionId>.kept.jsonl`.
    public var maxTurns: Int
    /// Maximum on-disk UTF-8 byte size of `<sessionId>.kept.jsonl`.
    public var maxBytes: Int
    /// Maximum UTF-8 byte length retained for any single turn's `text`.
    public var maxTurnTextBytes: Int

    public init(
        maxTurns: Int = 500,
        maxBytes: Int = 1 * 1024 * 1024,
        maxTurnTextBytes: Int = 32 * 1024
    ) {
        self.maxTurns = max(1, maxTurns)
        self.maxBytes = max(1024, maxBytes)
        self.maxTurnTextBytes = max(128, maxTurnTextBytes)
    }
}

/// One normalized transcript turn persisted in a `<sessionId>.kept.jsonl` sidecar.
public struct KeptTurn: Codable, Sendable, Hashable {
    public var index: Int
    public var role: Role
    public var text: String
    public var toolName: String?
    public var runtimeId: RuntimeIdentifier?
    public var model: String?
    public var timestamp: Int64

    public init(
        index: Int,
        role: Role,
        text: String,
        toolName: String? = nil,
        runtimeId: RuntimeIdentifier? = nil,
        model: String? = nil,
        timestamp: Int64 = Timestamp.now()
    ) {
        self.index = index
        self.role = role
        self.text = text
        self.toolName = toolName
        self.runtimeId = runtimeId
        self.model = model
        self.timestamp = timestamp
    }
}

/// Input entry for batch-appending turns into `KeptTranscript`.
public struct KeptTurnInput: Sendable, Hashable {
    public var role: Role
    public var text: String
    public var toolName: String?
    public var runtimeId: RuntimeIdentifier?
    public var model: String?
    public var timestamp: Int64

    public init(
        role: Role,
        text: String,
        toolName: String? = nil,
        runtimeId: RuntimeIdentifier? = nil,
        model: String? = nil,
        timestamp: Int64 = Timestamp.now()
    ) {
        self.role = role
        self.text = text
        self.toolName = toolName
        self.runtimeId = runtimeId
        self.model = model
        self.timestamp = timestamp
    }
}

/// Bounded sidecar transcript stored at `<directory>/<sessionId>.kept.jsonl`.
///
/// Kept strictly separate from `SessionStore`'s v1 `<sessionId>.jsonl` so
/// older or native v1 `SessionStore` readers never encounter unknown entry kinds.
/// Enforces `KeptTranscriptLimits` (`maxTurns`, `maxBytes`, `maxTurnTextBytes`)
/// by atomically dropping the oldest turns whenever a cap is exceeded.
public actor KeptTranscript {
    public nonisolated let sessionId: String
    public nonisolated let fileURL: URL
    public nonisolated let limits: KeptTranscriptLimits

    private var cachedTurns: [KeptTurn]?
    private var cachedEncodedLines: [Data]?
    private var cachedTotalBytes: Int = 0

    public init(
        directory: URL,
        sessionId: String,
        limits: KeptTranscriptLimits = KeptTranscriptLimits()
    ) {
        self.sessionId = sessionId
        self.fileURL = directory.appendingPathComponent("\(sessionId).kept.jsonl")
        self.limits = limits
    }

    public init(
        fileURL: URL,
        sessionId: String? = nil,
        limits: KeptTranscriptLimits = KeptTranscriptLimits()
    ) {
        self.fileURL = fileURL
        self.limits = limits
        if let sessionId {
            self.sessionId = sessionId
        } else {
            let name = fileURL.lastPathComponent
            if name.hasSuffix(".kept.jsonl") {
                self.sessionId = String(name.dropLast(".kept.jsonl".count))
            } else {
                self.sessionId = fileURL.deletingPathExtension().lastPathComponent
            }
        }
    }

    /// True if `<sessionId>.kept.jsonl` currently exists on disk.
    public nonisolated func existsOnDisk() -> Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    /// Current on-disk byte size of `<sessionId>.kept.jsonl` (0 if absent).
    public nonisolated func fileByteSize() -> Int {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = attrs[.size] as? NSNumber else {
            return 0
        }
        return size.intValue
    }

    /// Number of retained turns in this sidecar transcript.
    public func count() throws -> Int {
        try loadTurnsIfNeeded().count
    }

    /// Logical index of the newest retained turn, or `nil` when empty.
    public func newestIndex() throws -> Int? {
        try loadTurnsIfNeeded().last?.index
    }

    /// Append a new turn to `<sessionId>.kept.jsonl` (enforcing bounded limits)
    /// and return it with its assigned monotonic index.
    @discardableResult
    public func append(
        role: Role,
        text: String,
        toolName: String? = nil,
        runtimeId: RuntimeIdentifier? = nil,
        model: String? = nil,
        timestamp: Int64 = Timestamp.now()
    ) throws -> KeptTurn {
        let added = try appendBatch([
            KeptTurnInput(
                role: role,
                text: text,
                toolName: toolName,
                runtimeId: runtimeId,
                model: model,
                timestamp: timestamp
            ),
        ])
        return added[0]
    }

    /// Append a batch of turns atomically while enforcing `limits` (`maxTurns`,
    /// `maxBytes`, `maxTurnTextBytes`).
    @discardableResult
    public func appendBatch(_ inputs: [KeptTurnInput]) throws -> [KeptTurn] {
        guard !inputs.isEmpty else { return [] }
        var turns = try loadTurnsIfNeeded()
        var lines = cachedEncodedLines ?? []
        var totalBytes = cachedTotalBytes

        var nextIndex = (turns.last?.index ?? -1) + 1
        var appendedTurns: [KeptTurn] = []
        appendedTurns.reserveCapacity(inputs.count)
        var appendedLines: [Data] = []
        appendedLines.reserveCapacity(inputs.count)

        for input in inputs {
            let boundedText = Self.truncateUTF8(input.text, maxBytes: limits.maxTurnTextBytes)
            var turn = KeptTurn(
                index: nextIndex,
                role: input.role,
                text: boundedText,
                toolName: input.toolName,
                runtimeId: input.runtimeId,
                model: input.model,
                timestamp: input.timestamp
            )
            var encoded = try Self.encodeLine(turn)
            if encoded.count > limits.maxBytes {
                // Shrink text so even a single newest turn obeys `maxBytes`.
                let overhead = encoded.count - turn.text.utf8.count
                let budget = max(32, limits.maxBytes - overhead - 32)
                turn.text = Self.truncateUTF8(turn.text, maxBytes: budget)
                encoded = try Self.encodeLine(turn)
            }
            nextIndex += 1
            turns.append(turn)
            lines.append(encoded)
            totalBytes += encoded.count
            appendedTurns.append(turn)
            appendedLines.append(encoded)
        }

        let needsCompaction = turns.count > limits.maxTurns || totalBytes > limits.maxBytes
        if needsCompaction {
            var dropCount = 0
            while turns.count - dropCount > 1 &&
                    (turns.count - dropCount > limits.maxTurns || totalBytes > limits.maxBytes) {
                totalBytes -= lines[dropCount].count
                dropCount += 1
            }
            if dropCount > 0 {
                turns.removeFirst(dropCount)
                lines.removeFirst(dropCount)
            }
            try writeAllAtomically(lines)
        } else if appendedLines.count == 1 && FileManager.default.fileExists(atPath: fileURL.path) {
            try appendSingleLine(appendedLines[0])
        } else {
            try writeAllAtomically(lines)
        }

        cachedTurns = turns
        cachedEncodedLines = lines
        cachedTotalBytes = totalBytes
        return appendedTurns
    }

    /// Read all retained turns in chronological order.
    public func allTurns() throws -> [KeptTurn] {
        try loadTurnsIfNeeded()
    }

    /// Paginate kept turns forward starting at `offset` (0-based into retained turns).
    public func read(offset: Int = 0, limit: Int = 20) throws -> [KeptTurn] {
        let turns = try loadTurnsIfNeeded()
        let safeOffset = max(0, min(offset, turns.count))
        let safeLimit = max(0, limit)
        guard safeLimit > 0, safeOffset < turns.count else { return [] }
        let end = min(turns.count, safeOffset + safeLimit)
        return Array(turns[safeOffset..<end])
    }

    /// Read the newest `limit` kept turns in chronological order.
    public func tail(limit: Int = 20) throws -> [KeptTurn] {
        let turns = try loadTurnsIfNeeded()
        let safeLimit = max(0, limit)
        guard safeLimit > 0 else { return [] }
        return Array(turns.suffix(safeLimit))
    }

    /// Case-insensitive substring/term search across kept turns (newest matches
    /// preserved in chronological order, bounded by `limit`).
    public func search(query: String, limit: Int = 20) throws -> [KeptTurn] {
        let turns = try loadTurnsIfNeeded()
        let terms = query
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !terms.isEmpty else { return Array(turns.suffix(max(0, limit))) }
        let matched = turns.filter { turn in
            let haystack = "\(turn.role.rawValue) \(turn.toolName ?? "") \(turn.text)".lowercased()
            return terms.allSatisfy { haystack.contains($0) }
        }
        return Array(matched.suffix(max(0, limit)))
    }

    /// Reload from disk, discarding the in-memory cache.
    public func reload() throws -> [KeptTurn] {
        cachedTurns = nil
        cachedEncodedLines = nil
        cachedTotalBytes = 0
        return try loadTurnsIfNeeded()
    }

    private func loadTurnsIfNeeded() throws -> [KeptTurn] {
        if let cachedTurns { return cachedTurns }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            cachedTurns = []
            cachedEncodedLines = []
            cachedTotalBytes = 0
            return []
        }
        let raw = try String(contentsOf: fileURL, encoding: .utf8)
        let decoder = JSONDecoder()
        var loaded: [KeptTurn] = []
        var lines: [Data] = []
        var totalBytes = 0
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = String(line).data(using: .utf8),
                  let turn = try? decoder.decode(KeptTurn.self, from: data) else {
                continue
            }
            var withNewline = data
            withNewline.append(UInt8(ascii: "\n"))
            loaded.append(turn)
            lines.append(withNewline)
            totalBytes += withNewline.count
        }
        cachedTurns = loaded
        cachedEncodedLines = lines
        cachedTotalBytes = totalBytes
        return loaded
    }

    private static func encodeLine(_ turn: KeptTurn) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        var line = try encoder.encode(turn)
        line.append(UInt8(ascii: "\n"))
        return line
    }

    private func appendSingleLine(_ line: Data) throws {
        let parent = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
    }

    private func writeAllAtomically(_ lines: [Data]) throws {
        let parent = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        var combined = Data()
        combined.reserveCapacity(lines.reduce(0) { $0 + $1.count })
        for line in lines {
            combined.append(line)
        }

        let tempURL = parent.appendingPathComponent(".\(sessionId).kept.\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(
            atPath: tempURL.path,
            contents: combined,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw RuntimeError.processFailed("Failed to create temp kept transcript at \(tempURL.path)")
        }
        guard rename(tempURL.path, fileURL.path) == 0 else {
            try? FileManager.default.removeItem(at: tempURL)
            throw RuntimeError.processFailed("Failed to atomically persist kept transcript at \(fileURL.path)")
        }
    }

    private static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        let suffix = "… [truncated]"
        let suffixBytes = suffix.utf8.count
        let budget = max(0, maxBytes - suffixBytes)
        guard budget > 0 else { return String(text.prefix(16)) }

        var endIndex = text.startIndex
        var bytes = 0
        for idx in text.indices {
            let next = text.index(after: idx)
            let charBytes = text.utf8.distance(from: idx, to: next)
            if bytes + charBytes > budget {
                break
            }
            bytes += charBytes
            endIndex = next
        }
        return String(text[..<endIndex]) + suffix
    }
}
