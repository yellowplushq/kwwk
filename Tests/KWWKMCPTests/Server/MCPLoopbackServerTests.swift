import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import KWWKAI
import KWWKMCP
import NIOConcurrencyHelpers
import Testing

@Suite("MCPLoopbackServer")
struct MCPLoopbackServerTests {
    private func postJSON(
        url: URL,
        body: Data,
        authHeader: String? = nil,
        method: String = "POST",
        extraHeaders: [String: String] = [:]
    ) async throws -> (status: Int, headers: [String: String], body: Data) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let authHeader {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }
        for (k, v) in extraHeaders {
            request.setValue(v, forHTTPHeaderField: k)
        }
        if method == "POST" {
            request.httpBody = body
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            if let key = k as? String {
                headers[key.lowercased()] = String(describing: v)
            }
        }
        return (http.statusCode, headers, data)
    }

    @Test("bearer auth rejects missing/wrong tokens and accepts valid token")
    func bearerAuth() async throws {
        let server = MCPLoopbackServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        #expect(port > 0)
        #expect(server.bearerToken.count == 64)
        let url = try #require(server.url)

        let pingBody = try JSONRPCMessage.request(id: .int(1), method: "ping", params: nil).encoded()

        let missing = try await postJSON(url: url, body: pingBody, authHeader: nil)
        #expect(missing.status == 401)

        let wrong = try await postJSON(url: url, body: pingBody, authHeader: "Bearer deadbeef")
        #expect(wrong.status == 401)

        let wrongScheme = try await postJSON(url: url, body: pingBody, authHeader: "Basic \(server.bearerToken)")
        #expect(wrongScheme.status == 401)

        let valid = try await postJSON(url: url, body: pingBody, authHeader: "Bearer \(server.bearerToken)")
        #expect(valid.status == 200)
        let decoded = try JSONRPCMessage.decodeAll(valid.body)
        #expect(decoded == [.response(id: .int(1), result: .object([:]))])
    }

    @Test("initialize, notifications/initialized, GET/DELETE, tools/list, and multimodal image tools/call")
    func protocolAndMultimodalTools() async throws {
        let echoTool = MCPRegisteredTool(
            descriptor: MCPTool(
                name: "echo_image",
                description: "Returns text and a base64 PNG image.",
                inputSchema: .object([
                    "type": "object",
                    "properties": .object(["label": .object(["type": "string"])]),
                    "required": .array([.string("label")]),
                ])
            )
        ) { args in
            let label: String = if case .string(let s)? = args["label"] { s } else { "none" }
            return .completed(MCPCallToolResult(content: [
                .text("label=\(label)"),
                .image(data: "iVBORw0KGgo=", mimeType: "image/png"),
            ]))
        }

        let server = MCPLoopbackServer(tools: [echoTool])
        _ = try await server.start()
        defer { Task { await server.stop() } }

        let url = try #require(server.url)
        let auth = "Bearer \(server.bearerToken)"

        // initialize
        let initReq = try JSONRPCMessage.request(
            id: .int(1),
            method: "initialize",
            params: .object(["protocolVersion": "2025-03-26"])
        ).encoded()
        let initResp = try await postJSON(url: url, body: initReq, authHeader: auth)
        #expect(initResp.status == 200)
        let sessionId = try #require(initResp.headers["mcp-session-id"])
        #expect(!sessionId.isEmpty)

        // notifications/initialized
        let notifReq = try JSONRPCMessage.notification(method: "notifications/initialized", params: nil).encoded()
        let notifResp = try await postJSON(url: url, body: notifReq, authHeader: auth)
        #expect(notifResp.status == 202)

        // tools/list
        let listReq = try JSONRPCMessage.request(id: .int(2), method: "tools/list", params: nil).encoded()
        let listResp = try await postJSON(url: url, body: listReq, authHeader: auth)
        #expect(listResp.status == 200)
        let listMessages = try JSONRPCMessage.decodeAll(listResp.body)
        guard case .response(.int(2), let listResult)? = listMessages.first,
              case .array(let listedTools)? = listResult["tools"] else {
            Issue.record("expected tools/list response")
            return
        }
        #expect(listedTools.count == 1)
        #expect(listedTools[0]["name"] == .string("echo_image"))

        // tools/call with multimodal image output
        let callReq = try JSONRPCMessage.request(
            id: .int(3),
            method: "tools/call",
            params: .object([
                "name": "echo_image",
                "arguments": .object(["label": "cat"]),
            ])
        ).encoded()
        let callResp = try await postJSON(url: url, body: callReq, authHeader: auth)
        #expect(callResp.status == 200)
        let callMessages = try JSONRPCMessage.decodeAll(callResp.body)
        guard case .response(.int(3), let callResult)? = callMessages.first else {
            Issue.record("expected tools/call response")
            return
        }
        let parsedResult = MCPCallToolResult(json: callResult)
        #expect(!parsedResult.isError)
        #expect(parsedResult.content == [
            .text("label=cat"),
            .image(data: "iVBORw0KGgo=", mimeType: "image/png"),
        ])

        // GET /mcp -> 405, DELETE /mcp -> 204
        let getResp = try await postJSON(url: url, body: Data(), authHeader: auth, method: "GET")
        #expect(getResp.status == 405)
        let delResp = try await postJSON(
            url: url,
            body: Data(),
            authHeader: auth,
            method: "DELETE",
            extraHeaders: ["Mcp-Session-Id": sessionId]
        )
        #expect(delResp.status == 204)
    }

    @Test("serial lanes execute strictly FIFO and held flag short-circuits deferred tools")
    func serialLanesAndHeldShortCircuit() async throws {
        let log = NIOLockedValueBox<[String]>([])

        let slowFirst = MCPRegisteredTool(
            descriptor: MCPTool(name: "lane_step", description: "Serialized step"),
            lane: .serial(laneKey: "drafts")
        ) { args in
            let id: String = if case .string(let s)? = args["id"] { s } else { "?" }
            let hold: Bool = args["hold"] == .bool(true)
            let delayMs: Int = if case .int(let n)? = args["delayMs"] { n } else { 0 }
            log.withLockedValue { $0.append("start:\(id)") }
            if delayMs > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
            }
            log.withLockedValue { $0.append("end:\(id)") }
            if hold {
                return .held(
                    MCPCallToolResult(content: [.text("held:\(id)")]),
                    reason: "awaiting_user_confirmation",
                    interruptsDeferredTools: true
                )
            }
            return .completed(MCPCallToolResult(content: [.text("ok:\(id)")]))
        }

        let server = MCPLoopbackServer(tools: [slowFirst])
        _ = try await server.start()
        defer { Task { await server.stop() } }

        let url = try #require(server.url)
        let auth = "Bearer \(server.bearerToken)"

        func callStep(id: String, delayMs: Int = 0, hold: Bool = false) async throws -> String {
            let req = try JSONRPCMessage.request(
                id: .string(id),
                method: "tools/call",
                params: .object([
                    "name": "lane_step",
                    "arguments": .object([
                        "id": .string(id),
                        "delayMs": .int(delayMs),
                        "hold": .bool(hold),
                    ]),
                ])
            ).encoded()
            let resp = try await postJSON(url: url, body: req, authHeader: auth)
            let decoded = try JSONRPCMessage.decodeAll(resp.body)
            guard case .response(_, let result)? = decoded.first else { return "" }
            let parsed = MCPCallToolResult(json: result)
            if case .text(let t)? = parsed.content.first { return t }
            return ""
        }

        func waitForLogEntry(_ entry: String) async {
            let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            while !log.withLockedValue({ $0.contains(entry) }) && DispatchTime.now().uptimeNanoseconds < deadline {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }

        // Launch two serial calls concurrently: wait until #1 actually enters the
        // lane before dispatching #2 so URLSession connect latency cannot invert order.
        async let firstOut = callStep(id: "1", delayMs: 120, hold: false)
        await waitForLogEntry("start:1")
        async let secondOut = callStep(id: "2", delayMs: 10, hold: false)
        let (r1, r2) = try await (firstOut, secondOut)
        #expect(r1 == "ok:1")
        #expect(r2 == "ok:2")
        #expect(log.withLockedValue({ $0 }) == ["start:1", "end:1", "start:2", "end:2"])

        // Now trigger a held result on #3 while #4 is queued behind it in the same serial lane:
        // #4 must short-circuit without running its handler!
        log.withLockedValue { $0.removeAll() }
        async let thirdOut = callStep(id: "3", delayMs: 80, hold: true)
        await waitForLogEntry("start:3")
        async let fourthOut = callStep(id: "4", delayMs: 0, hold: false)
        let (r3, r4) = try await (thirdOut, fourthOut)
        #expect(r3 == "held:3")
        #expect(r4.contains("deferred"))
        #expect(r4.contains("awaiting_user_confirmation"))
        #expect(log.withLockedValue({ $0 }) == ["start:3", "end:3"])

        // Resetting hold restores execution.
        await server.resetHold()
        let r5 = try await callStep(id: "5", delayMs: 0, hold: false)
        #expect(r5 == "ok:5")
    }

    @Test("auxiliary routes enforce bearer auth")
    func auxiliaryRoutes() async throws {
        let server = MCPLoopbackServer()
        let received = NIOLockedValueBox<String>("")
        server.registerRoute(path: "/hooks/stop") { req in
            received.withLockedValue { $0 = String(decoding: req.body, as: UTF8.self) }
            return .json(.object(["stopped": .bool(true)]))
        }
        _ = try await server.start()
        defer { Task { await server.stop() } }

        let hookURL = try #require(server.baseURL?.appendingPathComponent("hooks/stop"))
        let unauth = try await postJSON(url: hookURL, body: Data("{}".utf8), authHeader: nil)
        #expect(unauth.status == 401)

        let authed = try await postJSON(
            url: hookURL,
            body: Data(#"{"event":"Stop"}"#.utf8),
            authHeader: "Bearer \(server.bearerToken)"
        )
        #expect(authed.status == 200)
        #expect(received.withLockedValue({ $0 }) == #"{"event":"Stop"}"#)
    }

    @Test("in-turn hold release via releasesHoldOnSuccess allows subsequent normal tools in the same turn")
    func inTurnHoldReleaseAndGenerationIsolation() async throws {
        let normalRanCount = NIOLockedValueBox(0)

        let holdTool = MCPRegisteredTool(
            descriptor: MCPTool(name: "draft_send", description: "Triggers hold"),
            lane: .serial(laneKey: "msg")
        ) { _ in
            .held(
                MCPCallToolResult(content: [.text("draft held")]),
                reason: "confirm_draft",
                interruptsDeferredTools: true
            )
        }
        let normalTool = MCPRegisteredTool(
            descriptor: MCPTool(name: "send_followup", description: "Normal deferred tool"),
            lane: .serial(laneKey: "msg")
        ) { _ in
            let n = normalRanCount.withLockedValue { c -> Int in c += 1; return c }
            return .completed(MCPCallToolResult(content: [.text("sent:\(n)")]))
        }
        let failingResolver = MCPRegisteredTool(
            descriptor: MCPTool(name: "bad_resolve", description: "Fails while held"),
            allowWhileHeld: true,
            releasesHoldOnSuccess: true
        ) { _ in
            .completed(MCPCallToolResult(content: [.text("validation error")], isError: true))
        }
        let resolverTool = MCPRegisteredTool(
            descriptor: MCPTool(name: "resolve_draft", description: "Resolves held draft"),
            allowWhileHeld: true,
            releasesHoldOnSuccess: true
        ) { _ in
            .completed(MCPCallToolResult(content: [.text("resolved")]))
        }

        let server = MCPLoopbackServer(tools: [holdTool, normalTool, failingResolver, resolverTool])
        let ports = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<4 {
                group.addTask { try await server.start() }
            }
            var results: [Int] = []
            for try await p in group { results.append(p) }
            return results
        }
        #expect(Set(ports).count == 1)
        defer { Task { await server.stop() } }

        let url = try #require(server.url)
        let auth = "Bearer \(server.bearerToken)"

        func callTool(_ name: String) async throws -> MCPCallToolResult {
            let req = try JSONRPCMessage.request(
                id: .string(name),
                method: "tools/call",
                params: .object(["name": .string(name), "arguments": .object([:])])
            ).encoded()
            let resp = try await postJSON(url: url, body: req, authHeader: auth)
            let decoded = try JSONRPCMessage.decodeAll(resp.body)
            guard case .response(_, let result)? = decoded.first else {
                Issue.record("expected JSON-RPC response")
                return MCPCallToolResult(content: [], isError: true)
            }
            return MCPCallToolResult(json: result)
        }

        // 1. Trigger hold -> deferred tool is blocked.
        let rHold = try await callTool("draft_send")
        #expect(rHold.content == [.text("draft held")])
        let rBlocked = try await callTool("send_followup")
        if case .text(let msg)? = rBlocked.content.first {
            #expect(msg.contains("deferred"))
        } else {
            Issue.record("expected deferred text")
        }
        #expect(normalRanCount.withLockedValue({ $0 }) == 0)

        // 2. Erroring resolver must NOT release the hold.
        let rFailResolve = try await callTool("bad_resolve")
        #expect(rFailResolve.isError)
        #expect(await server.executionGuard.isHeld)

        // 3. Successful allowWhileHeld + releasesHoldOnSuccess tool clears the hold in-turn.
        let rResolve = try await callTool("resolve_draft")
        #expect(!rResolve.isError)
        #expect(rResolve.content == [.text("resolved")])
        #expect(!(await server.executionGuard.isHeld))

        // 4. Subsequent normal tool in the SAME turn proceeds cleanly.
        let rAfter = try await callTool("send_followup")
        #expect(rAfter.content == [.text("sent:1")])
        #expect(normalRanCount.withLockedValue({ $0 }) == 1)

        // 5. Hold generation isolation (M1): a late concurrent call started before resetHold()
        // cannot latch the next turn's hold state.
        let guardActor = MCPToolExecutionGuard()
        let lateCall = Task {
            try await guardActor.execute(toolName: "late_concurrent", lane: .concurrent) {
                try? await Task.sleep(nanoseconds: 80_000_000)
                return .held(MCPCallToolResult(content: [.text("stale hold")]), reason: "old_turn")
            }
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        await guardActor.resetHold()
        _ = try await lateCall.value
        #expect(!(await guardActor.isHeld))
    }
}
