import Foundation

/// Coordinates same-provider multi-account routing with prompt-cache-aware
/// session stickiness, runtime cooldown tracking, passive usage overlays, and
/// safe rebalancing after compaction or cache TTL expiry.
public actor SessionRouteCoordinator {
    /// Conservative default prompt-cache lifetime (seconds) when a model does
    /// not declare `promptCache` in `models.json`.
    public static let defaultCacheTTLSeconds: TimeInterval = 300

    private struct AffinityKey: Hashable {
        let sessionId: String
        let providerId: String
    }

    private struct AccountKey: Hashable {
        let providerId: String
        let accountId: String
    }

    private struct PinState {
        var accountId: String
        var lastSuccessAt: Date
        var contextEpoch: UInt64
        var cacheTTLSeconds: TimeInterval
    }

    private struct RuntimeCooldown {
        var until: Date
        var reason: String
        var consecutiveCount: Int
    }

    private let now: @Sendable () -> Date
    private var pins: [AffinityKey: PinState] = [:]
    private var sessionEpochs: [String: UInt64] = [:]
    private var lastSelectedAt: [AccountKey: Date] = [:]
    private var cooldowns: [AccountKey: RuntimeCooldown] = [:]
    private var observedUsage: [AccountKey: OAuthUsageSnapshot] = [:]

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    /// Resolve the effective prompt-cache TTL for `model` and `cacheRetention`.
    public static func cacheTTLSeconds(
        for model: Model,
        retention: CacheRetention? = nil
    ) -> TimeInterval {
        if let promptCache = model.promptCache {
            if retention == .long, let long = promptCache.long, long > 0 {
                return long
            }
            if let short = promptCache.short, short > 0 {
                return short
            }
        }
        return retention == .long ? 3_600 : defaultCacheTTLSeconds
    }

    /// Choose an account for `(providerId, model, sessionId)` from `accounts`.
    ///
    /// - Keeps the session's pinned account while it is healthy, not in
    ///   cooldown, in the same `contextEpoch` (no compaction since last turn),
    ///   and within `cacheTTLSeconds` of `lastSuccessAt`.
    /// - Rebalances cleanly via `AccountLoadBalancer` on new sessions, after
    ///   compaction, after prompt-cache TTL expiry, or when the pinned account
    ///   is excluded/unhealthy/cooling down.
    public func selectAccount(
        providerId: String,
        model: Model,
        sessionId: String?,
        accounts: [ProviderAccountDescriptor],
        excluding: Set<String> = [],
        cacheRetention: CacheRetention? = nil
    ) -> ProviderAccountDescriptor? {
        let currentNow = now()
        let ttl = Self.cacheTTLSeconds(for: model, retention: cacheRetention)
        let enriched = enrich(accounts, providerId: providerId, now: currentNow)

        if let sessionId, !sessionId.isEmpty {
            let key = AffinityKey(sessionId: sessionId, providerId: providerId)
            let epoch = sessionEpochs[sessionId] ?? 0
            if let pin = pins[key],
               pin.contextEpoch == epoch,
               currentNow.timeIntervalSince(pin.lastSuccessAt) < min(ttl, pin.cacheTTLSeconds),
               !excluding.contains(pin.accountId),
               let pinned = enriched.first(where: { $0.accountId == pin.accountId }),
               pinned.enabled,
               pinned.status == .active,
               (pinned.cooldownUntil == nil || pinned.cooldownUntil! <= currentNow),
               !AccountLoadBalancer.isExhausted(pinned, modelId: model.id, now: currentNow) {
                return pinned
            }
        }

        let state = buildSelectionState(providerId: providerId, now: currentNow)
        guard let chosen = AccountLoadBalancer.select(
            from: enriched,
            modelId: model.id,
            excluding: excluding,
            state: state,
            now: currentNow
        ) else {
            return nil
        }

        lastSelectedAt[AccountKey(providerId: providerId, accountId: chosen.accountId)] = currentNow
        if let sessionId, !sessionId.isEmpty {
            let key = AffinityKey(sessionId: sessionId, providerId: providerId)
            let epoch = sessionEpochs[sessionId] ?? 0
            pins[key] = PinState(
                accountId: chosen.accountId,
                lastSuccessAt: currentNow,
                contextEpoch: epoch,
                cacheTTLSeconds: ttl
            )
        }
        return chosen
    }

    /// Record a successful turn on `(providerId, accountId)` for `sessionId`.
    /// Refreshes the prompt-cache stickiness timer and clears any transient
    /// local cooldown for that account.
    public func recordSuccess(
        providerId: String,
        accountId: String,
        sessionId: String?,
        model: Model,
        cacheRetention: CacheRetention? = nil
    ) {
        let currentNow = now()
        let accountKey = AccountKey(providerId: providerId, accountId: accountId)
        cooldowns.removeValue(forKey: accountKey)
        lastSelectedAt[accountKey] = currentNow

        guard let sessionId, !sessionId.isEmpty else { return }
        let key = AffinityKey(sessionId: sessionId, providerId: providerId)
        let epoch = sessionEpochs[sessionId] ?? 0
        pins[key] = PinState(
            accountId: accountId,
            lastSuccessAt: currentNow,
            contextEpoch: epoch,
            cacheTTLSeconds: Self.cacheTTLSeconds(for: model, retention: cacheRetention)
        )
    }

    /// Record an account-level failure (quota exhaustion, rate limit, rejected
    /// auth, or access ban). Applies a progressive cooldown and breaks any
    /// sticky pin to the failed account so the next resolution picks another
    /// healthy account.
    ///
    /// Returns the computed cooldown deadline if the failure warrants putting
    /// the account in cooldown (nil for non-account failures like bad input).
    @discardableResult
    public func recordFailure(
        providerId: String,
        accountId: String,
        sessionId: String?,
        failure: ProviderFailure
    ) -> (cooldownUntil: Date, reason: String)? {
        let currentNow = now()
        let accountKey = AccountKey(providerId: providerId, accountId: accountId)
        let previousCount = cooldowns[accountKey]?.consecutiveCount ?? 0

        let computed: (Date, String)? = switch failure.category {
        case .quota:
            {
                let until: Date
                if let resetsAt = failure.resetsAt, resetsAt > currentNow.timeIntervalSince1970 {
                    until = Date(timeIntervalSince1970: resetsAt)
                } else {
                    // Progressive local fallback when upstream omits reset time:
                    // 5m -> 15m -> 30m -> 60m.
                    let ladder: [TimeInterval] = [5 * 60, 15 * 60, 30 * 60, 60 * 60]
                    let backoff = ladder[min(previousCount, ladder.count - 1)]
                    until = currentNow.addingTimeInterval(backoff)
                }
                return (until, "quota_exhausted")
            }()
        case .rateLimit:
            {
                let delaySeconds: TimeInterval
                if let retryAfterMs = failure.retryAfterMs, retryAfterMs > 0 {
                    delaySeconds = min(300.0, max(5.0, retryAfterMs / 1000.0))
                } else if let resetMs = failure.rateLimitResetMs, resetMs > 0 {
                    delaySeconds = min(300.0, max(5.0, resetMs / 1000.0))
                } else {
                    // Tight local 429 burst backoff: 5s -> 15s -> 30s -> 60s.
                    let ladder: [TimeInterval] = [5, 15, 30, 60]
                    delaySeconds = ladder[min(previousCount, ladder.count - 1)]
                }
                return (currentNow.addingTimeInterval(delaySeconds), "rate_limited")
            }()
        case .server where failure.httpStatus == 529:
            {
                // Tight local 529 overload backoff (omp/pi-style quick recovery):
                // 15s -> 30s -> 60s -> 120s (cap 5m when Retry-After is present).
                let delaySeconds: TimeInterval
                if let retryAfterMs = failure.retryAfterMs, retryAfterMs > 0 {
                    delaySeconds = min(300.0, max(15.0, retryAfterMs / 1000.0))
                } else {
                    let ladder: [TimeInterval] = [15, 30, 60, 120]
                    delaySeconds = ladder[min(previousCount, ladder.count - 1)]
                }
                return (currentNow.addingTimeInterval(delaySeconds), "overloaded")
            }()
        case .authentication:
            {
                // Short local auth cooldown (60s -> 5m); cleared immediately
                // when credential-changed signal or re-login arrives.
                let ladder: [TimeInterval] = [60, 5 * 60]
                let backoff = ladder[min(previousCount, ladder.count - 1)]
                return (currentNow.addingTimeInterval(backoff), "authentication_failed")
            }()
        default:
            nil
        }

        guard let (until, reason) = computed else { return nil }

        cooldowns[accountKey] = RuntimeCooldown(
            until: until,
            reason: reason,
            consecutiveCount: previousCount + 1
        )
        // Break stickiness for the failing session (and any session pinned to
        // this account will bypass it via the cooldown check anyway).
        if let sessionId, !sessionId.isEmpty {
            let key = AffinityKey(sessionId: sessionId, providerId: providerId)
            if pins[key]?.accountId == accountId {
                pins.removeValue(forKey: key)
            }
        }
        return (until, reason)
    }

    /// Record passively observed usage windows (e.g. from Anthropic rate-limit
    /// headers) into the in-memory overlay immediately.
    public func recordObservedUsage(
        providerId: String,
        accountId: String,
        windows: [OAuthUsageWindow]
    ) {
        guard !windows.isEmpty else { return }
        let currentNow = now()
        let snap = OAuthUsageSnapshot(
            windows: windows,
            fetchedAt: Int64(currentNow.timeIntervalSince1970 * 1000)
        )
        let key = AccountKey(providerId: providerId, accountId: accountId)
        if let existing = observedUsage[key] {
            observedUsage[key] = existing.merging(snap, now: currentNow)
        } else {
            observedUsage[key] = snap
        }
    }

    /// Notify that `sessionId` just completed context compaction (prompt cache
    /// will be rebuilt on the next turn, so rebalancing is free).
    public func notifyCompaction(sessionId: String?) {
        guard let sessionId, !sessionId.isEmpty else { return }
        sessionEpochs[sessionId, default: 0] &+= 1
    }

    /// Notify that `sessionId`'s context was replaced or reset.
    public func notifyContextReset(sessionId: String?) {
        guard let sessionId, !sessionId.isEmpty else { return }
        sessionEpochs[sessionId, default: 0] &+= 1
    }

    /// Release sticky pins when a session closes.
    public func closeSession(sessionId: String?) {
        guard let sessionId, !sessionId.isEmpty else { return }
        pins = pins.filter { $0.key.sessionId != sessionId }
        sessionEpochs.removeValue(forKey: sessionId)
    }

    /// Drop cached local cooldowns for `providerId` (e.g. after credential
    /// change signal / user re-login).
    public func invalidateProvider(_ providerId: String) {
        cooldowns = cooldowns.filter { $0.key.providerId != providerId }
    }

    /// Drop all cached local cooldowns across every provider (e.g. when the
    /// host receives an unscoped credential-changed signal).
    public func invalidateAll() {
        cooldowns.removeAll()
    }

    /// Return the currently pinned account for `(sessionId, providerId)`, if any.
    public func pinnedAccountId(sessionId: String, providerId: String) -> String? {
        pins[AffinityKey(sessionId: sessionId, providerId: providerId)]?.accountId
    }

    /// Return `accounts` overlaid with any active local runtime cooldowns and
    /// passively observed usage windows without mutating routing state.
    public func enrichedAccounts(
        providerId: String,
        accounts: [ProviderAccountDescriptor]
    ) -> [ProviderAccountDescriptor] {
        enrich(accounts, providerId: providerId, now: now())
    }

    /// Pure check for whether another immediately available (non-cooled)
    /// account exists in `accounts` after applying local cooldown overlays,
    /// without mutating pins or LRU.
    public func hasAlternativeAccount(
        providerId: String,
        model: Model,
        accounts: [ProviderAccountDescriptor],
        excluding: Set<String>
    ) -> Bool {
        let currentNow = now()
        let enriched = enrich(accounts, providerId: providerId, now: currentNow)
        let state = buildSelectionState(providerId: providerId, now: currentNow)
        return AccountLoadBalancer.select(
            from: enriched,
            modelId: model.id,
            excluding: excluding,
            state: state,
            allowTransientCooldownFallback: false,
            now: currentNow
        ) != nil
    }

    private func enrich(
        _ accounts: [ProviderAccountDescriptor],
        providerId: String,
        now: Date
    ) -> [ProviderAccountDescriptor] {
        accounts.map { account in
            var copy = account
            let key = AccountKey(providerId: providerId, accountId: account.accountId)
            if let local = cooldowns[key], local.until > now {
                if let remote = copy.cooldownUntil {
                    if local.until > remote {
                        copy.cooldownUntil = local.until
                        copy.cooldownReason = local.reason
                    }
                } else {
                    copy.cooldownUntil = local.until
                    copy.cooldownReason = local.reason
                }
            }
            if let observed = observedUsage[key] {
                if let existing = copy.usage {
                    copy.usage = existing.merging(observed, now: now)
                } else {
                    copy.usage = observed
                }
            }
            return copy
        }
    }

    private func buildSelectionState(providerId: String, now: Date) -> AccountLoadBalancer.SelectionState {
        var activeCounts: [String: Int] = [:]
        for (key, pin) in pins where key.providerId == providerId {
            // Count sessions that were active within their cache window as live load.
            if now.timeIntervalSince(pin.lastSuccessAt) < pin.cacheTTLSeconds {
                activeCounts[pin.accountId, default: 0] += 1
            }
        }
        var lastUsed: [String: Date] = [:]
        for (key, date) in lastSelectedAt where key.providerId == providerId {
            lastUsed[key.accountId] = date
        }
        return AccountLoadBalancer.SelectionState(
            activeSessionsByAccount: activeCounts,
            lastSelectedAtByAccount: lastUsed
        )
    }
}
