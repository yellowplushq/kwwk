import Foundation
import Testing
@testable import KWWKAgent
@testable import KWWKAI

private func namedTool(_ name: String, _ description: String, properties: [String: JSONValue] = [:]) -> AgentTool {
    AgentTool(
        name: name,
        label: name,
        description: description,
        parameters: .object(["type": "object", "properties": .object(properties)]),
        execute: { _, _, _, _ in AgentToolResult(content: [.text(TextContent(text: "\(name) ran"))]) }
    )
}

private struct TestFailure: Error {}

private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private actor ContextLog {
    var contexts: [Context] = []
    func record(_ context: Context) { contexts.append(context) }
}

@Suite("Tool search ranking")
struct ToolSearchRankingTests {
    @Test("tokenizer splits camelCase, drops stop words and singularizes")
    func tokenize() {
        #expect(ToolSearchRanker.tokenize("searchIssues in the HTTPServer") == ["search", "issue", "http", "server"])
        #expect(ToolSearchRanker.tokenize("mcp__github__list_pull_requests") == ["mcp", "github", "list", "pull", "request"])
    }

    @Test("BM25 ranks the most specific match first and ignores non-matches")
    func rank() {
        let documents = [
            ToolSearchDocument(tool: namedTool("mcp__gh__search_issues", "Search GitHub issues by query")),
            ToolSearchDocument(tool: namedTool("mcp__gh__create_issue", "Create a GitHub issue")),
            ToolSearchDocument(tool: namedTool("mcp__slack__post", "Post a Slack message")),
        ]
        let matches = ToolSearchRanker().rank(query: "search issues", documents: documents, limit: 5)
        #expect(matches.first?.name == "mcp__gh__search_issues")
        #expect(!matches.contains { $0.name == "mcp__slack__post" })
        #expect(ToolSearchRanker().rank(query: "the of", documents: documents, limit: 5).isEmpty)
        #expect(ToolSearchRanker().rank(query: "issue", documents: documents, limit: 1).count == 1)
    }

    @Test("schema property names and descriptions are searchable")
    func schemaText() {
        let tool = namedTool("mcp__db__run", "Run something", properties: [
            "sql": .object(["type": "string", "description": "PostgreSQL statement"]),
        ])
        let matches = ToolSearchRanker().rank(
            query: "sql statement",
            documents: [ToolSearchDocument(tool: tool), ToolSearchDocument(tool: namedTool("other", "unrelated"))],
            limit: 3
        )
        #expect(matches.map(\.name) == ["mcp__db__run"])
    }

    @Test("BM25 relative-score threshold drops unrelated generic-verb tail matches")
    func relativeScoreThresholdFiltersNoise() {
        let tools = [
            namedTool("list_schedules", "List scheduled tasks for this project or team"),
            namedTool("create_schedule", "Create a new scheduled task with cron expression"),
            namedTool("update_schedule", "Update an existing scheduled task"),
            namedTool("delete_schedule", "Delete a scheduled task by ID"),
            namedTool("list_models", "List available AI models for agents"),
            namedTool("set_model", "Change the AI model used by an agent"),
            namedTool("list_projects", "List all projects in this workspace"),
            namedTool("list_team_members", "List all human and agent members in the team"),
            namedTool("bot_list_channels", "List chat channels the bot can access"),
            namedTool("list_agent_templates", "List available agent templates"),
            namedTool("connection", "Manage external MCP server connections and list integrations"),
            namedTool("update_profile", "Update agent profile settings and list display fields"),
        ]
        let documents = tools.map(ToolSearchDocument.init(tool:))

        let scheduleMatches = ToolSearchRanker().rank(query: "list schedules", documents: documents, limit: 10)
        #expect(Set(scheduleMatches.map(\.name)) == [
            "list_schedules", "create_schedule", "update_schedule", "delete_schedule",
        ])

        let modelMatches = ToolSearchRanker().rank(query: "list models", documents: documents, limit: 10)
        #expect(Set(modelMatches.map(\.name)) == ["list_models", "set_model"])

        // Disabling the threshold restores all positive-score tail hits.
        let unfiltered = ToolSearchRanker(minRelativeScore: 0).rank(query: "list schedules", documents: documents, limit: 10)
        #expect(unfiltered.count > scheduleMatches.count)
    }

    @Test("default tool_search limit is 5 and repeat searches do not slide into unrelated tail tools")
    func defaultLimitAndRepeatSearchGuard() async throws {
        #expect(defaultToolSearchLimit == 5)

        let catalog = ToolCatalog()
        catalog.setTools([
            namedTool("list_schedules", "List scheduled tasks for this project"),
            namedTool("create_schedule", "Create a new scheduled task with cron"),
            namedTool("update_schedule", "Update an existing scheduled task"),
            namedTool("delete_schedule", "Delete a scheduled task"),
            namedTool("list_projects", "List all projects in this workspace"),
            namedTool("list_models", "List available AI models"),
            namedTool("list_team_members", "List team members"),
            namedTool("list_agent_templates", "List agent templates"),
            namedTool("bot_list_channels", "List chat channels"),
            namedTool("connection", "Manage external connections and list integrations"),
            namedTool("open_preview", "Open a live preview URL"),
            namedTool("voice_call_user", "Start a voice call"),
        ])
        let search = catalog.searchTool

        // First search loads only the 4 schedule tools, not unrelated list_* tools.
        let first = try await search.execute("s1", ["query": "list schedules"], nil, nil)
        guard case .object(let firstDetails)? = first.details,
              case .array(let firstLoaded)? = firstDetails["loaded"] else {
            throw TestFailure()
        }
        #expect(Set(firstLoaded.compactMap { if case .string(let s) = $0 { return s }; return nil }) == [
            "list_schedules", "create_schedule", "update_schedule", "delete_schedule",
        ])

        // Repeating the same query must report already-loaded matches rather than
        // sliding down into unrelated list_* tools.
        let second = try await search.execute("s2", ["query": "list schedules"], nil, nil)
        guard case .object(let secondDetails)? = second.details,
              case .array(let secondLoaded)? = secondDetails["loaded"],
              case .array(let alreadyLoaded)? = secondDetails["alreadyLoaded"] else {
            throw TestFailure()
        }
        #expect(secondLoaded.isEmpty)
        #expect(Set(alreadyLoaded.compactMap { if case .string(let s) = $0 { return s }; return nil }) == [
            "list_schedules", "create_schedule", "update_schedule", "delete_schedule",
        ])
        #expect(catalog.tools.count == 4)

        // With >5 equally relevant tools, default limit caps each load at 5, and a
        // follow-up search loads the remaining relevant tools cleanly.
        let manyCatalog = ToolCatalog()
        manyCatalog.setTools((1...7).map { namedTool("mcp__gh__issue_\($0)", "Manage GitHub issue \($0)") })
        let manySearch = manyCatalog.searchTool
        _ = try await manySearch.execute("m1", ["query": "github issue"], nil, nil)
        #expect(manyCatalog.tools.count == defaultToolSearchLimit)
        _ = try await manySearch.execute("m2", ["query": "github issue"], nil, nil)
        #expect(manyCatalog.tools.count == 7)
    }
}

@Suite("Tool catalog and transcript tool changes")
struct ToolCatalogTests {
    @Test("tool_search loads a deferred tool that the next request declares")
    func searchLoadsForNextRequest() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let log = ContextLog()
        faux.setResponses([
            .factory { context, _, _, _ in
                await log.record(context)
                return fauxAssistantMessage(
                    blocks: [fauxToolCall(
                        name: toolSearchToolName,
                        arguments: ["query": "github issues"],
                        id: "search-1"
                    )],
                    stopReason: .toolUse
                )
            },
            .factory { context, _, _, _ in
                await log.record(context)
                return fauxAssistantMessage(
                    blocks: [fauxToolCall(name: "mcp__gh__search_issues", arguments: [:], id: "call-1")],
                    stopReason: .toolUse
                )
            },
            .factory { context, _, _, _ in
                await log.record(context)
                return fauxAssistantMessage("done")
            },
        ])

        let catalog = ToolCatalog()
        let agent = Agent(initialState: AgentInitialState(
            model: faux.getModel(),
            tools: [makeCalculateTool(), makeToolSearchTool(catalog: catalog)]
        ))
        catalog.setTools([
            namedTool("mcp__gh__search_issues", "Search GitHub issues"),
            namedTool("mcp__gh__get_file", "Read a file from a repository"),
            namedTool("mcp__docs__lookup", "Look up documentation"),
        ])
        catalog.bind(to: agent)

        try await agent.prompt("find the bug report")

        let contexts = await log.contexts
        try #require(contexts.count == 3)
        let first = Set((contexts[0].tools ?? []).map(\.name))
        #expect(first == ["calculate", toolSearchToolName])
        let second = Set((contexts[1].tools ?? []).map(\.name))
        #expect(second.contains("mcp__gh__search_issues"))
        #expect(!second.contains("mcp__gh__get_file"))

        // The transcript replays to exactly the tools of every request.
        let declarations = agent.state.messages.compactMap { message -> SystemMessage? in
            if case .system(let system) = message { return system }
            return nil
        }
        #expect(declarations.count == 2)
        #expect(declarations.last?.toolsAdded?.map(\.name) == ["mcp__gh__search_issues"])
        #expect(TranscriptTools.currentTools(in: agent.state.messages).map(\.name).sorted()
            == agent.state.effectiveTools.map(\.name).sorted())
        // The catalog feeds the request; the caller's own tools are untouched.
        #expect(agent.state.tools.map(\.name) == ["calculate", toolSearchToolName])
        // The loaded tool really ran.
        #expect(agent.state.messages.contains { message in
            if case .toolResult(let result) = message { return result.toolName == "mcp__gh__search_issues" && !result.isError }
            return false
        })
        // The first declaration directly follows the first prompt, before any
        // answer, so providers anchor the top-level tool list on it.
        #expect(TranscriptTools.initialDeclarationIndex(in: agent.state.messages) == 1)
    }

    @Test("an unchanged tool set adds no declarations on later prompts")
    func noRedundantDeclarations() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses([.message(fauxAssistantMessage("one")), .message(fauxAssistantMessage("two"))])
        let agent = Agent(initialState: AgentInitialState(model: faux.getModel(), tools: [makeCalculateTool()]))
        try await agent.prompt("first")
        try await agent.prompt("second")
        let count = agent.state.messages.filter { $0.role == .system }.count
        #expect(count == 1)
    }

    @Test("removing a tool records a removal")
    func removalIsDeclared() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses([.message(fauxAssistantMessage("one")), .message(fauxAssistantMessage("two"))])
        let agent = Agent(initialState: AgentInitialState(
            model: faux.getModel(),
            tools: [makeCalculateTool(), namedTool("extra", "extra tool")]
        ))
        try await agent.prompt("first")
        agent.state.tools = [makeCalculateTool()]
        try await agent.prompt("second")
        guard case .system(let last)? = agent.state.messages.last(where: { $0.role == .system }) else {
            Issue.record("missing declaration")
            return
        }
        #expect(last.toolsRemoved == ["extra"])
        #expect(TranscriptTools.currentTools(in: agent.state.messages).map(\.name) == ["calculate"])
    }

    @Test("a restored tool keeps its transcript definition and runs once its source registers it")
    func restoredTools() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let agent = Agent(initialState: AgentInitialState(model: faux.getModel(), tools: [makeCalculateTool()]))
        let gate = Gate()
        let catalog = ToolCatalog(owns: { $0.hasPrefix("mcp__") }, prepare: { _ in await gate.wait() })
        let declared = namedTool("mcp__a__one", "one").toKWWKAITool()
        // Builtins in the transcript are not the catalog's to restore.
        catalog.restore(from: [
            .system(SystemMessage(toolsAdded: [makeCalculateTool().toKWWKAITool(), declared])),
        ])
        catalog.bind(to: agent)

        // Before the server connects the tool is already declared, unchanged.
        // The bound catalog adds its tool_search.
        #expect(agent.state.effectiveTools.map(\.name) == ["calculate", toolSearchToolName, "mcp__a__one"])
        let restored = try #require(agent.state.effectiveTools.last)
        #expect(restored.toKWWKAITool() == declared)

        // A call waits for the source, then runs the registered tool.
        let call = Task { try await restored.execute("c1", .object([:]), nil, nil) }
        catalog.setTools([namedTool("mcp__a__one", "one"), namedTool("mcp__a__other", "other")])
        await gate.open()
        let result = try await call.value
        guard case .text(let text)? = result.content.first else { throw TestFailure() }
        #expect(text.text == "mcp__a__one ran")

        // A new session starts with nothing loaded.
        catalog.restore(from: [])
        #expect(agent.state.effectiveTools.map(\.name) == ["calculate", toolSearchToolName])
    }

    @Test("a restored tool its source never provides fails when called")
    func restoredToolWithoutSource() async throws {
        let catalog = ToolCatalog(owns: { _ in true })
        catalog.restore(from: [
            .system(SystemMessage(toolsAdded: [namedTool("mcp__gone__tool", "gone").toKWWKAITool()]))
        ])
        let tool = try #require(catalog.tools.first)
        await #expect(throws: CodingToolError.self) {
            _ = try await tool.execute("c1", .object([:]), nil, nil)
        }
    }

    @Test("loading tools is not a context edit, so it never invalidates compaction")
    func loadingKeepsRevision() async {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let agent = Agent(initialState: AgentInitialState(model: faux.getModel(), tools: [makeCalculateTool()]))
        let catalog = ToolCatalog()
        catalog.bind(to: agent)
        let before = agent.state.snapshotModelContext().revision
        catalog.setTools([namedTool("mcp__a__one", "issue search")])
        _ = await catalog.search(query: "issue", limit: 5)
        let after = agent.state.snapshotModelContext()
        #expect(after.revision == before)
        #expect(after.context.tools.map(\.name) == ["calculate", toolSearchToolName, "mcp__a__one"])
    }

    @Test("compaction re-declares the tool state right after the recap")
    func compactionRedeclaresTools() async {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses([.message(fauxAssistantMessage("summary of prior work"))])
        let model = faux.getModel()
        let reply = { (text: String) in
            Message.assistant(AssistantMessage(
                content: [.text(TextContent(text: text))],
                api: model.api,
                provider: model.provider,
                model: model.id
            ))
        }
        let calculate = makeCalculateTool().toKWWKAITool()
        let loaded = namedTool("mcp__gh__search", "search").toKWWKAITool()
        let messages: [Message] = [
            .system(SystemMessage(toolsAdded: [calculate])),
            .user(UserMessage(text: "please add feature X")),
            reply("working on it"),
            .system(SystemMessage(toolsAdded: [loaded])),
            .user(UserMessage(text: "any update?")),
            reply("step one done"),
        ]
        let agent = Agent(initialState: AgentInitialState(model: model, messages: messages))

        let outcome = await AgentContextCompactor.compactAgent(agent: agent, sessionId: "tool-compact")
        guard case .compacted = outcome else {
            Issue.record("compaction failed: \(outcome)")
            return
        }
        let compacted = agent.state.messages
        guard case .user? = compacted.first, case .system(let declaration) = compacted[1] else {
            Issue.record("expected recap then declaration, got \(compacted.map(\.role))")
            return
        }
        #expect(declaration.toolsAdded?.map(\.name) == ["calculate", "mcp__gh__search"])
        #expect(compacted.filter { $0.role == .system }.count == 1)
        #expect(TranscriptTools.initialDeclarationIndex(in: compacted) == 1)
        #expect(TranscriptTools.currentTools(in: compacted) == TranscriptTools.currentTools(in: messages))
    }

    @Test("resuming from a compaction marker restores the tool state without older entries")
    func resumeFromCompaction() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-tool-resume-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SessionStore(directory: directory)
        let id = UUID().uuidString
        _ = try await store.create(id: id, cwd: "/tmp")
        let early = namedTool("mcp__early__tool", "early").toKWWKAITool()
        let late = namedTool("mcp__late__tool", "late").toKWWKAITool()
        try await store.append(id: id, cwd: "/tmp", messages: [
            .system(SystemMessage(toolsAdded: [early])),
            .user(UserMessage(text: "old history")),
        ])
        try await store.appendCompaction(
            id: id,
            cwd: "/tmp",
            replacementMessages: [
                .user(UserMessage(text: "recap")),
                .system(SystemMessage(toolsAdded: [early])),
            ],
            messagesCompacted: 2,
            reason: .compact
        )
        try await store.append(id: id, cwd: "/tmp", messages: [
            .user(UserMessage(text: "new prompt")),
            .system(SystemMessage(toolsAdded: [late])),
        ])

        let loaded = try await store.load(id: id, scope: .context)
        #expect(TranscriptTools.currentTools(in: loaded.messages).map(\.name) == ["mcp__early__tool", "mcp__late__tool"])
        #expect(loaded.messages.count == 4)
    }

    @Test("staticProxy mode keeps top-level tools identical across tool_search and call_tool")
    func staticProxyKeepsToolsStatic() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let log = ContextLog()
        faux.setResponses([
            .factory { context, _, _, _ in
                await log.record(context)
                return fauxAssistantMessage(
                    blocks: [fauxToolCall(
                        name: toolSearchToolName,
                        arguments: ["query": "list schedules"],
                        id: "search-1"
                    )],
                    stopReason: .toolUse
                )
            },
            .factory { context, _, _, _ in
                await log.record(context)
                return fauxAssistantMessage(
                    blocks: [fauxToolCall(
                        name: callDeferredToolName,
                        arguments: ["name": "list_schedules", "arguments": .object(["scope": .string("team")])],
                        id: "call-1"
                    )],
                    stopReason: .toolUse
                )
            },
            .factory { context, _, _, _ in
                await log.record(context)
                return fauxAssistantMessage("done")
            },
        ])

        let scheduleTool = AgentTool(
            name: "list_schedules",
            label: "List schedules",
            description: "List scheduled tasks for this project or team.",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "scope": .object(["type": .string("string"), "description": .string("project or team")]),
                ]),
                "required": .array([.string("scope")]),
            ]),
            execute: { _, args, _, _ in
                let scope: String = if case .object(let obj) = args, case .string(let s)? = obj["scope"] { s } else { "none" }
                return AgentToolResult(
                    content: [.text(TextContent(text: "schedules:\(scope)"))],
                    details: .object(["scope": .string(scope)]),
                    uiDisplay: ["listed \(scope) schedules"]
                )
            }
        )

        let catalog = ToolCatalog(exposureMode: .staticProxy)
        catalog.setTools([
            scheduleTool,
            namedTool("list_projects", "List all projects in this workspace"),
            namedTool("list_models", "List available AI models"),
            namedTool("list_team_members", "List team members"),
            namedTool("bot_list_channels", "List chat channels"),
        ])

        let agent = Agent(initialState: AgentInitialState(
            model: faux.getModel(),
            tools: [makeCalculateTool()]
        ))
        catalog.bind(to: agent)

        try await agent.prompt("show team schedules")

        let contexts = await log.contexts
        try #require(contexts.count == 3)
        // Top-level tools MUST remain byte-for-byte identical on every turn!
        #expect(contexts[0].tools == contexts[1].tools)
        #expect(contexts[1].tools == contexts[2].tools)
        #expect((contexts[0].tools ?? []).map(\.name) == ["calculate", toolSearchToolName, callDeferredToolName])
        // Only the initial tool declaration exists; zero mid-conversation changes.
        let declarations = agent.state.messages.filter { $0.role == .system }
        #expect(declarations.count == 1)
        // tool_search returned the schema and did not load into catalog.tools.
        #expect(catalog.tools.isEmpty)
        let searchResult = agent.state.messages.compactMap { message -> ToolResultMessage? in
            if case .toolResult(let result) = message, result.toolCallId == "search-1" { return result }
            return nil
        }.first
        let searchText = searchResult?.content.compactMap { block -> String? in
            if case .text(let t) = block { return t.text }
            return nil
        }.joined() ?? ""
        #expect(searchText.contains("### list_schedules"))
        #expect(searchText.contains(#""required":["scope"]"#))
        #expect(searchText.contains(callDeferredToolName))
        // call_tool executed the target tool and preserved its output + details.
        let callResult = agent.state.messages.compactMap { message -> ToolResultMessage? in
            if case .toolResult(let result) = message, result.toolCallId == "call-1" { return result }
            return nil
        }.first
        #expect(callResult?.isError == false)
        #expect(callResult?.details == .object(["scope": .string("team")]))
        let callText = callResult?.content.compactMap { block -> String? in
            if case .text(let t) = block { return t.text }
            return nil
        }.joined() ?? ""
        #expect(callText == "schedules:team")
    }

    @Test("call_tool validates arguments, enforces childFilter, and handles JSON-string arguments")
    func callToolValidationAndChildFilter() async throws {
        var strictTool = AgentTool(
            name: "create_schedule",
            label: "Create schedule",
            description: "Create a scheduled run",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "cron": .object(["type": .string("string")]),
                    "label": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("cron")]),
            ]),
            execute: { _, args, _, _ in
                guard case .object(let obj) = args, case .string(let cron)? = obj["cron"] else {
                    throw TestFailure()
                }
                let hasLabel = obj["label"] != nil
                return AgentToolResult(content: [.text(TextContent(text: "cron=\(cron),label=\(hasLabel)"))])
            }
        )
        strictTool.omitsBlankOptionalArguments = true

        let catalog = ToolCatalog(
            childFilter: { $0.hasPrefix("mcp__") },
            exposureMode: .staticProxy
        )
        catalog.setTools([
            strictTool,
            namedTool("mcp__gh__ping", "Ping GitHub MCP"),
        ])

        let parentCall = catalog.staticProxyCallTool
        // Missing required parameter fails schema validation.
        await #expect(throws: CodingToolError.self) {
            _ = try await parentCall.execute("c1", .object(["name": .string("create_schedule"), "arguments": .object([:])]), nil, nil)
        }
        // Blank optional argument is omitted when target tool opts in.
        let ok = try await parentCall.execute(
            "c2",
            .object([
                "name": .string("create_schedule"),
                "arguments": .object(["cron": .string("0 9 * * *"), "label": .string("   ")]),
            ]),
            nil,
            nil
        )
        guard case .text(let okText)? = ok.content.first else { throw TestFailure() }
        #expect(okText.text == "cron=0 9 * * *,label=false")

        // Stringified JSON object arguments are accepted defensively.
        let stringified = try await parentCall.execute(
            "c3",
            .object([
                "name": .string("create_schedule"),
                "arguments": .string(#"{"cron":"*/5 * * * *"}"#),
            ]),
            nil,
            nil
        )
        guard case .text(let strText)? = stringified.content.first else { throw TestFailure() }
        #expect(strText.text == "cron=*/5 * * * *,label=false")

        // Child catalog inherits exposureMode and blocks parent-only tools via call_tool.
        let child = catalog.makeChild()
        #expect(child.exposureMode == .staticProxy)
        let childCall = child.staticProxyCallTool
        await #expect(throws: CodingToolError.self) {
            _ = try await childCall.execute("c4", .object(["name": .string("create_schedule"), "arguments": .object(["cron": .string("0 9 * * *")])]), nil, nil)
        }
        let childAllowed = try await childCall.execute("c5", .object(["name": .string("mcp__gh__ping")]), nil, nil)
        guard case .text(let childText)? = childAllowed.content.first else { throw TestFailure() }
        #expect(childText.text == "mcp__gh__ping ran")
    }

    @Test("automatic exposureMode selects staticProxy for relay models and dynamic for in-place tool models")
    func automaticExposureModePerModel() async {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        let relayModel = faux.getModel() // compat == nil -> supportsInPlaceToolChanges == false
        var anthropicModel = faux.getModel()
        var anthropicCompat = ModelCompat()
        anthropicCompat.supportsMidConvoSystemMessages = true
        anthropicCompat.supportsMidConvoToolChanges = true
        anthropicModel.compat = anthropicCompat
        var responsesModel = faux.getModel()
        var responsesCompat = ModelCompat()
        responsesCompat.supportsAdditionalTools = true
        responsesModel.compat = responsesCompat

        #expect(!relayModel.supportsInPlaceToolChanges)
        #expect(anthropicModel.supportsInPlaceToolChanges)
        #expect(responsesModel.supportsInPlaceToolChanges)

        let catalog = ToolCatalog(exposureMode: .automatic)
        catalog.setTools([namedTool("list_schedules", "List schedules")])
        let agent = Agent(initialState: AgentInitialState(model: relayModel, tools: [makeCalculateTool()]))
        catalog.bind(to: agent)

        // Relay model gets tool_search + call_tool (staticProxy).
        #expect(agent.state.effectiveTools.map(\.name) == ["calculate", toolSearchToolName, callDeferredToolName])
        // Switching to direct Anthropic switches to dynamic mode seamlessly.
        agent.state.model = anthropicModel
        #expect(agent.state.effectiveTools.map(\.name) == ["calculate", toolSearchToolName])
        _ = await catalog.search(query: "schedule", limit: 5)
        #expect(agent.state.effectiveTools.map(\.name) == ["calculate", toolSearchToolName, "list_schedules"])
        // Switching back to relay model hides loaded tools behind call_tool again.
        agent.state.model = relayModel
        #expect(agent.state.effectiveTools.map(\.name) == ["calculate", toolSearchToolName, callDeferredToolName])
        // Switching to OpenAI Responses (additional_tools) uses dynamic mode.
        agent.state.model = responsesModel
        #expect(agent.state.effectiveTools.map(\.name) == ["calculate", toolSearchToolName, "list_schedules"])
    }

    @Test("call_tool reports all validation errors with parameter summary, detects direct tool names, and suggests closest deferred matches")
    func callToolValidationAndUnknownToolDiagnostics() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        let sendTool = AgentTool(
            name: "bot_send_message",
            label: "bot_send_message",
            description: "Send a message",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "channel_id": .object(["type": .string("string")]),
                    "text": .object(["type": .string("string")]),
                    "priority": .object(["type": .string("integer")]),
                ]),
                "required": .array([.string("channel_id"), .string("text")]),
            ]),
            execute: { _, _, _, _ in AgentToolResult(content: [.text(TextContent(text: "sent"))]) }
        )

        let catalog = ToolCatalog(exposureMode: .staticProxy)
        catalog.setTools([sendTool, namedTool("bot_list_channels", "List channels")])
        let agent = Agent(initialState: AgentInitialState(
            model: faux.getModel(),
            tools: [makeCalculateTool()]
        ))
        catalog.bind(to: agent)
        let callTool = catalog.staticProxyCallTool

        // 1. Multiple missing/invalid fields reported together with parameter summary.
        do {
            _ = try await callTool.execute(
                "c-invalid",
                .object([
                    "name": .string("bot_send_message"),
                    "arguments": .object(["priority": .string("urgent")]),
                ]),
                nil,
                nil
            )
            Issue.record("expected validation error")
        } catch let CodingToolError.invalidArgument(message) {
            #expect(message.contains("bot_send_message:"))
            #expect(message.contains("3 validation errors:"))
            #expect(message.contains("channel_id"))
            #expect(message.contains("text"))
            #expect(message.contains("$.priority"))
            #expect(message.contains("Parameters — required: channel_id (string), text (string)"))
        }

        // 2. Direct tool name passed to call_tool gives explicit direct-call hint.
        do {
            _ = try await callTool.execute(
                "c-direct",
                .object(["name": .string("calculate"), "arguments": .object([:])]),
                nil,
                nil
            )
            Issue.record("expected direct tool hint error")
        } catch let CodingToolError.invalidArgument(message) {
            #expect(message.contains("is a direct tool"))
            #expect(message.contains("Call 'calculate' directly"))
        }

        // 3. Misspelled deferred tool name suggests closest match.
        do {
            _ = try await callTool.execute(
                "c-typo",
                .object(["name": .string("bot_send_mesage"), "arguments": .object([:])]),
                nil,
                nil
            )
            Issue.record("expected unknown tool suggestion error")
        } catch let CodingToolError.invalidArgument(message) {
            #expect(message.contains("Did you mean deferred tool: bot_send_message"))
        }
    }
}
