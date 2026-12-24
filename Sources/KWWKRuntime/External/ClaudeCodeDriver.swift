import Foundation
import KWWKAgent
import KWWKAI
import KWWKMCP
import NIOConcurrencyHelpers

/// Configuration for `ClaudeCodeDriver`.
public struct ClaudeCodeDriverConfig: Sendable {
    public var binary: String
    public var extraArgs: [String]
    public var mcpServerName: String
    public var filterBuiltinCodingTools: Bool

    public init(
        binary: String = "claude",
        extraArgs: [String] = [],
        mcpServerName: String = "host",
        filterBuiltinCodingTools: Bool = true
    ) {
        self.binary = binary
        self.extraArgs = extraArgs
        self.mcpServerName = mcpServerName
        self.filterBuiltinCodingTools = filterBuiltinCodingTools
    }
}

/// `RuntimeDriver` driving the `claude` CLI (`--print --output-format stream-json --verbose`)
/// with host tools bridged via an authenticated `MCPLoopbackServer`.
///
/// Only supported on macOS and Linux; throws `RuntimeError.unsupportedPlatform`
/// on iOS and Mac Catalyst.
public final class ClaudeCodeDriver: RuntimeDriver {
    public let id: RuntimeIdentifier = .claudeCode
    public let capabilities = RuntimeCapabilities(
        supportsInTurnSteer: false,
        supportsNativeModelSwitch: true,
        supportsLoadSession: true,
        supportsImages: false,
        supportsUsageQuery: false,
        supportsAuth: false
    )

    public let driverConfig: ClaudeCodeDriverConfig

    public init(config: ClaudeCodeDriverConfig = ClaudeCodeDriverConfig()) {
        self.driverConfig = config
    }

    public func isAvailable() async -> Bool {
        #if os(macOS) || os(Linux)
        StdioProcessSupervisor.findExecutable(driverConfig.binary) != nil
        #else
        false
        #endif
    }

    public func openSession(_ config: RuntimeSessionConfig) async throws -> any RuntimeSession {
        #if os(macOS) || os(Linux)
        let session = ClaudeCodeRuntimeSession(
            driverConfig: driverConfig,
            sessionConfig: config,
            resumeSessionId: nil
        )
        try await session.prepare()
        return session
        #else
        throw RuntimeError.unsupportedPlatform(runtime: id.rawValue)
        #endif
    }

    public func resumeSession(_ resume: RuntimeResumeConfig) async throws -> any RuntimeSession {
        #if os(macOS) || os(Linux)
        let session = ClaudeCodeRuntimeSession(
            driverConfig: driverConfig,
            sessionConfig: resume.config,
            resumeSessionId: resume.runtimeSessionId
        )
        try await session.prepare()
        return session
        #else
        throw RuntimeError.unsupportedPlatform(runtime: id.rawValue)
        #endif
    }
}

#if os(macOS) || os(Linux)

public final class ClaudeCodeRuntimeSession: RuntimeSession {
    public let runtimeId: RuntimeIdentifier = .claudeCode
    public let loopbackServer: MCPLoopbackServer

    private let driverConfig: ClaudeCodeDriverConfig
    private let sessionConfig: RuntimeSessionConfig
    private let eventHub = RuntimeEventHub()
    private let state: NIOLockedValueBox<State>

    private struct State {
        var claudeSessionId: String?
        var currentModel: String
        var mcpConfigPath: URL?
        var activeProcess: StdioProcessSupervisor?
        var isStreaming = false
        var closed = false
        var pendingContextHandoff: String?
    }

    public init(
        driverConfig: ClaudeCodeDriverConfig,
        sessionConfig: RuntimeSessionConfig,
        resumeSessionId: String?
    ) {
        self.driverConfig = driverConfig
        self.sessionConfig = sessionConfig
        let server = MCPLoopbackServer(
            serverInfo: MCPServerInfo(name: "kwwk-runtime-claude-code", version: "1.0.0"),
            budgetConfig: sessionConfig.mcpBudget,
            interceptor: sessionConfig.toolCallInterceptor,
            prepareTools: sessionConfig.prepareTools,
            unavailableSources: sessionConfig.unavailableToolSources
        )
        let bridged = driverConfig.filterBuiltinCodingTools
            ? RuntimeToolBridge.filterForExternalRuntime(sessionConfig.tools)
            : sessionConfig.tools
        RuntimeToolBridge.registerTools(bridged, policies: sessionConfig.toolPolicies, on: server)
        self.loopbackServer = server

        self.state = NIOLockedValueBox(State(
            claudeSessionId: resumeSessionId,
            currentModel: sessionConfig.model,
            pendingContextHandoff: resumeSessionId == nil ? sessionConfig.initialContextHandoff : nil
        ))
    }

    deinit {
        eventHub.finish()
    }

    public var events: AsyncThrowingStream<RuntimeEvent, Error> {
        eventHub.makeStream()
    }

    public func updateTools(_ tools: [AgentTool], policies: [String: RuntimeToolPolicy]) async {
        let bridged = driverConfig.filterBuiltinCodingTools
            ? RuntimeToolBridge.filterForExternalRuntime(tools)
            : tools
        RuntimeToolBridge.registerTools(bridged, policies: policies, on: loopbackServer)
    }

    @discardableResult
    public func subscribe(_ handler: @escaping RuntimeEventListener) -> Unsubscribe {
        eventHub.subscribe(handler)
    }

    public func drainEvents() async {
        await eventHub.drainEvents()
    }

    public var runtimeSessionId: String {
        get async { state.withLockedValue { $0.claudeSessionId ?? sessionConfig.sessionId } }
    }

    public var currentModel: String {
        get async { state.withLockedValue { $0.currentModel } }
    }

    public func prepare() async throws {
        _ = try await loopbackServer.start()
        do {
            if let mcpURL = loopbackServer.url {
                let tempFile = FileManager.default.temporaryDirectory
                    .appendingPathComponent("kwwk-claude-mcp-\(UUID().uuidString.lowercased()).json")
                let configJSON: JSONValue = .object([
                    "mcpServers": .object([
                        driverConfig.mcpServerName: .object([
                            "type": .string("http"),
                            "url": .string(mcpURL.absoluteString),
                            "headers": .object(loopbackServer.mcpConfigHeaders.mapValues(JSONValue.string)),
                        ]),
                    ]),
                ])
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                let data = try encoder.encode(configJSON)
                try data.write(to: tempFile, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempFile.path)
                state.withLockedValue { $0.mcpConfigPath = tempFile }
            }
        } catch {
            await loopbackServer.stop()
            throw error
        }
    }

    public func sendPrompt(_ text: String, options: RuntimePromptOptions = RuntimePromptOptions()) async throws {
        let snapshot = try state.withLockedValue { state -> (sessionId: String?, model: String, mcpConfig: URL?, pendingHandoff: String?) in
            if state.closed { throw RuntimeError.sessionClosed }
            if state.isStreaming {
                throw RuntimeError.invalidState("A Claude Code prompt turn is already in flight")
            }
            state.isStreaming = true
            return (state.claudeSessionId, state.currentModel, state.mcpConfigPath, state.pendingContextHandoff)
        }
        defer {
            state.withLockedValue { state in
                state.activeProcess = nil
                state.isStreaming = false
            }
        }
        if let onTurnStart = sessionConfig.onTurnStart {
            await onTurnStart()
        }

        var args: [String] = [
            "--print",
            "--output-format", "stream-json",
            "--verbose",
        ]
        if !snapshot.model.isEmpty {
            args.append(contentsOf: ["--model", snapshot.model])
        }
        if let existingId = snapshot.sessionId, !existingId.isEmpty {
            args.append(contentsOf: ["--resume", existingId])
        }
        if let mcpConfig = snapshot.mcpConfig {
            args.append(contentsOf: ["--mcp-config", mcpConfig.path])
        }
        let appendPrompt = [sessionConfig.systemPrompt, sessionConfig.systemPromptAppend]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        if !appendPrompt.isEmpty {
            args.append(contentsOf: ["--append-system-prompt", appendPrompt])
        }
        args.append(contentsOf: driverConfig.extraArgs)
        args.append(contentsOf: sessionConfig.extraArgs)
        let effectivePrompt = RuntimeContextHandoff.prependInlineHandoff(snapshot.pendingHandoff, to: text)
        args.append("--")
        args.append(effectivePrompt)

        let supervisor = StdioProcessSupervisor(config: StdioProcessConfig(
            command: driverConfig.binary,
            args: args,
            cwd: sessionConfig.cwd,
            environment: sessionConfig.environment
        ))

        state.withLockedValue { state in
            state.activeProcess = supervisor
        }

        await eventHub.emit(.turnStart)
        let lines = try supervisor.start()
        supervisor.closeStdin()

        var assembledText = ""
        var streamedTextInCurrentMessage = false
        var finalUsage: Usage?
        var finalCost: Cost?
        var sawResult = false
        var isErrorResult = false
        var reachedMaxTurns = false

        for try await line in lines {
            guard let json = try? JSONDecoder().decode(JSONValue.self, from: line),
                  case .object(let obj) = json,
                  case .string(let type)? = obj["type"] else {
                continue
            }

            if case .string(let sid)? = obj["session_id"], !sid.isEmpty {
                state.withLockedValue {
                    $0.claudeSessionId = sid
                    $0.pendingContextHandoff = nil
                }
            }

            switch type {
            case "stream_event":
                if case .object(let ev)? = obj["event"] {
                    if case .string("message_start")? = ev["type"] {
                        streamedTextInCurrentMessage = false
                    } else if case .object(let delta)? = ev["delta"] {
                        if case .string("text_delta")? = delta["type"],
                           case .string(let chunk)? = delta["text"] {
                            streamedTextInCurrentMessage = true
                            assembledText += chunk
                            await eventHub.emit(.textDelta(chunk))
                        } else if case .string("thinking_delta")? = delta["type"],
                                  case .string(let chunk)? = delta["thinking"] {
                            await eventHub.emit(.thinkingDelta(chunk))
                        }
                    }
                }

            case "assistant":
                if case .object(let msg)? = obj["message"],
                   case .array(let blocks)? = msg["content"] {
                    for block in blocks {
                        guard case .string(let blockType)? = block["type"] else { continue }
                        switch blockType {
                        case "text":
                            if case .string(let t)? = block["text"], !t.isEmpty, !streamedTextInCurrentMessage {
                                assembledText += t
                                await eventHub.emit(.textDelta(t))
                            }
                        case "thinking":
                            if case .string(let th)? = block["thinking"], !th.isEmpty {
                                await eventHub.emit(.thinkingDelta(th))
                            }
                        case "tool_use":
                            let id = Self.str(block["id"]) ?? UUID().uuidString.lowercased()
                            let name = Self.str(block["name"]) ?? "tool"
                            let input = block["input"] ?? .object([:])
                            await eventHub.emit(.toolCallStart(id: id, name: name, arguments: input))
                        default:
                            break
                        }
                    }
                }
                // Reset per-message delta tracker for the next assistant message
                // in a multi-step tool loop.
                streamedTextInCurrentMessage = false

            case "user":
                streamedTextInCurrentMessage = false
                if case .object(let msg)? = obj["message"],
                   case .array(let blocks)? = msg["content"] {
                    for block in blocks where Self.str(block["type"]) == "tool_result" {
                        let id = Self.str(block["tool_use_id"]) ?? ""
                        let isError = (block["is_error"] == .bool(true))
                        let textOut = Self.str(block["content"]) ?? ""
                        let resultBlocks: [ToolResultBlock] = textOut.isEmpty ? [] : [.text(TextContent(text: textOut))]
                        await eventHub.emit(.toolCallEnd(id: id, name: "", result: resultBlocks, isError: isError))
                    }
                }

            case "result":
                sawResult = true
                isErrorResult = (obj["is_error"] == .bool(true))
                if case .string("error_max_turns")? = obj["subtype"] {
                    reachedMaxTurns = true
                }
                if case .string(let resultText)? = obj["result"], !resultText.isEmpty, assembledText.isEmpty {
                    assembledText = resultText
                    await eventHub.emit(.textDelta(resultText))
                }
                if case .object(let u)? = obj["usage"] {
                    let input = Self.intVal(u["input_tokens"]) ?? 0
                    let output = Self.intVal(u["output_tokens"]) ?? 0
                    let cacheRead = Self.intVal(u["cache_read_input_tokens"]) ?? 0
                    let cacheWrite = Self.intVal(u["cache_creation_input_tokens"]) ?? 0
                    finalUsage = Usage(
                        input: input,
                        output: output,
                        cacheRead: cacheRead,
                        cacheWrite: cacheWrite,
                        totalTokens: input + output
                    )
                }
                if case .double(let usd)? = obj["total_cost_usd"] {
                    finalCost = Cost(total: usd, billed: true)
                }

            default:
                break
            }
        }

        let exitStatus = await supervisor.waitForExit()
        if sawResult || (exitStatus.code == 0 && !exitStatus.signaled) {
            state.withLockedValue { $0.pendingContextHandoff = nil }
        }
        let noticeFailure = RuntimeNoticeFailureClassifier.classify(assembledText)
        if let noticeFailure {
            await eventHub.emit(.noticeFailure(noticeFailure))
        }

        let model = state.withLockedValue { $0.currentModel }
        if !sawResult && (exitStatus.code != 0 || exitStatus.signaled) {
            let errText = supervisor.stderrTail.isEmpty
                ? "claude exited with status \(exitStatus.code)"
                : supervisor.stderrTail
            await eventHub.emit(.error(errText))
            await eventHub.emit(.turnEnd(RuntimeTurnEndInfo(
                stopReason: exitStatus.signaled ? .aborted : .error,
                usage: finalUsage,
                cost: finalCost,
                model: model,
                finalText: assembledText.isEmpty ? nil : assembledText,
                failure: noticeFailure ?? ProviderFailure(message: errText),
                errorMessage: errText
            )))
            await eventHub.drainEvents()
            if !exitStatus.signaled {
                throw RuntimeError.processFailed(errText)
            }
            return
        }

        await eventHub.emit(.turnEnd(RuntimeTurnEndInfo(
            stopReason: (isErrorResult || reachedMaxTurns || noticeFailure != nil) ? .error : .stop,
            usage: finalUsage,
            cost: finalCost,
            model: model,
            finalText: assembledText.isEmpty ? nil : assembledText,
            failure: noticeFailure,
            reachedMaxTurns: reachedMaxTurns
        )))
        await eventHub.drainEvents()
    }

    public func steer(_ text: String, options: RuntimePromptOptions = RuntimePromptOptions()) async throws {
        try await sendPrompt(text, options: options)
    }

    public func setModel(_ model: String) async throws {
        guard !state.withLockedValue({ $0.closed }) else { throw RuntimeError.sessionClosed }
        state.withLockedValue { $0.currentModel = model }
    }

    public func abort() async {
        let process = state.withLockedValue { $0.activeProcess }
        await process?.terminate(graceMs: 500)
    }

    public func close() async {
        let (process, mcpConfig) = state.withLockedValue { state -> (StdioProcessSupervisor?, URL?) in
            state.closed = true
            let p = state.activeProcess
            let c = state.mcpConfigPath
            state.activeProcess = nil
            state.mcpConfigPath = nil
            return (p, c)
        }
        await process?.terminate(graceMs: 500)
        await loopbackServer.stop()
        if let mcpConfig {
            try? FileManager.default.removeItem(at: mcpConfig)
        }
        eventHub.finish()
    }

    public func idleCheck() async -> RuntimeIdleState {
        state.withLockedValue { state in
            RuntimeIdleState(
                isIdle: !state.isStreaming,
                isStreaming: state.isStreaming,
                pendingToolCalls: 0
            )
        }
    }

    private static func str(_ value: JSONValue?) -> String? {
        if case .string(let s)? = value { return s }
        return nil
    }

    private static func intVal(_ value: JSONValue?) -> Int? {
        switch value {
        case .int(let n)?: return n
        case .double(let d)?: return Int(d)
        default: return nil
        }
    }
}

#endif
