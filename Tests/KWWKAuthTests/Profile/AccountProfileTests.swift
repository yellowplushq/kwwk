import Foundation
import Testing
@testable import KWWKAuth

@Suite("Account profile readers")
struct AccountProfileTests {
    private static func makeJWT(_ claims: [String: Any]) throws -> String {
        let header = Data("{\"alg\":\"none\"}".utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let payload = try JSONSerialization.data(withJSONObject: claims)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(header).\(payload).sig"
    }

    @Test("Anthropic reader fetches /api/oauth/profile for OAuth credentials")
    func anthropicRemoteProfile() async throws {
        let client = QueuedHTTPClient([
            .response(
                status: 200,
                body: """
                {
                  "account": {
                    "uuid": "acct-123",
                    "email": "alice@example.com",
                    "display_name": "Alice",
                    "has_claude_max": true
                  },
                  "organization": {
                    "uuid": "org-456",
                    "name": "Alice Org",
                    "organization_type": "claude_max",
                    "rate_limit_tier": "default_claude_max_20x"
                  }
                }
                """
            ),
        ])
        let creds = OAuthCredentials(access: "sk-ant-oat01-live", refresh: "sk-ant-ort01-live", expires: .max)
        let profile = try await OAuthAccountProfiles.fetchProfile(
            providerId: "anthropic",
            credentials: creds,
            using: client
        )

        #expect(profile?.email == "alice@example.com")
        #expect(profile?.identity == "alice@example.com")
        #expect(profile?.displayName == "Alice")
        #expect(profile?.organization == "Alice Org")
        #expect(profile?.plan == "Claude Max 20x")
        #expect(profile?.preferredLabel == "alice@example.com")
        #expect(client.requestCount == 1)
        #expect(client.header("Authorization", request: 0) == "Bearer sk-ant-oat01-live")
        #expect(client.header("anthropic-beta", request: 0) == "oauth-2025-04-20")
    }

    @Test("Anthropic reader skips remote fetch for refresh-less setup tokens")
    func anthropicSkipsSetupTokenRemoteFetch() async throws {
        let client = QueuedHTTPClient([])
        let creds = OAuthCredentials(access: "sk-ant-oat01-setup", refresh: "", expires: .max)
        let profile = try await OAuthAccountProfiles.fetchProfile(
            providerId: "anthropic",
            credentials: creds,
            using: client
        )

        #expect(profile == nil)
        #expect(client.requestCount == 0)
    }

    @Test("Anthropic 403 missing user:profile maps to unsupportedScope")
    func anthropicUnsupportedScope() async throws {
        let client = QueuedHTTPClient([
            .response(
                status: 403,
                body: #"{"error":{"type":"permission_error","message":"OAuth token does not meet scope requirement user:profile"}}"#
            ),
        ])
        let creds = OAuthCredentials(access: "sk-ant-oat01-live", refresh: "sk-ant-ort01-live", expires: .max)
        await #expect(throws: OAuthAccountProfileError.self) {
            _ = try await OAuthAccountProfiles.fetchProfile(
                providerId: "anthropic",
                credentials: creds,
                using: client
            )
        }
        do {
            let retryClient = QueuedHTTPClient([
                .response(status: 403, body: #"{"error":{"message":"missing user:profile scope"}}"#),
            ])
            _ = try await OAuthAccountProfiles.fetchProfile(
                providerId: "anthropic",
                credentials: creds,
                using: retryClient
            )
            Issue.record("Expected unsupportedScope error")
        } catch let error as OAuthAccountProfileError {
            if case .unsupportedScope(let providerId, _) = error {
                #expect(providerId == "anthropic")
            } else {
                Issue.record("Expected unsupportedScope, got \(error)")
            }
        }
    }

    @Test("Anthropic refresh preserves account email and organization from token response")
    func anthropicRefreshCapturesTokenProfile() async throws {
        let client = QueuedHTTPClient([
            .response(
                status: 200,
                body: """
                {
                  "access_token": "sk-ant-oat01-new",
                  "refresh_token": "sk-ant-ort01-new",
                  "expires_in": 28800,
                  "account": {
                    "uuid": "acct-789",
                    "email_address": "bob@company.com"
                  },
                  "organization": {
                    "uuid": "org-789",
                    "name": "Company Team"
                  }
                }
                """
            ),
        ])
        let provider = AnthropicOAuthProvider()
        let old = OAuthCredentials(access: "sk-ant-oat01-old", refresh: "sk-ant-ort01-old", expires: 1000)
        let refreshed = try await provider.refresh(old, using: client)

        #expect(refreshed.extras["email"] == .string("bob@company.com"))
        #expect(refreshed.extras["organizationName"] == .string("Company Team"))
    }

    @Test("OpenAI Codex reader extracts workspace-scoped identity and email offline from JWT")
    func openAICodexJWTProfile() throws {
        let jwt = try Self.makeJWT([
            "https://api.openai.com/profile": ["email": "codex@example.com"],
            "https://api.openai.com/auth": [
                "chatgpt_user_id": "user-42",
                "chatgpt_account_id": "ws-99",
                "chatgpt_plan_type": "pro",
            ],
        ])
        let creds = OAuthCredentials(access: jwt, refresh: "ref", expires: .max)
        let profile = OAuthAccountProfiles.localProfile(providerId: "openai-codex", credentials: creds)

        #expect(profile?.email == "codex@example.com")
        #expect(profile?.identity == "ws-99:user-42")
        #expect(profile?.plan == "ChatGPT Pro")
        #expect(profile?.preferredLabel == "codex@example.com")
        #expect(!OAuthAccountProfiles.hasRemoteReader(for: "openai-codex"))
    }

    @Test("GitHub Copilot reader queries /user with long-lived GitHub token")
    func githubCopilotRemoteProfile() async throws {
        let client = QueuedHTTPClient([
            .response(
                status: 200,
                body: #"{"id": 12345, "login": "octocat", "name": "The Octocat", "email": null}"#
            ),
        ])
        let creds = OAuthCredentials(access: "tid=session", refresh: "gho_longlived", expires: .max)
        let profile = try await OAuthAccountProfiles.fetchProfile(
            providerId: "github-copilot",
            credentials: creds,
            using: client
        )

        #expect(profile?.identity == "octocat")
        #expect(profile?.displayName == "@octocat")
        #expect(profile?.preferredLabel == "@octocat")
        #expect(client.header("Authorization", request: 0) == "Bearer gho_longlived")
    }

    @Test("Cursor and xAI readers parse remote profile endpoints")
    func cursorAndXaiRemoteProfiles() async throws {
        let cursorClient = QueuedHTTPClient([
            .response(
                status: 200,
                body: #"{"authId":"auth0|123","userId":98765,"email":"cursor@example.com","name":"Cursor User"}"#
            ),
        ])
        let cursorProfile = try await OAuthAccountProfiles.fetchProfile(
            providerId: "cursor",
            credentials: OAuthCredentials(access: "cur-tok", refresh: "cur-ref", expires: .max),
            using: cursorClient
        )
        #expect(cursorProfile?.email == "cursor@example.com")
        #expect(cursorProfile?.displayName == "Cursor User")
        #expect(cursorClient.requests.first?.method == "POST")
        #expect(cursorClient.header("Connect-Protocol-Version", request: 0) == "1")

        let xaiClient = QueuedHTTPClient([
            .response(
                status: 200,
                body: #"{"sub":"sub-1","email":"grok@example.com","preferred_username":"grokfan"}"#
            ),
        ])
        let xaiProfile = try await OAuthAccountProfiles.fetchProfile(
            providerId: "xai",
            credentials: OAuthCredentials(access: "xai-tok", refresh: "xai-ref", expires: .max),
            using: xaiClient
        )
        #expect(xaiProfile?.email == "grok@example.com")
        #expect(xaiProfile?.displayName == "grokfan")
    }

    @Test("Generic local extraction works for unregistered providers via extras and JWT")
    func genericLocalExtraction() throws {
        let creds = OAuthCredentials(
            access: "opaque-token",
            refresh: "ref",
            expires: .max,
            extras: [
                "uid": .string("wb-123"),
                "accountName": .string("Alice Nickname"),
            ]
        )
        let profile = OAuthAccountProfiles.localProfile(providerId: "workbuddy", credentials: creds)
        #expect(profile?.identity == "wb-123")
        #expect(profile?.displayName == "Alice Nickname")
        #expect(profile?.preferredLabel == "Alice Nickname")

        let jwt = try Self.makeJWT(["email": "custom@example.com", "sub": "sub-999"])
        let jwtProfile = OAuthAccountProfiles.localProfile(
            providerId: "future-provider",
            credentials: OAuthCredentials(access: jwt, refresh: "ref", expires: .max)
        )
        #expect(jwtProfile?.email == "custom@example.com")
        #expect(jwtProfile?.identity == "custom@example.com")
    }
}
