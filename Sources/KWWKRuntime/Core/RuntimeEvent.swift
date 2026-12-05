import Foundation
import KWWKAgent
import KWWKAI

/// Synchronous-await listener invoked in strict event order before a turn completes.
public typealias RuntimeEventListener = @Sendable (RuntimeEvent) async -> Void

/// Summary emitted with `RuntimeEvent.turnEnd`.
public struct RuntimeTurnEndInfo: Sendable, Hashable {
    public var stopReason: StopReason
    public var usage: Usage?
    public var cost: Cost?
    public var model: String?
    public var finalText: String?
    public var failure: ProviderFailure?
    /// Plain error message from the final assistant message when no structured
    /// `ProviderFailure` was attached (for example a synthetic `maxTurns` stop
    /// or wire-encoded runtime error).
    public var errorMessage: String?
    /// True only when the underlying runtime loop hit its configured
    /// `maxTurns` limit (`AgentRunSummary.reachedMaxTurns`).
    public var reachedMaxTurns: Bool
    /// Number of model turns executed in this run (`AgentRunSummary.turns`),
    /// when reported by the underlying runtime.
    public var turns: Int?
    /// Wall-clock duration of the run in milliseconds (`AgentRunSummary.durationMs`),
    /// when reported by the underlying runtime.
    public var durationMs: Int?
    /// Subagent invocations observed during the run (`AgentRunSummary.subagents`).
    public var subagents: [SubagentRunSummary]

    public init(
        stopReason: StopReason = .stop,
        usage: Usage? = nil,
        cost: Cost? = nil,
        model: String? = nil,
        finalText: String? = nil,
        failure: ProviderFailure? = nil,
        errorMessage: String? = nil,
        reachedMaxTurns: Bool = false,
        turns: Int? = nil,
        durationMs: Int? = nil,
        subagents: [SubagentRunSummary] = []
    ) {
        self.stopReason = stopReason
        self.usage = usage
        self.cost = cost
        self.model = model
        self.finalText = finalText
        self.failure = failure
        self.errorMessage = errorMessage
        self.reachedMaxTurns = reachedMaxTurns
        self.turns = turns
        self.durationMs = durationMs
        self.subagents = subagents
    }
}

/// Unified event stream emitted by every `RuntimeSession` regardless of
/// whether the underlying engine is `KWWKAgent.Agent` or an external CLI.
public enum RuntimeEvent: Sendable {
    case turnStart
    case textDelta(String)
    case thinkingDelta(String)
    case toolCallStart(id: String, name: String, arguments: JSONValue)
    case toolCallEnd(id: String, name: String, result: [ToolResultBlock], isError: Bool)
    case imageOutput(ImageContent)
    case turnEnd(RuntimeTurnEndInfo)
    case noticeFailure(ProviderFailure)
    case chainRolled(RuntimeSessionSegment)
    case error(String)
}
