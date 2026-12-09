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
///
/// Tracks the sequence of runtime segments (`.native`, `.agy`, `.claudeCode`,
/// `.codex`, etc.) sharing a single canonical `SessionStore` transcript
/// (`<sessionId>.jsonl`).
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

/// Manages cross-engine session continuity backed directly by the canonical
/// `kwwk` `SessionStore` (`<sessionId>.jsonl`) plus a lightweight segment map
/// (`<sessionId>.chain.json`).
///
/// - **Single source of truth**: both `.native` and external runtimes record
///   standard `Message` entries into `<sessionId>.jsonl`. There is no separate
///   `.kept.jsonl` sidecar or `session_history` tool.
/// - **Dormant for pure `.native` sessions**: creates no `.chain.json` until a
///   cross-runtime switch or explicit segment roll occurs.
/// - **Zero handoff into `.native`**: switching into `.native` simply loads
///   the canonical `SessionStore` (`scope: .context`) directly.
/// - **One-shot inline handoff into external CLI/ACP runtimes**: when opening a
///   fresh external session that cannot natively import `Message[]`, projects
///   the canonical `SessionStore` context into a bounded `<context_handoff>`
///   prompt prefix with a pointer to `<sessionId>.jsonl` if truncated.
public actor RuntimeSessionChain {
    public nonisolated let sessionId: String
    public nonisolated let directory: URL
    public nonisolated let chainFileURL: URL
    public nonisolated let sessionStore: SessionStore
    public nonisolated let sessionFileURL: URL

    private var state: RuntimeSessionChainState
    private var loadedFromDisk = false

    public init(
        directory: URL,
        sessionId: String
    ) {
        self.sessionId = sessionId
        self.directory = directory
        self.chainFileURL = directory.appendingPathComponent("\(sessionId).chain.json")
        self.sessionStore = SessionStore(directory: directory)
        self.sessionFileURL = directory.appendingPathComponent("\(sessionId).jsonl")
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

    /// Latest recorded runtime session ID for `runtimeId`, if a prior segment
    /// exists on that runtime (useful for same-engine `resumeSession`).
    public func latestRuntimeSessionId(for runtimeId: RuntimeIdentifier) throws -> String? {
        try currentState().segments.last(where: { $0.runtimeId == runtimeId })?.runtimeSessionId
    }

    /// True once cross-runtime / multi-segment persistence has been activated
    /// (`.chain.json` exists on disk or any segment was rolled).
    /// Returns `false` for untouched pure `.native` sessions without writing to disk.
    public func isActive() throws -> Bool {
        if !loadedFromDisk {
            _ = try load()
        }
        return !state.segments.isEmpty
            || FileManager.default.fileExists(atPath: chainFileURL.path)
    }

    /// Load canonical context messages from `<sessionId>.jsonl` (respecting
    /// native compaction markers via `scope: .context`). Returns `[]` if the
    /// session file does not exist yet.
    public func loadNativeContextMessages() async throws -> [Message] {
        guard SessionStore.isValidSessionId(sessionId),
              FileManager.default.fileExists(atPath: sessionFileURL.path) else {
            return []
        }
        let loaded = try await sessionStore.load(id: sessionId, scope: .context)
        return loaded.messages
    }

    /// Total number of messages currently persisted in the canonical
    /// `<sessionId>.jsonl` (`scope: .context`), or 0 if absent.
    public func contextMessageCount() async throws -> Int {
        try await loadNativeContextMessages().count
    }

    /// True when the canonical `SessionStore` holds at least one message.
    public func hasPriorHistory() async throws -> Bool {
        try await contextMessageCount() > 0
    }

    /// Build a bounded inline `<context_handoff>` prompt prefix for a newly
    /// opened external CLI/ACP session by projecting the canonical
    /// `SessionStore` (`scope: .context`), or `nil` when no prior history exists.
    public func buildExternalHandoffPrompt(
        budget: RuntimeHandoffBudget = .default
    ) async throws -> String? {
        if !loadedFromDisk {
            _ = try load()
        }
        let messages = try await loadNativeContextMessages()
        guard !messages.isEmpty else { return nil }
        let selection = RuntimeContextHandoff.selectEntries(
            from: messages,
            budget: budget,
            archivePath: sessionFileURL.path,
            segments: state.segments
        )
        return RuntimeContextHandoff.renderInlinePrompt(selection: selection)
    }

    /// Append a canonical `Message` directly into `<sessionId>.jsonl`.
    public func recordMessage(
        _ message: Message,
        cwd: String = "",
        model: String? = nil,
        provider: String? = nil
    ) async throws {
        guard SessionStore.isValidSessionId(sessionId) else { return }
        try await sessionStore.append(
            id: sessionId,
            cwd: cwd,
            message: message,
            model: model,
            provider: provider
        )
    }

    /// Append a normalized user/assistant/tool turn directly into the canonical
    /// `SessionStore` (`<sessionId>.jsonl`).
    public func recordTurn(
        role: Role,
        text: String,
        toolName: String? = nil,
        runtimeId: RuntimeIdentifier? = nil,
        model: String? = nil,
        cwd: String = "",
        timestamp: Int64 = Timestamp.now()
    ) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let providerName = runtimeId?.rawValue ?? "external"
        let message: Message
        switch role {
        case .system:
            message = .user(UserMessage(content: [.text(TextContent(text: "[System] \(trimmed)"))], timestamp: timestamp))
        case .user:
            let cleaned = RuntimeContextHandoff.stripNestedHandoffBlock(trimmed)
            guard !cleaned.isEmpty else { return }
            message = .user(UserMessage(content: [.text(TextContent(text: cleaned))], timestamp: timestamp))
        case .assistant:
            message = .assistant(AssistantMessage(
                content: [.text(TextContent(text: trimmed))],
                api: "external-\(providerName)",
                provider: providerName,
                model: model ?? "",
                usage: Usage(),
                stopReason: .stop,
                timestamp: timestamp
            ))
        case .toolResult:
            message = .toolResult(ToolResultMessage(
                toolCallId: UUID().uuidString.lowercased(),
                toolName: toolName ?? "tool",
                content: [.text(TextContent(text: trimmed))],
                isError: false,
                timestamp: timestamp
            ))
        }
        try await recordMessage(message, cwd: cwd, model: model, provider: providerName)
    }

    /// Flush any unpersisted in-memory `.native` messages into the canonical
    /// `SessionStore` (`<sessionId>.jsonl`) before rolling into an external
    /// runtime. Idempotent: skips messages already present on disk.
    @discardableResult
    public func syncNativeMessages(
        _ messages: [Message],
        cwd: String = "",
        runtimeSessionId: String? = nil,
        model: String? = nil,
        provider: String? = nil,
        recordNativeSegmentIfEmpty: Bool = true
    ) async throws -> Int {
        if !loadedFromDisk {
            _ = try load()
        }
        guard SessionStore.isValidSessionId(sessionId) else { return 0 }

        if recordNativeSegmentIfEmpty && state.segments.isEmpty && !messages.isEmpty {
            let inferredModel = model ?? messages.compactMap { msg -> String? in
                if case .assistant(let a) = msg, !a.model.isEmpty { return a.model }
                return nil
            }.last ?? ""
            let now = Timestamp.now()
            state.segments.append(RuntimeSessionSegment(
                runtimeId: .native,
                runtimeSessionId: runtimeSessionId ?? sessionId,
                model: inferredModel,
                messageOffset: 0,
                createdAt: now,
                updatedAt: now
            ))
            state.activeSegmentIndex = 0
            try persist()
        }

        let existingCount = try await contextMessageCount()
        guard messages.count > existingCount else { return 0 }
        let delta = Array(messages[existingCount...])
        try await sessionStore.append(
            id: sessionId,
            cwd: cwd,
            messages: delta,
            model: model,
            provider: provider
        )
        return delta.count
    }

    /// Append a new segment to `.chain.json` anchored at the current canonical
    /// `SessionStore` message count.
    @discardableResult
    public func rollSegment(
        runtimeId: RuntimeIdentifier,
        runtimeSessionId: String,
        model: String
    ) async throws -> RuntimeSessionSegment {
        if !loadedFromDisk {
            _ = try load()
        }
        let offset = try await contextMessageCount()
        let now = Timestamp.now()
        let segment = RuntimeSessionSegment(
            runtimeId: runtimeId,
            runtimeSessionId: runtimeSessionId,
            model: model,
            messageOffset: offset,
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
    ///   `.native` session, keeps `.chain.json` dormant; otherwise updates it.
    /// - Otherwise, ensures any in-memory `.native` messages are synced into
    ///   the canonical `SessionStore` (`<sessionId>.jsonl`), opens a session on
    ///   `targetRuntime` immediately, and appends a new `RuntimeSessionSegment`.
    public func switchRuntimeOrModel(
        to targetRuntime: RuntimeIdentifier,
        model: String,
        currentSession: (any RuntimeSession)?,
        openSession: @Sendable (_ runtime: RuntimeIdentifier, _ model: String, _ messageOffset: Int) async throws -> any RuntimeSession
    ) async throws -> (session: any RuntimeSession, rolledSegment: RuntimeSessionSegment?) {
        if !loadedFromDisk {
            _ = try load()
        }

        if let currentSession, currentSession.runtimeId == targetRuntime {
            try await currentSession.setModel(model)
            // Keep pure `.native` sessions dormant with zero `.chain.json` writes.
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

        // Before switching away from `.native`, ensure any in-memory native
        // messages are persisted to the canonical SessionStore and record the
        // initial `.native` segment.
        if targetRuntime != .native && (currentSession?.runtimeId == .native || state.segments.isEmpty) {
            if let nativeSession = currentSession as? NativeAgentSession {
                let nativeMessages = nativeSession.agent.state.messages
                let nativeModel = nativeSession.agent.state.model.id
                let nativeProvider = nativeSession.agent.state.model.provider
                let nativeId = nativeSession.agent.sessionId ?? sessionId
                if !nativeMessages.isEmpty {
                    _ = try await syncNativeMessages(
                        nativeMessages,
                        cwd: nativeSession.agent.cwd ?? "",
                        runtimeSessionId: nativeId,
                        model: nativeModel,
                        provider: nativeProvider,
                        recordNativeSegmentIfEmpty: true
                    )
                }
            }

            // If a canonical SessionStore already has prior native messages on
            // disk, record segment 0 (`.native`) before rolling into the external runtime.
            if state.segments.isEmpty {
                let existingCount = try await contextMessageCount()
                if existingCount > 0 || currentSession?.runtimeId == .native {
                    let priorId = await currentSession?.runtimeSessionId ?? sessionId
                    let priorModel = await currentSession?.currentModel ?? ""
                    let now = Timestamp.now()
                    state.segments.append(RuntimeSessionSegment(
                        runtimeId: .native,
                        runtimeSessionId: priorId,
                        model: priorModel,
                        messageOffset: 0,
                        createdAt: now,
                        updatedAt: now
                    ))
                    state.activeSegmentIndex = 0
                    try persist()
                }
            }
        }

        let offset = try await contextMessageCount()
        let newSession = try await openSession(targetRuntime, model, offset)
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
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        let tmp = directory.appendingPathComponent(".\(sessionId).chain.json.\(UUID().uuidString.lowercased()).tmp")
        try data.write(to: tmp, options: .atomic)
        if rename(tmp.path, chainFileURL.path) != 0 {
            try? FileManager.default.removeItem(at: tmp)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
