import Foundation
import NIOConcurrencyHelpers
import Testing
@testable import KWWKAgent
@testable import KWWKAI
@testable import KWWKAuth

private actor FailoverAccountSource: MultiAccountCredentialSource {
    var descriptors: [ProviderAccountDescriptor]
    var creds: [String: OAuthCredentials]

    init(descriptors: [ProviderAccountDescriptor], creds: [String: OAuthCredentials]) {
        self.descriptors = descriptors
        self.creds = creds
    }

    func providerIds() async -> [String] { ["anthropic"] }
    func credentials(for providerId: String) async throws -> OAuthCredentials? { creds["acc-1"] }
    func accounts(for providerId: String) async throws -> [ProviderAccountDescriptor] { descriptors }
    func credentials(for providerId: String, accountId: String) async throws -> OAuthCredentials? { creds[accountId] }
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
}
