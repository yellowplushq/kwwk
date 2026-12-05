import Foundation
import KWWKAI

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

/// Append-only sidecar transcript stored at `<directory>/<sessionId>.kept.jsonl`.
///
/// Kept strictly separate from `SessionStore`'s v1 `<sessionId>.jsonl` so
/// older or native v1 `SessionStore` readers never encounter unknown entry kinds.
public actor KeptTranscript {
    public nonisolated let sessionId: String
    public nonisolated let fileURL: URL

    private var cachedTurns: [KeptTurn]?

    public init(directory: URL, sessionId: String) {
        self.sessionId = sessionId
        self.fileURL = directory.appendingPathComponent("\(sessionId).kept.jsonl")
    }

    public init(fileURL: URL, sessionId: String? = nil) {
        self.fileURL = fileURL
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

    /// Number of recorded turns in this sidecar transcript.
    public func count() throws -> Int {
        try loadTurnsIfNeeded().count
    }

    /// Append a new turn to `<sessionId>.kept.jsonl` and return it with its assigned index.
    @discardableResult
    public func append(
        role: Role,
        text: String,
        toolName: String? = nil,
        runtimeId: RuntimeIdentifier? = nil,
        model: String? = nil,
        timestamp: Int64 = Timestamp.now()
    ) throws -> KeptTurn {
        var turns = try loadTurnsIfNeeded()
        let turn = KeptTurn(
            index: turns.count,
            role: role,
            text: text,
            toolName: toolName,
            runtimeId: runtimeId,
            model: model,
            timestamp: timestamp
        )
        try appendLine(turn)
        turns.append(turn)
        cachedTurns = turns
        return turn
    }

    /// Paginate kept turns forward starting at `offset`.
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
        return try loadTurnsIfNeeded()
    }

    private func loadTurnsIfNeeded() throws -> [KeptTurn] {
        if let cachedTurns { return cachedTurns }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            cachedTurns = []
            return []
        }
        let raw = try String(contentsOf: fileURL, encoding: .utf8)
        let decoder = JSONDecoder()
        var loaded: [KeptTurn] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = String(line).data(using: .utf8),
                  let turn = try? decoder.decode(KeptTurn.self, from: data) else {
                continue
            }
            loaded.append(turn)
        }
        cachedTurns = loaded
        return loaded
    }

    private func appendLine(_ turn: KeptTurn) throws {
        let parent = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        var line = try encoder.encode(turn)
        line.append(UInt8(ascii: "\n"))

        if !FileManager.default.fileExists(atPath: fileURL.path) {
            try line.write(to: fileURL, options: .atomic)
            return
        }
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
    }
}
