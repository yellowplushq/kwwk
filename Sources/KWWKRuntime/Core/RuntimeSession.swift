import Foundation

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
    func steer(_ text: String) async throws

    /// Switch models in-place within the same runtime when supported.
    func setModel(_ model: String) async throws

    /// Cancel the currently active turn without closing the session.
    func abort() async

    /// Permanently close this session and release all underlying resources
    /// (child processes, loopback servers, temporary files).
    func close() async

    /// Inspect whether the session is fully idle.
    func idleCheck() async -> RuntimeIdleState
}

public extension RuntimeSession {
    func sendPrompt(_ text: String) async throws {
        try await sendPrompt(text, options: RuntimePromptOptions())
    }
}
