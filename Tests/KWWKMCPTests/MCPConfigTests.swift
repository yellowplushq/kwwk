import Foundation
import Testing
@testable import KWWKMCP

@Suite("MCP config")
struct MCPConfigTests {
    @Test("tool exposure: exact name, then patterns, then the server default")
    func exposure() {
        let config = MCPServerConfig(
            name: "fs",
            transport: .stdio(command: "fs"),
            toolExposure: ["delete_*": .hidden, "delete_tmp": .deferred]
        )
        #expect(config.exposure(forTool: "delete_all") == .hidden)
        #expect(config.exposure(forTool: "delete_tmp") == .deferred)
        #expect(config.exposure(forTool: "read") == .deferred)
    }

    @Test("glob patterns")
    func glob() {
        #expect(MCPGlob.matches(pattern: "get_*", value: "get_issue"))
        #expect(MCPGlob.matches(pattern: "*_issue", value: "get_issue"))
        #expect(MCPGlob.matches(pattern: "*", value: ""))
        #expect(MCPGlob.matches(pattern: "a*b*c", value: "aXbYc"))
        #expect(!MCPGlob.matches(pattern: "a*b*c", value: "aXcYb"))
        #expect(!MCPGlob.matches(pattern: "ab*ab", value: "ab"))
        #expect(!MCPGlob.matches(pattern: "get_*", value: "list_issue"))
    }

    @Test("MCPServerConfig Codable round-trip with and without serverLabel")
    func codableRoundTrip() throws {
        let withLabel = MCPServerConfig(
            name: "gmail_2",
            transport: .http(url: URL(string: "https://mcp.example.com/gmail")!, headers: ["X-Account": "work"]),
            exposure: .deferred,
            toolExposure: ["delete_*": .hidden],
            startupTimeoutSeconds: 15,
            toolTimeoutSeconds: 45,
            toolMaxTotalTimeoutSeconds: 120,
            description: "Work Gmail",
            serverLabel: "公司邮件 · hwang@yellowplus.com"
        )
        let encodedWithLabel = try JSONEncoder().encode(withLabel)
        let decodedWithLabel = try JSONDecoder().decode(MCPServerConfig.self, from: encodedWithLabel)
        #expect(decodedWithLabel == withLabel)
        #expect(decodedWithLabel.serverLabel == "公司邮件 · hwang@yellowplus.com")

        let withoutLabel = MCPServerConfig(
            name: "fs",
            transport: .stdio(command: "fs", args: ["--root", "/tmp"], env: ["A": "1"], cwd: "/tmp"),
            description: "Local files"
        )
        #expect(withoutLabel.serverLabel == nil)
        let encodedWithoutLabel = try JSONEncoder().encode(withoutLabel)
        let decodedWithoutLabel = try JSONDecoder().decode(MCPServerConfig.self, from: encodedWithoutLabel)
        #expect(decodedWithoutLabel == withoutLabel)
        #expect(decodedWithoutLabel.serverLabel == nil)

        // Legacy JSON payload omitting `serverLabel` decodes cleanly with nil.
        let jsonObject = try #require(
            try JSONSerialization.jsonObject(with: encodedWithLabel) as? [String: Any]
        )
        var legacyObject = jsonObject
        legacyObject.removeValue(forKey: "serverLabel")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyObject)
        let decodedLegacy = try JSONDecoder().decode(MCPServerConfig.self, from: legacyData)
        var expectedLegacy = withLabel
        expectedLegacy.serverLabel = nil
        #expect(decodedLegacy == expectedLegacy)
        #expect(decodedLegacy.serverLabel == nil)
    }
}
