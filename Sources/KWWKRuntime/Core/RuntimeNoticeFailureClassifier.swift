import Foundation
import KWWKAI

/// Classifies plain-text upstream failure notices that external CLI runtimes
/// emit inside normal assistant `end_turn` text rather than structured wire
/// errors.
///
/// Hosts observe these as `RuntimeEvent.noticeFailure(ProviderFailure)` so
/// quota, auth, region, verification, and termination failures flow through
/// the same `ProviderFailure` classification and recovery surface as native
/// providers.
public enum RuntimeNoticeFailureClassifier {
    /// Inspect assistant turn text and return a structured `ProviderFailure`
    /// when it matches a known plain-text upstream failure notice.
    public static func classify(_ text: String) -> ProviderFailure? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()

        // 1. Individual quota reached
        if trimmed.contains("⚠ Individual quota reached")
            || lowered.contains("individual quota reached") {
            return ProviderFailure(
                message: trimmed,
                httpStatus: 429,
                providerCode: "usage_limit_reached",
                shouldRetry: false,
                rawStopReason: "notice_individual_quota"
            )
        }

        // 2. Third-party quota reached
        if trimmed.contains("⚠ Third-party quota reached")
            || lowered.contains("third-party quota reached") {
            return ProviderFailure(
                message: trimmed,
                httpStatus: 429,
                providerCode: "usage_limit_reached",
                shouldRetry: false,
                rawStopReason: "notice_third_party_quota"
            )
        }

        // 3. Verification required (account check / policy gate, not a stale token)
        if trimmed.contains("⚠ Verification required")
            || lowered.contains("verification required") {
            return ProviderFailure(
                message: trimmed,
                httpStatus: 403,
                providerCode: "verification_required",
                shouldRetry: false,
                rawStopReason: "notice_verification_required"
            )
        }

        // 4. Unauthenticated (code 401)
        if trimmed.contains("⚠ Unauthenticated (code 401):")
            || lowered.contains("unauthenticated (code 401)") {
            return ProviderFailure(
                message: trimmed,
                httpStatus: 401,
                providerCode: "unauthenticated",
                shouldRetry: false,
                rawStopReason: "notice_unauthenticated"
            )
        }

        // 5. Unsupported user location (FAILED_PRECONDITION)
        if trimmed.contains("FAILED_PRECONDITION")
            && lowered.contains("user location is not supported") {
            return ProviderFailure(
                message: trimmed,
                httpStatus: 400,
                providerCode: "failed_precondition",
                shouldRetry: false,
                rawStopReason: "notice_unsupported_location"
            )
        }

        // 6. Agent execution terminated
        if trimmed.contains("⚠ Agent execution terminated")
            || lowered.contains("agent execution terminated") {
            return ProviderFailure(
                message: trimmed,
                providerCode: "agent_execution_terminated",
                shouldRetry: false,
                rawStopReason: "notice_agent_execution_terminated"
            )
        }

        return nil
    }
}
