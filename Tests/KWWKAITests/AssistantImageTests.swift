import Foundation
import Testing
@testable import KWWKAI

/// Images a model generates: read from Chat Completions `images` and Gemini
/// `inlineData`, kept in the transcript, and replayed as images only to
/// Gemini.
@Suite("Assistant images")
struct AssistantImageTests {
    /// A 1x1 PNG; its base64 holds a `/`.
    static let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGBgAAAABQABpfZFQAAAAABJRU5ErkJggg=="
    static let signature = "c2lnbmVkLWltYWdl"

    static let completionsModel = Model(
        id: "google/gemini-2.5-flash-image",
        api: "openai-completions",
        provider: "openrouter",
        baseURL: "https://openrouter.ai/api/v1",
        input: [.text, .image]
    )
    static let geminiModel = Model(
        id: "gemini-2.5-flash-image",
        api: "google-generative-ai",
        provider: "google",
        baseURL: "https://generativelanguage.googleapis.com",
        input: [.text, .image]
    )

    static func images(_ message: AssistantMessage) -> [ImageContent] {
        message.content.compactMap { if case .image(let i) = $0 { return i } else { return nil } }
    }

    static func texts(_ message: AssistantMessage) -> [String] {
        message.content.compactMap { if case .text(let t) = $0 { return t.text } else { return nil } }
    }

    // MARK: - Reading

    @Test("Chat Completions reads base64 images from the stream, in order")
    func completionsStreamReadsImages() async throws {
        let sse = """
        data: {"id":"gen-1","choices":[{"index":0,"delta":{"role":"assistant","content":"Here it is."}}]}

        data: {"id":"gen-1","choices":[{"index":0,"delta":{"content":"","images":[{"type":"image_url","image_url":{"url":"data:image/png;base64,\(Self.png)"},"index":0},{"type":"image_url","image_url":{"url":"https://example.com/a.png"}}]}}]}

        data: {"id":"gen-1","choices":[{"index":0,"delta":{"content":"Anything else?"}}]}

        data: {"id":"gen-1","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

        data: [DONE]

        """
        let provider = OpenAICompletionsProvider(client: StubSSEClient(body: sse), defaultAPIKey: "sk-test")
        let stream = provider.stream(
            model: Self.completionsModel,
            context: Context(messages: [.user(UserMessage(text: "Draw a dot."))]),
            options: nil
        )
        var imageEvents: [(Int, ImageContent)] = []
        for await event in stream {
            if case .image(let index, let image, let partial) = event {
                imageEvents.append((index, image))
                #expect(Self.images(partial) == [image])
            }
        }
        let result = await stream.result()

        let expected = ImageContent(data: Self.png, mimeType: "image/png")
        #expect(imageEvents.count == 1)
        #expect(imageEvents.first?.0 == 1)
        #expect(imageEvents.first?.1 == expected)
        #expect(result.stopReason == .stop)
        #expect(result.content == [
            .text(TextContent(text: "Here it is.")),
            .image(expected),
            .text(TextContent(text: "Anything else?")),
        ])
    }

    @Test(
        "Chat Completions streams an image sent with or without ;base64, or as bare base64",
        arguments: [
            "data:image/png;base64,\(AssistantImageTests.png)",
            "data:image/png,\(AssistantImageTests.png)",
            AssistantImageTests.png,
        ]
    )
    func completionsStreamReadsImageForms(url: String) async throws {
        let sse = """
        data: {"id":"gen-1","choices":[{"index":0,"delta":{"role":"assistant","content":"","images":[{"type":"image_url","image_url":{"url":"\(url)"},"index":0}]}}]}

        data: {"id":"gen-1","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

        data: [DONE]

        """
        let provider = OpenAICompletionsProvider(client: StubSSEClient(body: sse), defaultAPIKey: "sk-test")
        let stream = provider.stream(
            model: Self.completionsModel,
            context: Context(messages: [.user(UserMessage(text: "Draw a dot."))]),
            options: nil
        )
        var imageEvents = 0
        for await event in stream {
            if case .image = event { imageEvents += 1 }
        }
        let result = await stream.result()

        #expect(imageEvents == 1)
        #expect(result.stopReason == .stop)
        #expect(result.content == [.image(ImageContent(data: Self.png, mimeType: "image/png"))])
    }

    @Test("Chat Completions skips images that are not base64 and keeps the rest")
    func completionsStreamSkipsInvalidImages() async throws {
        let sse = """
        data: {"id":"gen-1","choices":[{"index":0,"delta":{"role":"assistant","content":"","images":[{"type":"image_url","image_url":{"url":"data:image/png,%89PNG%0D%0A"}},{"type":"image_url","image_url":"not base64!"},{"type":"image_url","image_url":{"url":""}},{"type":"image_url","image_url":{"url":"\(Self.png)"}}]}}]}

        data: {"id":"gen-1","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

        data: [DONE]

        """
        let provider = OpenAICompletionsProvider(client: StubSSEClient(body: sse), defaultAPIKey: "sk-test")
        let stream = provider.stream(
            model: Self.completionsModel,
            context: Context(messages: [.user(UserMessage(text: "Draw a dot."))]),
            options: nil
        )
        var imageEvents = 0
        for await event in stream {
            if case .image = event { imageEvents += 1 }
        }
        let result = await stream.result()

        #expect(imageEvents == 1)
        #expect(result.stopReason == .stop)
        #expect(result.content == [.image(ImageContent(data: Self.png, mimeType: "image/png"))])
    }

    @Test("an images entry is read from base64: a data URL with or without ;base64, or bare")
    func generatedImageEntry() {
        func entry(_ json: String) -> JSONValue {
            (try? JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))) ?? .null
        }
        // `;base64` data URLs: the payload is kept as sent.
        #expect(OpenAICompletionsProvider.generatedImage(entry(
            #"{"type":"image_url","image_url":"data:image/jpeg;base64,/9j/AA=="}"#
        )) == ImageContent(data: "/9j/AA==", mimeType: "image/jpeg"))
        #expect(OpenAICompletionsProvider.generatedImage(entry(
            #"{"type":"image_url","image_url":{"url":"data:;base64,AAAA"}}"#
        )) == ImageContent(data: "AAAA", mimeType: "image/png"))
        // Without `;base64`, and bare: base64, with whitespace and line breaks removed.
        #expect(OpenAICompletionsProvider.generatedImage(entry(
            #"{"type":"image_url","image_url":{"url":"data:image/jpeg,/9j/AA=="}}"#
        )) == ImageContent(data: "/9j/AA==", mimeType: "image/jpeg"))
        #expect(OpenAICompletionsProvider.generatedImage(entry(
            #"{"type":"image_url","image_url":"data:,AAAA"}"#
        )) == ImageContent(data: "AAAA", mimeType: "image/png"))
        #expect(OpenAICompletionsProvider.generatedImage(entry(
            #"{"type":"image_url","image_url":{"url":"/9j/AA=="}}"#
        )) == ImageContent(data: "/9j/AA==", mimeType: "image/png"))
        #expect(OpenAICompletionsProvider.generatedImage(entry(
            #"{"type":"image_url","image_url":" /9j/\r\nAA==\n"}"#
        )) == ImageContent(data: "/9j/AA==", mimeType: "image/png"))
        #expect(OpenAICompletionsProvider.generatedImage(entry(
            #"{"type":"image_url","image_url":"data:image/webp,AAAA\nAAAA"}"#
        )) == ImageContent(data: "AAAAAAAA", mimeType: "image/webp"))
        // Skipped.
        #expect(OpenAICompletionsProvider.generatedImage(entry(
            #"{"type":"image_url","image_url":{"url":"https://example.com/a.png"}}"#
        )) == nil)
        #expect(OpenAICompletionsProvider.generatedImage(entry(
            #"{"type":"image_url","image_url":{"url":"data:image/svg+xml,<svg/>"}}"#
        )) == nil)
        #expect(OpenAICompletionsProvider.generatedImage(entry(
            #"{"type":"image_url","image_url":{"url":"data:image/png,%89PNG%0D%0A"}}"#
        )) == nil)
        #expect(OpenAICompletionsProvider.generatedImage(entry(
            #"{"type":"image_url","image_url":"data:image/png,"}"#
        )) == nil)
        #expect(OpenAICompletionsProvider.generatedImage(entry(
            #"{"type":"image_url","image_url":"data:image/png;base64"}"#
        )) == nil)
        #expect(OpenAICompletionsProvider.generatedImage(entry(
            #"{"type":"image_url","image_url":"not base64!"}"#
        )) == nil)
        #expect(OpenAICompletionsProvider.generatedImage(entry(
            #"{"type":"image_url","image_url":" "}"#
        )) == nil)
        #expect(OpenAICompletionsProvider.generatedImage(entry(#"{"type":"image_url"}"#)) == nil)
    }

    @Test("Gemini reads inlineData images with their signature; drafts drawn while thinking are left out")
    func geminiStreamReadsImages() async throws {
        let sse = """
        data: {"candidates":[{"content":{"role":"model","parts":[{"text":"Here it is."}]},"index":0}]}

        data: {"candidates":[{"content":{"role":"model","parts":[{"inlineData":{"mimeType":"image/png","data":"AAAA"},"thought":true}]},"index":0}]}

        data: {"candidates":[{"content":{"role":"model","parts":[{"inlineData":{"mimeType":"image/png","data":"\(Self.png)"},"thoughtSignature":"\(Self.signature)"}]},"index":0}]}

        data: {"candidates":[{"content":{"role":"model","parts":[{"text":"Anything else?"}]},"finishReason":"STOP","index":0}]}

        """
        let provider = GoogleGeminiProvider(client: StubSSEClient(body: sse), defaultAPIKey: "k")
        let stream = provider.stream(
            model: Self.geminiModel,
            context: Context(messages: [.user(UserMessage(text: "Draw a dot."))]),
            options: nil
        )
        var imageEvents = 0
        for await event in stream {
            if case .image = event { imageEvents += 1 }
        }
        let result = await stream.result()

        #expect(imageEvents == 1)
        #expect(result.stopReason == .stop)
        #expect(result.content == [
            .text(TextContent(text: "Here it is.")),
            .image(ImageContent(data: Self.png, mimeType: "image/png", thoughtSignature: Self.signature)),
            .text(TextContent(text: "Anything else?")),
        ])
    }

    // MARK: - Storing

    @Test("an image block round-trips through Codable; older images still decode")
    func codableRoundTrip() throws {
        let message = AssistantMessage(
            content: [
                .text(TextContent(text: "Here it is.")),
                .image(ImageContent(data: Self.png, mimeType: "image/png", thoughtSignature: Self.signature)),
            ],
            api: Self.geminiModel.api,
            provider: Self.geminiModel.provider,
            model: Self.geminiModel.id
        )
        let data = try JSONEncoder().encode(message)
        #expect(try JSONDecoder().decode(AssistantMessage.self, from: data) == message)

        let block = try JSONDecoder().decode(
            AssistantBlock.self,
            from: Data(#"{"type":"image","data":"AAAA","mimeType":"image/webp"}"#.utf8)
        )
        #expect(block == .image(ImageContent(data: "AAAA", mimeType: "image/webp")))

        // A user image carries no signature and writes no key for one.
        let user = try JSONEncoder().encode(UserBlock.image(ImageContent(data: "AAAA", mimeType: "image/png")))
        #expect(!String(decoding: user, as: UTF8.self).contains("thoughtSignature"))
    }

    // MARK: - Replaying

    static func transcript(from model: Model) -> [Message] {
        [
            .user(UserMessage(text: "Draw two dots.")),
            .assistant(AssistantMessage(
                content: [
                    .text(TextContent(text: "Here they are.")),
                    .image(ImageContent(data: Self.png, mimeType: "image/png", thoughtSignature: Self.signature)),
                    .image(ImageContent(data: Self.png, mimeType: "image/png", thoughtSignature: Self.signature)),
                ],
                api: model.api,
                provider: model.provider,
                model: model.id
            )),
            .user(UserMessage(text: "Make them blue.")),
        ]
    }

    @Test("other APIs get one placeholder for a run of images")
    func downgradeCollapsesRuns() {
        let model = Model(id: "m", api: "a", provider: "p", input: [.text, .image])
        let out = TransformMessages.normalize(Self.transcript(from: Self.geminiModel), model: model)
        guard case .assistant(let a) = out[1] else {
            Issue.record("expected the assistant turn")
            return
        }
        #expect(Self.images(a).isEmpty)
        #expect(Self.texts(a) == ["Here they are.", TransformMessages.assistantImagePlaceholder])
    }

    @Test("Chat Completions replays the placeholder, not the image")
    func completionsReplaysPlaceholder() throws {
        let body = try OpenAICompletionsProvider.encodeBodyDict(
            model: Self.completionsModel,
            context: Context(messages: Self.transcript(from: Self.completionsModel)),
            options: nil
        )
        let messages = try #require(body["messages"] as? [[String: Any]])
        let assistant = try #require(messages.first { $0["role"] as? String == "assistant" })
        let content = try #require(assistant["content"] as? String)
        #expect(content.contains(TransformMessages.assistantImagePlaceholder))
        #expect(!content.contains(Self.png))
    }

    @Test("Anthropic replays the placeholder as text, not an image block")
    func anthropicReplaysPlaceholder() throws {
        let model = Model(
            id: "claude-sonnet-4-5", api: "anthropic-messages", provider: "anthropic",
            baseURL: "https://api.anthropic.com", input: [.text, .image]
        )
        let data = try AnthropicProvider.encodeBody(
            model: model,
            context: Context(messages: Self.transcript(from: Self.geminiModel)),
            options: nil
        )
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let messages = try #require(body["messages"] as? [[String: Any]])
        let assistant = try #require(messages.first { $0["role"] as? String == "assistant" })
        let blocks = try #require(assistant["content"] as? [[String: Any]])
        #expect(blocks.allSatisfy { $0["type"] as? String == "text" })
        #expect(blocks.contains { $0["text"] as? String == TransformMessages.assistantImagePlaceholder })
        #expect(!String(decoding: data, as: UTF8.self).contains(Self.png))
    }

    static func geminiModelTurn(model: Model, transcript: [Message]) async throws -> [[String: Any]] {
        let client = StubSSEClient(body: """
        data: {"candidates":[{"content":{"role":"model","parts":[{"text":"ok"}]},"finishReason":"STOP","index":0}]}

        """)
        let provider = GoogleGeminiProvider(client: client, defaultAPIKey: "k")
        _ = await provider.stream(model: model, context: Context(messages: transcript), options: nil).result()
        let data = try #require(client.lastRequest?.body)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let contents = try #require(body["contents"] as? [[String: Any]])
        let turn = try #require(contents.first { $0["role"] as? String == "model" })
        return try #require(turn["parts"] as? [[String: Any]])
    }

    @Test("Gemini replays images as model parts, signed only for the model that drew them")
    func geminiReplaysImages() async throws {
        let same = try await Self.geminiModelTurn(
            model: Self.geminiModel, transcript: Self.transcript(from: Self.geminiModel)
        )
        let sameImages = same.filter { $0["inlineData"] != nil }
        #expect(sameImages.count == 2)
        for part in sameImages {
            let inline = part["inlineData"] as? [String: Any]
            #expect(inline?["mimeType"] as? String == "image/png")
            #expect(inline?["data"] as? String == Self.png)
            #expect(part["thoughtSignature"] as? String == Self.signature)
        }

        let other = try await Self.geminiModelTurn(
            model: Self.geminiModel, transcript: Self.transcript(from: Self.completionsModel)
        )
        let otherImages = other.filter { $0["inlineData"] != nil }
        #expect(otherImages.count == 2)
        #expect(otherImages.allSatisfy { $0["thoughtSignature"] == nil })
    }

    @Test("a Gemini model without image input gets the placeholder")
    func geminiWithoutVisionGetsPlaceholder() async throws {
        var model = Self.geminiModel
        model.input = [.text]
        let parts = try await Self.geminiModelTurn(model: model, transcript: Self.transcript(from: model))
        #expect(!parts.contains { $0["inlineData"] != nil })
        #expect(parts.contains { $0["text"] as? String == TransformMessages.assistantImagePlaceholder })
    }
}
