import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// `GET https://api.fireworks.ai/v1/accounts/<account>/users/<user>/nexusPlanUsage`,
/// how much of a Fireworks Nexus plan its user has spent. Undocumented; read
/// as it answered on 2027-01-02.
///
/// The login is a pasted key that names neither account nor user, so both are
/// looked up first: `/verifyApiKey` answers with the account and the key
/// owner's email in its headers, and the account's user list turns the email
/// into a user. Anyone in a team can be listed there, so a user that is not
/// certainly the key's owner is an error, never a guess.
///
/// `monthly` is the plan's period (shorter on a trial) and `rollingWindow`
/// its 5-hour window, left out while unused.
public struct FireworksNexusUsageReader: OAuthUsageReader {
    public let providerId = "fireworks-nexus"

    public init() {}

    public func usage(_ credentials: OAuthCredentials, using client: HTTPClient) async throws -> [OAuthUsageWindow] {
        let (verified, _) = try await get("/verifyApiKey", credentials, client)
        guard let account = verified.value(forHTTPHeaderField: "x-fireworks-account-id").flatMap(Self.pathSegment) else {
            throw unavailable("the key's account is not stated")
        }
        let email = verified.value(forHTTPHeaderField: "x-fireworks-developer-email")
        let users = try await users(of: account, credentials, client)
        guard let user = Self.owner(email: email, among: users, account: account) else {
            throw unavailable("the key's user could not be identified")
        }
        return Self.windows(from: try await object("/v1/accounts/\(account)/users/\(user)/nexusPlanUsage", credentials, client))
    }

    /// Every user of `account`: one page would not show that a match is the
    /// only one.
    private func users(
        of account: String,
        _ credentials: OAuthCredentials,
        _ client: HTTPClient
    ) async throws -> [[String: Any]] {
        var users: [[String: Any]] = []
        var page = ""
        for _ in 0..<Self.maxPages {
            let payload = try await object("/v1/accounts/\(account)/users?pageSize=50\(page)", credentials, client)
            if let listed = payload["users"] {
                guard let listed = listed as? [[String: Any]] else { throw unavailable("undecodable body") }
                users += listed
            }
            guard let token = payload["nextPageToken"] as? String, !token.isEmpty else { return users }
            guard let encoded = Self.encoded(token) else { break }
            page = "&pageToken=\(encoded)"
        }
        throw unavailable("the account's user list did not end")
    }

    /// The path segment of the one user with the key owner's email.
    static func owner(email: String?, among users: [[String: Any]], account: String) -> String? {
        func normalized(_ email: String?) -> String? {
            let trimmed = email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return trimmed?.isEmpty == false ? trimmed : nil
        }
        guard let email = normalized(email) else { return nil }
        let matches = users.filter { normalized($0["email"] as? String) == email }
        guard matches.count == 1, let name = matches[0]["name"] as? String else { return nil }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, parts[0] == "accounts", pathSegment(parts[1]) == account, parts[2] == "users" else {
            return nil
        }
        return pathSegment(parts[3])
    }

    /// The normalization, separate from the wire for tests. A length the
    /// well-known names do not cover keeps its slot: `primary` for the plan's
    /// period, `secondary` for the rolling window.
    public static func windows(from payload: [String: Any]) -> [OAuthUsageWindow] {
        func window(_ key: String, slot: OAuthUsageWindowKind, unstatedLength: OAuthUsageWindowKind) -> OAuthUsageWindow? {
            guard let entry = payload[key] as? [String: Any],
                  let used = (entry["usedPercent"] as? NSNumber)?.doubleValue, used.isFinite
            else { return nil }
            let start = (entry["startTime"] as? String).flatMap(KimiCodingUsageReader.parseISO8601)
            let end = (entry["endTime"] as? String).flatMap(KimiCodingUsageReader.parseISO8601)
            var seconds: Int?
            if let start, let end, end > start { seconds = Int(end.timeIntervalSince(start)) }
            let kind: OAuthUsageWindowKind = switch seconds {
            case 18_000: .fiveHour
            case 604_800: .sevenDay
            case nil: unstatedLength
            default: slot
            }
            return OAuthUsageWindow(
                window: kind,
                usedPercent: used,
                resetsAt: end.map { Int64($0.timeIntervalSince1970 * 1000) },
                windowSeconds: seconds
            )
        }
        return [
            window("rollingWindow", slot: .secondary, unstatedLength: .fiveHour),
            window("monthly", slot: .primary, unstatedLength: .primary),
        ].compactMap { $0 }
    }

    private static let root = "https://api.fireworks.ai"
    private static let maxPages = 20

    /// `id` as one path segment, nil when it could be read as more than one.
    private static func pathSegment(_ id: String) -> String? {
        guard !id.isEmpty, id != ".", id != "..", !id.contains("/") else { return nil }
        return encoded(id)
    }

    private static func encoded(_ text: String) -> String? {
        text.addingPercentEncoding(withAllowedCharacters: CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        ))
    }

    private func object(
        _ path: String,
        _ credentials: OAuthCredentials,
        _ client: HTTPClient
    ) async throws -> [String: Any] {
        let (_, body) = try await get(path, credentials, client)
        guard let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            throw unavailable("undecodable body")
        }
        return payload
    }

    /// An error's body can name the account or the user, so only its status
    /// is kept. A 403 in HTML is the network edge refusing the caller's
    /// address; it says nothing about the key.
    private func get(
        _ path: String,
        _ credentials: OAuthCredentials,
        _ client: HTTPClient
    ) async throws -> (HTTPURLResponse, Data) {
        guard let url = URL(string: Self.root + path) else { throw unavailable("unusable address") }
        do {
            return try await OAuthUsage.get(
                url,
                headers: [
                    "Authorization": "Bearer \(credentials.access)",
                    "Accept": "application/json",
                ],
                provider: providerId,
                client: client
            )
        } catch OAuthUsageError.unavailable(_, let status?, let detail) {
            let isHTML = detail.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<")
            throw unavailable(isHTML ? "an HTML page, not an API answer" : "request failed", status: status)
        }
    }

    private func unavailable(_ detail: String, status: Int = 200) -> OAuthUsageError {
        .unavailable(providerId: providerId, status: status, detail: detail)
    }
}
