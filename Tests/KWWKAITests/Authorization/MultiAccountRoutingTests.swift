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

    @Test("Tightened local cooldowns: 5s/15s/30s/60s 429 burst, 15s/30s/60s/120s 529 overload, 60s/300s auth")
    func tightenedLocalBackoffs() async {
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

        let rl3 = await coordinator.recordFailure(
            providerId: "anthropic",
            accountId: "a1",
            sessionId: "s1",
            failure: ProviderFailure(message: "rate limited", httpStatus: 429)
        )
        #expect(rl3?.cooldownUntil.timeIntervalSince(clock.now()) == 30)

        let ov1 = await coordinator.recordFailure(
            providerId: "anthropic",
            accountId: "a2",
            sessionId: "s1",
            failure: ProviderFailure(message: "overloaded", httpStatus: 529)
        )
        #expect(ov1?.reason == "overloaded")
        #expect(ov1?.cooldownUntil.timeIntervalSince(clock.now()) == 15)

        let ov2 = await coordinator.recordFailure(
            providerId: "anthropic",
            accountId: "a2",
            sessionId: "s1",
            failure: ProviderFailure(message: "overloaded", httpStatus: 529)
        )
        #expect(ov2?.cooldownUntil.timeIntervalSince(clock.now()) == 30)

        let auth1 = await coordinator.recordFailure(
            providerId: "anthropic",
            accountId: "a3",
            sessionId: "s1",
            failure: ProviderFailure(message: "unauthorized", httpStatus: 401)
        )
        #expect(auth1?.reason == "authentication_failed")
        #expect(auth1?.cooldownUntil.timeIntervalSince(clock.now()) == 60)

        let auth2 = await coordinator.recordFailure(
            providerId: "anthropic",
            accountId: "a3",
            sessionId: "s1",
            failure: ProviderFailure(message: "unauthorized", httpStatus: 401)
        )
        #expect(auth2?.cooldownUntil.timeIntervalSince(clock.now()) == 300)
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

    @Test("All-cooled pool surfaces structured ProviderFailure without OAuth refresh prefix or fake cooldown reset time")
    func allCooledPoolSurfacesStructuredProviderFailure() async {
        let clampedCooldown = Date().addingTimeInterval(6 * 3600)
        let source = ScriptedMultiAccountSource(
            descriptors: [
                "anthropic": [
                    ProviderAccountDescriptor(
                        accountId: "a1",
                        providerId: "anthropic",
                        cooldownUntil: clampedCooldown,
                        cooldownReason: "quota_exhausted"
                    ),
                    ProviderAccountDescriptor(
                        accountId: "a2",
                        providerId: "anthropic",
                        cooldownUntil: Date().addingTimeInterval(600),
                        cooldownReason: "quota_exhausted"
                    ),
                ],
            ],
            creds: [:]
        )
        let manager = OAuthManager(source: source)
        let resolver = manager.resolver(for: "anthropic")
        let model = Model(id: "claude-opus-4-8", api: "anthropic-messages", provider: "anthropic")

        do {
            _ = try await resolver(model, "sess-exhausted")
            Issue.record("Expected OAuthCredentialSourceError")
        } catch let err as OAuthCredentialSourceError {
            #expect(err.providerId == "anthropic")
            #expect(!err.displayDescription.contains("OAuth refresh failed"))
            let pf = err.underlying as? ProviderFailure
            #expect(pf != nil)
            #expect(pf?.outcome == .quotaExhausted)
            // Must not expose internal clamped cooldownUntil as upstream resetsAt.
            #expect(pf?.resetsAt == nil)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("Mixed usage + usage-less pool does not starve new usage-less account (e.g. setup-token)")
    func mixedPoolDoesNotStarveUsagelessAccount() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let oauth = ProviderAccountDescriptor(
            accountId: "oauth-62",
            providerId: "anthropic",
            usage: OAuthUsageSnapshot(
                windows: [OAuthUsageWindow(window: .sevenDay, usedPercent: 38, resetsAt: nowMs + 86_400_000, windowSeconds: 604_800)],
                fetchedAt: nowMs
            )
        )
        let setupToken = ProviderAccountDescriptor(
            accountId: "setup-token-new",
            providerId: "anthropic",
            usage: nil
        )
        let picked = AccountLoadBalancer.select(from: [oauth, setupToken], modelId: claudeModel.id, now: now)
        #expect(picked?.accountId == "setup-token-new")
    }

    @Test("All-transient-cooled pool (529/429 burst) falls back to earliest-expiring account, while quota/auth stay blocked")
    func transientCooldownFallbackPicksEarliestExpiry() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let later529 = ProviderAccountDescriptor(
            accountId: "a-later",
            providerId: "anthropic",
            cooldownUntil: now.addingTimeInterval(60),
            cooldownReason: "overloaded"
        )
        let sooner429 = ProviderAccountDescriptor(
            accountId: "a-sooner",
            providerId: "anthropic",
            cooldownUntil: now.addingTimeInterval(10),
            cooldownReason: "rate_limited"
        )
        let quotaCooled = ProviderAccountDescriptor(
            accountId: "a-quota",
            providerId: "anthropic",
            cooldownUntil: now.addingTimeInterval(5),
            cooldownReason: "quota_exhausted"
        )
        // Must pick a-sooner (transient, 10s), NOT a-quota (quota_exhausted, 5s).
        let picked = AccountLoadBalancer.select(
            from: [later529, sooner429, quotaCooled],
            modelId: claudeModel.id,
            now: now
        )
        #expect(picked?.accountId == "a-sooner")

        // When only quota / auth cooldowns remain, returns nil.
        let authCooled = ProviderAccountDescriptor(
            accountId: "a-auth",
            providerId: "anthropic",
            cooldownUntil: now.addingTimeInterval(5),
            cooldownReason: "authentication_failed"
        )
        #expect(AccountLoadBalancer.select(from: [quotaCooled, authCooled], modelId: claudeModel.id, now: now) == nil)
    }

    @Test("Passive 5h/7d headers merge into existing usage without wiping model-scoped Fable windows")
    func passiveUsageMergesPreservingModelScopedWindows() async {
        let clock = MutableClock()
        let coordinator = SessionRouteCoordinator(now: { clock.now() })
        let baseMs = Int64(clock.now().timeIntervalSince1970 * 1000)

        let existingWithFable = OAuthUsageSnapshot(
            windows: [
                OAuthUsageWindow(window: .fiveHour, usedPercent: 10, resetsAt: baseMs + 18_000_000, windowSeconds: 18_000),
                OAuthUsageWindow(window: .sevenDay, usedPercent: 20, resetsAt: baseMs + 604_800_000, windowSeconds: 604_800),
                OAuthUsageWindow(
                    window: .secondary,
                    usedPercent: 100,
                    resetsAt: baseMs + 604_800_000,
                    windowSeconds: 604_800,
                    limitID: "anthropic:weekly:fable",
                    limitName: "Fable"
                ),
            ],
            fetchedAt: baseMs
        )

        clock.advance(by: 30)
        // Passive Anthropic headers only carry 5h and 7d.
        await coordinator.recordObservedUsage(
            providerId: "anthropic",
            accountId: "acc-fable-spent",
            windows: [
                OAuthUsageWindow(window: .fiveHour, usedPercent: 15, resetsAt: baseMs + 18_000_000, windowSeconds: 18_000),
                OAuthUsageWindow(window: .sevenDay, usedPercent: 25, resetsAt: baseMs + 604_800_000, windowSeconds: 604_800),
            ]
        )

        let accSpentFable = ProviderAccountDescriptor(
            accountId: "acc-fable-spent",
            providerId: "anthropic",
            usage: existingWithFable
        )
        let accHealthyFable = ProviderAccountDescriptor(
            accountId: "acc-fable-ok",
            providerId: "anthropic",
            usage: OAuthUsageSnapshot(
                windows: [
                    OAuthUsageWindow(window: .fiveHour, usedPercent: 30, resetsAt: baseMs + 18_000_000, windowSeconds: 18_000),
                    OAuthUsageWindow(window: .sevenDay, usedPercent: 40, resetsAt: baseMs + 604_800_000, windowSeconds: 604_800),
                    OAuthUsageWindow(
                        window: .secondary,
                        usedPercent: 10,
                        resetsAt: baseMs + 604_800_000,
                        windowSeconds: 604_800,
                        limitID: "anthropic:weekly:fable",
                        limitName: "Fable"
                    ),
                ],
                fetchedAt: baseMs
            )
        )

        let enriched = await coordinator.enrichedAccounts(providerId: "anthropic", accounts: [accSpentFable])
        let windows = enriched[0].usage?.windows ?? []
        #expect(windows.count == 3)
        #expect(windows.first(where: { $0.window == .fiveHour })?.usedPercent == 15)
        #expect(windows.first(where: { $0.window == .sevenDay })?.usedPercent == 25)
        #expect(windows.first(where: { $0.limitID == "anthropic:weekly:fable" })?.usedPercent == 100)

        // Running a Fable model must avoid acc-fable-spent (100% Fable) and pick acc-fable-ok,
        // while a non-Fable model still prefers acc-fable-spent (more 5h/7d headroom).
        let fableModel = Model(id: "claude-fable-1", api: "anthropic-messages", provider: "anthropic")
        let pickedFable = await coordinator.selectAccount(
            providerId: "anthropic",
            model: fableModel,
            sessionId: nil,
            accounts: [accSpentFable, accHealthyFable]
        )
        #expect(pickedFable?.accountId == "acc-fable-ok")

        let pickedOpus = await coordinator.selectAccount(
            providerId: "anthropic",
            model: claudeModel,
            sessionId: nil,
            accounts: [accSpentFable, accHealthyFable]
        )
        #expect(pickedOpus?.accountId == "acc-fable-spent")
    }

    @Test("Sticky pin unpins immediately when pinned account becomes exhausted within cache TTL")
    func stickyUnpinsWhenExhausted() async {
        let clock = MutableClock()
        let coordinator = SessionRouteCoordinator(now: { clock.now() })
        let nowMs = Int64(clock.now().timeIntervalSince1970 * 1000)

        let accA = ProviderAccountDescriptor(
            accountId: "acc-a",
            providerId: "anthropic",
            usage: OAuthUsageSnapshot(
                windows: [OAuthUsageWindow(window: .sevenDay, usedPercent: 20, resetsAt: nowMs + 86_400_000, windowSeconds: 604_800)],
                fetchedAt: nowMs
            )
        )
        let accB = ProviderAccountDescriptor(
            accountId: "acc-b",
            providerId: "anthropic",
            usage: OAuthUsageSnapshot(
                windows: [OAuthUsageWindow(window: .sevenDay, usedPercent: 40, resetsAt: nowMs + 86_400_000, windowSeconds: 604_800)],
                fetchedAt: nowMs
            )
        )
        let first = await coordinator.selectAccount(providerId: "anthropic", model: claudeModel, sessionId: "s-pin", accounts: [accA, accB])
        #expect(first?.accountId == "acc-a")
        await coordinator.recordSuccess(providerId: "anthropic", accountId: "acc-a", sessionId: "s-pin", model: claudeModel)

        clock.advance(by: 15)
        let accAExhausted = ProviderAccountDescriptor(
            accountId: "acc-a",
            providerId: "anthropic",
            usage: OAuthUsageSnapshot(
                windows: [OAuthUsageWindow(window: .sevenDay, usedPercent: 100, resetsAt: nowMs + 86_400_000, windowSeconds: 604_800)],
                fetchedAt: nowMs + 15_000
            )
        )
        let second = await coordinator.selectAccount(providerId: "anthropic", model: claudeModel, sessionId: "s-pin", accounts: [accAExhausted, accB])
        #expect(second?.accountId == "acc-b")
    }

    @Test("Mixed-pool selection is strictly order-independent across all input permutations")
    func mixedPoolComparatorIsStrictTotalOrder() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let a = ProviderAccountDescriptor(
            accountId: "a-oauth-98",
            providerId: "anthropic",
            usage: OAuthUsageSnapshot(
                windows: [OAuthUsageWindow(window: .fiveHour, usedPercent: 2, resetsAt: nowMs + 1_000_000, windowSeconds: 18_000)],
                fetchedAt: nowMs
            )
        )
        let b = ProviderAccountDescriptor(accountId: "b-setup-token", providerId: "anthropic", usage: nil)
        let c = ProviderAccountDescriptor(
            accountId: "c-oauth-100",
            providerId: "anthropic",
            usage: OAuthUsageSnapshot(
                windows: [OAuthUsageWindow(window: .fiveHour, usedPercent: 0, resetsAt: nowMs + 2_000_000, windowSeconds: 18_000)],
                fetchedAt: nowMs
            )
        )
        let permutations: [[ProviderAccountDescriptor]] = [
            [a, b, c], [a, c, b], [b, a, c], [b, c, a], [c, a, b], [c, b, a],
        ]
        let winners = permutations.compactMap {
            AccountLoadBalancer.select(from: $0, modelId: claudeModel.id, now: now)?.accountId
        }
        #expect(Set(winners) == ["b-setup-token"])
    }

    @Test("hasAlternativeAccount ignores transient-cooled siblings and Tier C prefers non-exhausted transient accounts")
    func hasAlternativeExcludesTransientCooledAndTierCPrefersNonExhausted() async {
        let clock = MutableClock()
        let coordinator = SessionRouteCoordinator(now: { clock.now() })
        let now = clock.now()
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)

        let cooledExhausted = ProviderAccountDescriptor(
            accountId: "acc-exhausted",
            providerId: "anthropic",
            usage: OAuthUsageSnapshot(
                windows: [OAuthUsageWindow(window: .sevenDay, usedPercent: 100, resetsAt: nowMs + 86_400_000, windowSeconds: 604_800)],
                fetchedAt: nowMs
            ),
            cooldownUntil: now.addingTimeInterval(10),
            cooldownReason: "overloaded"
        )
        let cooledHealthy = ProviderAccountDescriptor(
            accountId: "acc-healthy",
            providerId: "anthropic",
            usage: OAuthUsageSnapshot(
                windows: [OAuthUsageWindow(window: .sevenDay, usedPercent: 10, resetsAt: nowMs + 86_400_000, windowSeconds: 604_800)],
                fetchedAt: nowMs
            ),
            cooldownUntil: now.addingTimeInterval(20),
            cooldownReason: "overloaded"
        )
        // hasAlternativeAccount must NOT treat already-cooled accounts as immediate failover targets.
        let hasAlt = await coordinator.hasAlternativeAccount(
            providerId: "anthropic",
            model: claudeModel,
            accounts: [cooledExhausted, cooledHealthy],
            excluding: ["acc-exhausted"]
        )
        #expect(hasAlt == false)

        // Tier C picks non-exhausted acc-healthy (20s) over exhausted acc-exhausted (10s).
        let picked = AccountLoadBalancer.select(
            from: [cooledExhausted, cooledHealthy],
            modelId: claudeModel.id,
            now: now
        )
        #expect(picked?.accountId == "acc-healthy")
    }

    @Test("applicableWindows matches colon-scoped limitID even without limitName and trims whitespace-only limitID")
    func applicableWindowsMatchesScopedSuffixWithoutLimitName() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let snap = OAuthUsageSnapshot(
            windows: [
                OAuthUsageWindow(window: .fiveHour, usedPercent: 10, resetsAt: nowMs + 3_600_000, windowSeconds: 18_000, limitID: "   "),
                OAuthUsageWindow(window: .secondary, usedPercent: 100, resetsAt: nowMs + 86_400_000, windowSeconds: 604_800, limitID: "anthropic:weekly:fable", limitName: nil),
            ],
            fetchedAt: nowMs
        )
        let fableWindows = AccountLoadBalancer.applicableWindows(for: snap, modelId: "claude-fable-5", now: now)
        #expect(fableWindows.count == 2)
        let opusWindows = AccountLoadBalancer.applicableWindows(for: snap, modelId: "claude-opus-4-8", now: now)
        #expect(opusWindows.count == 1)
    }

    @Test("All-auth-failed pool surfaces 401 credential_needs_relogin rather than 429 rate_limit_exceeded")
    func allAuthCooledPoolSurfacesCredentialNeedsRelogin() async {
        let source = ScriptedMultiAccountSource(
            descriptors: [
                "anthropic": [
                    ProviderAccountDescriptor(
                        accountId: "a1",
                        providerId: "anthropic",
                        cooldownUntil: Date().addingTimeInterval(60),
                        cooldownReason: "authentication_failed"
                    ),
                    ProviderAccountDescriptor(
                        accountId: "a2",
                        providerId: "anthropic",
                        status: .needsRelogin
                    ),
                ],
            ],
            creds: [:]
        )
        let manager = OAuthManager(source: source)
        let resolver = manager.resolver(for: "anthropic")

        do {
            _ = try await resolver(claudeModel, "sess-auth")
            Issue.record("Expected OAuthCredentialSourceError")
        } catch let err as OAuthCredentialSourceError {
            let pf = err.underlying as? ProviderFailure
            #expect(pf?.httpStatus == 401)
            #expect(pf?.providerCode == "credential_needs_relogin")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}
