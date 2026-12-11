import Foundation
import NIOConcurrencyHelpers
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Provider-agnostic account profile metadata: who a stored OAuth login belongs
// to (email, handle/display name, organization, plan tier, and stable dedup
// identity). Read offline from already-stored credentials (`extras` / JWT
// claims) or fetched live from a provider's profile/userinfo endpoint with the
// stored token. Read-only — never rotates refresh tokens.

/// Normalized non-secret account profile for a stored provider login.
public struct OAuthAccountProfile: Codable, Sendable, Equatable, Hashable {
    /// Stable per-user identifier for account deduplication (lowercased).
    /// Never an organization or workspace ID alone: multiple seats in one
    /// team/workspace share those IDs.
    public var identity: String?
    /// Email address reported by the provider, when available.
    public var email: String?
    /// Human-readable name or handle (e.g. `@octocat`, display name, nickname).
    public var displayName: String?
    /// Organization or workspace name, when applicable.
    public var organization: String?
    /// Subscription plan or tier label, when reported (e.g. `"Claude Max"`, `"Pro"`).
    public var plan: String?

    public init(
        identity: String? = nil,
        email: String? = nil,
        displayName: String? = nil,
        organization: String? = nil,
        plan: String? = nil
    ) {
        self.identity = Self.trimmedLowercased(identity)
        self.email = Self.trimmed(email)
        self.displayName = Self.trimmed(displayName)
        self.organization = Self.trimmed(organization)
        self.plan = Self.trimmed(plan)
    }

    /// True when every field is absent.
    public var isEmpty: Bool {
        identity == nil && email == nil && displayName == nil && organization == nil && plan == nil
    }

    /// Best human-readable identifier to distinguish this account in a list
    /// (email first, else display name / handle). Never returns an opaque UUID
    /// or token hash.
    public var preferredLabel: String? {
        email ?? displayName
    }

    /// Canonical lowercase deduplication key.
    public var dedupIdentity: String? {
        identity ?? email?.lowercased()
    }

    /// Fill any missing fields from `fallback` while keeping this profile's
    /// fresher non-nil values.
    public func merging(fallback: OAuthAccountProfile?) -> OAuthAccountProfile {
        guard let fallback else { return self }
        return OAuthAccountProfile(
            identity: identity ?? fallback.identity,
            email: email ?? fallback.email,
            displayName: displayName ?? fallback.displayName,
            organization: organization ?? fallback.organization,
            plan: plan ?? fallback.plan
        )
    }

    /// Write standardized non-secret profile fields into `extras` so they
    /// round-trip through `oauth.json` and backend storage.
    public func applying(to extras: inout [String: JSONValue]) {
        if let email {
            extras["email"] = .string(email)
        }
        if let displayName {
            extras["accountName"] = .string(displayName)
        }
        if let organization {
            extras["organizationName"] = .string(organization)
        }
        if let plan {
            extras["planLabel"] = .string(plan)
        }
        if let identity,
           identity != email?.lowercased(),
           extras["uid"] == nil, extras["userId"] == nil, extras["user_id"] == nil {
            extras["userId"] = .string(identity)
        }
    }

    static func trimmed(_ value: String?) -> String? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return raw
    }

    static func trimmedLowercased(_ value: String?) -> String? {
        trimmed(value)?.lowercased()
    }
}

/// Why a live account profile fetch produced nothing. A profile failure never
/// invalidates the underlying login.
public enum OAuthAccountProfileError: Error, LocalizedError, Sendable, Equatable {
    /// The provider asked to back off for this many seconds.
    case rateLimited(retryAfterSeconds: Int)
    /// The access token was rejected with HTTP 401; the authority may refresh
    /// once and retry.
    case unauthorized(providerId: String, detail: String)
    /// The credential permanently lacks permission/scope to read a profile
    /// (for example a `claude setup-token` carrying only `user:inference`).
    case unsupportedScope(providerId: String, detail: String)
    /// The profile endpoint could not be reached or parsed.
    case unavailable(providerId: String, status: Int?, detail: String)

    public var errorDescription: String? {
        switch self {
        case .rateLimited(let seconds):
            "account profile is rate limited for \(seconds) s"
        case .unauthorized(let providerId, let detail):
            "the \(providerId) profile endpoint returned 401: \(detail)"
        case .unsupportedScope(let providerId, let detail):
            "this \(providerId) login does not have permission to read account profile: \(detail)"
        case .unavailable(let providerId, let status?, let detail):
            "the \(providerId) profile endpoint returned \(status): \(detail)"
        case .unavailable(let providerId, nil, let detail):
            "the \(providerId) profile endpoint could not be read: \(detail)"
        }
    }
}

/// One provider's account profile protocol: offline extraction from stored
/// credentials plus an optional live network read.
public protocol OAuthAccountProfileReader: Sendable {
    var providerId: String { get }

    /// Whether `fetchProfile` performs a remote request when `localProfile`
    /// does not already carry a readable account identifier.
    var supportsRemoteFetch: Bool { get }

    /// Pure offline extraction from stored credentials (`extras` and/or JWT
    /// claims), with zero network calls.
    func localProfile(from credentials: OAuthCredentials) -> OAuthAccountProfile?

    /// Live remote fetch of the account profile using the stored credentials.
    /// Returns `nil` when this specific credential cannot query a remote
    /// profile (for example a refresh-less setup token).
    func fetchProfile(
        _ credentials: OAuthCredentials,
        using client: HTTPClient
    ) async throws -> OAuthAccountProfile?
}

public extension OAuthAccountProfileReader {
    var supportsRemoteFetch: Bool { true }

    func localProfile(from credentials: OAuthCredentials) -> OAuthAccountProfile? {
        OAuthAccountProfiles.genericLocalProfile(from: credentials)
    }

    func fetchProfile(
        _ credentials: OAuthCredentials,
        using client: HTTPClient
    ) async throws -> OAuthAccountProfile? {
        localProfile(from: credentials)
    }
}

/// Registry and provider-agnostic entry points for account profile resolution.
public enum OAuthAccountProfiles {
    package static let builtInReaders: [String: any OAuthAccountProfileReader] = Dictionary(
        uniqueKeysWithValues: ([
            AnthropicAccountProfileReader(),
            OpenAICodexAccountProfileReader(),
            GitHubCopilotAccountProfileReader(),
            CursorAccountProfileReader(),
            XaiAccountProfileReader(),
        ] as [any OAuthAccountProfileReader]).map { ($0.providerId, $0) }
    )

    private static let dynamicReaders = NIOLockedValueBox<[String: any OAuthAccountProfileReader]>([:])

    /// Register (or replace) a host-provided account profile reader.
    public static func register(_ reader: any OAuthAccountProfileReader) {
        dynamicReaders.withLockedValue { $0[reader.providerId] = reader }
    }

    /// Remove a previously registered dynamic profile reader.
    public static func unregister(providerId: String) {
        dynamicReaders.withLockedValue { _ = $0.removeValue(forKey: providerId) }
    }

    /// All known profile readers (built-in plus dynamically registered).
    public static var readers: [String: any OAuthAccountProfileReader] {
        let dynamic = dynamicReaders.withLockedValue { $0 }
        guard !dynamic.isEmpty else { return builtInReaders }
        return builtInReaders.merging(dynamic) { _, override in override }
    }

    /// Specific reader for `providerId`, or `nil` if the provider relies on the
    /// generic extras/JWT fallback.
    public static func reader(for providerId: String) -> (any OAuthAccountProfileReader)? {
        if let custom = dynamicReaders.withLockedValue({ $0[providerId] }) {
            return custom
        }
        return builtInReaders[providerId]
    }

    /// True when `providerId` has a reader capable of fetching a profile over
    /// the network.
    public static func hasRemoteReader(for providerId: String) -> Bool {
        reader(for: providerId)?.supportsRemoteFetch == true
    }

    /// Offline profile extraction for any provider. Uses the provider's reader
    /// when registered and falls back to generic `extras` + JWT parsing so
    /// every provider participates automatically.
    public static func localProfile(
        providerId: String,
        credentials: OAuthCredentials
    ) -> OAuthAccountProfile? {
        let generic = genericLocalProfile(from: credentials)
        let specific = reader(for: providerId)?.localProfile(from: credentials)
        let merged = specific?.merging(fallback: generic) ?? generic
        return merged?.isEmpty == false ? merged : nil
    }

    /// Live profile resolution for any provider. Runs the provider's remote
    /// reader when registered and merges its result with offline `localProfile`.
    public static func fetchProfile(
        providerId: String,
        credentials: OAuthCredentials,
        using client: HTTPClient
    ) async throws -> OAuthAccountProfile? {
        let local = localProfile(providerId: providerId, credentials: credentials)
        guard let reader = reader(for: providerId), reader.supportsRemoteFetch else {
            return local
        }
        let remote = try await reader.fetchProfile(credentials, using: client)
        let merged = remote?.merging(fallback: local) ?? local
        return merged?.isEmpty == false ? merged : nil
    }

    // MARK: - Generic offline extraction

    /// Provider-agnostic offline extraction from standard `extras` keys and
    /// standard OIDC/JWT payload claims on `credentials.access`.
    public static func genericLocalProfile(from credentials: OAuthCredentials) -> OAuthAccountProfile? {
        let extras = credentials.extras
        let extraString: ([String]) -> String? = { keys in
            for key in keys {
                if case .string(let raw)? = extras[key],
                   let cleaned = OAuthAccountProfile.trimmed(raw) {
                    return cleaned
                }
            }
            return nil
        }

        let jwtClaims = decodeJWTClaims(credentials.access)
        let jwtString: ([String]) -> String? = { keys in
            guard let jwtClaims else { return nil }
            for key in keys {
                if let raw = jwtClaims[key] as? String,
                   let cleaned = OAuthAccountProfile.trimmed(raw) {
                    return cleaned
                }
            }
            return nil
        }

        let email = extraString(["email"]) ?? jwtString(["email"])
        let displayName = extraString(["accountName", "displayName", "name", "login", "username"])
            ?? jwtString(["name", "preferred_username", "nickname"])
        let organization = extraString(["organizationName", "organization", "orgName"])
        let plan = extraString(["planLabel", "plan"])
        let identity = extraString(["email", "uid", "userId", "user_id", "login", "username", "sub"])
            ?? jwtString(["email", "sub"])

        let profile = OAuthAccountProfile(
            identity: identity,
            email: email,
            displayName: displayName,
            organization: organization,
            plan: plan
        )
        return profile.isEmpty ? nil : profile
    }

    /// Decode a JWT's base64url payload object without verifying signatures
    /// (for non-secret display/dedup claims only).
    public static func decodeJWTClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload.append("=") }
        guard let data = Data(base64Encoded: payload),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    /// Shared request helper mapping HTTP statuses to `OAuthAccountProfileError`.
    static func request(
        _ url: URL,
        method: String = "GET",
        headers: [String: String],
        body requestBody: Data? = nil,
        provider: String,
        timeoutSeconds: TimeInterval = 10,
        client: HTTPClient
    ) async throws -> (HTTPURLResponse, Data) {
        let response: HTTPURLResponse
        let body: Data
        do {
            (response, body) = try await client.request(
                url: url,
                method: method,
                headers: headers,
                body: requestBody,
                cancellation: nil,
                timeoutSeconds: timeoutSeconds
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OAuthAccountProfileError.unavailable(
                providerId: provider,
                status: nil,
                detail: error.localizedDescription
            )
        }

        let snippet = String((String(data: body, encoding: .utf8) ?? "").prefix(300))
        if response.statusCode == 429 {
            let retryAfter = response.value(forHTTPHeaderField: "Retry-After")
            throw OAuthAccountProfileError.rateLimited(
                retryAfterSeconds: OAuthUsage.retryAfterSeconds(retryAfter)
            )
        }
        if response.statusCode == 401 {
            throw OAuthAccountProfileError.unauthorized(providerId: provider, detail: snippet)
        }
        if response.statusCode == 403 {
            let lowered = snippet.lowercased()
            let scopeMarkers = [
                "user:profile",
                "insufficient_scope",
                "missing_scope",
                "oauth_not_allowed_for_organization",
                "organization_disabled",
            ]
            if scopeMarkers.contains(where: lowered.contains) {
                throw OAuthAccountProfileError.unsupportedScope(providerId: provider, detail: snippet)
            }
            throw OAuthAccountProfileError.unavailable(providerId: provider, status: 403, detail: snippet)
        }
        if response.statusCode >= 400 {
            throw OAuthAccountProfileError.unavailable(
                providerId: provider,
                status: response.statusCode,
                detail: snippet
            )
        }
        return (response, body)
    }
}

// MARK: - Anthropic (Claude Pro / Max / Claude Code)

/// Reads account email, display name, organization, and subscription tier from
/// Anthropic's OAuth token responses and `GET https://api.anthropic.com/api/oauth/profile`.
public struct AnthropicAccountProfileReader: OAuthAccountProfileReader {
    public let providerId = "anthropic"
    public let url: URL

    public init(url: URL = URL(string: "https://api.anthropic.com/api/oauth/profile")!) {
        self.url = url
    }

    /// Extract profile fields from an Anthropic `/v1/oauth/token` or
    /// `/api/oauth/profile` JSON body.
    public static func profile(fromJSON data: Data) -> OAuthAccountProfile? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let account = root["account"] as? [String: Any]
        let org = root["organization"] as? [String: Any]

        let email = firstString(account, ["email", "email_address", "emailAddress"])
            ?? firstString(root, ["email", "email_address", "emailAddress"])
        let uuid = firstString(account, ["uuid", "id"])
        let displayName = firstString(account, ["display_name", "full_name", "name"])
        let orgName = firstString(org, ["name"])
        let plan = planLabel(account: account, organization: org)

        let profile = OAuthAccountProfile(
            identity: email ?? uuid,
            email: email,
            displayName: displayName,
            organization: orgName,
            plan: plan
        )
        return profile.isEmpty ? nil : profile
    }

    public func fetchProfile(
        _ credentials: OAuthCredentials,
        using client: HTTPClient
    ) async throws -> OAuthAccountProfile? {
        // Refresh-less Anthropic tokens (`claude setup-token`) carry only
        // `user:inference` and always fail `/api/oauth/profile` with 403.
        guard !credentials.refresh.isEmpty else {
            return localProfile(from: credentials)
        }
        let (_, body) = try await OAuthAccountProfiles.request(
            url,
            headers: [
                "Authorization": "Bearer \(credentials.access)",
                "anthropic-beta": "oauth-2025-04-20",
                "User-Agent": AnthropicUsageReader.userAgent,
                "Accept": "application/json",
            ],
            provider: providerId,
            client: client
        )
        guard let profile = Self.profile(fromJSON: body) else {
            return localProfile(from: credentials)
        }
        return profile
    }

    private static func firstString(_ dict: [String: Any]?, _ keys: [String]) -> String? {
        guard let dict else { return nil }
        for key in keys {
            if let value = dict[key] as? String,
               let trimmed = OAuthAccountProfile.trimmed(value) {
                return trimmed
            }
        }
        return nil
    }

    private static func planLabel(account: [String: Any]?, organization: [String: Any]?) -> String? {
        if let tier = firstString(organization, ["rate_limit_tier"])?.lowercased() {
            if tier.contains("max_20x") { return "Claude Max 20x" }
            if tier.contains("max_5x") { return "Claude Max 5x" }
            if tier.contains("max") { return "Claude Max" }
            if tier.contains("pro") { return "Claude Pro" }
            if tier.contains("team") { return "Claude Team" }
            if tier.contains("enterprise") { return "Claude Enterprise" }
        }
        if let orgType = firstString(organization, ["organization_type"])?.lowercased() {
            switch orgType {
            case "claude_max": return "Claude Max"
            case "claude_pro": return "Claude Pro"
            case "claude_team": return "Claude Team"
            case "claude_enterprise": return "Claude Enterprise"
            default: break
            }
        }
        if account?["has_claude_max"] as? Bool == true { return "Claude Max" }
        if account?["has_claude_pro"] as? Bool == true { return "Claude Pro" }
        return nil
    }
}

// MARK: - OpenAI Codex (ChatGPT subscription)

/// Offline profile extraction from OpenAI Codex's JWT claims (`email`,
/// `chatgpt_user_id`, `chatgpt_account_id`, `chatgpt_plan_type`).
public struct OpenAICodexAccountProfileReader: OAuthAccountProfileReader {
    public let providerId = "openai-codex"
    public let supportsRemoteFetch = false

    public init() {}

    public func localProfile(from credentials: OAuthCredentials) -> OAuthAccountProfile? {
        let generic = OAuthAccountProfiles.genericLocalProfile(from: credentials)
        guard let claims = OAuthAccountProfiles.decodeJWTClaims(credentials.access) else {
            return generic
        }
        let profileClaim = claims["https://api.openai.com/profile"] as? [String: Any]
        let authClaim = claims["https://api.openai.com/auth"] as? [String: Any]

        let email = (profileClaim?["email"] as? String)
            .flatMap(OAuthAccountProfile.trimmed)
            ?? (claims["email"] as? String).flatMap(OAuthAccountProfile.trimmed)
        let name = (profileClaim?["name"] as? String).flatMap(OAuthAccountProfile.trimmed)
            ?? (claims["name"] as? String).flatMap(OAuthAccountProfile.trimmed)

        let identity: String? = {
            if let userId = (authClaim?["chatgpt_user_id"] as? String).flatMap(OAuthAccountProfile.trimmed) {
                if let workspaceId = (authClaim?["chatgpt_account_id"] as? String).flatMap(OAuthAccountProfile.trimmed) {
                    return "\(workspaceId.lowercased()):\(userId.lowercased())"
                }
                return userId.lowercased()
            }
            return email?.lowercased() ?? (claims["sub"] as? String).flatMap(OAuthAccountProfile.trimmedLowercased)
        }()

        let plan = (authClaim?["chatgpt_plan_type"] as? String)
            .flatMap(OAuthAccountProfile.trimmed)
            .map { formatPlan($0) }

        let parsed = OAuthAccountProfile(
            identity: identity,
            email: email,
            displayName: name,
            plan: plan
        )
        let merged = parsed.merging(fallback: generic)
        return merged.isEmpty ? nil : merged
    }

    private func formatPlan(_ raw: String) -> String {
        switch raw.lowercased() {
        case "plus": "ChatGPT Plus"
        case "pro": "ChatGPT Pro"
        case "team": "ChatGPT Team"
        case "business": "ChatGPT Business"
        case "enterprise": "ChatGPT Enterprise"
        default: raw
        }
    }
}

// MARK: - GitHub Copilot

/// Reads the GitHub account (`login`, `email`, `name`, `id`) via
/// `GET https://api.github.com/user` using the long-lived GitHub OAuth token
/// stored in `credentials.refresh` (which carries `read:user`).
public struct GitHubCopilotAccountProfileReader: OAuthAccountProfileReader {
    public let providerId = "github-copilot"
    public let url: URL

    public init(url: URL = URL(string: "https://api.github.com/user")!) {
        self.url = url
    }

    public func fetchProfile(
        _ credentials: OAuthCredentials,
        using client: HTTPClient
    ) async throws -> OAuthAccountProfile? {
        guard !credentials.refresh.isEmpty else {
            return localProfile(from: credentials)
        }
        let (_, body) = try await OAuthAccountProfiles.request(
            url,
            headers: [
                "Authorization": "Bearer \(credentials.refresh)",
                "Accept": "application/vnd.github+json",
                "User-Agent": "GitHubCopilotChat/0.35.0",
            ],
            provider: providerId,
            client: client
        )
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return localProfile(from: credentials)
        }
        let login = (obj["login"] as? String).flatMap(OAuthAccountProfile.trimmed)
        let email = (obj["email"] as? String).flatMap(OAuthAccountProfile.trimmed)
        let name = (obj["name"] as? String).flatMap(OAuthAccountProfile.trimmed)
        let idString: String? = {
            if let n = obj["id"] as? Int { return String(n) }
            if let n = obj["id"] as? Int64 { return String(n) }
            if let s = obj["id"] as? String { return OAuthAccountProfile.trimmed(s) }
            return nil
        }()

        let handle = login.map { "@\($0)" }
        let profile = OAuthAccountProfile(
            identity: email ?? login ?? idString,
            email: email,
            displayName: handle ?? name
        )
        return profile.isEmpty ? localProfile(from: credentials) : profile
    }
}

// MARK: - Cursor

/// Reads Cursor account details (`email`, `name`, `authId` / `userId`) via
/// `POST https://api2.cursor.sh/aiserver.v1.DashboardService/GetMe` (the Connect
/// JSON endpoint used beside `DashboardService/GetCurrentPeriodUsage`).
public struct CursorAccountProfileReader: OAuthAccountProfileReader {
    public let providerId = "cursor"
    public let url: URL

    public init(url: URL = URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetMe")!) {
        self.url = url
    }

    public func fetchProfile(
        _ credentials: OAuthCredentials,
        using client: HTTPClient
    ) async throws -> OAuthAccountProfile? {
        guard !credentials.access.isEmpty else {
            return localProfile(from: credentials)
        }
        let (_, body) = try await OAuthAccountProfiles.request(
            url,
            method: "POST",
            headers: [
                "Authorization": "Bearer \(credentials.access)",
                "Content-Type": "application/json",
                "Connect-Protocol-Version": "1",
                "Accept": "application/json",
            ],
            body: Data("{}".utf8),
            provider: providerId,
            client: client
        )
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return localProfile(from: credentials)
        }
        let email = (obj["email"] as? String).flatMap(OAuthAccountProfile.trimmed)
        let name = (obj["name"] as? String).flatMap(OAuthAccountProfile.trimmed)
            ?? [obj["givenName"] as? String, obj["familyName"] as? String]
                .compactMap(OAuthAccountProfile.trimmed)
                .joined(separator: " ")
        let id: String? = {
            for key in ["authId", "id", "sub"] {
                if let s = (obj[key] as? String).flatMap(OAuthAccountProfile.trimmed) { return s }
            }
            if let n = obj["userId"] as? Int { return String(n) }
            if let n = obj["userId"] as? Int64 { return String(n) }
            if let s = (obj["userId"] as? String).flatMap(OAuthAccountProfile.trimmed) { return s }
            return nil
        }()
        let plan = (obj["subscriptionInfo"] as? [String: Any])?["plan"] as? String

        let profile = OAuthAccountProfile(
            identity: email ?? id,
            email: email,
            displayName: name,
            plan: plan
        )
        return profile.isEmpty ? localProfile(from: credentials) : profile
    }
}

// MARK: - xAI (Grok subscription)

/// Reads xAI account profile via standard OIDC
/// `GET https://auth.x.ai/oauth2/userinfo` (`openid profile email` scope).
public struct XaiAccountProfileReader: OAuthAccountProfileReader {
    public let providerId = "xai"
    public let url: URL

    public init(url: URL = URL(string: "https://auth.x.ai/oauth2/userinfo")!) {
        self.url = url
    }

    public func fetchProfile(
        _ credentials: OAuthCredentials,
        using client: HTTPClient
    ) async throws -> OAuthAccountProfile? {
        guard !credentials.access.isEmpty else {
            return localProfile(from: credentials)
        }
        let (_, body) = try await OAuthAccountProfiles.request(
            url,
            headers: [
                "Authorization": "Bearer \(credentials.access)",
                "Accept": "application/json",
            ],
            provider: providerId,
            client: client
        )
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return localProfile(from: credentials)
        }
        let email = (obj["email"] as? String).flatMap(OAuthAccountProfile.trimmed)
        let name = (obj["name"] as? String).flatMap(OAuthAccountProfile.trimmed)
            ?? (obj["preferred_username"] as? String).flatMap(OAuthAccountProfile.trimmed)
        let sub = (obj["sub"] as? String).flatMap(OAuthAccountProfile.trimmed)

        let profile = OAuthAccountProfile(
            identity: email ?? sub,
            email: email,
            displayName: name
        )
        return profile.isEmpty ? localProfile(from: credentials) : profile
    }
}
