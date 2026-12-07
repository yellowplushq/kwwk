import Foundation
import KWWKAgent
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
/// - Dormant for pure `.native` sessions: creates neither `.chain.json` nor
///   `.kept.jsonl` until a cross-runtime switch or explicit segment roll occurs.
/// - Never writes unknown entries into `SessionStore`'s v1 `<sessionId>.jsonl`.
/// - Lazily seeds bounded kept turns from native `Agent` messages or
///   `SessionStore`'s canonical `<sessionId>.jsonl` when switching from
///   `.native` to an external runtime.
/// - Same-engine model switches update the live session in-place via
///   `RuntimeSession.setModel(_:)`.
/// - Cross-engine switches roll a new `RuntimeSessionSegment` immediately with
///   zero blocking LLM summarization; the runtime layer automatically loads
///   bounded prior context into the new segment (as restored `[Message]`s on
///   `.native`, or as a one-shot `<context_handoff>` prefix on external CLI/ACP
///   runtimes), with an on-disk archive path fallback when truncated.
public actor RuntimeSessionChain {
    public nonisolated let sessionId: String
    public nonisolated let directory: URL
    public nonisolated let chainFileURL: URL
    public nonisolated let keptTranscript: KeptTranscript

    private var state: RuntimeSessionChainState
    private var loadedFromDisk = false

    public init(
        directory: URL,
        sessionId: String,
        limits: KeptTranscriptLimits = KeptTranscriptLimits()
    ) {
        self.sessionId = sessionId
        self.directory = directory
        self.chainFileURL = directory.appendingPathComponent("\(sessionId).chain.json")
        self.keptTranscript = KeptTranscript(directory: directory, sessionId: sessionId, limits: limits)
        self.state = RuntimeSessionChainState(sessionId: sessionId)
    }

    /// Load chain state from `<sessionId>.chain.json` if present on disk.
    /// Never creates files when absent.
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

    /// True once cross-runtime / multi-segment persistence has been activated
    /// (`.chain.json` or `.kept.jsonl` exists on disk, or any segment was rolled).
    /// Returns `false` for untouched pure `.native` sessions without writing to disk.
    public func isActive() throws -> Bool {
        if !loadedFromDisk {
            _ = try load()
        }
        return !state.segments.isEmpty
            || FileManager.default.fileExists(atPath: chainFileURL.path)
            || keptTranscript.existsOnDisk()
    }

    /// True only when non-empty prior cross-runtime / prior-segment history
    /// actually exists in `.kept.jsonl`. Returns `false` for ordinary pure
    /// `.native` sessions and fresh sessions with zero prior kept turns.
    public func hasPriorCrossRuntimeHistory() async throws -> Bool {
        if !loadedFromDisk {
            _ = try load()
        }
        guard !state.segments.isEmpty, keptTranscript.existsOnDisk() else {
            return false
        }
        return try await keptTranscript.count() > 0
    }

    /// Build a bounded inline `<context_handoff>` prompt prefix for a newly
    /// opened external CLI/ACP session, or `nil` when no prior cross-runtime
    /// history exists.
    public func buildInlineHandoffPrompt(
        budget: RuntimeHandoffBudget = .default,
        afterIndex: Int? = nil
    ) async throws -> String? {
        guard try await hasPriorCrossRuntimeHistory() else { return nil }
        let turns = try await keptTranscript.allTurns()
        let selection = RuntimeContextHandoff.selectTurns(
            from: turns,
            afterIndex: afterIndex,
            maxBytes: budget.externalMaxBytes,
            maxToolOutputBytes: budget.maxToolOutputBytes,
            maxSingleTurnBytes: budget.maxSingleTurnBytes,
            archivePath: keptTranscript.fileURL.path,
            segments: state.segments
        )
        return RuntimeContextHandoff.renderInlinePrompt(selection: selection)
    }

    /// Reconstruct bounded prior cross-runtime history as strictly alternating
    /// `.user`/`.assistant` `Message` objects for loading directly into a
    /// `.native` `Agent` session. Returns `[]` when no prior history exists.
    public func buildNativeHandoffMessages(
        budget: RuntimeHandoffBudget = .default,
        model: Model? = nil,
        afterIndex: Int? = nil
    ) async throws -> [Message] {
        guard try await hasPriorCrossRuntimeHistory() else { return [] }
        let turns = try await keptTranscript.allTurns()
        let selection = RuntimeContextHandoff.selectTurns(
            from: turns,
            afterIndex: afterIndex,
            maxBytes: budget.nativeMaxBytes,
            maxToolOutputBytes: budget.maxToolOutputBytes,
            maxSingleTurnBytes: budget.maxSingleTurnBytes,
            archivePath: keptTranscript.fileURL.path,
            segments: state.segments
        )
        return RuntimeContextHandoff.renderNativeMessages(selection: selection, model: model)
    }

    /// Return the logical kept-turn index where external activity began after
    /// the most recent `.native` segment, so returning to an in-memory `.native`
    /// `Agent` that already holds its pre-switch messages only appends the delta
    /// turns recorded on external runtimes. Returns `nil` when no prior `.native`
    /// segment exists (caller should load all budget-selected turns).
    public func deltaStartIndexForNativeReturn() throws -> Int? {
        if !loadedFromDisk {
            _ = try load()
        }
        guard let lastNativeIdx = state.segments.lastIndex(where: { $0.runtimeId == .native }) else {
            return nil
        }
        let nextIdx = lastNativeIdx + 1
        guard state.segments.indices.contains(nextIdx) else {
            return nil
        }
        return state.segments[nextIdx].keptOffset
    }

    /// Append a turn to the bounded kept sidecar transcript.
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

    /// Lazily seed kept turns from in-memory native `Message`s (e.g. when
    /// switching away from a pure `.native` session that never wrote `.kept.jsonl`).
    @discardableResult
    public func seedFromNativeMessages(
        _ messages: [Message],
        runtimeSessionId: String? = nil,
        model: String? = nil,
        recordNativeSegmentIfEmpty: Bool = true
    ) async throws -> Int {
        if !loadedFromDisk {
            _ = try load()
        }
        let inputs = Self.extractKeptTurnInputs(from: messages, defaultModel: model)
        guard !inputs.isEmpty else { return 0 }

        if recordNativeSegmentIfEmpty && state.segments.isEmpty {
            let inferredModel = model ?? inputs.compactMap(\.model).last ?? ""
            let now = Timestamp.now()
            let nativeSegment = RuntimeSessionSegment(
                runtimeId: .native,
                runtimeSessionId: runtimeSessionId ?? sessionId,
                model: inferredModel,
                keptOffset: 0,
                createdAt: now,
                updatedAt: now
            )
            state.segments.append(nativeSegment)
            state.activeSegmentIndex = 0
            try persist()
        }

        let appended = try await keptTranscript.appendBatch(inputs)
        return appended.count
    }

    /// Lazily seed kept turns from `SessionStore`'s canonical `<sessionId>.jsonl`
    /// (reading `.context` scope so native compaction is respected).
    @discardableResult
    public func seedFromNativeSessionStore(
        sessionId nativeSessionId: String? = nil,
        model: String? = nil,
        recordNativeSegmentIfEmpty: Bool = true
    ) async throws -> Int {
        if !loadedFromDisk {
            _ = try load()
        }
        let store = SessionStore(directory: directory)
        var candidateIds: [String] = []
        if let nativeSessionId, !nativeSessionId.isEmpty, SessionStore.isValidSessionId(nativeSessionId) {
            candidateIds.append(nativeSessionId)
        }
        if SessionStore.isValidSessionId(sessionId), !candidateIds.contains(sessionId) {
            candidateIds.append(sessionId)
        }

        for candidate in candidateIds {
            if let loaded = try? await store.load(id: candidate, scope: .context), !loaded.messages.isEmpty {
                let effectiveModel = model ?? loaded.model ?? loaded.header.model
                return try await seedFromNativeMessages(
                    loaded.messages,
                    runtimeSessionId: loaded.header.id,
                    model: effectiveModel,
                    recordNativeSegmentIfEmpty: recordNativeSegmentIfEmpty
                )
            }
        }
        return 0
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
        let keptOffset = (try await keptTranscript.newestIndex()).map { $0 + 1 } ?? 0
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
    ///   `currentSession.setModel(model)` in-place. For an ordinary untouched
    ///   `.native` session, keeps the chain dormant (zero sidecar writes);
    ///   otherwise updates `.chain.json`.
    /// - Otherwise, when switching from `.native` to an external runtime on a
    ///   dormant chain, lazily seeds bounded kept history from native `Agent`
    ///   messages or `SessionStore`'s `.jsonl`, opens a fresh session on
    ///   `targetRuntime` immediately (zero blocking LLM summarization), and
    ///   appends a new `RuntimeSessionSegment`.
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
            // Keep pure `.native` sessions dormant with zero sidecar files.
            if targetRuntime == .native, try !isActive() {
                return (currentSession, nil)
            }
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

        // Lazily seed kept history from native transcript before switching to
        // an external runtime if no kept history has been recorded yet.
        if targetRuntime != .native && (currentSession?.runtimeId == .native || state.segments.isEmpty) {
            let existingKeptCount = try await keptTranscript.count()
            if existingKeptCount == 0 {
                var seeded = 0
                if let nativeSession = currentSession as? NativeAgentSession {
                    let nativeMessages = nativeSession.agent.state.messages
                    let nativeModel = nativeSession.agent.state.model.id
                    let nativeId = nativeSession.agent.sessionId ?? sessionId
                    if !nativeMessages.isEmpty {
                        seeded = try await seedFromNativeMessages(
                            nativeMessages,
                            runtimeSessionId: nativeId,
                            model: nativeModel,
                            recordNativeSegmentIfEmpty: true
                        )
                    }
                    if seeded == 0 {
                        seeded = try await seedFromNativeSessionStore(
                            sessionId: nativeId,
                            model: nativeModel,
                            recordNativeSegmentIfEmpty: true
                        )
                    }
                } else {
                    let priorId = await currentSession?.runtimeSessionId
                    let priorModel = await currentSession?.currentModel
                    seeded = try await seedFromNativeSessionStore(
                        sessionId: priorId,
                        model: priorModel,
                        recordNativeSegmentIfEmpty: true
                    )
                }

                // If transitioning away from an empty `.native` session, still
                // record the prior `.native` segment so the chain reflects both
                // sides of the switch.
                if seeded == 0, let currentSession, currentSession.runtimeId == .native, state.segments.isEmpty {
                    let priorId = await currentSession.runtimeSessionId
                    let priorModel = await currentSession.currentModel
                    let now = Timestamp.now()
                    state.segments.append(RuntimeSessionSegment(
                        runtimeId: .native,
                        runtimeSessionId: priorId,
                        model: priorModel,
                        keptOffset: 0,
                        createdAt: now,
                        updatedAt: now
                    ))
                    state.activeSegmentIndex = 0
                    try persist()
                }
            }
        }

        let keptOffset = (try await keptTranscript.newestIndex()).map { $0 + 1 } ?? 0
        let newSession = try await openSession(targetRuntime, model, keptOffset)
        let runtimeSessionId = await newSession.runtimeSessionId
        let segment = try await rollSegment(
            runtimeId: targetRuntime,
            runtimeSessionId: runtimeSessionId,
            model: model
        )
        return (newSession, segment)
    }

    private static func extractKeptTurnInputs(
        from messages: [Message],
        defaultModel: String?
    ) -> [KeptTurnInput] {
        var result: [KeptTurnInput] = []
        result.reserveCapacity(messages.count)
        for message in messages {
            switch message {
            case .user(let user):
                let text = user.content.compactMap { block -> String? in
                    if case .text(let content) = block { return content.text }
                    return nil
                }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                result.append(KeptTurnInput(
                    role: .user,
                    text: text,
                    runtimeId: .native,
                    model: defaultModel,
                    timestamp: user.timestamp
                ))

            case .assistant(let assistant):
                let text = assistant.content.compactMap { block -> String? in
                    if case .text(let content) = block { return content.text }
                    return nil
                }
                .joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                result.append(KeptTurnInput(
                    role: .assistant,
                    text: text,
                    runtimeId: .native,
                    model: assistant.model.isEmpty ? defaultModel : assistant.model,
                    timestamp: assistant.timestamp
                ))

            case .toolResult, .system:
                continue
            }
        }
        return result
    }

    private func persist() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(state)

        // Atomic write via sibling temp file + POSIX rename(2) (safe on Darwin & Linux).
        let tempURL = directory.appendingPathComponent(".\(sessionId).chain.\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(
            atPath: tempURL.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw RuntimeError.processFailed("Failed to create temp session chain at \(tempURL.path)")
        }
        guard rename(tempURL.path, chainFileURL.path) == 0 else {
            try? FileManager.default.removeItem(at: tempURL)
            throw RuntimeError.processFailed("Failed to atomically persist session chain at \(chainFileURL.path)")
        }
    }
}
