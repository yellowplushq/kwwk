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
                return MCPCallToolResult(content: [.text("executed:\(name):\(title)")])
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

    @Test("budget fitter deduplicates tools, compacts pinDirect before overflowing, and preserves JSON Schema structural keys")
    func deduplicationPinnedCompactionAndSchemaPreservation() {
        let fitter = MCPToolBudgetFitter(config: MCPToolBudgetConfig(rawLimit: 1_500, wrappedLimit: 3_000, perToolWrapperOverhead: 350))

        // Preserve $ref, $defs, definitions, additionalProperties, and empty `{}` property schemas.
        let richSchema: JSONValue = .object([
            "type": "object",
            "additionalProperties": .bool(false),
            "$defs": .object([
                "Node": .object(["type": "string", "description": "A node name"]),
            ]),
            "definitions": .object([
                "Legacy": .object(["type": "integer"]),
            ]),
            "properties": .object([
                "refField": .object(["$ref": "#/$defs/Node"]),
                "anyPayload": .object([:]),
            ]),
        ])
        let compacted = fitter.compactSchema(richSchema, dropDescriptions: true, maxDescriptionBytes: 0, isRoot: true)
        #expect(compacted["additionalProperties"] == .bool(false))
        #expect(compacted["$defs"]?["Node"]?["type"] == .string("string"))
        #expect(compacted["definitions"]?["Legacy"]?["type"] == .string("integer"))
        #expect(compacted["properties"]?["refField"]?["$ref"] == .string("#/$defs/Node"))
        // Empty `{}` property schema MUST remain `{}` (not coerced to `{"type":"object"}`).
        #expect(compacted["properties"]?["anyPayload"] == .object([:]))

        // Duplicate tool names in fit & searchOverflow never crash.
        let dupA = MCPTool(name: "dup_tool", description: "old")
        let dupB = MCPTool(name: "dup_tool", description: "latest calendar sync")
        let searchRes = fitter.searchOverflow(query: "calendar", in: [dupA, dupB])
        #expect(searchRes.count == 1)
        #expect(searchRes[0].description == "latest calendar sync")

        // Two verbose `pinDirect` tools whose normal-compacted total exceeds rawLimit
        // must BOTH fit once aggressively compacted before overflowing either one,
        // while a large unpinned tool overflows.
        let p1 = makeLargeTool(name: "pin_one", descriptionSize: 400, propertyCount: 6)
        let p2 = makeLargeTool(name: "pin_two", descriptionSize: 400, propertyCount: 6)
        let extra = makeLargeTool(name: "extra_unpinned", descriptionSize: 800, propertyCount: 25)
        let probe = MCPToolBudgetFitter()
        let metaRaw = probe.makeMetaTools().reduce(0) { $0 + probe.encodedByteCount(of: $1) }
        let aggBoth = probe.encodedByteCount(of: probe.compactTool(p1, aggressive: true))
            + probe.encodedByteCount(of: probe.compactTool(p2, aggressive: true))
        let normalBoth = probe.encodedByteCount(of: probe.compactTool(p1, aggressive: false))
            + probe.encodedByteCount(of: probe.compactTool(p2, aggressive: false))
        #expect(aggBoth < normalBoth)
        let pinRawLimit = metaRaw + aggBoth + 40
        #expect(pinRawLimit < metaRaw + normalBoth)

        let pinFitter = MCPToolBudgetFitter(config: MCPToolBudgetConfig(rawLimit: pinRawLimit, wrappedLimit: 5_000, perToolWrapperOverhead: 350))
        let fit = pinFitter.fit([
            MCPToolBudgetCandidate(tool: p1, priority: 10, pinDirect: true),
            MCPToolBudgetCandidate(tool: p2, priority: 5, pinDirect: true),
            MCPToolBudgetCandidate(tool: extra, priority: 0, pinDirect: false),
            MCPToolBudgetCandidate(tool: extra, priority: 0, pinDirect: false),
        ])
        let exposedNames = Set(fit.exposedTools.map(\.name))
        #expect(exposedNames.contains("pin_one"))
        #expect(exposedNames.contains("pin_two"))
        #expect(fit.overflowTools.map(\.name) == ["extra_unpinned"])
    }

    @Test("searchOverflow defaults to 5 results and filters low-relevance BM25 noise")
    func searchOverflowDefaultLimitAndThreshold() {
        let fitter = MCPToolBudgetFitter()
        let meta = fitter.makeMetaTools()
        let searchMeta = meta.first { $0.name == "tool_search" }
        #expect(searchMeta?.inputSchema["properties"]?["limit"]?["description"] == .string("Max tools to return (default 5)"))

        let many = (1...8).map { MCPTool(name: "github_issue_\($0)", description: "Manage GitHub issue \($0)") }
        #expect(fitter.searchOverflow(query: "github issue", in: many).count == 5)

        let mixed = [
            MCPTool(name: "list_schedules", description: "List scheduled tasks"),
            MCPTool(name: "create_schedule", description: "Create a scheduled task"),
            MCPTool(name: "list_projects", description: "List all projects"),
            MCPTool(name: "list_models", description: "List available models"),
            MCPTool(name: "bot_list_channels", description: "List chat channels"),
        ]
        let matches = fitter.searchOverflow(query: "list schedules", in: mixed)
        #expect(Set(matches.map(\.name)) == ["list_schedules", "create_schedule"])
    }

    @Test("pinDirect tools preserve full property descriptions when non-pinned tools overflow")
    func pinnedToolsPreserveFullPropertyDescriptionsUnderOverflow() {
        let longShortReply = String(repeating: "Detailed formatting guidance for short_reply. ", count: 25)
            + "Every message needs one; for a short message, repeat it."
        #expect(longShortReply.utf8.count > 1_100)

        let sendMessage = MCPTool(
            name: "bot_send_message",
            title: "Send Message",
            description: "Send a message to a chat channel with an optional card and mandatory short_reply summary.",
            inputSchema: .object([
                "type": "object",
                "properties": .object([
                    "channel_id": .object(["type": "string", "description": "Target channel identifier"]),
                    "text": .object(["type": "string", "description": "Markdown message body to post"]),
                    "short_reply": .object(["type": "string", "description": .string(longShortReply)]),
                ]),
                "required": .array([.string("channel_id"), .string("text"), .string("short_reply")]),
            ])
        )

        var candidates: [MCPToolBudgetCandidate] = [
            MCPToolBudgetCandidate(tool: sendMessage, priority: 100, pinDirect: true),
        ]
        for idx in 0..<13 {
            candidates.append(MCPToolBudgetCandidate(
                tool: makeLargeTool(name: "pinned_core_\(idx)", descriptionSize: 180, propertyCount: 3),
                priority: 80 - idx,
                pinDirect: true
            ))
        }
        for idx in 0..<28 {
            candidates.append(MCPToolBudgetCandidate(
                tool: makeLargeTool(name: "unpinned_ext_\(idx)", descriptionSize: 600, propertyCount: 8),
                priority: 0,
                pinDirect: false
            ))
        }

        let config = MCPToolBudgetConfig()
        let fitter = MCPToolBudgetFitter(config: config)
        let fit = fitter.fit(candidates)

        #expect(fit.usedOverflowMetaTools)
        #expect(!fit.overflowTools.isEmpty)
        #expect(fit.totalRawBytes <= config.rawLimit)
        #expect(fit.totalWrappedBytes <= config.wrappedLimit)

        let exposedSend = fit.exposedTools.first { $0.name == "bot_send_message" }
        #expect(exposedSend != nil)
        let exposedShortReply = exposedSend?.inputSchema["properties"]?["short_reply"]?["description"]
        #expect(exposedShortReply == .string(longShortReply))
    }

    @Test("compacting non-pinned tools first preserves full pinDirect descriptions without overflow")
    func compactingNonPinnedFirstPreservesPinnedWithoutOverflow() {
        let criticalDesc = String(repeating: "Critical instruction for pinned parameter. ", count: 12)
            + "MUST NOT BE TRUNCATED."
        let pinned = MCPTool(
            name: "pinned_critical",
            description: "Critical pinned tool with full guidance that must remain intact.",
            inputSchema: .object([
                "type": "object",
                "properties": .object([
                    "critical_param": .object(["type": "string", "description": .string(criticalDesc)]),
                ]),
                "required": .array([.string("critical_param")]),
            ])
        )
        let unpinned = (0..<4).map { idx in
            makeLargeTool(name: "verbose_unpinned_\(idx)", descriptionSize: 700, propertyCount: 6)
        }

        let probe = MCPToolBudgetFitter()
        let verbatimRaw = probe.encodedByteCount(of: pinned)
            + unpinned.reduce(0) { $0 + probe.encodedByteCount(of: $1) }
        let mixedRaw = probe.encodedByteCount(of: pinned)
            + unpinned.reduce(0) { $0 + probe.encodedByteCount(of: probe.compactTool($1, aggressive: false)) }
        #expect(mixedRaw < verbatimRaw)

        let config = MCPToolBudgetConfig(
            rawLimit: mixedRaw + 50,
            wrappedLimit: 10_000,
            perToolWrapperOverhead: 350
        )
        let fitter = MCPToolBudgetFitter(config: config)
        let fit = fitter.fit(
            [MCPToolBudgetCandidate(tool: pinned, priority: 100, pinDirect: true)]
            + unpinned.map { MCPToolBudgetCandidate(tool: $0, priority: 0, pinDirect: false) }
        )

        #expect(!fit.usedOverflowMetaTools)
        #expect(fit.overflowTools.isEmpty)
        let exposedPinned = fit.exposedTools.first { $0.name == "pinned_critical" }
        #expect(exposedPinned?.inputSchema["properties"]?["critical_param"]?["description"] == .string(criticalDesc))
    }

    @Test("alwaysExposeMetaTools and deferToProxy keep tools/list invariant as MCP tools come and go")
    func alwaysExposeMetaToolsAndDeferToProxyKeepExposedStable() {
        let config = MCPToolBudgetConfig(
            rawLimit: 22_000,
            wrappedLimit: 31_000,
            alwaysExposeMetaTools: true
        )
        let fitter = MCPToolBudgetFitter(config: config)
        let direct = MCPTool(name: "bot_send_message", description: "Send a chat reply.")
        let figmaRead = MCPTool(name: "mcp__figma__get_design_context", description: "Read Figma node.")
        let figmaWrite = MCPTool(name: "mcp__figma__create_frame", description: "Create Figma frame.")

        let beforeAuth = fitter.fit([
            MCPToolBudgetCandidate(tool: direct, priority: 100, pinDirect: true),
        ])
        #expect(beforeAuth.usedOverflowMetaTools)
        #expect(beforeAuth.exposedTools.map(\.name) == ["bot_send_message", "host_tool", "tool_search"])
        #expect(beforeAuth.overflowTools.isEmpty)

        let afterAuth = fitter.fit([
            MCPToolBudgetCandidate(tool: direct, priority: 100, pinDirect: true),
            MCPToolBudgetCandidate(tool: figmaRead, priority: 0, pinDirect: false, deferToProxy: true),
            MCPToolBudgetCandidate(tool: figmaWrite, priority: 0, pinDirect: false, deferToProxy: true),
        ])
        #expect(afterAuth.usedOverflowMetaTools)
        #expect(afterAuth.exposedTools.map(\.name) == beforeAuth.exposedTools.map(\.name))
        #expect(afterAuth.overflowTools.map(\.name) == ["mcp__figma__get_design_context", "mcp__figma__create_frame"])
    }
}
