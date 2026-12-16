import Foundation
import Testing
@testable import KWWKAI

/// Request bodies write "/" as it is, not as "\/": URLs, MIME types, data
/// URLs and base64 image data reach the provider unchanged and byte-stable.
@Suite("Request bodies keep slashes unescaped")
struct RequestBodySlashEscapingTests {
    static let url = "https://example.com/a/b"
    /// Base64 of a JPEG's first bytes; JPEG data begins with "/9j/".
    static let jpeg = "/9j/4AAQSkZJRg=="

    /// A user turn with a URL and an image, a replayed tool call whose
    /// arguments hold the URL, and its result.
    static func context(for model: Model) -> Context {
        Context(
            systemPrompt: "Answer about \(url).",
            messages: [
                .user(UserMessage(content: [
                    .text(TextContent(text: "Open \(url) </context>")),
                    .image(ImageContent(data: jpeg, mimeType: "image/jpeg")),
                ])),
                .assistant(AssistantMessage(
                    content: [.toolCall(ToolCall(
                        id: "call_1",
                        name: "fetch",
                        arguments: .object(["url": .string(url)])
                    ))],
                    api: model.api,
                    provider: model.provider,
                    model: model.id,
                    stopReason: .toolUse
                )),
                .toolResult(ToolResultMessage(
                    toolCallId: "call_1",
                    toolName: "fetch",
                    content: [.text(TextContent(text: "Fetched \(url)"))]
                )),
            ],
            tools: [Tool(
                name: "fetch",
                description: "Fetches a page such as \(url).",
                parameters: ["type": "object", "properties": ["url": ["type": "string"]]]
            )]
        )
    }

    static func sentBody(_ client: StubSSEClient) throws -> String {
        let data = try #require(client.lastRequest?.body)
        #expect((try? JSONSerialization.jsonObject(with: data)) != nil)
        return String(decoding: data, as: UTF8.self)
    }

    static func withImages(_ model: Model) -> Model {
        var copy = model
        copy.input = [.text, .image]
        return copy
    }

    @Test("OpenAI Chat Completions body and replayed tool-call arguments")
    func openAICompletions() async throws {
        let model = Self.withImages(OpenAICompletionsTests.model)
        let client = StubSSEClient(body: OpenAICompletionsTests.textSSE)
        _ = await OpenAICompletionsProvider(client: client, defaultAPIKey: "k")
            .stream(model: model, context: Self.context(for: model), options: nil)
            .result()
        let raw = try Self.sentBody(client)
        #expect(!raw.contains(#"\/"#))
        #expect(raw.contains(Self.url))
        #expect(raw.contains("data:image/jpeg;base64,\(Self.jpeg)"))
        #expect(raw.contains(#""arguments":"{\"url\":\"https://example.com/a/b\"}""#))
    }

    @Test("OpenAI Responses body and replayed tool-call arguments")
    func openAIResponses() async throws {
        let model = OpenAIResponsesTests.model
        let client = StubSSEClient(body: OpenAIResponsesTests.textSSE)
        _ = await OpenAIResponsesProvider(client: client, webSocketClient: nil, defaultAPIKey: "k")
            .stream(model: model, context: Self.context(for: model), options: nil)
            .result()
        let raw = try Self.sentBody(client)
        #expect(!raw.contains(#"\/"#))
        #expect(raw.contains("data:image/jpeg;base64,\(Self.jpeg)"))
        #expect(raw.contains(#""arguments":"{\"url\":\"https://example.com/a/b\"}""#))
    }

    @Test("Anthropic Messages body")
    func anthropic() async throws {
        let model = Self.withImages(AnthropicProviderTests.sampleModel)
        let client = StubSSEClient(body: "")
        _ = await AnthropicProvider(client: client, defaultAPIKey: "k")
            .stream(model: model, context: Self.context(for: model), options: nil)
            .result()
        let raw = try Self.sentBody(client)
        #expect(!raw.contains(#"\/"#))
        #expect(raw.contains(Self.url))
        #expect(raw.contains(#""data":"\#(Self.jpeg)""#))
        #expect(raw.contains(#""media_type":"image/jpeg""#))
    }

    @Test("Anthropic native compaction body")
    func anthropicCompaction() async throws {
        var model = Self.withImages(AnthropicProviderTests.sampleModel)
        model.id = "claude-opus-5"
        let client = StubSSEClient(body: #"{"stop_reason":"compaction","content":[{"type":"compaction","content":"summary"}]}"#)
        _ = try await AnthropicProvider(client: client, defaultAPIKey: "k").compact(
            model: model,
            context: Self.context(for: model),
            instructions: "Summarize \(Self.url).",
            options: nil
        )
        let raw = try Self.sentBody(client)
        #expect(!raw.contains(#"\/"#))
        #expect(raw.contains(Self.url))
        #expect(raw.contains(Self.jpeg))
    }

    @Test("Google Gemini body")
    func gemini() async throws {
        let model = GoogleGeminiTests.model
        let client = StubSSEClient(body: "")
        _ = await GoogleGeminiProvider(client: client, defaultAPIKey: "k")
            .stream(model: model, context: Self.context(for: model), options: nil)
            .result()
        let raw = try Self.sentBody(client)
        #expect(!raw.contains(#"\/"#))
        #expect(raw.contains(Self.url))
        #expect(raw.contains(#""data":"\#(Self.jpeg)""#))
        #expect(raw.contains(#""mimeType":"image/jpeg""#))
    }

    @Test("Google Interactions body")
    func googleInteractions() async throws {
        let model = Self.withImages(GoogleInteractionsTests.model)
        let client = StubSSEClient(body: "")
        _ = await GoogleInteractionsProvider(client: client)
            .stream(model: model, context: Self.context(for: model), options: GoogleInteractionsTests.options())
            .result()
        let raw = try Self.sentBody(client)
        #expect(!raw.contains(#"\/"#))
        #expect(raw.contains(Self.url))
        #expect(raw.contains(Self.jpeg))
    }

    @Test("Bedrock Converse body")
    func bedrock() async throws {
        let model = Self.withImages(Model(
            id: "anthropic.claude-sonnet-4-20250514-v1:0",
            name: "claude",
            api: "bedrock-converse-stream",
            provider: "amazon-bedrock",
            contextWindow: 200_000,
            maxTokens: 8192
        ))
        let client = StubSSEClient(body: "")
        _ = await BedrockProvider(
            client: client,
            region: "us-east-1",
            resolveProfileFiles: false,
            credentialsProvider: { AWSSigV4.Credentials(accessKeyId: "k", secretAccessKey: "s") }
        )
        .stream(model: model, context: Self.context(for: model), options: nil)
        .result()
        let raw = try Self.sentBody(client)
        #expect(!raw.contains(#"\/"#))
        #expect(raw.contains(Self.url))
    }

    @Test("Trae tool parameters, sent as a JSON string")
    func traeToolParameters() throws {
        let url: [String: Any] = ["type": "string", "description": "e.g. \(Self.url)"]
        let parameters: [String: Any] = ["type": "object", "properties": ["url": url]]
        let function: [String: Any] = ["name": "fetch", "parameters": parameters]
        let mended = TraeWire.mendTools([["type": "function", "function": function]])
        let sent = try #require((mended.first?["function"] as? [String: Any])?["parameters"] as? String)
        #expect(!sent.contains(#"\/"#))
        #expect(sent.contains(Self.url))
    }
}
