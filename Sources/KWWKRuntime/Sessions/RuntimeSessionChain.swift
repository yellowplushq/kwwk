import Foundation
import KWWKAI
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// Persisted contents of `<sessionId>.chain.json`.
public struct RuntimeSessionChainState: Codable, Sendable, Hashable {
    public var version: Int
    public var sessionId: String
    public var segments: [RuntimeSessionSegment]
    public var activeSegmentIndex: Int?

    public init(
        version: Int = 1,
        sessionId: String,
        segments: [RuntimeSessionSegment] = [],
        activeSegmentIndex: Int? = nil
    ) {
        self.version = version
        self.sessionId = sessionId
        self.segments = segments
        self.activeSegmentIndex = activeSegmentIndex
    }

    public var activeSegment: RuntimeSessionSegment? {
        guard let activeSegmentIndex, segments.indices.contains(activeSegmentIndex) else {
            return segments.last
        }
        return segments[activeSegmentIndex]
    }
}

/// Manages cross-engine session continuity via sidecar files
/// (`<sessionId>.chain.json` + `<sessionId>.kept.jsonl`).
///
/// - Never writes unknown entries into `SessionStore`'s v1 `<sessionId>.jsonl`.
/// - Same-engine model switches update the live session in-place via
///   `RuntimeSession.setModel(_:)`.
/// - Cross-engine switches roll a new `RuntimeSessionSegment` immediately with
///   zero blocking LLM summarization; the new runtime reads prior turns on
///   demand through `SessionHistoryTool` (`session_history`).
public actor RuntimeSessionChain {
    public nonisolated let sessionId: String
    public nonisolated let directory: URL
    public nonisolated let chainFileURL: URL
    public nonisolated let keptTranscript: KeptTranscript

    private var state: RuntimeSessionChainState
    private var loadedFromDisk = false

    public init(directory: URL, sessionId: String) {
        self.sessionId = sessionId
        self.directory = directory
        self.chainFileURL = directory.appendingPathComponent("\(sessionId).chain.json")
        self.keptTranscript = KeptTranscript(directory: directory, sessionId: sessionId)
        self.state = RuntimeSessionChainState(sessionId: sessionId)
    }

    /// Load chain state from `<sessionId>.chain.json` if present on disk.
    @discardableResult
    public func load() throws -> RuntimeSessionChainState {
        if FileManager.default.fileExists(atPath: chainFileURL.path) {
            let data = try Data(contentsOf: chainFileURL)
            let decoded = try JSONDecoder().decode(RuntimeSessionChainState.self, from: data)
            self.state = decoded
        } else {
            self.state = RuntimeSessionChainState(sessionId: sessionId)
        }
        loadedFromDisk = true
        return state
    }

    public func currentState() throws -> RuntimeSessionChainState {
        if !loadedFromDisk {
            _ = try load()
        }
        return state
    }

    public func segments() throws -> [RuntimeSessionSegment] {
        try currentState().segments
    }

    public func activeSegment() throws -> RuntimeSessionSegment? {
        try currentState().activeSegment
    }

    /// Append a turn to the kept sidecar transcript.
    @discardableResult
    public func recordTurn(
        role: Role,
        text: String,
        toolName: String? = nil,
        runtimeId: RuntimeIdentifier? = nil,
        model: String? = nil,
        timestamp: Int64 = Timestamp.now()
    ) async throws -> KeptTurn {
        try await keptTranscript.append(
            role: role,
            text: text,
            toolName: toolName,
            runtimeId: runtimeId,
            model: model,
            timestamp: timestamp
        )
    }

    /// Append a new segment to `.chain.json` anchored at the current kept offset.
    @discardableResult
    public func rollSegment(
        runtimeId: RuntimeIdentifier,
        runtimeSessionId: String,
        model: String
    ) async throws -> RuntimeSessionSegment {
        if !loadedFromDisk {
            _ = try load()
        }
        let keptOffset = try await keptTranscript.count()
        let now = Timestamp.now()
        let segment = RuntimeSessionSegment(
            runtimeId: runtimeId,
            runtimeSessionId: runtimeSessionId,
            model: model,
            keptOffset: keptOffset,
            createdAt: now,
            updatedAt: now
        )
        state.segments.append(segment)
        state.activeSegmentIndex = state.segments.count - 1
        try persist()
        return segment
    }

    /// Update the active segment's model in-place after a same-engine model switch.
    @discardableResult
    public func updateActiveModel(_ model: String) throws -> RuntimeSessionSegment? {
        if !loadedFromDisk {
            _ = try load()
        }
        guard let index = state.activeSegmentIndex ?? (state.segments.isEmpty ? nil : state.segments.count - 1),
              state.segments.indices.contains(index) else {
            return nil
        }
        state.segments[index].model = model
        state.segments[index].updatedAt = Timestamp.now()
        try persist()
        return state.segments[index]
    }

    /// Switch to `(targetRuntime, model)`:
    /// - If `currentSession` already runs on `targetRuntime`, calls
    ///   `currentSession.setModel(model)` in-place and updates `.chain.json`.
    /// - Otherwise, opens a fresh session on `targetRuntime` immediately (zero
    ///   blocking LLM summarization) and appends a new `RuntimeSessionSegment`.
    public func switchRuntimeOrModel(
        to targetRuntime: RuntimeIdentifier,
        model: String,
        currentSession: (any RuntimeSession)?,
        openSession: @Sendable (_ runtime: RuntimeIdentifier, _ model: String, _ keptOffset: Int) async throws -> any RuntimeSession
    ) async throws -> (session: any RuntimeSession, rolledSegment: RuntimeSessionSegment?) {
        if !loadedFromDisk {
            _ = try load()
        }

        if let currentSession, currentSession.runtimeId == targetRuntime {
            try await currentSession.setModel(model)
            if state.segments.isEmpty {
                let runtimeSessionId = await currentSession.runtimeSessionId
                let segment = try await rollSegment(
                    runtimeId: targetRuntime,
                    runtimeSessionId: runtimeSessionId,
                    model: model
                )
                return (currentSession, segment)
            }
            _ = try updateActiveModel(model)
            return (currentSession, nil)
        }

        let keptOffset = try await keptTranscript.count()
        let newSession = try await openSession(targetRuntime, model, keptOffset)
        let runtimeSessionId = await newSession.runtimeSessionId
        let segment = try await rollSegment(
            runtimeId: targetRuntime,
            runtimeSessionId: runtimeSessionId,
            model: model
        )
        return (newSession, segment)
    }

    private func persist() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(state)

        // Atomic write via sibling temp file + POSIX rename(2) (safe on Darwin & Linux).
        let tempURL = directory.appendingPathComponent(".\(sessionId).chain.\(UUID().uuidString).tmp")
        try data.write(to: tempURL)
        guard rename(tempURL.path, chainFileURL.path) == 0 else {
            try? FileManager.default.removeItem(at: tempURL)
            throw RuntimeError.processFailed("Failed to atomically persist session chain at \(chainFileURL.path)")
        }
    }
}
