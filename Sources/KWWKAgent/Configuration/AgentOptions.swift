import Foundation
import KWWKAI

public struct AgentInitialState: Sendable {
    public var systemPrompt: String
    public var model: Model
    public var thinkingLevel: ThinkingLevel
    public var thinkingDisplay: ThinkingDisplay
    public var verboseEnabled: Bool
    public var tools: [AgentTool]
    public var messages: [Message]

    public init(
        systemPrompt: String = "",
        model: Model,
        thinkingLevel: ThinkingLevel = .off,
        thinkingDisplay: ThinkingDisplay = .collapsed,
        verboseEnabled: Bool = false,
        tools: [AgentTool] = [],
        messages: [Message] = []
    ) {
        self.systemPrompt = systemPrompt
        self.model = model
        self.thinkingLevel = thinkingLevel
        self.thinkingDisplay = thinkingDisplay
        self.verboseEnabled = verboseEnabled
        self.tools = tools
        self.messages = messages
    }
}

public struct AgentOptions: Sendable {
    public var initialState: AgentInitialState
    public var streamFn: StreamFn?
    public var toolExecution: ToolExecutionMode
    public var toolChoice: ToolChoice?
    public var parallelToolCalls: Bool?
    public var steeringMode: QueueMode
    public var followUpMode: QueueMode
    public var sessionId: String?
    /// Workspace root forwarded to server-driven providers (Cursor). Nil =
    /// don't report one.
    public var cwd: String?
    public var thinkingBudgets: ThinkingBudgets?
    public var maxRetryDelayMs: Int?
    /// Total provider attempts per assistant turn, the first included. Nil =
    /// `ProviderRetryPolicy.defaultMaxAttempts` (timeouts stop at
    /// `ProviderRetryPolicy.timeoutAttempts`). 1 = no automatic retry: a
    /// retryable failure ends the turn as a non-retryable one does. Values
    /// below 1 count as 1. Credential renewal and account failover replays
    /// are not counted, as before.
    public var maxProviderAttempts: Int?
    /// Hard cap on assistant turns per run. Nil = unlimited.
    public var maxTurns: Int?
    /// See `Agent.streamsToIrreversibleSink`. Default false: a failed attempt
    /// with no side effect is retried even after it streamed partial output.
    public var streamsToIrreversibleSink = false
    /// Subagent-only lifecycle policy. Kept internal so the public Agent SDK's
    /// maxTurns contract remains a strict hard stop by default.
    var finalTextOnlyOnLastTurn = false
    var terminalToolName: String?
    var terminalToolReminderLimit = 0
    public var beforeToolCall: BeforeToolCallHook?
    public var afterToolCall: AfterToolCallHook?
    public var userPromptSubmit: UserPromptSubmitHook?
    public var convertToLlm: ConvertToLlmHook?
    public var transformContext: TransformContextHook?
    public var betweenTurns: BetweenTurnsHook?
    public var beforeRunEnd: BeforeRunEndHook?
    /// Automatic and background context compaction. Defaults to
    /// `AgentCompactionOptions()` (preflight at 75% + overflow recovery;
    /// `coldCacheOnWake`, `postRun`, and `idle` off). Pass `nil` to disable
    /// all automatic compaction.
    public var compaction: AgentCompactionOptions?
    public var authResolver: (@Sendable (Model, String?) async throws -> ResolvedProviderAuth?)?

    public init(
        initialState: AgentInitialState,
        streamFn: StreamFn? = nil,
        toolExecution: ToolExecutionMode = .parallel,
        toolChoice: ToolChoice? = nil,
        parallelToolCalls: Bool? = nil,
        steeringMode: QueueMode = .oneAtATime,
        followUpMode: QueueMode = .oneAtATime,
        sessionId: String? = nil,
        cwd: String? = nil,
        thinkingBudgets: ThinkingBudgets? = nil,
        maxRetryDelayMs: Int? = nil,
        maxProviderAttempts: Int? = nil,
        maxTurns: Int? = nil,
        beforeToolCall: BeforeToolCallHook? = nil,
        afterToolCall: AfterToolCallHook? = nil,
        userPromptSubmit: UserPromptSubmitHook? = nil,
        convertToLlm: ConvertToLlmHook? = nil,
        transformContext: TransformContextHook? = nil,
        betweenTurns: BetweenTurnsHook? = nil,
        beforeRunEnd: BeforeRunEndHook? = nil,
        compaction: AgentCompactionOptions? = AgentCompactionOptions(),
        authResolver: (@Sendable (Model, String?) async throws -> ResolvedProviderAuth?)? = nil
    ) {
        self.initialState = initialState
        self.streamFn = streamFn
        self.toolExecution = toolExecution
        self.toolChoice = toolChoice
        self.parallelToolCalls = parallelToolCalls
        self.steeringMode = steeringMode
        self.followUpMode = followUpMode
        self.sessionId = sessionId
        self.cwd = cwd
        self.thinkingBudgets = thinkingBudgets
        self.maxRetryDelayMs = maxRetryDelayMs
        self.maxProviderAttempts = maxProviderAttempts
        self.maxTurns = maxTurns
        self.beforeToolCall = beforeToolCall
        self.afterToolCall = afterToolCall
        self.userPromptSubmit = userPromptSubmit
        self.convertToLlm = convertToLlm
        self.transformContext = transformContext
        self.betweenTurns = betweenTurns
        self.beforeRunEnd = beforeRunEnd
        self.compaction = compaction
        self.authResolver = authResolver
    }
}
