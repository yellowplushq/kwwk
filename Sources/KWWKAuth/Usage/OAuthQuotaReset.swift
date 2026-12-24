import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Subscription limit resets: what Claude Code (`/limit-reset`) and OpenAI
// Codex (`rate-limit-reset-credits`) expose and redeem. Kept alongside
// `OAuthUsage` so backend services and CLIs share one wire protocol.

/// What a subscription limit reset gives back, matching Claude Code's reset
/// kinds plus Codex's generic reset credit.
public enum OAuthQuotaResetKind: String, Codable, Sendable, CaseIterable, Hashable {
    /// Refills the 5-hour session limit.
    case session
    /// Refills the 7-day weekly limit.
    case weekly
    /// Gives back to the weekly limit what one specific model used (e.g. Fable).
    case model
    /// Refills all subscription limits.
    case full
    /// A provider-generic reset credit (e.g. ChatGPT / Codex reset credits).
    case credit

    /// Canonical display order across providers.
    public static let displayOrder: [OAuthQuotaResetKind] = [
        .session,
        .weekly,
        .model,
        .full,
        .credit,
    ]
}

/// One kind of limit reset currently held by an account.
public struct OAuthQuotaReset: Codable, Sendable, Equatable, Hashable {
    /// Wire identifier passed back when redeeming this specific kind
    /// (`"session"`, `"weekly"`, `"model"`, `"full"` for Claude; `nil` for
    /// Codex when consuming any available reset credit).
    public var id: String?
    public var kind: OAuthQuotaResetKind
    /// Model display name when `kind == .model` (e.g. `"Fable"`).
    public var model: String?
    /// How many resets of this kind are currently left.
    public var left: Int
    /// Known expiry timestamps in Unix milliseconds, sorted earliest first.
    public var expiries: [Int64]?
    /// Whether one can be redeemed right now (`false` means it can only be
    /// used once the account reaches a limit it refills).
    public var usable: Bool

    public init(
        id: String? = nil,
        kind: OAuthQuotaResetKind,
        model: String? = nil,
        left: Int,
        expiries: [Int64]? = nil,
        usable: Bool
    ) {
        self.id = id
        self.kind = kind
        self.model = model
        self.left = max(0, left)
        if let expiries, !expiries.isEmpty {
            self.expiries = expiries.sorted()
        } else {
            self.expiries = nil
        }
        self.usable = usable
    }
}

/// A full subscription usage reading: rate windows plus any available limit resets.
public struct OAuthUsageReading: Codable, Sendable, Equatable, Hashable {
    public var windows: [OAuthUsageWindow]
    public var resets: [OAuthQuotaReset]

    public init(windows: [OAuthUsageWindow], resets: [OAuthQuotaReset] = []) {
        self.windows = windows
        self.resets = resets
    }
}

/// Normalized outcome of attempting to redeem one limit reset.
public enum OAuthQuotaResetOutcome: String, Codable, Sendable, Equatable, Hashable {
    /// The provider confirmed the rate limit was reset.
    case reset
    /// A retried idempotent request or credit already redeemed.
    case alreadyRedeemed = "already_redeemed"
    /// The account is not currently at a limit that can be reset.
    case nothingToReset = "nothing_to_reset"
    /// No matching reset credits remain on the account.
    case noCredit = "no_credit"
    /// The reset is temporarily unavailable (cooldown, rate limit, or ineligible).
    case unavailable
    /// The provider answered with an unrecognized outcome.
    case unconfirmed
}

/// One provider's wire protocol for redeeming a limit reset.
public protocol OAuthQuotaResetter: Sendable {
    var providerId: String { get }
    func resetQuota(
        _ credentials: OAuthCredentials,
        idempotencyKey: String,
        kind: OAuthQuotaResetKind?,
        using client: HTTPClient
    ) async throws -> OAuthQuotaResetOutcome
}

// MARK: - Anthropic (Claude Code)

/// Reads and redeems Claude Code's subscription limit resets (`juniper_tide`
/// weekly 5-hour reset and `cedar_ember` promotional/launch grants) against
/// Anthropic's OAuth endpoints using Claude Code's CLI headers.
public struct AnthropicQuotaResetter: OAuthQuotaResetter {
    public let providerId = "anthropic"
    public let baseURL: URL

    public init(baseURL: URL = URL(string: "https://api.anthropic.com")!) {
        self.baseURL = baseURL
    }

    /// Claim body sent to `POST /api/organizations/<uuid>/reset_rate_limits`.
    public struct ClaimBody: Codable, Sendable, Equatable {
        public let program: String
        public let grantId: String?
        public let requestId: String?

        enum CodingKeys: String, CodingKey {
            case program
            case grantId = "grant_id"
            case requestId = "request_id"
        }

        public init(program: String, grantId: String? = nil, requestId: String? = nil) {
            self.program = program
            self.grantId = grantId
            self.requestId = requestId
        }
    }

    public enum ClaimDecision: Sendable, Equatable {
        case claim(ClaimBody)
        /// Resets of the requested kind exist, but none can be used right now.
        case noneUsableNow
        /// No resets of the requested kind are held.
        case noCredit
    }

    static func headers(access: String, includeContentType: Bool = false) -> [String: String] {
        var result: [String: String] = [
            "Authorization": "Bearer \(access)",
            "anthropic-beta": "oauth-2025-04-20",
            "User-Agent": AnthropicUsageReader.userAgent,
            "Accept": "application/json",
        ]
        if includeContentType {
            result["Content-Type"] = "application/json"
        }
        return result
    }

    static func usageURL(base: URL) -> URL {
        var components = URLComponents(url: base.appendingPathComponent("api/oauth/usage"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "at_wall", value: "1")]
        return components.url!
    }

    static func withAtWallQuery(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        var items = components.queryItems ?? []
        if !items.contains(where: { $0.name == "at_wall" }) {
            items.append(URLQueryItem(name: "at_wall", value: "1"))
            components.queryItems = items
        }
        return components.url ?? url
    }

    /// Parses all currently held limit resets from an `/api/oauth/usage?at_wall=1` body.
    public static func resets(
        fromJSON body: Data,
        scopedModelName: String? = nil
    ) throws -> [OAuthQuotaReset] {
        let payload = try JSONDecoder().decode(ResetUsagePayload.self, from: body)
        return resets(from: payload, scopedModelName: scopedModelName)
    }

    /// Chooses the reset claim to submit for `kind` (`nil` picks the weekly
    /// 5-hour reset first, then the next usable grant).
    public static func claim(
        fromJSON body: Data,
        idempotencyKey: String,
        kind: OAuthQuotaResetKind? = nil
    ) throws -> ClaimDecision {
        let payload = try JSONDecoder().decode(ResetUsagePayload.self, from: body)
        return claim(from: payload, idempotencyKey: idempotencyKey, kind: kind)
    }

    /// Maps Anthropic's `reset_rate_limits` `result` string to a normalized outcome.
    public static func mapOutcome(_ result: String?) -> OAuthQuotaResetOutcome {
        switch result {
        case "reset":
            return .reset
        case "already_used":
            return .alreadyRedeemed
        case "not_limited":
            return .nothingToReset
        case "cooldown", "ineligible":
            return .unavailable
        default:
            return .unconfirmed
        }
    }

    public func resetQuota(
        _ credentials: OAuthCredentials,
        idempotencyKey: String,
        kind: OAuthQuotaResetKind?,
        using client: HTTPClient
    ) async throws -> OAuthQuotaResetOutcome {
        let (_, usageBody) = try await OAuthUsage.get(
            Self.usageURL(base: baseURL),
            headers: Self.headers(access: credentials.access),
            provider: providerId,
            client: client
        )
        let decision: ClaimDecision
        do {
            decision = try Self.claim(fromJSON: usageBody, idempotencyKey: idempotencyKey, kind: kind)
        } catch {
            throw OAuthUsageError.unavailable(
                providerId: providerId,
                status: nil,
                detail: "undecodable usage body: \(error.displayDescription)"
            )
        }
        let claimBody: ClaimBody
        switch decision {
        case .claim(let body):
            claimBody = body
        case .noneUsableNow:
            return .nothingToReset
        case .noCredit:
            return .noCredit
        }

        let profileURL = baseURL.appendingPathComponent("api/oauth/profile")
        let (profileResponse, profileBody) = try await OAuthUsage.get(
            profileURL,
            headers: Self.headers(access: credentials.access),
            provider: providerId,
            client: client
        )
        let profile = try? JSONDecoder().decode(ProfilePayload.self, from: profileBody)
        guard let orgUUID = profile?.organization?.uuid, Self.isValidOrganizationUUID(orgUUID) else {
            throw OAuthUsageError.unavailable(
                providerId: providerId,
                status: profileResponse.statusCode,
                detail: "Anthropic did not return a valid organization id"
            )
        }

        let resetURL = baseURL.appendingPathComponent("api/organizations/\(orgUUID)/reset_rate_limits")
        let encodedClaim = try JSONEncoder().encode(claimBody)
        let response: HTTPURLResponse
        let body: Data
        do {
            (response, body) = try await client.request(
                url: resetURL,
                method: "POST",
                headers: Self.headers(access: credentials.access, includeContentType: true),
                body: encodedClaim,
                cancellation: nil,
                timeoutSeconds: 25
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OAuthUsageError.unavailable(providerId: providerId, status: nil, detail: error.localizedDescription)
        }
        if response.statusCode == 401 {
            throw OAuthUsageError.unavailable(
                providerId: providerId,
                status: 401,
                detail: String((String(data: body, encoding: .utf8) ?? "").prefix(300))
            )
        }
        if response.statusCode == 429 {
            return .unavailable
        }
        guard (200 ..< 300).contains(response.statusCode) else {
            throw OAuthUsageError.unavailable(
                providerId: providerId,
                status: response.statusCode,
                detail: String((String(data: body, encoding: .utf8) ?? "").prefix(300))
            )
        }
        let reply = try? JSONDecoder().decode(ResetReply.self, from: body)
        return Self.mapOutcome(reply?.result)
    }

    // MARK: Internals

    private struct JuniperTide: Decodable {
        let eligible: Bool?
        let arm: String?
        let available: Bool?

        var isReady: Bool {
            eligible == true && arm == "reset" && available == true
        }
    }

    private struct CedarGrant: Decodable {
        let id: String?
        let resetsLeft: Int?
        let endsAt: String?
        let paused: Bool?
        let usableNow: Bool?
        let givesBackWeekly: Bool?
        let type: String?
        let clears: [String]?

        enum CodingKeys: String, CodingKey {
            case id
            case resetsLeft = "resets_left"
            case endsAt = "ends_at"
            case paused
            case usableNow = "usable_now"
            case givesBackWeekly = "gives_back_weekly"
            case type
            case clears
        }

        var isLive: Bool {
            guard let id, !id.isEmpty, let left = resetsLeft, left > 0 else { return false }
            return paused != true
        }

        var kind: OAuthQuotaResetKind {
            if givesBackWeekly == true || type == "fable" {
                return .model
            }
            if type == "session" { return .session }
            if type == "weekly" { return .weekly }
            if type == "full" { return .full }
            let clears = clears ?? []
            let hasSession = clears.contains("five_hour")
            let hasOther = clears.contains { $0 != "five_hour" }
            if hasSession && !hasOther { return .session }
            if hasOther && !hasSession { return .weekly }
            return .full
        }

        var endsAtMillis: Int64? {
            guard let endsAt, let date = parseFlexibleISO8601(endsAt) else { return nil }
            return Int64(date.timeIntervalSince1970 * 1000)
        }
    }

    private struct CedarEmber: Decodable {
        let eligible: Bool?
        let grants: [CedarGrant]?
        let nextGrantId: String?

        enum CodingKeys: String, CodingKey {
            case eligible
            case grants
            case nextGrantId = "next_grant_id"
        }
    }

    private struct ResetUsagePayload: Decodable {
        let juniperTide: JuniperTide?
        let cedarEmber: CedarEmber?

        enum CodingKeys: String, CodingKey {
            case juniperTide = "juniper_tide"
            case cedarEmber = "cedar_ember"
        }
    }

    private struct ProfilePayload: Decodable {
        struct Organization: Decodable {
            let uuid: String?
        }
        let organization: Organization?
    }

    private struct ResetReply: Decodable {
        let result: String?
    }

    private static func resets(
        from payload: ResetUsagePayload,
        scopedModelName: String?
    ) -> [OAuthQuotaReset] {
        struct Bucket {
            var left: Int = 0
            var usable: Bool = false
            var expiries: [Int64] = []
        }
        var buckets: [OAuthQuotaResetKind: Bucket] = [:]
        func add(_ kind: OAuthQuotaResetKind, left: Int, usable: Bool, endsAt: Int64?) {
            guard left > 0 else { return }
            var bucket = buckets[kind] ?? Bucket()
            bucket.left += left
            bucket.usable = bucket.usable || usable
            if let endsAt {
                bucket.expiries.append(contentsOf: repeatElement(endsAt, count: left))
            }
            buckets[kind] = bucket
        }

        if payload.juniperTide?.isReady == true {
            add(.session, left: 1, usable: true, endsAt: nil)
        }
        if payload.cedarEmber?.eligible == true {
            for grant in payload.cedarEmber?.grants ?? [] where grant.isLive {
                add(
                    grant.kind,
                    left: grant.resetsLeft ?? 0,
                    usable: grant.usableNow == true,
                    endsAt: grant.endsAtMillis
                )
            }
        }

        return OAuthQuotaResetKind.displayOrder.compactMap { kind in
            guard let bucket = buckets[kind], bucket.left > 0 else { return nil }
            return OAuthQuotaReset(
                id: kind.rawValue,
                kind: kind,
                model: kind == .model ? (scopedModelName ?? "Fable") : nil,
                left: bucket.left,
                expiries: bucket.expiries.isEmpty ? nil : bucket.expiries.sorted(),
                usable: bucket.usable
            )
        }
    }

    private static func claim(
        from payload: ResetUsagePayload,
        idempotencyKey: String,
        kind: OAuthQuotaResetKind?
    ) -> ClaimDecision {
        if (kind == nil || kind == .session), payload.juniperTide?.isReady == true {
            return .claim(ClaimBody(program: "juniper_tide"))
        }
        let matchingGrants: [CedarGrant]
        if payload.cedarEmber?.eligible == true {
            matchingGrants = (payload.cedarEmber?.grants ?? []).filter { grant in
                grant.isLive && (kind == nil || grant.kind == kind)
            }
        } else {
            matchingGrants = []
        }

        let usable = matchingGrants
            .enumerated()
            .filter { $0.element.usableNow == true }
            .sorted { lhs, rhs in
                let l = lhs.element.endsAtMillis ?? Int64.max
                let r = rhs.element.endsAtMillis ?? Int64.max
                if l != r { return l < r }
                return lhs.offset < rhs.offset
            }
            .map(\.element)

        let nextGrantID = payload.cedarEmber?.nextGrantId
        let chosen = usable.first { $0.id == nextGrantID } ?? usable.first
        if let chosen, let grantID = chosen.id {
            let digest = SHA256.hash(data: Data(idempotencyKey.utf8))
            let requestID = digest.map { String(format: "%02x", $0) }.joined()
            return .claim(ClaimBody(program: "cedar_ember", grantId: grantID, requestId: requestID))
        }
        let tideEligible = (kind == nil || kind == .session) && payload.juniperTide?.eligible == true
        return (!matchingGrants.isEmpty || tideEligible) ? .noneUsableNow : .noCredit
    }

    private static func isValidOrganizationUUID(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) // 0-9
                || (scalar.value >= 65 && scalar.value <= 90) // A-Z
                || (scalar.value >= 97 && scalar.value <= 122) // a-z
                || scalar.value == 45 // -
        }
    }
}

// MARK: - OpenAI Codex (ChatGPT)

/// Reads and redeems ChatGPT / Codex rate-limit reset credits via
/// `GET /backend-api/wham/rate-limit-reset-credits` and
/// `POST /backend-api/wham/rate-limit-reset-credits/consume`.
public struct OpenAICodexQuotaResetter: OAuthQuotaResetter {
    public let providerId = "openai-codex"
    public let baseURL: URL

    public init(baseURL: URL = URL(string: "https://chatgpt.com/backend-api")!) {
        self.baseURL = baseURL
    }

    static func resolveAccountID(from credentials: OAuthCredentials) throws -> String {
        if case .string(let stored)? = credentials.extras["accountId"], !stored.isEmpty {
            return stored
        }
        if let claimed = OpenAICodexOAuthProvider.extractAccountId(fromJWT: credentials.access), !claimed.isEmpty {
            return claimed
        }
        throw OAuthUsageError.unavailable(
            providerId: "openai-codex",
            status: nil,
            detail: "the stored login carries no ChatGPT account id"
        )
    }

    /// First-party Codex CLI originator & User-Agent sent to ChatGPT's
    /// `/backend-api/wham/...` reset endpoints, matching `codex-rs` and `monoid`.
    public static let originator = "codex_cli_rs"
    public static let userAgent = "codex_cli_rs"

    static func headers(access: String, accountId: String, includeContentType: Bool = false) -> [String: String] {
        var result: [String: String] = [
            "Authorization": "Bearer \(access)",
            "ChatGPT-Account-Id": accountId,
            "Accept": "application/json",
            "User-Agent": Self.userAgent,
            "originator": Self.originator,
        ]
        if includeContentType {
            result["Content-Type"] = "application/json"
        }
        return result
    }

    /// Parses reset credits from a `/wham/usage` response, optionally enriched
    /// with `/wham/rate-limit-reset-credits` detail JSON.
    public static func resets(fromUsageJSON usageBody: Data, detailJSON: Data? = nil) -> [OAuthQuotaReset] {
        let usage = try? JSONDecoder().decode(UsageResetEnvelope.self, from: usageBody)
        guard var summary = usage?.rateLimitResetCredits?.normalized() else {
            return []
        }
        if let detailJSON,
           let detail = try? JSONDecoder().decode(ResetCreditsBlock.self, from: detailJSON),
           detail.credits != nil
        {
            let detailCount = detail.availableCount ?? summary.count
            let detailExpiries = detail.availableExpiries(limit: detailCount)
            if detailCount != summary.count {
                // Newer detail response owns both count and expiry list.
                summary = NormalizedSummary(count: detailCount, expiries: detailExpiries)
            } else if detailExpiries.count > summary.expiries.count {
                // Never discard expiry dates already present in the summary.
                summary = NormalizedSummary(count: detailCount, expiries: detailExpiries)
            }
        }
        guard summary.count > 0 else { return [] }
        return [
            OAuthQuotaReset(
                id: nil,
                kind: .credit,
                model: nil,
                left: summary.count,
                expiries: summary.expiries.isEmpty ? nil : summary.expiries,
                usable: true
            ),
        ]
    }

    /// Maps Codex's `/wham/rate-limit-reset-credits/consume` `code` string to a normalized outcome.
    public static func mapOutcome(_ code: String?) -> OAuthQuotaResetOutcome {
        switch code {
        case "reset":
            return .reset
        case "already_redeemed":
            return .alreadyRedeemed
        case "nothing_to_reset":
            return .nothingToReset
        case "no_credit":
            return .noCredit
        default:
            return .unconfirmed
        }
    }

    public func resetQuota(
        _ credentials: OAuthCredentials,
        idempotencyKey: String,
        kind: OAuthQuotaResetKind?,
        using client: HTTPClient
    ) async throws -> OAuthQuotaResetOutcome {
        _ = kind
        let accountId = try Self.resolveAccountID(from: credentials)
        let consumeURL = baseURL.appendingPathComponent("wham/rate-limit-reset-credits/consume")
        let requestBody = try JSONEncoder().encode(ConsumeRequest(redeemRequestId: idempotencyKey))
        let response: HTTPURLResponse
        let body: Data
        do {
            (response, body) = try await client.request(
                url: consumeURL,
                method: "POST",
                headers: Self.headers(access: credentials.access, accountId: accountId, includeContentType: true),
                body: requestBody,
                cancellation: nil,
                timeoutSeconds: 15
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OAuthUsageError.unavailable(providerId: providerId, status: nil, detail: error.localizedDescription)
        }
        if response.statusCode == 401 {
            throw OAuthUsageError.unavailable(
                providerId: providerId,
                status: 401,
                detail: String((String(data: body, encoding: .utf8) ?? "").prefix(300))
            )
        }
        if response.statusCode == 429 {
            return .unavailable
        }
        guard (200 ..< 300).contains(response.statusCode) else {
            throw OAuthUsageError.unavailable(
                providerId: providerId,
                status: response.statusCode,
                detail: String((String(data: body, encoding: .utf8) ?? "").prefix(300))
            )
        }
        let reply = try? JSONDecoder().decode(ConsumeResponse.self, from: body)
        return Self.mapOutcome(reply?.code)
    }

    // MARK: Internals

    private struct NormalizedSummary {
        let count: Int
        let expiries: [Int64]
    }

    private struct UsageResetEnvelope: Decodable {
        let rateLimitResetCredits: ResetCreditsBlock?

        enum CodingKeys: String, CodingKey {
            case rateLimitResetCredits = "rate_limit_reset_credits"
            case rateLimitResetCreditsCamel = "rateLimitResetCredits"
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            rateLimitResetCredits = try container.decodeIfPresent(ResetCreditsBlock.self, forKey: .rateLimitResetCredits)
                ?? container.decodeIfPresent(ResetCreditsBlock.self, forKey: .rateLimitResetCreditsCamel)
        }
    }

    private struct ResetCreditsBlock: Decodable {
        let availableCount: Int?
        let credits: [CreditEntry]?

        enum CodingKeys: String, CodingKey {
            case availableCountSnake = "available_count"
            case availableCountCamel = "availableCount"
            case credits
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            availableCount = try container.decodeIfPresent(Int.self, forKey: .availableCountSnake)
                ?? container.decodeIfPresent(Int.self, forKey: .availableCountCamel)
            credits = try container.decodeIfPresent([CreditEntry].self, forKey: .credits)
        }

        func normalized() -> NormalizedSummary? {
            guard let count = availableCount, count >= 0 else { return nil }
            return NormalizedSummary(count: count, expiries: availableExpiries(limit: count))
        }

        func availableExpiries(limit: Int) -> [Int64] {
            guard limit > 0, let credits else { return [] }
            let dates = credits.compactMap { entry -> Int64? in
                guard entry.status == "available" else { return nil }
                guard let ms = entry.expiresAtMillis, ms > 0 else { return nil }
                return ms
            }.sorted()
            return Array(dates.prefix(limit))
        }
    }

    private struct CreditEntry: Decodable {
        let status: String?
        let expiresAtMillis: Int64?

        enum CodingKeys: String, CodingKey {
            case status
            case expiresAtSnake = "expires_at"
            case expiresAtCamel = "expiresAt"
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            status = try container.decodeIfPresent(String.self, forKey: .status)
            expiresAtMillis = Self.decodeTimestampMillis(container, forKey: .expiresAtSnake)
                ?? Self.decodeTimestampMillis(container, forKey: .expiresAtCamel)
        }

        private static func decodeTimestampMillis(
            _ container: KeyedDecodingContainer<CodingKeys>,
            forKey key: CodingKeys
        ) -> Int64? {
            if let numeric = (try? container.decodeIfPresent(Double.self, forKey: key)) ?? nil,
               numeric.isFinite, numeric > 0
            {
                // Epoch seconds (~1.7e9) vs epoch milliseconds (~1.7e12).
                return numeric >= 1_000_000_000_000 ? Int64(numeric) : Int64(numeric * 1000)
            }
            if let text = (try? container.decodeIfPresent(String.self, forKey: key)) ?? nil,
               let date = parseFlexibleISO8601(text)
            {
                return Int64(date.timeIntervalSince1970 * 1000)
            }
            return nil
        }
    }

    private struct ConsumeRequest: Encodable {
        let redeemRequestId: String

        enum CodingKeys: String, CodingKey {
            case redeemRequestId = "redeem_request_id"
        }
    }

    private struct ConsumeResponse: Decodable {
        let code: String?
    }
}

private func parseFlexibleISO8601(_ text: String) -> Date? {
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = fractional.date(from: text) {
        return date
    }
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    return plain.date(from: text)
}
