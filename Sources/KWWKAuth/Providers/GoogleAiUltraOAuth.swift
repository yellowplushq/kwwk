import Foundation
import Crypto
import NIOConcurrencyHelpers
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Google AI Ultra plan
//
// Google OAuth for a `Desktop app` client with a loopback redirect, PKCE and
// DPoP (RFC 9449). Google binds the refresh token to a P-256 key made on this
// machine at sign-in, so every call to the token endpoint carries a proof
// signed with that key; the key rides in the stored credential's `extras`.
// Model calls use the access token as a plain Bearer token, without DPoP.
//
// The client a sign-in uses: a host's (`GoogleAiUltraOAuth.configure(_:)`),
// else `KWWK_GOOGLE_AI_ULTRA_CLIENT_ID` / `KWWK_GOOGLE_AI_ULTRA_CLIENT_SECRET`,
// else pi's Desktop app client (`GoogleAiUltraOAuth.piClient`).
// Ported from pi's `packages/ai/src/auth/oauth/google-ai-ultra.ts`.

/// An app's own Google `Desktop app` OAuth client, approved by Google for the
/// AI Ultra plan. The secret of an installed app's client is not
/// confidential (RFC 8252 §8.5); loopback, PKCE and DPoP protect the sign-in.
public struct GoogleAiUltraClient: Sendable, Equatable {
    public let clientId: String
    public let clientSecret: String

    public init(clientId: String, clientSecret: String) {
        self.clientId = clientId
        self.clientSecret = clientSecret
    }
}

public enum GoogleAiUltraOAuth {
    public static let providerId = "google-ai-ultra"
    public static let name = "Google AI Ultra plan"

    public static let authorizeURL = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    public static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    public static let quotaScope = "https://www.googleapis.com/auth/generative-language.peruserquota"
    public static let scopes = "openid email profile \(quotaScope)"
    public static let callbackPath = "/oauth2callback"
    public static let unpaidServicesTermsURL = "https://ai.google.dev/gemini-api/terms#unpaid-services"
    /// Shown at sign-in, as Google's branding rules ask.
    public static let termsNotice =
        "Requests on the Google AI Ultra plan follow Google's Unpaid Services terms: "
        + "Google may log and review prompts and responses. \(unpaidServicesTermsURL)"
    static let signInAgain = "Your Google AI Ultra plan sign-in is no longer valid. Run /login to sign in again."

    public static let clientIdEnv = "KWWK_GOOGLE_AI_ULTRA_CLIENT_ID"
    public static let clientSecretEnv = "KWWK_GOOGLE_AI_ULTRA_CLIENT_SECRET"

    // Keys this flow keeps in `OAuthCredentials.extras`.
    static let dpopKeyExtra = "dpopKey"
    static let dpopNonceExtra = "dpopNonce"
    static let clientIdExtra = "clientId"
    static let clientSecretExtra = "clientSecret"
    static let emailExtra = "email"

    /// pi's Google `Desktop app` client for the AI Ultra plan, from pi's
    /// `packages/coding-agent/src/core/client-identity.ts`. The default when
    /// neither a host nor the environment names a client.
    public static let piClient = GoogleAiUltraClient(
        clientId: "1023131902207-qip7ip8p3hl0hi4cptjkv2dkigkt03om.apps.googleusercontent.com",
        clientSecret: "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"
    )

    private static let hostClient = NIOLockedValueBox<GoogleAiUltraClient?>(nil)

    /// Installs a host app's own client. It wins over the environment. Pass
    /// nil to fall back to the environment, then pi's client, again.
    public static func configure(_ client: GoogleAiUltraClient?) {
        hostClient.withLockedValue { $0 = client }
    }

    /// The client new sign-ins use: the host's, else the environment's
    /// (both variables set and non-empty), else `piClient`.
    public static func configuredClient(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> GoogleAiUltraClient {
        if let client = hostClient.withLockedValue({ $0 }) { return client }
        let id = environment[clientIdEnv]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let secret = environment[clientSecretEnv]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !id.isEmpty, !secret.isEmpty else { return piClient }
        return GoogleAiUltraClient(clientId: id, clientSecret: secret)
    }

    /// The client a stored login is bound to: the one it signed in with,
    /// which the credential records, else the configured one.
    static func client(for credentials: OAuthCredentials) -> GoogleAiUltraClient {
        if case .string(let id)? = credentials.extras[clientIdExtra], !id.isEmpty,
           case .string(let secret)? = credentials.extras[clientSecretExtra], !secret.isEmpty {
            return GoogleAiUltraClient(clientId: id, clientSecret: secret)
        }
        return configuredClient()
    }

    // MARK: - DPoP

    /// A P-256 key as a JWK. The proof header carries only the public fields
    /// `kty`, `crv`, `x`, `y`; Google rejects any others.
    struct DPoPKey: Equatable, Sendable {
        let x: String
        let y: String
        let d: String

        static func generate() -> DPoPKey { DPoPKey(P256.Signing.PrivateKey()) }

        init(_ key: P256.Signing.PrivateKey) {
            // x963: 0x04 || X (32 bytes) || Y (32 bytes)
            let point = key.publicKey.x963Representation
            x = PKCE.base64URL(point.subdata(in: 1..<33))
            y = PKCE.base64URL(point.subdata(in: 33..<65))
            d = PKCE.base64URL(key.rawRepresentation)
        }

        init?(json: JSONValue?) {
            guard case .object(let o)? = json,
                  case .string("EC")? = o["kty"], case .string("P-256")? = o["crv"],
                  case .string(let x)? = o["x"], case .string(let y)? = o["y"],
                  case .string(let d)? = o["d"],
                  let raw = GoogleAiUltraOAuth.base64URLDecode(d),
                  (try? P256.Signing.PrivateKey(rawRepresentation: raw)) != nil
            else { return nil }
            self.x = x
            self.y = y
            self.d = d
        }

        var json: JSONValue {
            .object(["kty": "EC", "crv": "P-256", "x": .string(x), "y": .string(y), "d": .string(d)])
        }

        /// A proof for a POST to the token endpoint. ES256 signatures are raw
        /// R||S (64 bytes), the format Google requires; DER is rejected.
        func proof(jti: String, nonce: String? = nil, iat: Int64? = nil) throws -> String {
            let header: [String: Any] = [
                "typ": "dpop+jwt",
                "alg": "ES256",
                "jwk": ["kty": "EC", "crv": "P-256", "x": x, "y": y],
            ]
            var payload: [String: Any] = [
                "jti": jti,
                "htm": "POST",
                "htu": GoogleAiUltraOAuth.tokenURL.absoluteString,
                "iat": iat ?? Int64(Date().timeIntervalSince1970),
            ]
            if let nonce { payload["nonce"] = nonce }
            let input = try PKCE.base64URL(JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]))
                + "." + PKCE.base64URL(JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
            guard let raw = GoogleAiUltraOAuth.base64URLDecode(d) else {
                throw OAuthError.invalidResponse("Google AI Ultra DPoP key is unreadable")
            }
            let key = try P256.Signing.PrivateKey(rawRepresentation: raw)
            let signature = try key.signature(for: Data(input.utf8))
            return input + "." + PKCE.base64URL(signature.rawRepresentation)
        }
    }

    static func base64URLDecode(_ text: String) -> Data? {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s.append("=") }
        return Data(base64Encoded: s)
    }

    static func randomToken(bytes: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return PKCE.base64URL(Data((0..<bytes).map { _ in UInt8.random(in: 0...255, using: &generator) }))
    }

    // MARK: - Token endpoint

    struct TokenAnswer {
        let status: Int
        let body: [String: Any]
        /// `DPoP-Nonce` header, when Google sent one.
        let nonce: String?
        /// Google's clock (`Date` header) in Unix seconds.
        let serverTime: Int64?

        var error: String? { body["error"] as? String }
        func string(_ key: String) -> String? { (body[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        var expiresIn: Int64 {
            if let v = body["expires_in"] as? Int { return Int64(v) }
            if let v = body["expires_in"] as? Double { return Int64(v) }
            return 3599
        }
        var describe: String {
            let text = [error, body["error_description"] as? String].compactMap { $0 }.joined(separator: " ")
            return "\(status) \(text)".trimmingCharacters(in: .whitespaces)
        }
    }

    static func postToken(
        client: GoogleAiUltraClient,
        params: [String: String],
        proof: String,
        http: HTTPClient
    ) async throws -> TokenAnswer {
        var form = params
        form["client_id"] = client.clientId
        form["client_secret"] = client.clientSecret
        let (response, data) = try await http.request(
            url: tokenURL,
            method: "POST",
            headers: [
                "content-type": "application/x-www-form-urlencoded",
                "accept": "application/json",
                "DPoP": proof,
            ],
            body: Data(OAuth.urlEncodedForm(form).utf8),
            timeoutSeconds: 30
        )
        let body = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
            ?? ["error": "HTTP \(response.statusCode)", "error_description": String(decoding: data.prefix(300), as: UTF8.self)]
        return TokenAnswer(
            status: response.statusCode,
            body: body,
            nonce: response.value(forHTTPHeaderField: "DPoP-Nonce").flatMap { $0.isEmpty ? nil : $0 },
            serverTime: response.value(forHTTPHeaderField: "Date").flatMap(parseHTTPDate)
        )
    }

    static func parseHTTPDate(_ value: String) -> Int64? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { Int64($0.timeIntervalSince1970) }
    }

    /// Checks the ID token's issuer, audience, expiry and nonce, as Google's
    /// docs require, and returns its claims. The token comes straight from
    /// Google's token endpoint over TLS, so the claims are read without
    /// verifying the signature (OpenID Connect Core §3.1.3.7).
    static func checkIdToken(_ idToken: String?, nonce: String, clientId: String) throws -> [String: Any] {
        guard let idToken else { throw OAuthError.invalidResponse("Google sign-in returned no ID token") }
        let parts = idToken.split(separator: ".")
        guard parts.count >= 2,
              let data = base64URLDecode(String(parts[1])),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw OAuthError.invalidResponse("Google sign-in returned an unreadable ID token") }
        let iss = claims["iss"] as? String
        let exp = (claims["exp"] as? Double) ?? (claims["exp"] as? Int).map(Double.init) ?? 0
        let issuerOk = iss == "https://accounts.google.com" || iss == "accounts.google.com"
        let notExpired = exp > Date().timeIntervalSince1970 - 60
        guard issuerOk, claims["aud"] as? String == clientId, claims["nonce"] as? String == nonce, notExpired else {
            throw OAuthError.invalidResponse("Google sign-in returned an ID token that failed validation")
        }
        return claims
    }

    static func expiry(_ answer: TokenAnswer) -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000) + answer.expiresIn * 1000 - OAuth.expiryMarginMs
    }
}

// MARK: - Refresh

public struct GoogleAiUltraOAuthProvider: OAuthProvider {
    public let id = GoogleAiUltraOAuth.providerId
    public let name = GoogleAiUltraOAuth.name

    public init() {}

    public func refresh(
        _ credentials: OAuthCredentials,
        using client: HTTPClient
    ) async throws -> OAuthCredentials {
        guard let dpopKey = GoogleAiUltraOAuth.DPoPKey(json: credentials.extras[GoogleAiUltraOAuth.dpopKeyExtra]) else {
            throw rejected(GoogleAiUltraOAuth.signInAgain, status: nil)
        }
        let oauthClient = GoogleAiUltraOAuth.client(for: credentials)
        var nonce: String? = {
            if case .string(let n)? = credentials.extras[GoogleAiUltraOAuth.dpopNonceExtra], !n.isEmpty { return n }
            return nil
        }()
        var iat: Int64?

        func post() async throws -> GoogleAiUltraOAuth.TokenAnswer {
            let proof = try dpopKey.proof(jti: GoogleAiUltraOAuth.randomToken(bytes: 24), nonce: nonce, iat: iat)
            do {
                return try await GoogleAiUltraOAuth.postToken(
                    client: oauthClient,
                    params: ["grant_type": "refresh_token", "refresh_token": credentials.refresh],
                    proof: proof,
                    http: client
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw OAuthRefreshError(providerId: id, kind: .unavailable, status: nil, detail: error.localizedDescription)
            }
        }

        var answer = try await post()
        // Two rejections are fixed by retrying once each, in either order. A
        // stale nonce (and none at all after sign-in) gets `use_dpop_nonce`
        // with a fresh one. A clock more than 10 s ahead of Google's gets
        // `invalid_dpop_proof`; the retry takes the time from `Date`.
        for _ in 0..<2 {
            if answer.error == "use_dpop_nonce", let fresh = answer.nonce, fresh != nonce {
                nonce = fresh
            } else if answer.error == "invalid_dpop_proof", iat == nil, let serverTime = answer.serverTime {
                iat = serverTime
            } else {
                break
            }
            answer = try await post()
        }

        guard answer.status == 200, let access = answer.string("access_token") else {
            // Google names these two as final: the grant expired (7 days) or
            // was revoked, or the client may no longer use this token.
            if answer.error == "invalid_grant" || answer.error == "unauthorized_client" {
                throw rejected(GoogleAiUltraOAuth.signInAgain, status: answer.status)
            }
            let kind: OAuthRefreshError.Kind = answer.status == 401 ? .rejected : .unavailable
            throw OAuthRefreshError(
                providerId: id, kind: kind, status: answer.status,
                detail: "Google token refresh failed: \(answer.describe)"
            )
        }
        var extras = credentials.extras
        // Keep Google's newest nonce, else the one this request just used.
        if let kept = answer.nonce ?? nonce { extras[GoogleAiUltraOAuth.dpopNonceExtra] = .string(kept) }
        return OAuthCredentials(
            access: access,
            // Google does not rotate the refresh token of a DPoP grant; keep
            // the old one unless it sends a new one.
            refresh: answer.string("refresh_token") ?? credentials.refresh,
            expires: GoogleAiUltraOAuth.expiry(answer),
            extras: extras
        )
    }

    private func rejected(_ detail: String, status: Int?) -> OAuthRefreshError {
        OAuthRefreshError(providerId: id, kind: .rejected, status: status, detail: detail)
    }
}

// MARK: - Sign-in

extension OAuthLogin {
    /// Google AI Ultra plan sign-in: loopback redirect on a free port, PKCE,
    /// DPoP-bound tokens. `oauthClient` defaults to `configuredClient()`.
    public static func loginGoogleAiUltra(
        oauthClient: GoogleAiUltraClient? = nil,
        callbacks: Callbacks,
        client: HTTPClient = URLSessionHTTPClient()
    ) async throws -> OAuthCredentials {
        let oauthClient = oauthClient ?? GoogleAiUltraOAuth.configuredClient()
        let pkce = PKCE.random()
        let state = GoogleAiUltraOAuth.randomToken(bytes: 32)
        let nonce = GoogleAiUltraOAuth.randomToken(bytes: 32)
        let dpopKey = GoogleAiUltraOAuth.DPoPKey.generate()

        // Desktop app clients accept any loopback port; Google does not
        // allow 0.0.0.0, and the registered host is the numeric one.
        let server = try await openLoopback(
            callbacks,
            host: "127.0.0.1",
            port: 0,
            path: GoogleAiUltraOAuth.callbackPath
        )
        defer { server.stop() }
        let redirect = server.redirectURI

        var comps = URLComponents(url: GoogleAiUltraOAuth.authorizeURL, resolvingAgainstBaseURL: false)!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: oauthClient.clientId),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: GoogleAiUltraOAuth.scopes),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "nonce", value: nonce),
        ]
        callbacks.onProgress(GoogleAiUltraOAuth.termsNotice)
        callbacks.onProgress("waiting for Google callback on \(redirect)…")

        let params = try await present(comps.url!, callbacks: callbacks) {
            try await server.waitForCallback()
        }
        try checkCallbackError(params, provider: "google")
        guard params["state"] == state else {
            throw OAuthError.invalidResponse("Google OAuth state mismatch")
        }
        guard let code = params["code"], !code.isEmpty else {
            throw OAuthError.invalidResponse("Google callback had no code")
        }

        callbacks.onProgress("exchanging authorization code…")
        // The code-exchange proof uses the code's hash as jti; a random jti
        // fails and burns the single-use code.
        let jti = PKCE.base64URL(Data(SHA256.hash(data: Data(code.utf8))))
        // The exchange also returns a `DPoP-Nonce`, but refreshes use a
        // separate nonce, so it is not kept.
        let answer = try await GoogleAiUltraOAuth.postToken(
            client: oauthClient,
            params: [
                "grant_type": "authorization_code",
                "code": code,
                "code_verifier": pkce.verifier,
                "redirect_uri": redirect,
            ],
            proof: dpopKey.proof(jti: jti),
            http: client
        )
        guard answer.status == 200,
              let access = answer.string("access_token"),
              let refresh = answer.string("refresh_token") else {
            throw OAuthError.invalidResponse("Google sign-in failed: \(answer.describe)")
        }
        guard (answer.string("scope") ?? "").split(separator: " ").contains(Substring(GoogleAiUltraOAuth.quotaScope)) else {
            throw OAuthError.invalidResponse("Google did not grant access to the Google AI Ultra plan. Try signing in again.")
        }
        let claims = try GoogleAiUltraOAuth.checkIdToken(answer.string("id_token"), nonce: nonce, clientId: oauthClient.clientId)

        var extras: [String: JSONValue] = [
            GoogleAiUltraOAuth.dpopKeyExtra: dpopKey.json,
            GoogleAiUltraOAuth.clientIdExtra: .string(oauthClient.clientId),
            GoogleAiUltraOAuth.clientSecretExtra: .string(oauthClient.clientSecret),
        ]
        if let email = claims["email"] as? String, !email.isEmpty {
            extras[GoogleAiUltraOAuth.emailExtra] = .string(email)
        }
        return OAuthCredentials(
            access: access,
            refresh: refresh,
            expires: GoogleAiUltraOAuth.expiry(answer),
            extras: extras
        )
    }
}
