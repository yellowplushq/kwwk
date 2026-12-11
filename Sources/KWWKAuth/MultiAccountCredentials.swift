import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Passive Anthropic Rate-Limit Header Parser

/// Extracts normalized subscription windows from Anthropic's unified rate-limit
/// response headers (`anthropic-ratelimit-unified-{5h,7d}-{utilization,reset}`).
/// Used for zero-cost passive usage harvesting on every Messages response.
public enum AnthropicUnifiedRateLimitHeaders {
    public static func windows(from response: HTTPURLResponse) -> [OAuthUsageWindow] {
        var normalized: [String: String] = [:]
        for (rawKey, rawValue) in response.allHeaderFields {
            guard let key = rawKey as? String else { continue }
            normalized[key.lowercased()] = String(describing: rawValue)
        }
        return windows(fromLowercasedHeaders: normalized)
    }

    public static func windows(from headers: [String: String]) -> [OAuthUsageWindow] {
        var normalized: [String: String] = [:]
        normalized.reserveCapacity(headers.count)
        for (key, value) in headers {
            normalized[key.lowercased()] = value
        }
        return windows(fromLowercasedHeaders: normalized)
    }

    private static func windows(fromLowercasedHeaders headers: [String: String]) -> [OAuthUsageWindow] {
        let spans: [(name: String, kind: OAuthUsageWindowKind, seconds: Int)] = [
            ("5h", .fiveHour, 5 * 60 * 60),
            ("7d", .sevenDay, 7 * 24 * 60 * 60),
        ]
        return spans.compactMap { span in
            let prefix = "anthropic-ratelimit-unified-\(span.name)-"
            guard let raw = headers[prefix + "utilization"],
                  let used = Double(raw.trimmingCharacters(in: .whitespaces)),
                  used.isFinite, used >= 0 else {
                return nil
            }
            let reset = headers[prefix + "reset"]
                .flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                .flatMap { $0.isFinite && $0 > 0 ? Int64($0 * 1000) : nil }
            let percent = min(100, (used * 100 * 100).rounded() / 100)
            return OAuthUsageWindow(
                window: span.kind,
                usedPercent: percent,
                resetsAt: reset,
                windowSeconds: span.seconds
            )
        }
    }
}

// MARK: - Multi-Account Credential Model

/// Account availability as reported by the backing credential authority.
public enum ProviderAccountStatus: String, Codable, Sendable, Hashable {
    case active
    case needsRelogin = "needs_relogin"
}

/// Non-secret scheduling metadata for one account within a provider's pool.
public struct ProviderAccountDescriptor: Codable, Sendable, Hashable {
    public static let defaultAccountId = "default"

    public var accountId: String
    public var providerId: String
    public var label: String?
    public var enabled: Bool
    /// Higher priority accounts are preferred; accounts with equal priority
    /// are load-balanced against each other.
    public var priority: Int
    public var status: ProviderAccountStatus
    public var usage: OAuthUsageSnapshot?
    public var cooldownUntil: Date?
    public var cooldownReason: String?

    public init(
        accountId: String,
        providerId: String,
        label: String? = nil,
        enabled: Bool = true,
        priority: Int = 0,
        status: ProviderAccountStatus = .active,
        usage: OAuthUsageSnapshot? = nil,
        cooldownUntil: Date? = nil,
        cooldownReason: String? = nil
    ) {
        self.accountId = accountId
        self.providerId = providerId
        self.label = label
        self.enabled = enabled
        self.priority = priority
        self.status = status
        self.usage = usage
        self.cooldownUntil = cooldownUntil
        self.cooldownReason = cooldownReason
    }
}

/// One persisted extra account stored in `oauth-accounts.json`.
public struct OAuthAccountRecord: Codable, Sendable, Hashable {
    public var accountId: String
    public var label: String?
    public var enabled: Bool
    public var priority: Int
    public var credentials: OAuthCredentials

    public init(
        accountId: String,
        label: String? = nil,
        enabled: Bool = true,
        priority: Int = 0,
        credentials: OAuthCredentials
    ) {
        self.accountId = accountId
        self.label = label
        self.enabled = enabled
        self.priority = priority
        self.credentials = credentials
    }
}

/// Multi-account extension of `OAuthCredentialSource`. Existing single-account
/// sources keep working unchanged; hosts that support pooling (host backends,
/// multi-account `OAuthStore`) conform to this protocol so `OAuthManager` and
/// `SessionRouteCoordinator` can load-balance, pin sessions, and failover.
public protocol MultiAccountCredentialSource: OAuthCredentialSource {
    /// Non-secret descriptors for every account stored under `providerId`.
    func accounts(for providerId: String) async throws -> [ProviderAccountDescriptor]

    /// Current credentials for a specific `accountId` under `providerId`.
    func credentials(for providerId: String, accountId: String) async throws -> OAuthCredentials?

    /// Report that `rejectedAccess` for `(providerId, accountId)` was refused
    /// upstream before its recorded expiry. Return renewed credentials if a
    /// fresher token is now available, nil when nothing newer exists, or throw
    /// when the account requires user re-authentication.
    func credentialsAfterRejection(
        of rejectedAccess: String,
        for providerId: String,
        accountId: String
    ) async throws -> OAuthCredentials?

    /// Inform the authority that `(providerId, accountId)` hit quota or rate
    /// limiting so peer workers/instances can avoid it until `until`.
    func reportRuntimeCooldown(
        providerId: String,
        accountId: String,
        until: Date,
        reason: String
    ) async

    /// Inform the authority of a passively observed usage snapshot (e.g. from
    /// Anthropic rate-limit response headers) to avoid extra usage polling.
    func reportObservedUsage(
        providerId: String,
        accountId: String,
        snapshot: OAuthUsageSnapshot
    ) async
}

extension MultiAccountCredentialSource {
    public func credentialsAfterRejection(
        of rejectedAccess: String,
        for providerId: String,
        accountId: String
    ) async throws -> OAuthCredentials? {
        if accountId == ProviderAccountDescriptor.defaultAccountId {
            return try await credentialsAfterRejection(of: rejectedAccess, for: providerId)
        }
        return nil
    }

    public func reportRuntimeCooldown(
        providerId: String,
        accountId: String,
        until: Date,
        reason: String
    ) async {}

    public func reportObservedUsage(
        providerId: String,
        accountId: String,
        snapshot: OAuthUsageSnapshot
    ) async {}
}

// MARK: - OAuthStore Multi-Account Companion Storage

/// Backward-compatible multi-account storage on `OAuthStore`.
///
/// `~/.kwwk/oauth.json` stays a strict `[String: OAuthCredentials]` dictionary
/// holding the primary account per provider so older `kwwk` builds and third-party
/// readers never break. Additional accounts live in a sibling `0600` file
/// (`oauth-accounts.json` in the same directory) keyed by `providerId`.
extension OAuthStore: MultiAccountCredentialSource {
    /// Companion file path next to `url` (`oauth-accounts.json`).
    public var accountsURL: URL {
        url.deletingLastPathComponent().appendingPathComponent("oauth-accounts.json")
    }

    public func allAccounts(for providerId: String) -> [OAuthAccountRecord] {
        var records: [OAuthAccountRecord] = []
        if let primary = get(providerId) {
            records.append(OAuthAccountRecord(
                accountId: ProviderAccountDescriptor.defaultAccountId,
                label: primaryLabel(for: primary),
                enabled: true,
                priority: 0,
                credentials: primary
            ))
        }
        let extras = loadCompanionAccounts()[providerId] ?? []
        for record in extras where record.accountId != ProviderAccountDescriptor.defaultAccountId {
            records.append(record)
        }
        return records
    }

    public func addAccount(
        _ credentials: OAuthCredentials,
        for providerId: String,
        accountId: String = UUID().uuidString.lowercased(),
        label: String? = nil,
        priority: Int = 0
    ) throws -> OAuthAccountRecord {
        try withCompanionLock {
            // First account for a provider occupies the primary slot in oauth.json
            // so single-account tooling continues to see it.
            if get(providerId) == nil {
                try set(credentials, for: providerId)
                return OAuthAccountRecord(
                    accountId: ProviderAccountDescriptor.defaultAccountId,
                    label: label ?? primaryLabel(for: credentials),
                    enabled: true,
                    priority: priority,
                    credentials: credentials
                )
            }
            let normalizedId = accountId == ProviderAccountDescriptor.defaultAccountId
                ? UUID().uuidString.lowercased()
                : accountId
            var map = loadCompanionAccountsUnlocked()
            var list = map[providerId] ?? []
            let record = OAuthAccountRecord(
                accountId: normalizedId,
                label: label ?? primaryLabel(for: credentials),
                enabled: true,
                priority: priority,
                credentials: credentials
            )
            if let idx = list.firstIndex(where: { $0.accountId == normalizedId }) {
                list[idx] = record
            } else {
                list.append(record)
            }
            map[providerId] = list
            try persistCompanionAccountsUnlocked(map)
            return record
        }
    }

    public func setAccount(
        _ credentials: OAuthCredentials,
        for providerId: String,
        accountId: String,
        label: String? = nil,
        enabled: Bool? = nil,
        priority: Int? = nil
    ) throws {
        try withCompanionLock {
            if accountId == ProviderAccountDescriptor.defaultAccountId {
                try set(credentials, for: providerId)
                return
            }
            var map = loadCompanionAccountsUnlocked()
            var list = map[providerId] ?? []
            if let idx = list.firstIndex(where: { $0.accountId == accountId }) {
                list[idx].credentials = credentials
                if let label { list[idx].label = label }
                if let enabled { list[idx].enabled = enabled }
                if let priority { list[idx].priority = priority }
            } else {
                list.append(OAuthAccountRecord(
                    accountId: accountId,
                    label: label ?? primaryLabel(for: credentials),
                    enabled: enabled ?? true,
                    priority: priority ?? 0,
                    credentials: credentials
                ))
            }
            map[providerId] = list
            try persistCompanionAccountsUnlocked(map)
        }
    }

    public func removeAccount(for providerId: String, accountId: String) throws {
        try withCompanionLock {
            if accountId == ProviderAccountDescriptor.defaultAccountId {
                var map = loadCompanionAccountsUnlocked()
                if var list = map[providerId], !list.isEmpty {
                    // Promote first companion account to primary so oauth.json stays valid.
                    let promoted = list.removeFirst()
                    if list.isEmpty {
                        map.removeValue(forKey: providerId)
                    } else {
                        map[providerId] = list
                    }
                    try set(promoted.credentials, for: providerId)
                    try persistCompanionAccountsUnlocked(map)
                } else {
                    try remove(providerId)
                }
                return
            }
            var map = loadCompanionAccountsUnlocked()
            guard var list = map[providerId] else { return }
            list.removeAll { $0.accountId == accountId }
            if list.isEmpty {
                map.removeValue(forKey: providerId)
            } else {
                map[providerId] = list
            }
            try persistCompanionAccountsUnlocked(map)
        }
    }

    // MARK: MultiAccountCredentialSource conformance

    public func accounts(for providerId: String) async throws -> [ProviderAccountDescriptor] {
        allAccounts(for: providerId).map { record in
            ProviderAccountDescriptor(
                accountId: record.accountId,
                providerId: providerId,
                label: record.label,
                enabled: record.enabled,
                priority: record.priority,
                status: .active
            )
        }
    }

    public func credentials(for providerId: String, accountId: String) async throws -> OAuthCredentials? {
        if accountId == ProviderAccountDescriptor.defaultAccountId {
            return get(providerId)
        }
        return loadCompanionAccounts()[providerId]?.first(where: { $0.accountId == accountId })?.credentials
    }

    private func primaryLabel(for credentials: OAuthCredentials) -> String? {
        if let preferred = OAuthAccountProfiles.genericLocalProfile(from: credentials)?.preferredLabel {
            return preferred
        }
        for key in ["email", "accountName", "accountId"] {
            if case .string(let value)? = credentials.extras[key], !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private var companionLockURL: URL {
        accountsURL.deletingLastPathComponent().appendingPathComponent(".oauth-accounts.lock")
    }

    /// Serializes read–modify–write updates to `oauth-accounts.json` across
    /// concurrent CLI processes (via `flock`) and threads (via `NSLock`).
    private func withCompanionLock<T>(_ body: () throws -> T) throws -> T {
        guard isPersistent else {
            return try OAuthStoreInMemoryCompanions.shared.withTransaction(body)
        }
        let dir = companionLockURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let fd = open(companionLockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            return try body()
        }
        defer {
            flock(fd, LOCK_UN)
            close(fd)
        }
        _ = flock(fd, LOCK_EX)
        return try body()
    }

    private func loadCompanionAccounts() -> [String: [OAuthAccountRecord]] {
        (try? withCompanionLock { loadCompanionAccountsUnlocked() }) ?? [:]
    }

    private func loadCompanionAccountsUnlocked() -> [String: [OAuthAccountRecord]] {
        guard isPersistent else {
            return OAuthStoreInMemoryCompanions.shared.get(id: ObjectIdentifier(self))
        }
        guard FileManager.default.fileExists(atPath: accountsURL.path),
              let data = try? Data(contentsOf: accountsURL),
              let decoded = try? JSONDecoder().decode([String: [OAuthAccountRecord]].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func persistCompanionAccountsUnlocked(_ map: [String: [OAuthAccountRecord]]) throws {
        guard isPersistent else {
            OAuthStoreInMemoryCompanions.shared.set(map, for: ObjectIdentifier(self))
            return
        }
        let dir = accountsURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(map)
        let tmp = dir.appendingPathComponent(".\(accountsURL.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(
            atPath: tmp.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw OAuthError.persistFailed("could not create temp accounts store at \(tmp.path)")
        }
        if rename(tmp.path, accountsURL.path) != 0 {
            let reason = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: tmp)
            throw OAuthError.persistFailed("rename into \(accountsURL.path) failed: \(reason)")
        }
    }
}

/// In-memory companion table for non-persistent `OAuthStore()` test instances.
private final class OAuthStoreInMemoryCompanions: @unchecked Sendable {
    static let shared = OAuthStoreInMemoryCompanions()
    private let lock = NSRecursiveLock()
    private var storage: [ObjectIdentifier: [String: [OAuthAccountRecord]]] = [:]

    func withTransaction<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func get(id: ObjectIdentifier) -> [String: [OAuthAccountRecord]] {
        lock.lock()
        defer { lock.unlock() }
        return storage[id] ?? [:]
    }

    func set(_ value: [String: [OAuthAccountRecord]], for id: ObjectIdentifier) {
        lock.lock()
        defer { lock.unlock() }
        storage[id] = value
    }
}
