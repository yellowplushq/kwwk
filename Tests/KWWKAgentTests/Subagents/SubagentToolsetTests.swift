import Foundation
import Testing
@testable import KWWKAgent
@testable import KWWKAI

@Suite("SubagentToolset")
struct SubagentToolsetTests {
    @Test("exposes agent, agent_send, and agent_history without a background manager")
    func exposesAgentTool() async {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let toolset = createSubagentToolset(
            cwd: "/tmp/workspace",
            model: faux.getModel(),
            bashEnvironment: [:]
        )

        #expect(toolset.tools.map(\.name) == ["agent", "agent_send", "agent_history"])
    }

    @Test("exposes the same tools when a background manager is attached")
    func addsHistoryToolWithManager() async {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let toolset = createSubagentToolset(
            cwd: "/tmp/workspace",
            model: faux.getModel(),
            backgroundManager: BackgroundTaskManager(),
            bashEnvironment: [:]
        )

        #expect(toolset.tools.map(\.name) == ["agent", "agent_send", "agent_history"])
    }

    @Test("defaults to the builtin subagent lineup for the child tool set")
    func defaultsToBuiltins() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let toolset = createSubagentToolset(
            cwd: "/tmp/workspace",
            model: faux.getModel(),
            childTools: .standard,
            bashEnvironment: [:]
        )
        let agentTool = try #require(toolset.tools.first { $0.name == "agent" })

        // The builtin lineup for .standard reaches the model through the
        // tool description's agent list.
        for builtin in ["explore", "general"] {
            #expect(agentTool.description.contains(builtin), "missing builtin \(builtin)")
        }
        for removed in ["- plan:", "- code-reviewer:"] {
            #expect(!agentTool.description.contains(removed), "unexpected removed builtin \(removed)")
        }
    }

    @Test("propagates availableSkills into the parent snapshot for child subagents")
    func propagatesAvailableSkills() async {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let skill = Skill(
            name: "ios-verify",
            description: "Verify iOS builds on simulator",
            path: "/run/airbuild/skills/ios-verify/SKILL.md",
            body: "# iOS Verify"
        )
        let toolset = createSubagentToolset(
            cwd: "/tmp/workspace",
            model: faux.getModel(),
            bashEnvironment: [:],
            availableSkills: [skill]
        )

        let snapshot = toolset.parent.snapshot()
        #expect(snapshot.availableSkills.count == 1)
        #expect(snapshot.availableSkills.first?.name == "ios-verify")
        #expect(snapshot.availableSkills.first?.path == "/run/airbuild/skills/ios-verify/SKILL.md")
    }
}
