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
        let chain = sessionChainFactory?(config)
        var effectiveConfig = config
        // When opening a `.native` session on an active chain without caller-
        // supplied messages, load the canonical `SessionStore` transcript
        // directly (zero synthetic handoff, zero extra tools). Ordinary pure
        // `.native` sessions with no prior file stay untouched and dormant.
        if let chain,
           effectiveConfig.initialMessages.isEmpty,
           let storedMessages = try? await chain.loadNativeContextMessages(),
           !storedMessages.isEmpty {
            effectiveConfig.initialMessages = storedMessages
        }
        let agent = try await agentFactory(effectiveConfig, model)
        return NativeAgentSession(
            agent: agent,
            modelResolver: modelResolver,
            sessionChain: chain,
            recordToSessionChain: true,
            onTurnStart: config.onTurnStart
        )
    }

    public func resumeSession(_ resume: RuntimeResumeConfig) async throws -> any RuntimeSession {
        var config = resume.config
        config.sessionId = resume.runtimeSessionId
        return try await openSession(config)
    }

    /// Wrap an already-constructed `Agent` directly without rebuilding it.
    /// Set `recordToSessionChain: false` when the host already attaches its own
    /// `SessionRecorder` to the same canonical `SessionStore` file.
    public func wrap(
        agent: Agent,
        sessionChain: RuntimeSessionChain? = nil,
        recordToSessionChain: Bool = true,
        onTurnStart: (@Sendable () async -> Void)? = nil
    ) -> NativeAgentSession {
        NativeAgentSession(
            agent: agent,
            modelResolver: modelResolver,
            sessionChain: sessionChain,
            recordToSessionChain: recordToSessionChain,
            onTurnStart: onTurnStart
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
                tools: config.tools,
                messages: config.initialMessages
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

    private let modelResolver: NativeModelResolver
    private let sessionChain: RuntimeSessionChain?
    private let recordToSessionChain: Bool
    private let onTurnStart: (@Sendable () async -> Void)?
    private let eventHub = RuntimeEventHub()
    private let state: NIOLockedValueBox<State>

    private struct State {
        var closed = false
        var unsubscribe: Unsubscribe?
        var accumulatedAssistantText = ""
    }

    public init(
        agent: Agent,
        modelResolver: @escaping NativeModelResolver = NativeAgentDriver.defaultModelResolver,
        sessionChain: RuntimeSessionChain? = nil,
        recordToSessionChain: Bool = true,
        onTurnStart: (@Sendable () async -> Void)? = nil
    ) {
        self.agent = agent
        self.modelResolver = modelResolver
        self.sessionChain = sessionChain
        self.recordToSessionChain = recordToSessionChain
        self.onTurnStart = onTurnStart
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
        eventHub.finish()
    }

    public var events: AsyncThrowingStream<RuntimeEvent, Error> {
        eventHub.makeStream()
    }

    public var runtimeSessionId: String {
        get async { agent.sessionId ?? "native" }
    }

    public var currentModel: String {
        get async { agent.state.model.id }
    }

    @discardableResult
    public func subscribe(_ handler: @escaping RuntimeEventListener) -> Unsubscribe {
        eventHub.subscribe(handler)
    }

    public func drainEvents() async {
        await eventHub.drainEvents()
    }

    public func sendPrompt(_ text: String, options: RuntimePromptOptions = RuntimePromptOptions()) async throws {
        guard !state.withLockedValue({ $0.closed }) else {
            throw RuntimeError.sessionClosed
        }
        if recordToSessionChain, let sessionChain, (try? await sessionChain.isActive()) == true {
            _ = try? await sessionChain.recordTurn(
                role: .user,
                text: text,
                runtimeId: .native,
                model: agent.state.model.id,
                cwd: agent.cwd ?? ""
            )
        }
        try await agent.prompt(text, images: options.images, audios: options.audios)
        await eventHub.drainEvents()
    }

    public func steer(_ text: String, options: RuntimePromptOptions = RuntimePromptOptions()) async throws {
        guard !state.withLockedValue({ $0.closed }) else {
            throw RuntimeError.sessionClosed
        }
        if recordToSessionChain, let sessionChain, (try? await sessionChain.isActive()) == true {
            _ = try? await sessionChain.recordTurn(
                role: .user,
                text: text,
                runtimeId: .native,
                model: agent.state.model.id,
                cwd: agent.cwd ?? ""
            )
        }
        if agent.state.isStreaming {
            if options.images.isEmpty && options.audios.isEmpty {
                agent.steer(text)
            } else {
                var blocks: [UserBlock] = [.text(TextContent(text: text))]
                for image in options.images { blocks.append(.image(image)) }
                for audio in options.audios { blocks.append(.audio(audio)) }
                agent.steer(UserMessage(content: blocks))
            }
        } else {
            try await agent.prompt(text, images: options.images, audios: options.audios)
            await eventHub.drainEvents()
        }
    }

    /// Queue a follow-up message that runs after the current agent run settles.
    public func followUp(_ text: String) async throws {
        guard !state.withLockedValue({ $0.closed }) else {
            throw RuntimeError.sessionClosed
        }
        agent.followUp(text)
    }

    /// Wait for the active agent run to settle back to idle and drain all
    /// emitted events.
    public func flush() async {
        await agent.waitForIdle()
        await eventHub.drainEvents()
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
        if let sessionChain, (try? await sessionChain.isActive()) == true {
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
        eventHub.finish()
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
        case .agentStart:
            state.withLockedValue { $0.accumulatedAssistantText = "" }
            if let onTurnStart {
                await onTurnStart()
            }
            await eventHub.emit(.turnStart)

        case .messageUpdate(_, let inner):
            switch inner {
            case .textDelta(_, let delta, _):
                state.withLockedValue { $0.accumulatedAssistantText += delta }
                await eventHub.emit(.textDelta(delta))
            case .thinkingDelta(_, let delta, _):
                await eventHub.emit(.thinkingDelta(delta))
            default:
                break
            }

        case .toolExecutionStart(let id, let name, let args):
            await eventHub.emit(.toolCallStart(id: id, name: name, arguments: args))

        case .toolExecutionEnd(let id, let name, let result, let isError):
            for block in result.content {
                if case .image(let image) = block {
                    await eventHub.emit(.imageOutput(image))
                }
            }
            await eventHub.emit(.toolCallEnd(id: id, name: name, result: result.content, isError: isError))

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

            if recordToSessionChain, let sessionChain, (try? await sessionChain.isActive()) == true {
                if let lastAssistant {
                    try? await sessionChain.recordMessage(
                        .assistant(lastAssistant),
                        cwd: agent.cwd ?? "",
                        model: lastAssistant.model,
                        provider: lastAssistant.provider
                    )
                } else if !finalText.isEmpty {
                    try? await sessionChain.recordTurn(
                        role: .assistant,
                        text: finalText,
                        runtimeId: .native,
                        model: agent.state.model.id,
                        cwd: agent.cwd ?? ""
                    )
                }
            }

            // Preserve the exact structured failure (if any) without fabricating
            // a generic `ProviderFailure` for synthetic `maxTurns` caps or plain
            // wire-encoded runtime error messages.
            let failure: ProviderFailure? = summary.reachedMaxTurns ? nil : lastAssistant?.failure
            let errorMessage = lastAssistant?.errorMessage
            let stopReason: StopReason = summary.finalStopReason
                ?? ((summary.reachedMaxTurns || failure != nil || errorMessage != nil) ? .error : .stop)

            let info = RuntimeTurnEndInfo(
                stopReason: stopReason,
                usage: summary.usage,
                cost: summary.cost,
                model: lastAssistant?.model ?? agent.state.model.id,
                finalText: finalText.isEmpty ? nil : finalText,
                failure: failure,
                errorMessage: errorMessage,
                reachedMaxTurns: summary.reachedMaxTurns,
                turns: summary.turns,
                durationMs: summary.durationMs,
                subagents: summary.subagents
            )
            await eventHub.emit(.turnEnd(info))
            // Fence active stream consumers before `Agent.finishRun()` marks
            // the agent idle or `sendPrompt(...)` returns.
            await eventHub.drainEvents()

        default:
            break
        }
    }
}
