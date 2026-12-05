import Foundation
import KWWKAI

/// Classifies plain-text upstream failure notices that external CLI runtimes
/// emit inside normal assistant `end_turn` text rather than structured wire
/// errors.
///
/// Notices are strictly anchored (requiring the trimmed text or a standalone
/// notice line to start with the warning prefix) so normal assistant prose
/// mentioning phrases like "No further verification required" never triggers a
/// false-positive failure.
public enum RuntimeNoticeFailureClassifier {
    /// Maximum length considered for short error-shaped `FAILED_PRECONDITION`
    /// location notices.
    private static let maxLocationErrorLength = 400

    /// Inspect assistant turn text and return a structured `ProviderFailure`
    /// when it matches a known plain-text upstream failure notice.
    public static func classify(_ text: String) -> ProviderFailure? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Check standalone trimmed lines (not inside fenced code blocks) so
        // anchored notices still match when preceded by whitespace or a blank line,
        // while ordinary prose or quoted code examples never match.
        let candidateLines = unquotedTrimmedLines(in: trimmed)

        // 1. Individual quota reached
        if let line = candidateLines.first(where: { $0.hasPrefix("⚠ Individual quota reached") }) {
            return ProviderFailure(
                message: line,
                httpStatus: 429,
                providerCode: "usage_limit_reached",
                shouldRetry: false,
                rawStopReason: "notice_individual_quota"
            )
        }

        // 2. Third-party quota reached
        if let line = candidateLines.first(where: { $0.hasPrefix("⚠ Third-party quota reached") }) {
            return ProviderFailure(
                message: line,
                httpStatus: 429,
                providerCode: "usage_limit_reached",
                shouldRetry: false,
                rawStopReason: "notice_third_party_quota"
            )
        }

        // 3. Verification required (account check / policy gate, not a stale token)
        if let line = candidateLines.first(where: { $0.hasPrefix("⚠ Verification required") }) {
            return ProviderFailure(
                message: line,
                httpStatus: 403,
                providerCode: "verification_required",
                shouldRetry: false,
                rawStopReason: "notice_verification_required"
            )
        }

        // 4. Unauthenticated (code 401)
        if let line = candidateLines.first(where: { $0.hasPrefix("⚠ Unauthenticated (code 401):") }) {
            return ProviderFailure(
                message: line,
                httpStatus: 401,
                providerCode: "unauthenticated",
                shouldRetry: false,
                rawStopReason: "notice_unauthenticated"
            )
        }

        // 5. Unsupported user location (FAILED_PRECONDITION) — restricted strictly
        // to short error-shaped notices rather than arbitrary prose discussing the error.
        if trimmed.count <= maxLocationErrorLength,
           !trimmed.contains("```"),
           let line = candidateLines.first(where: { isUnsupportedLocationErrorLine($0) }) {
            return ProviderFailure(
                message: line,
                httpStatus: 400,
                providerCode: "failed_precondition",
                shouldRetry: false,
                rawStopReason: "notice_unsupported_location"
            )
        }

        // 6. Agent execution terminated
        if let line = candidateLines.first(where: { $0.hasPrefix("⚠ Agent execution terminated") }) {
            return ProviderFailure(
                message: line,
                providerCode: "agent_execution_terminated",
                shouldRetry: false,
                rawStopReason: "notice_agent_execution_terminated"
            )
        }

        return nil
    }

    private static func unquotedTrimmedLines(in text: String) -> [String] {
        var inCodeFence = false
        var lines: [String] = []
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("```") {
                inCodeFence.toggle()
                continue
            }
            if !inCodeFence, !trimmed.isEmpty {
                lines.append(trimmed)
            }
        }
        return lines
    }

    private static func isUnsupportedLocationErrorLine(_ line: String) -> Bool {
        guard line.contains("FAILED_PRECONDITION"),
              line.lowercased().contains("user location is not supported") else {
            return false
        }
        return line.hasPrefix("⚠")
            || line.hasPrefix("FAILED_PRECONDITION")
            || line.hasPrefix("Error:")
            || line.hasPrefix("API Error:")
            || line.hasPrefix("{")
    }
}
