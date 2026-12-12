import Foundation

/// Error responses of the Google AI Ultra plan endpoint
/// (`:createPerUserQuota`), turned into a `ProviderFailure` for the user.
///
/// The message is always Google's own text, plus a hint where that text does
/// not say what to do (sign in again, upgrade, switch model). Only 429s need
/// a retry decision: a per-minute limit is retried, while the monthly
/// allowance (one pool shared by all plan models) or a model the plan does
/// not include must fail at once.
///
/// Bodies come in three shapes: a JSON object, a JSON array of
/// `google.rpc.Status` objects (401 and gateway 403s), and an SSE
/// `event: error` frame. Ported from pi's `google-interactions-errors.ts`.
enum GoogleInteractionsErrors {
    static let upgradeURL = "https://ai.dev/ultra"
    static let guideURL = "https://ai.dev/connect"
    static let signInAgain = "Run /login to sign in again."
    /// Google sends a short default Retry-After (such as 30 s) when it has no
    /// reset time; only longer values are a reset.
    static let minResetSeconds: Double = 300

    struct ErrorBody: Equatable {
        var message: String
        /// `ErrorInfo.reason`, e.g. `ACCESS_TOKEN_SCOPE_INSUFFICIENT`.
        var reason: String?
        /// The `QuotaFailure` violation: the allowance one when present, else the first.
        var quota: Quota?

        struct Quota: Equatable {
            var allowance: Bool
            var limit: Double?
        }
    }

    enum RateLimit: Equatable {
        case perMinute
        case notOnPlan
        /// `explained`: Google's own text says the allowance is used up and what to do.
        case allowance(explained: Bool, resetSeconds: Double?)
    }

    /// Classify a non-2xx answer. `retryAfterSeconds` is the `Retry-After`
    /// header in seconds, when present.
    static func failure(
        status: Int,
        body: String,
        retryAfterSeconds: Double?,
        modelId: String,
        now: Date = Date()
    ) -> ProviderFailure {
        let error = parseErrorBody(body)
        func message(_ hint: String?) -> String {
            [String(status), error.message, hint].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        }
        var failure: ProviderFailure
        if status == 429 {
            switch classifyRateLimit(error, retryAfterSeconds: retryAfterSeconds) {
            case .perMinute:
                failure = ProviderFailure(message: message(nil), httpStatus: status)
                failure.retryAfterMs = retryAfterSeconds.map { $0 * 1000 }
            case .notOnPlan:
                failure = ProviderFailure(message: message(notOnPlan(modelId)), httpStatus: status, shouldRetry: false)
            case .allowance(let explained, let resetSeconds):
                let resetsIn = resetSeconds.map(formatDuration)
                let learnMore = "Learn more: \(guideURL)"
                // Google's text is kept as the explanation; only the reset
                // time and the guide link are added. No model switch or
                // upgrade link: all plan models share the allowance.
                let hint = explained
                    ? [resetsIn.map { "Resets in \($0)." }, learnMore].compactMap { $0 }.joined(separator: " ")
                    : "Monthly Google AI Ultra allowance reached\(resetsIn.map { " (resets in \($0))" } ?? ""). "
                        + "Use a Gemini API key until then. \(learnMore)"
                failure = ProviderFailure(
                    message: message(hint),
                    httpStatus: status,
                    providerCode: "usage_limit_reached",
                    shouldRetry: false,
                    resetsAt: resetSeconds.map { now.timeIntervalSince1970 + $0 },
                    limitWindow: "month"
                )
            }
        } else {
            failure = ProviderFailure(message: message(hint(status: status, error: error, modelId: modelId)), httpStatus: status)
            failure.retryAfterMs = retryAfterSeconds.map { $0 * 1000 }
        }
        if let reason = error.reason, failure.providerCode == nil { failure.providerCode = reason }
        return failure
    }

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func classifyRateLimit(_ error: ErrorBody, retryAfterSeconds: Double?) -> RateLimit {
        let wait = retryAfterSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        // Google's allowance text, e.g. "You've reached your monthly Google
        // AI Ultra allowance in third-party apps. ...".
        let allowanceMessage = matches(#"reached (?:your monthly|today's) .*?(?:allowance|limit)"#, error.message)
        let sanitizedLimit = firstCapture(
            #"rate limit exceeded(?: for model \S+)? \((?:limit: (\d+) )?(?:tokens|requests|usage|allowance) per (?:month|day)\)"#,
            in: error.message
        )
        let sanitized = sanitizedLimit != nil
        // A tier-upgrade text with no retry time is Google's zero-limit
        // answer for a model or feature outside the plan.
        let upgradeOnly = error.message.contains("Please upgrade your tier")
            && !error.message.contains("Please retry in")
            && wait == nil
        if sanitizedLimit == .some("0") || (!allowanceMessage && (error.quota?.limit == 0 || upgradeOnly)) {
            return .notOnPlan
        }
        let longWait = wait.flatMap { $0 >= minResetSeconds ? $0 : nil }
        if allowanceMessage || sanitized || error.quota?.allowance == true || longWait != nil {
            return .allowance(explained: allowanceMessage, resetSeconds: longWait)
        }
        return .perMinute
    }

    /// Optional capture group 1 of `pattern`: `.some(nil)` when the pattern
    /// matched without it, nil when it did not match.
    private static func firstCapture(_ pattern: String, in text: String) -> String?? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        guard let range = Range(match.range(at: 1), in: text) else { return .some(nil) }
        return .some(String(text[range]))
    }

    private static func hint(status: Int, error: ErrorBody, modelId: String) -> String? {
        if status == 400,
           matches(#"not supported for per-user quota|(?:isn't|aren't) supported for this request"#, error.message) {
            return notOnPlan(modelId)
        }
        if status == 401 { return signInAgain }
        // Flat error bodies carry no `ErrorInfo`, so the message is matched too.
        if status == 403,
           error.reason == "ACCESS_TOKEN_SCOPE_INSUFFICIENT" || matches("insufficient authentication scopes", error.message) {
            return signInAgain
        }
        // The app's project API is disabled or its client blocked; the user
        // cannot fix that.
        if status == 403, error.reason == "SERVICE_DISABLED" || matches("oauth client is not authorized", error.message) {
            return "The Google AI Ultra plan is currently unavailable in kwwk."
        }
        if status == 402 || status == 403 {
            return "Your Google account does not have an eligible Google AI Ultra plan. "
                + "Upgrade at \(upgradeURL), or use a Gemini API key."
        }
        return nil
    }

    static func notOnPlan(_ modelId: String) -> String {
        "\(modelId) is not available on the Google AI Ultra plan. Choose another model."
    }

    /// "12d 4h", "5h 18m" or "7m", rounded up to whole minutes.
    static func formatDuration(_ seconds: Double) -> String {
        let totalMinutes = Int((seconds / 60).rounded(.up))
        let days = totalMinutes / 1440
        let hours = (totalMinutes % 1440) / 60
        let minutes = totalMinutes % 60
        if days > 0 { return "\(days)d \(hours)h" }
        return hours > 0 ? "\(hours)h \(minutes)m" : "\(minutes)m"
    }

    /// Message, `ErrorInfo.reason` and the quota violation from any of the
    /// three body shapes; falls back to the raw text.
    static func parseErrorBody(_ body: String) -> ErrorBody {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let json: String? = trimmed.hasPrefix("{") || trimmed.hasPrefix("[")
            ? trimmed
            : trimmed.split(separator: "\n").first { $0.hasPrefix("data:") }
                .map { String($0.dropFirst(5)).trimmingCharacters(in: .whitespaces) }
        guard let json, let data = json.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) else {
            return ErrorBody(message: trimmed)
        }
        let first: Any? = (parsed as? [Any])?.first ?? parsed
        guard let error = (first as? [String: Any])?["error"] as? [String: Any],
              let message = error["message"] as? String else {
            return ErrorBody(message: trimmed)
        }
        let details = error["details"] as? [[String: Any]] ?? []
        func detail(_ type: String) -> [String: Any]? {
            details.first { String(describing: $0["@type"] ?? "").hasSuffix(type) }
        }
        let reason = detail("google.rpc.ErrorInfo")?["reason"] as? String
        let violations = detail("google.rpc.QuotaFailure")?["violations"] as? [[String: Any]] ?? []
        func isAllowance(_ v: [String: Any]) -> Bool {
            guard let id = v["quotaId"] as? String else { return false }
            return id.range(of: "Month|Per30Days|Week|PerDay", options: .regularExpression) != nil
        }
        let violation = violations.first(where: isAllowance) ?? violations.first
        var quota: ErrorBody.Quota?
        if let violation {
            // `quotaValue` is an int64, which JSON carries as a string.
            let limit: Double? = {
                if let n = violation["quotaValue"] as? NSNumber { return n.doubleValue }
                if let s = violation["quotaValue"] as? String {
                    return Double(s.trimmingCharacters(in: .whitespaces))
                }
                return nil
            }()
            quota = ErrorBody.Quota(allowance: isAllowance(violation), limit: limit)
        }
        return ErrorBody(message: message, reason: reason, quota: quota)
    }
}
