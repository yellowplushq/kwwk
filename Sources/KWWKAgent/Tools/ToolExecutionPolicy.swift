import Foundation

/// Declares how a tool prefers to be scheduled when an assistant turn emits
/// multiple tool calls in a single batch.
///
/// The agent loop still returns `ToolResultMessage` entries in the model's
/// original emission order to preserve provider transcript invariants, while
/// using this policy to control execution order, concurrency, and deferral.
public struct ToolExecutionPolicy: Sendable, Hashable {
    /// How this tool runs relative to sibling calls in the same scheduling
    /// phase when the loop executes in `.parallel` mode.
    public enum Concurrency: Sendable, Hashable {
        /// Default: may run concurrently with other `.parallel` tools and with
        /// tools in unrelated serial lanes.
        case parallel
        /// Serialized in model emission order with every other call sharing the
        /// same static `lane` identifier; does not block unrelated lanes or
        /// `.parallel` tools.
        case serial(lane: String)
        /// Barrier: waits for every earlier call in the same phase to finish,
        /// runs alone, and holds back later calls until it completes.
        case exclusive
    }

    /// Which phase of the assistant turn's tool batch this tool runs in,
    /// independent of where the model placed it in the assistant message.
    public enum Phase: Sendable, Hashable {
        /// Default: runs in the main body of the batch.
        case normal
        /// Deferred until every `.normal` call in the batch has finished.
        case afterOthers
    }

    /// How the loop handles multiple calls to this tool within a single
    /// assistant turn.
    public enum Multiplicity: Sendable, Hashable {
        /// Default: any number of calls in one turn is permitted.
        case unlimited
        /// At most one call to this tool may run per assistant turn. When more
        /// than one valid call appears, every call to this tool in the turn is
        /// rejected without executing it.
        case singleInTurn(rejectionMessage: String? = nil)
    }

    /// How a deferred (`.afterOthers`) call behaves if an earlier `.normal`
    /// call failed (`isError == true`) or returned a result with
    /// `interruptsDeferredTools == true`.
    public enum EarlierInterruptionBehavior: Sendable, Hashable {
        /// Default: run the deferred call normally.
        case run
        /// Skip execution and return an immediate non-blocking result so the
        /// model can handle the earlier tool outcome right away.
        case skip
    }

    public var concurrency: Concurrency
    public var phase: Phase
    public var multiplicity: Multiplicity
    public var onEarlierInterruption: EarlierInterruptionBehavior

    public init(
        concurrency: Concurrency = .parallel,
        phase: Phase = .normal,
        multiplicity: Multiplicity = .unlimited,
        onEarlierInterruption: EarlierInterruptionBehavior = .run
    ) {
        self.concurrency = concurrency
        self.phase = phase
        self.multiplicity = multiplicity
        self.onEarlierInterruption = onEarlierInterruption
    }

    public static let `default` = ToolExecutionPolicy()

    public static func serial(lane: String) -> ToolExecutionPolicy {
        ToolExecutionPolicy(concurrency: .serial(lane: lane))
    }

    public static let exclusive = ToolExecutionPolicy(concurrency: .exclusive)

    public static func afterOthers(
        concurrency: Concurrency = .exclusive,
        multiplicity: Multiplicity = .unlimited,
        onEarlierInterruption: EarlierInterruptionBehavior = .run
    ) -> ToolExecutionPolicy {
        ToolExecutionPolicy(
            concurrency: concurrency,
            phase: .afterOthers,
            multiplicity: multiplicity,
            onEarlierInterruption: onEarlierInterruption
        )
    }
}
