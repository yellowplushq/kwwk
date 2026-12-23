import Foundation
import Testing
@testable import KWWKAI

@Suite("Native compaction providers")
struct NativeCompactionTests {
    static let codexSSE = "data: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"compaction\",\"encrypted_content\":\"opaque\",\"status\":\"completed\"}}\n\ndata: {\"type\":\"response.completed\",\"response\":{}}\n\n"
    static let codex = Model(id: "gpt-5.6", api: "chatgpt-codex", provider: "chatgpt-codex")
    static let claude = Model(id: "claude-sonnet-4-6", api: "anthropic-messages",
                              provider: "anthropic", baseURL: "https://api.anthropic.com")

    @Test("Codex compact uses subscription route and replays all replacement items")
    func codexRoundTrip() async throws {
        let client = StubSSEClient(body: Self.codexSSE)
        let provider = ProviderVariants.chatgptCodex(accessToken: "token", accountId: "account",
                                                    client: client, webSocketClient: nil)
        let source: [Message] = [.user(UserMessage(text: "goal"))]
        let compacted = try #require(try await provider.compact(model: Self.codex,
            context: Context(systemPrompt: "system", messages: source), instructions: "summary",
            options: StreamOptions(sessionId: "session")))
        let request = try #require(client.lastRequest)
        #expect(request.url.absoluteString == "https://chatgpt.com/backend-api/codex/responses")
        #expect(request.headers["chatgpt-account-id"] == "account")
        #expect(request.headers["session_id"] == "session")
        let body = try JSONDecoder().decode([String: JSONValue].self, from: #require(request.body))
        #expect(body["stream"] == true)
        #expect(body["store"] == false)
        #expect(body["instructions"] == nil)
        let compactInput = try #require(body["input"]?.arrayValue)
        #expect(compactInput.first == [
            "type": "message",
            "role": "developer",
            "content": [["type": "input_text", "text": "system"]],
        ])
        #expect(compactInput.last == ["type": "compaction_trigger"])
        var recap = UserMessage(text: compacted.summary, source: .compaction)
        recap.nativeCompaction = compacted.payload
        let restored = try JSONDecoder().decode(UserMessage.self, from: JSONEncoder().encode(recap))
        #expect(restored.nativeCompaction == compacted.payload)
        // Compacted payload retains user messages + compaction item, never duplicating the leading developer message.
        #expect(compacted.payload.items.filter { $0["role"] == "developer" }.isEmpty)
        let stream = provider.stream(model: Self.codex,
            context: Context(systemPrompt: "system", messages: [.user(restored), .user(UserMessage(text: "continue"))]), options: nil)
        for await _ in stream {}
        let replay = try JSONDecoder().decode([String: JSONValue].self, from: #require(client.lastRequest?.body))
        #expect(replay["instructions"] == nil)
        let input = try #require(replay["input"]?.arrayValue)
        #expect(input.filter { $0["role"] == "developer" }.count == 1)
        #expect(input.contains(["type": "compaction", "encrypted_content": "opaque"]))
        #expect(TransformMessages.normalize([.user(restored)], model: Self.claude) == source)
    }

    @Test("Anthropic compact keeps tools and auth, then replays encrypted compaction")
    func anthropicRoundTrip() async throws {
        let client = StubSSEClient(body: #"{"stop_reason":"compaction","content":[{"type":"compaction","content":"Keep working on the SDK","encrypted_content":"signed"}]}"#)
        let provider = AnthropicProvider(client: client, defaultAPIKey: "token",
            extraHeaders: ["anthropic-beta": "oauth-2025-04-20"],
            authHeaderBuilder: { ["authorization": "Bearer \($0)"] })
        let tool = Tool(name: "read", description: "read files", parameters: ["type": "object"])
        let result = try #require(try await provider.compact(model: Self.claude,
            context: Context(systemPrompt: "system", messages: [.user(UserMessage(text: "history"))], tools: [tool]),
            instructions: "Summarize only old history", options: nil))
        let request = try #require(client.lastRequest)
        #expect(request.headers["authorization"] == "Bearer token")
        #expect(request.headers["anthropic-beta"]?.contains("oauth-2025-04-20") == true)
        #expect(request.headers["anthropic-beta"]?.contains("compact-2026-01-12") == true)
        let body = try JSONDecoder().decode([String: JSONValue].self, from: #require(request.body))
        #expect(body["stream"] == false)
        #expect(body["tools"]?.arrayValue?.count == 1)
        var recap = UserMessage(text: result.summary, source: .compaction)
        recap.nativeCompaction = result.payload
        let encoded = try AnthropicProvider.encodeBody(model: Self.claude,
            context: Context(messages: [.user(recap), .user(UserMessage(text: "next"))]), options: nil)
        let replay = String(decoding: encoded, as: UTF8.self)
        #expect(replay.contains("encrypted_content"))
        #expect(replay.contains("signed"))
        #expect(replay.contains("context_management"))
        #expect(replay.contains("compact_20260112"))
        let portable = TransformMessages.normalize([.user(recap)], model: Self.codex)
        guard case .user(let user)? = portable.first else { Issue.record("missing portable summary"); return }
        #expect(user.content.contains(.text(TextContent(text: result.summary))))
    }

    @Test("unsupported Anthropic routes do not issue native requests")
    func unsupportedRoute() async throws {
        let client = StubSSEClient(body: "{}")
        let provider = AnthropicProvider(client: client)
        var model = Self.claude
        model.baseURL = "https://proxy.example"
        #expect(try await provider.compact(model: model, context: Context(messages: []), instructions: "", options: nil) == nil)
        #expect(client.lastRequest == nil)
    }

    @Test("missing native payload and HTTP failures remain errors")
    func nativeFailures() async throws {
        let malformed = ProviderVariants.chatgptCodex(
            client: StubSSEClient(body: #"{"output":[{"type":"compaction"}]}"#)
        )
        await #expect(throws: ProviderFailure.self) {
            try await malformed.compact(
                model: Self.codex,
                context: Context(messages: []),
                instructions: "",
                options: nil
            )
        }
        let failing = ProviderVariants.chatgptCodex(client: StubSSEClient(body: "overloaded", statusCode: 529))
        do {
            _ = try await failing.compact(
                model: Self.codex,
                context: Context(messages: []),
                instructions: "",
                options: nil
            )
            Issue.record("expected HTTP failure")
        } catch let error as ProviderFailure { #expect(error.httpStatus == 529) }
    }

    // Adapted from omp compaction-v2-streaming.ts/remote-compaction.test.ts:
    // completion alone or an unfinished native item must not replace history.
    @Test(arguments: ["", "data: {\"type\":\"response.completed\",\"response\":{}}\n\n",
        "data: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"compaction\",\"encrypted_content\":\"opaque\"}}\n\n"])
    func codexRejectsIncompleteNativePayload(body: String) async {
        let provider = ProviderVariants.chatgptCodex(client: StubSSEClient(body: body))
        await #expect(throws: ProviderFailure.self) {
            try await provider.compact(
                model: Self.codex,
                context: Context(messages: []),
                instructions: "",
                options: nil
            )
        }
    }

    @Test func nativePaymentFailureRemainsTerminal() async {
        let provider = ProviderVariants.chatgptCodex(
            client: StubSSEClient(body: "temporarily unavailable", statusCode: 402)
        )
        do {
            _ = try await provider.compact(
                model: Self.codex,
                context: Context(messages: []),
                instructions: "",
                options: nil
            )
            Issue.record("Expected payment failure")
        } catch {
            let failure = ProviderFailure.capture(error)
            #expect(failure.httpStatus == 402)
            #expect(!failure.isRetryable)
        }
    }

    @Test func anthropicAssistantFinalIsNotAPrefill() async throws {
        let client = StubSSEClient(body: #"{"stop_reason":"compaction","content":[{"type":"compaction","content":"summary"}]}"#)
        _ = try await AnthropicProvider(client: client).compact(
            model: Self.claude,
            context: Context(messages: [.assistant(AssistantMessage(
                content: [.text(TextContent(text: "notes\n"))],
                api: Self.claude.api,
                provider: Self.claude.provider,
                model: Self.claude.id
            ))]),
            instructions: "",
            options: nil
        )
        let body = try JSONDecoder().decode([String: JSONValue].self, from: #require(client.lastRequest?.body))
        #expect(body["messages"]?.arrayValue?.last?["role"] == "user")
    }

    static func bareRecap() -> Message {
        var recap = UserMessage(text: "ledger", source: .compaction)
        recap.nativeCompaction = NativeCompactionPayload(model: claude,
            items: [["type": "compaction", "content": "summary", "encrypted_content": "signed"]])
        return .user(recap)
    }

    @Test func anthropicBareCompactionEndsWithUser() throws {
        // The whole transcript was summarized, so only the replayed
        // compaction (an assistant turn) and a tool change remain.
        let tool = Tool(name: "read", description: "read files", parameters: ["type": "object"])
        let encoded = try AnthropicProvider.encodeBody(model: Self.claude,
            context: Context(messages: [Self.bareRecap(), .system(SystemMessage(toolsAdded: [tool]))]),
            options: nil)
        let body = try JSONDecoder().decode([String: JSONValue].self, from: encoded)
        let messages = try #require(body["messages"]?.arrayValue)
        #expect(messages.first?["role"] == "assistant")
        let last = try #require(messages.last)
        #expect(last["role"] == "user")
        #expect(last["content"]?.arrayValue?.first?["text"] == .string(AnthropicProvider.continueAfterCompaction))

        let kept = try AnthropicProvider.encodeBody(model: Self.claude,
            context: Context(messages: [Self.bareRecap(), .user(UserMessage(text: "next"))]), options: nil)
        #expect(!String(decoding: kept, as: UTF8.self).contains(AnthropicProvider.continueAfterCompaction))
    }

    @Test func anthropicCompactAfterBareCompactionIsNotAPrefill() async throws {
        let client = StubSSEClient(body: #"{"stop_reason":"compaction","content":[{"type":"compaction","content":"summary"}]}"#)
        _ = try await AnthropicProvider(client: client).compact(model: Self.claude,
            context: Context(messages: [Self.bareRecap()]), instructions: "", options: nil)
        let body = try JSONDecoder().decode([String: JSONValue].self, from: #require(client.lastRequest?.body))
        let last = try #require(body["messages"]?.arrayValue?.last)
        #expect(last["role"] == "user")
        let text = String(decoding: try JSONEncoder().encode(last), as: UTF8.self)
        #expect(text.contains("Compact the preceding conversation"))
        #expect(!text.contains(AnthropicProvider.continueAfterCompaction))
    }

    @Test func anthropicBareCompactionWithAnchoredToolChangesAppendsContinueTurn() throws {
        var model = Self.claude
        var compat = ModelCompat()
        compat.supportsMidConvoSystemMessages = true
        compat.supportsMidConvoToolChanges = true
        model.compat = compat
        let read = Tool(name: "read", description: "read files", parameters: ["type": "object"])
        let write = Tool(name: "write", description: "write files", parameters: ["type": "object"])
        let encoded = try AnthropicProvider.encodeBody(
            model: model,
            context: Context(
                messages: [
                    Self.bareRecap(),
                    .system(SystemMessage(toolsAdded: [read])),
                    .system(SystemMessage(toolsAdded: [write])),
                ],
                tools: [read, write]
            ),
            options: nil
        )
        let body = try JSONDecoder().decode([String: JSONValue].self, from: encoded)
        let messages = try #require(body["messages"]?.arrayValue)
        #expect(messages.compactMap { $0["role"] } == [.string("assistant"), .string("user"), .string("system")])
        #expect(messages[1]["content"]?.arrayValue?.first?["text"] == .string(AnthropicProvider.continueAfterCompaction))
    }

    @Test func anthropicCompactIgnoresTrailingSystemAfterAssistant() async throws {
        let client = StubSSEClient(body: #"{"stop_reason":"compaction","content":[{"type":"compaction","content":"summary"}]}"#)
        let tool = Tool(name: "read", description: "read files", parameters: ["type": "object"])
        _ = try await AnthropicProvider(client: client).compact(
            model: Self.claude,
            context: Context(messages: [
                .assistant(AssistantMessage(
                    content: [.text(TextContent(text: "notes\n"))],
                    api: Self.claude.api,
                    provider: Self.claude.provider,
                    model: Self.claude.id
                )),
                .system(SystemMessage(toolsRemoved: [tool.name])),
            ]),
            instructions: "",
            options: nil
        )
        let body = try JSONDecoder().decode([String: JSONValue].self, from: #require(client.lastRequest?.body))
        let last = try #require(body["messages"]?.arrayValue?.last)
        #expect(last["role"] == "user")
        let text = String(decoding: try JSONEncoder().encode(last), as: UTF8.self)
        #expect(text.contains("Compact the preceding conversation"))
    }

    @Test func explicitResponsesV1RouteStillWorks() async throws {
        var model = Self.codex
        model.api = "openai-responses"
        model.provider = "openai"
        var compat = ModelCompat()
        compat.supportsServerCompaction = true
        model.compat = compat
        let client = StubSSEClient(body: #"{"output":[{"type":"compaction","encrypted_content":"opaque"}]}"#)
        let result = try await OpenAIResponsesProvider(client: client).compact(
            model: model,
            context: Context(messages: []),
            instructions: "",
            options: nil
        )
        #expect(result != nil)
        #expect(client.lastRequest?.url.path.hasSuffix("/responses/compact") == true)
    }

    // Seen on claude-opus-5-5 over OAuth when adaptive thinking spent max_tokens:
    // stop_reason "compaction" with a block whose content is null. Keep this a
    // non-retryable ProviderFailure so the pipeline falls back to a local
    // summary while still emitting the verbose diagnostic.
    @Test(arguments: [#""content":null"#, #""content":"""#, #""content":"  \n""#, ""])
    func anthropicEmptySummaryThrowsProviderFailure(content: String) async {
        let fields = content.isEmpty ? #""type":"compaction""# : #""type":"compaction","# + content
        let body = #"{"stop_reason":"compaction","content":[{"# + fields + "}]}"
        let provider = AnthropicProvider(client: StubSSEClient(body: body))
        await #expect(throws: ProviderFailure.self) {
            try await provider.compact(
                model: Self.claude,
                context: Context(messages: [.user(UserMessage(text: "history"))]),
                instructions: "",
                options: nil
            )
        }
    }

    @Test func anthropicMissingCompactionBlockRemainsAnError() async {
        let body = #"{"stop_reason":"compaction","content":[{"type":"text","text":"hi"}]}"#
        let provider = AnthropicProvider(client: StubSSEClient(body: body))
        await #expect(throws: ProviderFailure.self) {
            try await provider.compact(
                model: Self.claude,
                context: Context(messages: []),
                instructions: "",
                options: nil
            )
        }
    }

    // pi #7048's no-truncated-summary invariant also applies to native payloads.
    @Test(arguments: ["max_tokens", "end_turn", "refusal"])
    func anthropicPartialSummaryIsNotAccepted(stop: String) async {
        let body = "{\"stop_reason\":\"\(stop)\",\"content\":[{\"type\":\"compaction\",\"content\":\"partial summary\"}]}"
        let provider = AnthropicProvider(client: StubSSEClient(body: body))
        await #expect(throws: ProviderFailure.self) {
            try await provider.compact(
                model: Self.claude,
                context: Context(messages: []),
                instructions: "",
                options: nil
            )
        }
    }

    @Test("Anthropic compaction usage sums the iterations")
    func anthropicUsage() async throws {
        let body = #"{"stop_reason":"compaction","content":[{"type":"compaction","content":"summary"}],"usage":{"input_tokens":0,"output_tokens":0,"iterations":[{"input_tokens":3,"cache_read_input_tokens":200000,"cache_creation_input_tokens":1200,"output_tokens":5000},{"input_tokens":2,"output_tokens":7}]}}"#
        let result = try #require(try await AnthropicProvider(client: StubSSEClient(body: body)).compact(
            model: Self.claude, context: Context(messages: [.user(UserMessage(text: "history"))]),
            instructions: "", options: nil))
        let usage = try #require(result.usage)
        #expect(usage.input == 5)
        #expect(usage.output == 5_007)
        #expect(usage.cacheRead == 200_000)
        #expect(usage.cacheWrite == 1_200)
        #expect(usage.totalTokens == 206_212)
    }

    @Test("chained Codex V2 compactions stay bounded and strip images, tool carriers, recaps, and thinking signatures")
    func chainedCodexCompactionsDoNotSnowball() async throws {
        let codexVision = Model(
            id: "gpt-6.2-sol",
            api: "chatgpt-codex",
            provider: "chatgpt-codex",
            input: [.text, .image]
        )
        let fakeImageBase64 = String(repeating: "A", count: 80_000)
        let fakeThinkingSig = #"{"type":"reasoning","encrypted_content":""# + String(repeating: "S", count: 20_000) + #""}"#
        let bigToolOutput = "line 1\n" + String(repeating: "LOG_OUTPUT_", count: 2_000)
        let bigWriteArg = String(repeating: "FILE_BODY_", count: 1_500)

        var currentRecap: UserMessage?
        var payloadSizes: [Int] = []

        for round in 1...6 {
            let sse = "data: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"compaction\",\"encrypted_content\":\"enc_round_\(round)\",\"status\":\"completed\"}}\n\ndata: {\"type\":\"response.completed\",\"response\":{}}\n\n"
            let client = StubSSEClient(body: sse)
            let provider = ProviderVariants.chatgptCodex(
                accessToken: "token",
                accountId: "account",
                client: client,
                webSocketClient: nil
            )

            var history: [Message] = []
            if let prior = currentRecap {
                history.append(.user(prior))
            }
            for step in 1...6 {
                let tag = "round-\(round)-step-\(step)"
                history.append(.user(UserMessage(content: [
                    .text(TextContent(text: "User directive \(tag)")),
                    .image(ImageContent(data: fakeImageBase64, mimeType: "image/png")),
                ])))
                history.append(.assistant(AssistantMessage(
                    content: [
                        .thinking(ThinkingContent(thinking: "reasoning \(tag)", thinkingSignature: fakeThinkingSig)),
                        .text(TextContent(text: "Working on \(tag)")),
                        .toolCall(ToolCall(
                            id: "call_\(tag)",
                            name: "write",
                            arguments: .object(["path": .string("file.swift"), "content": .string(bigWriteArg)]),
                            thoughtSignature: "thought_sig_\(tag)"
                        )),
                    ],
                    api: codexVision.api,
                    provider: codexVision.provider,
                    model: codexVision.id,
                    stopReason: .toolUse
                )))
                history.append(.toolResult(ToolResultMessage(
                    toolCallId: "call_\(tag)",
                    toolName: "write",
                    content: [
                        .text(TextContent(text: bigToolOutput)),
                        .image(ImageContent(data: fakeImageBase64, mimeType: "image/png")),
                    ],
                    details: .object(["raw": .string(String(repeating: "D", count: 10_000))])
                )))
                history.append(.assistant(AssistantMessage(
                    content: [.text(TextContent(text: "Done \(tag)"))],
                    api: codexVision.api,
                    provider: codexVision.provider,
                    model: codexVision.id
                )))
            }

            let compacted = try #require(try await provider.compact(
                model: codexVision,
                context: Context(systemPrompt: "sys", messages: history),
                instructions: "summarize",
                options: StreamOptions(sessionId: "chained")
            ))

            let payload = compacted.payload
            let encodedPayload = try JSONEncoder().encode(payload)
            let payloadJSON = String(decoding: encodedPayload, as: UTF8.self)
            payloadSizes.append(encodedPayload.count)

            // No base64 images, tool-result carriers, stale recap envelopes, or thinking signatures.
            #expect(!payloadJSON.contains(fakeImageBase64))
            #expect(!payloadJSON.contains("Attached image(s) from tool result:"))
            #expect(!payloadJSON.contains("<kwwk-compaction"))
            #expect(!payloadJSON.contains(fakeThinkingSig))
            #expect(!payloadJSON.contains("data:image/"))

            // Retained items stay bounded: <= maxCodexRetainedUserItems user items + 1 compaction item.
            #expect(payload.items.count <= OpenAIResponsesProvider.maxCodexRetainedUserItems + 1)
            #expect(payload.items.last == ["type": "compaction", "encrypted_content": .string("enc_round_\(round)")])

            // Newest directive is always retained in items.
            let itemsJSON = String(decoding: try JSONEncoder().encode(payload.items), as: UTF8.self)
            #expect(itemsJSON.contains("User directive round-\(round)-step-6"))

            // Fallback messages stay bounded and normalize cleanly for a foreign provider (Claude).
            let fallback = try #require(payload.fallbackMessages)
            #expect(!fallback.isEmpty)
            #expect(fallback.count <= OpenAIResponsesProvider.maxFallbackMessageCount)
            let fallbackEncoded = try JSONEncoder().encode(fallback)
            #expect(fallbackEncoded.count < 120_000)

            var recap = UserMessage(
                text: "<kwwk-compaction version=\"2\"><summary>\(compacted.summary)</summary></kwwk-compaction>",
                source: .compaction
            )
            recap.nativeCompaction = payload
            currentRecap = recap

            // Verify replay to Codex includes the newest compaction item and retained directives.
            let replayClient = StubSSEClient(body: "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[]}}\n\n")
            let replayProvider = ProviderVariants.chatgptCodex(
                accessToken: "token",
                accountId: "account",
                client: replayClient,
                webSocketClient: nil
            )
            let stream = replayProvider.stream(
                model: codexVision,
                context: Context(messages: [.user(recap), .user(UserMessage(text: "continue"))]),
                options: nil
            )
            for await _ in stream {}
            let replayBody = try JSONDecoder().decode([String: JSONValue].self, from: #require(replayClient.lastRequest?.body))
            let replayInput = try #require(replayBody["input"]?.arrayValue)
            #expect(replayInput.contains(["type": "compaction", "encrypted_content": .string("enc_round_\(round)")]))

            // Verify foreign-provider fallback expands cleanly without orphaned tool results.
            let foreign = TransformMessages.normalize([.user(recap)], model: Self.claude)
            #expect(!foreign.isEmpty)
            if case .toolResult = foreign.first {
                Issue.record("fallback must never start with an orphaned tool result")
            }
        }

        // Size must stay bounded (O(1)) rather than snowballing from round 1 to round 6.
        let finalSize = try #require(payloadSizes.last)
        #expect(finalSize < 150_000)
        // Rounds 4, 5, 6 should plateau instead of growing unboundedly.
        #expect(abs(payloadSizes[5] - payloadSizes[4]) < 15_000)
    }

    @Test("Codex V2 compaction self-heals pre-fix bloated nativeCompaction items and fallbackMessages")
    func codexCompactionSelfHealsBloatedLegacyPayload() async throws {
        let fakeImage = "data:image/png;base64," + String(repeating: "B", count: 100_000)
        var bloatedItems: [JSONValue] = []
        for i in 1...30 {
            bloatedItems.append(.object([
                "type": .string("message"),
                "role": .string("user"),
                "content": .array([
                    .object(["type": .string("input_text"), "text": .string("old prompt \(i)")]),
                    .object(["type": .string("input_image"), "image_url": .string(fakeImage)]),
                ]),
            ]))
            bloatedItems.append(.object([
                "type": .string("message"),
                "role": .string("user"),
                "content": .array([
                    .object(["type": .string("input_text"), "text": .string("Attached image(s) from tool result:")]),
                    .object(["type": .string("input_image"), "image_url": .string(fakeImage)]),
                ]),
            ]))
            bloatedItems.append(.object([
                "type": .string("message"),
                "role": .string("user"),
                "content": .array([
                    .object(["type": .string("input_text"), "text": .string("<kwwk-compaction version=\"2\">stale recap \(i)</kwwk-compaction>")]),
                ]),
            ]))
        }
        bloatedItems.append(.object(["type": .string("compaction"), "encrypted_content": .string("old_seal")]))

        let bloatedFallback: [Message] = (1...20).map { i in
            .user(UserMessage(content: [
                .text(TextContent(text: "ancient fallback \(i)")),
                .image(ImageContent(data: String(repeating: "C", count: 50_000), mimeType: "image/png")),
            ]))
        }

        var legacyRecap = UserMessage(text: "<previous-session-summary>old</previous-session-summary>")
        legacyRecap.nativeCompaction = NativeCompactionPayload(
            model: Self.codex,
            items: bloatedItems,
            fallbackMessages: bloatedFallback
        )

        let client = StubSSEClient(body: Self.codexSSE)
        let provider = ProviderVariants.chatgptCodex(
            accessToken: "token",
            accountId: "account",
            client: client,
            webSocketClient: nil
        )
        let compacted = try #require(try await provider.compact(
            model: Self.codex,
            context: Context(messages: [.user(legacyRecap), .user(UserMessage(text: "fresh prompt"))]),
            instructions: "summary",
            options: nil
        ))

        let encoded = try JSONEncoder().encode(compacted.payload)
        let json = String(decoding: encoded, as: UTF8.self)
        #expect(compacted.payload.items.count == OpenAIResponsesProvider.maxCodexRetainedUserItems + 1)
        #expect(!json.contains("data:image/"))
        #expect(!json.contains("Attached image(s) from tool result:"))
        #expect(!json.contains("<kwwk-compaction"))
        #expect(!json.contains(String(repeating: "C", count: 1_000)))
        #expect(json.contains("fresh prompt"))
        #expect(json.contains("old prompt 30"))
        #expect(!json.contains("old prompt 1\""))
        #expect(encoded.count < 100_000)
    }

    @Test("cacheControlOnPriorUserTurn anchors Anthropic cache_control on the preceding user turn without caching the appended compaction prompt")
    func anthropicPriorUserTurnCacheAnchor() throws {
        let tool = Tool(name: "read", description: "read files", parameters: ["type": "object"])
        var options = StreamOptions()
        options.cacheControlOnPriorUserTurn = true

        // Idle compaction shape: [user(M0), assistant(A0), user(compact_prompt)]
        let idleMessages: [Message] = [
            .user(UserMessage(text: "original question")),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "assistant reply"))],
                api: Self.claude.api,
                provider: Self.claude.provider,
                model: Self.claude.id
            )),
            .user(UserMessage(text: "[Context Compaction Request]")),
        ]
        let idleEncoded = try AnthropicProvider.encodeBody(
            model: Self.claude,
            context: Context(systemPrompt: "sys", messages: idleMessages, tools: [tool]),
            options: options
        )
        let idleBody = try JSONDecoder().decode([String: JSONValue].self, from: idleEncoded)
        let idleWireMessages = try #require(idleBody["messages"]?.arrayValue)
        #expect(idleWireMessages.count == 3)
        #expect(idleWireMessages[0]["content"]?.arrayValue?.last?["cache_control"] != nil)
        #expect(idleWireMessages[2]["content"]?.arrayValue?.last?["cache_control"] == nil)
        #expect(idleBody["tools"]?.arrayValue?.last?["cache_control"] != nil)
        #expect(idleBody["system"]?.arrayValue?.last?["cache_control"] != nil)

        // Mid-turn preflight shape: [user(M0), assistant(toolCall), toolResult, user(compact_prompt)]
        // toolResult and compact_prompt merge into wire messages[2]; cache_control still anchors on messages[0].
        let midTurnMessages: [Message] = [
            .user(UserMessage(text: "original question")),
            .assistant(AssistantMessage(
                content: [.toolCall(ToolCall(id: "call_1", name: "read", arguments: [:]))],
                api: Self.claude.api,
                provider: Self.claude.provider,
                model: Self.claude.id,
                stopReason: .toolUse
            )),
            .toolResult(ToolResultMessage(toolCallId: "call_1", toolName: "read", content: [.text(TextContent(text: "file contents"))])),
            .user(UserMessage(text: "[Context Compaction Request]")),
        ]
        let midEncoded = try AnthropicProvider.encodeBody(
            model: Self.claude,
            context: Context(systemPrompt: "sys", messages: midTurnMessages, tools: [tool]),
            options: options
        )
        let midBody = try JSONDecoder().decode([String: JSONValue].self, from: midEncoded)
        let midWireMessages = try #require(midBody["messages"]?.arrayValue)
        #expect(midWireMessages.count == 3)
        #expect(midWireMessages[0]["content"]?.arrayValue?.last?["cache_control"] != nil)
        #expect(midWireMessages[2]["content"]?.arrayValue?.last?["cache_control"] == nil)

        // Trailing system tool-change block after the final turn must not cause cache_control
        // to land on the ephemeral compaction prompt itself.
        var toolChangeModel = Self.claude
        var compat = ModelCompat()
        compat.supportsMidConvoSystemMessages = true
        compat.supportsMidConvoToolChanges = true
        toolChangeModel.compat = compat
        let extraTool = Tool(name: "grep", description: "grep files", parameters: ["type": "object"])
        let trailingSystemMessages: [Message] = [
            .system(SystemMessage(toolsAdded: [tool])),
            .user(UserMessage(text: "original question")),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "assistant reply"))],
                api: toolChangeModel.api,
                provider: toolChangeModel.provider,
                model: toolChangeModel.id
            )),
            .system(SystemMessage(toolsAdded: [extraTool])),
            .user(UserMessage(text: "[Context Compaction Request]")),
        ]
        let trailingEncoded = try AnthropicProvider.encodeBody(
            model: toolChangeModel,
            context: Context(systemPrompt: "sys", messages: trailingSystemMessages, tools: [tool, extraTool]),
            options: options
        )
        let trailingBody = try JSONDecoder().decode([String: JSONValue].self, from: trailingEncoded)
        let trailingWire = try #require(trailingBody["messages"]?.arrayValue)
        // [user(M0), assistant(A0), user(compact_prompt), system(tool_addition)]
        #expect(trailingWire.count == 4)
        #expect(trailingWire[0]["role"] == .string("user"))
        #expect(trailingWire[0]["content"]?.arrayValue?.last?["cache_control"] != nil)
        #expect(trailingWire[2]["role"] == .string("user"))
        #expect(trailingWire[2]["content"]?.arrayValue?.last?["cache_control"] == nil)
        #expect(trailingWire[3]["role"] == .string("system"))
        #expect(trailingWire[3]["content"]?.arrayValue?.last?["cache_control"] == nil)

        // Earlier system tool-change block before the last assistant turn was the live turn's
        // cache breakpoint and must be preserved as the prior-turn anchor.
        let priorSystemMessages: [Message] = [
            .system(SystemMessage(toolsAdded: [tool])),
            .user(UserMessage(text: "original question")),
            .assistant(AssistantMessage(
                content: [.toolCall(ToolCall(id: "call_1", name: "read", arguments: [:]))],
                api: toolChangeModel.api,
                provider: toolChangeModel.provider,
                model: toolChangeModel.id,
                stopReason: .toolUse
            )),
            .toolResult(ToolResultMessage(toolCallId: "call_1", toolName: "read", content: [.text(TextContent(text: "ok"))])),
            .system(SystemMessage(toolsAdded: [extraTool])),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "used grep"))],
                api: toolChangeModel.api,
                provider: toolChangeModel.provider,
                model: toolChangeModel.id
            )),
            .user(UserMessage(text: "[Context Compaction Request]")),
        ]
        let priorSysEncoded = try AnthropicProvider.encodeBody(
            model: toolChangeModel,
            context: Context(systemPrompt: "sys", messages: priorSystemMessages, tools: [tool, extraTool]),
            options: options
        )
        let priorSysBody = try JSONDecoder().decode([String: JSONValue].self, from: priorSysEncoded)
        let priorSysWire = try #require(priorSysBody["messages"]?.arrayValue)
        // [user(M0), assistant(toolCall), user(toolResult), system(tool_addition), assistant(A1), user(compact_prompt)]
        #expect(priorSysWire.count == 6)
        #expect(priorSysWire[2]["role"] == .string("user"))
        #expect(priorSysWire[2]["content"]?.arrayValue?.last?["cache_control"] == nil)
        #expect(priorSysWire[3]["role"] == .string("system"))
        #expect(priorSysWire[3]["content"]?.arrayValue?.last?["cache_control"] != nil)
        #expect(priorSysWire[5]["role"] == .string("user"))
        #expect(priorSysWire[5]["content"]?.arrayValue?.last?["cache_control"] == nil)
    }

    @Test("Anthropic compact deduplicates compact-2026-01-12 beta and defaults cacheRetention to none")
    func anthropicCompactDedupsBetaAndSkipsWastedCacheWrite() async throws {
        let client = StubSSEClient(body: #"{"stop_reason":"compaction","content":[{"type":"compaction","content":"summary"}]}"#)
        let provider = AnthropicProvider(client: client, defaultAPIKey: "token")
        _ = try await provider.compact(
            model: Self.claude,
            context: Context(
                systemPrompt: "sys",
                messages: [Self.bareRecap(), .user(UserMessage(text: "follow up"))],
                tools: [Tool(name: "read", description: "read", parameters: ["type": "object"])]
            ),
            instructions: "summarize",
            options: nil
        )
        let request = try #require(client.lastRequest)
        let betas = (request.headers["anthropic-beta"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(betas.filter { $0 == "compact-2026-01-12" }.count == 1)
        let bodyString = String(decoding: try #require(request.body), as: UTF8.self)
        #expect(!bodyString.contains("cache_control"))
    }
}

private extension JSONValue {
    var arrayValue: [JSONValue]? {
        if case .array(let values) = self { return values }
        return nil
    }
}
