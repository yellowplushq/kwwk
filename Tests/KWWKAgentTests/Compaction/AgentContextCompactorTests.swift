import Foundation
import KWWKAI
import Testing
@testable import KWWKAgent

@Suite("Agent context compactor")
struct AgentContextCompactorTests {
    @Test("renderForSummary emits structured JSONL and caps verbose tool output")
    func renderForSummaryCapsToolOutput() {
        let messages: [Message] = [
            .user(UserMessage(text: "inspect the log")),
            .assistant(AssistantMessage(
                content: [
                    .thinking(ThinkingContent(thinking: "private reasoning")),
                    .toolCall(ToolCall(id: "tool-1", name: "read_log", arguments: .object([:])))
                ],
                api: "faux",
                provider: "faux",
                model: "faux"
            )),
            .toolResult(ToolResultMessage(
                toolCallId: "tool-1",
                toolName: "read_log",
                content: [.text(TextContent(text: String(repeating: "x", count: 20)))]
            )),
        ]

        let rendered = AgentContextCompactor.renderForSummary(
            messages,
            toolOutputCharacterLimit: 8
        )

        #expect(rendered.contains(#""role":"user""#))
        #expect(rendered.contains("inspect the log"))
        #expect(rendered.contains(#""id":"tool-1""#))
        #expect(rendered.contains(#""name":"read_log""#))
        #expect(rendered.contains("middle elided"))
        #expect(rendered.contains("original UTF-8 bytes: 20"))
        #expect(!rendered.contains("private reasoning"))
        #expect(!rendered.contains(#""thinking""#))
        #expect(!rendered.contains("[content elided"))
    }

    @Test("shakeToolOutputs collapses oversized results, keeps small ones, is idempotent")
    func shakeToolOutputsTrimsHeavyResults() {
        let big = String(repeating: "x", count: 5000)
        let messages: [Message] = [
            .user(UserMessage(text: "run the thing")),
            .assistant(AssistantMessage(
                content: [.toolCall(ToolCall(id: "big", name: "bash", arguments: .object([:])))],
                api: "faux",
                provider: "faux",
                model: "faux"
            )),
            .toolResult(ToolResultMessage(
                toolCallId: "big",
                toolName: "bash",
                content: [.text(TextContent(text: big))],
                isError: false
            )),
            .toolResult(ToolResultMessage(
                toolCallId: "small",
                toolName: "read",
                content: [.text(TextContent(text: "tiny output"))]
            )),
        ]

        let beforeChars = toolResultChars(messages)
        let (trimmed, elided) = AgentContextCompactor.shakeToolOutputs(messages, keepingUnder: 1000)

        // Only the oversized result was collapsed.
        #expect(elided == 1)
        // The big result's text is now a short placeholder; metadata preserved.
        guard case .toolResult(let bigResult) = trimmed[2] else {
            Issue.record("expected tool result at index 2")
            return
        }
        #expect(bigResult.toolName == "bash")
        #expect(bigResult.toolCallId == "big")
        #expect(bigResult.content.count == 1)
        if case .text(let t) = bigResult.content.first {
            #expect(t.text.hasPrefix("[tool result elided to reclaim context"))
            #expect(t.text.contains("5000 chars"))
        } else {
            Issue.record("expected a placeholder text block")
        }
        // The small result is untouched.
        #expect(trimmed[3] == messages[3])

        // Token/char footprint drops after the trim.
        let afterChars = toolResultChars(trimmed)
        #expect(afterChars < beforeChars)

        // Idempotent: a second pass elides nothing and changes nothing.
        let (again, elidedAgain) = AgentContextCompactor.shakeToolOutputs(trimmed, keepingUnder: 1000)
        #expect(elidedAgain == 0)
        #expect(again == trimmed)
    }

    @Test("shakeToolOutputs keeps image blocks while collapsing oversized text")
    func shakeToolOutputsKeepsImages() {
        let big = String(repeating: "y", count: 4000)
        let messages: [Message] = [
            .toolResult(ToolResultMessage(
                toolCallId: "shot",
                toolName: "screenshot",
                content: [
                    .text(TextContent(text: big)),
                    .image(ImageContent(data: "AAAA", mimeType: "image/png")),
                ]
            )),
        ]

        let (trimmed, elided) = AgentContextCompactor.shakeToolOutputs(messages, keepingUnder: 1000)
        #expect(elided == 1)
        guard case .toolResult(let result) = trimmed[0] else {
            Issue.record("expected tool result")
            return
        }
        // One placeholder text block + the preserved image.
        #expect(result.content.count == 2)
        var hasImage = false
        for block in result.content {
            if case .image(let image) = block {
                hasImage = true
                #expect(image.data == "AAAA")
            }
        }
        #expect(hasImage)
    }

    @Test("removingImages strips user and tool-result images with non-empty placeholders")
    func removingImagesStripsSupportedMessageBlocks() {
        let userTimestamp: Int64 = 101
        let toolTimestamp: Int64 = 202
        let messages: [Message] = [
            .user(UserMessage(
                content: [
                    .image(ImageContent(data: "user-a", mimeType: "image/png")),
                    .text(TextContent(text: "keep me")),
                    .image(ImageContent(data: "user-b", mimeType: "image/jpeg")),
                ],
                timestamp: userTimestamp
            )),
            .user(UserMessage(
                content: [.image(ImageContent(data: "user-only", mimeType: "image/webp"))]
            )),
            .toolResult(ToolResultMessage(
                toolCallId: "shot",
                toolName: "read",
                content: [.image(ImageContent(data: "tool", mimeType: "image/png"))],
                details: .object(["path": .string("screenshot.png")]),
                timestamp: toolTimestamp
            )),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "unchanged"))],
                api: "faux",
                provider: "faux",
                model: "faux"
            )),
        ]

        let rewrite = AgentContextCompactor.removingImages(from: messages)

        #expect(rewrite.removedCount == 4)
        guard case .user(let user) = rewrite.messages[0] else {
            Issue.record("expected user message")
            return
        }
        #expect(user.content == [.text(TextContent(text: "keep me"))])
        #expect(user.timestamp == userTimestamp)

        guard case .user(let imageOnlyUser) = rewrite.messages[1] else {
            Issue.record("expected image-only user message")
            return
        }
        #expect(imageOnlyUser.content == [.text(TextContent(text: "[image removed]"))])

        guard case .toolResult(let tool) = rewrite.messages[2] else {
            Issue.record("expected tool result")
            return
        }
        #expect(tool.content == [.text(TextContent(text: "[image removed]"))])
        #expect(tool.details == .object(["path": .string("screenshot.png")]))
        #expect(tool.timestamp == toolTimestamp)
        #expect(rewrite.messages[3] == messages[3])

        let repeated = AgentContextCompactor.removingImages(from: rewrite.messages)
        #expect(repeated.removedCount == 0)
        #expect(repeated.messages == rewrite.messages)
    }

    private func toolResultChars(_ messages: [Message]) -> Int {
        messages.reduce(0) { total, message in
            guard case .toolResult(let result) = message else { return total }
            return total + result.content.reduce(0) { sub, block in
                if case .text(let t) = block { return sub + t.text.count }
                return sub
            }
        }
    }

    @Test("compactAgent summarizes and replaces the transcript")
    func compactAgentReplacesTranscript() async {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses([.message(fauxAssistantMessage("summary of prior work"))])

        let originalMessages = conversation(model: faux.getModel())
        let agent = Agent(initialState: AgentInitialState(
            model: faux.getModel(),
            messages: originalMessages
        ))

        let outcome = await AgentContextCompactor.compactAgent(
            agent: agent,
            sessionId: "compact-test"
        )

        #expect(outcome == .compacted(messagesCompacted: 2, hasRunningTasksLedger: false))
        #expect(agent.state.messages.count == 3)
        #expect(text(from: agent.state.messages.first).contains("<previous-session-summary>"))
        #expect(text(from: agent.state.messages.first).contains("summary of prior work"))
        #expect(agent.state.messages.suffix(2) == originalMessages.suffix(2))
    }

    @Test("inline compaction only fires above the threshold")
    func inlineCompactionUsesThreshold() async {
        let faux = await registerFauxProvider(RegisterFauxProviderOptions(models: [
            FauxModelDefinition(id: "small-window", contextWindow: 2_000)
        ]))
        defer { faux.unregister() }
        faux.setResponses([.message(fauxAssistantMessage("inline summary"))])

        let model = faux.getModel()
        var messages = conversation(model: model)
        let highUsage = AssistantMessage(
            content: [.text(TextContent(text: "large turn"))],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: Usage(input: 1_600, output: 1)
        )
        messages.append(.assistant(highUsage))

        let agent = Agent(initialState: AgentInitialState(
            model: model,
            messages: messages
        ))
        let context = AgentContext(systemPrompt: "", messages: messages, tools: [])

        let replaced = await AgentContextCompactor.compactInlineIfNeeded(
            agent: agent,
            context: context,
            threshold: 0.75,
            sessionId: "inline-test"
        )

        let replacedMessages = replaced?.messages ?? []
        #expect(replacedMessages.count == 4)
        #expect(text(from: replacedMessages.first).contains("inline summary"))
        #expect(replacedMessages.suffix(3) == messages.suffix(3))
    }

    @Test("inline compaction threshold includes system prompt tokens")
    func inlineCompactionMeasuresFullContext() async throws {
        let faux = await registerFauxProvider(RegisterFauxProviderOptions(models: [
            FauxModelDefinition(id: "system-heavy-window", contextWindow: 2_000)
        ]))
        defer { faux.unregister() }
        faux.setResponses([.message(fauxAssistantMessage("system-aware summary"))])

        let model = faux.getModel()
        let messages = conversation(model: model)
        let systemPrompt = String(repeating: "large system contract ", count: 400)
        let agent = Agent(initialState: AgentInitialState(
            systemPrompt: systemPrompt,
            model: model,
            messages: messages
        ))
        let context = AgentContext(
            systemPrompt: systemPrompt,
            messages: messages,
            tools: []
        )

        #expect(!AgentContextCompactor.shouldCompact(
            messages: messages,
            model: model,
            threshold: 0.75
        ))
        #expect(AgentContextCompactor.shouldCompact(
            context: context,
            model: model,
            threshold: 0.75
        ))

        let replacement = await AgentContextCompactor.compactInlineIfNeeded(
            agent: agent,
            context: context,
            threshold: 0.75,
            sessionId: "system-aware-inline"
        )

        let compacted = try #require(replacement)
        #expect(text(from: compacted.messages.first).contains("system-aware summary"))
    }

    @Test("compactAgent uses the agent stream function and context hooks")
    func compactAgentUsesAgentStreamAndHooks() async {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        let model = faux.getModel()
        let capture = SummaryStreamCapture()
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: model,
                messages: conversation(model: model)
            ),
            streamFn: { model, context, options in
                await capture.record(context: context, options: options)
                let (stream, continuation) = AssistantMessageStream.makeStream()
                continuation.end(AssistantMessage(
                    content: [.text(TextContent(text: "custom stream summary"))],
                    api: model.api,
                    provider: model.provider,
                    model: model.id
                ))
                return stream
            },
            convertToLlm: { messages in
                messages + [.user(UserMessage(text: "converted marker"))]
            },
            transformContext: { messages, _ in
                rewriteText(in: messages, replacing: "feature X", with: "feature REDACTED")
            }
        ))

        let outcome = await AgentContextCompactor.compactAgent(
            agent: agent,
            sessionId: "hook-session"
        )

        #expect(outcome == .compacted(messagesCompacted: 2, hasRunningTasksLedger: false))
        #expect(text(from: agent.state.messages.first).contains("custom stream summary"))
        let snapshot = await capture.snapshot()
        #expect(snapshot.sessionId?.hasPrefix("hook-session::kwwk-compaction-summary::") == true)
        #expect(snapshot.sessionId != "hook-session")
        #expect(snapshot.temperature == nil)
        #expect(snapshot.maxTokens == nil)
        #expect(snapshot.reasoning == nil)
        #expect(snapshot.disablesTools)
        #expect(snapshot.disablesParallelTools)
        #expect(snapshot.prompt.contains("feature REDACTED"))
        #expect(snapshot.prompt.contains("converted marker"))
        #expect(!snapshot.prompt.contains("feature X"))
    }

    @Test("compaction hands every billed summary request's usage to the agent")
    func compactionReportsSummaryUsage() async {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }

        let model = faux.getModel()
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: model,
                messages: conversation(model: model)
            ),
            streamFn: { model, _, _ in
                let (stream, continuation) = AssistantMessageStream.makeStream()
                continuation.end(AssistantMessage(
                    content: [.text(TextContent(text: "usage summary"))],
                    api: model.api,
                    provider: model.provider,
                    model: model.id,
                    usage: Usage(input: 900, output: 60, totalTokens: 960, cost: Cost(total: 0.25))
                ))
                return stream
            }
        ))

        #expect(agent.takeCompactionUsage() == nil)
        let first = await AgentContextCompactor.compactAgent(agent: agent, sessionId: "usage-1")
        #expect(first == .compacted(messagesCompacted: 2, hasRunningTasksLedger: false))
        agent.state.messages = conversation(model: model)
        let second = await AgentContextCompactor.compactAgent(agent: agent, sessionId: "usage-2")
        #expect(second == first)

        let usage = agent.takeCompactionUsage()
        #expect(usage?.input == 1_800)
        #expect(usage?.output == 120)
        #expect(usage?.totalTokens == 1_920)
        #expect(usage?.cost.total == 0.5)
        #expect(agent.takeCompactionUsage() == nil)
    }

    @Test("summary requests mirror the agent's effective reasoning level")
    func summaryRequestInheritsAgentReasoning() async {
        let faux = await registerFauxProvider(RegisterFauxProviderOptions(models: [
            FauxModelDefinition(id: "reasoning-model", reasoning: true)
        ]))
        defer { faux.unregister() }

        let model = faux.getModel()
        let capture = SummaryStreamCapture()
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: model,
                thinkingLevel: .high,
                messages: conversation(model: model)
            ),
            streamFn: { model, context, options in
                await capture.record(context: context, options: options)
                let (stream, continuation) = AssistantMessageStream.makeStream()
                continuation.end(AssistantMessage(
                    content: [.text(TextContent(text: "reasoned summary"))],
                    api: model.api,
                    provider: model.provider,
                    model: model.id
                ))
                return stream
            }
        ))

        let outcome = await AgentContextCompactor.compactAgent(
            agent: agent,
            sessionId: "reasoning-session"
        )

        #expect(outcome == .compacted(messagesCompacted: 2, hasRunningTasksLedger: false))
        // Reasoning-mandatory endpoints (e.g. xAI Grok behind OpenRouter)
        // reject requests whose absent level encodes to "reasoning disabled",
        // so the summary must carry the live turn's effective level.
        let snapshot = await capture.snapshot()
        #expect(snapshot.reasoning == .high)
    }

    @Test("a dedicated compaction model handles summary auth and streaming without changing the main model")
    func dedicatedCompactionModelRoutesOnlySummaryRequest() async {
        let mainModel = Model(
            id: "main-model",
            api: "main-api",
            provider: "main-provider",
            contextWindow: 8_000,
            maxTokens: 1_000
        )
        let summaryModel = Model(
            id: "summary-model",
            api: "summary-api",
            provider: "summary-provider",
            contextWindow: 2_000,
            maxTokens: 192
        )
        let capture = CompactionModelRoutingCapture()
        let original = conversation(model: mainModel)
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: mainModel, messages: original),
            streamFn: { model, _, options in
                await capture.recordStream(model: model, maxTokens: options?.maxTokens)
                let pair = AssistantMessageStream.makeStream()
                pair.continuation.end(AssistantMessage(
                    content: [.text(TextContent(text: "summary from dedicated model"))],
                    api: model.api,
                    provider: model.provider,
                    model: model.id
                ))
                return pair.stream
            },
            compaction: AgentCompactionOptions(summaryModel: summaryModel),
            authResolver: { model, sessionId in
                await capture.recordAuth(model: model, sessionId: sessionId)
                return ResolvedProviderAuth(token: "summary-token", scheme: .bearer)
            }
        ))

        let outcome = await AgentContextCompactor.compactAgent(
            agent: agent,
            sessionId: "dedicated-model-session"
        )
        let snapshot = await capture.snapshot()

        #expect(outcome == .compacted(messagesCompacted: 2, hasRunningTasksLedger: false))
        #expect(snapshot.streamModelIds == [summaryModel.id])
        #expect(snapshot.authModelIds == [summaryModel.id])
        #expect(snapshot.authSessionIds == ["dedicated-model-session"])
        #expect(snapshot.maxTokens.count == 1)
        #expect(snapshot.maxTokens[0] == nil)
        #expect(agent.state.model.id == mainModel.id)
        #expect(agent.state.model.provider == mainModel.provider)
        #expect(agent.compaction?.summaryModel?.id == summaryModel.id)
        #expect(text(from: agent.state.messages.first).contains("summary from dedicated model"))
    }

    @Test("nil compaction model follows a runtime main-model switch")
    func nilCompactionModelFollowsCurrentModel() async {
        let initialModel = Model(
            id: "initial-main",
            api: "initial-api",
            provider: "initial-provider",
            contextWindow: 8_000,
            maxTokens: 1_000
        )
        let switchedModel = Model(
            id: "switched-main",
            api: "switched-api",
            provider: "switched-provider",
            contextWindow: 8_000,
            maxTokens: 300
        )
        let capture = CompactionModelRoutingCapture()
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: initialModel,
                messages: conversation(model: initialModel)
            ),
            streamFn: { model, _, options in
                await capture.recordStream(model: model, maxTokens: options?.maxTokens)
                let pair = AssistantMessageStream.makeStream()
                pair.continuation.end(AssistantMessage(
                    content: [.text(TextContent(text: "summary after switch"))],
                    api: model.api,
                    provider: model.provider,
                    model: model.id
                ))
                return pair.stream
            }
        ))
        agent.state.model = switchedModel

        let outcome = await AgentContextCompactor.compactAgent(
            agent: agent,
            sessionId: "follow-current-model"
        )
        let snapshot = await capture.snapshot()

        #expect(outcome == .compacted(messagesCompacted: 2, hasRunningTasksLedger: false))
        #expect(agent.compaction?.summaryModel == nil)
        #expect(snapshot.streamModelIds == [switchedModel.id])
        #expect(snapshot.maxTokens.count == 1)
        #expect(snapshot.maxTokens[0] == nil)
        #expect(agent.state.model.id == switchedModel.id)
    }

    @Test("Codex compaction preserves the max-output-token wire omission sentinel")
    func codexCompactionOmitsMaxTokensOption() async {
        let mainModel = Model(
            id: "main-model",
            api: "main-api",
            provider: "main-provider",
            contextWindow: 8_000,
            maxTokens: 1_000
        )
        let codexModel = Model(
            id: "gpt-codex",
            api: "chatgpt-codex",
            provider: "chatgpt-codex",
            contextWindow: 272_000,
            maxTokens: 0
        )
        let capture = CompactionModelRoutingCapture()
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: mainModel,
                messages: conversation(model: mainModel)
            ),
            streamFn: { model, _, options in
                await capture.recordStream(model: model, maxTokens: options?.maxTokens)
                let pair = AssistantMessageStream.makeStream()
                pair.continuation.end(AssistantMessage(
                    content: [.text(TextContent(text: "Codex summary"))],
                    api: model.api,
                    provider: model.provider,
                    model: model.id
                ))
                return pair.stream
            },
            compaction: AgentCompactionOptions(summaryModel: codexModel)
        ))

        let outcome = await AgentContextCompactor.compactAgent(
            agent: agent,
            sessionId: "codex-summary",
            config: AgentContextCompactionConfig(summaryMaxTokens: 4_096)
        )
        let snapshot = await capture.snapshot()

        #expect(outcome == .compacted(messagesCompacted: 2, hasRunningTasksLedger: false))
        #expect(snapshot.streamModelIds == [codexModel.id])
        #expect(snapshot.maxTokens.count == 1)
        #expect(snapshot.maxTokens[0] == nil)
        #expect(CompactionSummaryGenerator.outputTokenReserve(
            model: codexModel,
            config: AgentContextCompactionConfig(summaryMaxTokens: 4_096)
        ) == codexModel.contextWindow / 4)
    }

    @Test("incremental compaction updates the prior summary instead of resummarizing it as chat")
    func compactAgentUsesIncrementalSummaryPrompt() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let capture = SummaryStreamCapture()
        let model = faux.getModel()
        let recap = Message.user(UserMessage(
            text: """
            <previous-session-summary>
            <kwwk-compaction version="2">
            <history>prior durable &amp; state</history>
            <current-turn-prefix>prior active &lt;prefix&gt;</current-turn-prefix>
            <file-operations>
            <read path="/tmp/carried.swift" />
            </file-operations>
            </kwwk-compaction>
            </previous-session-summary>
            """,
            source: .compaction
        ))
        let messages: [Message] = [
            recap,
            .user(UserMessage(text: "older update")),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "older result"))],
                api: model.api,
                provider: model.provider,
                model: model.id
            )),
            .user(UserMessage(text: "latest exact request")),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "latest exact response"))],
                api: model.api,
                provider: model.provider,
                model: model.id
            )),
        ]
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: model, messages: messages),
            streamFn: { model, context, options in
                await capture.record(context: context, options: options)
                let (stream, continuation) = AssistantMessageStream.makeStream()
                continuation.end(fauxAssistantMessage("updated summary"))
                return stream
            }
        ))

        let outcome = await AgentContextCompactor.compactAgent(agent: agent, sessionId: "incremental")
        let snapshot = await capture.snapshot()

        #expect(outcome == .compacted(messagesCompacted: 3, hasRunningTasksLedger: false))
        #expect(snapshot.prompt.contains("prior_summary_json_string"))
        #expect(snapshot.prompt.contains("prior durable & state"))
        #expect(snapshot.prompt.contains("## Previously Compacted Active-Turn Prefix"))
        #expect(snapshot.prompt.contains("prior active <prefix>"))
        #expect(snapshot.prompt.contains("older update"))
        // The task comes after the records, and the request ends on it: a
        // model that finds nothing after an agent transcript carries on as
        // that agent instead of summarizing.
        let recordsEnd = try #require(snapshot.prompt.range(of: "</conversation_records_jsonl>"))
        let records = try #require(snapshot.prompt.range(of: "<conversation_records_jsonl>"))
        let update = try #require(snapshot.prompt.range(of: "older update"))
        let task = try #require(snapshot.prompt.range(of: "prior_summary_json_string"))
        #expect(records.upperBound <= update.lowerBound)
        #expect(update.upperBound <= recordsEnd.lowerBound)
        #expect(recordsEnd.upperBound <= task.lowerBound)
        #expect(snapshot.prompt.hasSuffix("## Goal through ## Additional Notes."))
        #expect(!snapshot.prompt.contains("latest exact request"))
        #expect(!snapshot.prompt.contains("<kwwk-compaction"))
        #expect(!snapshot.prompt.contains("<file-operations>"))
        let replacementRecap = text(from: agent.state.messages.first)
        #expect(replacementRecap.contains(#"<read path="/tmp/carried.swift" />"#))
        #expect(agent.state.messages.suffix(2) == messages.suffix(2))
    }

    @Test("repeated active-turn compaction keeps one canonical recap envelope")
    func repeatedActiveTurnCompactionStaysCanonical() async throws {
        let model = Model(
            id: "canonical-recap",
            api: "faux",
            provider: "faux",
            contextWindow: 8_000,
            maxTokens: 1_000
        )
        let capture = CanonicalRecapCapture(responses: [
            "updated prefix one & <state>",
            "updated prefix two & <state>",
        ])
        let initialRecap = Message.user(UserMessage(
            text: """
            <previous-session-summary>
            <kwwk-compaction version="2">
            <history>prior &amp; durable &lt;state&gt;</history>
            <current-turn-prefix>initial &amp; prefix</current-turn-prefix>
            <file-operations>
            <modified path="/tmp/a&amp;b.swift" />
            </file-operations>
            </kwwk-compaction>
            </previous-session-summary>
            """,
            source: .compaction
        ))
        let config = AgentContextCompactionConfig(minMessages: 1, keepRecentTokens: 20)

        func toolGroup(_ id: String) -> [Message] {
            let call = ToolCall(id: id, name: "bash", arguments: ["command": "work"])
            return [
                .assistant(AssistantMessage(
                    content: [.toolCall(call)],
                    api: model.api,
                    provider: model.provider,
                    model: model.id,
                    stopReason: .toolUse
                )),
                .toolResult(ToolResultMessage(
                    toolCallId: call.id,
                    toolName: call.name,
                    content: [.text(TextContent(
                        text: "RESULT-\(id)-" + String(repeating: "x", count: 5_000)
                    ))]
                )),
            ]
        }

        func compact(_ messages: [Message]) async throws -> AgentContextCompactionResult {
            let result = await AgentContextCompactor.compactContext(
                context: AgentContext(systemPrompt: "", messages: messages, tools: []),
                model: model,
                sessionId: "canonical-recap",
                config: config,
                streamFn: { model, context, _ in
                    let summary = await capture.recordAndNextResponse(context: context)
                    let pair = AssistantMessageStream.makeStream()
                    pair.continuation.end(AssistantMessage(
                        content: [.text(TextContent(text: summary))],
                        api: model.api,
                        provider: model.provider,
                        model: model.id
                    ))
                    return pair.stream
                }
            )
            return try result.get()
        }

        let first = try await compact([initialRecap] + toolGroup("first"))
        let firstRecap = text(from: first.messages.first)
        let second = try await compact(first.messages + toolGroup("second"))
        let secondRecap = text(from: second.messages.first)
        let prompts = await capture.promptsSnapshot()

        #expect(prompts.count == 2)
        #expect(prompts[0].contains("prior_prefix_summary_json_string"))
        #expect(prompts[0].contains("initial & prefix"))
        #expect(prompts[1].contains("updated prefix one & <state>"))
        #expect(prompts.allSatisfy { !$0.contains("<kwwk-compaction") })
        #expect(prompts.allSatisfy { !$0.contains("<file-operations>") })

        #expect(secondRecap.components(separatedBy: "<kwwk-compaction").count - 1 == 1)
        #expect(secondRecap.components(separatedBy: "<file-operations>").count - 1 == 1)
        #expect(!secondRecap.contains("&lt;kwwk-compaction"))
        #expect(!secondRecap.contains("&amp;amp;"))
        #expect(secondRecap.contains("prior &amp; durable &lt;state&gt;"))
        #expect(secondRecap.contains("updated prefix two &amp; &lt;state&gt;"))
        #expect(secondRecap.contains(#"<modified path="/tmp/a&amp;b.swift" />"#))
        #expect(secondRecap.utf8.count <= firstRecap.utf8.count + 32)
    }

    @Test("hidden goal continuations are redacted before summary serialization")
    func compactionRedactsHiddenGoalContinuation() async {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let model = faux.getModel()
        let capture = SummaryStreamCapture()
        let secretObjective = "PRIVATE-GOAL-OBJECTIVE"
        let messages: [Message] = [
            .user(UserMessage(text: """
            \(goalContinuationMarker)
            <objective>\(secretObjective)</objective>
            """)),
            .assistant(fauxAssistantMessage("worked on the goal")),
            .user(UserMessage(text: "latest request")),
            .assistant(fauxAssistantMessage("latest response")),
        ]
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: model, messages: messages),
            streamFn: { _, context, options in
                await capture.record(context: context, options: options)
                let pair = AssistantMessageStream.makeStream()
                pair.continuation.end(fauxAssistantMessage("safe summary"))
                return pair.stream
            }
        ))

        let outcome = await AgentContextCompactor.compactAgent(
            agent: agent,
            sessionId: "goal-redaction"
        )
        let snapshot = await capture.snapshot()

        #expect(outcome == .compacted(messagesCompacted: 2, hasRunningTasksLedger: false))
        #expect(!snapshot.prompt.contains(secretObjective))
        #expect(snapshot.prompt.contains("redacted goal continuation"))
    }

    @Test("a length-truncated summary never replaces the transcript")
    func truncatedSummaryDoesNotCommit() async {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let model = faux.getModel()
        let original = conversation(model: model)
        faux.setResponses([.message(AssistantMessage(
            content: [.text(TextContent(text: "partial summary"))],
            api: model.api,
            provider: model.provider,
            model: model.id,
            stopReason: .length
        ))])
        let agent = Agent(initialState: AgentInitialState(model: model, messages: original))

        let outcome = await AgentContextCompactor.compactAgent(agent: agent, sessionId: "truncated")

        #expect(outcome == .failed("summary exceeded its output budget"))
        #expect(agent.state.messages == original)
    }

    @Test("recovery targets include the system prompt and tool-independent overhead")
    func recoveryTargetUsesFullContext() async {
        let model = Model(
            id: "full-context-budget",
            api: "faux",
            provider: "faux",
            contextWindow: 8_000,
            maxTokens: 1_000
        )
        let messages = conversation(model: model)
        let context = AgentContext(
            systemPrompt: String(repeating: "system-overhead ", count: 300),
            messages: messages,
            tools: []
        )

        let result = await AgentContextCompactor.compactContext(
            context: context,
            model: model,
            sessionId: "full-context-budget",
            config: AgentContextCompactionConfig(minMessages: 1),
            targetTokens: 400,
            streamFn: { model, _, _ in
                let pair = AssistantMessageStream.makeStream()
                pair.continuation.end(AssistantMessage(
                    content: [.text(TextContent(text: "## Goal\nsmall recap"))],
                    api: model.api,
                    provider: model.provider,
                    model: model.id
                ))
                return pair.stream
            }
        )

        guard case .failure(.failed(let reason)) = result else {
            Issue.record("expected fixed context overhead to make the target unreachable")
            return
        }
        #expect(reason.contains("recovery target of 400 tokens is too small"))
        #expect(context.messages == messages)
    }

    @Test("successful file operations are carried outside the model summary")
    func compactionCarriesDeterministicFileFacts() async {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let model = faux.getModel()
        faux.setResponses([.message(fauxAssistantMessage("model summary"))])
        let write = ToolCall(
            id: "write-1",
            name: "write",
            arguments: .object(["path": .string("/tmp/a&b.swift"), "content": .string("x")])
        )
        let messages: [Message] = [
            .user(UserMessage(text: "make the change")),
            .assistant(AssistantMessage(
                content: [.toolCall(write)],
                api: model.api,
                provider: model.provider,
                model: model.id,
                stopReason: .toolUse
            )),
            .toolResult(ToolResultMessage(
                toolCallId: write.id,
                toolName: write.name,
                content: [.text(TextContent(text: "written"))]
            )),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "change complete"))],
                api: model.api,
                provider: model.provider,
                model: model.id
            )),
            .user(UserMessage(text: "what next?")),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "run tests"))],
                api: model.api,
                provider: model.provider,
                model: model.id
            )),
        ]
        let agent = Agent(initialState: AgentInitialState(model: model, messages: messages))

        let outcome = await AgentContextCompactor.compactAgent(agent: agent, sessionId: "facts")
        let recap = text(from: agent.state.messages.first)

        #expect(outcome == .compacted(messagesCompacted: 4, hasRunningTasksLedger: false))
        #expect(recap.contains("<file-operations>"))
        #expect(recap.contains(#"<modified path="/tmp/a&amp;b.swift" />"#))
        #expect(agent.state.messages.suffix(2) == messages.suffix(2))
    }

    @Test("an oversized current turn gets a separate prefix summary and raw suffix")
    func oversizedTurnGetsSplitSummary() async {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let model = faux.getModel()
        faux.setResponses([
            .message(fauxAssistantMessage("long-term history summary")),
            .message(fauxAssistantMessage("current turn prefix summary")),
        ])
        let call = ToolCall(
            id: "read-1",
            name: "read",
            arguments: .object(["path": .string("/tmp/large.log")])
        )
        let messages: [Message] = [
            .user(UserMessage(text: "old request")),
            .assistant(fauxAssistantMessage("old result")),
            .user(UserMessage(text: "inspect the large log")),
            .assistant(AssistantMessage(
                content: [.toolCall(call)],
                api: model.api,
                provider: model.provider,
                model: model.id,
                stopReason: .toolUse
            )),
            .toolResult(ToolResultMessage(
                toolCallId: call.id,
                toolName: call.name,
                content: [.text(TextContent(text: String(repeating: "x", count: 500)))]
            )),
            .assistant(fauxAssistantMessage("suffix remains exact")),
        ]
        let agent = Agent(initialState: AgentInitialState(model: model, messages: messages))

        let outcome = await AgentContextCompactor.compactAgent(
            agent: agent,
            sessionId: "split",
            config: AgentContextCompactionConfig(minMessages: 1, keepRecentTokens: 20)
        )
        let recap = text(from: agent.state.messages.first)

        #expect(outcome == .compacted(messagesCompacted: 5, hasRunningTasksLedger: false))
        #expect(recap.contains("long-term history summary"))
        #expect(recap.contains("<current-turn-prefix>"))
        #expect(recap.contains("current turn prefix summary"))
        #expect(agent.state.messages.count == 2)
        #expect(agent.state.messages.last == messages.last)
    }

    @Test("a concurrent context mutation prevents a stale summary commit")
    func concurrentMutationRejectsStaleCommit() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let model = faux.getModel()
        let gate = SummaryGate()
        let original = conversation(model: model)
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: model, messages: original),
            streamFn: { _, _, _ in
                await gate.enterAndWait()
                let (stream, continuation) = AssistantMessageStream.makeStream()
                continuation.end(fauxAssistantMessage("stale summary"))
                return stream
            }
        ))

        let task = Task {
            await AgentContextCompactor.compactAgent(agent: agent, sessionId: "cas")
        }
        try await gate.waitUntilEntered()
        let concurrent = Message.user(UserMessage(text: "arrived during compaction"))
        agent.state.messages.append(concurrent)
        await gate.release()
        let outcome = await task.value

        #expect(outcome == .failed("context changed while compaction was running"))
        #expect(agent.state.messages == original + [concurrent])
    }

    @Test("a concurrent system-prompt change prevents a stale summary commit")
    func concurrentPromptChangeRejectsStaleCommit() async throws {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let model = faux.getModel()
        let gate = SummaryGate()
        let original = conversation(model: model)
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                systemPrompt: "old system prompt",
                model: model,
                messages: original
            ),
            streamFn: { _, _, _ in
                await gate.enterAndWait()
                let pair = AssistantMessageStream.makeStream()
                pair.continuation.end(fauxAssistantMessage("stale summary"))
                return pair.stream
            }
        ))

        let task = Task {
            await AgentContextCompactor.compactAgent(agent: agent, sessionId: "system-cas")
        }
        try await gate.waitUntilEntered()
        agent.state.systemPrompt = "new system prompt"
        await gate.release()
        let outcome = await task.value

        #expect(outcome == .failed("context changed while compaction was running"))
        #expect(agent.state.systemPrompt == "new system prompt")
        #expect(agent.state.messages == original)
    }

    @Test("agent defaults to auto compaction before the next provider request")
    func agentDefaultsToAutoCompaction() async throws {
        let faux = await registerFauxProvider(RegisterFauxProviderOptions(models: [
            FauxModelDefinition(id: "auto-window", contextWindow: 2_000)
        ]))
        defer { faux.unregister() }

        let model = faux.getModel()
        let highUsage = AssistantMessage(
            content: [.text(TextContent(text: "final answer"))],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: Usage(input: 1_600, output: 1)
        )
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: model,
                messages: conversation(model: model)
            ),
            streamFn: { model, context, _ in
                let message = context.systemPrompt?.contains("durable working-state summary") == true
                    ? fauxAssistantMessage("built-in summary")
                    : highUsage
                let pair = AssistantMessageStream.makeStream()
                pair.continuation.end(message)
                return pair.stream
            }
        ))
        #expect(agent.compaction?.threshold == 0.75)
        let events = CompactEventLog()
        let unsubscribe = agent.subscribe { event, _ in
            await events.record(event)
        }
        defer { unsubscribe() }

        try await agent.prompt("establish high provider usage")
        try await agent.prompt("please do the task")

        let snapshot = await events.snapshot()
        #expect(snapshot.starts == 1)
        #expect(snapshot.compacted == 1)
        #expect(text(from: snapshot.agentEndMessages.first).contains("built-in summary"))
        #expect(agent.state.messages.count == 3)
        #expect(text(from: agent.state.messages.first).contains("built-in summary"))
    }

    @Test("compactAgent refuses tiny transcripts")
    func compactAgentRefusesTinyTranscript() async {
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        let agent = Agent(initialState: AgentInitialState(
            model: faux.getModel(),
            messages: [.user(UserMessage(text: "hi"))]
        ))

        let outcome = await AgentContextCompactor.compactAgent(
            agent: agent,
            sessionId: "tiny"
        )

        #expect(outcome == .refusedTooFewMessages(count: 1))
        #expect(agent.state.messages.count == 1)
    }

    private func conversation(model: Model) -> [Message] {
        [
            .user(UserMessage(text: "please add feature X")),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "working on it"))],
                api: model.api,
                provider: model.provider,
                model: model.id
            )),
            .user(UserMessage(text: "any update?")),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "step one done"))],
                api: model.api,
                provider: model.provider,
                model: model.id
            )),
        ]
    }

    @Test("dedicated summaryModel honors summaryReasoning .off and summaryMaxTokens and falls back to conversation model on failure")
    func dedicatedSummaryModelReasoningMaxTokensAndFallback() async {
        let mainModel = Model(
            id: "main-reasoning",
            api: "main-api",
            provider: "main-provider",
            reasoning: true,
            contextWindow: 32_000,
            maxTokens: 16_384
        )
        let summaryModel = Model(
            id: "deepseek-v4.1-flash",
            api: "openai-completions",
            provider: "openrouter",
            reasoning: true,
            contextWindow: 128_000,
            maxTokens: 65_536
        )

        actor CallRecorder {
            struct Call: Sendable {
                let modelId: String
                let reasoning: ReasoningLevel?
                let maxTokens: Int?
                let systemPrompt: String
            }
            var calls: [Call] = []
            func record(_ call: Call) { calls.append(call) }
            func all() -> [Call] { calls }
        }

        // 1. Happy path: summaryReasoning == .off suppresses reasoning and summaryMaxTokens == 8_192 caps wire maxTokens.
        let happyRecorder = CallRecorder()
        let happyAgent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: mainModel,
                thinkingLevel: .high,
                messages: conversation(model: mainModel)
            ),
            streamFn: { model, context, options in
                await happyRecorder.record(.init(
                    modelId: model.id,
                    reasoning: options?.reasoning,
                    maxTokens: options?.maxTokens,
                    systemPrompt: context.systemPrompt ?? ""
                ))
                let pair = AssistantMessageStream.makeStream()
                pair.continuation.end(AssistantMessage(
                    content: [.text(TextContent(text: "## Goal\nDone"))],
                    api: model.api,
                    provider: model.provider,
                    model: model.id
                ))
                return pair.stream
            },
            compaction: AgentCompactionOptions(
                summaryModel: summaryModel,
                summaryReasoning: .off,
                summaryMaxTokens: 8_192
            )
        ))

        let happyOutcome = await AgentContextCompactor.compactAgent(
            agent: happyAgent,
            sessionId: "summary-options-happy"
        )
        #expect(happyOutcome == .compacted(messagesCompacted: 2, hasRunningTasksLedger: false))
        let happyCalls = await happyRecorder.all()
        #expect(happyCalls.count == 1)
        #expect(happyCalls[0].modelId == summaryModel.id)
        #expect(happyCalls[0].reasoning == nil)
        #expect(happyCalls[0].maxTokens == 8_192)

        // 2. Fallback path: when the dedicated summaryModel fails, compaction automatically
        //    falls back to the live conversation model with the live model's own reasoning
        //    (.high) and config (without inheriting the dedicated summaryMaxTokens cap).
        let fallbackRecorder = CallRecorder()
        let fallbackAgent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                model: mainModel,
                thinkingLevel: .high,
                messages: conversation(model: mainModel)
            ),
            streamFn: { model, context, options in
                await fallbackRecorder.record(.init(
                    modelId: model.id,
                    reasoning: options?.reasoning,
                    maxTokens: options?.maxTokens,
                    systemPrompt: context.systemPrompt ?? ""
                ))
                let pair = AssistantMessageStream.makeStream()
                if model.id == summaryModel.id {
                    pair.continuation.end(AssistantMessage(
                        content: [],
                        api: model.api,
                        provider: model.provider,
                        model: model.id,
                        stopReason: .error,
                        errorMessage: "OpenRouter 503 upstream overloaded",
                        failure: ProviderFailure(
                            message: "OpenRouter 503 upstream overloaded",
                            httpStatus: 503,
                            shouldRetry: false
                        )
                    ))
                } else {
                    pair.continuation.end(AssistantMessage(
                        content: [.text(TextContent(text: "## Goal\nFallback summary succeeded"))],
                        api: model.api,
                        provider: model.provider,
                        model: model.id
                    ))
                }
                return pair.stream
            },
            compaction: AgentCompactionOptions(
                summaryModel: summaryModel,
                config: AgentContextCompactionConfig(
                    summaryRetryPolicy: ProviderRetryPolicy(maxAttempts: 1, baseDelayMs: 0),
                    useNativeCompaction: false
                ),
                summaryReasoning: .off,
                summaryMaxTokens: 8_192
            )
        ))

        let fallbackOutcome = await AgentContextCompactor.compactAgent(
            agent: fallbackAgent,
            sessionId: "summary-options-fallback",
            config: AgentContextCompactionConfig(
                summaryRetryPolicy: ProviderRetryPolicy(maxAttempts: 1, baseDelayMs: 0),
                useNativeCompaction: false
            )
        )
        #expect(fallbackOutcome == .compacted(messagesCompacted: 2, hasRunningTasksLedger: false))
        let fallbackCalls = await fallbackRecorder.all()
        #expect(fallbackCalls.count == 2)
        #expect(fallbackCalls[0].modelId == summaryModel.id)
        #expect(fallbackCalls[0].reasoning == nil)
        #expect(fallbackCalls[0].maxTokens == 8_192)
        #expect(fallbackCalls[1].modelId == mainModel.id)
        #expect(fallbackCalls[1].reasoning == .high)
        #expect(fallbackCalls[1].maxTokens == nil)
        #expect(text(from: fallbackAgent.state.messages.first).contains("Fallback summary succeeded"))
    }

    @Test("Anthropic warm-cache compaction forks the live context byte-identically, defers tool unloading, and falls back on toolUse")
    func anthropicForkedCacheSafeCompaction() async throws {
        var compat = ModelCompat()
        compat.supportsMidConvoSystemMessages = true
        compat.supportsMidConvoToolChanges = true
        let claude = Model(
            id: "claude-opus-5-6",
            name: "Claude Opus 5.6",
            api: "anthropic-messages",
            provider: "anthropic",
            reasoning: true,
            contextWindow: 400_000,
            maxTokens: 64_000,
            compat: compat
        )

        let coreTool = AgentTool(
            name: "read",
            label: "Read",
            description: "Read a file",
            parameters: ["type": "object", "properties": [:]],
            execute: { _, _, _, _ in AgentToolResult(content: [.text(TextContent(text: "ok"))]) }
        )
        let unusedDeferredTool = AgentTool(
            name: "mcp__extra__unused",
            label: "Unused",
            description: "Unused deferred tool",
            parameters: ["type": "object", "properties": [:]],
            execute: { _, _, _, _ in AgentToolResult(content: [.text(TextContent(text: "ok"))]) }
        )

        let catalog = ToolCatalog(owns: { $0.hasPrefix("mcp__") }, prepare: { _ in })
        catalog.setTools([unusedDeferredTool])

        let initialMessages: [Message] = [
            .system(SystemMessage(toolsAdded: [coreTool.toKWWKAITool(), unusedDeferredTool.toKWWKAITool()])),
            .user(UserMessage(text: "Investigate cache miss " + String(repeating: "context ", count: 200))),
            .assistant(AssistantMessage(
                content: [.toolCall(ToolCall(id: "c1", name: "read", arguments: [:]))],
                api: claude.api,
                provider: claude.provider,
                model: claude.id,
                stopReason: .toolUse
            )),
            .toolResult(ToolResultMessage(toolCallId: "c1", toolName: "read", content: [.text(TextContent(text: "file body"))])),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "Analyzed the file."))],
                api: claude.api,
                provider: claude.provider,
                model: claude.id
            )),
            .user(UserMessage(text: "Continue")),
        ]

        actor ForkCapture {
            struct Call {
                let systemPrompt: String?
                let toolNames: [String]
                let hasSystemToolDeclaration: Bool
                let lastUserText: String?
                let reasoning: ReasoningLevel?
                let toolChoice: ToolChoice?
                let parallelToolCalls: Bool?
                let priorUserCacheAnchor: Bool
                let cacheRetention: CacheRetention?
            }
            var calls: [Call] = []
            func record(_ call: Call) { calls.append(call) }
            func all() -> [Call] { calls }
        }

        // 1. Happy path: forked request preserves live systemPrompt, live tools (including unused deferred tool),
        //    inline SystemMessage declarations, reasoning/toolChoice/parallelToolCalls, and sets cacheControlOnPriorUserTurn.
        let capture = ForkCapture()
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                systemPrompt: "Live system prompt",
                model: claude,
                thinkingLevel: .high,
                tools: [coreTool, unusedDeferredTool],
                messages: initialMessages
            ),
            streamFn: { model, context, options in
                let lastUserText: String? = {
                    guard case .user(let u)? = context.messages.last,
                          case .text(let t)? = u.content.first else { return nil }
                    return t.text
                }()
                await capture.record(.init(
                    systemPrompt: context.systemPrompt,
                    toolNames: (context.tools ?? []).map(\.name),
                    hasSystemToolDeclaration: context.messages.contains {
                        if case .system = $0 { return true }
                        return false
                    },
                    lastUserText: lastUserText,
                    reasoning: options?.reasoning,
                    toolChoice: options?.toolChoice,
                    parallelToolCalls: options?.parallelToolCalls,
                    priorUserCacheAnchor: options?.cacheControlOnPriorUserTurn == true,
                    cacheRetention: options?.cacheRetention
                ))
                let pair = AssistantMessageStream.makeStream()
                pair.continuation.end(AssistantMessage(
                    content: [.text(TextContent(text: "## Goal\nCached summary"))],
                    api: model.api,
                    provider: model.provider,
                    model: model.id,
                    usage: Usage(input: 120, output: 80, cacheRead: 250_000, cacheWrite: 0, totalTokens: 250_200)
                ))
                return pair.stream
            },
            toolChoice: .auto,
            parallelToolCalls: false
        ))
        catalog.bind(to: agent)
        catalog.restore(from: initialMessages)

        let outcome = await AgentContextCompactor.compactAgent(
            agent: agent,
            sessionId: "forked-anthropic-happy",
            config: AgentContextCompactionConfig(keepRecentTokens: 40)
        )
        guard case .compacted = outcome else {
            Issue.record("expected forked compaction to succeed: \(outcome)")
            return
        }
        let calls = await capture.all()
        #expect(calls.count == 1)
        #expect(calls[0].systemPrompt == "Live system prompt")
        #expect(calls[0].toolNames.contains("read"))
        #expect(calls[0].toolNames.contains("mcp__extra__unused"))
        #expect(calls[0].hasSystemToolDeclaration)
        #expect(calls[0].lastUserText?.contains("[Context Compaction Request]") == true)
        #expect(calls[0].lastUserText?.contains("Active Working Set") == false)
        #expect(calls[0].reasoning == .high)
        #expect(calls[0].toolChoice == .auto)
        #expect(calls[0].parallelToolCalls == false)
        #expect(calls[0].priorUserCacheAnchor)
        #expect(calls[0].cacheRetention == nil)

        // Post-compaction tool declaration drops the unused deferred tool while keeping core tools.
        #expect(TranscriptTools.currentTools(in: agent.state.messages).map(\.name) == ["read"])
        #expect(agent.takeCompactionUsage()?.cacheRead == 250_000)

        // 2. Fallback path: if the forked turn attempts a tool call, fall back cleanly to local uncached summary.
        let fallbackCapture = ForkCapture()
        let fallbackAgent = Agent(options: AgentOptions(
            initialState: AgentInitialState(
                systemPrompt: "Live system prompt",
                model: claude,
                thinkingLevel: .high,
                tools: [coreTool],
                messages: initialMessages
            ),
            streamFn: { model, context, options in
                let isForked = options?.cacheControlOnPriorUserTurn == true
                await fallbackCapture.record(.init(
                    systemPrompt: context.systemPrompt,
                    toolNames: (context.tools ?? []).map(\.name),
                    hasSystemToolDeclaration: false,
                    lastUserText: nil,
                    reasoning: options?.reasoning,
                    toolChoice: options?.toolChoice,
                    parallelToolCalls: options?.parallelToolCalls,
                    priorUserCacheAnchor: isForked,
                    cacheRetention: options?.cacheRetention
                ))
                let pair = AssistantMessageStream.makeStream()
                if isForked {
                    pair.continuation.end(AssistantMessage(
                        content: [.toolCall(ToolCall(id: "bad_call", name: "read", arguments: [:]))],
                        api: model.api,
                        provider: model.provider,
                        model: model.id,
                        stopReason: .toolUse
                    ))
                } else {
                    pair.continuation.end(AssistantMessage(
                        content: [.text(TextContent(text: "## Goal\nLocal fallback summary"))],
                        api: model.api,
                        provider: model.provider,
                        model: model.id
                    ))
                }
                return pair.stream
            }
        ))

        let fallbackOutcome = await AgentContextCompactor.compactAgent(
            agent: fallbackAgent,
            sessionId: "forked-anthropic-fallback",
            config: AgentContextCompactionConfig(
                keepRecentTokens: 40,
                summaryRetryPolicy: .init(maxAttempts: 1, baseDelayMs: 0)
            )
        )
        guard case .compacted = fallbackOutcome else {
            Issue.record("expected fallback compaction to succeed: \(fallbackOutcome)")
            return
        }
        let fbCalls = await fallbackCapture.all()
        #expect(fbCalls.count == 2)
        #expect(fbCalls[0].priorUserCacheAnchor)
        #expect(!fbCalls[1].priorUserCacheAnchor)
        #expect(fbCalls[1].cacheRetention == CacheRetention.none)
    }

    @Test("Anthropic forked compaction handles suffixed APIs, keeps goal continuations unredacted, and preserves declared tool set")
    func anthropicForkedCompactionEdgeCases() async throws {
        let customAPI = "airbuild-custom-forked-compaction-test"
        let customModel = Model(
            id: "claude-opus-5-6",
            name: "Claude Opus 5.6",
            api: customAPI,
            provider: "airbuild-custom-forked-test",
            reasoning: true,
            contextWindow: 400_000,
            maxTokens: 64_000,
            compat: {
                var c = ModelCompat()
                c.supportsMidConvoSystemMessages = true
                c.supportsMidConvoToolChanges = true
                return c
            }()
        )

        let registeredProvider = AnthropicProvider(api: customAPI, defaultAPIKey: "test-key")
        await APIRegistry.shared.register(registeredProvider, scope: customModel.provider)
        do {
            // Verify Agent.resolvedCompactionConfig recognizes the suffixed AnthropicProvider
            // and does not override nativeCompaction with compactNative.
            let nonCustomStreamAgent = Agent(options: AgentOptions(
                initialState: AgentInitialState(model: customModel)
            ))
            let resolvedConfig = await nonCustomStreamAgent.resolvedCompactionConfig(
                AgentContextCompactionConfig(),
                for: customModel
            )
            #expect(resolvedConfig.nativeCompaction == nil)

            let coreTool = AgentTool(
                name: "read",
                label: "Read",
                description: "Read a file",
                parameters: ["type": "object", "properties": [:]],
                execute: { _, _, _, _ in AgentToolResult(content: [.text(TextContent(text: "ok"))]) }
            )
            let undeclaredLoadedTool = AgentTool(
                name: "mcp__fresh__tool",
                label: "Fresh",
                description: "Loaded in live tools before SystemMessage declaration",
                parameters: ["type": "object", "properties": [:]],
                execute: { _, _, _, _ in AgentToolResult(content: [.text(TextContent(text: "ok"))]) }
            )
            let goalContinuationText = "\(goalContinuationMarker)\nContinue toward objective: ship release"
            let messages: [Message] = [
                .system(SystemMessage(toolsAdded: [coreTool.toKWWKAITool()])),
                .user(UserMessage(text: "Initial task " + String(repeating: "detail ", count: 200))),
                .assistant(AssistantMessage(
                    content: [.text(TextContent(text: "Step 1 done."))],
                    api: customModel.api,
                    provider: customModel.provider,
                    model: customModel.id
                )),
                .user(UserMessage(text: goalContinuationText)),
                .assistant(AssistantMessage(
                    content: [.text(TextContent(text: "Step 2 done."))],
                    api: customModel.api,
                    provider: customModel.provider,
                    model: customModel.id
                )),
            ]

            actor Capture {
                var priorUserAnchor = false
                var toolNames: [String] = []
                var userTexts: [String] = []
                var anchorsChanges = false
                func record(context: Context, options: StreamOptions?) {
                    priorUserAnchor = options?.cacheControlOnPriorUserTurn == true
                    toolNames = (context.tools ?? []).map(\.name)
                    userTexts = context.messages.compactMap { msg -> String? in
                        guard case .user(let u) = msg,
                              case .text(let t)? = u.content.first else { return nil }
                        return t.text
                    }
                    anchorsChanges = TranscriptTools.resolve(
                        messages: context.messages,
                        tools: context.tools,
                        supportsChanges: true,
                        allowsNonAdditive: true
                    ).anchorsChanges
                }
                func snapshot() -> (Bool, [String], [String], Bool) {
                    (priorUserAnchor, toolNames, userTexts, anchorsChanges)
                }
            }
            let capture = Capture()

            let agent = Agent(options: AgentOptions(
                initialState: AgentInitialState(
                    systemPrompt: "Live system prompt",
                    model: customModel,
                    thinkingLevel: .high,
                    tools: [coreTool, undeclaredLoadedTool],
                    messages: messages
                ),
                streamFn: { model, context, options in
                    await capture.record(context: context, options: options)
                    let pair = AssistantMessageStream.makeStream()
                    pair.continuation.end(AssistantMessage(
                        content: [.text(TextContent(text: "## Goal\nCached suffixed summary"))],
                        api: model.api,
                        provider: model.provider,
                        model: model.id
                    ))
                    return pair.stream
                }
            ))

            let outcome = await AgentContextCompactor.compactAgent(
                agent: agent,
                sessionId: "forked-suffixed-anthropic",
                config: AgentContextCompactionConfig(keepRecentTokens: 20)
            )
            guard case .compacted = outcome else {
                await APIRegistry.shared.unregisterScope(customModel.provider)
                Issue.record("expected forked compaction for suffixed AnthropicProvider to succeed: \(outcome)")
                return
            }
            let (priorUserAnchor, toolNames, userTexts, anchorsChanges) = await capture.snapshot()
            #expect(priorUserAnchor)
            #expect(toolNames == ["read"])
            #expect(anchorsChanges)
            #expect(userTexts.contains(goalContinuationText))
            #expect(!userTexts.contains(where: { $0.contains("redacted goal continuation") }))
        }
        await APIRegistry.shared.unregisterScope(customModel.provider)
    }

    @Test("isAnthropicMessagesModel unwraps 1-deep, 2-deep, non-Anthropic, and cyclic wrappers and Agent skips compactNative")
    func wrappedAnthropicProviderDetection() async throws {
        struct ForwardingProvider: APIProvider {
            let api: String
            let inner: any APIProvider
            var wrappedProvider: (any APIProvider)? { inner }
            func stream(model: Model, context: Context, options: StreamOptions?) -> AssistantMessageStream {
                inner.stream(model: model, context: context, options: options)
            }
        }
        final class CyclicProvider: APIProvider, @unchecked Sendable {
            let api: String
            var next: (any APIProvider)?
            init(api: String) { self.api = api }
            var wrappedProvider: (any APIProvider)? { next }
            func stream(model: Model, context: Context, options: StreamOptions?) -> AssistantMessageStream {
                fatalError("unused in detection test")
            }
        }

        let registry = APIRegistry()
        let baseAnthropic = AnthropicProvider(api: "anthropic-messages-custom", defaultAPIKey: "k")
        let oneDeep = ForwardingProvider(api: "anthropic-messages-one", inner: baseAnthropic)
        let twoDeep = ForwardingProvider(api: "anthropic-messages-two", inner: oneDeep)
        let nonAnthropic = ForwardingProvider(
            api: "openai-custom",
            inner: OpenAICompletionsProvider(api: "openai-custom", defaultAPIKey: "k")
        )
        let cycleA = CyclicProvider(api: "cyclic-api")
        let cycleB = CyclicProvider(api: "cyclic-api")
        cycleA.next = cycleB
        cycleB.next = cycleA

        await registry.register(oneDeep, scope: "wrap-1")
        await registry.register(twoDeep, scope: "wrap-2")
        await registry.register(nonAnthropic, scope: "wrap-non")
        await registry.register(cycleA, scope: "wrap-cycle")

        let model1 = Model(id: "claude-opus-5-6", api: "anthropic-messages-one", provider: "wrap-1")
        let model2 = Model(id: "claude-opus-5-6", api: "anthropic-messages-two", provider: "wrap-2")
        let modelNon = Model(id: "gpt-5", api: "openai-custom", provider: "wrap-non")
        let modelCycle = Model(id: "cycle", api: "cyclic-api", provider: "wrap-cycle")

        #expect(await ContextCompactionPipeline.isAnthropicMessagesModel(model1, registry: registry))
        #expect(await ContextCompactionPipeline.isAnthropicMessagesModel(model2, registry: registry))
        #expect(!(await ContextCompactionPipeline.isAnthropicMessagesModel(modelNon, registry: registry)))
        #expect(!(await ContextCompactionPipeline.isAnthropicMessagesModel(modelCycle, registry: registry)))

        // Built-in request wrappers (OpenCode / Copilot) expose wrappedProvider.
        let openCodeAnthropic = ProviderVariants.openCodeProviders(plan: .zen, apiKey: "k")
            .first(where: { $0.api == "anthropic-messages" })
        #expect(openCodeAnthropic?.wrappedProvider is AnthropicProvider)
        let copilotAnthropic = ProviderVariants.githubCopilotProviders()
            .first(where: { $0.api == "anthropic-messages" })
        #expect(copilotAnthropic?.wrappedProvider is AnthropicProvider)

        // Agent.resolvedCompactionConfig must not inject compactNative on a
        // wrapped suffixed AnthropicProvider registered in APIRegistry.shared.
        let sharedScope = "wrapped-anthropic-agent-\(UUID().uuidString)"
        let suffixedAPI = "anthropic-messages-wrapped-\(UUID().uuidString)"
        let sharedWrapped = ForwardingProvider(
            api: suffixedAPI,
            inner: AnthropicProvider(api: suffixedAPI, defaultAPIKey: "k")
        )
        let sharedModel = Model(id: "claude-opus-5-6", api: suffixedAPI, provider: sharedScope)
        await APIRegistry.shared.register(sharedWrapped, scope: sharedScope)
        let agent = Agent(options: AgentOptions(
            initialState: AgentInitialState(model: sharedModel)
        ))
        let resolvedConfig = await agent.resolvedCompactionConfig(
            AgentContextCompactionConfig(),
            for: sharedModel
        )
        await APIRegistry.shared.unregisterScope(sharedScope)
        #expect(resolvedConfig.nativeCompaction == nil)
    }

    private func text(from message: Message?) -> String {
        guard case .user(let user) = message else { return "" }
        return user.content.compactMap { block in
            guard case .text(let text) = block else { return nil }
            return text.text
        }.joined(separator: "\n")
    }
}

private actor CompactEventLog {
    private var starts = 0
    private var compacted = 0
    private var agentEndMessages: [Message] = []

    func record(_ event: AgentEvent) {
        switch event {
        case .compactStart:
            starts += 1
        case .compactEnd(let outcome):
            if case .compacted = outcome {
                compacted += 1
            }
        case .agentEnd(let messages, _):
            agentEndMessages = messages
        default:
            break
        }
    }

    func snapshot() -> (starts: Int, compacted: Int, agentEndMessages: [Message]) {
        (starts, compacted, agentEndMessages)
    }
}

private actor SummaryStreamCapture {
    private var prompt = ""
    private var sessionId: String?
    private var temperature: Double?
    private var maxTokens: Int?
    private var reasoning: ReasoningLevel?
    private var disablesTools = false
    private var disablesParallelTools = false

    func record(context: Context, options: StreamOptions?) {
        self.prompt = context.messages.compactMap { message -> String? in
            guard case .user(let user) = message else { return nil }
            return user.content.compactMap { block -> String? in
                guard case .text(let text) = block else { return nil }
                return text.text
            }.joined(separator: "\n")
        }.joined(separator: "\n")
        self.sessionId = options?.sessionId
        self.temperature = options?.temperature
        self.maxTokens = options?.maxTokens
        self.reasoning = options?.reasoning
        self.disablesTools = options?.toolChoice == ToolChoice.none
        self.disablesParallelTools = options?.parallelToolCalls == false
    }

    func snapshot() -> (
        prompt: String,
        sessionId: String?,
        temperature: Double?,
        maxTokens: Int?,
        reasoning: ReasoningLevel?,
        disablesTools: Bool,
        disablesParallelTools: Bool
    ) {
        (prompt, sessionId, temperature, maxTokens, reasoning, disablesTools, disablesParallelTools)
    }
}

private actor CanonicalRecapCapture {
    private let responses: [String]
    private var prompts: [String] = []

    init(responses: [String]) {
        self.responses = responses
    }

    func recordAndNextResponse(context: Context) -> String {
        let prompt = context.messages.compactMap { message -> String? in
            guard case .user(let user) = message else { return nil }
            return user.content.compactMap { block -> String? in
                guard case .text(let text) = block else { return nil }
                return text.text
            }.joined(separator: "\n")
        }.joined(separator: "\n")
        prompts.append(prompt)
        return responses[min(prompts.count - 1, responses.count - 1)]
    }

    func promptsSnapshot() -> [String] {
        prompts
    }
}

private actor CompactionModelRoutingCapture {
    private var streamModelIds: [String] = []
    private var authModelIds: [String] = []
    private var authSessionIds: [String?] = []
    private var maxTokens: [Int?] = []

    func recordStream(model: Model, maxTokens: Int?) {
        streamModelIds.append(model.id)
        self.maxTokens.append(maxTokens)
    }

    func recordAuth(model: Model, sessionId: String?) {
        authModelIds.append(model.id)
        authSessionIds.append(sessionId)
    }

    func snapshot() -> (
        streamModelIds: [String],
        authModelIds: [String],
        authSessionIds: [String?],
        maxTokens: [Int?]
    ) {
        (streamModelIds, authModelIds, authSessionIds, maxTokens)
    }
}

private actor SummaryGate {
    private var entered = false
    private var released = false
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func enterAndWait() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { continuation in
            releaseWaiter = continuation
        }
    }

    func waitUntilEntered() async throws {
        for _ in 0..<200 {
            if entered { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SummaryGateError.timeout
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private enum SummaryGateError: Error {
    case timeout
}

private func rewriteText(in messages: [Message], replacing old: String, with new: String) -> [Message] {
    messages.map { message in
        switch message {
        case .system:
            return message
        case .user(var user):
            user.content = user.content.map { block in
                switch block {
                case .text(var text):
                    text.text = text.text.replacingOccurrences(of: old, with: new)
                    return .text(text)
                case .image, .audio:
                    return block
                }
            }
            return .user(user)

        case .assistant(var assistant):
            assistant.content = assistant.content.map { block in
                switch block {
                case .text(var text):
                    text.text = text.text.replacingOccurrences(of: old, with: new)
                    return .text(text)
                case .thinking, .toolCall, .fallback, .image:
                    return block
                }
            }
            return .assistant(assistant)

        case .toolResult(var result):
            result.content = result.content.map { block in
                switch block {
                case .text(var text):
                    text.text = text.text.replacingOccurrences(of: old, with: new)
                    return .text(text)
                case .image, .audio:
                    return block
                }
            }
            return .toolResult(result)
        }
    }
}
