import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Crypto
import Testing
@testable import KWWKAuth

/// Answers each request through a closure, so an answer can depend on what
/// the flow sent before it (the nonce in the authorize URL, say).
private final class ScriptedTokenClient: HTTPClient, @unchecked Sendable {
    typealias Answer = (status: Int, body: String, headers: [String: String])
    private let lock = NSLock()
    private let answer: @Sendable (Int, [String: String], Data?) -> Answer
    private(set) var requests: [(url: URL, headers: [String: String], body: Data?)] = []

    init(_ answer: @escaping @Sendable (Int, [String: String], Data?) -> Answer) {
        self.answer = answer
    }

    func stream(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        cancellation: CancellationHandle?
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        let index = lock.withLock { () -> Int in
            requests.append((url, headers, body))
            return requests.count - 1
        }
        let reply = answer(index, headers, body)
        var fields = ["content-type": "application/json"]
        for (k, v) in reply.headers { fields[k] = v }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: fields)!
        let data = Data(reply.body.utf8)
        return (response, AsyncThrowingStream { c in c.yield(data); c.finish() })
    }

    func form(_ index: Int) -> [String: String] {
        let body = lock.withLock { requests[index].body } ?? Data()
        var out: [String: String] = [:]
        for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
            out[kv[0]] = kv.count > 1 ? kv[1] : ""
        }
        return out
    }

    func dpop(_ index: Int) -> String? {
        lock.withLock { requests[index].headers["DPoP"] }
    }
}

private struct Proof {
    let header: [String: Any]
    let claims: [String: Any]

    init(_ jwt: String) throws {
        let parts = jwt.split(separator: ".").map(String.init)
        try #require(parts.count == 3)
        let headerData = try #require(GoogleAiUltraOAuth.base64URLDecode(parts[0]))
        let claimsData = try #require(GoogleAiUltraOAuth.base64URLDecode(parts[1]))
        header = try #require(JSONSerialization.jsonObject(with: headerData) as? [String: Any])
        claims = try #require(JSONSerialization.jsonObject(with: claimsData) as? [String: Any])
        // The signature is raw R||S and verifies against the header's key.
        let jwk = try #require(header["jwk"] as? [String: String])
        let x = try #require(GoogleAiUltraOAuth.base64URLDecode(jwk["x"] ?? ""))
        let y = try #require(GoogleAiUltraOAuth.base64URLDecode(jwk["y"] ?? ""))
        let key = try P256.Signing.PublicKey(x963Representation: Data([0x04]) + x + y)
        let raw = try #require(GoogleAiUltraOAuth.base64URLDecode(parts[2]))
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: raw)
        #expect(key.isValidSignature(signature, for: Data("\(parts[0]).\(parts[1])".utf8)))
    }
}

private let testClient = GoogleAiUltraClient(clientId: "client-1.apps.googleusercontent.com", clientSecret: "GOCSPX-test")

private func idToken(_ claims: [String: Any]) -> String {
    let header = PKCE.base64URL(Data(#"{"alg":"RS256"}"#.utf8))
    let payload = PKCE.base64URL(try! JSONSerialization.data(withJSONObject: claims))
    return "\(header).\(payload).sig"
}

private func storedCredential(nonce: String? = nil) -> OAuthCredentials {
    var extras: [String: JSONValue] = [
        "dpopKey": GoogleAiUltraOAuth.DPoPKey.generate().json,
        "clientId": .string(testClient.clientId),
        "clientSecret": .string(testClient.clientSecret),
    ]
    if let nonce { extras["dpopNonce"] = .string(nonce) }
    return OAuthCredentials(access: "old", refresh: "refresh-1", expires: 0, extras: extras)
}

private let tokens = #"{"access_token":"new","expires_in":3599,"token_type":"DPoP"}"#

private func tokenError(_ error: String, _ headers: [String: String] = [:]) -> ScriptedTokenClient.Answer {
    (400, #"{"error":"\#(error)"}"#, headers)
}

@Suite("Google AI Ultra plan OAuth")
struct GoogleAiUltraOAuthTests {
    @Test("a DPoP proof carries only the public key, the token endpoint and a valid ES256 signature")
    func proofShape() throws {
        let key = GoogleAiUltraOAuth.DPoPKey.generate()
        let proof = try Proof(key.proof(jti: "j1", nonce: "n1", iat: 1_800_000_000))
        #expect(proof.header["typ"] as? String == "dpop+jwt")
        #expect(proof.header["alg"] as? String == "ES256")
        #expect(Set((proof.header["jwk"] as? [String: String] ?? [:]).keys) == ["kty", "crv", "x", "y"])
        #expect(proof.claims["htm"] as? String == "POST")
        #expect(proof.claims["htu"] as? String == "https://oauth2.googleapis.com/token")
        #expect(proof.claims["jti"] as? String == "j1")
        #expect(proof.claims["nonce"] as? String == "n1")
        #expect((proof.claims["iat"] as? NSNumber)?.int64Value == 1_800_000_000)
        // The stored key reads back and signs the same way.
        #expect(GoogleAiUltraOAuth.DPoPKey(json: key.json) == key)
        #expect(GoogleAiUltraOAuth.DPoPKey(json: .object(["kty": "EC"])) == nil)
    }

    @Test("sign-in binds a free loopback port, proves the code exchange with the code's hash, and stores the DPoP key")
    func login() async throws {
        let presenter = RecordingPresenter()
        let made = LoopbackBox()
        let http = ScriptedTokenClient { _, _, _ in
            let url = presenter.shown.first!
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            let nonce = query.first { $0.name == "nonce" }!.value!
            let token = idToken([
                "iss": "https://accounts.google.com", "aud": testClient.clientId, "nonce": nonce,
                "exp": Date().timeIntervalSince1970 + 3600, "email": "user@example.com",
            ])
            let body = #"{"access_token":"a","refresh_token":"r","expires_in":3599,"scope":"openid \#(GoogleAiUltraOAuth.quotaScope)","id_token":"\#(token)"}"#
            return (200, body, ["DPoP-Nonce": "exchange-nonce"])
        }
        var callbacks = quietCallbacksBase
        callbacks.browser = presenter
        callbacks.loopback = { host, port, path in
            let loopback = ScriptedLoopback(host: host, port: port, path: path, params: ["code": "the-code"], echoState: true)
            presenter.loopback = loopback
            made.set(loopback)
            return loopback
        }

        let credentials = try await OAuthLogin.loginGoogleAiUltra(oauthClient: testClient, callbacks: callbacks, client: http)

        let loopback = try #require(made.value)
        #expect(loopback.redirectURI == "http://127.0.0.1:0/oauth2callback")
        #expect(loopback.listened && loopback.stopped)
        let shown = try #require(presenter.shown.first)
        let query = try #require(URLComponents(url: shown, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(query.first { $0.name == "scope" }?.value == "openid email profile \(GoogleAiUltraOAuth.quotaScope)")
        #expect(query.first { $0.name == "client_id" }?.value == testClient.clientId)
        #expect(query.first { $0.name == "code_challenge_method" }?.value == "S256")

        let form = http.form(0)
        #expect(form["grant_type"] == "authorization_code")
        #expect(form["code"] == "the-code")
        #expect(form["client_secret"] == testClient.clientSecret)
        #expect(form["redirect_uri"] == loopback.redirectURI)
        let exchangeProof = try #require(http.dpop(0))
        let proof = try Proof(exchangeProof)
        #expect(proof.claims["jti"] as? String == PKCE.base64URL(Data(SHA256.hash(data: Data("the-code".utf8)))))
        #expect(proof.claims["nonce"] == nil)

        #expect(credentials.access == "a")
        #expect(credentials.refresh == "r")
        let stored = try #require(GoogleAiUltraOAuth.DPoPKey(json: credentials.extras["dpopKey"]))
        let jwk = try #require(proof.header["jwk"] as? [String: String])
        #expect(jwk["x"] == stored.x && jwk["y"] == stored.y)
        // The exchange's nonce is not the refresh nonce: not kept.
        #expect(credentials.extras["dpopNonce"] == nil)
        #expect(credentials.extras["email"] == .string("user@example.com"))
        #expect(credentials.extras["clientId"] == .string(testClient.clientId))
    }

    @Test("sign-in refuses a grant without the plan's scope and an ID token for another nonce")
    func loginChecks() async throws {
        for (scope, nonceOk) in [("openid email", true), ("openid \(GoogleAiUltraOAuth.quotaScope)", false)] {
            let presenter = RecordingPresenter()
            let http = ScriptedTokenClient { _, _, _ in
                let query = URLComponents(url: presenter.shown.first!, resolvingAgainstBaseURL: false)!.queryItems!
                let nonce = nonceOk ? query.first { $0.name == "nonce" }!.value! : "other"
                let token = idToken([
                    "iss": "accounts.google.com", "aud": testClient.clientId, "nonce": nonce,
                    "exp": Date().timeIntervalSince1970 + 3600,
                ])
                return (200, #"{"access_token":"a","refresh_token":"r","scope":"\#(scope)","id_token":"\#(token)"}"#, [:])
            }
            var callbacks = quietCallbacksBase
            callbacks.browser = presenter
            callbacks.loopback = { host, port, path in
                let loopback = ScriptedLoopback(host: host, port: port, path: path, params: ["code": "c"], echoState: true)
                presenter.loopback = loopback
                return loopback
            }
            await #expect(throws: OAuthError.self) {
                _ = try await OAuthLogin.loginGoogleAiUltra(oauthClient: testClient, callbacks: callbacks, client: http)
            }
        }
    }

    @Test("the client comes from the environment, else pi's")
    func configuredClient() {
        #expect(GoogleAiUltraOAuth.configuredClient(environment: [:]) == GoogleAiUltraOAuth.piClient)
        #expect(GoogleAiUltraOAuth.configuredClient(environment: [
            GoogleAiUltraOAuth.clientIdEnv: "", GoogleAiUltraOAuth.clientSecretEnv: " ",
        ]) == GoogleAiUltraOAuth.piClient)
        #expect(GoogleAiUltraOAuth.configuredClient(environment: [GoogleAiUltraOAuth.clientIdEnv: "id"]) == GoogleAiUltraOAuth.piClient)
        #expect(GoogleAiUltraOAuth.configuredClient(environment: [
            GoogleAiUltraOAuth.clientIdEnv: " id ", GoogleAiUltraOAuth.clientSecretEnv: "secret",
        ]) == GoogleAiUltraClient(clientId: "id", clientSecret: "secret"))
    }

    @Test("a stored login refreshes with the client it signed in with")
    func storedClientWins() {
        #expect(GoogleAiUltraOAuth.client(for: storedCredential()) == testClient)
    }

    @Test("refresh answers a nonce rejection and a clock rejection once each")
    func refreshRetries() async throws {
        let serverDate = "Wed, 25 Nov 2026 12:00:00 GMT"
        let http = ScriptedTokenClient { index, _, _ in
            switch index {
            case 0: return tokenError("use_dpop_nonce", ["DPoP-Nonce": "n1", "Date": serverDate])
            case 1: return tokenError("invalid_dpop_proof", ["Date": serverDate])
            default: return (200, tokens, [:])
            }
        }
        let next = try await GoogleAiUltraOAuthProvider().refresh(storedCredential(), using: http)
        let proofs = try (0..<3).map { try Proof(http.dpop($0) ?? "") }
        #expect(proofs.map { $0.claims["nonce"] as? String } == [nil, "n1", "n1"])
        #expect((proofs[2].claims["iat"] as? NSNumber)?.int64Value == 1_795_608_000)
        #expect(Set(proofs.compactMap { $0.claims["jti"] as? String }).count == 3)
        #expect(http.form(0)["grant_type"] == "refresh_token")
        #expect(http.form(0)["refresh_token"] == "refresh-1")
        #expect(next.access == "new")
        #expect(next.refresh == "refresh-1")
        #expect(next.extras["dpopNonce"] == .string("n1"))
        #expect(next.expires > Int64(Date().timeIntervalSince1970 * 1000))
    }

    @Test("refresh keeps Google's newest nonce")
    func refreshKeepsNonce() async throws {
        let http = ScriptedTokenClient { index, _, _ in
            index == 0 ? tokenError("use_dpop_nonce", ["DPoP-Nonce": "n2"]) : (200, tokens, [:])
        }
        let next = try await GoogleAiUltraOAuthProvider().refresh(storedCredential(nonce: "n1"), using: http)
        #expect(try Proof(http.dpop(0) ?? "").claims["nonce"] as? String == "n1")
        #expect(next.extras["dpopNonce"] == .string("n2"))
    }

    @Test("refresh asks to sign in again on a dead grant", arguments: ["invalid_grant", "unauthorized_client"])
    func refreshDeadGrant(error: String) async throws {
        let http = ScriptedTokenClient { _, _, _ in tokenError(error) }
        do {
            _ = try await GoogleAiUltraOAuthProvider().refresh(storedCredential(), using: http)
            Issue.record("refresh should fail")
        } catch let failure as OAuthRefreshError {
            #expect(failure.kind == .rejected)
            #expect(failure.detail.contains("Run /login to sign in again."))
        }
    }

    @Test("refresh gives up after one clock retry")
    func refreshClockOnce() async throws {
        let http = ScriptedTokenClient { _, _, _ in
            tokenError("invalid_dpop_proof", ["Date": "Wed, 25 Nov 2026 12:00:00 GMT"])
        }
        do {
            _ = try await GoogleAiUltraOAuthProvider().refresh(storedCredential(), using: http)
            Issue.record("refresh should fail")
        } catch let failure as OAuthRefreshError {
            #expect(failure.detail.contains("400 invalid_dpop_proof"))
        }
        #expect(http.requests.count == 2)
    }

    @Test("a login without a readable DPoP key must sign in again")
    func refreshWithoutKey() async throws {
        var credential = storedCredential()
        credential.extras["dpopKey"] = nil
        await #expect(throws: OAuthRefreshError.self) {
            _ = try await GoogleAiUltraOAuthProvider().refresh(credential, using: ScriptedTokenClient { _, _, _ in (200, tokens, [:]) })
        }
    }
}
