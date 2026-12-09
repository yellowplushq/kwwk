import Foundation

/// Pure, deterministic account scoring and selection for a single provider's
/// multi-account pool.
///
/// Rules:
/// 1. Only accounts that are `enabled`, `status == .active`, and not in
///    `excluding` are considered.
/// 2. Tiering:
///    - Tier A: not in cooldown and not exhausted (`usedPercent < 99` across
///      all applicable windows).
///    - Tier B: not in cooldown (fallback when every active account looks
///      `>= 99%` used, e.g. stale usage snapshot).
///    - Tier C: if every remaining account is in a transient non-quota local
///      cooldown (`rate_limited` / `overloaded`), pick the one whose cooldown
///      expires earliest rather than hard-failing the whole pool.
/// 3. Within Tier A/B, all accounts compete equally (no priority tiers):
///    - If any account carries applicable usage snapshots, score by
///      `0.7 * min(remainingPercent) + 0.3 * avg(remainingPercent)` (bottleneck
///      dominates). Accounts without usage data in a mixed pool default to full
///      headroom (`100%`, `earliestResetMs: nil`) so newly added usage-less
///      accounts (e.g. Claude `setup-token`) receive traffic immediately and
///      populate passive usage rather than starving.
///    - When top scores are within `tieBreakMarginPercent` (5%), prefer the
///      account whose window resets earliest (`resetsAt` ascending) so expiring
///      quota is spent first, then highest remaining score, then least active
///      concurrent sessions / LRU.
///    - When no account has usage data, distribute evenly by lowest active
///      concurrent session count, breaking ties by least-recently-used timestamp
///      (round-robin).
public enum AccountLoadBalancer {
    /// Accounts at or above this percentage used in any applicable window are
    /// treated as exhausted when another healthier account exists.
    public static let exhaustedUsedPercent: Double = 99.0
    /// Scores within this margin (percentage points) break ties by earliest
    /// window reset time (`resetsAt`).
    public static let tieBreakMarginPercent: Double = 5.0

    /// Transient local cooldown reasons that are eligible for earliest-expiry
    /// fallback when every account in the pool is temporarily cooled down.
    /// Quota exhaustion (`quota_exhausted`) and auth rejections
    /// (`authentication_failed`) are excluded so exhausted/broken accounts are
    /// not blindly hammered.
    public static func isTransientCooldownReason(_ reason: String?) -> Bool {
        reason == "rate_limited" || reason == "overloaded"
    }

    public struct SelectionState: Sendable {
        public var activeSessionsByAccount: [String: Int]
        public var lastSelectedAtByAccount: [String: Date]

        public init(
            activeSessionsByAccount: [String: Int] = [:],
            lastSelectedAtByAccount: [String: Date] = [:]
        ) {
            self.activeSessionsByAccount = activeSessionsByAccount
            self.lastSelectedAtByAccount = lastSelectedAtByAccount
        }
    }

    public struct Score: Sendable, Equatable {
        public let remainingScore: Double
        public let earliestResetMs: Int64?

        public init(remainingScore: Double, earliestResetMs: Int64?) {
            self.remainingScore = remainingScore
            self.earliestResetMs = earliestResetMs
        }
    }

    /// Select the best eligible account for `(model, accounts)`.
    ///
    /// Pass `allowTransientCooldownFallback: false` when checking whether an
    /// immediate non-cooled failover target exists (`hasAlternativeAccount`).
    public static func select(
        from accounts: [ProviderAccountDescriptor],
        modelId: String?,
        excluding: Set<String> = [],
        state: SelectionState = SelectionState(),
        allowTransientCooldownFallback: Bool = true,
        now: Date = Date()
    ) -> ProviderAccountDescriptor? {
        let activeCandidates = accounts.filter { account in
            account.enabled
                && account.status == .active
                && !excluding.contains(account.accountId)
        }
        guard !activeCandidates.isEmpty else { return nil }

        let baseEligible = activeCandidates.filter { account in
            account.cooldownUntil == nil || account.cooldownUntil! <= now
        }
        if baseEligible.isEmpty {
            guard allowTransientCooldownFallback else { return nil }
            // Tier C: if every active account is in a transient non-quota
            // cooldown (e.g. 529 overloaded or 429 burst), try the one whose
            // cooldown expires soonest (preferring non-exhausted accounts first)
            // rather than failing the whole pool.
            let transientCooled = activeCandidates.filter { account in
                account.cooldownUntil != nil && isTransientCooldownReason(account.cooldownReason)
            }
            let nonExhaustedTransient = transientCooled.filter { !isExhausted($0, modelId: modelId, now: now) }
            let pool = nonExhaustedTransient.isEmpty ? transientCooled : nonExhaustedTransient
            return pool.min { lhs, rhs in
                let lUntil = lhs.cooldownUntil ?? .distantFuture
                let rUntil = rhs.cooldownUntil ?? .distantFuture
                if lUntil != rUntil {
                    return lUntil < rUntil
                }
                return compareSpread(lhs, rhs, state: state)
            }
        }

        // Prefer accounts that are not reported exhausted (>= 99% used in any
        // applicable window). If every active account looks >= 99% used (e.g.
        // stale usage snapshot), fall back to the least-used one rather than
        // failing before trying upstream.
        let nonExhausted = baseEligible.filter { !isExhausted($0, modelId: modelId, now: now) }
        let tier = nonExhausted.isEmpty ? baseEligible : nonExhausted
        if tier.count == 1 { return tier[0] }

        // Score usage-bearing accounts; in a mixed pool (e.g. OAuth + newly
        // added setup-token before its first passive header), treat accounts
        // without usage data as full headroom (100%) so they immediately earn
        // traffic and populate passive usage rather than starving.
        let scored: [(account: ProviderAccountDescriptor, score: Score?)] = tier.map { account in
            (account, usageScore(for: account, modelId: modelId, now: now))
        }
        let anyUsage = scored.contains { $0.score != nil }

        if anyUsage {
            struct RankedCandidate {
                let account: ProviderAccountDescriptor
                let isUsagelessBootstrap: Bool
                let remainingScore: Double
                let quantizedScore: Int
                let earliestResetKey: Int64
            }
            let ranked: [RankedCandidate] = scored.map { item in
                if let score = item.score {
                    return RankedCandidate(
                        account: item.account,
                        isUsagelessBootstrap: false,
                        remainingScore: score.remainingScore,
                        quantizedScore: Int((score.remainingScore * 100.0).rounded()),
                        earliestResetKey: score.earliestResetMs ?? Int64.max
                    )
                }
                return RankedCandidate(
                    account: item.account,
                    isUsagelessBootstrap: true,
                    remainingScore: 100.0,
                    quantizedScore: 10_000,
                    earliestResetKey: Int64.max
                )
            }
            guard let maxScore = ranked.map(\.remainingScore).max() else { return tier.first }
            // Keep contenders within the tie-break margin and choose via a
            // strict total order: usage-less bootstrap accounts first (so new
            // setup-token logins harvest passive headers immediately), then
            // earliest window reset (spend expiring quota first), then highest
            // quantized remaining score, then least active sessions / LRU / id.
            let nearTop = ranked.filter { maxScore - $0.remainingScore <= tieBreakMarginPercent }
            return nearTop.min { lhs, rhs in
                if lhs.isUsagelessBootstrap != rhs.isUsagelessBootstrap {
                    return lhs.isUsagelessBootstrap
                }
                if lhs.earliestResetKey != rhs.earliestResetKey {
                    return lhs.earliestResetKey < rhs.earliestResetKey
                }
                if lhs.quantizedScore != rhs.quantizedScore {
                    return lhs.quantizedScore > rhs.quantizedScore
                }
                return compareSpread(lhs.account, rhs.account, state: state)
            }?.account
        }

        // No usage snapshots available: evenly spread by active sessions, then LRU.
        return tier.min { lhs, rhs in
            compareSpread(lhs, rhs, state: state)
        }
    }

    /// True if any applicable window is at or above `exhaustedUsedPercent` and
    /// has not yet passed its `resetsAt`.
    public static func isExhausted(
        _ account: ProviderAccountDescriptor,
        modelId: String?,
        now: Date = Date()
    ) -> Bool {
        let windows = applicableWindows(for: account.usage, modelId: modelId, now: now)
        return windows.contains { $0.usedPercent >= exhaustedUsedPercent }
    }

    /// Compute the composite remaining score for an account's usage snapshot.
    public static func usageScore(
        for account: ProviderAccountDescriptor,
        modelId: String?,
        now: Date = Date()
    ) -> Score? {
        let windows = applicableWindows(for: account.usage, modelId: modelId, now: now)
        guard !windows.isEmpty else { return nil }
        let remainings = windows.map(\.remainingPercent)
        let minRemaining = remainings.min() ?? 0
        let avgRemaining = remainings.reduce(0, +) / Double(remainings.count)
        let composite = 0.7 * minRemaining + 0.3 * avgRemaining
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let earliestReset = windows.compactMap(\.resetsAt).filter { $0 > nowMs }.min()
        return Score(remainingScore: composite, earliestResetMs: earliestReset)
    }

    /// Filter windows down to shared windows (`limitID == nil`) plus any
    /// model-scoped window matching `modelId`, discarding windows whose reset
    /// time has already passed (those quotas have reset to 0% used).
    public static func applicableWindows(
        for snapshot: OAuthUsageSnapshot?,
        modelId: String?,
        now: Date = Date()
    ) -> [OAuthUsageWindow] {
        guard let snapshot, !snapshot.windows.isEmpty else { return [] }
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let normalizedModel = normalizeMatchToken(modelId)
        return snapshot.windows.filter { window in
            if let resetsAt = window.resetsAt, resetsAt <= nowMs {
                return false
            }
            let rawLimitID = window.limitID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let limitID = rawLimitID, !limitID.isEmpty else {
                return true
            }
            guard let normalizedModel, !normalizedModel.isEmpty else {
                return false
            }
            if let normID = normalizeMatchToken(limitID),
               !normID.isEmpty,
               normalizedModel.contains(normID) {
                return true
            }
            // Match scoped bucket suffix after `:` (e.g. `fable` in `anthropic:weekly:fable`)
            // even when `limitName` is omitted.
            if let lastSegment = limitID.split(separator: ":").last.map(String.init),
               let normSegment = normalizeMatchToken(lastSegment),
               normSegment.count >= 3,
               normalizedModel.contains(normSegment) {
                return true
            }
            if let normName = normalizeMatchToken(window.limitName),
               !normName.isEmpty,
               normalizedModel.contains(normName) {
                return true
            }
            return false
        }
    }

    private static func normalizeMatchToken(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")
    }

    private static func compareSpread(
        _ lhs: ProviderAccountDescriptor,
        _ rhs: ProviderAccountDescriptor,
        state: SelectionState
    ) -> Bool {
        let lActive = state.activeSessionsByAccount[lhs.accountId] ?? 0
        let rActive = state.activeSessionsByAccount[rhs.accountId] ?? 0
        if lActive != rActive {
            return lActive < rActive
        }
        let lUsed = state.lastSelectedAtByAccount[lhs.accountId] ?? .distantPast
        let rUsed = state.lastSelectedAtByAccount[rhs.accountId] ?? .distantPast
        if lUsed != rUsed {
            return lUsed < rUsed
        }
        return lhs.accountId < rhs.accountId
    }
}
