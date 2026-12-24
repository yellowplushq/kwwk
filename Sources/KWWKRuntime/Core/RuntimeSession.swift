import Foundation
import KWWKAgent

/// Active conversation session running on a specific `RuntimeDriver`.
public protocol RuntimeSession: Sendable {
    var runtimeId: RuntimeIdentifier { get }
    var runtimeSessionId: String { get async }
    var currentModel: String { get async }
    var events: AsyncThrowingStream<RuntimeEvent, Error> { get }

    /// Send a user prompt turn to the runtime.
    func sendPrompt(_ text: String, options: RuntimePromptOptions) async throws

    /// Interject a mid-turn steering message into an active turn (or start a
    /// turn if the runtime is idle).
    func steer(_ text: String, options: RuntimePromptOptions) async throws

    /// Switch models in-place within the same runtime when supported.
    func setModel(_ model: String) async throws

    /// Cancel the currently active turn without closing the session.
    func abort() async

    /// Permanently close this session and release all underlying resources
    /// (child processes, loopback servers, temporary files).
    func close() async

    /// Inspect whether the session is fully idle.
    func idleCheck() async -> RuntimeIdleState

    /// Register a synchronous-await event listener invoked in strict event
    /// order before turn completion returns.
    @discardableResult
    func subscribe(_ handler: @escaping RuntimeEventListener) -> Unsubscribe

    /// Deterministic fence that waits until every `RuntimeEvent` emitted so far
    /// has been processed by all registered `subscribe` listeners and all
    /// actively iterating `events` stream consumers.
    func drainEvents() async

    /// Replace the session's dynamically registered host/MCP tools in place
    /// (for external loopback servers whose MCP tools connect or change after
    /// startup). Default is a no-op.
    func updateTools(_ tools: [AgentTool], policies: [String: RuntimeToolPolicy]) async
}

public extension RuntimeSession {
    func updateTools(_ tools: [AgentTool], policies: [String: RuntimeToolPolicy]) async {}
    func sendPrompt(_ text: String) async throws {
        try await sendPrompt(text, options: RuntimePromptOptions())
    }

    func steer(_ text: String) async throws {
        try await steer(text, options: RuntimePromptOptions())
    }

    @discardableResult
    func subscribe(_ handler: @escaping RuntimeEventListener) -> Unsubscribe {
        let task = Task {
            do {
                for try await event in events {
                    if Task.isCancelled { break }
                    await handler(event)
                }
            } catch {}
        }
        return { task.cancel() }
    }

    func drainEvents() async {}
}
