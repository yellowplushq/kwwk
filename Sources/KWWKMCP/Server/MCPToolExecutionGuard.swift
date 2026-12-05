import Foundation

/// Execution lane policy for an MCP loopback tool call.
public enum MCPToolExecutionLane: Sendable, Hashable {
    /// Runs concurrently without waiting on other tool calls.
    case concurrent
    /// Runs strictly FIFO, one call at a time, within the named lane.
    case serial(laneKey: String)
}

/// Outcome returned by a loopback MCP tool handler.
///
/// Hosts that support approval gates or held drafts (such as pausing a turn
/// until a human confirms a side effect) can set `isHeld = true` and
/// `interruptsDeferredTools = true` so remaining queued or subsequent tool
/// calls in the same turn short-circuit cleanly. A tool allowed to run while
/// held can clear the hold for subsequent tools in the same turn by returning
/// `releasesHold = true` (or via `MCPRegisteredTool.releasesHoldOnSuccess`).
public struct MCPToolCallOutcome: Sendable, Hashable {
    public var result: MCPCallToolResult
    public var isHeld: Bool
    public var interruptsDeferredTools: Bool
    public var heldReason: String?
    /// When true and `!isHeld && !result.isError`, releases an active hold in
    /// the same hold generation so subsequent tools in the same turn proceed.
    public var releasesHold: Bool

    public init(
        result: MCPCallToolResult,
        isHeld: Bool = false,
        interruptsDeferredTools: Bool = false,
        heldReason: String? = nil,
        releasesHold: Bool = false
    ) {
        self.result = result
        self.isHeld = isHeld
        self.interruptsDeferredTools = interruptsDeferredTools
        self.heldReason = heldReason
        self.releasesHold = releasesHold
    }

    public static func completed(_ result: MCPCallToolResult, releasesHold: Bool = false) -> Self {
        Self(result: result, releasesHold: releasesHold)
    }

    public static func held(
        _ result: MCPCallToolResult,
        reason: String? = nil,
        interruptsDeferredTools: Bool = true
    ) -> Self {
        Self(
            result: result,
            isHeld: true,
            interruptsDeferredTools: interruptsDeferredTools,
            heldReason: reason,
            releasesHold: false
        )
    }
}

/// Coordinates serial execution lanes and held-draft short-circuiting for
/// loopback MCP tool invocations.
///
/// - Calls assigned to `.serial(laneKey:)` execute strictly FIFO, one at a time,
///   with cancellation support for queued waiters.
/// - Calls assigned to `.concurrent` execute without mutual exclusion.
/// - When any call returns an outcome with `isHeld == true` and
///   `interruptsDeferredTools == true`, the guard enters a held state and
///   short-circuits subsequent calls (and any queued lane waiters that wake up
///   after the hold was set) until `resetHold()` is called or an eligible
///   in-turn tool releases the hold (`releasesHoldOnSuccess` / `outcome.releasesHold`).
/// - A monotonic `holdGeneration` counter incremented by `resetHold()` ensures
///   a late `.concurrent` call from an earlier turn can never latch or mutate
///   a subsequent turn's hold state.
public actor MCPToolExecutionGuard {
    private struct LaneState {
        var locked = false
        var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    }

    private var lanes: [String: LaneState] = [:]
    private var held = false
    private var interruptDeferred = false
    private var currentHeldReason: String?
    private var holdGeneration: UInt64 = 0

    public init() {}

    /// Whether the guard is currently holding deferred tool execution.
    public var isHeld: Bool { held }

    /// Optional human-readable reason associated with the current hold.
    public var heldReason: String? { currentHeldReason }

    /// Whether deferred tool calls should be short-circuited while held.
    public var interruptsDeferredTools: Bool { held && interruptDeferred }

    /// Explicitly place the guard into a held state.
    public func markHeld(reason: String? = nil, interruptsDeferredTools: Bool = true) {
        held = true
        interruptDeferred = interruptsDeferredTools
        currentHeldReason = reason
    }

    /// Clear any held state and advance the hold generation so subsequent turns
    /// execute cleanly without interference from late in-flight calls.
    public func resetHold() {
        holdGeneration &+= 1
        held = false
        interruptDeferred = false
        currentHeldReason = nil
    }

    /// Execute `operation` under the specified lane and hold policy.
    public func execute(
        toolName: String,
        lane: MCPToolExecutionLane = .concurrent,
        allowWhileHeld: Bool = false,
        releasesHoldOnSuccess: Bool = false,
        operation: @Sendable () async throws -> MCPToolCallOutcome
    ) async throws -> MCPToolCallOutcome {
        if let shortCircuited = shortCircuitOutcomeIfHeld(toolName: toolName, allowWhileHeld: allowWhileHeld) {
            return shortCircuited
        }

        switch lane {
        case .concurrent:
            let startingGeneration = holdGeneration
            let outcome = try await operation()
            applyOutcomeTransition(
                outcome,
                startingGeneration: startingGeneration,
                releasesHoldOnSuccess: releasesHoldOnSuccess
            )
            return outcome

        case .serial(let laneKey):
            try await acquireLane(laneKey)
            defer { releaseLane(laneKey) }

            // Re-check after waking from the FIFO queue: an earlier call in
            // this lane may have transitioned the guard into a held state.
            if let shortCircuited = shortCircuitOutcomeIfHeld(toolName: toolName, allowWhileHeld: allowWhileHeld) {
                return shortCircuited
            }

            let startingGeneration = holdGeneration
            let outcome = try await operation()
            applyOutcomeTransition(
                outcome,
                startingGeneration: startingGeneration,
                releasesHoldOnSuccess: releasesHoldOnSuccess
            )
            return outcome
        }
    }

    private func shortCircuitOutcomeIfHeld(toolName: String, allowWhileHeld: Bool) -> MCPToolCallOutcome? {
        guard held, interruptDeferred, !allowWhileHeld else { return nil }
        let detail = currentHeldReason.map { " (\($0))" } ?? ""
        let message = "Tool call '\(toolName)' deferred because execution is currently held\(detail)."
        return MCPToolCallOutcome(
            result: MCPCallToolResult(content: [.text(message)], isError: false),
            isHeld: true,
            interruptsDeferredTools: true,
            heldReason: currentHeldReason
        )
    }

    private func applyOutcomeTransition(
        _ outcome: MCPToolCallOutcome,
        startingGeneration: UInt64,
        releasesHoldOnSuccess: Bool
    ) {
        // Ignore transitions from calls started before a turn boundary `resetHold()`.
        guard holdGeneration == startingGeneration else { return }

        if outcome.isHeld && outcome.interruptsDeferredTools {
            held = true
            interruptDeferred = true
            if let reason = outcome.heldReason, !reason.isEmpty {
                currentHeldReason = reason
            }
            return
        }

        if !outcome.isHeld && !outcome.result.isError && (releasesHoldOnSuccess || outcome.releasesHold) {
            held = false
            interruptDeferred = false
            currentHeldReason = nil
        }
    }

    private func acquireLane(_ key: String) async throws {
        if lanes[key]?.locked != true {
            var lane = lanes[key] ?? LaneState()
            lane.locked = true
            lanes[key] = lane
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                var lane = lanes[key] ?? LaneState()
                if !lane.locked {
                    lane.locked = true
                    lanes[key] = lane
                    continuation.resume()
                    return
                }
                lane.waiters.append((id: waiterID, continuation: continuation))
                lanes[key] = lane
            }
        } onCancel: {
            Task { await self.cancelWaiter(laneKey: key, waiterID: waiterID) }
        }
    }

    private func cancelWaiter(laneKey: String, waiterID: UUID) {
        guard var lane = lanes[laneKey],
              let index = lane.waiters.firstIndex(where: { $0.id == waiterID }) else {
            return
        }
        let waiter = lane.waiters.remove(at: index)
        lanes[laneKey] = lane
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func releaseLane(_ key: String) {
        guard var lane = lanes[key] else { return }
        if !lane.waiters.isEmpty {
            let next = lane.waiters.removeFirst()
            lanes[key] = lane
            next.continuation.resume()
        } else {
            lanes.removeValue(forKey: key)
        }
    }
}
