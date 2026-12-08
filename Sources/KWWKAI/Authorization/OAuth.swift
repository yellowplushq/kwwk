import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Manager

/// What `OAuthManager.authorization(for:)` resolved: the api-key to send, the
/// stored access token it came from (the two differ only where a provider's
/// `apiKey(from:)` derives the key from the token; every built-in provider
/// sends the access token itself), the selected account id, any per-account
/// wire headers (such as Codex's `chatgpt-account-id`), and the hook that
/// reports it refused.
public struct OAuthAuthorization: Sendable {
    public let apiKey: String
    public let access: String
    public let accountId: String
    public let headers: [String: String]
    public let onRejected: CredentialRejection

    public init(
        apiKey: String,
        access: String,
        accountId: String = ProviderAccountDescriptor.defaultAccountId,
        headers: [String: String] = [:],
        onRejected: CredentialRejection
    ) {
        self.apiKey = apiKey
        self.access = access
        self.accountId = accountId
        self.headers = headers
        self.onRejected = onRejected
    }
}

/// Refresh-on-demand front end. Wrap a credential source with a set of
/// `OAuthProvider`s. Call `apiKey(for:)` (or the `resolver()` closure) to
/// fetch a fresh api-key — `OAuthManager` checks `.isExpired`, refreshes
/// entries that carry a refresh token, and persists new credentials to the
/// store when the source is one.
///
/// When backed by a `MultiAccountCredentialSource`, `OAuthManager` delegates
/// account selection, prompt-cache-aware session stickiness, and failure
/// cooldowns to `routeCoordinator`.
///
/// There is deliberately no refresh-policy switch: the credentials decide.
/// An entry whose `refresh` is empty is unrefreshable, so expiry is an error
/// (`OAuthError.expired`) — which is exactly how an external authority keeps
/// refresh to itself: serve access tokens with `refresh: ""`.
public actor OAuthManager {
    private struct AccountKey: Hashable {
        let providerId: String
        let accountId: String
    }

    /// The writable store when the source is one — the store-backed init sets
    /// it, and refreshed credentials persist there. A plain `init(source:)`
    /// has nowhere durable to write; see `refreshedOverlay`.
    public let store: OAuthStore?
    /// Where credentials are read from. Same object as `store` for the
    /// store-backed init.
    public let source: any OAuthCredentialSource
    public let client: HTTPClient
    /// Shared sticky-routing and load-balancing coordinator for multi-account
    /// pools. Host applications inject one process-wide instance
    /// so all workers share session spread and cooldown state.
    public let routeCoordinator: SessionRouteCoordinator
    /// Optional local usage fetcher (e.g. `LocalFileUsageSource` for CLI).
    /// Nil by default for external sources so host workers never call
    /// third-party usage APIs independently and rely solely on the host's
    /// centralized usage cache.
    public let usageSource: (any AccountUsageSource)?
    private var providers: [String: OAuthProvider]
    /// In-flight refresh per `(providerId, accountId)`. Concurrent callers for
    /// the same account await the same task instead of racing on a rotated
    /// refresh token; different accounts refresh independently.
    private var inFlightRefresh: [AccountKey: Task<OAuthCredentials, Error>] = [:]
    /// Rotations with nowhere durable to go. Keyed per `(providerId, accountId)`
    /// so each account tracks its own rotation cleanly.
    private var refreshedOverlay: [AccountKey: (base: OAuthCredentials, result: OAuthCredentials)] = [:]

    public init(
        store: OAuthStore = OAuthStore(),
        providers: [OAuthProvider] = OAuthManager.defaultProviders(),
        client: HTTPClient = URLSessionHTTPClient(),
        routeCoordinator: SessionRouteCoordinator = SessionRouteCoordinator(),
        usageSource: (any AccountUsageSource)? = nil
    ) {
        self.store = store
        self.source = store
        self.providers = Dictionary(providers.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        self.client = client
        self.routeCoordinator = routeCoordinator
        self.usageSource = usageSource
    }

    /// Manager over an external credential source. Behavior follows the data
    /// the source serves: refresh-less entries are consumed as-is and expiry
    /// is the source's fault; refresh-bearing entries refresh normally, with
    /// the rotation held in this actor's memory (the source stays the
    /// authority — a changed entry from it drops the held rotation).
    public init(
        source: any OAuthCredentialSource,
        providers: [OAuthProvider] = OAuthManager.defaultProviders(),
        client: HTTPClient = URLSessionHTTPClient(),
        routeCoordinator: SessionRouteCoordinator = SessionRouteCoordinator(),
        usageSource: (any AccountUsageSource)? = nil
    ) {
        self.store = nil
        self.source = source
        self.providers = Dictionary(providers.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        self.client = client
        self.routeCoordinator = routeCoordinator
        self.usageSource = usageSource
    }

    /// Every provider `OAuthSubscriptions` can renew, and Devin's, which
    /// renews nothing: it is here so `apiKey(for:)` knows the id.
    public static func defaultProviders() -> [OAuthProvider] {
        var result = OAuthSubscriptions.refreshers()
        if !result.contains(where: { $0.id == "devin" }) {
            result.append(DevinOAuthProvider())
        }
        return result
    }

    public func register(_ provider: OAuthProvider) {
        providers[provider.id] = provider
    }

    /// Ids the backing source holds credentials for, and the credentials
    /// themselves. Registration code reads through these so it works the same
    /// over a file store and over an external authority.
    public func providerIds() async -> [String] {
        await source.providerIds()
    }

    public func credentials(for providerId: String) async throws -> OAuthCredentials? {
        try await credentials(for: providerId, accountId: ProviderAccountDescriptor.defaultAccountId)
    }

    public func credentials(
        for providerId: String,
        accountId: String
    ) async throws -> OAuthCredentials? {
        let served: OAuthCredentials?
        do {
            if let multi = source as? any MultiAccountCredentialSource {
                served = try await multi.credentials(for: providerId, accountId: accountId)
            } else {
                served = try await source.credentials(for: providerId)
            }
        } catch let error as OAuthCredentialSourceError {
            throw error
        } catch {
            // The source's refusal cannot be retried away (see
            // `OAuthCredentialSourceError`). Wrapped here so every read
            // path — apiKey, priming, registration — reports it uniformly.
            throw OAuthCredentialSourceError(providerId: providerId, underlying: error)
        }
        // A held rotation stands in for exactly the entry it rotated; any
        // other answer from the source supersedes it (see `reconciled`).
        return reconciled(served, for: AccountKey(providerId: providerId, accountId: accountId))
    }

    /// Get a valid api-key for `providerId`, refreshing if the stored token
    /// is expired and refreshable. Throws `OAuthError.missing` if no
    /// credentials are stored, and `OAuthError.expired` for a stale entry
    /// with no refresh token — that entry's authority failed to serve a
    /// fresh one.
    public func apiKey(for providerId: String) async throws -> String {
        try await authorization(for: providerId).apiKey
    }

    /// `apiKey(for:)` together with the access token it was derived from and
    /// a `CredentialRejection` that reports that token refused. Resolvers
    /// hand the rejection to the agent loop on `ResolvedProviderAuth`.
    public func authorization(for providerId: String) async throws -> OAuthAuthorization {
        try await authorizeWithBaseURL(
            for: providerId,
            accountId: ProviderAccountDescriptor.defaultAccountId
        ).authorization
    }

    public func authorization(
        for providerId: String,
        accountId: String
    ) async throws -> OAuthAuthorization {
        try await authorizeWithBaseURL(for: providerId, accountId: accountId).authorization
    }

    private func authorizeWithBaseURL(
        for providerId: String,
        accountId: String
    ) async throws -> (authorization: OAuthAuthorization, baseURL: String?) {
        guard let provider = providers[providerId] else {
            throw OAuthError.unknownProvider(providerId)
        }
        guard var credentials = try await credentials(for: providerId, accountId: accountId) else {
            throw OAuthError.missing(providerId: providerId)
        }
        if credentials.isExpired {
            guard !credentials.refresh.isEmpty else {
                throw OAuthError.expired(providerId: providerId)
            }
            credentials = try await refresh(
                AccountKey(providerId: providerId, accountId: accountId),
                provider: provider,
                stale: credentials
            )
        }
        let apiKey = try await provider.apiKey(from: credentials, using: client)
        let access = credentials.access
        let perAccountHeaders = Self.perAccountWireHeaders(providerId: providerId, credentials: credentials)
        let authorization = OAuthAuthorization(
            apiKey: apiKey,
            access: access,
            accountId: accountId,
            headers: perAccountHeaders,
            onRejected: CredentialRejection(providerId: providerId) { [self] in
                try await self.reportRejected(access, for: providerId, accountId: accountId)
            }
        )
        let baseURL = provider.baseURL(from: credentials).flatMap { $0.isEmpty ? nil : $0 }
        return (authorization, baseURL)
    }

    /// The provider refused `access` for `providerId` at request time, before
    /// its recorded expiry. True when a different access token is now in
    /// effect, so one more attempt is worth making; false when there is
    /// nothing newer. Throws `OAuthCredentialSourceError` when the login
    /// cannot be renewed, so the agent loop ends the run (or fails over to
    /// another account in the pool).
    public func reportRejected(_ access: String, for providerId: String) async throws -> Bool {
        try await reportRejected(access, for: providerId, accountId: ProviderAccountDescriptor.defaultAccountId)
    }

    public func reportRejected(
        _ access: String,
        for providerId: String,
        accountId: String
    ) async throws -> Bool {
        let key = AccountKey(providerId: providerId, accountId: accountId)
        let renewed: OAuthCredentials?
        do {
            if let multi = source as? any MultiAccountCredentialSource {
                renewed = try await multi.credentialsAfterRejection(
                    of: access,
                    for: providerId,
                    accountId: accountId
                )
            } else {
                renewed = try await source.credentialsAfterRejection(of: access, for: providerId)
            }
        } catch let error as OAuthCredentialSourceError {
            throw error
        } catch {
            throw OAuthCredentialSourceError(providerId: providerId, underlying: error)
        }
        if let renewed {
            guard renewed.access != access else { return false }
            // A rotation held for an older answer must not shadow the renewal.
            refreshedOverlay[key] = nil
            return true
        }
        guard let provider = providers[providerId] else { return false }
        // Another process may have rotated the login since this one loaded
        // it; refreshing with the refresh token it consumed would kill it.
        if accountId == ProviderAccountDescriptor.defaultAccountId {
            try? await store?.reloadEntry(providerId)
        }
        guard let current = try await credentials(for: providerId, accountId: accountId) else { return false }
        if current.access != access { return true }
        // Refresh-less entries belong to an authority that keeps refresh to
        // itself; there is nothing to renew here.
        guard !current.refresh.isEmpty else { return false }
        let refreshed: OAuthCredentials
        do {
            refreshed = try await refresh(key, provider: provider, stale: current, rejected: access)
        } catch {
            // The refused token cannot be renewed: the login is the user's to
            // fix, not a transient failure to retry.
            throw OAuthCredentialSourceError(providerId: providerId, underlying: error)
        }
        return refreshed.access != access
    }

    private func refresh(
        _ key: AccountKey,
        provider: OAuthProvider,
        stale: OAuthCredentials,
        rejected: String? = nil
    ) async throws -> OAuthCredentials {
        if let existing = inFlightRefresh[key] {
            return try await existing.value
        }
        let task = Task<OAuthCredentials, Error> {
            try await self.performRefresh(key, provider: provider, stale: stale, rejected: rejected)
        }
        inFlightRefresh[key] = task
        defer { inFlightRefresh[key] = nil }
        return try await task.value
    }

    private func performRefresh(
        _ key: AccountKey,
        provider: OAuthProvider,
        stale: OAuthCredentials,
        rejected: String?
    ) async throws -> OAuthCredentials {
        let served: OAuthCredentials?
        if let multi = source as? any MultiAccountCredentialSource {
            served = try await multi.credentials(for: key.providerId, accountId: key.accountId)
        } else {
            served = try await source.credentials(for: key.providerId)
        }
        let current = reconciled(served, for: key) ?? stale
        if let rejected {
            if current.access != rejected { return current }
        } else if !current.isExpired { return current }
        let refreshed = try await provider.refresh(current, using: client)
        if let store {
            try await store.setAccount(refreshed, for: key.providerId, accountId: key.accountId)
        } else {
            holdRotation(refreshed, from: served ?? stale, for: key)
        }
        return refreshed
    }

    private func reconciled(
        _ served: OAuthCredentials?,
        for key: AccountKey
    ) -> OAuthCredentials? {
        guard let served else {
            refreshedOverlay[key] = nil
            return nil
        }
        if let overlay = refreshedOverlay[key] {
            if overlay.base == served { return overlay.result }
            refreshedOverlay[key] = nil
        }
        return served
    }

    private func holdRotation(
        _ refreshed: OAuthCredentials,
        from base: OAuthCredentials,
        for key: AccountKey
    ) {
        refreshedOverlay[key] = (base: base, result: refreshed)
    }

    // MARK: - Resolvers

    /// Build an auth resolver closure. The resolver receives the active model
    /// and session id; we map common provider ids to our OAuth ids and return
    /// a bearer token, routing through `routeCoordinator` when multiple
    /// accounts exist.
    public nonisolated func resolver() -> @Sendable (Model, String?) async throws -> ResolvedProviderAuth? {
        let manager = self
        return { model, sessionId in
            let oauthId = Self.oauthId(forProvider: model.provider)
            return try await manager.resolve(
                providerId: oauthId,
                model: model,
                sessionId: sessionId,
                scheme: .bearer,
                fallbackBaseURL: nil,
                isStaticAPIKey: false
            )
        }
    }

    /// Build an auth resolver closure pinned to a specific store `providerId`,
    /// auth `scheme`, and optional fallback `baseURL` (used when the provider's
    /// `OAuthProvider.baseURL(from:)` returns nil).
    public nonisolated func resolver(
        for providerId: String,
        scheme: AuthScheme = .bearer,
        baseURL fallbackBaseURL: String? = nil
    ) -> @Sendable (Model, String?) async throws -> ResolvedProviderAuth? {
        let manager = self
        return { model, sessionId in
            try await manager.resolve(
                providerId: providerId,
                model: model,
                sessionId: sessionId,
                scheme: scheme,
                fallbackBaseURL: fallbackBaseURL,
                isStaticAPIKey: false
            )
        }
    }

    /// Build a dynamic auth resolver for static API-key stores (such as
    /// `anthropic-api-key`, `openai-api-key`, `zai`, `openrouter`), allowing
    /// multi-key pooling, session stickiness, and automatic failover without
    /// requiring an `OAuthProvider` refresher.
    public nonisolated func apiKeyResolver(
        for providerId: String,
        scheme: AuthScheme = .bearer,
        baseURL fallbackBaseURL: String? = nil
    ) -> @Sendable (Model, String?) async throws -> ResolvedProviderAuth? {
        let manager = self
        return { model, sessionId in
            try await manager.resolve(
                providerId: providerId,
                model: model,
                sessionId: sessionId,
                scheme: scheme,
                fallbackBaseURL: fallbackBaseURL,
                isStaticAPIKey: true
            )
        }
    }

    private func resolve(
        providerId: String,
        model: Model,
        sessionId: String?,
        scheme: AuthScheme,
        fallbackBaseURL: String?,
        isStaticAPIKey: Bool
    ) async throws -> ResolvedProviderAuth? {
        if let multi = source as? any MultiAccountCredentialSource {
            return try await resolveMultiAccount(
                multi: multi,
                providerId: providerId,
                model: model,
                sessionId: sessionId,
                scheme: scheme,
                fallbackBaseURL: fallbackBaseURL,
                isStaticAPIKey: isStaticAPIKey
            )
        }
        return try await resolveSingleAccount(
            providerId: providerId,
            accountId: ProviderAccountDescriptor.defaultAccountId,
            model: model,
            sessionId: sessionId,
            scheme: scheme,
            fallbackBaseURL: fallbackBaseURL,
            isStaticAPIKey: isStaticAPIKey,
            multi: nil
        )
    }

    private func resolveMultiAccount(
        multi: any MultiAccountCredentialSource,
        providerId: String,
        model: Model,
        sessionId: String?,
        scheme: AuthScheme,
        fallbackBaseURL: String?,
        isStaticAPIKey: Bool
    ) async throws -> ResolvedProviderAuth? {
        let rawAccounts: [ProviderAccountDescriptor]
        do {
            rawAccounts = try await multi.accounts(for: providerId)
        } catch let error as OAuthCredentialSourceError {
            throw error
        } catch {
            throw OAuthCredentialSourceError(providerId: providerId, underlying: error)
        }
        if rawAccounts.isEmpty {
            // Fall back to single-account lookup (handles tests/sources that
            // only populate single-account methods).
            return try await resolveSingleAccount(
                providerId: providerId,
                accountId: ProviderAccountDescriptor.defaultAccountId,
                model: model,
                sessionId: sessionId,
                scheme: scheme,
                fallbackBaseURL: fallbackBaseURL,
                isStaticAPIKey: isStaticAPIKey,
                multi: multi
            )
        }

        // Enrich descriptors with local file usage snapshots only when a
        // standalone `usageSource` was explicitly configured by the caller.
        let accounts = await attachLocalUsageIfConfigured(rawAccounts, providerId: providerId, multi: multi)

        var tried: Set<String> = []
        var lastError: Error?

        while tried.count < accounts.count {
            guard let selected = await routeCoordinator.selectAccount(
                providerId: providerId,
                model: model,
                sessionId: sessionId,
                accounts: accounts,
                excluding: tried
            ) else {
                break
            }
            tried.insert(selected.accountId)
            do {
                if let resolved = try await resolveSingleAccount(
                    providerId: providerId,
                    accountId: selected.accountId,
                    model: model,
                    sessionId: sessionId,
                    scheme: scheme,
                    fallbackBaseURL: fallbackBaseURL,
                    isStaticAPIKey: isStaticAPIKey,
                    multi: multi
                ) {
                    return resolved
                }
            } catch let error as OAuthCredentialSourceError {
                lastError = error
                // Park this broken account locally and try the next healthy account in the pool.
                _ = await routeCoordinator.recordFailure(
                    providerId: providerId,
                    accountId: selected.accountId,
                    sessionId: sessionId,
                    failure: ProviderFailure(message: error.displayDescription, httpStatus: 401)
                )
                continue
            } catch OAuthError.missing, OAuthError.expired {
                lastError = OAuthError.expired(providerId: providerId)
                _ = await routeCoordinator.recordFailure(
                    providerId: providerId,
                    accountId: selected.accountId,
                    sessionId: sessionId,
                    failure: ProviderFailure(message: "account credentials unavailable", httpStatus: 401)
                )
                continue
            }
        }

        if let lastError {
            throw lastError
        }
        // Every account in the pool is currently disabled, needs_relogin, or
        // in cooldown. Surface a structured ProviderFailure (not
        // OAuthError.refreshFailed, which misleads callers into reporting a
        // token-refresh error) rather than sending an unauthenticated request.
        if !accounts.isEmpty {
            let enriched = await routeCoordinator.enrichedAccounts(providerId: providerId, accounts: accounts)
            let enabledAccounts = enriched.filter(\.enabled)
            let activeEnabled = enabledAccounts.filter { $0.status == .active }
            let allAuthBroken: Bool = {
                if enabledAccounts.isEmpty {
                    return enriched.allSatisfy { $0.status == .needsRelogin }
                }
                return enabledAccounts.allSatisfy {
                    $0.status == .needsRelogin || $0.cooldownReason == "authentication_failed"
                }
            }()
            if allAuthBroken {
                throw OAuthCredentialSourceError(
                    providerId: providerId,
                    underlying: ProviderFailure(
                        message: "All stored \(providerId) accounts need to sign in again.",
                        httpStatus: 401,
                        providerCode: "credential_needs_relogin"
                    )
                )
            }
            if enabledAccounts.isEmpty {
                throw OAuthCredentialSourceError(
                    providerId: providerId,
                    underlying: ProviderFailure(
                        message: "All stored \(providerId) accounts are disabled.",
                        httpStatus: 401,
                        providerCode: "credential_needs_relogin"
                    )
                )
            }
            let allQuota = !activeEnabled.isEmpty && activeEnabled.allSatisfy { $0.cooldownReason == "quota_exhausted" }
            // Only surface a genuine upstream usage-window reset time — never
            // an internal scheduler cooldown deadline (which may be clamped).
            let realResetsAt: Double? = {
                guard allQuota else { return nil }
                let currentNow = Date()
                let nowMs = Int64(currentNow.timeIntervalSince1970 * 1000)
                let perAccountResets: [Int64] = activeEnabled.compactMap { account in
                    let windows = AccountLoadBalancer.applicableWindows(
                        for: account.usage,
                        modelId: model.id,
                        now: currentNow
                    )
                    return windows
                        .filter { $0.usedPercent >= AccountLoadBalancer.exhaustedUsedPercent }
                        .compactMap(\.resetsAt)
                        .filter { $0 > nowMs }
                        .max()
                }
                guard perAccountResets.count == activeEnabled.count,
                      let earliestMs = perAccountResets.min() else {
                    return nil
                }
                return Double(earliestMs) / 1000.0
            }()
            let failure = ProviderFailure(
                message: "All stored \(providerId) accounts are temporarily unavailable or at their quota limit.",
                httpStatus: 429,
                providerCode: allQuota ? "usage_limit_reached" : "rate_limit_exceeded",
                resetsAt: realResetsAt
            )
            throw OAuthCredentialSourceError(
                providerId: providerId,
                underlying: failure
            )
        }
        return nil
    }

    private func resolveSingleAccount(
        providerId: String,
        accountId: String,
        model: Model,
        sessionId: String?,
        scheme: AuthScheme,
        fallbackBaseURL: String?,
        isStaticAPIKey: Bool,
        multi: (any MultiAccountCredentialSource)?
    ) async throws -> ResolvedProviderAuth? {
        let token: String
        let dynamicBaseURL: String?
        let headers: [String: String]
        let onRejected: CredentialRejection?

        if isStaticAPIKey {
            guard let creds = try await credentials(for: providerId, accountId: accountId) else {
                return nil
            }
            token = creds.access
            if case .string(let base)? = creds.extras["baseUrl"], !base.isEmpty {
                dynamicBaseURL = base
            } else {
                dynamicBaseURL = nil
            }
            headers = [:]
            onRejected = nil
        } else {
            do {
                let (authorization, resolvedBase) = try await authorizeWithBaseURL(
                    for: providerId,
                    accountId: accountId
                )
                token = authorization.apiKey
                dynamicBaseURL = resolvedBase
                headers = authorization.headers
                onRejected = authorization.onRejected
            } catch OAuthError.missing, OAuthError.unknownProvider {
                return nil
            }
        }

        let coordinator = routeCoordinator
        let localUsageSource = usageSource
        let usageObserver = AccountUsageObserver(providerId: providerId, accountId: accountId) { windows in
            await coordinator.recordObservedUsage(
                providerId: providerId,
                accountId: accountId,
                windows: windows
            )
            let snap = OAuthUsageSnapshot(windows: windows)
            if let localUsageSource {
                await localUsageSource.recordObserved(snap, for: providerId, accountId: accountId)
            }
            if let multi {
                await multi.reportObservedUsage(
                    providerId: providerId,
                    accountId: accountId,
                    snapshot: snap
                )
            }
        }

        let outcomeHook = AccountOutcomeHook(
            providerId: providerId,
            accountId: accountId,
            onSuccess: {
                await coordinator.recordSuccess(
                    providerId: providerId,
                    accountId: accountId,
                    sessionId: sessionId,
                    model: model
                )
            },
            onFailure: { failure in
                // Check whether another healthy account exists before parking
                // the current one on an authentication rejection: in a single-
                // account setup, the loop must be able to renew and replay on
                // this same account without finding it cooled down.
                var hasAlternative = false
                if let multi, let pool = try? await multi.accounts(for: providerId) {
                    hasAlternative = await coordinator.hasAlternativeAccount(
                        providerId: providerId,
                        model: model,
                        accounts: pool,
                        excluding: [accountId]
                    )
                }
                if failure.category == .authentication, !hasAlternative {
                    return false
                }
                guard let (until, reason) = await coordinator.recordFailure(
                    providerId: providerId,
                    accountId: accountId,
                    sessionId: sessionId,
                    failure: failure
                ) else {
                    return false
                }
                if let multi {
                    await multi.reportRuntimeCooldown(
                        providerId: providerId,
                        accountId: accountId,
                        until: until,
                        reason: reason
                    )
                }
                return hasAlternative
            }
        )

        return ResolvedProviderAuth(
            token: token,
            scheme: scheme,
            headers: headers,
            baseURL: dynamicBaseURL ?? fallbackBaseURL,
            accountId: accountId,
            onRejected: onRejected,
            onUsageObserved: usageObserver,
            onAccountOutcome: outcomeHook
        )
    }

    /// Resolve a credential suitable for startup/provider registration.
    ///
    /// When backed by a `MultiAccountCredentialSource`, inspects the pool first
    /// so a broken primary account never blocks worker startup while another
    /// account in the pool is healthy. Falls back to the legacy single-account
    /// `credentials(for:)` path when the pool is empty (older backends / single-
    /// account stores).
    public func initialCredentials(for providerId: String) async throws -> OAuthCredentials? {
        if let multi = source as? any MultiAccountCredentialSource {
            let pool = (try? await multi.accounts(for: providerId)) ?? []
            if !pool.isEmpty {
                let ordered = pool.sorted { lhs, rhs in
                    let lHealthy = lhs.enabled && lhs.status == .active
                    let rHealthy = rhs.enabled && rhs.status == .active
                    if lHealthy != rHealthy { return lHealthy }
                    if lhs.enabled != rhs.enabled { return lhs.enabled }
                    if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
                    return lhs.accountId < rhs.accountId
                }
                var lastError: Error?
                for account in ordered {
                    do {
                        if let creds = try await credentials(for: providerId, accountId: account.accountId) {
                            return creds
                        }
                    } catch {
                        lastError = error
                    }
                }
                if let lastError {
                    throw lastError
                }
                return nil
            }
        }
        return try await credentials(for: providerId)
    }

    private func attachLocalUsageIfConfigured(
        _ accounts: [ProviderAccountDescriptor],
        providerId: String,
        multi: any MultiAccountCredentialSource
    ) async -> [ProviderAccountDescriptor] {
        guard let usageSource, accounts.count > 1 else { return accounts }
        var enriched: [ProviderAccountDescriptor] = []
        enriched.reserveCapacity(accounts.count)
        for var account in accounts {
            if account.usage == nil, account.enabled, account.status == .active {
                let creds = try? await multi.credentials(for: providerId, accountId: account.accountId)
                account.usage = await usageSource.usage(
                    for: providerId,
                    accountId: account.accountId,
                    credentials: creds
                )
            }
            enriched.append(account)
        }
        return enriched
    }

    /// Provider-specific wire headers that vary per account inside a pool.
    private static func perAccountWireHeaders(
        providerId: String,
        credentials: OAuthCredentials
    ) -> [String: String] {
        guard providerId == "openai-codex" else { return [:] }
        if case .string(let accountId)? = credentials.extras["accountId"], !accountId.isEmpty {
            return ["chatgpt-account-id": accountId]
        }
        if let claimed = OpenAICodexOAuthProvider.extractAccountId(fromJWT: credentials.access),
           !claimed.isEmpty {
            return ["chatgpt-account-id": claimed]
        }
        return [:]
    }

    private static func oauthId(forProvider provider: String) -> String {
        switch provider {
        case "anthropic": return "anthropic"
        case "github-copilot": return "github-copilot"
        case "openai-codex": return "openai-codex"
        case "cursor": return "cursor"
        default: return provider
        }
    }
}
