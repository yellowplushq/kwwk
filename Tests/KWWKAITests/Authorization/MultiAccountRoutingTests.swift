import Foundation
import Testing
@testable import KWWKAI
@testable import KWWKAuth

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.current = start
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private actor ScriptedMultiAccountSource: MultiAccountCredentialSource {
    var descriptors: [String: [ProviderAccountDescriptor]]
    var creds: [String: [String: OAuthCredentials]]
    var reportedCooldowns: [(providerId: String, accountId: String, reason: String)] = []
    var reportedUsageCount = 0

    init(
        descriptors: [String: [ProviderAccountDescriptor]],
        creds: [String: [String: OAuthCredentials]]
    ) {
        self.descriptors = descriptors
        self.creds = creds
    }

    func providerIds() async -> [String] { Array(descriptors.keys) }

    func credentials(for providerId: String) async throws -> OAuthCredentials? {
        creds[providerId]?.values.first
    }

    func accounts(for providerId: String) async throws -> [ProviderAccountDescriptor] {
        descriptors[providerId] ?? []
    }

    func credentials(for providerId: String, accountId: String) async throws -> OAuthCredentials? {
        creds[providerId]?[accountId]
    }

    func reportRuntimeCooldown(providerId: String, accountId: String, until: Date, reason: String) async {
        reportedCooldowns.append((providerId, accountId, reason))
    }

    func reportObservedUsage(providerId: String, accountId: String, snapshot: OAuthUsageSnapshot) async {
        reportedUsageCount += 1
    }
}

@Suite("Multi-Account Load Balancing & Session Stickiness")
struct MultiAccountRoutingTests {
    private let claudeModel = Model(
        id: "claude-opus-4-8",
        api: "anthropic-messages",
        provider: "anthropic",
        promptCache: PromptCacheTTL(short: 300, long: 3600)
    )

    @Test("Usage-aware balancing picks account with more remaining headroom")
    func picksHigherRemainingQuota() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let low = ProviderAccountDescriptor(
            accountId: "acc-low",
            providerId: "anthropic",
            usage: OAuthUsageSnapshot(
                windows: [OAuthUsageWindow(window: .fiveHour, usedPercent: 80, resetsAt: nowMs + 3_600_000, windowSeconds: 18_000)],
                fetchedAt: nowMs
            )
        )
        let high = ProviderAccountDescriptor(
            accountId: "acc-high",
            providerId: "anthropic",
            usage: OAuthUsageSnapshot(
                windows: [OAuthUsageWindow(window: .fiveHour, usedPercent: 20, resetsAt: nowMs + 7_200_000, windowSeconds: 18_000)],
                fetchedAt: nowMs
            )
        )
        let picked = AccountLoadBalancer.select(from: [low, high], modelId: claudeModel.id, now: now)
        #expect(picked?.accountId == "acc-high")
    }

    @Test("Scores within 5% margin prefer account that resets sooner (monoid rule)")
    func tieBreaksByEarliestReset() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let resetsLater = ProviderAccountDescriptor(
            accountId: "acc-later",
            providerId: "anthropic",
            usage: OAuthUsageSnapshot(
                windows: [OAuthUsageWindow(window: .fiveHour, usedPercent: 18, resetsAt: nowMs + 10_000_000, windowSeconds: 18_000)],
                fetchedAt: nowMs
            )
        )
        let resetsSooner = ProviderAccountDescriptor(
            accountId: "acc-sooner",
            providerId: "anthropic",
            usage: OAuthUsageSnapshot(
                windows: [OAuthUsageWindow(window: .fiveHour, usedPercent: 20, resetsAt: nowMs + 1_000_000, windowSeconds: 18_000)],
                fetchedAt: nowMs
            )
        )
        let picked = AccountLoadBalancer.select(from: [resetsLater, resetsSooner], modelId: claudeModel.id, now: now)
        #expect(picked?.accountId == "acc-sooner")
    }

    @Test("Usage-less accounts spread evenly across sessions regardless of legacy priority field")
    func usagelessSpreadEqualAccounts() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let a = ProviderAccountDescriptor(accountId: "a", providerId: "devin", priority: 0)
        let b = ProviderAccountDescriptor(accountId: "b", providerId: "devin", priority: 0)
        let c = ProviderAccountDescriptor(accountId: "c", providerId: "devin", priority: 10)

        let state = AccountLoadBalancer.SelectionState(
            activeSessionsByAccount: ["a": 2, "b": 0, "c": 1]
        )
        #expect(AccountLoadBalancer.select(from: [a, b, c], modelId: "devin", state: state, now: now)?.accountId == "b")
    }

    @Test("Sub2API-aligned default cooldowns: 5s fallback 429, 10m 529 overload, 10m auth")
    func sub2APIDefaultBackoffs() async {
        let clock = MutableClock()
        let coordinator = SessionRouteCoordinator(now: { clock.now() })

        let rl1 = await coordinator.recordFailure(
            providerId: "anthropic",
            accountId: "a1",
            sessionId: "s1",
            failure: ProviderFailure(message: "rate limited", httpStatus: 429)
        )
        #expect(rl1?.reason == "rate_limited")
        #expect(rl1?.cooldownUntil.timeIntervalSince(clock.now()) == 5)

        let rl2 = await coordinator.recordFailure(
            providerId: "anthropic",
            accountId: "a1",
            sessionId: "s1",
            failure: ProviderFailure(message: "rate limited", httpStatus: 429)
        )
        #expect(rl2?.cooldownUntil.timeIntervalSince(clock.now()) == 15)

        let ov = await coordinator.recordFailure(
            providerId: "anthropic",
            accountId: "a2",
            sessionId: "s1",
            failure: ProviderFailure(message: "overloaded", httpStatus: 529)
        )
        #expect(ov?.reason == "overloaded")
        #expect(ov?.cooldownUntil.timeIntervalSince(clock.now()) == 600)

        let auth = await coordinator.recordFailure(
            providerId: "anthropic",
            accountId: "a3",
            sessionId: "s1",
            failure: ProviderFailure(message: "unauthorized", httpStatus: 401)
        )
        #expect(auth?.reason == "authentication_failed")
        #expect(auth?.cooldownUntil.timeIntervalSince(clock.now()) == 600)
    }

    @Test("Session stays pinned inside promptCache TTL, rebalances after compaction or TTL expiry")
    func stickyUntilCompactionOrTTLExpiry() async {
        let clock = MutableClock()
        let coordinator = SessionRouteCoordinator(now: { clock.now() })
        let nowMs = Int64(clock.now().timeIntervalSince1970 * 1000)

        let accA = ProviderAccountDescriptor(
            accountId: "acc-a",
            providerId: "anthropic",
            usage: OAuthUsageSnapshot(
                windows: [OAuthUsageWindow(window: .fiveHour, usedPercent: 10, resetsAt: nowMs + 18_000_000, windowSeconds: 18_000)],
                fetchedAt: nowMs
            )
        )
        let accB = ProviderAccountDescriptor(
            accountId: "acc-b",
            providerId: "anthropic",
            usage: OAuthUsageSnapshot(
                windows: [OAuthUsageWindow(window: .fiveHour, usedPercent: 50, resetsAt: nowMs + 18_000_000, windowSeconds: 18_000)],
                fetchedAt: nowMs
            )
        )

        // Turn 1: picks acc-a (90% remaining vs 50%)
        let t1 = await coordinator.selectAccount(
            providerId: "anthropic",
            model: claudeModel,
            sessionId: "sess-1",
            accounts: [accA, accB]
        )
        #expect(t1?.accountId == "acc-a")
        await coordinator.recordSuccess(
            providerId: "anthropic",
            accountId: "acc-a",
            sessionId: "sess-1",
            model: claudeModel
        )

        // Now acc-a becomes heavily used (75% used) while acc-b is fresh (5% used),
        // but we are only 60s later (< 300s promptCache.short) -> MUST STAY PINNED!
        clock.advance(by: 60)
        let accAHeavy = ProviderAccountDescriptor(
            accountId: "acc-a",
            providerId: "anthropic",
            usage: OAuthUsageSnapshot(
                windows: [OAuthUsageWindow(window: .fiveHour, usedPercent: 75, resetsAt: nowMs + 18_000_000, windowSeconds: 18_000)],
                fetchedAt: nowMs + 60_000
            )
        )
        let accBFresh = ProviderAccountDescriptor(
            accountId: "acc-b",
            providerId: "anthropic",
            usage: OAuthUsageSnapshot(
                windows: [OAuthUsageWindow(window: .fiveHour, usedPercent: 5, resetsAt: nowMs + 18_000_000, windowSeconds: 18_000)],
                fetchedAt: nowMs + 60_000
            )
        )
        let t2 = await coordinator.selectAccount(
            providerId: "anthropic",
            model: claudeModel,
            sessionId: "sess-1",
            accounts: [accAHeavy, accBFresh]
        )
        #expect(t2?.accountId == "acc-a")

        // After compaction, prompt cache is rebuilt anyway -> safely rebalances to acc-b!
        await coordinator.notifyCompaction(sessionId: "sess-1")
        let t3 = await coordinator.selectAccount(
            providerId: "anthropic",
            model: claudeModel,
            sessionId: "sess-1",
            accounts: [accAHeavy, accBFresh]
        )
        #expect(t3?.accountId == "acc-b")

        // Pin acc-b, then advance past 300s cache TTL while acc-a becomes fresher -> rebalances to acc-a!
        await coordinator.recordSuccess(
            providerId: "anthropic",
            accountId: "acc-b",
            sessionId: "sess-1",
            model: claudeModel
        )
        clock.advance(by: 301)
        let t4 = await coordinator.selectAccount(
            providerId: "anthropic",
            model: claudeModel,
            sessionId: "sess-1",
            accounts: [accA, accB]
        )
        #expect(t4?.accountId == "acc-a")
    }

    @Test("OAuthStore keeps primary in oauth.json and extra accounts in companion oauth-accounts.json")
    func storeBackwardCompatiblePersistence() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-multi-account-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("oauth.json")
        let store = try OAuthStore(url: storeURL)
        let first = OAuthCredentials(access: "tok-1", refresh: "ref-1", expires: Int64.max)
        let second = OAuthCredentials(access: "tok-2", refresh: "ref-2", expires: Int64.max)

        let r1 = try await store.addAccount(first, for: "anthropic", label: "Work")
        let r2 = try await store.addAccount(second, for: "anthropic", accountId: "acc-2", label: "Personal")
        #expect(r1.accountId == ProviderAccountDescriptor.defaultAccountId)
        #expect(r2.accountId == "acc-2")

        // Legacy oauth.json must still decode cleanly as [String: OAuthCredentials].
        let legacyData = try Data(contentsOf: storeURL)
        let legacyMap = try JSONDecoder().decode([String: OAuthCredentials].self, from: legacyData)
        #expect(legacyMap["anthropic"]?.access == "tok-1")

        // Reloading sees both accounts.
        let reloaded = try OAuthStore(url: storeURL)
        let accounts = try await reloaded.accounts(for: "anthropic")
        #expect(accounts.count == 2)
        #expect(try await reloaded.credentials(for: "anthropic", accountId: "acc-2")?.access == "tok-2")
    }

    @Test("Anthropic unified rate-limit header parser extracts 5h and 7d windows")
    func parsesAnthropicRateLimitHeaders() {
        let windows = AnthropicUnifiedRateLimitHeaders.windows(from: [
            "anthropic-ratelimit-unified-5h-utilization": "0.425",
            "anthropic-ratelimit-unified-5h-reset": "1700003600",
            "anthropic-ratelimit-unified-7d-utilization": "0.15",
            "anthropic-ratelimit-unified-7d-reset": "1700500000",
        ])
        #expect(windows.count == 2)
        #expect(windows[0].window == .fiveHour)
        #expect(windows[0].usedPercent == 42.5)
        #expect(windows[0].resetsAt == 1_700_003_600_000)
        #expect(windows[1].window == .sevenDay)
        #expect(windows[1].usedPercent == 15.0)
    }

    @Test("OAuthManager injects per-account chatgpt-account-id header and fails over on quota")
    func managerPerAccountHeadersAndOutcomeFailover() async throws {
        let source = ScriptedMultiAccountSource(
            descriptors: [
                "openai-codex": [
                    ProviderAccountDescriptor(accountId: "a1", providerId: "openai-codex", priority: 1),
                    ProviderAccountDescriptor(accountId: "a2", providerId: "openai-codex", priority: 0),
                ],
            ],
            creds: [
                "openai-codex": [
                    "a1": OAuthCredentials(access: "tok-a1", refresh: "", expires: Int64.max, extras: ["accountId": .string("acct-1")]),
                    "a2": OAuthCredentials(access: "tok-a2", refresh: "", expires: Int64.max, extras: ["accountId": .string("acct-2")]),
                ],
            ]
        )
        let manager = OAuthManager(source: source)
        let resolver = manager.resolver(for: "openai-codex")
        let codexModel = Model(id: "gpt-6.1-sol", api: "chatgpt-codex", provider: "chatgpt-codex")

        let auth1 = try await resolver(codexModel, "sess-codex")
        #expect(auth1?.accountId == "a1")
        #expect(auth1?.token == "tok-a1")
        #expect(auth1?.headers["chatgpt-account-id"] == "acct-1")

        // Simulate quota exhaustion on a1 -> coordinator cools a1 and confirms failover exists.
        let canFailover = await auth1?.onAccountOutcome?.recordFailure(
            ProviderFailure(message: "usage limit reached", httpStatus: 429, providerCode: "usage_limit_reached")
        )
        #expect(canFailover == true)

        let auth2 = try await resolver(codexModel, "sess-codex")
        #expect(auth2?.accountId == "a2")
        #expect(auth2?.token == "tok-a2")
        #expect(auth2?.headers["chatgpt-account-id"] == "acct-2")

        let cooldowns = await source.reportedCooldowns
        #expect(cooldowns.count == 1)
        #expect(cooldowns[0].accountId == "a1")
        #expect(cooldowns[0].reason == "quota_exhausted")
    }
}
