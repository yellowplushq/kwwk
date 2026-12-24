import Foundation
import KWWKAgent
import KWWKAI
import KWWKMCP

/// Identifies an agent execution runtime backend.
///
/// Built-in identifiers cover the in-process native agent (`.native`) and
/// external CLI runtimes (`.agy`, `.claudeCode`, `.codex`). Callers may also
/// construct custom identifiers via `init(rawValue:)` or string literals.
public struct RuntimeIdentifier: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible, ExpressibleByStringLiteral {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: String) {
        self.rawValue = value
    }

    public var description: String { rawValue }

    /// In-process `KWWKAgent.Agent` runtime.
    public static let native = RuntimeIdentifier(rawValue: "native")
    /// Official Antigravity CLI (`agy acp`) runtime.
    public static let agy = RuntimeIdentifier(rawValue: "agy")
    /// Claude Code CLI (`claude`) runtime.
    public static let claudeCode = RuntimeIdentifier(rawValue: "claude-code")
    /// Codex CLI (`codex`) runtime.
    public static let codex = RuntimeIdentifier(rawValue: "codex")
}

/// Capabilities advertised by a `RuntimeDriver`.
public struct RuntimeCapabilities: Codable, Sendable, Hashable {
    public var supportsInTurnSteer: Bool
    public var supportsNativeModelSwitch: Bool
    public var supportsLoadSession: Bool
    public var supportsImages: Bool
    public var supportsUsageQuery: Bool
    public var supportsAuth: Bool

    public init(
        supportsInTurnSteer: Bool = false,
        supportsNativeModelSwitch: Bool = false,
        supportsLoadSession: Bool = false,
        supportsImages: Bool = false,
        supportsUsageQuery: Bool = false,
        supportsAuth: Bool = false
    ) {
        self.supportsInTurnSteer = supportsInTurnSteer
        self.supportsNativeModelSwitch = supportsNativeModelSwitch
        self.supportsLoadSession = supportsLoadSession
        self.supportsImages = supportsImages
        self.supportsUsageQuery = supportsUsageQuery
        self.supportsAuth = supportsAuth
    }
}

/// Errors raised by `KWWKRuntime` drivers, sessions, and process helpers.
public enum RuntimeError: Error, LocalizedError, Sendable, Equatable {
    case unsupportedPlatform(runtime: String)
    case unavailable(runtime: String, reason: String)
    case notConnected
    case sessionClosed
    case protocolError(String)
    case processFailed(String)
    case stalled(timeoutMs: Int)
    case invalidState(String)
    case authFailed(String)
    case timeout(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedPlatform(let runtime):
            return "Runtime '\(runtime)' is not supported on this platform"
        case .unavailable(let runtime, let reason):
            return "Runtime '\(runtime)' is unavailable: \(reason)"
        case .notConnected:
            return "Runtime session is not connected"
        case .sessionClosed:
            return "Runtime session is closed"
        case .protocolError(let message):
            return "Runtime protocol error: \(message)"
        case .processFailed(let message):
            return "Runtime process failed: \(message)"
        case .stalled(let timeoutMs):
            return "Runtime stalled after \(timeoutMs)ms without activity"
        case .invalidState(let message):
            return "Invalid runtime state: \(message)"
        case .authFailed(let message):
            return "Runtime authentication failed: \(message)"
        case .timeout(let message):
            return "Runtime operation timed out: \(message)"
        }
    }
}

/// Per-prompt options handed to `RuntimeSession.sendPrompt(_:options:)`.
public struct RuntimePromptOptions: Sendable, Hashable {
    public var images: [ImageContent]
    public var audios: [AudioContent]
    public var metadata: [String: JSONValue]
    public var timeoutMs: Int?

    public init(
        images: [ImageContent] = [],
        audios: [AudioContent] = [],
        metadata: [String: JSONValue] = [:],
        timeoutMs: Int? = nil
    ) {
        self.images = images
        self.audios = audios
        self.metadata = metadata
        self.timeoutMs = timeoutMs
    }
}

/// Per-tool policy when bridging host `AgentTool`s onto a loopback MCP server.
public struct RuntimeToolPolicy: Sendable, Hashable {
    public var lane: MCPToolExecutionLane
    public var priority: Int
    public var pinDirect: Bool
    /// When `true`, keep this tool behind `tool_search` + `host_tool` on
    /// external loopback servers instead of exposing it directly in `tools/list`.
    public var deferToProxy: Bool

    public init(
        lane: MCPToolExecutionLane = .concurrent,
        priority: Int = 0,
        pinDirect: Bool = false,
        deferToProxy: Bool = false
    ) {
        self.lane = lane
        self.priority = priority
        self.pinDirect = pinDirect
        self.deferToProxy = deferToProxy
    }
}

/// Configuration used to open a fresh `RuntimeSession`.
public struct RuntimeSessionConfig: Sendable {
    public var sessionId: String
    public var cwd: String
    public var model: String
    public var systemPrompt: String?
    public var systemPromptAppend: String?
    /// Optional runtime-layer context handoff text injected automatically once
    /// into the first prompt of a newly opened external session (ignored on
    /// resumed sessions).
    public var initialContextHandoff: String?
    /// Optional initial messages preloaded into a newly opened `.native`
    /// session (e.g. reconstructed by `RuntimeSessionChain` after switching
    /// from an external runtime).
    public var initialMessages: [Message]
    public var tools: [AgentTool]
    public var toolPolicies: [String: RuntimeToolPolicy]
    public var toolCallInterceptor: MCPToolCallInterceptor?
    /// Optional hook invoked 1:1 at the start of every new runtime turn attempt:
    /// - `NativeAgentSession`: fires on `.agentStart` (mid-turn `steer(_:)` injects
    ///   into the existing run rather than starting a new `.agentStart`).
    /// - `ACPRuntimeSession`: fires before the initial prompt, before each mid-turn
    ///   `steer(_:)` takeover turn, and before each stall-recovery retry.
    /// - `ClaudeCodeRuntimeSession` and `CodexRuntimeSession`: fires before every
    ///   `sendPrompt(_:options:)` and `steer(_:)` invocation.
    public var onTurnStart: (@Sendable () async -> Void)?
    public var mcpBudget: MCPToolBudgetConfig?
    /// Optional hook invoked before `tool_search` (and on `host_tool` misses)
    /// on external loopback servers so dynamic MCP servers finish connecting
    /// and update registered tools before returning results.
    public var prepareTools: MCPLoopbackPrepareToolsHandler?
    /// Optional provider reporting unavailable dynamic tool sources for
    /// `tool_search` / `host_tool` diagnostics on external loopback servers.
    public var unavailableToolSources: MCPLoopbackUnavailableSourcesProvider?
    public var environment: [String: String]
    public var skillDirectories: [String]
    public var extraArgs: [String]
    public var stallTimeoutMs: Int?
    public var metadata: [String: JSONValue]

    public init(
        sessionId: String = UUID().uuidString.lowercased(),
        cwd: String = FileManager.default.currentDirectoryPath,
        model: String,
        systemPrompt: String? = nil,
        systemPromptAppend: String? = nil,
        initialContextHandoff: String? = nil,
        initialMessages: [Message] = [],
        tools: [AgentTool] = [],
        toolPolicies: [String: RuntimeToolPolicy] = [:],
        toolCallInterceptor: MCPToolCallInterceptor? = nil,
        onTurnStart: (@Sendable () async -> Void)? = nil,
        mcpBudget: MCPToolBudgetConfig? = MCPToolBudgetConfig(),
        prepareTools: MCPLoopbackPrepareToolsHandler? = nil,
        unavailableToolSources: MCPLoopbackUnavailableSourcesProvider? = nil,
        environment: [String: String] = [:],
        skillDirectories: [String] = [],
        extraArgs: [String] = [],
        stallTimeoutMs: Int? = nil,
        metadata: [String: JSONValue] = [:]
    ) {
        self.sessionId = sessionId
        self.cwd = cwd
        self.model = model
        self.systemPrompt = systemPrompt
        self.systemPromptAppend = systemPromptAppend
        self.initialContextHandoff = initialContextHandoff
        self.initialMessages = initialMessages
        self.tools = tools
        self.toolPolicies = toolPolicies
        self.toolCallInterceptor = toolCallInterceptor
        self.onTurnStart = onTurnStart
        self.mcpBudget = mcpBudget
        self.prepareTools = prepareTools
        self.unavailableToolSources = unavailableToolSources
        self.environment = environment
        self.skillDirectories = skillDirectories
        self.extraArgs = extraArgs
        self.stallTimeoutMs = stallTimeoutMs
        self.metadata = metadata
    }
}

/// Configuration used to resume an existing runtime session.
public struct RuntimeResumeConfig: Sendable {
    public var runtimeSessionId: String
    public var config: RuntimeSessionConfig

    public init(runtimeSessionId: String, config: RuntimeSessionConfig) {
        self.runtimeSessionId = runtimeSessionId
        self.config = config
    }
}

/// Rich idle snapshot returned by `RuntimeSession.idleCheck()`.
public struct RuntimeIdleState: Sendable, Hashable {
    public var isIdle: Bool
    public var isStreaming: Bool
    public var pendingToolCalls: Int
    /// Set by runtimes that observe an external Stop hook (e.g. `agy`).
    public var stopHookIdle: Bool?
    public var detail: String?

    public init(
        isIdle: Bool,
        isStreaming: Bool = false,
        pendingToolCalls: Int = 0,
        stopHookIdle: Bool? = nil,
        detail: String? = nil
    ) {
        self.isIdle = isIdle
        self.isStreaming = isStreaming
        self.pendingToolCalls = pendingToolCalls
        self.stopHookIdle = stopHookIdle
        self.detail = detail
    }
}

/// One contiguous runtime segment within a cross-engine `RuntimeSessionChain`.
public struct RuntimeSessionSegment: Codable, Sendable, Hashable {
    public var segmentId: String
    public var runtimeId: RuntimeIdentifier
    public var runtimeSessionId: String
    public var model: String
    /// Number of canonical `SessionStore` context messages present when this
    /// segment started.
    public var messageOffset: Int
    public var createdAt: Int64
    public var updatedAt: Int64

    public init(
        segmentId: String = UUID().uuidString.lowercased(),
        runtimeId: RuntimeIdentifier,
        runtimeSessionId: String,
        model: String,
        messageOffset: Int,
        createdAt: Int64 = Timestamp.now(),
        updatedAt: Int64 = Timestamp.now()
    ) {
        self.segmentId = segmentId
        self.runtimeId = runtimeId
        self.runtimeSessionId = runtimeSessionId
        self.model = model
        self.messageOffset = messageOffset
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}
