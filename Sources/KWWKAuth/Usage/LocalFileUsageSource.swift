import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// Unified usage provider abstraction so callers never hammer third-party
/// usage endpoints independently.
///
/// - In hosted backend deployments, usage comes solely from the host's
///   centralized usage cache via `MultiAccountCredentialSource` (no direct calls).
/// - In standalone `kwwk` CLI / multi-terminal usage, `LocalFileUsageSource`
///   coordinates reads across local processes with a shared cache file +
///   non-blocking `flock` and stale-while-revalidate fallback.
public protocol AccountUsageSource: Sendable {
    func usage(
        for providerId: String,
        accountId: String,
        credentials: OAuthCredentials?
    ) async -> OAuthUsageSnapshot?

    func recordObserved(
        _ snapshot: OAuthUsageSnapshot,
        for providerId: String,
        accountId: String
    ) async
}

/// Cross-process shared disk cache + non-blocking `flock` usage reader for
/// standalone `kwwk` CLI processes sharing `~/.kwwk/oauth.json`.
public actor LocalFileUsageSource: AccountUsageSource {
    public struct CachedEntry: Codable, Sendable, Equatable {
        public var snapshot: OAuthUsageSnapshot?
        public var retryAfterMs: Int64?
        public var consecutiveFailures: Int
        public var disabled: Bool
        /// Short cross-process lease (Unix ms) held while one CLI process is
        /// refreshing upstream, so other processes serve stale cache without
        /// holding a blocking `flock` across network awaits.
        public var refreshingUntilMs: Int64?

        public init(
            snapshot: OAuthUsageSnapshot? = nil,
            retryAfterMs: Int64? = nil,
            consecutiveFailures: Int = 0,
            disabled: Bool = false,
            refreshingUntilMs: Int64? = nil
        ) {
            self.snapshot = snapshot
            self.retryAfterMs = retryAfterMs
            self.consecutiveFailures = consecutiveFailures
            self.disabled = disabled
            self.refreshingUntilMs = refreshingUntilMs
        }
    }

    private static let refreshLeaseMs: Int64 = 20_000

    public let cacheURL: URL
    public let client: HTTPClient
    private let readers: [String: any OAuthUsageReader]
    private let now: @Sendable () -> Date
    private var inFlight: [String: Task<OAuthUsageSnapshot?, Never>] = [:]

    public static func defaultCacheURL() -> URL {
        OAuthStore.defaultURL()
            .deletingLastPathComponent()
            .appendingPathComponent("usage-cache.json")
    }

    public init(
        cacheURL: URL = LocalFileUsageSource.defaultCacheURL(),
        readers: [String: any OAuthUsageReader] = OAuthUsage.readers,
        client: HTTPClient = URLSessionHTTPClient(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.cacheURL = cacheURL
        self.readers = readers
        self.client = client
        self.now = now
    }

    public static func ttlSeconds(for providerId: String) -> TimeInterval {
        switch providerId {
        case "anthropic":
            return 150
        default:
            return 60
        }
    }

    public func usage(
        for providerId: String,
        accountId: String,
        credentials: OAuthCredentials?
    ) async -> OAuthUsageSnapshot? {
        let key = "\(providerId):\(accountId)"
        let currentNow = now()
        let nowMs = Int64(currentNow.timeIntervalSince1970 * 1000)
        let cache = readCache()
        let existing = cache[key]

        // Serve fresh cache directly with zero upstream traffic.
        if let snap = existing?.snapshot, snap.ageSeconds(now: currentNow) < Self.ttlSeconds(for: providerId) {
            return snap
        }
        // Respect permanent disable or active backoff by serving stale cache.
        if existing?.disabled == true {
            return existing?.snapshot
        }
        if let retryAfterMs = existing?.retryAfterMs, retryAfterMs > nowMs {
            return existing?.snapshot
        }

        guard let credentials, let reader = readers[providerId] else {
            return existing?.snapshot
        }

        // Coalesce concurrent callers inside this process.
        if let running = inFlight[key] {
            return await running.value
        }

        let task = Task<OAuthUsageSnapshot?, Never> {
            await self.refreshWithCrossProcessLock(
                key: key,
                providerId: providerId,
                credentials: credentials,
                reader: reader,
                fallback: existing?.snapshot
            )
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        return result
    }

    public func recordObserved(
        _ snapshot: OAuthUsageSnapshot,
        for providerId: String,
        accountId: String
    ) async {
        let key = "\(providerId):\(accountId)"
        withFileLock(blocking: true) {
            var cache = readCache()
            let currentNow = now()
            let merged = cache[key]?.snapshot.map { $0.merging(snapshot, now: currentNow) } ?? snapshot
            cache[key] = CachedEntry(
                snapshot: merged,
                retryAfterMs: nil,
                consecutiveFailures: 0,
                disabled: false
            )
            writeCache(cache)
        }
    }

    private func refreshWithCrossProcessLock(
        key: String,
        providerId: String,
        credentials: OAuthCredentials,
        reader: any OAuthUsageReader,
        fallback: OAuthUsageSnapshot?
    ) async -> OAuthUsageSnapshot? {
        // Phase 1: Acquire short synchronous file lock ONLY to check freshness
        // and claim a short cross-process refresh lease. Never hold flock
        // across a network await (prevents actor-reentrancy deadlock with
        // `recordObserved`).
        enum ClaimResult {
            case serve(OAuthUsageSnapshot?)
            case claimed
        }
        let claim: ClaimResult = withFileLock(blocking: true) {
            let currentNow = now()
            let nowMs = Int64(currentNow.timeIntervalSince1970 * 1000)
            var cache = readCache()
            if let fresh = cache[key]?.snapshot, fresh.ageSeconds(now: currentNow) < Self.ttlSeconds(for: providerId) {
                return .serve(fresh)
            }
            if cache[key]?.disabled == true {
                return .serve(cache[key]?.snapshot)
            }
            if let retryAfterMs = cache[key]?.retryAfterMs, retryAfterMs > nowMs {
                return .serve(cache[key]?.snapshot)
            }
            if let leaseUntil = cache[key]?.refreshingUntilMs, leaseUntil > nowMs {
                return .serve(cache[key]?.snapshot ?? fallback)
            }
            var entry = cache[key] ?? CachedEntry(snapshot: fallback)
            entry.refreshingUntilMs = nowMs + Self.refreshLeaseMs
            cache[key] = entry
            writeCache(cache)
            return .claimed
        } ?? .serve(fallback)

        if case .serve(let cached) = claim {
            return cached
        }

        // Phase 2: Perform network fetch with NO file lock held.
        do {
            let windows = try await reader.usage(credentials, using: client)
            let snap = OAuthUsageSnapshot(
                windows: windows,
                fetchedAt: Int64(now().timeIntervalSince1970 * 1000)
            )
            // Phase 3: Re-acquire short synchronous lock, re-read, merge.
            let currentNow = now()
            return withFileLock(blocking: true) {
                var cache = readCache()
                let newest: OAuthUsageSnapshot
                if let existing = cache[key]?.snapshot, existing.fetchedAt > snap.fetchedAt {
                    // A passive observation landed after our fetch started:
                    // keep the newly fetched model-scoped windows (e.g. Fable)
                    // while overlaying the newer passive windows.
                    newest = snap.merging(existing, now: currentNow)
                } else {
                    newest = snap
                }
                cache[key] = CachedEntry(
                    snapshot: newest,
                    retryAfterMs: nil,
                    consecutiveFailures: 0,
                    disabled: false,
                    refreshingUntilMs: nil
                )
                writeCache(cache)
                return newest
            } ?? snap
        } catch let error as OAuthUsageError {
            return withFileLock(blocking: true) {
                var cache = readCache()
                var entry = cache[key] ?? CachedEntry(snapshot: fallback)
                entry.refreshingUntilMs = nil
                let failures = entry.consecutiveFailures + 1
                entry.consecutiveFailures = failures
                switch error {
                case .rateLimited(let seconds):
                    let backoff = max(seconds, min(1800, 120 * (1 << min(4, failures - 1))))
                    entry.retryAfterMs = Int64(now().addingTimeInterval(TimeInterval(backoff)).timeIntervalSince1970 * 1000)
                case .unavailable where error.isPermanentPolicyRejection:
                    entry.disabled = true
                case .unavailable:
                    if failures >= 5 {
                        entry.disabled = true
                    } else {
                        let backoff = min(21_600, 60 * (1 << min(6, failures - 1)))
                        entry.retryAfterMs = Int64(now().addingTimeInterval(TimeInterval(backoff)).timeIntervalSince1970 * 1000)
                    }
                }
                cache[key] = entry
                writeCache(cache)
                return entry.snapshot
            } ?? fallback
        } catch {
            withFileLock(blocking: true) {
                var cache = readCache()
                if var entry = cache[key] {
                    entry.refreshingUntilMs = nil
                    cache[key] = entry
                    writeCache(cache)
                }
            }
            return fallback
        }
    }

    private var lockURL: URL {
        cacheURL.deletingLastPathComponent().appendingPathComponent(".usage-cache.lock")
    }

    private func acquireFileLock(blocking: Bool) -> Int32? {
        let dir = lockURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return nil }
        let flags = blocking ? LOCK_EX : (LOCK_EX | LOCK_NB)
        if flock(fd, flags) != 0 {
            close(fd)
            return nil
        }
        return fd
    }

    private func releaseFileLock(_ fd: Int32) {
        flock(fd, LOCK_UN)
        close(fd)
    }

    @discardableResult
    private func withFileLock<T>(blocking: Bool, _ body: () -> T) -> T? {
        guard let fd = acquireFileLock(blocking: blocking) else { return nil }
        defer { releaseFileLock(fd) }
        return body()
    }

    private func readCache() -> [String: CachedEntry] {
        guard let data = try? Data(contentsOf: cacheURL),
              let decoded = try? JSONDecoder().decode([String: CachedEntry].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func writeCache(_ cache: [String: CachedEntry]) {
        let dir = cacheURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(cache) else { return }
        let tmp = dir.appendingPathComponent(".\(cacheURL.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(
            atPath: tmp.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else { return }
        if rename(tmp.path, cacheURL.path) != 0 {
            try? FileManager.default.removeItem(at: tmp)
        }
    }
}
