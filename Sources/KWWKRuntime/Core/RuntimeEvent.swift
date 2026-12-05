import Foundation
import KWWKAI

/// Summary emitted with `RuntimeEvent.turnEnd`.
public struct RuntimeTurnEndInfo: Sendable, Hashable {
    public var stopReason: StopReason
    public var usage: Usage?
    public var cost: Cost?
    public var model: String?
    public var finalText: String?
    public var failure: ProviderFailure?

    public init(
        stopReason: StopReason = .stop,
        usage: Usage? = nil,
        cost: Cost? = nil,
        model: String? = nil,
        finalText: String? = nil,
        failure: ProviderFailure? = nil
    ) {
        self.stopReason = stopReason
        self.usage = usage
        self.cost = cost
        self.model = model
        self.finalText = finalText
        self.failure = failure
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
