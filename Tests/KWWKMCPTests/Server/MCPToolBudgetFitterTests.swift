import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import KWWKAI
import KWWKMCP
import Testing

@Suite("MCPToolBudgetFitter")
struct MCPToolBudgetFitterTests {
    private func makeLargeTool(name: String, descriptionSize: Int = 500, propertyCount: Int = 8) -> MCPTool {
        var props: [String: JSONValue] = [:]
        for i in 0..<propertyCount {
            props["param_\(i)"] = .object([
                "type": "string",
                "description": .string("Detailed documentation for parameter \(i) of \(name) " + String(repeating: "x", count: 80)),
            ])
        }
        return MCPTool(
            name: name,
            title: "Title for \(name)",
            description: "Tool \(name): " + String(repeating: "details ", count: max(1, descriptionSize / 8)),
            inputSchema: .object([
                "type": "object",
                "properties": .object(props),
                "required": .array([.string("param_0")]),
            ])
        )
    }

    @Test("default limits are 22_000 raw and 31_000 wrapped and stay bounded on overflow")
    func defaultBudgetOverflowAndPriority() {
        let config = MCPToolBudgetConfig()
        #expect(config.rawLimit == 22_000)
        #expect(config.wrappedLimit == 31_000)

        var candidates: [MCPToolBudgetCandidate] = []
        for idx in 0..<45 {
            let tool = makeLargeTool(name: "tool_\(String(format: "%02d", idx))")
            let priority = idx == 44 ? 100 : (idx < 5 ? 50 : 0)
            let pinned = idx == 43
            candidates.append(MCPToolBudgetCandidate(tool: tool, priority: priority, pinDirect: pinned))
        }

        let fitter = MCPToolBudgetFitter(config: config)
        let fit = fitter.fit(candidates)

        #expect(fit.usedOverflowMetaTools)
        #expect(!fit.overflowTools.isEmpty)
        #expect(fit.totalRawBytes <= config.rawLimit)
        #expect(fit.totalWrappedBytes <= config.wrappedLimit)

        let exposedNames = Set(fit.exposedTools.map(\.name))
        #expect(exposedNames.contains("host_tool"))
        #expect(exposedNames.contains("tool_search"))
        // Pinned and highest-priority tools must be exposed directly.
        #expect(exposedNames.contains("tool_43"))
        #expect(exposedNames.contains("tool_44"))
    }

    @Test("tight budget with a single oversized tool still exposes compact meta-tools")
    func tightBudgetSingleOversizedTool() {
        let tight = MCPToolBudgetConfig(rawLimit: 900, wrappedLimit: 1_700, perToolWrapperOverhead: 350)
        let giant = makeLargeTool(name: "giant_analyzer", descriptionSize: 2_000, propertyCount: 30)
        let fitter = MCPToolBudgetFitter(config: tight)
        let fit = fitter.fit([MCPToolBudgetCandidate(tool: giant)])

        #expect(fit.usedOverflowMetaTools)
        #expect(fit.overflowTools.map(\.name) == ["giant_analyzer"])
        let exposedNames = Set(fit.exposedTools.map(\.name))
        #expect(exposedNames.contains("host_tool"))
        #expect(exposedNames.contains("tool_search"))
    }

    @Test("end-to-end tool_search and host_tool execution over MCPLoopbackServer")
    func endToEndOverflowMetaTools() async throws {
        let budget = MCPToolBudgetConfig(rawLimit: 1_500, wrappedLimit: 2_400, perToolWrapperOverhead: 350)
        var tools: [MCPRegisteredTool] = []
        for idx in 0..<12 {
            let name = idx == 11 ? "calendar_create_event" : "utility_action_\(idx)"
            let desc = idx == 11
                ? "Create a calendar meeting invite with attendees and start time."
                : "General utility operation number \(idx) with extended schema documentation."
            let descriptor = MCPTool(
                name: name,
                description: desc,
                inputSchema: .object([
                    "type": "object",
                    "properties": .object([
                        "title": .object(["type": "string", "description": .string("Primary title for \(name)")]),
                        "payload": .object(["type": "string", "description": .string(String(repeating: "z", count: 140))]),
                    ]),
                ])
            )
            tools.append(MCPRegisteredTool(
                descriptor: descriptor,
                priority: idx == 11 ? -10 : (idx < 2 ? 10 : 0)
            ) { args in
                let title: String = if case .string(let s)? = args["title"] { s } else { "untitled" }
                return .completed(MCPCallToolResult(content: [.text("executed:\(name):\(title)")]))
            })
        }

        let server = MCPLoopbackServer(budgetConfig: budget, tools: tools)
        _ = try await server.start()
        defer { Task { await server.stop() } }

        let fit = server.currentFitResult
        #expect(fit.usedOverflowMetaTools)
        #expect(fit.overflowTools.contains(where: { $0.name == "calendar_create_event" }))

        let url = try #require(server.url)

        func callRPC(_ message: JSONRPCMessage) async throws -> JSONValue {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(server.bearerToken)", forHTTPHeaderField: "Authorization")
            request.httpBody = try message.encoded()
            let (data, response) = try await URLSession.shared.data(for: request)
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 200)
            let decoded = try JSONRPCMessage.decodeAll(data)
            guard case .response(_, let result)? = decoded.first else {
                Issue.record("expected JSON-RPC response, got \(decoded)")
                return .null
            }
            return result
        }

        // 1. Discover hidden calendar tool via `tool_search`
        let searchResult = try await callRPC(.request(
            id: .int(1),
            method: "tools/call",
            params: .object([
                "name": "tool_search",
                "arguments": .object(["query": "calendar meeting invite"]),
            ])
        ))
        let parsedSearch = MCPCallToolResult(json: searchResult)
        #expect(!parsedSearch.isError)
        let searchText: String = if case .text(let s)? = parsedSearch.content.first { s } else { "" }
        #expect(searchText.contains("calendar_create_event"))

        // 2. Execute hidden calendar tool via `host_tool`
        let execResult = try await callRPC(.request(
            id: .int(2),
            method: "tools/call",
            params: .object([
                "name": "host_tool",
                "arguments": .object([
                    "name": "calendar_create_event",
                    "arguments": .object(["title": "Design Sync"]),
                ]),
            ])
        ))
        let parsedExec = MCPCallToolResult(json: execResult)
        #expect(!parsedExec.isError)
        #expect(parsedExec.content == [.text("executed:calendar_create_event:Design Sync")])
    }
}
