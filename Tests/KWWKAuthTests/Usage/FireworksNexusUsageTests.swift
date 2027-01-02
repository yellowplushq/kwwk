import Foundation
import Testing
@testable import KWWKAuth

@Suite("Fireworks Nexus plan usage")
struct FireworksNexusUsageTests {
    private let credentials = OAuthCredentials(access: "fw_test", refresh: "never-send", expires: .max)
    private let verified = QueuedHTTPClient.Answer.response(status: 200, body: "ok", headers: [
        "x-fireworks-account-id": "acme",
        "x-fireworks-api-key-id": "key-1",
        "x-fireworks-developer-email": "Bo@example.com",
    ])
    private let plan = #"""
    {"monthly":{"usedPercent":0.948,"startTime":"2027-01-01T00:00:00Z","endTime":"2027-02-01T00:00:00Z","later":1},
     "rollingWindow":{"usedPercent":2.97,"startTime":"2027-01-02T03:04:05.123456789Z","endTime":"2027-01-02T08:04:05.123456789Z"},
     "somethingNew":{"usedPercent":50}}
    """#

    private func user(_ id: String, _ email: String? = nil) -> String {
        let email = email.map { #","email":"\#($0)""# } ?? ""
        return #"{"name":"accounts/acme/users/\#(id)"\#(email)}"#
    }

    private func page(_ users: [String], next: String = "") -> QueuedHTTPClient.Answer {
        .response(status: 200, body: #"{"users":[\#(users.joined(separator: ","))],"nextPageToken":"\#(next)"}"#)
    }

    private func read(_ client: QueuedHTTPClient) async throws -> [OAuthUsageWindow] {
        try await FireworksNexusUsageReader().usage(credentials, using: client)
    }

    private func failure(_ answers: [QueuedHTTPClient.Answer]) async -> OAuthUsageError? {
        do {
            _ = try await read(QueuedHTTPClient(answers))
            return nil
        } catch {
            return error as? OAuthUsageError
        }
    }

    private func windows(_ json: String) throws -> [OAuthUsageWindow] {
        FireworksNexusUsageReader.windows(from: try #require(
            try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        ))
    }

    @Test("three requests to Fireworks with only the key read both windows")
    func bothWindows() async throws {
        let client = QueuedHTTPClient([verified, page([user("bo", "bo@example.com")]), .response(status: 200, body: plan)])
        let got = try await read(client)
        #expect(got == [
            OAuthUsageWindow(window: .fiveHour, usedPercent: 2.97, resetsAt: 1_798_877_045_000, windowSeconds: 18_000),
            OAuthUsageWindow(window: .primary, usedPercent: 0.948, resetsAt: 1_801_440_000_000, windowSeconds: 2_678_400),
        ])
        #expect(client.requests.map(\.url.absoluteString) == [
            "https://api.fireworks.ai/verifyApiKey",
            "https://api.fireworks.ai/v1/accounts/acme/users?pageSize=50",
            "https://api.fireworks.ai/v1/accounts/acme/users/bo/nexusPlanUsage",
        ])
        for request in client.requests {
            #expect(request.method == "GET" && request.body == nil)
            #expect(request.headers == ["Authorization": "Bearer fw_test", "Accept": "application/json"])
        }
        #expect(OAuthUsage.readers["fireworks-nexus"] is FireworksNexusUsageReader)
    }

    @Test("an unused rolling window is absent, and a window is named by its length")
    func windowShapes() throws {
        let month = try windows(#"{"monthly":{"usedPercent":1,"startTime":"2027-01-01T00:00:00Z","endTime":"2027-02-01T00:00:00Z"}}"#)
        #expect(month.map(\.window) == [.primary])
        let trial = try windows(#"{"monthly":{"usedPercent":1,"startTime":"2027-01-01T00:00:00Z","endTime":"2027-01-08T00:00:00Z"}}"#)
        #expect(trial.map(\.window) == [.sevenDay])
        #expect(trial.first?.windowSeconds == 604_800)
        let undated = try windows(#"{"monthly":{"usedPercent":130},"rollingWindow":{"usedPercent":4,"endTime":"soon"}}"#)
        #expect(undated.map(\.window) == [.fiveHour, .primary])
        #expect(undated.map(\.usedPercent) == [4, 100])
        #expect(undated.allSatisfy { $0.resetsAt == nil && $0.windowSeconds == nil })
        #expect(try windows(#"{"monthly":{"usedPercent":"?"},"rollingWindow":null}"#).isEmpty)
    }

    @Test("in a team the key's user is the one with its email, whatever page lists it")
    func teamAndPages() async throws {
        let client = QueuedHTTPClient([
            verified,
            page([user("al", "al@example.com"), user("unknown")], next: "a+b/c="),
            page([user("bo 2", "bo@example.com")]),
            .response(status: 200, body: plan),
        ])
        #expect(try await read(client).count == 2)
        #expect(client.requests.dropFirst(2).map(\.url.absoluteString) == [
            "https://api.fireworks.ai/v1/accounts/acme/users?pageSize=50&pageToken=a%2Bb%2Fc%3D",
            "https://api.fireworks.ai/v1/accounts/acme/users/bo%202/nexusPlanUsage",
        ])
    }

    @Test("a user that is not certainly the key's is an error that names nobody, and no usage is read")
    func unidentifiedUser() async throws {
        let unnamed = QueuedHTTPClient.Answer.response(status: 200, body: "", headers: ["x-fireworks-account-id": "acme"])
        let blank = QueuedHTTPClient.Answer.response(status: 200, body: "", headers: [
            "x-fireworks-account-id": "acme", "x-fireworks-developer-email": "",
        ])
        let unidentified = OAuthUsageError.unavailable(
            providerId: "fireworks-nexus", status: 200, detail: "the key's user could not be identified"
        )
        let lists: [(QueuedHTTPClient.Answer, [String])] = [
            (verified, [user("al", "al@example.com"), user("cy", "cy@example.com")]),
            (verified, [user("bo", "bo@example.com"), user("bo2", "bo@example.com")]),
            (verified, [user("al"), user("cy")]),
            (unnamed, [user("al", "al@example.com"), user("cy")]),
            // The only user listed, but somebody else.
            (verified, [user("al", "al@example.com")]),
            (verified, []),
            // No email on one side or the other, even for an only user.
            (verified, [user("bo")]),
            (verified, [user("bo", "")]),
            (unnamed, [user("bo", "bo@example.com")]),
            (blank, [user("bo", "bo@example.com")]),
            (blank, [user("bo", "")]),
            // Names that would lead out of the user's own path.
            (verified, [user("..", "bo@example.com")]),
            (verified, [user("bo/keys", "bo@example.com")]),
            (verified, [#"{"name":"accounts/other/users/bo","email":"bo@example.com"}"#]),
        ]
        for (answer, users) in lists {
            #expect(await failure([answer, page(users)]) == unidentified, "\(users)")
        }
        for account in ["", "..", "a/b"] {
            let answer = QueuedHTTPClient.Answer.response(status: 200, body: "", headers: ["x-fireworks-account-id": account])
            #expect(await failure([answer])?.errorDescription?.contains("account is not stated") == true)
        }
        #expect(await failure([verified] + Array(repeating: page([user("bo", "bo@example.com")], next: "again"), count: 20)) != nil)
    }

    @Test("a refused key, a 429, a blocked address and a garbled reply, at any step")
    func failures() async throws {
        let blocked = "<html>\r\n<head><title>403 Forbidden</title></head>\r\n<body>403 Forbidden</body></html>"
        let before: [[QueuedHTTPClient.Answer]] = [[], [verified], [verified, page([user("bo", "bo@example.com")])]]
        for (step, done) in before.enumerated() {
            let refused = await failure(done + [.response(status: 401, body: #"{"error":"accounts/acme bo@example.com"}"#)])
            #expect(refused == .unavailable(providerId: "fireworks-nexus", status: 401, detail: "request failed"))
            #expect(refused?.isUnauthorized == true)

            let limited = await failure(done + [.response(status: 429, body: "", headers: ["Retry-After": "30"])])
            #expect(limited == .rateLimited(retryAfterSeconds: 30))

            let edge = await failure(done + [.response(status: 403, body: blocked, headers: ["content-type": "text/html"])])
            #expect(edge == .unavailable(providerId: "fireworks-nexus", status: 403, detail: "an HTML page, not an API answer"))
            #expect(edge?.isUnauthorized == false && edge?.isPermanentPolicyRejection == false)

            let down = await failure(done + [.response(status: 503, body: "")])
            #expect(down == .unavailable(providerId: "fireworks-nexus", status: 503, detail: "request failed"))

            // verifyApiKey's body is never read.
            guard step > 0 else { continue }
            let garbled = await failure(done + [.response(status: 200, body: "{oops")])
            #expect(garbled == .unavailable(providerId: "fireworks-nexus", status: 200, detail: "undecodable body"))
        }
        let badList = await failure([verified, .response(status: 200, body: #"{"users":[1]}"#)])
        #expect(badList == .unavailable(providerId: "fireworks-nexus", status: 200, detail: "undecodable body"))
    }
}
