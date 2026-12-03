import Foundation

/// Pure, deterministic account scoring and selection for a single provider's
/// multi-account pool.
///
/// Rules:
/// 1. Only accounts that are `enabled`, `status == .active`, not in cooldown,
///    and not exhausted (`usedPercent < 99`) are eligible.
/// 2. All eligible accounts compete equally (no priority tiers):
///    - If accounts carry applicable usage snapshots, score by
///      `0.7 * min(remainingPercent) + 0.3 * avg(remainingPercent)` (bottleneck
///      dominates). When top scores are within `tieBreakMarginPercent` (5%),
///      prefer the account whose window resets earliest (`resetsAt` ascending)
///      so expiring quota is spent first.
///    - For accounts without usage data, distribute evenly by lowest active
///      concurrent session count, breaking ties by least-recently-used timestamp
///      (round-robin).
public enum AccountLoadBalancer {
    /// Accounts at or above this percentage used in any applicable window are
    /// treated as exhausted when another healthier account exists.
    public static let exhaustedUsedPercent: Double = 99.0
    /// Scores within this margin (percentage points) break ties by earliest
    /// window reset time (`resetsAt`).
    public static let tieBreakMarginPercent: Double = 5.0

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
    public static func select(
        from accounts: [ProviderAccountDescriptor],
        modelId: String?,
        excluding: Set<String> = [],
        state: SelectionState = SelectionState(),
        now: Date = Date()
    ) -> ProviderAccountDescriptor? {
        let baseEligible = accounts.filter { account in
            account.enabled
                && account.status == .active
                && !excluding.contains(account.accountId)
                && (account.cooldownUntil == nil || account.cooldownUntil! <= now)
        }
        guard !baseEligible.isEmpty else { return nil }

        // Prefer accounts that are not reported exhausted (>= 99% used in any
        // applicable window). If every active account looks >= 99% used (e.g.
        // stale usage snapshot), fall back to the least-used one rather than
        // failing before trying upstream.
        let nonExhausted = baseEligible.filter { !isExhausted($0, modelId: modelId, now: now) }
        let tier = nonExhausted.isEmpty ? baseEligible : nonExhausted
        if tier.count == 1 { return tier[0] }

        // Separate usage-bearing accounts from usage-less ones. If at least
        // one account in this tier has a usage score, prefer usage-scored
        // candidates (giving usage-less accounts a neutral 50% baseline only
        // when mixed, which rarely happens within the same provider).
        let scored: [(account: ProviderAccountDescriptor, score: Score?)] = tier.map { account in
            (account, usageScore(for: account, modelId: modelId, now: now))
        }
        let anyUsage = scored.contains { $0.score != nil }

        if anyUsage {
            let ranked = scored.map { item -> (account: ProviderAccountDescriptor, score: Score) in
                let s = item.score ?? Score(remainingScore: 50.0, earliestResetMs: nil)
                return (item.account, s)
            }
            guard let maxScore = ranked.map(\.score.remainingScore).max() else { return tier.first }
            // Keep contenders within the tie-break margin and choose earliest reset,
            // then highest remaining score, then least active sessions / LRU.
            let nearTop = ranked.filter { maxScore - $0.score.remainingScore <= tieBreakMarginPercent }
            return nearTop.min { lhs, rhs in
                if let lReset = lhs.score.earliestResetMs, let rReset = rhs.score.earliestResetMs, lReset != rReset {
                    return lReset < rReset
                }
                if abs(lhs.score.remainingScore - rhs.score.remainingScore) > 0.01 {
                    return lhs.score.remainingScore > rhs.score.remainingScore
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
        let loweredModel = modelId?.lowercased()
        return snapshot.windows.filter { window in
            if let resetsAt = window.resetsAt, resetsAt <= nowMs {
                return false
            }
            guard let limitID = window.limitID?.lowercased(), !limitID.isEmpty else {
                return true
            }
            guard let loweredModel, !loweredModel.isEmpty else {
                return false
            }
            if loweredModel.contains(limitID) || limitID.contains(loweredModel) {
                return true
            }
            if let limitName = window.limitName?.lowercased(), !limitName.isEmpty {
                return loweredModel.contains(limitName)
            }
            return false
        }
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
