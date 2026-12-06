import Foundation

/// Execution lane policy for an MCP loopback tool call.
public enum MCPToolExecutionLane: Sendable, Hashable {
    /// Runs concurrently without waiting on other tool calls.
    case concurrent
    /// Runs strictly FIFO, one call at a time, within the named lane.
    case serial(laneKey: String)
}

/// Coordinates per-lane execution for loopback MCP tool invocations.
///
/// - Calls assigned to `.serial(laneKey:)` execute strictly FIFO, one at a time,
///   with cancellation support for queued waiters.
/// - Calls assigned to `.concurrent` execute without mutual exclusion.
public actor MCPToolExecutionGuard {
    private struct LaneState {
        var locked = false
        var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    }

    private var lanes: [String: LaneState] = [:]

    public init() {}

    /// Execute `operation` within the requested execution lane.
    public func withLane<T: Sendable>(
        _ lane: MCPToolExecutionLane,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        switch lane {
        case .concurrent:
            return try await operation()

        case .serial(let laneKey):
            try await acquireLane(laneKey)
            defer { releaseLane(laneKey) }
            return try await operation()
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
