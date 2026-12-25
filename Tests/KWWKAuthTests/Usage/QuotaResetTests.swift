import Foundation
import Testing
import KWWKAuth

@Suite("Subscription limit resets")
struct QuotaResetTests {
    private let anthropicCreds = OAuthCredentials(access: "claude-token", refresh: "r", expires: .max)
    private let codexCreds = OAuthCredentials(
        access: "codex-token",
        refresh: "r",
        expires: .max,
        extras: ["accountId": .string("acct-123")]
    )

    // MARK: - Claude Code (Anthropic)

    @Test("Claude resets group by kind in display order with counts, usability, and sorted expiries")
    func claudeResetListing() throws {
        let ends = 1_804_579_140_000 as Int64 // 2027-03-09T07:59:00Z
        let body = Data(#"""
        {
          "juniper_tide": {"eligible": true, "arm": "reset", "available": true},
          "cedar_ember": {
            "eligible": true,
            "grants": [
              {"id": "f", "resets_left": 2, "ends_at": "2027-03-09T07:59:00+00:00", "paused": false, "usable_now": true, "type": "full"},
              {"id": "s", "resets_left": 1, "ends_at": "2027-03-09T07:59:00+00:00", "paused": false, "usable_now": false, "clears": ["five_hour"]},
              {"id": "m", "resets_left": 1, "ends_at": "2027-03-09T07:59:00+00:00", "paused": false, "usable_now": true, "gives_back_weekly": true, "type": "full"},
              {"id": "w", "resets_left": 1, "ends_at": "2027-03-09T07:59:00+00:00", "paused": false, "usable_now": false, "clears": ["seven_day"]},
              {"id": "paused", "resets_left": 3, "paused": true, "usable_now": true, "type": "full"},
              {"id": "empty", "resets_left": 0, "paused": false, "usable_now": true, "type": "full"}
            ]
          }
        }
        """#.utf8)

        let resets = try AnthropicQuotaResetter.resets(fromJSON: body, scopedModelName: "Fable")
        #expect(resets == [
            OAuthQuotaReset(id: "session", kind: .session, left: 2, expiries: [ends], usable: true),
            OAuthQuotaReset(id: "weekly", kind: .weekly, left: 1, expiries: [ends], usable: false),
            OAuthQuotaReset(id: "model", kind: .model, model: "Fable", left: 1, expiries: [ends], usable: true),
            OAuthQuotaReset(id: "full", kind: .full, left: 2, expiries: [ends, ends], usable: true),
        ])

        let controlOnly = Data(#"""
        {
          "juniper_tide": {"eligible": true, "arm": "control", "available": true},
          "cedar_ember": {"eligible": false, "grants": [{"id": "g", "resets_left": 1, "usable_now": true, "type": "full"}]}
        }
        """#.utf8)
        #expect(try AnthropicQuotaResetter.resets(fromJSON: controlOnly).isEmpty)
    }

    @Test("Claude claim prefers weekly 5h reset, else next_grant_id, else earliest expiry, with deterministic request_id")
    func claudeClaimSelection() throws {
        let both = Data(#"""
        {
          "juniper_tide": {"eligible": true, "arm": "reset", "available": true},
          "cedar_ember": {
            "eligible": true,
            "next_grant_id": "g2",
            "grants": [
              {"id": "g1", "resets_left": 1, "ends_at": "2027-01-01T00:00:00Z", "usable_now": true, "type": "full"},
              {"id": "g2", "resets_left": 1, "ends_at": "2027-03-01T00:00:00Z", "usable_now": true, "type": "full"}
            ]
          }
        }
        """#.utf8)

        // No kind: weekly 5h reset first.
        #expect(try AnthropicQuotaResetter.claim(fromJSON: both, idempotencyKey: "k1") == .claim(.init(program: "juniper_tide")))
        // Explicit session kind: juniper_tide.
        #expect(try AnthropicQuotaResetter.claim(fromJSON: both, idempotencyKey: "k1", kind: .session) == .claim(.init(program: "juniper_tide")))
        // Explicit full kind: honors next_grant_id with deterministic SHA-256 hex request_id.
        let fullA = try AnthropicQuotaResetter.claim(fromJSON: both, idempotencyKey: "key-1", kind: .full)
        let fullB = try AnthropicQuotaResetter.claim(fromJSON: both, idempotencyKey: "key-1", kind: .full)
        #expect(fullA == fullB)
        guard case .claim(let body) = fullA else {
            Issue.record("expected claim")
            return
        }
        #expect(body.program == "cedar_ember")
        #expect(body.grantId == "g2")
        #expect(body.requestId?.count == 64)
        // Missing kind -> noCredit.
        #expect(try AnthropicQuotaResetter.claim(fromJSON: both, idempotencyKey: "k1", kind: .weekly) == .noCredit)

        // Held grant not usable now -> noneUsableNow.
        let held = Data(#"""
        {
          "juniper_tide": {"eligible": false, "arm": null, "available": false},
          "cedar_ember": {
            "eligible": true,
            "grants": [{"id": "g1", "resets_left": 1, "usable_now": false, "type": "full"}]
          }
        }
        """#.utf8)
        #expect(try AnthropicQuotaResetter.claim(fromJSON: held, idempotencyKey: "k1") == .noneUsableNow)
    }

    @Test("Claude claim returns noCredit for juniper_tide control arm or spent reset, and noneUsableNow only for held cedar_ember grants")
    func claudeClaimJuniperTideEdgeCases() throws {
        // Control arm with eligible: true and available: true carries no credit.
        let controlArm = Data(#"""
        {
          "juniper_tide": {"eligible": true, "arm": "control", "available": true},
          "cedar_ember": {"eligible": false, "grants": []}
        }
        """#.utf8)
        #expect(try AnthropicQuotaResetter.claim(fromJSON: controlArm, idempotencyKey: "k1") == .noCredit)
        #expect(try AnthropicQuotaResetter.claim(fromJSON: controlArm, idempotencyKey: "k1", kind: .session) == .noCredit)

        // Reset arm already spent (available: false) with no cedar_ember grants -> noCredit.
        let spent = Data(#"""
        {
          "juniper_tide": {"eligible": true, "arm": "reset", "available": false},
          "cedar_ember": {"eligible": true, "grants": []}
        }
        """#.utf8)
        #expect(try AnthropicQuotaResetter.claim(fromJSON: spent, idempotencyKey: "k1") == .noCredit)
        #expect(try AnthropicQuotaResetter.claim(fromJSON: spent, idempotencyKey: "k1", kind: .session) == .noCredit)

        // Reset arm spent (available: false) + unusable cedar_ember grant -> noneUsableNow.
        let spentWithHeldGrant = Data(#"""
        {
          "juniper_tide": {"eligible": true, "arm": "reset", "available": false},
          "cedar_ember": {
            "eligible": true,
            "grants": [{"id": "g-held", "resets_left": 1, "usable_now": false, "clears": ["five_hour"]}]
          }
        }
        """#.utf8)
        #expect(try AnthropicQuotaResetter.claim(fromJSON: spentWithHeldGrant, idempotencyKey: "k1") == .noneUsableNow)
        #expect(try AnthropicQuotaResetter.claim(fromJSON: spentWithHeldGrant, idempotencyKey: "k1", kind: .session) == .noneUsableNow)
    }

    @Test("Anthropic reading asks /api/oauth/usage?at_wall=1 and returns both windows and resets")
    func anthropicReading() async throws {
        let client = QueuedHTTPClient([
            .response(status: 200, body: #"""
            {
              "five_hour": {"utilization": 85, "resets_at": "2026-12-24T12:00:00Z"},
              "seven_day": {"utilization": 40},
              "limits": [{"kind": "weekly_scoped", "percent": 15, "scope": {"model": {"display_name": "Fable"}}}],
              "cedar_ember": {
                "eligible": true,
                "grants": [{"id": "launch-fable", "resets_left": 1, "ends_at": "2027-03-09T07:59:00Z", "usable_now": true, "gives_back_weekly": true, "type": "full"}]
              }
            }
            """#),
        ])
        let reading = try await AnthropicUsageReader().reading(anthropicCreds, using: client)
        #expect(client.requests.first?.url.absoluteString == "https://api.anthropic.com/api/oauth/usage?at_wall=1")
        #expect(client.header("User-Agent", request: 0) == AnthropicUsageReader.userAgent)
        #expect(reading.windows.count == 3)
        #expect(reading.resets.count == 1)
        #expect(reading.resets.first?.kind == .model)
        #expect(reading.resets.first?.model == "Fable")
    }

    @Test("Anthropic reset redeems against the account's organization and maps outcomes and errors")
    func anthropicResetFlow() async throws {
        let resetter = AnthropicQuotaResetter(baseURL: URL(string: "https://api.example.test")!)
        let client = QueuedHTTPClient([
            .response(status: 200, body: #"{"juniper_tide":{"eligible":true,"arm":"reset","available":true},"cedar_ember":{"eligible":true,"grants":[]}}"#),
            .response(status: 200, body: #"{"organization":{"uuid":"9a8b-7c6d"}}"#),
            .response(status: 200, body: #"{"result":"reset","resets_left":0}"#),
        ])
        let outcome = try await resetter.resetQuota(anthropicCreds, idempotencyKey: "req-1", kind: .session, using: client)
        #expect(outcome == .reset)
        #expect(client.requests.count == 3)
        #expect(client.requests[0].url.absoluteString == "https://api.example.test/api/oauth/usage?at_wall=1")
        #expect(client.requests[1].url.absoluteString == "https://api.example.test/api/oauth/profile")
        #expect(client.requests[2].method == "POST")
        #expect(client.requests[2].url.absoluteString == "https://api.example.test/api/organizations/9a8b-7c6d/reset_rate_limits")

        // 429 on reset_rate_limits maps to .unavailable.
        let rateLimitedClient = QueuedHTTPClient([
            .response(status: 200, body: #"{"juniper_tide":{"eligible":true,"arm":"reset","available":true}}"#),
            .response(status: 200, body: #"{"organization":{"uuid":"9a8b-7c6d"}}"#),
            .response(status: 429, body: "{}"),
        ])
        #expect(try await resetter.resetQuota(anthropicCreds, idempotencyKey: "req-2", kind: nil, using: rateLimitedClient) == .unavailable)

        // 401 short-circuits immediately as unauthorized.
        let unauthClient = QueuedHTTPClient([.response(status: 401, body: "{}")])
        do {
            _ = try await resetter.resetQuota(anthropicCreds, idempotencyKey: "req-3", kind: nil, using: unauthClient)
            Issue.record("expected 401 error")
        } catch let error as OAuthUsageError {
            #expect(error.isUnauthorized)
            #expect(unauthClient.requests.count == 1)
        }
    }

    // MARK: - OpenAI Codex (ChatGPT)

    @Test("Codex reading enriches reset expiries from /wham/rate-limit-reset-credits and tolerates detail failure")
    func codexReadingAndEnrichment() async throws {
        let reader = OpenAICodexUsageReader(url: URL(string: "https://chatgpt.example.test/backend-api/wham/usage")!)
        let usageBody = #"""
        {
          "rate_limit": {
            "primary_window": {"used_percent": 90, "limit_window_seconds": 18000, "reset_at": 1800003600},
            "secondary_window": {"used_percent": 40, "limit_window_seconds": 604800, "reset_at": 1800500000}
          },
          "rate_limit_reset_credits": {"available_count": 2}
        }
        """#
        let detailBody = #"""
        {
          "available_count": 2,
          "credits": [
            {"id": "c1", "status": "available", "expires_at": "2027-02-01T00:00:00Z"},
            {"id": "c2", "status": "redeemed", "expires_at": "2027-01-01T00:00:00Z"},
            {"id": "c3", "status": "available", "expires_at": "2027-01-15T00:00:00Z"}
          ]
        }
        """#
        let client = QueuedHTTPClient([
            .response(status: 200, body: usageBody),
            .response(status: 200, body: detailBody),
        ])
        let reading = try await reader.reading(codexCreds, using: client)
        #expect(client.requests.count == 2)
        #expect(client.header("User-Agent", request: 0) == OpenAICodexQuotaResetter.userAgent)
        #expect(client.header("originator", request: 0) == OpenAICodexQuotaResetter.originator)
        #expect(client.requests[1].url.absoluteString == "https://chatgpt.example.test/backend-api/wham/rate-limit-reset-credits")
        #expect(client.header("User-Agent", request: 1) == OpenAICodexQuotaResetter.userAgent)
        #expect(client.header("originator", request: 1) == OpenAICodexQuotaResetter.originator)
        #expect(reading.windows.count == 2)
        #expect(reading.resets == [
            OAuthQuotaReset(
                id: nil,
                kind: .credit,
                left: 2,
                expiries: [
                    Int64(ISO8601DateFormatter().date(from: "2027-01-15T00:00:00Z")!.timeIntervalSince1970 * 1000),
                    Int64(ISO8601DateFormatter().date(from: "2027-02-01T00:00:00Z")!.timeIntervalSince1970 * 1000),
                ],
                usable: true
            ),
        ])

        // If detail endpoint fails, keep summary count.
        let fallbackClient = QueuedHTTPClient([
            .response(status: 200, body: usageBody),
            .response(status: 500, body: "oops"),
        ])
        let fallback = try await reader.reading(codexCreds, using: fallbackClient)
        #expect(fallback.resets == [OAuthQuotaReset(id: nil, kind: .credit, left: 2, expiries: nil, usable: true)])
    }

    @Test("Codex reset consumes via /wham/rate-limit-reset-credits/consume with redeem_request_id")
    func codexConsumeFlow() async throws {
        let resetter = OpenAICodexQuotaResetter(baseURL: URL(string: "https://chatgpt.example.test/backend-api")!)
        let client = QueuedHTTPClient([
            .response(status: 200, body: #"{"code":"reset","windows_reset":2}"#),
        ])
        let outcome = try await resetter.resetQuota(codexCreds, idempotencyKey: "idem-42", kind: .credit, using: client)
        #expect(outcome == .reset)
        let req = try #require(client.requests.first)
        #expect(req.method == "POST")
        #expect(req.url.absoluteString == "https://chatgpt.example.test/backend-api/wham/rate-limit-reset-credits/consume")
        #expect(client.header("ChatGPT-Account-Id", request: 0) == "acct-123")
        #expect(client.header("User-Agent", request: 0) == OpenAICodexQuotaResetter.userAgent)
        #expect(client.header("originator", request: 0) == OpenAICodexQuotaResetter.originator)
        let decoded = try JSONDecoder().decode([String: String].self, from: try #require(req.body))
        #expect(decoded == ["redeem_request_id": "idem-42"])

        #expect(OpenAICodexQuotaResetter.mapOutcome("already_redeemed") == .alreadyRedeemed)
        #expect(OpenAICodexQuotaResetter.mapOutcome("nothing_to_reset") == .nothingToReset)
        #expect(OpenAICodexQuotaResetter.mapOutcome("no_credit") == .noCredit)
        #expect(OpenAICodexQuotaResetter.mapOutcome("unknown") == .unconfirmed)
    }

    @Test("OAuthUsageSnapshot.merging preserves cached resets when passive hint omits resets")
    func snapshotMergingPreservesResets() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = OAuthQuotaReset(id: "session", kind: .session, left: 1, usable: true)
        let existing = OAuthUsageSnapshot(
            windows: [OAuthUsageWindow(window: .fiveHour, usedPercent: 50, resetsAt: 1_800_010_000_000, windowSeconds: 18000)],
            fetchedAt: 1_800_000_000_000,
            resets: [reset]
        )
        let passiveHint = OAuthUsageSnapshot(
            windows: [OAuthUsageWindow(window: .fiveHour, usedPercent: 60, resetsAt: 1_800_010_000_000, windowSeconds: 18000)],
            fetchedAt: 1_800_000_005_000,
            resets: nil
        )
        let merged = existing.merging(passiveHint, now: now)
        #expect(merged.windows.first?.usedPercent == 60)
        #expect(merged.resets == [reset])
    }
}
