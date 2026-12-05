import Foundation

/// Factory and capability descriptor for an execution runtime backend.
public protocol RuntimeDriver: Sendable {
    var id: RuntimeIdentifier { get }
    var capabilities: RuntimeCapabilities { get }

    /// Whether this runtime is available on the current host (for example,
    /// its backing CLI binary exists on `PATH`).
    func isAvailable() async -> Bool

    /// Start a new session on this runtime.
    func openSession(_ config: RuntimeSessionConfig) async throws -> any RuntimeSession

    /// Resume a previously opened session on this runtime.
    func resumeSession(_ resume: RuntimeResumeConfig) async throws -> any RuntimeSession
}
