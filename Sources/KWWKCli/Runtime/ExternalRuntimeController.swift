import Foundation
import KWWKAI
import KWWKAgent
import KWWKMCP
import KWWKRuntime

/// Bridges an active external `KWWKRuntime` session (`agy`, `claude-code`,
/// `codex`) into `CodingTUI`'s transcript renderer, status bar, prompt
/// submission, mid-turn steering, abort handling, model switching, and
/// cross-runtime `RuntimeSessionChain` continuity.
@MainActor
final class ExternalRuntimeController {
    typealias DriverFactory = @Sendable (RuntimeIdentifier, String?) -> any RuntimeDriver
    typealias EnsureAgyInstalledFn = @Sendable (@escaping @Sendable (String) -> Void) async throws -> String
    typealias AgyAuthStatusFn = @Sendable () async -> AgyAuthStatus
    typealias AgyModelListFn = @Sendable (String?) async -> [AgyModelDescriptor]

    private(set) var activeRuntime: RuntimeIdentifier = .native
    private(set) var activeSession: (any RuntimeSession)?
    private(set) var currentModel: String = ""
    private(set) var isStreaming: Bool = false
    private(set) var isSwitching: Bool = false
    private(set) var queuedSteers: [String] = []
    private(set) var resolvedAgyBinary: String?
    private(set) var sessionChain: RuntimeSessionChain

    private var activeSessionToken: UInt64 = 0
    private var eventUnsubscribe: Unsubscribe?
    private var activePromptTask: Task<Void, Never>?
    private var pendingChainRecordTask: Task<Void, Never>?

    // Per-turn synthetic assistant state for bridging `RuntimeEvent` into `TranscriptRenderer`.
    private var turnText = ""
    private var turnThinking = ""
    private var turnThinkingOpen = false
    private var turnTextStarted = false
    private var turnThinkingBlockIndex: Int?
    private var turnTextBlockIndex: Int?
    private var nextContentIndex = 0
    private var turnErrorMessage: String?
    private var turnFailure: ProviderFailure?
    private var turnAssistantOpen = false

    private let cwd: String
    private let driverFactory: DriverFactory
    private let ensureAgyInstalled: EnsureAgyInstalledFn
    private let agyAuthStatus: AgyAuthStatusFn
    private let agyModelList: AgyModelListFn

    var isExternalActive: Bool {
        activeRuntime != .native
    }

    init(
        cwd: String,
        sessionDirectory: URL,
        sessionId: String,
        driverFactory: @escaping DriverFactory = ExternalRuntimeController.defaultDriverFactory,
        ensureAgyInstalled: @escaping EnsureAgyInstalledFn = ExternalRuntimeController.defaultEnsureAgyInstalled,
        agyAuthStatus: @escaping AgyAuthStatusFn = ExternalRuntimeController.defaultAgyAuthStatus,
        agyModelList: @escaping AgyModelListFn = ExternalRuntimeController.defaultAgyModelList
    ) {
        self.cwd = cwd
        self.sessionChain = RuntimeSessionChain(directory: sessionDirectory, sessionId: sessionId)
        self.driverFactory = driverFactory
        self.ensureAgyInstalled = ensureAgyInstalled
        self.agyAuthStatus = agyAuthStatus
        self.agyModelList = agyModelList
    }

    /// Rebind the session chain when `/new` or `/resume` rotates the session id.
    func resetSessionChain(sessionDirectory: URL, sessionId: String) {
        sessionChain = RuntimeSessionChain(directory: sessionDirectory, sessionId: sessionId)
    }

    /// Close any active external session and switch back to `.native` (used by
    /// `/logout agy` so no live subprocess remains attached to deleted credentials).
    func disconnectToNative(nativeAgent: Agent) async {
        await flushPendingChainRecords()
        await closeOutgoingSession()
        activeRuntime = .native
        currentModel = nativeAgent.state.model.id
        if !nativeAgent.state.tools.contains(where: { $0.name == SessionHistoryTool.toolName }),
           let historyTool = try? await sessionChain.makeSessionHistoryAgentToolIfNeeded() {
            var updated = nativeAgent.state.tools
            updated.append(historyTool)
            nativeAgent.state.tools = updated
        }
        if (try? await sessionChain.isActive()) == true {
            _ = try? await sessionChain.rollSegment(
                runtimeId: .native,
                runtimeSessionId: nativeAgent.sessionId ?? sessionChain.sessionId,
                model: nativeAgent.state.model.id
            )
        }
    }

    /// Close any active external session and switch back to `.native` before
    /// `/resume` restores a persisted native transcript.
    func resetForResumedNativeSession(
        sessionDirectory: URL,
        sessionId: String,
        nativeModelId: String
    ) async {
        await flushPendingChainRecords()
        await closeOutgoingSession()
        activeRuntime = .native
        currentModel = nativeModelId
        sessionChain = RuntimeSessionChain(directory: sessionDirectory, sessionId: sessionId)
    }

    /// Close any active external session, rebind `sessionChain` to `sessionId`,
    /// and if an external runtime was active, open a fresh session on that
    /// runtime. Returns an error notice when reopening fails (leaving `.native`
    /// active with `activeSession == nil`), or `nil` on success.
    func resetForNewSession(
        sessionDirectory: URL,
        sessionId: String,
        nativeAgent: Agent,
        hostTools: [AgentTool],
        onEvent: @escaping @MainActor (RuntimeEvent) -> Void,
        onStatus: @escaping @MainActor (String) -> Void
    ) async -> String? {
        await flushPendingChainRecords()
        let wasRuntime = activeRuntime
        let previousModel = currentModel
        await closeOutgoingSession()
        activeRuntime = .native
        currentModel = nativeAgent.state.model.id
        sessionChain = RuntimeSessionChain(directory: sessionDirectory, sessionId: sessionId)

        guard wasRuntime != .native else { return nil }
        do {
            _ = try await switchRuntime(
                to: wasRuntime,
                model: previousModel.isEmpty ? nil : previousModel,
                nativeAgent: nativeAgent,
                hostTools: hostTools,
                onEvent: onEvent,
                onStatus: onStatus
            )
            return nil
        } catch {
            activeRuntime = .native
            activeSession = nil
            currentModel = nativeAgent.state.model.id
            return "failed to reopen \(wasRuntime.rawValue) for new session (\(error.displayDescription)) — switched back to native"
        }
    }

    /// Record a native TUI user prompt or steer into `sessionChain` when a
    /// cross-runtime chain is already active (preserving zero-footprint for
    /// native-only sessions).
    func recordNativeUserTurnIfChainActive(text: String, model: String) {
        guard !isExternalActive, !text.isEmpty else { return }
        enqueueChainRecord(role: .user, text: text, runtimeId: .native, model: model, onlyIfActive: true)
    }

    /// Record the final native assistant text on `.agentEnd` into `sessionChain`
    /// when a cross-runtime chain is already active.
    func recordNativeAssistantTurnIfChainActive(messages: [Message], fallbackModel: String) {
        guard !isExternalActive else { return }
        guard let lastAssistant = messages.reversed().compactMap({ msg -> AssistantMessage? in
            if case .assistant(let assistant) = msg { return assistant }
            return nil
        }).first else { return }
        let finalText = lastAssistant.content.compactMap { block -> String? in
            if case .text(let t) = block { return t.text }
            return nil
        }.joined()
        guard !finalText.isEmpty else { return }
        let model = lastAssistant.model.isEmpty ? fallbackModel : lastAssistant.model
        enqueueChainRecord(role: .assistant, text: finalText, runtimeId: .native, model: model, onlyIfActive: true)
    }

    /// Wait for any in-flight `RuntimeSessionChain.recordTurn` writes to finish.
    func flushPendingChainRecords() async {
        let pending = pendingChainRecordTask
        await pending?.value
    }

    /// Human-friendly display name for a runtime identifier.
    static func displayName(for runtime: RuntimeIdentifier) -> String {
        switch runtime {
        case .native: return "Native (kwwk)"
        case .agy: return "Antigravity CLI (agy)"
        case .claudeCode: return "Claude Code CLI (claude)"
        case .codex: return "Codex CLI (codex)"
        default: return runtime.rawValue
        }
    }

    /// Parse a user-supplied runtime name (from `/runtime <name>`).
    static func parseRuntime(_ raw: String) -> RuntimeIdentifier? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "native", "kwwk": return .native
        case "agy", "antigravity": return .agy
        case "claude-code", "claude": return .claudeCode
        case "codex": return .codex
        default: return nil
        }
    }

    /// Switch the active TUI runtime (`native`, `agy`, `claude-code`, or `codex`),
    /// preserving cross-runtime conversation history via `RuntimeSessionChain`.
    @discardableResult
    func switchRuntime(
        to target: RuntimeIdentifier,
        model: String? = nil,
        nativeAgent: Agent,
        hostTools: [AgentTool],
        onEvent: @escaping @MainActor (RuntimeEvent) -> Void,
        onStatus: @escaping @MainActor (String) -> Void
    ) async throws -> Bool {
        guard !isSwitching else {
            throw RuntimeError.invalidState("Runtime switch already in progress")
        }
        guard !isStreaming && !nativeAgent.state.isStreaming else {
            throw RuntimeError.invalidState("Stop the active turn (Esc) before switching runtimes")
        }

        if target == activeRuntime, (target == .native || activeSession != nil) {
            if let model, !model.isEmpty, target != .native {
                try await setModel(model)
            }
            return false
        }

        isSwitching = true
        defer { isSwitching = false }

        await flushPendingChainRecords()

        if target == .native {
            await closeOutgoingSession()
            activeRuntime = .native
            currentModel = nativeAgent.state.model.id
            // Expose `session_history` on the native agent if prior cross-runtime
            // turns exist so it can inspect what happened in the external runtime.
            if !nativeAgent.state.tools.contains(where: { $0.name == SessionHistoryTool.toolName }),
               let historyTool = try? await sessionChain.makeSessionHistoryAgentToolIfNeeded() {
                var updated = nativeAgent.state.tools
                updated.append(historyTool)
                nativeAgent.state.tools = updated
            }
            if (try? await sessionChain.isActive()) == true {
                _ = try? await sessionChain.rollSegment(
                    runtimeId: .native,
                    runtimeSessionId: nativeAgent.sessionId ?? sessionChain.sessionId,
                    model: nativeAgent.state.model.id
                )
            }
            return true
        }

        // Validate target availability BEFORE tearing down any live outgoing session.
        var binaryOverride: String?
        var agyUnauthenticated = false
        if target == .agy {
            let resolved = try await ensureAgyInstalled { progress in
                Task { @MainActor in
                    onStatus(progress)
                }
            }
            resolvedAgyBinary = resolved
            binaryOverride = resolved

            let auth = await agyAuthStatus()
            agyUnauthenticated = !auth.isAuthenticated
        }

        if agyUnauthenticated {
            await closeOutgoingSession()
            activeRuntime = .agy
            currentModel = model ?? ""
            onStatus("agy is installed, but not signed in yet — run /login and pick Antigravity CLI (agy)")
            return true
        }

        let driver = driverFactory(target, binaryOverride)
        guard await driver.isAvailable() else {
            throw RuntimeError.unavailable(
                runtime: target.rawValue,
                reason: "CLI executable for '\(target.rawValue)' was not found on PATH"
            )
        }

        // Switching from `.native` (or cold start) to an external runtime:
        // lazily seed bounded kept turns from native messages if any exist.
        let wasNative = activeRuntime == .native

        // Tear down the outgoing session and reset to `.native` before opening
        // the replacement so an `openSession` failure never leaves a stale
        // `activeRuntime != .native` with `activeSession == nil`.
        await closeOutgoingSession()
        activeRuntime = .native
        currentModel = nativeAgent.state.model.id

        if wasNative {
            let existingKept = (try? await sessionChain.keptTranscript.count()) ?? 0
            if existingKept == 0 && !nativeAgent.state.messages.isEmpty {
                _ = try? await sessionChain.seedFromNativeMessages(
                    nativeAgent.state.messages,
                    runtimeSessionId: nativeAgent.sessionId,
                    model: nativeAgent.state.model.id,
                    recordNativeSegmentIfEmpty: true
                )
            }
        }

        var sessionTools = hostTools
        if let historyTool = try? await sessionChain.makeSessionHistoryAgentToolIfNeeded(),
           !sessionTools.contains(where: { $0.name == historyTool.name }) {
            sessionTools.append(historyTool)
        }

        let requestedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let config = RuntimeSessionConfig(
            sessionId: sessionChain.sessionId,
            cwd: cwd,
            model: requestedModel,
            tools: sessionTools
        )

        let session = try await driver.openSession(config)
        let sessionModel = await session.currentModel
        let runtimeSid = await session.runtimeSessionId

        activeRuntime = target
        activeSession = session
        currentModel = sessionModel.isEmpty ? requestedModel : sessionModel
        activeSessionToken &+= 1
        let sessionToken = activeSessionToken

        let deliverEvent: @MainActor @Sendable (RuntimeEvent) -> Void = { [weak self] event in
            guard let self, self.activeSessionToken == sessionToken else { return }
            onEvent(event)
        }
        eventUnsubscribe = session.subscribe { event in
            await deliverEvent(event)
        }

        _ = try? await sessionChain.rollSegment(
            runtimeId: target,
            runtimeSessionId: runtimeSid,
            model: currentModel
        )
        return true
    }

    /// Reconnect `agy` immediately after `/login` completes when the user launched
    /// with `--runtime agy` (or switched to `agy`) while unauthenticated.
    func reconnectAfterAgyLogin(
        nativeAgent: Agent,
        hostTools: [AgentTool],
        onEvent: @escaping @MainActor (RuntimeEvent) -> Void,
        onStatus: @escaping @MainActor (String) -> Void
    ) async throws {
        guard activeRuntime == .agy, activeSession == nil else { return }
        // Force a fresh open now that credentials exist on disk.
        let desiredModel = currentModel
        activeRuntime = .native
        _ = try await switchRuntime(
            to: .agy,
            model: desiredModel.isEmpty ? nil : desiredModel,
            nativeAgent: nativeAgent,
            hostTools: hostTools,
            onEvent: onEvent,
            onStatus: onStatus
        )
    }

    /// Submit a prompt or mid-turn steer to the active external session.
    func submit(
        text: String,
        images: [ImageContent],
        renderer: TranscriptRenderer,
        onUpdateUI: @escaping @MainActor () -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        guard let session = activeSession else {
            if activeRuntime == .agy {
                onError("Antigravity CLI (agy) is not signed in — run /login and choose Antigravity CLI (agy)")
            } else {
                onError("No active \(activeRuntime.rawValue) session — run /runtime \(activeRuntime.rawValue) to connect")
            }
            return
        }

        // Render the user message bar identically to native mode.
        var blocks: [UserBlock] = [.text(TextContent(text: text))]
        blocks.append(contentsOf: images.map(UserBlock.image))
        renderer.apply(.messageStart(message: .user(UserMessage(content: blocks))))

        let runtime = activeRuntime
        let model = currentModel

        if isStreaming {
            queuedSteers.append(text)
            onUpdateUI()
            enqueueChainRecord(role: .user, text: text, runtimeId: runtime, model: model, onlyIfActive: false)
            Task.detached {
                do {
                    try await session.steer(text)
                } catch {
                    await MainActor.run {
                        onError(error.displayDescription)
                    }
                }
            }
            return
        }

        isStreaming = true
        onUpdateUI()
        enqueueChainRecord(role: .user, text: text, runtimeId: runtime, model: model, onlyIfActive: false)
        let handlePromptError: @MainActor @Sendable (String) -> Void = { [weak self] message in
            self?.isStreaming = false
            self?.queuedSteers.removeAll()
            onError(message)
        }
        activePromptTask = Task.detached {
            do {
                try await session.sendPrompt(text, options: RuntimePromptOptions(images: images))
            } catch {
                await handlePromptError(error.displayDescription)
            }
        }
    }

    /// Abort the active external turn.
    func abort() async {
        queuedSteers.removeAll()
        await activeSession?.abort()
    }

    /// Switch the model on the live external session.
    func setModel(_ modelId: String) async throws {
        guard let session = activeSession else {
            currentModel = modelId
            return
        }
        try await session.setModel(modelId)
        currentModel = modelId
        _ = try? await sessionChain.updateActiveModel(modelId)
    }

    /// Discover selectable models for the active external runtime.
    func availableModels() async -> [AgyModelDescriptor] {
        switch activeRuntime {
        case .agy:
            return await agyModelList(resolvedAgyBinary)
        case .claudeCode:
            return [
                AgyModelDescriptor(id: "claude-opus-4-8", displayName: "Claude Opus 4.8"),
                AgyModelDescriptor(id: "claude-sonnet-5", displayName: "Claude Sonnet 5"),
                AgyModelDescriptor(id: "claude-haiku-4-5", displayName: "Claude Haiku 4.5"),
            ]
        case .codex:
            return [
                AgyModelDescriptor(id: "gpt-5.4", displayName: "GPT-5.4"),
                AgyModelDescriptor(id: "o3", displayName: "o3"),
                AgyModelDescriptor(id: "o4-mini", displayName: "o4-mini"),
            ]
        default:
            return []
        }
    }

    /// Translate a `RuntimeEvent` into `TranscriptRenderer` updates.
    /// Returns `true` when the event is a pure token delta (safe to coalesce at 30fps).
    @discardableResult
    func applyRuntimeEvent(_ event: RuntimeEvent, to renderer: TranscriptRenderer) -> Bool {
        switch event {
        case .turnStart:
            isStreaming = true
            turnText = ""
            turnThinking = ""
            turnThinkingOpen = false
            turnTextStarted = false
            turnThinkingBlockIndex = nil
            turnTextBlockIndex = nil
            nextContentIndex = 0
            turnErrorMessage = nil
            turnFailure = nil
            turnAssistantOpen = true
            renderer.apply(.messageStart(message: .assistant(makeAssistantSnapshot(stopReason: .stop))))
            return false

        case .thinkingDelta(let delta):
            ensureAssistantOpen(renderer: renderer)
            if !turnThinkingOpen {
                let idx = nextContentIndex
                nextContentIndex += 1
                turnThinkingBlockIndex = idx
                turnThinkingOpen = true
                turnThinking = delta
                let snap = makeAssistantSnapshot(stopReason: .stop)
                renderer.apply(.messageUpdate(message: snap, assistantMessageEvent: .thinkingStart(contentIndex: idx, partial: snap)))
                renderer.apply(.messageUpdate(message: snap, assistantMessageEvent: .thinkingDelta(contentIndex: idx, delta: delta, partial: snap)))
                return false
            }
            let idx = turnThinkingBlockIndex ?? 0
            turnThinking += delta
            let snap = makeAssistantSnapshot(stopReason: .stop)
            renderer.apply(.messageUpdate(message: snap, assistantMessageEvent: .thinkingDelta(contentIndex: idx, delta: delta, partial: snap)))
            return true

        case .textDelta(let delta):
            ensureAssistantOpen(renderer: renderer)
            closeThinkingIfOpen(renderer: renderer)
            if !turnTextStarted {
                let idx = nextContentIndex
                nextContentIndex += 1
                turnTextBlockIndex = idx
                turnTextStarted = true
                turnText = delta
                let snap = makeAssistantSnapshot(stopReason: .stop)
                renderer.apply(.messageUpdate(message: snap, assistantMessageEvent: .textStart(contentIndex: idx, partial: snap)))
                renderer.apply(.messageUpdate(message: snap, assistantMessageEvent: .textDelta(contentIndex: idx, delta: delta, partial: snap)))
                return false
            }
            let idx = turnTextBlockIndex ?? 0
            turnText += delta
            let snap = makeAssistantSnapshot(stopReason: .stop)
            renderer.apply(.messageUpdate(message: snap, assistantMessageEvent: .textDelta(contentIndex: idx, delta: delta, partial: snap)))
            return true

        case .toolCallStart(let id, let name, let arguments):
            ensureAssistantOpen(renderer: renderer)
            closeThinkingIfOpen(renderer: renderer)
            renderer.apply(.toolExecutionStart(toolCallId: id, toolName: name, args: arguments))
            return false

        case .toolCallEnd(let id, let name, let blocks, let isError):
            renderer.apply(.toolExecutionEnd(
                toolCallId: id,
                toolName: name,
                result: AgentToolResult(content: blocks),
                isError: isError
            ))
            return false

        case .noticeFailure(let failure):
            turnFailure = failure
            turnErrorMessage = failure.message
            return false

        case .error(let message):
            turnErrorMessage = message
            return false

        case .imageOutput, .chainRolled:
            return false

        case .turnEnd(let info):
            isStreaming = false
            queuedSteers.removeAll()
            if let model = info.model, !model.isEmpty {
                currentModel = model
            }
            if let failure = info.failure {
                turnFailure = failure
            }
            if let err = info.errorMessage ?? info.failure?.message {
                turnErrorMessage = err
            }
            if turnText.isEmpty, let finalText = info.finalText, !finalText.isEmpty {
                turnText = finalText
            }
            if turnAssistantOpen {
                closeThinkingIfOpen(renderer: renderer)
                let finalMsg = makeAssistantSnapshot(
                    stopReason: info.stopReason,
                    usage: info.usage ?? Usage(),
                    errorMessage: turnErrorMessage,
                    failure: turnFailure
                )
                renderer.apply(.messageEnd(message: .assistant(finalMsg)))
                turnAssistantOpen = false
            }
            renderer.apply(.agentEnd(messages: [], summary: AgentRunSummary(
                turns: info.turns ?? 1,
                usage: info.usage ?? Usage(),
                cost: info.cost ?? Cost(),
                durationMs: info.durationMs ?? 0,
                finalStopReason: info.stopReason,
                reachedMaxTurns: info.reachedMaxTurns
            )))

            // Persist the assistant reply into the cross-runtime kept transcript
            // so switching back to `.native` (or another runtime) retains context.
            let recordedText = info.finalText ?? turnText
            if !recordedText.isEmpty {
                enqueueChainRecord(
                    role: .assistant,
                    text: recordedText,
                    runtimeId: activeRuntime,
                    model: currentModel,
                    onlyIfActive: false
                )
            }
            return false
        }
    }

    /// Tear down any active external session on TUI exit.
    func close() async {
        await flushPendingChainRecords()
        await closeOutgoingSession()
    }

    // MARK: - Private helpers

    private func closeOutgoingSession() async {
        activeSessionToken &+= 1
        activePromptTask?.cancel()
        activePromptTask = nil
        eventUnsubscribe?()
        eventUnsubscribe = nil
        if let session = activeSession {
            activeSession = nil
            await session.close()
        }
        isStreaming = false
        queuedSteers.removeAll()
    }

    private func enqueueChainRecord(
        role: Role,
        text: String,
        runtimeId: RuntimeIdentifier,
        model: String,
        onlyIfActive: Bool
    ) {
        let chain = sessionChain
        let previous = pendingChainRecordTask
        pendingChainRecordTask = Task.detached {
            await previous?.value
            if onlyIfActive, (try? await chain.isActive()) != true {
                return
            }
            _ = try? await chain.recordTurn(
                role: role,
                text: text,
                runtimeId: runtimeId,
                model: model
            )
        }
    }

    private func ensureAssistantOpen(renderer: TranscriptRenderer) {
        guard !turnAssistantOpen else { return }
        turnAssistantOpen = true
        renderer.apply(.messageStart(message: .assistant(makeAssistantSnapshot(stopReason: .stop))))
    }

    private func closeThinkingIfOpen(renderer: TranscriptRenderer) {
        guard turnThinkingOpen, let idx = turnThinkingBlockIndex else { return }
        turnThinkingOpen = false
        let snap = makeAssistantSnapshot(stopReason: .stop)
        renderer.apply(.messageUpdate(message: snap, assistantMessageEvent: .thinkingEnd(contentIndex: idx, content: turnThinking, partial: snap)))
    }

    private func makeAssistantSnapshot(
        stopReason: StopReason,
        usage: Usage = Usage(),
        errorMessage: String? = nil,
        failure: ProviderFailure? = nil
    ) -> AssistantMessage {
        var blocks: [AssistantBlock] = []
        if !turnThinking.isEmpty {
            blocks.append(.thinking(ThinkingContent(thinking: turnThinking)))
        }
        if !turnText.isEmpty {
            blocks.append(.text(TextContent(text: turnText)))
        }
        return AssistantMessage(
            content: blocks,
            api: activeRuntime.rawValue,
            provider: activeRuntime.rawValue,
            model: currentModel.isEmpty ? activeRuntime.rawValue : currentModel,
            usage: usage,
            stopReason: stopReason,
            errorMessage: errorMessage,
            failure: failure
        )
    }

    // MARK: - Default factories

    nonisolated static func defaultDriverFactory(runtime: RuntimeIdentifier, binaryOverride: String?) -> any RuntimeDriver {
        switch runtime {
        case .agy:
            return AgyDriver(config: AgyDriverConfig(binary: binaryOverride ?? "agy"))
        case .claudeCode:
            return ClaudeCodeDriver(config: ClaudeCodeDriverConfig(binary: binaryOverride ?? "claude"))
        case .codex:
            return CodexDriver(config: CodexDriverConfig(binary: binaryOverride ?? "codex"))
        default:
            return NativeAgentDriver()
        }
    }

    nonisolated static func defaultEnsureAgyInstalled(onProgress: @escaping @Sendable (String) -> Void) async throws -> String {
        try await AgyBinaryManager.ensureInstalled(onProgress: onProgress)
    }

    nonisolated static func defaultAgyAuthStatus() async -> AgyAuthStatus {
        await AgyAuthManager().authStatus()
    }

    nonisolated static func defaultAgyModelList(binary: String?) async -> [AgyModelDescriptor] {
        await AgyAuthManager(binary: binary ?? "agy").listModels()
    }
}
