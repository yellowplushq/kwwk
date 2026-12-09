import Foundation
import NIOConcurrencyHelpers
import Testing
@testable import KWWKAgent
@testable import KWWKAI
@testable import KWWKAuth

private actor FailoverAccountSource: MultiAccountCredentialSource {
    var descriptors: [ProviderAccountDescriptor]
    var creds: [String: OAuthCredentials]
    var rotatedOnRejection: [String: OAuthCredentials]
    var failRejectionFor: Set<String>
    var reportedCooldowns: [(providerId: String, accountId: String, reason: String)] = []

    init(
        descriptors: [ProviderAccountDescriptor],
        creds: [String: OAuthCredentials],
        rotatedOnRejection: [String: OAuthCredentials] = [:],
        failRejectionFor: Set<String> = []
    ) {
        self.descriptors = descriptors
        self.creds = creds
        self.rotatedOnRejection = rotatedOnRejection
        self.failRejectionFor = failRejectionFor
    }

    func providerIds() async -> [String] { ["anthropic"] }
    func credentials(for providerId: String) async throws -> OAuthCredentials? { creds["acc-1"] }
    func accounts(for providerId: String) async throws -> [ProviderAccountDescriptor] { descriptors }
    func credentials(for providerId: String, accountId: String) async throws -> OAuthCredentials? { creds[accountId] }

    func credentialsAfterRejection(
        of rejectedAccess: String,
        for providerId: String,
        accountId: String
    ) async throws -> OAuthCredentials? {
        if failRejectionFor.contains(accountId) {
            throw OAuthCredentialSourceError(
                providerId: providerId,
                underlying: OAuthError.expired(providerId: providerId)
            )
        }
        if let fresh = rotatedOnRejection[accountId], fresh.access != rejectedAccess {
            creds[accountId] = fresh
            return fresh
        }
        return nil
    }

    func reportRuntimeCooldown(
        providerId: String,
        accountId: String,
        until: Date,
        reason: String
    ) async {
        reportedCooldowns.append((providerId, accountId, reason))
    }
}

private actor TokenRecorder {
    var tokens: [String] = []
    func append(_ token: String) { tokens.append(token) }
}

@Suite("AgentLoop Multi-Account Failover")
struct MultiAccountFailoverTests {
    @Test("AgentLoop fails over to second account on quota exhaustion without waiting")
    func failsOverOnQuotaExhaustion() async throws {
        let source = FailoverAccountSource(
            descriptors: [
                ProviderAccountDescriptor(accountId: "acc-1", providerId: "anthropic", priority: 1),
                ProviderAccountDescriptor(accountId: "acc-2", providerId: "anthropic", priority: 0),
            ],
            creds: [
                "acc-1": OAuthCredentials(access: "token-1", refresh: "", expires: Int64.max),
                "acc-2": OAuthCredentials(access: "token-2", refresh: "", expires: Int64.max),
            ]
        )
        let coordinator = SessionRouteCoordinator()
        let manager = OAuthManager(source: source, routeCoordinator: coordinator)
        let model = Model(
            id: "claude-opus-4-8",
            api: "anthropic-messages",
            provider: "anthropic",
            promptCache: PromptCacheTTL(short: 300, long: 3600)
        )
        let recorder = TokenRecorder()

        let streamFn: StreamFn = { reqModel, _, options in
            let out = AssistantMessageStream()
            let token = options?.apiKey ?? ""
            Task {
                await recorder.append(token)
                if token == "token-1" {
                    let failure = ProviderFailure(
                        message: "usage limit reached",
                        httpStatus: 429,
                        providerCode: "usage_limit_reached",
                        resetsAt: Date().addingTimeInterval(3600).timeIntervalSince1970
                    )
                    let err = AssistantMessage.makeError(
                        api: reqModel.api,
                        model: reqModel,
                        text: failure.message,
                        failure: failure
                    )
                    out.push(.error(reason: .error, error: err))
                    out.end(err)
                } else {
                    let ok = AssistantMessage(
                        content: [.text(TextContent(text: "served by acc-2"))],
                        api: reqModel.api,
                        provider: reqModel.provider,
                        model: reqModel.id,
                        stopReason: .stop,
                        timestamp: Timestamp.now()
                    )
                    out.push(.start(partial: ok))
                    out.push(.done(reason: .stop, message: ok))
                    out.end(ok)
                }
            }
            return out
        }

        let agent = Agent(
            initialState: AgentInitialState(model: model),
            streamFn: streamFn,
            sessionId: "failover-sess-1"
        )
        agent.authResolver = manager.resolver(for: "anthropic")
        agent.routeCoordinator = coordinator

        let switchedEvents = NIOLockedValueBox<[(String?, String)]>([])
        _ = agent.subscribe { event, _ in
            if case .accountSwitched(_, let fromId, let toId, _) = event {
                switchedEvents.withLockedValue { $0.append((fromId, toId)) }
            }
        }

        try await agent.prompt("hello")
        let seenTokens = await recorder.tokens
        #expect(seenTokens == ["token-1", "token-2"])
        let switches = switchedEvents.withLockedValue { $0 }
        #expect(switches.count == 1)
        #expect(switches[0].0 == "acc-1")
        #expect(switches[0].1 == "acc-2")

        // Next turn in same session stays pinned to acc-2!
        try await agent.prompt("second turn")
        let seenAfter = await recorder.tokens
        #expect(seenAfter == ["token-1", "token-2", "token-2"])
    }

    @Test("401 from stale rotated token renews on same account without cooling down or failing over")
    func renewsStaleRotatedTokenOnSameAccountWithoutCooldown() async throws {
        let source = FailoverAccountSource(
            descriptors: [
                ProviderAccountDescriptor(accountId: "acc-1", providerId: "anthropic", priority: 1),
                ProviderAccountDescriptor(accountId: "acc-2", providerId: "anthropic", priority: 0),
            ],
            creds: [
                "acc-1": OAuthCredentials(access: "token-1-stale", refresh: "", expires: Int64.max),
                "acc-2": OAuthCredentials(access: "token-2-exhausted", refresh: "", expires: Int64.max),
            ],
            rotatedOnRejection: [
                "acc-1": OAuthCredentials(access: "token-1-fresh", refresh: "", expires: Int64.max),
            ]
        )
        let coordinator = SessionRouteCoordinator()
        let manager = OAuthManager(source: source, routeCoordinator: coordinator)
        let model = Model(
            id: "claude-opus-4-8",
            api: "anthropic-messages",
            provider: "anthropic",
            promptCache: PromptCacheTTL(short: 300, long: 3600)
        )
        let recorder = TokenRecorder()

        let streamFn: StreamFn = { reqModel, _, options in
            let out = AssistantMessageStream()
            let token = options?.apiKey ?? ""
            Task {
                await recorder.append(token)
                if token == "token-1-stale" {
                    let failure = ProviderFailure(
                        message: "Invalid bearer token",
                        httpStatus: 401,
                        providerCode: "authentication_error"
                    )
                    let err = AssistantMessage.makeError(
                        api: reqModel.api,
                        model: reqModel,
                        text: failure.message,
                        failure: failure
                    )
                    out.push(.error(reason: .error, error: err))
                    out.end(err)
                } else {
                    let ok = AssistantMessage(
                        content: [.text(TextContent(text: "served by \(token)"))],
                        api: reqModel.api,
                        provider: reqModel.provider,
                        model: reqModel.id,
                        stopReason: .stop,
                        timestamp: Timestamp.now()
                    )
                    out.push(.start(partial: ok))
                    out.push(.done(reason: .stop, message: ok))
                    out.end(ok)
                }
            }
            return out
        }

        let agent = Agent(
            initialState: AgentInitialState(model: model),
            streamFn: streamFn,
            sessionId: "stale-401-sess"
        )
        agent.authResolver = manager.resolver(for: "anthropic")
        agent.routeCoordinator = coordinator

        let switchedEvents = NIOLockedValueBox<[(String?, String)]>([])
        _ = agent.subscribe { event, _ in
            if case .accountSwitched(_, let fromId, let toId, _) = event {
                switchedEvents.withLockedValue { $0.append((fromId, toId)) }
            }
        }

        try await agent.prompt("hello")
        let seenTokens = await recorder.tokens
        #expect(seenTokens == ["token-1-stale", "token-1-fresh"])
        #expect(switchedEvents.withLockedValue { $0 }.isEmpty)
        #expect(await source.reportedCooldowns.isEmpty)
    }

    @Test("401 whose renewal fails permanently fails over to sibling account and cools down dead account")
    func failsOverWhen401RenewalFailsPermanently() async throws {
        let source = FailoverAccountSource(
            descriptors: [
                ProviderAccountDescriptor(accountId: "acc-1", providerId: "anthropic", priority: 1),
                ProviderAccountDescriptor(accountId: "acc-2", providerId: "anthropic", priority: 0),
            ],
            creds: [
                "acc-1": OAuthCredentials(access: "token-1-dead", refresh: "", expires: Int64.max),
                "acc-2": OAuthCredentials(access: "token-2-ok", refresh: "", expires: Int64.max),
            ],
            failRejectionFor: ["acc-1"]
        )
        let coordinator = SessionRouteCoordinator()
        let manager = OAuthManager(source: source, routeCoordinator: coordinator)
        let model = Model(
            id: "claude-opus-4-8",
            api: "anthropic-messages",
            provider: "anthropic",
            promptCache: PromptCacheTTL(short: 300, long: 3600)
        )
        let recorder = TokenRecorder()

        let streamFn: StreamFn = { reqModel, _, options in
            let out = AssistantMessageStream()
            let token = options?.apiKey ?? ""
            Task {
                await recorder.append(token)
                if token == "token-1-dead" {
                    let failure = ProviderFailure(
                        message: "Invalid bearer token",
                        httpStatus: 401,
                        providerCode: "authentication_error"
                    )
                    let err = AssistantMessage.makeError(
                        api: reqModel.api,
                        model: reqModel,
                        text: failure.message,
                        failure: failure
                    )
                    out.push(.error(reason: .error, error: err))
                    out.end(err)
                } else {
                    let ok = AssistantMessage(
                        content: [.text(TextContent(text: "served by acc-2"))],
                        api: reqModel.api,
                        provider: reqModel.provider,
                        model: reqModel.id,
                        stopReason: .stop,
                        timestamp: Timestamp.now()
                    )
                    out.push(.start(partial: ok))
                    out.push(.done(reason: .stop, message: ok))
                    out.end(ok)
                }
            }
            return out
        }

        let agent = Agent(
            initialState: AgentInitialState(model: model),
            streamFn: streamFn,
            sessionId: "dead-401-sess"
        )
        agent.authResolver = manager.resolver(for: "anthropic")
        agent.routeCoordinator = coordinator

        let switchedEvents = NIOLockedValueBox<[(String?, String)]>([])
        _ = agent.subscribe { event, _ in
            if case .accountSwitched(_, let fromId, let toId, _) = event {
                switchedEvents.withLockedValue { $0.append((fromId, toId)) }
            }
        }

        try await agent.prompt("hello")
        let seenTokens = await recorder.tokens
        #expect(seenTokens == ["token-1-dead", "token-2-ok"])
        let switches = switchedEvents.withLockedValue { $0 }
        #expect(switches.count == 1)
        #expect(switches[0].0 == "acc-1")
        #expect(switches[0].1 == "acc-2")
        let cooldowns = await source.reportedCooldowns
        #expect(cooldowns.count == 1)
        #expect(cooldowns[0].accountId == "acc-1")
        #expect(cooldowns[0].reason == "authentication_failed")
    }

    @Test("Two accounts both returning 529 fail over once, back off, and rotate back to earliest-expiring account without self-escalating")
    func twoAccountsBoth529RotateCleanlyAfterBackoff() async throws {
        let source = FailoverAccountSource(
            descriptors: [
                ProviderAccountDescriptor(accountId: "acc-1", providerId: "anthropic"),
                ProviderAccountDescriptor(accountId: "acc-2", providerId: "anthropic"),
            ],
            creds: [
                "acc-1": OAuthCredentials(access: "tok-1", refresh: "", expires: Int64.max),
                "acc-2": OAuthCredentials(access: "tok-2", refresh: "", expires: Int64.max),
            ]
        )
        let coordinator = SessionRouteCoordinator()
        let manager = OAuthManager(source: source, routeCoordinator: coordinator)
        let model = Model(
            id: "claude-opus-4-8",
            api: "anthropic-messages",
            provider: "anthropic",
            promptCache: PromptCacheTTL(short: 300, long: 3600)
        )
        let recorder = TokenRecorder()
        let calls = NIOLockedValueBox<Int>(0)

        let streamFn: StreamFn = { reqModel, _, options in
            let out = AssistantMessageStream()
            let token = options?.apiKey ?? ""
            let callNum = calls.withLockedValue { count -> Int in
                count += 1
                return count
            }
            Task {
                await recorder.append(token)
                // First two calls (acc-1, then acc-2) return 529 overloaded;
                // third call (after short backoff re-resolve) succeeds!
                if callNum <= 2 {
                    let failure = ProviderFailure(
                        message: "Overloaded",
                        httpStatus: 529,
                        providerCode: "overloaded_error"
                    )
                    let err = AssistantMessage.makeError(
                        api: reqModel.api,
                        model: reqModel,
                        text: failure.message,
                        failure: failure
                    )
                    out.push(.error(reason: .error, error: err))
                    out.end(err)
                } else {
                    let ok = AssistantMessage(
                        content: [.text(TextContent(text: "recovered"))],
                        api: reqModel.api,
                        provider: reqModel.provider,
                        model: reqModel.id,
                        stopReason: .stop,
                        timestamp: Timestamp.now()
                    )
                    out.push(.start(partial: ok))
                    out.push(.done(reason: .stop, message: ok))
                    out.end(ok)
                }
            }
            return out
        }

        let agent = Agent(
            initialState: AgentInitialState(model: model),
            streamFn: streamFn,
            sessionId: "dual-529-sess",
            maxRetryDelayMs: 20
        )
        agent.retryBaseDelayMs = 10
        agent.authResolver = manager.resolver(for: "anthropic")
        agent.routeCoordinator = coordinator

        try await agent.prompt("hello")
        let seenTokens = await recorder.tokens
        // Attempt 1: tok-1 (529) -> 0ms failover to tok-2 (529) -> backoff -> re-resolve picks earliest-expiring tok-1 -> success!
        #expect(seenTokens == ["tok-1", "tok-2", "tok-1"])
        let cooldowns = await source.reportedCooldowns
        // Each account cooled down at most once (no double-escalation on acc-2).
        #expect(cooldowns.count == 2)
        #expect(cooldowns[0].accountId == "acc-1")
        #expect(cooldowns[1].accountId == "acc-2")
    }
}
