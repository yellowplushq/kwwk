import Foundation
import KWWKAgent
import KWWKAI
import KWWKMCP
import NIOConcurrencyHelpers

/// Configuration for `CodexDriver`.
public struct CodexDriverConfig: Sendable {
    public var binary: String
    public var extraArgs: [String]
    public var mcpServerName: String
    public var filterBuiltinCodingTools: Bool

    public init(
        binary: String = "codex",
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

/// `RuntimeDriver` driving the `codex` CLI (`codex exec --json` / `codex exec resume`)
/// with host tools bridged over an authenticated `MCPLoopbackServer`.
///
/// Only supported on macOS and Linux; throws `RuntimeError.unsupportedPlatform`
/// on iOS and Mac Catalyst.
public final class CodexDriver: RuntimeDriver {
    public let id: RuntimeIdentifier = .codex
    public let capabilities = RuntimeCapabilities(
        supportsInTurnSteer: false,
        supportsNativeModelSwitch: true,
        supportsLoadSession: true,
        supportsImages: true,
        supportsUsageQuery: false,
        supportsAuth: false
    )

    public let driverConfig: CodexDriverConfig

    public init(config: CodexDriverConfig = CodexDriverConfig()) {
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
        let session = CodexRuntimeSession(
            driverConfig: driverConfig,
            sessionConfig: config,
            resumeThreadId: nil
        )
        try await session.prepare()
        return session
        #else
        throw RuntimeError.unsupportedPlatform(runtime: id.rawValue)
        #endif
    }

    public func resumeSession(_ resume: RuntimeResumeConfig) async throws -> any RuntimeSession {
        #if os(macOS) || os(Linux)
        let session = CodexRuntimeSession(
            driverConfig: driverConfig,
            sessionConfig: resume.config,
            resumeThreadId: resume.runtimeSessionId
        )
        try await session.prepare()
        return session
        #else
        throw RuntimeError.unsupportedPlatform(runtime: id.rawValue)
        #endif
    }
}

#if os(macOS) || os(Linux)

public final class CodexRuntimeSession: RuntimeSession {
    public let runtimeId: RuntimeIdentifier = .codex
    public let loopbackServer: MCPLoopbackServer

    private let driverConfig: CodexDriverConfig
    private let sessionConfig: RuntimeSessionConfig
    private let eventHub = RuntimeEventHub()
    private let state: NIOLockedValueBox<State>

    private struct State {
        var threadId: String?
        var currentModel: String
        var activeProcess: StdioProcessSupervisor?
        var isStreaming = false
        var closed = false
        var pendingContextHandoff: String?
    }

    public init(
        driverConfig: CodexDriverConfig,
        sessionConfig: RuntimeSessionConfig,
        resumeThreadId: String?
    ) {
        self.driverConfig = driverConfig
        self.sessionConfig = sessionConfig
        let server = MCPLoopbackServer(
            serverInfo: MCPServerInfo(name: "kwwk-runtime-codex", version: "1.0.0"),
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
            threadId: resumeThreadId,
            currentModel: sessionConfig.model,
            pendingContextHandoff: resumeThreadId == nil ? sessionConfig.initialContextHandoff : nil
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
        get async { state.withLockedValue { $0.threadId ?? sessionConfig.sessionId } }
    }

    public var currentModel: String {
        get async { state.withLockedValue { $0.currentModel } }
    }

    public func prepare() async throws {
        _ = try await loopbackServer.start()
    }

    public func sendPrompt(_ text: String, options: RuntimePromptOptions = RuntimePromptOptions()) async throws {
        let snapshot = try state.withLockedValue { state -> (threadId: String?, model: String, pendingHandoff: String?) in
            if state.closed { throw RuntimeError.sessionClosed }
            if state.isStreaming {
                throw RuntimeError.invalidState("A Codex prompt turn is already in flight")
            }
            state.isStreaming = true
            return (state.threadId, state.currentModel, state.pendingContextHandoff)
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

        var tempImageFiles: [URL] = []
        defer {
            for file in tempImageFiles { try? FileManager.default.removeItem(at: file) }
        }
        for image in options.images {
            if let data = Data(base64Encoded: image.data) {
                let ext = image.mimeType.contains("png") ? "png" : (image.mimeType.contains("webp") ? "webp" : "jpg")
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("kwwk-codex-img-\(UUID().uuidString.lowercased()).\(ext)")
                try data.write(to: url, options: .atomic)
                tempImageFiles.append(url)
            }
        }

        var args: [String] = ["exec"]
        if let threadId = snapshot.threadId, !threadId.isEmpty {
            args.append(contentsOf: ["resume", threadId])
        }
        args.append("--json")
        if !snapshot.model.isEmpty {
            args.append(contentsOf: ["--model", snapshot.model])
        }
        args.append(contentsOf: ["-C", sessionConfig.cwd])

        var env = sessionConfig.environment
        if let mcpURL = loopbackServer.url {
            let tokenEnvVar = "KWWK_CODEX_MCP_BEARER_TOKEN"
            env[tokenEnvVar] = loopbackServer.bearerToken
            let name = driverConfig.mcpServerName
            args.append(contentsOf: ["-c", "mcp_servers.\(name).url=\"\(mcpURL.absoluteString)\""])
            args.append(contentsOf: ["-c", "mcp_servers.\(name).bearer_token_env_var=\"\(tokenEnvVar)\""])
        }
        for imgURL in tempImageFiles {
            args.append(contentsOf: ["-i", imgURL.path])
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
            environment: env
        ))

        state.withLockedValue { state in
            state.activeProcess = supervisor
        }

        await eventHub.emit(.turnStart)
        let lines = try supervisor.start()
        supervisor.closeStdin()

        var assembledText = ""
        var finalUsage: Usage?
        var turnFailedMessage: String?

        for try await line in lines {
            guard let json = try? JSONDecoder().decode(JSONValue.self, from: line),
                  case .object(let obj) = json,
                  case .string(let type)? = obj["type"] else {
                continue
            }

            switch type {
            case "thread.started":
                if case .string(let tid)? = obj["thread_id"], !tid.isEmpty {
                    state.withLockedValue {
                        $0.threadId = tid
                        $0.pendingContextHandoff = nil
                    }
                }

            case "item.started":
                if case .object(let item)? = obj["item"],
                   let itemType = Self.str(item["type"]),
                   itemType == "command_execution" || itemType == "mcp_tool_call" {
                    let id = Self.str(item["id"]) ?? UUID().uuidString.lowercased()
                    let name = Self.str(item["tool"]) ?? Self.str(item["command"]) ?? itemType
                    let arguments = item["arguments"] ?? .object([:])
                    await eventHub.emit(.toolCallStart(id: id, name: name, arguments: arguments))
                }

            case "item.completed":
                if case .object(let item)? = obj["item"],
                   let itemType = Self.str(item["type"]) {
                    switch itemType {
                    case "agent_message":
                        if let t = Self.str(item["text"]), !t.isEmpty {
                            assembledText += t
                            await eventHub.emit(.textDelta(t))
                        }
                    case "reasoning":
                        if let t = Self.str(item["text"]), !t.isEmpty {
                            await eventHub.emit(.thinkingDelta(t))
                        }
                    case "command_execution", "mcp_tool_call":
                        let id = Self.str(item["id"]) ?? ""
                        let name = Self.str(item["tool"]) ?? Self.str(item["command"]) ?? itemType
                        let out = Self.str(item["aggregated_output"]) ?? Self.str(item["result"]) ?? ""
                        let isErr = Self.str(item["status"]) == "failed" || (Self.intVal(item["exit_code"]) ?? 0) != 0
                        let blocks: [ToolResultBlock] = out.isEmpty ? [] : [.text(TextContent(text: out))]
                        await eventHub.emit(.toolCallEnd(id: id, name: name, result: blocks, isError: isErr))
                    default:
                        break
                    }
                }

            case "turn.completed":
                if case .object(let u)? = obj["usage"] {
                    let input = Self.intVal(u["input_tokens"]) ?? 0
                    let output = Self.intVal(u["output_tokens"]) ?? 0
                    let cached = Self.intVal(u["cached_input_tokens"]) ?? 0
                    finalUsage = Usage(
                        input: input,
                        output: output,
                        cacheRead: cached,
                        totalTokens: input + output
                    )
                }

            case "turn.failed", "error":
                let message = Self.str(obj["message"]) ?? Self.str(obj["error"]?["message"]) ?? "Codex turn failed"
                turnFailedMessage = message
                await eventHub.emit(.error(message))

            default:
                break
            }
        }

        let exitStatus = await supervisor.waitForExit()
        if turnFailedMessage == nil && exitStatus.code == 0 && !exitStatus.signaled {
            state.withLockedValue { $0.pendingContextHandoff = nil }
        }
        let noticeFailure = RuntimeNoticeFailureClassifier.classify(assembledText)
        if let noticeFailure {
            await eventHub.emit(.noticeFailure(noticeFailure))
        }

        let model = state.withLockedValue { $0.currentModel }
        if let turnFailedMessage {
            await eventHub.emit(.turnEnd(RuntimeTurnEndInfo(
                stopReason: .error,
                usage: finalUsage,
                model: model,
                finalText: assembledText.isEmpty ? nil : assembledText,
                failure: noticeFailure ?? ProviderFailure(message: turnFailedMessage),
                errorMessage: turnFailedMessage
            )))
            await eventHub.drainEvents()
            throw RuntimeError.processFailed(turnFailedMessage)
        }
        if exitStatus.code != 0 || exitStatus.signaled {
            let errText = supervisor.stderrTail.isEmpty
                ? "codex exited with status \(exitStatus.code)"
                : supervisor.stderrTail
            await eventHub.emit(.error(errText))
            await eventHub.emit(.turnEnd(RuntimeTurnEndInfo(
                stopReason: exitStatus.signaled ? .aborted : .error,
                usage: finalUsage,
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
            stopReason: noticeFailure != nil ? .error : .stop,
            usage: finalUsage,
            model: model,
            finalText: assembledText.isEmpty ? nil : assembledText,
            failure: noticeFailure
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
        let process = state.withLockedValue { state -> StdioProcessSupervisor? in
            state.closed = true
            let p = state.activeProcess
            state.activeProcess = nil
            return p
        }
        await process?.terminate(graceMs: 500)
        await loopbackServer.stop()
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
