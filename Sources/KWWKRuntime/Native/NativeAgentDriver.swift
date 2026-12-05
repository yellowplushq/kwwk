import Foundation
import KWWKAgent
import KWWKAI
import NIOConcurrencyHelpers

/// Resolves a model identifier string to a `KWWKAI.Model` for `NativeAgentDriver`.
public typealias NativeModelResolver = @Sendable (_ modelId: String) async throws -> Model

/// Factory creating an underlying `KWWKAgent.Agent` for a `RuntimeSessionConfig`.
public typealias NativeAgentFactory = @Sendable (_ config: RuntimeSessionConfig, _ model: Model) async throws -> Agent

/// `RuntimeDriver` wrapping the in-process `KWWKAgent.Agent` transparently.
public final class NativeAgentDriver: RuntimeDriver {
    public let id: RuntimeIdentifier = .native
    public let capabilities = RuntimeCapabilities(
        supportsInTurnSteer: true,
        supportsNativeModelSwitch: true,
        supportsLoadSession: true,
        supportsImages: true,
        supportsUsageQuery: false,
        supportsAuth: false
    )

    private let modelResolver: NativeModelResolver
    private let agentFactory: NativeAgentFactory
    private let sessionChainFactory: (@Sendable (RuntimeSessionConfig) -> RuntimeSessionChain?)?

    public init(
        modelResolver: @escaping NativeModelResolver = NativeAgentDriver.defaultModelResolver,
        agentFactory: @escaping NativeAgentFactory = NativeAgentDriver.defaultAgentFactory,
        sessionChainFactory: (@Sendable (RuntimeSessionConfig) -> RuntimeSessionChain?)? = nil
    ) {
        self.modelResolver = modelResolver
        self.agentFactory = agentFactory
        self.sessionChainFactory = sessionChainFactory
    }

    public func isAvailable() async -> Bool { true }

    public func openSession(_ config: RuntimeSessionConfig) async throws -> any RuntimeSession {
        let model = try await modelResolver(config.model)
        let agent = try await agentFactory(config, model)
        let chain = sessionChainFactory?(config)
        let session = NativeAgentSession(
            agent: agent,
            modelResolver: modelResolver,
            sessionChain: chain
        )
        if let chain {
            _ = try? await chain.rollSegment(
                runtimeId: .native,
                runtimeSessionId: agent.sessionId ?? config.sessionId,
                model: model.id
            )
        }
        return session
    }

    public func resumeSession(_ resume: RuntimeResumeConfig) async throws -> any RuntimeSession {
        var config = resume.config
        config.sessionId = resume.runtimeSessionId
        return try await openSession(config)
    }

    /// Wrap an already-constructed `Agent` directly without rebuilding it.
    public func wrap(
        agent: Agent,
        sessionChain: RuntimeSessionChain? = nil
    ) -> NativeAgentSession {
        NativeAgentSession(
            agent: agent,
            modelResolver: modelResolver,
            sessionChain: sessionChain
        )
    }

    public static let defaultModelResolver: NativeModelResolver = { modelId in
        if let exact = ModelsCatalog.all.first(where: { $0.id == modelId }) {
            return exact
        }
        if let slash = modelId.firstIndex(of: "/") {
            let provider = String(modelId[..<slash])
            let id = String(modelId[modelId.index(after: slash)...])
            if let matched = ModelsCatalog.model(provider: provider, id: id) {
                return matched
            }
        }
        throw RuntimeError.unavailable(runtime: "native", reason: "Unknown model '\(modelId)'")
    }

    public static let defaultAgentFactory: NativeAgentFactory = { config, model in
        let prompt = [config.systemPrompt, config.systemPromptAppend]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        return Agent(options: AgentOptions(
            initialState: AgentInitialState(
                systemPrompt: prompt,
                model: model,
                tools: config.tools
            ),
            sessionId: config.sessionId,
            cwd: config.cwd
        ))
    }
}

/// `RuntimeSession` backed by `KWWKAgent.Agent`.
public final class NativeAgentSession: RuntimeSession {
    public let runtimeId: RuntimeIdentifier = .native
    public let agent: Agent
    public let events: AsyncThrowingStream<RuntimeEvent, Error>

    private let modelResolver: NativeModelResolver
    private let sessionChain: RuntimeSessionChain?
    private let continuation: AsyncThrowingStream<RuntimeEvent, Error>.Continuation
    private let state: NIOLockedValueBox<State>

    private struct State {
        var closed = false
        var unsubscribe: Unsubscribe?
        var accumulatedAssistantText = ""
    }

    public init(
        agent: Agent,
        modelResolver: @escaping NativeModelResolver = NativeAgentDriver.defaultModelResolver,
        sessionChain: RuntimeSessionChain? = nil
    ) {
        self.agent = agent
        self.modelResolver = modelResolver
        self.sessionChain = sessionChain
        let (stream, continuation) = AsyncThrowingStream<RuntimeEvent, Error>.makeStream()
        self.events = stream
        self.continuation = continuation
        self.state = NIOLockedValueBox(State())

        let unsubscribe = agent.subscribe { [weak self] event, _ in
            await self?.handleAgentEvent(event)
        }
        self.state.withLockedValue { $0.unsubscribe = unsubscribe }
    }

    deinit {
        let unsubscribe = state.withLockedValue { state -> Unsubscribe? in
            let fn = state.unsubscribe
            state.unsubscribe = nil
            return fn
        }
        unsubscribe?()
        continuation.finish()
    }

    public var runtimeSessionId: String {
        get async { agent.sessionId ?? "native" }
    }

    public var currentModel: String {
        get async { agent.state.model.id }
    }

    public func sendPrompt(_ text: String, options: RuntimePromptOptions = RuntimePromptOptions()) async throws {
        guard !state.withLockedValue({ $0.closed }) else {
            throw RuntimeError.sessionClosed
        }
        if let sessionChain {
            _ = try? await sessionChain.recordTurn(
                role: .user,
                text: text,
                runtimeId: .native,
                model: agent.state.model.id
            )
        }
        try await agent.prompt(text, images: options.images)
    }

    public func steer(_ text: String) async throws {
        guard !state.withLockedValue({ $0.closed }) else {
            throw RuntimeError.sessionClosed
        }
        if let sessionChain {
            _ = try? await sessionChain.recordTurn(
                role: .user,
                text: text,
                runtimeId: .native,
                model: agent.state.model.id
            )
        }
        if agent.state.isStreaming {
            agent.steer(text)
        } else {
            try await agent.prompt(text)
        }
    }

    /// Queue a follow-up message that runs after the current agent run settles.
    public func followUp(_ text: String) async throws {
        guard !state.withLockedValue({ $0.closed }) else {
            throw RuntimeError.sessionClosed
        }
        agent.followUp(text)
    }

    /// Wait for the active agent run to settle back to idle.
    public func flush() async {
        await agent.waitForIdle()
    }

    /// Trigger manual context compaction on the underlying native `Agent`.
    @discardableResult
    public func compact(
        config: AgentContextCompactionConfig = .init(),
        targetTokens: Int? = nil
    ) async -> AgentContextCompactionOutcome {
        await AgentContextCompactor.compactAgent(
            agent: agent,
            sessionId: agent.sessionId,
            config: config,
            targetTokens: targetTokens
        )
    }

    public func setModel(_ model: String) async throws {
        guard !state.withLockedValue({ $0.closed }) else {
            throw RuntimeError.sessionClosed
        }
        let resolved = try await modelResolver(model)
        agent.state.model = resolved
        if let sessionChain {
            _ = try? await sessionChain.updateActiveModel(resolved.id)
        }
    }

    public func abort() async {
        agent.abort()
    }

    public func close() async {
        let unsubscribe = state.withLockedValue { state -> Unsubscribe? in
            if state.closed { return nil }
            state.closed = true
            let fn = state.unsubscribe
            state.unsubscribe = nil
            return fn
        }
        unsubscribe?()
        await agent.closeSession()
        continuation.finish()
    }

    public func idleCheck() async -> RuntimeIdleState {
        let isStreaming = agent.state.isStreaming
        let pendingTools = agent.state.pendingToolCalls.count
        let hasQueued = agent.hasQueuedMessages()
        return RuntimeIdleState(
            isIdle: !isStreaming && pendingTools == 0 && !hasQueued,
            isStreaming: isStreaming,
            pendingToolCalls: pendingTools,
            stopHookIdle: nil,
            detail: hasQueued ? "queued_messages_pending" : nil
        )
    }

    // MARK: - Event bridging

    private func handleAgentEvent(_ event: AgentEvent) async {
        switch event {
        case .turnStart:
            state.withLockedValue { $0.accumulatedAssistantText = "" }
            continuation.yield(.turnStart)

        case .messageUpdate(_, let inner):
            switch inner {
            case .textDelta(_, let delta, _):
                state.withLockedValue { $0.accumulatedAssistantText += delta }
                continuation.yield(.textDelta(delta))
            case .thinkingDelta(_, let delta, _):
                continuation.yield(.thinkingDelta(delta))
            default:
                break
            }

        case .toolExecutionStart(let id, let name, let args):
            continuation.yield(.toolCallStart(id: id, name: name, arguments: args))

        case .toolExecutionEnd(let id, let name, let result, let isError):
            for block in result.content {
                if case .image(let image) = block {
                    continuation.yield(.imageOutput(image))
                }
            }
            continuation.yield(.toolCallEnd(id: id, name: name, result: result.content, isError: isError))

        case .agentEnd(let messages, let summary):
            let lastAssistant: AssistantMessage? = messages.reversed().compactMap { msg in
                if case .assistant(let assistant) = msg { return assistant }
                return nil
            }.first

            let finalText: String
            if let lastAssistant {
                let joined = lastAssistant.content.compactMap { block -> String? in
                    if case .text(let t) = block { return t.text }
                    return nil
                }.joined()
                finalText = joined.isEmpty ? state.withLockedValue({ $0.accumulatedAssistantText }) : joined
            } else {
                finalText = state.withLockedValue { $0.accumulatedAssistantText }
            }

            let noticeFailure = RuntimeNoticeFailureClassifier.classify(finalText)
            if let noticeFailure {
                continuation.yield(.noticeFailure(noticeFailure))
            }

            if let sessionChain, !finalText.isEmpty {
                _ = try? await sessionChain.recordTurn(
                    role: .assistant,
                    text: finalText,
                    runtimeId: .native,
                    model: lastAssistant?.model ?? agent.state.model.id
                )
            }

            let failure = noticeFailure ?? lastAssistant?.providerFailure
            let info = RuntimeTurnEndInfo(
                stopReason: summary.finalStopReason ?? (failure != nil ? .error : .stop),
                usage: summary.usage,
                cost: summary.cost,
                model: lastAssistant?.model ?? agent.state.model.id,
                finalText: finalText.isEmpty ? nil : finalText,
                failure: failure
            )
            continuation.yield(.turnEnd(info))

        default:
            break
        }
    }
}
