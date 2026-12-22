import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import KWWKAI

@Suite("OpenAI Responses provider")
struct OpenAIResponsesTests {
    static let model = Model(
        id: "gpt-5",
        name: "GPT-5",
        api: "openai-responses",
        provider: "openai",
        baseURL: "https://api.openai.com",
        reasoning: true,
        input: [.text, .image],
        contextWindow: 200_000,
        maxTokens: 8192
    )

    static let textSSE = """
    data: {"type":"response.created","response":{"id":"resp_1","status":"in_progress"}}

    data: {"type":"response.output_item.added","output_index":0,"item":{"type":"message","id":"msg_1","role":"assistant","content":[]}}

    data: {"type":"response.content_part.added","output_index":0,"content_index":0,"part":{"type":"output_text","text":""}}

    data: {"type":"response.output_text.delta","output_index":0,"content_index":0,"delta":"Hello"}

    data: {"type":"response.output_text.delta","output_index":0,"content_index":0,"delta":", world"}

    data: {"type":"response.content_part.done","output_index":0,"content_index":0,"part":{"type":"output_text","text":"Hello, world"}}

    data: {"type":"response.output_item.done","output_index":0,"item":{"type":"message"}}

    data: {"type":"response.completed","response":{"id":"resp_1","status":"completed","usage":{"input_tokens":5,"output_tokens":3}}}

    """

    static let toolUseSSE = """
    data: {"type":"response.created","response":{"id":"resp_2","status":"in_progress"}}

    data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"calc","arguments":""}}

    data: {"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\\"a\\":1"}

    data: {"type":"response.function_call_arguments.delta","output_index":0,"delta":",\\"b\\":2}"}

    data: {"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","call_id":"call_1","name":"calc"}}

    data: {"type":"response.completed","response":{"id":"resp_2","status":"completed","usage":{"input_tokens":12,"output_tokens":8}}}

    """

    static let toolUseDoneArgumentsSSE = """
    data: {"type":"response.created","response":{"id":"resp_4","status":"in_progress"}}

    data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"calc","arguments":""}}

    data: {"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"calc","arguments":"{\\"a\\":1,\\"b\\":2}"}}

    data: {"type":"response.completed","response":{"id":"resp_4","status":"completed","usage":{"input_tokens":12,"output_tokens":8}}}

    """

    static let reasoningSSE = """
    data: {"type":"response.created","response":{"id":"resp_3","status":"in_progress"}}

    data: {"type":"response.output_item.added","output_index":0,"item":{"type":"reasoning","id":"r_1"}}

    data: {"type":"response.reasoning_text.delta","output_index":0,"delta":"think…"}

    data: {"type":"response.output_item.done","output_index":0,"item":{"type":"reasoning"}}

    data: {"type":"response.output_item.added","output_index":1,"item":{"type":"message","role":"assistant","content":[]}}

    data: {"type":"response.content_part.added","output_index":1,"content_index":0,"part":{"type":"output_text","text":""}}

    data: {"type":"response.output_text.delta","output_index":1,"content_index":0,"delta":"answer"}

    data: {"type":"response.content_part.done","output_index":1,"content_index":0,"part":{"type":"output_text","text":"answer"}}

    data: {"type":"response.output_item.done","output_index":1,"item":{"type":"message"}}

    data: {"type":"response.completed","response":{"id":"resp_3","status":"completed","usage":{"input_tokens":20,"output_tokens":10}}}

    """

    /// The default transport follows the platform: URLSession's WebSocket
    /// on Darwin, none elsewhere — swift-corelibs-foundation splits large
    /// frames into fragments (see `URLSessionWebSocketClient.platformDefault`),
    /// so a Linux provider must start on SSE rather than lose three rounds
    /// to keepalive timeouts first.
    @Test("the default WebSocket transport is Darwin-only")
    func defaultWebSocketTransportFollowsPlatform() {
        let provider = OpenAIResponsesProvider()
        let codex = ProviderVariants.chatgptCodex()
        #if canImport(Darwin)
            #expect(provider.webSocketClient != nil)
            #expect(codex.webSocketClient != nil)
        #else
            #expect(provider.webSocketClient == nil)
            #expect(codex.webSocketClient == nil)
        #endif
        // An explicit client is always honoured.
        let explicit = OpenAIResponsesProvider(webSocketClient: URLSessionWebSocketClient())
        #expect(explicit.webSocketClient != nil)
    }

    @Test("streams text + completes with usage")
    func basicText() async throws {
        let client = StubSSEClient(body: Self.textSSE)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "sk-test")
        let s = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: nil
        )
        var acc = ""
        for await event in s {
            if case .textDelta(_, let d, _) = event { acc += d }
        }
        let result = await s.result()
        #expect(acc == "Hello, world")
        #expect(result.stopReason == .stop)
        #expect(result.usage.input == 5)
        #expect(result.usage.output == 3)
        #expect(result.responseId == "resp_1")
    }

    @Test("streams function_call with incremental arguments")
    func toolUse() async throws {
        let client = StubSSEClient(body: Self.toolUseSSE)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        let s = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "go"))]),
            options: nil
        )
        var seenEnd = false
        for await event in s {
            if case .toolCallEnd(_, let call, _) = event {
                #expect(call.id == "call_1")
                #expect(call.name == "calc")
                #expect(call.arguments == .object(["a": 1, "b": 2]))
                seenEnd = true
            }
        }
        let result = await s.result()
        #expect(seenEnd)
        #expect(result.stopReason == .toolUse)
    }

    @Test("reads function_call arguments from output_item.done")
    func toolUseDoneArguments() async throws {
        let client = StubSSEClient(body: Self.toolUseDoneArgumentsSSE)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        let s = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "go"))]),
            options: nil
        )
        var seenEnd = false
        for await event in s {
            if case .toolCallEnd(_, let call, _) = event {
                #expect(call.id == "call_1")
                #expect(call.name == "calc")
                #expect(call.arguments == .object(["a": 1, "b": 2]))
                seenEnd = true
            }
        }
        let result = await s.result()
        #expect(seenEnd)
        #expect(result.stopReason == .toolUse)
    }

    @Test("surfaces reasoning items as thinking blocks")
    func reasoningBlocks() async throws {
        let client = StubSSEClient(body: Self.reasoningSSE)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        let s = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "think"))]),
            options: StreamOptions(reasoning: .high)
        )
        for await _ in s {}
        let result = await s.result()
        #expect(result.content.count == 2)
        if case .thinking(let th) = result.content.first {
            #expect(th.thinking == "think…")
        } else { Issue.record("expected thinking first") }
        if case .text(let t) = result.content.last {
            #expect(t.text == "answer")
        } else { Issue.record("expected text last") }
    }

    /// Azure can omit `encrypted_content` from `response.output_item.done`
    /// and only include it in `response.completed`'s output array.
    static let reasoningBackfillSSE = """
    data: {"type":"response.created","response":{"id":"resp_5","status":"in_progress"}}

    data: {"type":"response.output_item.added","output_index":0,"item":{"type":"reasoning","id":"r_1"}}

    data: {"type":"response.reasoning_text.delta","output_index":0,"delta":"think…"}

    data: {"type":"response.output_item.done","output_index":0,"item":{"type":"reasoning","id":"r_1"}}

    data: {"type":"response.output_item.added","output_index":1,"item":{"type":"message","role":"assistant","content":[]}}

    data: {"type":"response.output_text.delta","output_index":1,"content_index":0,"delta":"answer"}

    data: {"type":"response.output_item.done","output_index":1,"item":{"type":"message"}}

    data: {"type":"response.completed","response":{"id":"resp_5","status":"completed","usage":{"input_tokens":20,"output_tokens":10},"output":[{"type":"reasoning","id":"r_1","encrypted_content":"enc-blob","summary":[]},{"type":"message"}]}}

    """

    @Test("backfills reasoning signature from response.completed output")
    func reasoningSignatureBackfill() async throws {
        let client = StubSSEClient(body: Self.reasoningBackfillSSE)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        let s = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "think"))]),
            options: StreamOptions(reasoning: .high)
        )
        for await _ in s {}
        let result = await s.result()
        guard case .thinking(let th) = result.content.first else {
            Issue.record("expected thinking first")
            return
        }
        let signature = try #require(th.thinkingSignature)
        let item = try JSONSerialization.jsonObject(
            with: Data(signature.utf8)
        ) as? [String: Any]
        #expect(item?["type"] as? String == "reasoning")
        #expect(item?["encrypted_content"] as? String == "enc-blob")
        #expect(item?["id"] as? String == "r_1")
    }

    @Test("a signature that already has encrypted content is not overwritten")
    func reasoningSignatureNotOverwritten() async throws {
        // output_item.done carries encrypted content; response.completed
        // carries a different blob that must not clobber the original.
        let sse = """
        data: {"type":"response.created","response":{"id":"resp_6","status":"in_progress"}}

        data: {"type":"response.output_item.added","output_index":0,"item":{"type":"reasoning","id":"r_1"}}

        data: {"type":"response.output_item.done","output_index":0,"item":{"type":"reasoning","id":"r_1","encrypted_content":"original"}}

        data: {"type":"response.completed","response":{"id":"resp_6","status":"completed","usage":{"input_tokens":1,"output_tokens":1},"output":[{"type":"reasoning","id":"r_1","encrypted_content":"stale"}]}}

        """
        let client = StubSSEClient(body: sse)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        let s = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "think"))]),
            options: StreamOptions(reasoning: .high)
        )
        for await _ in s {}
        let result = await s.result()
        guard case .thinking(let th) = result.content.first else {
            Issue.record("expected thinking first")
            return
        }
        #expect(th.thinkingSignature?.contains("original") == true)
        #expect(th.thinkingSignature?.contains("stale") != true)
    }

    @Test("response.incomplete backfills encrypted_content from response.output")
    func responseIncompleteBackfillsEncryptedContent() async throws {
        let sse = """
        data: {"type":"response.output_item.added","output_index":0,"item":{"type":"reasoning","id":"r_inc"}}

        data: {"type":"response.reasoning_summary_text.delta","output_index":0,"delta":"halfway"}

        data: {"type":"response.output_item.done","output_index":0,"item":{"type":"reasoning","id":"r_inc"}}

        data: {"type":"response.incomplete","response":{"id":"resp_inc","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"usage":{"input_tokens":10,"output_tokens":5},"output":[{"type":"reasoning","id":"r_inc","encrypted_content":"enc_incomplete_payload"}]}}

        """
        let client = StubSSEClient(body: sse)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        let result = await provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "think"))]),
            options: StreamOptions(reasoning: .high)
        ).result()
        #expect(result.stopReason == .length)
        guard case .thinking(let th) = result.content.first else {
            Issue.record("expected thinking first")
            return
        }
        #expect(th.thinkingSignature?.contains("enc_incomplete_payload") == true)
    }

    @Test("resolved auth can select custom API key header")
    func resolvedAuthCustomAPIKeyHeader() async throws {
        let client = StubSSEClient(body: Self.textSSE)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "sk-default")
        _ = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: StreamOptions(
                apiKey: "sk-ignored",
                resolvedAuth: ResolvedProviderAuth(
                    token: "azure-key",
                    scheme: .apiKeyHeader(name: "api-key"),
                    headers: ["x-ms-client-request-id": "req-1"]
                )
            )
        )
        try? await Task.sleep(nanoseconds: 300_000_000)
        let headers = client.lastRequest?.headers ?? [:]
        #expect(headers["authorization"] == nil)
        #expect(headers["api-key"] == "azure-key")
        #expect(headers["x-ms-client-request-id"] == "req-1")
    }

    @Test("encodes system prompt as leading developer input message + tools, omitting top-level instructions")
    func bodyEncoding() async throws {
        let client = StubSSEClient(body: Self.textSSE)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        _ = provider.stream(
            model: Self.model,
            context: Context(
                systemPrompt: "Be concise.",
                messages: [.user(UserMessage(text: "hi"))],
                tools: [Tool(
                    name: "calc",
                    description: "arith",
                    parameters: ["type": "object", "properties": ["a": ["type": "number"]]]
                )]
            ),
            options: StreamOptions(
                reasoning: .medium,
                toolChoice: .required,
                parallelToolCalls: false
            )
        )
        try? await Task.sleep(nanoseconds: 300_000_000)
        let body = client.lastRequest?.body ?? Data()
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        #expect(json?["instructions"] == nil)
        #expect(json?["parallel_tool_calls"] as? Bool == false)
        #expect(json?["tool_choice"] as? String == "required")
        let reasoning = json?["reasoning"] as? [String: Any]
        #expect(reasoning?["effort"] as? String == "medium")
        // store defaults to false (pi parity), and reasoning requests opt into
        // encrypted-reasoning round-tripping.
        #expect(json?["store"] as? Bool == false)
        #expect(json?["include"] as? [String] == ["reasoning.encrypted_content"])
        let input = try #require(json?["input"] as? [[String: Any]])
        #expect(input.count == 2)
        #expect(input[0]["type"] as? String == "message")
        #expect(input[0]["role"] as? String == "developer")
        let devContent = try #require(input[0]["content"] as? [[String: Any]])
        #expect(devContent.first?["type"] as? String == "input_text")
        #expect(devContent.first?["text"] as? String == "Be concise.")
        #expect(input[1]["type"] as? String == "message")
        #expect(input[1]["role"] as? String == "user")
        let tools = json?["tools"] as? [[String: Any]]
        #expect(tools?.first?["type"] as? String == "function")
        #expect(tools?.first?["name"] as? String == "calc")
        #expect(tools?.first?["strict"] == nil)
    }

    @Test("system prompt role uses developer on Codex/reasoning models and system when non-reasoning or developer role unsupported")
    func systemPromptRoleAndCachePlacement() async throws {
        func sentPayload(for model: Model, systemPrompt: String?) async throws -> [String: Any] {
            let client = StubSSEClient(body: Self.textSSE)
            let provider = OpenAIResponsesProvider(
                api: model.api,
                client: client,
                webSocketClient: nil,
                defaultAPIKey: "k"
            )
            let stream = provider.stream(
                model: model,
                context: Context(
                    systemPrompt: systemPrompt,
                    messages: [.user(UserMessage(text: "hello"))]
                ),
                options: nil
            )
            for await _ in stream {}
            let body = try #require(client.lastRequest?.body)
            return try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        }

        // ChatGPT Codex (including GPT-6.2 Sol) puts systemPrompt in input[0] as developer, never top-level instructions.
        let codex = Model(
            id: "gpt-6.2-sol",
            name: "GPT-6.2 Sol",
            api: "chatgpt-codex",
            provider: "chatgpt-codex",
            baseURL: "https://chatgpt.com",
            reasoning: true,
            input: [.text, .image],
            contextWindow: 500_000,
            maxTokens: 0
        )
        let codexJSON = try await sentPayload(for: codex, systemPrompt: "Stable agent prompt.")
        #expect(codexJSON["instructions"] == nil)
        let codexInput = try #require(codexJSON["input"] as? [[String: Any]])
        #expect(codexInput.count == 2)
        #expect(codexInput[0]["role"] as? String == "developer")
        #expect((codexInput[0]["content"] as? [[String: Any]])?.first?["text"] as? String == "Stable agent prompt.")
        #expect(codexInput[1]["role"] as? String == "user")

        // Non-reasoning model uses role: system in input[0].
        var nonReasoning = Self.model
        nonReasoning.reasoning = false
        let nonReasoningJSON = try await sentPayload(for: nonReasoning, systemPrompt: "System rule.")
        #expect(nonReasoningJSON["instructions"] == nil)
        let nonReasoningInput = try #require(nonReasoningJSON["input"] as? [[String: Any]])
        #expect(nonReasoningInput.count == 2)
        #expect(nonReasoningInput[0]["role"] as? String == "system")

        // Reasoning model with supportsDeveloperRole == false also uses role: system.
        var noDevRole = Self.model
        var noDevCompat = ModelCompat()
        noDevCompat.supportsDeveloperRole = false
        noDevRole.compat = noDevCompat
        let noDevRoleJSON = try await sentPayload(for: noDevRole, systemPrompt: "System rule.")
        #expect(noDevRoleJSON["instructions"] == nil)
        let noDevRoleInput = try #require(noDevRoleJSON["input"] as? [[String: Any]])
        #expect(noDevRoleInput.count == 2)
        #expect(noDevRoleInput[0]["role"] as? String == "system")

        // Empty or nil systemPrompt emits no leading developer/system item and no instructions key.
        for empty in [nil, ""] as [String?] {
            let emptyJSON = try await sentPayload(for: codex, systemPrompt: empty)
            #expect(emptyJSON["instructions"] == nil)
            let emptyInput = try #require(emptyJSON["input"] as? [[String: Any]])
            #expect(emptyInput.count == 1)
            #expect(emptyInput[0]["role"] as? String == "user")
        }
    }

    @Test("WebSocket incremental follow-up preserves leading developer system prompt in prefix")
    func webSocketIncrementalWithSystemPrompt() async throws {
        let first = Self.textSSE
        let second = Self.textSSE.replacingOccurrences(of: "resp_1", with: "resp_2")
        let connection = StubWebSocketConnection(batches: [
            Self.webSocketMessages(from: first),
            Self.webSocketMessages(from: second),
        ])
        let ws = StubWebSocketClient(connection: connection)
        let provider = OpenAIResponsesProvider(
            api: "chatgpt-codex",
            client: StubSSEClient(body: ""),
            webSocketClient: ws,
            defaultAPIKey: "k"
        )
        let codex = Model(
            id: "gpt-6.2-sol",
            name: "GPT-6.2 Sol",
            api: "chatgpt-codex",
            provider: "chatgpt-codex",
            baseURL: "https://chatgpt.com",
            reasoning: true
        )

        let s1 = provider.stream(
            model: codex,
            context: Context(systemPrompt: "Stable instructions.", messages: [.user(UserMessage(text: "hi"))]),
            options: StreamOptions(sessionId: "ws-sys-inc")
        )
        for await _ in s1 {}
        let r1 = await s1.result()

        let s2 = provider.stream(
            model: codex,
            context: Context(
                systemPrompt: "Stable instructions.",
                messages: [
                    .user(UserMessage(text: "hi")),
                    .assistant(r1),
                    .user(UserMessage(text: "again")),
                ]
            ),
            options: StreamOptions(sessionId: "ws-sys-inc")
        )
        for await _ in s2 {}
        _ = await s2.result()

        let p1 = try Self.jsonObject(connection.sentTexts[0])
        #expect(p1["instructions"] == nil)
        let input1 = try #require(p1["input"] as? [[String: Any]])
        #expect(input1.count == 2)
        #expect(input1[0]["role"] as? String == "developer")
        #expect(input1[1]["role"] as? String == "user")

        let p2 = try Self.jsonObject(connection.sentTexts[1])
        #expect(p2["instructions"] == nil)
        #expect(p2["previous_response_id"] as? String == "resp_1")
        let input2 = try #require(p2["input"] as? [[String: Any]])
        #expect(input2.count == 1)
        #expect(input2[0]["role"] as? String == "user")
    }

    @Test("Function tools send strict: false when supportsStrictMode is true or on Azure/Codex, and omit it otherwise")
    func functionToolStrictMode() async throws {
        let tool = Tool(
            name: "update_group",
            description: "edit group chat",
            parameters: [
                "type": "object",
                "properties": [
                    "channel_id": ["type": "string"],
                    "title": ["type": "string"],
                    "description": ["type": "string"],
                ],
                "required": ["channel_id"],
            ]
        )

        func sentTool(for model: Model) async throws -> [String: Any] {
            let client = StubSSEClient(body: Self.textSSE)
            let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
            _ = provider.stream(
                model: model,
                context: Context(messages: [.user(UserMessage(text: "rename"))], tools: [tool]),
                options: nil
            )
            for _ in 0..<200 where client.lastRequest == nil {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            let body = try #require(client.lastRequest?.body)
            let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            let tools = try #require(json["tools"] as? [[String: Any]])
            return try #require(tools.first)
        }

        // Bundled catalog models that declare supportsStrictMode: true (OpenAI,
        // Copilot, Cloudflare AI Gateway) emit strict: false.
        let catalogOpenAI = try #require(ModelsCatalog.model(provider: "openai", id: "gpt-5.4"))
        let catalogCopilot = try #require(
            ModelsCatalog.models(for: "github-copilot").first { $0.api == "openai-responses" }
        )
        let catalogCloudflare = try #require(
            ModelsCatalog.models(for: "cloudflare-ai-gateway").first { $0.api == "openai-responses" }
        )

        // Azure and Codex default to strict: false even when compat is unset (matching pi).
        var azure = Self.model
        azure.api = "azure-openai-responses"
        azure.provider = "azure"

        var codex = Self.model
        codex.api = "chatgpt-codex"
        codex.provider = "chatgpt-codex"

        var codexCatalogAPI = Self.model
        codexCatalogAPI.api = "openai-codex-responses"
        codexCatalogAPI.provider = "openai-codex"

        for model in [catalogOpenAI, catalogCopilot, catalogCloudflare, azure, codex, codexCatalogAPI] {
            let encoded = try await sentTool(for: model)
            #expect(encoded["strict"] as? Bool == false, "expected strict: false for \(model.provider)/\(model.api)")
        }

        // Responses models without supportsStrictMode (xAI, Meta, OpenCode, bare custom relays)
        // omit `strict` (matching pi's openai-responses default).
        let catalogXai = try #require(ModelsCatalog.models(for: "xai").first { $0.api == "openai-responses" })
        let catalogMeta = try #require(ModelsCatalog.models(for: "meta").first { $0.api == "openai-responses" })
        let catalogOpenCode = try #require(ModelsCatalog.models(for: "opencode").first { $0.api == "openai-responses" })
        var customRelay = Self.model
        customRelay.provider = "custom-relay"
        customRelay.baseURL = "https://relay.example.com/v1"

        for model in [Self.model, catalogXai, catalogMeta, catalogOpenCode, customRelay] {
            let encoded = try await sentTool(for: model)
            #expect(encoded["strict"] == nil, "expected omitted strict for \(model.provider)/\(model.api)")
        }

        // Explicit compat overrides win in both directions.
        var relayOptIn = customRelay
        var optInCompat = ModelCompat()
        optInCompat.supportsStrictMode = true
        relayOptIn.compat = optInCompat
        #expect(try await sentTool(for: relayOptIn)["strict"] as? Bool == false)

        var codexOptOut = codex
        var optOutCompat = ModelCompat()
        optOutCompat.supportsStrictMode = false
        codexOptOut.compat = optOutCompat
        #expect(try await sentTool(for: codexOptOut)["strict"] == nil)

        // Mid-conversation tool additions (both additional_tools and tool_search_output)
        // follow the same strictness rule.
        let system = SystemMessage(toolsAdded: [tool])
        for (flag, itemType) in [(\ModelCompat.supportsAdditionalTools, "additional_tools"), (\.supportsToolSearch, "tool_search_output")] {
            var enabled = catalogOpenAI
            var enabledCompat = enabled.compat ?? ModelCompat()
            enabledCompat[keyPath: flag] = true
            enabled.compat = enabledCompat
            let enabledItems = OpenAIResponsesProvider.encodeToolAdditions(system, model: enabled, seed: "s")
            let enabledItem = try #require(
                enabledItems.compactMap { anyFromJSONValue($0) as? [String: Any] }
                    .first { $0["type"] as? String == itemType }
            )
            let enabledAdded = try #require((enabledItem["tools"] as? [[String: Any]])?.first)
            #expect(enabledAdded["strict"] as? Bool == false)

            var disabled = enabled
            disabled.compat?.supportsStrictMode = false
            let disabledItems = OpenAIResponsesProvider.encodeToolAdditions(system, model: disabled, seed: "s")
            let disabledItem = try #require(
                disabledItems.compactMap { anyFromJSONValue($0) as? [String: Any] }
                    .first { $0["type"] as? String == itemType }
            )
            let disabledAdded = try #require((disabledItem["tools"] as? [[String: Any]])?.first)
            #expect(disabledAdded["strict"] == nil)
        }
    }

    // ChatGPT's Codex backend refuses `"metadata": {}` as an unsupported
    // parameter; an empty dictionary says nothing, so it is never sent.
    @Test("metadata is sent only when it has entries", arguments: [false, true])
    func metadataEncoding(hasMetadata: Bool) async throws {
        let client = StubSSEClient(body: Self.textSSE)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        let metadata: [String: JSONValue] = hasMetadata ? ["user": "u-1"] : [:]
        _ = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: StreamOptions(metadata: metadata)
        )
        for _ in 0..<200 where client.lastRequest == nil {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let body = try #require(client.lastRequest?.body)
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        #expect((json?["metadata"] as? [String: String]) == (hasMetadata ? ["user": "u-1"] : nil))
    }

    @Test("OpenRouter Responses omits the automatic output cap and honors an explicit cap")
    func openRouterOutputCapPolicy() async throws {
        var model = Self.model
        model.provider = "openrouter"
        model.baseURL = "https://openrouter.ai/api/v1"
        model.maxTokens = 128_000

        let automaticClient = StubSSEClient(body: Self.textSSE)
        let automaticProvider = OpenAIResponsesProvider(
            client: automaticClient,
            webSocketClient: nil,
            defaultAPIKey: "k"
        )
        let automaticStream = automaticProvider.stream(
            model: model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: nil
        )
        _ = await automaticStream.result()
        let automatic = try #require(
            JSONSerialization.jsonObject(
                with: automaticClient.lastRequest?.body ?? Data()
            ) as? [String: Any]
        )
        #expect(automatic["max_output_tokens"] == nil)

        let explicitClient = StubSSEClient(body: Self.textSSE)
        let explicitProvider = OpenAIResponsesProvider(
            client: explicitClient,
            webSocketClient: nil,
            defaultAPIKey: "k"
        )
        let explicitStream = explicitProvider.stream(
            model: model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: StreamOptions(maxTokens: 8_192)
        )
        _ = await explicitStream.result()
        let explicit = try #require(
            JSONSerialization.jsonObject(
                with: explicitClient.lastRequest?.body ?? Data()
            ) as? [String: Any]
        )
        #expect(explicit["max_output_tokens"] as? Int == 8_192)
    }

    @Test("emits disabled reasoning effort=off when no reasoning requested and off not null")
    func disabledReasoningBranch() async throws {
        let client = StubSSEClient(body: Self.textSSE)
        var model = Self.model
        model.thinkingLevelMap = ["off": "none"]
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        _ = provider.stream(
            model: model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: nil
        )
        try? await Task.sleep(nanoseconds: 300_000_000)
        let json = try JSONSerialization.jsonObject(with: client.lastRequest?.body ?? Data()) as? [String: Any]
        let reasoning = json?["reasoning"] as? [String: Any]
        #expect(reasoning?["effort"] as? String == "none")
        #expect(reasoning?["summary"] == nil)
        #expect(json?["include"] == nil)
    }

    @Test("omits reasoning entirely when off is explicitly null")
    func disabledReasoningSuppressedWhenOffNull() async throws {
        let client = StubSSEClient(body: Self.textSSE)
        var model = Self.model
        model.thinkingLevelMap = ["off": nil]
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        _ = provider.stream(
            model: model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: nil
        )
        try? await Task.sleep(nanoseconds: 300_000_000)
        let json = try JSONSerialization.jsonObject(with: client.lastRequest?.body ?? Data()) as? [String: Any]
        #expect(json?["reasoning"] == nil)
    }

    @Test("reasoningSummary=detailed is sent through")
    func reasoningSummaryDetailed() async throws {
        let client = StubSSEClient(body: Self.textSSE)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        _ = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: StreamOptions(reasoning: .high, reasoningSummary: .detailed)
        )
        try? await Task.sleep(nanoseconds: 300_000_000)
        let json = try JSONSerialization.jsonObject(with: client.lastRequest?.body ?? Data()) as? [String: Any]
        let r = json?["reasoning"] as? [String: Any]
        #expect(r?["effort"] as? String == "high")
        #expect(r?["summary"] as? String == "detailed")
    }

    @Test("reasoningSummary=.omit drops summary key; effort defaults to medium when only summary set")
    func reasoningSummaryOmitAndDefaultEffort() async throws {
        let client = StubSSEClient(body: Self.textSSE)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        _ = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: StreamOptions(reasoningSummary: .omit)
        )
        try? await Task.sleep(nanoseconds: 300_000_000)
        let json = try JSONSerialization.jsonObject(with: client.lastRequest?.body ?? Data()) as? [String: Any]
        let r = json?["reasoning"] as? [String: Any]
        #expect(r?["effort"] as? String == "medium")
        #expect(r?["summary"] == nil)
        #expect(json?["include"] as? [String] == ["reasoning.encrypted_content"])
    }

    // MARK: - compat.reasoningSummaryDefault (omp #20804)

    /// A row of the bundled catalog, read past any runtime registration
    /// another test may hold for the same provider.
    private static func bundledRow(provider: String, id: String) throws -> Model {
        try #require(ModelsCatalog.bundledAll.first { $0.provider == provider && $0.id == id })
    }

    /// The request body a bundled catalog row sends through the route its
    /// provider registers: Copilot's login set for `github-copilot`, a plain
    /// Responses provider otherwise.
    private static func catalogRequestBody(
        provider providerName: String,
        id: String,
        options: StreamOptions
    ) async throws -> [String: Any] {
        let model = try bundledRow(provider: providerName, id: id)
        let client = StubSSEClient(body: textSSE)
        let provider: any APIProvider
        if providerName == "github-copilot" {
            provider = try #require(
                ProviderVariants.githubCopilotProviders(client: client).first { $0.api == model.api }
            )
        } else {
            provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        }
        _ = await provider.stream(
            model: model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: options
        ).result()
        return try #require(
            JSONSerialization.jsonObject(with: client.lastRequest?.body ?? Data()) as? [String: Any]
        )
    }

    private static func summaryOnWire(
        provider: String,
        id: String,
        summary: ReasoningSummary? = nil
    ) async throws -> String? {
        let body = try await catalogRequestBody(
            provider: provider,
            id: id,
            options: StreamOptions(
                apiKey: "tid_session",
                transport: .sse,
                reasoning: .high,
                reasoningSummary: summary
            )
        )
        let reasoning = try #require(body["reasoning"] as? [String: Any])
        #expect(reasoning["effort"] as? String == "high")
        return reasoning["summary"] as? String
    }

    @Test("Copilot gpt-6.2-sol sends summary detailed when the caller names no level")
    func copilotSolDefaultsToDetailedSummary() async throws {
        let row = try Self.bundledRow(provider: "github-copilot", id: "gpt-6.2-sol")
        #expect(row.compat?.reasoningSummaryDefault == .detailed)
        let summary = try await Self.summaryOnWire(provider: "github-copilot", id: "gpt-6.2-sol")
        #expect(summary == "detailed")
    }

    @Test("An explicit summary level, or an explicit omission, wins over the model's default")
    func explicitSummaryWinsOverCompatDefault() async throws {
        let concise = try await Self.summaryOnWire(provider: "github-copilot", id: "gpt-6.2-sol", summary: .concise)
        #expect(concise == "concise")
        let auto = try await Self.summaryOnWire(provider: "github-copilot", id: "gpt-6.2-sol", summary: .auto)
        #expect(auto == "auto")
        let omitted = try await Self.summaryOnWire(provider: "github-copilot", id: "gpt-6.2-sol", summary: .omit)
        #expect(omitted == nil)
    }

    @Test("Copilot models the default was not verified on, and Sol on other hosts, keep summary auto")
    func summaryDefaultStaysOnCopilotSol() async throws {
        let astra = try await Self.summaryOnWire(provider: "github-copilot", id: "gpt-6.2-astra")
        #expect(astra == "auto")
        let openAISol = try await Self.summaryOnWire(provider: "openai", id: "gpt-6.2-sol")
        #expect(openAISol == "auto")
        let withDefault = ModelsCatalog.bundledAll.filter { $0.compat?.reasoningSummaryDefault != nil }
        #expect(withDefault.map { "\($0.provider)/\($0.id)" } == ["github-copilot/gpt-6.2-sol"])
    }

    @Test("The summary default does not turn reasoning on by itself")
    func summaryDefaultNeedsReasoningEngaged() async throws {
        let body = try await Self.catalogRequestBody(
            provider: "github-copilot",
            id: "gpt-6.2-sol",
            options: StreamOptions(apiKey: "tid_session", transport: .sse)
        )
        #expect(body["reasoning"] == nil)
        #expect(body["include"] == nil)
    }

    @Test("compat.reasoningSummaryDefault decodes from a catalog compat block")
    func reasoningSummaryDefaultDecodes() throws {
        let compat = try JSONDecoder().decode(
            ModelCompat.self,
            from: Data(#"{"reasoningSummaryDefault":"concise","supportsStrictMode":true}"#.utf8)
        )
        #expect(compat.reasoningSummaryDefault == .concise)
        #expect(compat.supportsStrictMode == true)
        let empty = try JSONDecoder().decode(ModelCompat.self, from: Data("{}".utf8))
        #expect(empty.reasoningSummaryDefault == nil)
    }

    @Test("service_tier=flex is passed through in the request body")
    func serviceTierFlexPassthrough() async throws {
        let client = StubSSEClient(body: Self.textSSE)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        _ = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: StreamOptions(serviceTier: .flex)
        )
        try? await Task.sleep(nanoseconds: 300_000_000)
        let json = try JSONSerialization.jsonObject(with: client.lastRequest?.body ?? Data()) as? [String: Any]
        #expect(json?["service_tier"] as? String == "flex")
    }

    @Test("service_tier absent by default")
    func serviceTierDefaultAbsent() async throws {
        let client = StubSSEClient(body: Self.textSSE)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        _ = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: nil
        )
        try? await Task.sleep(nanoseconds: 300_000_000)
        let json = try JSONSerialization.jsonObject(with: client.lastRequest?.body ?? Data()) as? [String: Any]
        #expect(json?["service_tier"] == nil)
    }

    @Test("prompt_cache_key is clamped to 64 chars")
    func cacheKeyClamped() async throws {
        let client = StubSSEClient(body: Self.textSSE)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        let longId = String(repeating: "x", count: 100)
        _ = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: StreamOptions(sessionId: longId)
        )
        try? await Task.sleep(nanoseconds: 300_000_000)
        let body = client.lastRequest?.body ?? Data()
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        #expect((json?["prompt_cache_key"] as? String)?.count == 64)
    }

    @Test("ChatGPT Codex never gets a temperature, 24h retention or a tier other than priority")
    func codexDropsRefusedFields() async throws {
        var codex = Self.model
        codex.api = "chatgpt-codex"
        func body(_ model: Model, _ options: StreamOptions) async throws -> [String: Any]? {
            let client = StubSSEClient(body: Self.textSSE)
            let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
            _ = provider.stream(
                model: model, context: Context(messages: [.user(UserMessage(text: "hi"))]), options: options
            )
            try? await Task.sleep(nanoseconds: 300_000_000)
            return try JSONSerialization.jsonObject(with: client.lastRequest?.body ?? Data()) as? [String: Any]
        }
        let refused = StreamOptions(temperature: 0.5, cacheRetention: .long, sessionId: "s", serviceTier: .flex)
        let sent = try await body(codex, refused)
        #expect(sent?["temperature"] == nil)
        #expect(sent?["prompt_cache_retention"] == nil)
        #expect(sent?["service_tier"] == nil)
        #expect(sent?["prompt_cache_key"] as? String == "s")
        #expect(try await body(codex, StreamOptions(serviceTier: .priority))?["service_tier"] as? String == "priority")
        // The public API still takes all three.
        let openai = try await body(Self.model, refused)
        #expect(openai?["temperature"] as? Double == 0.5)
        #expect(openai?["prompt_cache_retention"] as? String == "24h")
        #expect(openai?["service_tier"] as? String == "flex")
    }

    @Test("ChatGPT Codex carries a tier only when the model lists it")
    func codexSendsListedTiersOnly() {
        func codex(_ tiers: [ServiceTier]?) -> Model {
            var model = Self.model
            model.api = "chatgpt-codex"
            if let tiers {
                var compat = ModelCompat()
                compat.serviceTiers = tiers
                model.compat = compat
            }
            return model
        }
        let tier = OpenAIResponsesProvider.requestServiceTier
        let fastest = codex([.priority, .ultrafast])
        #expect(tier(.ultrafast, fastest) == .ultrafast)
        #expect(tier(.priority, fastest) == .priority)
        #expect(tier(.flex, fastest) == nil)
        #expect(tier(nil, fastest) == nil)
        // An unlisted tier would run at standard speed, so none is sent.
        #expect(tier(.ultrafast, codex([.priority])) == nil)
        #expect(tier(.priority, codex([])) == nil)
        // A model with no list keeps the earlier rule: priority only.
        #expect(tier(.priority, codex(nil)) == .priority)
        #expect(tier(.ultrafast, codex(nil)) == nil)
        // The public API takes whatever was asked for.
        #expect(tier(.ultrafast, Self.model) == .ultrafast)
    }

    @Test("a call id over 64 characters is hashed the same on the call and its output")
    func longCallIdBounded() async throws {
        let client = StubSSEClient(body: Self.textSSE)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        let foreign = "toolu_" + String(repeating: "a", count: 90)
        let assistant = AssistantMessage(
            content: [.toolCall(ToolCall(id: foreign, name: "calc", arguments: ["a": 1]))],
            api: "openai-responses", provider: "openai", model: "gpt-5", stopReason: .toolUse
        )
        _ = provider.stream(
            model: Self.model,
            context: Context(messages: [
                .user(UserMessage(text: "compute")),
                .assistant(assistant),
                .toolResult(ToolResultMessage(
                    toolCallId: foreign,
                    toolName: "calc",
                    content: [.text(TextContent(text: "1"))]
                )),
            ]),
            options: nil
        )
        try? await Task.sleep(nanoseconds: 300_000_000)
        let json = try JSONSerialization.jsonObject(with: client.lastRequest?.body ?? Data()) as? [String: Any]
        let input = json?["input"] as? [[String: Any]]
        let call = input?[1]["call_id"] as? String
        #expect(call?.count == 64)
        #expect(call == input?[2]["call_id"] as? String)
        #expect(OpenAIResponsesProvider.boundCallId("call_1") == "call_1")
    }

    @Test("represents tool_result as function_call_output in the input array")
    func toolResultEncoding() async throws {
        let client = StubSSEClient(body: Self.textSSE)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        let assistant = AssistantMessage(
            content: [.toolCall(ToolCall(id: "call_1", name: "calc", arguments: ["a": 1]))],
            api: "openai-responses",
            provider: "openai",
            model: "gpt-5",
            stopReason: .toolUse
        )
        _ = provider.stream(
            model: Self.model,
            context: Context(messages: [
                .user(UserMessage(text: "compute")),
                .assistant(assistant),
                .toolResult(ToolResultMessage(
                    toolCallId: "call_1",
                    toolName: "calc",
                    content: [.text(TextContent(text: "1"))]
                )),
            ]),
            options: nil
        )
        try? await Task.sleep(nanoseconds: 300_000_000)
        let body = client.lastRequest?.body ?? Data()
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        let input = json?["input"] as? [[String: Any]]
        #expect(input?.count == 3)
        #expect(input?[1]["type"] as? String == "function_call")
        #expect(input?[2]["type"] as? String == "function_call_output")
        #expect(input?[2]["call_id"] as? String == "call_1")
    }

    @Test("forwards tool_result images on a user message after function_call_output")
    func toolResultImageEncoding() async throws {
        let client = StubSSEClient(body: Self.textSSE)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        let assistant = AssistantMessage(
            content: [.toolCall(ToolCall(id: "call_1", name: "read", arguments: ["path": "a.png"]))],
            api: "openai-responses",
            provider: "openai",
            model: "gpt-5",
            stopReason: .toolUse
        )
        let context = Context(messages: [
            .user(UserMessage(text: "look")),
            .assistant(assistant),
            .toolResult(ToolResultMessage(
                toolCallId: "call_1",
                toolName: "read",
                content: [
                    .text(TextContent(text: "Read image file [image/png, 1x1, 3 bytes]")),
                    .image(ImageContent(data: "QUJD", mimeType: "image/png")),
                ]
            )),
        ])
        let s1 = provider.stream(model: Self.model, context: context, options: nil)
        for await _ in s1 {}
        let req = try #require(client.lastRequest?.body)
        let json = try JSONSerialization.jsonObject(with: req) as? [String: Any]
        let input = json?["input"] as? [[String: Any]]
        #expect(input?.count == 4)
        #expect(input?[2]["type"] as? String == "function_call_output")
        #expect(input?[2]["output"] as? String == "Read image file [image/png, 1x1, 3 bytes]")
        #expect(input?[3]["role"] as? String == "user")
        let parts = input?[3]["content"] as? [[String: Any]]
        #expect(parts?.count == 2)
        #expect(parts?[1]["type"] as? String == "input_image")
        #expect(parts?[1]["image_url"] as? String == "data:image/png;base64,QUJD")

        // A model without image input keeps the plain function_call_output only.
        var textOnly = Self.model
        textOnly.input = [.text]
        let s2 = provider.stream(model: textOnly, context: context, options: nil)
        for await _ in s2 {}
        let req2 = try #require(client.lastRequest?.body)
        let json2 = try JSONSerialization.jsonObject(with: req2) as? [String: Any]
        #expect((json2?["input"] as? [[String: Any]])?.count == 3)
    }

    @Test("reports upstream error event as terminal stream error")
    func providerError() async throws {
        let errorSSE = """
        data: {"type":"response.failed","response":{"status":"failed","error":{"message":"quota exceeded"}}}

        """
        let client = StubSSEClient(body: errorSSE)
        let provider = OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
        let s = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: nil
        )
        for await _ in s {}
        let result = await s.result()
        #expect(result.stopReason == .error)
        #expect(result.errorMessage == "quota exceeded")
    }

    @Test("defaults to WebSocket and sends response.create")
    func webSocketDefault() async throws {
        let http = StubSSEClient(body: Self.textSSE)
        let connection = StubWebSocketConnection(batches: [Self.webSocketMessages(from: Self.textSSE)])
        let ws = StubWebSocketClient(connection: connection)
        let provider = OpenAIResponsesProvider(client: http, webSocketClient: ws, defaultAPIKey: "k")
        let verbose = VerboseEventRecorder()

        let s = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: StreamOptions(
                sessionId: "ws-default",
                verbose: true,
                onVerbose: { event in await verbose.append(event) }
            )
        )
        for await _ in s {}
        let result = await s.result()

        #expect(result.responseId == "resp_1")
        #expect(ws.connectCount == 1)
        #expect(http.lastRequest == nil)
        #expect(ws.lastURL?.absoluteString == "wss://api.openai.com/v1/responses")
        #expect(ws.lastHeaders["Authorization"] == "Bearer k")
        #expect(ws.lastHeaders["OpenAI-Beta"] == "responses_websockets=2026-02-06")

        let payload = try Self.jsonObject(connection.sentTexts[0])
        #expect(payload["type"] as? String == "response.create")
        #expect(payload["previous_response_id"] == nil)
        let input = payload["input"] as? [[String: Any]]
        #expect(input?.count == 1)

        let messages = await verbose.messages()
        #expect(messages.contains("attempting WebSocket stream"))
        #expect(messages.contains("sent response.create"))
        #expect(messages.contains("WebSocket response completed; failure count reset"))
    }

    @Test("closeSession closes stored WebSocket connection")
    func closeSessionClosesStoredWebSocketConnection() async throws {
        let http = StubSSEClient(body: Self.textSSE)
        let connection = StubWebSocketConnection(batches: [Self.webSocketMessages(from: Self.textSSE)])
        let ws = StubWebSocketClient(connection: connection)
        let provider = OpenAIResponsesProvider(client: http, webSocketClient: ws, defaultAPIKey: "k")

        let s = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: StreamOptions(sessionId: "ws-close-session")
        )
        for await _ in s {}
        _ = await s.result()

        #expect(connection.closed == false)
        await provider.closeSession(sessionId: "ws-close-session")
        #expect(connection.closed == true)
    }

    @Test("reuses previous response id and sends only new input over WebSocket")
    func webSocketIncrementalInput() async throws {
        let first = Self.textSSE
        let second = Self.textSSE.replacingOccurrences(of: "resp_1", with: "resp_2")
        let connection = StubWebSocketConnection(batches: [
            Self.webSocketMessages(from: first),
            Self.webSocketMessages(from: second),
        ])
        let ws = StubWebSocketClient(connection: connection)
        let provider = OpenAIResponsesProvider(
            client: StubSSEClient(body: ""),
            webSocketClient: ws,
            defaultAPIKey: "k"
        )

        let firstStream = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: StreamOptions(sessionId: "ws-incremental")
        )
        for await _ in firstStream {}
        let firstResult = await firstStream.result()

        let secondStream = provider.stream(
            model: Self.model,
            context: Context(messages: [
                .user(UserMessage(text: "hi")),
                .assistant(firstResult),
                .user(UserMessage(text: "again")),
            ]),
            options: StreamOptions(sessionId: "ws-incremental")
        )
        for await _ in secondStream {}
        let secondResult = await secondStream.result()

        #expect(firstResult.responseId == "resp_1")
        #expect(secondResult.responseId == "resp_2")
        #expect(ws.connectCount == 1)
        #expect(connection.sentTexts.count == 2)

        let payload = try Self.jsonObject(connection.sentTexts[1])
        #expect(payload["previous_response_id"] as? String == "resp_1")
        let input = payload["input"] as? [[String: Any]]
        #expect(input?.count == 1)
        #expect(input?.first?["role"] as? String == "user")
        let content = input?.first?["content"] as? [[String: Any]]
        #expect(content?.first?["text"] as? String == "again")
    }

    @Test("falls back to HTTP on connect failure and disables WebSocket after the failure budget")
    func webSocketConnectFailureBudgetFallsBackToHTTP() async throws {
        let http = StubSSEClient(body: Self.textSSE)
        let ws = StubWebSocketClient(error: StubWebSocketError.connect)
        let provider = OpenAIResponsesProvider(
            client: http,
            webSocketClient: ws,
            defaultAPIKey: "k",
            maxWebSocketFailures: 2,
            webSocketEndpoints: OpenAIResponsesWebSocketEndpoints()
        )
        let options = StreamOptions(sessionId: "ws-fallback")

        let first = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: options
        )
        for await _ in first {}
        #expect(await first.result().responseId == "resp_1")
        #expect(ws.connectCount == 1)
        #expect(http.lastRequest != nil)

        let second = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "again"))]),
            options: options
        )
        for await _ in second {}
        #expect(await second.result().responseId == "resp_1")
        #expect(ws.connectCount == 2)

        let third = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "after disabled"))]),
            options: options
        )
        for await _ in third {}
        #expect(await third.result().responseId == "resp_1")
        #expect(ws.connectCount == 2)
    }

    @Test("falls back to HTTP when WebSocket receive fails before the first event")
    func webSocketReceiveFailureBeforeFirstEventFallsBackToHTTP() async throws {
        let http = StubSSEClient(body: Self.textSSE)
        let connection = StubWebSocketConnection(batches: [[]], receiveError: StubWebSocketError.receive)
        let ws = StubWebSocketClient(connection: connection)
        let provider = OpenAIResponsesProvider(
            client: http,
            webSocketClient: ws,
            defaultAPIKey: "k",
            webSocketEndpoints: OpenAIResponsesWebSocketEndpoints()
        )

        let s = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: StreamOptions(sessionId: "ws-receive-fallback")
        )
        for await _ in s {}
        let result = await s.result()

        #expect(result.responseId == "resp_1")
        #expect(ws.connectCount == 1)
        #expect(http.lastRequest != nil)
    }

    /// macOS 27.3 (CFNetwork 3896.300.31) fails a URLSession WebSocket with
    /// EPROTO on the second fragmented permessage-deflate message.
    static let webSocketProtocolError = NSError(domain: NSPOSIXErrorDomain, code: Int(EPROTO))

    @Test("EPROTO from the socket is a retryable transport failure")
    func eprotoIsTransport() {
        let failure = ProviderFailure.capture(Self.webSocketProtocolError)
        #expect(failure.category == .transport)
        #expect(failure.isRetryable)
    }

    static let responsesURL = URL(string: "wss://api.openai.com/v1/responses")!

    static let responseCreatedOnly = [
        #"{"type":"response.created","response":{"id":"resp_partial","status":"in_progress"}}"#,
    ]

    @Test("a WebSocket that breaks after response.created is asked again on a fresh WebSocket")
    func webSocketFailureAfterResponseCreatedRetriesOverWebSocket() async throws {
        let failing = (0..<2).map { _ in
            StubWebSocketConnection(batches: [Self.responseCreatedOnly], receiveError: Self.webSocketProtocolError)
        }
        let succeeding = StubWebSocketConnection(batches: [Self.webSocketMessages(from: Self.textSSE)])
        let ws = StubWebSocketClient(connections: failing + [succeeding])
        let http = StubSSEClient(body: Self.textSSE.replacingOccurrences(of: "resp_1", with: "resp_http"))
        let endpoints = OpenAIResponsesWebSocketEndpoints()
        let provider = OpenAIResponsesProvider(
            client: http,
            webSocketClient: ws,
            defaultAPIKey: "k",
            webSocketEndpoints: endpoints
        )

        let s = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: StreamOptions(sessionId: "ws-retry-after-created")
        )
        var types: [String] = []
        for await event in s { types.append(event.type) }
        let result = await s.result()

        #expect(result.stopReason == .stop)
        #expect(result.responseId == "resp_1")
        if case .text(let text) = result.content.first { #expect(text.text == "Hello, world") }
        #expect(types.filter { $0 == "text_delta" }.count == 2)
        #expect(ws.connectCount == 3)
        let failedClosed = failing.allSatisfy { $0.closed }
        #expect(failedClosed)
        // Each retry sends the whole request again, not an increment.
        let retried = try Self.jsonObject(try #require(succeeding.sentTexts.first))
        #expect(retried["previous_response_id"] == nil)
        #expect((retried["input"] as? [[String: Any]])?.count == 1)
        #expect(http.lastRequest == nil)
        #expect(endpoints.consecutiveFailures(Self.responsesURL) == 0)
        #expect(!endpoints.isUnusable(Self.responsesURL))
    }

    @Test("the third consecutive WebSocket failure retries the turn over HTTP and later turns skip WebSocket")
    func webSocketFailureBudgetDowngradesToHTTP() async throws {
        let failing = (0..<3).map { _ in
            StubWebSocketConnection(batches: [Self.responseCreatedOnly], receiveError: Self.webSocketProtocolError)
        }
        let ws = StubWebSocketClient(connections: failing)
        let http = StubSSEClient(body: Self.textSSE.replacingOccurrences(of: "resp_1", with: "resp_http"))
        let endpoints = OpenAIResponsesWebSocketEndpoints()
        let provider = OpenAIResponsesProvider(
            client: http,
            webSocketClient: ws,
            defaultAPIKey: "k",
            webSocketEndpoints: endpoints
        )

        let first = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: StreamOptions(sessionId: "ws-budget-to-http")
        )
        var types: [String] = []
        for await event in first { types.append(event.type) }
        let firstResult = await first.result()
        #expect(firstResult.stopReason == .stop)
        #expect(firstResult.responseId == "resp_http")
        if case .text(let text) = firstResult.content.first { #expect(text.text == "Hello, world") }
        #expect(types.filter { $0 == "text_delta" }.count == 2)
        #expect(types.last == "done")
        #expect(ws.connectCount == 3)
        let body = try Self.jsonObject(String(decoding: try #require(http.lastRequest?.body), as: UTF8.self))
        #expect((body["input"] as? [[String: Any]])?.count == 1)
        #expect(endpoints.isUnusable(Self.responsesURL))

        // Later turns, in any session, go straight to HTTP.
        http.lastRequest = nil
        let second = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "again"))]),
            options: StreamOptions(sessionId: "another-session")
        )
        for await _ in second {}
        #expect(await second.result().responseId == "resp_http")
        #expect(ws.connectCount == 3)
        #expect(http.lastRequest != nil)
    }

    @Test("a WebSocket failure after output settles as a retryable error and the next turn tries WebSocket again")
    func webSocketFailureAfterOutputReturnsRetryableError() async throws {
        let partial = [
            #"{"type":"response.created","response":{"id":"resp_partial","status":"in_progress"}}"#,
            #"{"type":"response.output_item.added","output_index":0,"item":{"type":"message","id":"msg_1","role":"assistant","content":[]}}"#,
            #"{"type":"response.content_part.added","output_index":0,"content_index":0,"part":{"type":"output_text","text":""}}"#,
            #"{"type":"response.output_text.delta","output_index":0,"content_index":0,"delta":"Hel"}"#,
        ]
        let failing = StubWebSocketConnection(batches: [partial], receiveError: Self.webSocketProtocolError)
        let succeeding = StubWebSocketConnection(batches: [Self.webSocketMessages(from: Self.textSSE)])
        let ws = StubWebSocketClient(connections: [failing, succeeding])
        let http = StubSSEClient(body: Self.textSSE.replacingOccurrences(of: "resp_1", with: "resp_http"))
        let endpoints = OpenAIResponsesWebSocketEndpoints()
        let provider = OpenAIResponsesProvider(
            client: http,
            webSocketClient: ws,
            defaultAPIKey: "k",
            webSocketEndpoints: endpoints
        )
        let options = StreamOptions(sessionId: "ws-fail-after-output")

        let first = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: options
        )
        for await _ in first {}
        let firstResult = await first.result()
        // Streamed text cannot be taken back inside the provider: the turn
        // settles as an error the agent loop rewinds and retries.
        #expect(firstResult.stopReason == .error)
        #expect(firstResult.errorMessage?.contains("WebSocket stream failed") == true)
        #expect(firstResult.providerFailure?.category == .transport)
        #expect(firstResult.providerFailure?.isRetryable == true)
        #expect(ws.connectCount == 1)
        #expect(http.lastRequest == nil)
        #expect(endpoints.consecutiveFailures(Self.responsesURL) == 1)
        #expect(!endpoints.isUnusable(Self.responsesURL))

        let second = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: options
        )
        for await _ in second {}
        #expect(await second.result().responseId == "resp_1")
        #expect(ws.connectCount == 2)
        #expect(http.lastRequest == nil)
        #expect(endpoints.consecutiveFailures(Self.responsesURL) == 0)
    }

    @Test("treats cancelled WebSocket receive failure as abort without disabling WebSocket")
    func cancelledWebSocketReceiveFailureIsAborted() async throws {
        let responseCreated = """
        {"type":"response.created","response":{"id":"resp_partial","status":"in_progress"}}
        """
        let cancelledConnection = StubWebSocketConnection(
            batches: [[responseCreated]],
            receiveError: StubWebSocketError.receive,
            receiveErrorDelayNanoseconds: 200_000_000
        )
        let succeedingConnection = StubWebSocketConnection(batches: [Self.webSocketMessages(from: Self.textSSE)])
        let ws = StubWebSocketClient(connections: [cancelledConnection, succeedingConnection])
        let http = StubSSEClient(body: Self.textSSE)
        let provider = OpenAIResponsesProvider(
            client: http,
            webSocketClient: ws,
            defaultAPIKey: "k",
            maxWebSocketFailures: 1
        )
        let cancellation = CancellationHandle()

        let first = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: StreamOptions(sessionId: "ws-cancel-after-event", cancellation: cancellation)
        )
        var iterator = first.makeAsyncIterator()
        let firstEvent = await iterator.next()
        #expect(firstEvent?.type == "start")
        cancellation.cancel(reason: "test")
        while await iterator.next() != nil {}
        let firstResult = await first.result()

        #expect(firstResult.stopReason == .aborted)
        #expect(firstResult.errorMessage == "Request was aborted")
        #expect(firstResult.errorMessage?.contains("WebSocket stream failed") != true)
        #expect(http.lastRequest == nil)
        #expect(ws.connectCount == 1)

        let second = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "again"))]),
            options: StreamOptions(sessionId: "ws-cancel-after-event")
        )
        for await _ in second {}
        #expect(await second.result().responseId == "resp_1")
        #expect(ws.connectCount == 2)
        #expect(http.lastRequest == nil)
    }

    @Test("returns a stream error when WebSocket closes before response.completed after events")
    func webSocketCloseAfterEventsBeforeCompletedReturnsError() async throws {
        let responseCreated = """
        {"type":"response.created","response":{"id":"resp_partial","status":"in_progress"}}
        """
        let connection = StubWebSocketConnection(batches: [[responseCreated]])
        let ws = StubWebSocketClient(connection: connection)
        let http = StubSSEClient(body: Self.textSSE)
        let provider = OpenAIResponsesProvider(client: http, webSocketClient: ws, defaultAPIKey: "k")

        let s = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: StreamOptions(sessionId: "ws-close-after-events")
        )
        for await _ in s {}
        let result = await s.result()

        #expect(result.stopReason == .error)
        #expect(result.errorMessage?.contains("closed before response.completed") == true)
        #expect(ws.connectCount == 1)
        #expect(http.lastRequest == nil)
    }

    @Test("returns an error instead of multiplexing a busy WebSocket session")
    func webSocketBusySessionReturnsError() async throws {
        let http = StubSSEClient(body: Self.textSSE.replacingOccurrences(of: "resp_1", with: "resp_http"))
        let connection = StubWebSocketConnection(
            batches: [Self.webSocketMessages(from: Self.textSSE)],
            // Long enough that the second request always meets the first
            // still in flight, even when the whole suite runs in parallel.
            firstReceiveDelayNanoseconds: 2_000_000_000
        )
        let ws = StubWebSocketClient(connection: connection)
        let provider = OpenAIResponsesProvider(client: http, webSocketClient: ws, defaultAPIKey: "k")
        let options = StreamOptions(sessionId: "ws-busy-session")

        let first = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "first"))]),
            options: options
        )
        #expect(await Self.waitUntil { connection.sentTexts.count == 1 })

        let second = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "second"))]),
            options: options
        )
        for await _ in second {}
        let secondResult = await second.result()

        for await _ in first {}
        let firstResult = await first.result()

        #expect(firstResult.responseId == "resp_1")
        #expect(secondResult.stopReason == .error)
        #expect(secondResult.errorMessage?.contains("in-flight response") == true)
        #expect(ws.connectCount == 1)
        #expect(connection.sentTexts.count == 1)
        #expect(http.lastRequest == nil)
    }

    @Test("successful WebSocket responses reset the failure budget")
    func webSocketSuccessResetsFailureBudget() async throws {
        let failingFirst = StubWebSocketConnection(batches: [[]], receiveError: StubWebSocketError.receive)
        let succeedingThenFailingSecond = StubWebSocketConnection(
            batches: [Self.webSocketMessages(from: Self.textSSE)],
            sendErrors: [nil, StubWebSocketError.send]
        )
        let succeedingFourth = StubWebSocketConnection(batches: [Self.webSocketMessages(from: Self.textSSE)])
        let ws = StubWebSocketClient(connections: [
            failingFirst,
            succeedingThenFailingSecond,
            succeedingFourth,
        ])
        let http = StubSSEClient(body: Self.textSSE)
        let provider = OpenAIResponsesProvider(
            client: http,
            webSocketClient: ws,
            defaultAPIKey: "k",
            maxWebSocketFailures: 2,
            webSocketEndpoints: OpenAIResponsesWebSocketEndpoints()
        )
        let options = StreamOptions(sessionId: "ws-budget-reset")

        let first = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "first"))]),
            options: options
        )
        for await _ in first {}
        #expect(await first.result().responseId == "resp_1")
        #expect(http.lastRequest != nil)

        let second = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "second"))]),
            options: options
        )
        for await _ in second {}
        #expect(await second.result().responseId == "resp_1")

        let third = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "third"))]),
            options: options
        )
        for await _ in third {}
        #expect(await third.result().responseId == "resp_1")

        let fourth = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "fourth"))]),
            options: options
        )
        for await _ in fourth {}
        #expect(await fourth.result().responseId == "resp_1")
        #expect(ws.connectCount == 3)
    }

    private static func webSocketMessages(from sse: String) -> [String] {
        sse.components(separatedBy: "\n\n").compactMap { block in
            let dataLines = block.split(separator: "\n").compactMap { line -> String? in
                let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard text.hasPrefix("data:") else { return nil }
                return String(text.dropFirst("data:".count)).trimmingCharacters(in: .whitespaces)
            }
            return dataLines.isEmpty ? nil : dataLines.joined(separator: "\n")
        }
    }

    private static func jsonObject(_ text: String) throws -> [String: Any] {
        let data = Data(text.utf8)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("chatgpt-codex silently retries at most once on completely empty .stop responses")
    func codexEmptyStopAutoRetry() async throws {
        let emptyStopSSE = """
        event: response.created
        data: {"type":"response.created","response":{"id":"resp_empty_1"}}

        event: response.completed
        data: {"type":"response.completed","response":{"id":"resp_empty_1","status":"completed","output":[],"usage":{"input_tokens":100,"output_tokens":0,"output_tokens_details":{"reasoning_tokens":0}}}}

        """

        var codexModel = Self.model
        codexModel.api = "chatgpt-codex"
        codexModel.provider = "chatgpt-codex"

        // 1. Empty stop on attempt 1 -> retries once silently and returns attempt 2's text.
        let recoveringClient = SequencedStubSSEClient(bodies: [emptyStopSSE, Self.textSSE])
        let recoveringProvider = OpenAIResponsesProvider(
            api: "chatgpt-codex",
            client: recoveringClient,
            webSocketClient: nil,
            defaultAPIKey: "k"
        )
        let recovered = await recoveringProvider.stream(
            model: codexModel,
            context: Context(messages: [.user(UserMessage(text: "hello"))]),
            options: nil
        ).result()
        #expect(recoveringClient.requestCount == 2)
        #expect(recovered.stopReason == .stop)
        let recoveredText = recovered.content.compactMap { block -> String? in
            if case .text(let t) = block { return t.text }
            return nil
        }.joined()
        #expect(!recoveredText.isEmpty)

        // 2. Bounded at max 1 retry: two consecutive empty stops return after 2 attempts.
        let persistentEmptyClient = SequencedStubSSEClient(bodies: [emptyStopSSE, emptyStopSSE, Self.textSSE])
        let persistentProvider = OpenAIResponsesProvider(
            api: "chatgpt-codex",
            client: persistentEmptyClient,
            webSocketClient: nil,
            defaultAPIKey: "k"
        )
        let stillEmpty = await persistentProvider.stream(
            model: codexModel,
            context: Context(messages: [.user(UserMessage(text: "hello"))]),
            options: nil
        ).result()
        #expect(persistentEmptyClient.requestCount == 2)
        #expect(stillEmpty.stopReason == .stop)
        #expect(stillEmpty.content.isEmpty)

        // 3. Non-codex model does NOT auto-retry an empty stop.
        let openaiClient = SequencedStubSSEClient(bodies: [emptyStopSSE, Self.textSSE])
        let openaiProvider = OpenAIResponsesProvider(
            api: "openai-responses",
            client: openaiClient,
            webSocketClient: nil,
            defaultAPIKey: "k"
        )
        _ = await openaiProvider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hello"))]),
            options: nil
        ).result()
        #expect(openaiClient.requestCount == 1)

        // 4. Empty text WITH reasoning tokens does NOT trigger empty-stop retry.
        let reasoningOnlySSE = """
        event: response.created
        data: {"type":"response.created","response":{"id":"resp_reason_1"}}

        event: response.completed
        data: {"type":"response.completed","response":{"id":"resp_reason_1","status":"completed","output":[],"usage":{"input_tokens":100,"output_tokens":42,"output_tokens_details":{"reasoning_tokens":42}}}}

        """
        let reasoningClient = SequencedStubSSEClient(bodies: [reasoningOnlySSE, Self.textSSE])
        let reasoningProvider = OpenAIResponsesProvider(
            api: "chatgpt-codex",
            client: reasoningClient,
            webSocketClient: nil,
            defaultAPIKey: "k"
        )
        _ = await reasoningProvider.stream(
            model: codexModel,
            context: Context(messages: [.user(UserMessage(text: "hello"))]),
            options: nil
        ).result()
        #expect(reasoningClient.requestCount == 1)
    }

    private static func waitUntil(
        timeoutNanoseconds: UInt64 = 1_000_000_000,
        _ predicate: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return predicate()
    }
}

enum StubWebSocketError: Error {
    case connect
    case receive
    case send
}

actor VerboseEventRecorder {
    private var events: [VerboseEvent] = []

    func append(_ event: VerboseEvent) {
        events.append(event)
    }

    func messages() -> [String] {
        events.map(\.message)
    }
}

final class StubWebSocketClient: WebSocketClient, @unchecked Sendable {
    private let lock = NSLock()
    private var connections: [StubWebSocketConnection]
    private let error: Error?
    private var _connectCount = 0
    private var _lastURL: URL?
    private var _lastHeaders: [String: String] = [:]

    init(connection: StubWebSocketConnection = StubWebSocketConnection(batches: []), error: Error? = nil) {
        self.connections = [connection]
        self.error = error
    }

    init(connections: [StubWebSocketConnection]) {
        self.connections = connections
        self.error = nil
    }

    var connectCount: Int { lock.withLock { _connectCount } }
    var lastURL: URL? { lock.withLock { _lastURL } }
    var lastHeaders: [String: String] { lock.withLock { _lastHeaders } }

    func connect(url: URL, headers: [String: String]) async throws -> any WebSocketConnection {
        try lock.withLock {
            _connectCount += 1
            _lastURL = url
            _lastHeaders = headers
            if let error { throw error }
            if connections.count > 1 {
                return connections.removeFirst()
            }
            return connections.first ?? StubWebSocketConnection(batches: [])
        }
    }
}

final class StubWebSocketConnection: WebSocketConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var batches: [[String]]
    private var receiveError: Error?
    private var sendErrors: [Error?]
    private var firstReceiveDelayNanoseconds: UInt64
    private var receiveErrorDelayNanoseconds: UInt64
    private var pending: [WebSocketMessage] = []
    private var _sentTexts: [String] = []
    private var _closed = false

    init(
        batches: [[String]],
        receiveError: Error? = nil,
        sendErrors: [Error?] = [],
        firstReceiveDelayNanoseconds: UInt64 = 0,
        receiveErrorDelayNanoseconds: UInt64 = 0
    ) {
        self.batches = batches
        self.receiveError = receiveError
        self.sendErrors = sendErrors
        self.firstReceiveDelayNanoseconds = firstReceiveDelayNanoseconds
        self.receiveErrorDelayNanoseconds = receiveErrorDelayNanoseconds
    }

    var sentTexts: [String] { lock.withLock { _sentTexts } }
    var closed: Bool { lock.withLock { _closed } }

    func send(_ message: WebSocketMessage) async throws {
        try lock.withLock {
            if !sendErrors.isEmpty, let error = sendErrors.removeFirst() {
                throw error
            }
            if case .text(let text) = message {
                _sentTexts.append(text)
            }
            if !batches.isEmpty {
                pending.append(contentsOf: batches.removeFirst().map(WebSocketMessage.text))
            }
        }
    }

    func receive() async throws -> WebSocketMessage? {
        let delay = lock.withLock { () -> UInt64 in
            let delay = firstReceiveDelayNanoseconds
            firstReceiveDelayNanoseconds = 0
            return delay
        }
        if delay > 0 {
            try await Task.sleep(nanoseconds: delay)
        }
        let errorDelay = lock.withLock { () -> UInt64 in
            pending.isEmpty && receiveError != nil ? receiveErrorDelayNanoseconds : 0
        }
        if errorDelay > 0 {
            try await Task.sleep(nanoseconds: errorDelay)
        }
        return try lock.withLock { () throws -> WebSocketMessage? in
            if !pending.isEmpty {
                return pending.removeFirst()
            }
            if let error = receiveError {
                receiveError = nil
                throw error
            }
            return nil
        }
    }

    func close() {
        lock.withLock { _closed = true }
    }
}

private final class SequencedStubSSEClient: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [String]
    private var _requestCount = 0

    init(bodies: [String]) {
        self.bodies = bodies
    }

    var requestCount: Int {
        lock.withLock { _requestCount }
    }

    func stream(
        url: URL,
        method: String,
        headers: [String: String],
        body requestBody: Data?,
        cancellation: CancellationHandle?
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        let nextBody: String = lock.withLock {
            _requestCount += 1
            if !bodies.isEmpty {
                return bodies.removeFirst()
            }
            return ""
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["content-type": "text/event-stream"]
        )!
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(Data(nextBody.utf8))
            continuation.finish()
        }
        return (response, stream)
    }
}
