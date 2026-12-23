import Foundation
import Testing
@testable import KWWKAgent

@Suite("Built-in subagent definitions")
struct BuiltinSubagentDefinitionTests {
    @Test("factory definitions sanitize tool sets")
    func factoryToolSetsAreSafe() {
        let general = SubagentDefinition.general()
        #expect(general.name == "general")
        #expect(general.tools == nil)
        #expect(general.prompt.contains("general-purpose coding agent"))
        #expect(!general.description.contains("planning"))
        #expect(!general.description.contains("review"))

        let explore = SubagentDefinition.explore(tools: .standard)
        #expect(explore.name == "explore")
        #expect(explore.tools == .readOnly)
        #expect(explore.description.contains("parallel"))
        #expect(explore.description.contains("agent_send"))
        #expect(explore.prompt.contains("read-only code exploration"))
        #expect(explore.prompt.contains("Do not edit"))
    }

    @Test("builtins respect selection and available tools")
    func builtinsRespectSelection() {
        let readOnly = SubagentDefinition.builtins(
            for: .readOnly,
            selection: [.general, .explore]
        )
        #expect(readOnly.map(\.name) == ["explore", "general"])
        #expect(readOnly.first { $0.name == "general" }?.tools == nil)

        let selected = SubagentDefinition.builtins(
            for: .standard,
            selection: [.explore]
        )
        #expect(selected.map(\.name) == ["explore"])
    }

    @Test("builtin selection parses CLI names")
    func selectionParsing() {
        #expect(BuiltinSubagentSelection.parseList("general,Explore") == [.general, .explore])
        #expect(BuiltinSubagentSelection.parseList("none") == BuiltinSubagentSelection.none)
        #expect(BuiltinSubagentSelection.parseList("all") == .all)
        #expect(BuiltinSubagentSelection.parseList("test-runner") == nil)
        #expect(BuiltinSubagentSelection.parseList("plan") == nil)
        #expect(BuiltinSubagentSelection.parseList("code-reviewer") == nil)
        #expect(BuiltinSubagentSelection.parseList("review") == nil)
        #expect(BuiltinSubagentSelection.parseList("reviewer") == nil)
        #expect(BuiltinSubagentSelection.parseList("read-only") == .readOnly)
        #expect(BuiltinSubagentSelection.parseList("bad") == nil)
    }

    @Test("builtin selection validates every token before applying all")
    func selectionValidatesBeforeApplyingAll() {
        #expect(BuiltinSubagentSelection.parseList("all,typo") == nil)
        #expect(BuiltinSubagentSelection.parseList("typo,all") == nil)
        #expect(BuiltinSubagentSelection.parseList("default,typo") == nil)
        #expect(BuiltinSubagentSelection.parseList("all,explore") == .all)
        #expect(BuiltinSubagentSelection.parseList("general,ALL,explore") == .all)
        #expect(BuiltinSubagentSelection.parseList("defaults,explore") == .all)
    }

    @Test("builtin negative selections must appear alone")
    func negativeSelectionMustAppearAlone() {
        for alias in ["none", "off", "false", "0"] {
            #expect(BuiltinSubagentSelection.parseList(alias) == BuiltinSubagentSelection.none)
            #expect(BuiltinSubagentSelection.parseList("\(alias),general") == nil)
            #expect(BuiltinSubagentSelection.parseList("general,\(alias)") == nil)
            #expect(BuiltinSubagentSelection.parseList("all,\(alias)") == nil)
            #expect(BuiltinSubagentSelection.parseList("\(alias),all") == nil)
        }
    }

    @Test("CodingAgentConfig helper installs builtins")
    func configHelper() {
        let base = CodingAgentConfig(
            model: .init(id: "m", name: "m", api: "a", provider: "p"),
            cwd: "/tmp",
            tools: .standard,
            bashEnvironment: testBashEnvironment
        )

        let configured = base.withBuiltinSubagents(.general.union(.explore))
        #expect(configured.subagents.map { $0.name } == ["explore", "general"])
        #expect(base.subagents.isEmpty)
    }
}
