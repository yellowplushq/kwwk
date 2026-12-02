import Foundation
import Testing
@testable import KWWKAI
@testable import KWWKAgent
@testable import KWWKMCP

@Suite("MCP serverLabel in MCPManager and tool_search")
struct MCPServerLabelTests {
    let url = URL(string: "https://mcp.example.com/mcp")!

    @Test("propagates serverLabel into tool descriptions and tool_search without changing tool names")
    func propagatesLabelAndSearchMatches() async throws {
        let server1 = FakeHTTPMCPServer()
        let server2 = FakeHTTPMCPServer()
        let url = url
        let manager = MCPManager(
            configs: [
                MCPServerConfig(
                    name: "gmail",
                    transport: .http(url: url),
                    startupTimeoutSeconds: startupBound
                ),
                MCPServerConfig(
                    name: "gmail_2",
                    transport: .http(url: url),
                    startupTimeoutSeconds: startupBound,
                    serverLabel: "公司日历 · hwang@yellowplus.com"
                ),
            ],
            reconnectPolicy: .none,
            transportFactory: { config, auth in
                guard case .http(let url, let headers) = config.transport else { throw MCPError.notConnected }
                let backend = config.name == "gmail" ? server1 : server2
                return MCPStreamableHTTPTransport(url: url, headers: headers, httpClient: backend, auth: auth)
            }
        )

        let catalog = await manager.makeToolCatalog(searchWaitSeconds: startupBound)
        await manager.waitForStartup(timeout: startupBound)

        let tools = await manager.tools()
        #expect(tools.map(\.tool.name) == [
            "mcp__gmail__one",
            "mcp__gmail__two",
            "mcp__gmail_2__one",
            "mcp__gmail_2__two",
        ])

        let unlabeled = try #require(tools.first { $0.tool.name == "mcp__gmail__one" })
        #expect(!unlabeled.tool.description.hasPrefix("["))
        #expect(unlabeled.tool.description == "MCP tool one\n\n(MCP server: gmail, tool: one)")

        let labeled = try #require(tools.first { $0.tool.name == "mcp__gmail_2__one" })
        #expect(labeled.tool.description == "[公司日历 · hwang@yellowplus.com] MCP tool one\n\n(MCP server: gmail_2, tool: one)")

        let searchTool = makeToolSearchTool(catalog: catalog)
        let searchResult = try await searchTool.execute(
            "call-1",
            .object(["query": .string("hwang@yellowplus.com")]),
            nil,
            nil
        )
        guard case .text(let textContent)? = searchResult.content.first else {
            Issue.record("expected text search result")
            await manager.shutdown()
            return
        }
        #expect(textContent.text.contains("- mcp__gmail_2__one: [公司日历 · hwang@yellowplus.com] MCP tool one"))
        #expect(textContent.text.contains("- mcp__gmail_2__two: [公司日历 · hwang@yellowplus.com] MCP tool two"))
        #expect(!textContent.text.contains("mcp__gmail__one"))

        await manager.shutdown()
    }

    @Test("updateServer updates serverLabel in place without reconnecting and fires onToolsChanged")
    func metadataOnlyUpdateDoesNotReconnect() async throws {
        let server = FakeHTTPMCPServer()
        let connectCount = Collector<Int>()
        let authProvider = SteppingTokenProvider(["token-1"])
        server.acceptedTokens = ["token-1"]
        let url = url
        let initialConfig = MCPServerConfig(
            name: "gmail",
            transport: .http(url: url),
            startupTimeoutSeconds: startupBound,
            description: "Initial",
            serverLabel: "Personal"
        )
        let manager = MCPManager(
            configs: [initialConfig],
            auth: ["gmail": .provider(authProvider)],
            reconnectPolicy: .none,
            transportFactory: { config, auth in
                connectCount.append(1)
                guard case .http(let url, let headers) = config.transport else { throw MCPError.notConnected }
                return MCPStreamableHTTPTransport(url: url, headers: headers, httpClient: server, auth: auth)
            }
        )

        let descriptions = Collector<[String]>()
        await manager.onToolsChanged { tools in
            descriptions.append(tools.map(\.tool.description))
        }

        await manager.waitForStartup(timeout: startupBound)
        #expect(connectCount.values.count == 1)
        #expect(await waitUntil { descriptions.values.count == 1 })
        #expect(await manager.tools().first?.tool.description.hasPrefix("[Personal] ") == true)

        // Updating only serverLabel and description with the same auth provider keeps the live connection.
        var renamed = initialConfig
        renamed.description = "Renamed"
        renamed.serverLabel = "公司日历 · hwang@yellowplus.com"
        try await manager.updateServer(renamed, auth: .provider(authProvider))

        #expect(connectCount.values.count == 1)
        #expect(await manager.statuses().first?.state == .connected)
        #expect(await waitUntil { descriptions.values.count == 2 })
        #expect(await manager.tools().first?.tool.description
            == "[公司日历 · hwang@yellowplus.com] MCP tool one\n\n(MCP server: gmail, tool: one)")
        #expect(await manager.promptSection()?.contains("- gmail: Renamed") == true)

        // Clearing serverLabel updates tools in place and fires onToolsChanged again.
        var cleared = renamed
        cleared.serverLabel = nil
        try await manager.updateServer(cleared, auth: .provider(authProvider))
        #expect(connectCount.values.count == 1)
        #expect(await waitUntil { descriptions.values.count == 3 })
        #expect(await manager.tools().first?.tool.description == "MCP tool one\n\n(MCP server: gmail, tool: one)")

        // Changing nil -> whitespace-only produces the same effective label, so no extra notification fires.
        var whitespace = cleared
        whitespace.serverLabel = "   \n  "
        try await manager.updateServer(whitespace, auth: .provider(authProvider))
        #expect(connectCount.values.count == 1)
        #expect(descriptions.values.count == 3)

        // Passing a different auth provider instance forces a reconnect.
        let otherProvider = SteppingTokenProvider(["token-1"])
        try await manager.updateServer(whitespace, auth: .provider(otherProvider))
        await manager.waitForStartup(timeout: startupBound)
        #expect(connectCount.values.count == 2)

        // Changing transport headers forces a reconnect.
        var changedTransport = whitespace
        changedTransport.transport = .http(url: url, headers: ["X-Extra": "1"])
        try await manager.updateServer(changedTransport, auth: .provider(otherProvider))
        await manager.waitForStartup(timeout: startupBound)
        #expect(connectCount.values.count == 3)

        await manager.shutdown()
    }

    @Test("updateServer handles Equatable value-type auth providers accurately")
    func equatableStructAuthProvider() async throws {
        struct StaticTokenAuth: MCPAuthProvider, Equatable {
            var value: String
            func token() async throws -> String? { value }
        }

        let server = FakeHTTPMCPServer()
        server.acceptedTokens = ["tok-1", "tok-2"]
        let connectCount = Collector<Int>()
        let url = url
        let config = MCPServerConfig(
            name: "gmail",
            transport: .http(url: url),
            startupTimeoutSeconds: startupBound,
            serverLabel: "Account A"
        )
        let manager = MCPManager(
            configs: [config],
            auth: ["gmail": .provider(StaticTokenAuth(value: "tok-1"))],
            reconnectPolicy: .none,
            transportFactory: { config, auth in
                connectCount.append(1)
                guard case .http(let url, let headers) = config.transport else { throw MCPError.notConnected }
                return MCPStreamableHTTPTransport(url: url, headers: headers, httpClient: server, auth: auth)
            }
        )

        await manager.waitForStartup(timeout: startupBound)
        #expect(connectCount.values.count == 1)

        var renamed = config
        renamed.serverLabel = "Account B"
        try await manager.updateServer(renamed, auth: .provider(StaticTokenAuth(value: "tok-1")))
        #expect(connectCount.values.count == 1)
        #expect(await manager.tools().first?.tool.description.hasPrefix("[Account B] ") == true)

        try await manager.updateServer(renamed, auth: .provider(StaticTokenAuth(value: "tok-2")))
        await manager.waitForStartup(timeout: startupBound)
        #expect(connectCount.values.count == 2)

        await manager.shutdown()
    }
}
