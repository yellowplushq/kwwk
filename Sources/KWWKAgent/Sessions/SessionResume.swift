import Foundation
import KWWKAI

/// How a coding-agent run should pick up a previously-persisted session.
///
/// Backs the `--resume` / `--continue` / `--session <id>` CLI flags. The
/// default `.none` means "start fresh" — behavior is unchanged when no flag
/// is passed.
public enum SessionResume: Sendable, Hashable {
    /// Start a brand-new session.
    case none
    /// Resume the most-recently-active session whose `cwd` matches the run's
    /// working directory. Falls back to a fresh session if none exist.
    /// Backs `--continue`.
    case latestForCwd
    /// Interactively pick any session across all projects. Backs `--resume`.
    /// The agent layer cannot run a TUI, so `resolveResume` degrades this to a
    /// fresh session; the CLI layer resolves the user's pick to `.id(...)`
    /// before calling `resolveResume`.
    case pickInteractive
    /// Resume a specific session by id.
    case id(String)
}

/// Result of resolving a `SessionResume` against a `SessionStore`: the
/// session id to use plus any context to seed the agent with. When nothing
/// matched (`.none`, or `.latestForCwd` with no prior session), `messages` is
/// empty and `persistedCount` is zero so the recorder starts appending from
/// scratch.
public struct ResolvedResume: Sendable {
    public var sessionId: String
    public var messages: [Message]
    /// Visual-recap transcript (`LoadedSession.displayMessages`): the full
    /// on-screen history, truncated by rewinds but not by context compaction.
    public var displayMessages: [Message]
    public var model: String?
    public var thinkingLevel: String?
    /// Number of projected context messages already represented on disk for
    /// this session.
    public var persistedCount: Int
    /// True when an existing session was loaded (vs. a fresh id minted).
    public var resumed: Bool
    /// Number of corrupted JSONL entry lines repaired (salvaged or skipped)
    /// while resuming this session. Zero on clean resumes.
    public var recoveredCorruptLines: Int

    public init(
        sessionId: String,
        messages: [Message] = [],
        displayMessages: [Message]? = nil,
        model: String? = nil,
        thinkingLevel: String? = nil,
        persistedCount: Int = 0,
        resumed: Bool = false,
        recoveredCorruptLines: Int = 0
    ) {
        self.sessionId = sessionId
        self.messages = messages
        self.displayMessages = displayMessages ?? messages
        self.model = model
        self.thinkingLevel = thinkingLevel
        self.persistedCount = persistedCount
        self.resumed = resumed
        self.recoveredCorruptLines = recoveredCorruptLines
    }
}

extension SessionStore {
    /// Resolve a `SessionResume` for `cwd`, loading the stored transcript when
    /// a matching session exists. A fresh `UUID` id is minted for `.none` /
    /// `.pickInteractive` / a `.latestForCwd` with no prior session. An
    /// explicit `.id(...)` whose format is invalid throws
    /// `SessionStoreError.invalidId` rather than silently substituting a random
    /// session — a caller asking for a named session should hear about a typo,
    /// not scatter transcripts across UUID files.
    ///
    /// `scope` is how much of the stored file to replay: a host that never
    /// shows the visual history (a bot) passes `.context`, which skips every
    /// entry before the newest compaction marker; `displayMessages` then
    /// equals `messages`.
    /// Default retry backoff delays (in nanoseconds) when loading an explicit
    /// session encounters a transient filesystem I/O error (e.g. JuiceFS `EIO`).
    static let defaultResumeIORetryDelaysNs: [UInt64] = [
        50_000_000,   // 50 ms
        150_000_000,  // 150 ms
    ]

    public func resolveResume(
        _ resume: SessionResume,
        cwd: String,
        freshId: String = UUID().uuidString,
        scope: LoadScope = .full
    ) async throws -> ResolvedResume {
        try await resolveResume(
            resume,
            cwd: cwd,
            freshId: freshId,
            scope: scope,
            retryDelaysNs: Self.defaultResumeIORetryDelaysNs,
            loader: { id, loadScope in
                try self.loadOrRecover(id: id, scope: loadScope)
            }
        )
    }

    func resolveResume(
        _ resume: SessionResume,
        cwd: String,
        freshId: String = UUID().uuidString,
        scope: LoadScope = .full,
        retryDelaysNs: [UInt64],
        loader: (String, LoadScope) throws -> ResolvedResume
    ) async throws -> ResolvedResume {
        switch resume {
        case .none:
            return ResolvedResume(sessionId: freshId)

        case .pickInteractive:
            // No UI at this layer: degrade to a fresh session. Interactive
            // callers resolve the user's pick to `.id(...)` before getting here.
            return ResolvedResume(sessionId: freshId)

        case .latestForCwd:
            guard let info = latestForCwd(cwd) else {
                return ResolvedResume(sessionId: freshId)
            }
            do {
                return try await loadRetryingTransientIO(retryDelaysNs: retryDelaysNs) {
                    try loader(info.id, scope)
                }
            } catch let storeError as SessionStoreError where Self.isFallbackCorruptionOrMissingError(storeError) {
                return ResolvedResume(sessionId: freshId)
            }

        case .id(let id):
            guard SessionStore.isValidSessionId(id) else {
                throw SessionStoreError.invalidId(id)
            }
            do {
                return try await loadRetryingTransientIO(retryDelaysNs: retryDelaysNs) {
                    try loader(id, scope)
                }
            } catch SessionStoreError.notFound {
                // Unknown id — create a new session under that id so the
                // caller's intent (a stable, named session) is honored.
                return ResolvedResume(sessionId: id)
            } catch let storeError as SessionStoreError where Self.isFallbackCorruptionOrMissingError(storeError) {
                // Corrupt header / unsupported schema / disabled store — do
                // not overwrite the target file; fall back to `freshId`.
                return ResolvedResume(sessionId: freshId)
            }
            // Non-corruption I/O errors (e.g. persistent JuiceFS `EIO` /
            // `ETIMEDOUT` / `EACCES`) propagate instead of silently discarding
            // the user's transcript history into a blank session.
        }
    }

    private static func isFallbackCorruptionOrMissingError(_ error: SessionStoreError) -> Bool {
        switch error {
        case .notFound, .missingHeader, .invalidHeader, .unsupportedVersion, .undecodableEntry, .storageDisabled:
            return true
        case .invalidId, .writeFailed:
            return false
        }
    }

    private func loadRetryingTransientIO(
        retryDelaysNs: [UInt64],
        operation: () throws -> ResolvedResume
    ) async throws -> ResolvedResume {
        var attempt = 0
        while true {
            do {
                return try operation()
            } catch let storeError as SessionStoreError {
                throw storeError
            } catch {
                guard attempt < retryDelaysNs.count else {
                    throw error
                }
                let delay = retryDelaysNs[attempt]
                attempt += 1
                if delay > 0 {
                    try await Task.sleep(nanoseconds: delay)
                }
            }
        }
    }

    private func loadOrRecover(id: String, scope: LoadScope) throws -> ResolvedResume {
        do {
            let loaded = try load(id: id, scope: scope)
            return ResolvedResume(
                sessionId: loaded.header.id,
                messages: loaded.messages,
                displayMessages: loaded.displayMessages,
                model: loaded.model,
                thinkingLevel: loaded.thinkingLevel,
                persistedCount: loaded.persistedContextCount,
                resumed: true
            )
        } catch SessionStoreError.undecodableEntry {
            let recovered = try loadRecoveringCorruptEntries(id: id, scope: scope)
            return ResolvedResume(
                sessionId: recovered.loaded.header.id,
                messages: recovered.loaded.messages,
                displayMessages: recovered.loaded.displayMessages,
                model: recovered.loaded.model,
                thinkingLevel: recovered.loaded.thinkingLevel,
                persistedCount: recovered.loaded.persistedContextCount,
                resumed: true,
                recoveredCorruptLines: recovered.recoveredCorruptLines
            )
        }
    }
}
