import Foundation
import Testing
@testable import KWWKAI

@Suite("Native Audio Content")
struct AudioContentTests {
    private static let sampleWav = Data([
        0x52, 0x49, 0x46, 0x46, 0x24, 0x00, 0x00, 0x00,
        0x57, 0x41, 0x56, 0x45, 0x66, 0x6D, 0x74, 0x20,
    ])
    private static let sampleMp3ID3 = Data([0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00])
    private static let sampleOgg = Data([0x4F, 0x67, 0x67, 0x53, 0x00, 0x02, 0x00, 0x00])
    private static let sampleFlac = Data([0x66, 0x4C, 0x61, 0x43, 0x00, 0x00, 0x00, 0x22])
    private static let sampleM4a = Data([
        0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70,
        0x4D, 0x34, 0x41, 0x20, 0x00, 0x00, 0x00, 0x00,
    ])
    private static let sampleMp4Video = Data([
        0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70,
        0x69, 0x73, 0x6F, 0x6D, 0x00, 0x00, 0x02, 0x00,
    ])

    @Test("AudioNormalizer sniffs supported formats and rejects video/empty/oversized")
    func normalizerFormats() throws {
        #expect(try AudioNormalizer.normalize(Self.sampleWav).content.mimeType == "audio/wav")
        #expect(try AudioNormalizer.normalize(Self.sampleMp3ID3).content.mimeType == "audio/mpeg")
        #expect(try AudioNormalizer.normalize(Self.sampleOgg).content.mimeType == "audio/ogg")
        #expect(try AudioNormalizer.normalize(Self.sampleFlac).content.mimeType == "audio/flac")
        #expect(try AudioNormalizer.normalize(Self.sampleM4a).content.mimeType == "audio/mp4")

        // Generic MP4 video is rejected unless declared audio.
        #expect(AudioNormalizer.detectMimeType(from: Self.sampleMp4Video) == nil)
        #expect(AudioNormalizer.detectMimeType(from: Self.sampleMp4Video, declaredMimeType: "audio/mp4") == "audio/mp4")

        #expect(throws: AudioNormalizationError.emptyData) {
            try AudioNormalizer.normalize(Data())
        }
        #expect(throws: AudioNormalizationError.sourceTooLarge(byteCount: Self.sampleWav.count, maximumBytes: 4)) {
            try AudioNormalizer.normalize(Self.sampleWav, maximumBytes: 4)
        }
        #expect(AudioNormalizer.inputAudioFormat(forMimeType: "audio/mpeg") == "mp3")
        #expect(AudioNormalizer.inputAudioFormat(forMimeType: "audio/ogg; codecs=opus") == "ogg")
        #expect(AudioNormalizer.inputAudioFormat(forMimeType: "audio/mp4") == "m4a")
    }

    @Test("UserBlock and ToolResultBlock round-trip AudioContent JSON")
    func blockCodableRoundTrip() throws {
        let audio = AudioContent(data: Self.sampleWav.base64EncodedString(), mimeType: "audio/wav")
        let userBlocks: [UserBlock] = [.text(TextContent(text: "listen")), .audio(audio)]
        let toolBlocks: [ToolResultBlock] = [.text(TextContent(text: "clip")), .audio(audio)]

        let encodedUser = try JSONEncoder().encode(userBlocks)
        let decodedUser = try JSONDecoder().decode([UserBlock].self, from: encodedUser)
        #expect(decodedUser == userBlocks)

        let encodedTool = try JSONEncoder().encode(toolBlocks)
        let decodedTool = try JSONDecoder().decode([ToolResultBlock].self, from: encodedTool)
        #expect(decodedTool == toolBlocks)
    }

    @Test("TransformMessages downgrades audio only for models without .audio input")
    func downgradeUnsupportedAudio() {
        let audio = AudioContent(data: Self.sampleWav.base64EncodedString(), mimeType: "audio/wav")
        let messages: [Message] = [
            .user(UserMessage(content: [.text(TextContent(text: "hi")), .audio(audio), .audio(audio)])),
            .toolResult(ToolResultMessage(toolCallId: "1", toolName: "read", content: [.audio(audio)])),
        ]

        let audioModel = Model(id: "google/gemini-4-neon", api: "openai-completions", provider: "openrouter", input: [.text, .image, .audio])
        let preserved = TransformMessages.downgradeUnsupportedAudio(messages, model: audioModel)
        #expect(preserved == messages)

        let textImageModel = Model(id: "anthropic/claude-opus-5-5", api: "anthropic-messages", provider: "anthropic", input: [.text, .image])
        let downgraded = TransformMessages.downgradeUnsupportedAudio(messages, model: textImageModel)
        guard case .user(let u) = downgraded[0], case .toolResult(let tr) = downgraded[1] else {
            Issue.record("unexpected message kinds")
            return
        }
        #expect(u.content == [
            .text(TextContent(text: "hi")),
            .text(TextContent(text: TransformMessages.nonAudioUserAudioPlaceholder)),
        ])
        #expect(tr.content == [
            .text(TextContent(text: TransformMessages.nonAudioToolAudioPlaceholder)),
        ])
    }

    @Test("OpenAICompletionsProvider encodes user and tool-result audio as input_audio")
    func openAICompletionsAudioEncoding() async throws {
        let audio = AudioContent(data: Self.sampleMp3ID3.base64EncodedString(), mimeType: "audio/mpeg")
        let model = Model(
            id: "google/gemini-4-neon",
            api: "openai-completions",
            provider: "openrouter",
            baseURL: "https://openrouter.ai/api/v1",
            input: [.text, .image, .audio]
        )
        let context = Context(messages: [
            .user(UserMessage(content: [.text(TextContent(text: "what is this?")), .audio(audio)])),
            .assistant(AssistantMessage(
                content: [.toolCall(ToolCall(id: "call_1", name: "read", arguments: .object([:])))],
                api: "openai-completions",
                provider: "openrouter",
                model: model.id
            )),
            .toolResult(ToolResultMessage(
                toolCallId: "call_1",
                toolName: "read",
                content: [.text(TextContent(text: "Read audio file")), .audio(audio)]
            )),
        ])
        let client = StubSSEClient(body: "data: [DONE]\n\n")
        let provider = OpenAICompletionsProvider(client: client, defaultAPIKey: "test-key")
        let stream = provider.stream(model: model, context: context, options: nil)
        _ = await stream.result()

        let requestBody = try #require(client.lastRequest?.body)
        let encoded = try #require(try JSONSerialization.jsonObject(with: requestBody) as? [String: Any])
        let messages = try #require(encoded["messages"] as? [[String: Any]])
        let userContent = try #require(messages[0]["content"] as? [[String: Any]])
        #expect(userContent.count == 2)
        #expect(userContent[1]["type"] as? String == "input_audio")
        let inputAudio = try #require(userContent[1]["input_audio"] as? [String: Any])
        #expect(inputAudio["data"] as? String == audio.data)
        #expect(inputAudio["format"] as? String == "mp3")

        // Tool result audio rides in the trailing user carrier message.
        let carrier = try #require(messages.last)
        #expect(carrier["role"] as? String == "user")
        let carrierParts = try #require(carrier["content"] as? [[String: Any]])
        #expect(carrierParts.contains { ($0["type"] as? String) == "input_audio" })
    }

    @Test("GoogleGeminiProvider encodes user and tool-result audio as inlineData")
    func googleGeminiAudioEncoding() async throws {
        let audio = AudioContent(data: Self.sampleOgg.base64EncodedString(), mimeType: "audio/ogg")
        let model = Model(
            id: "gemini-4-neon",
            api: "google-generative-ai",
            provider: "google",
            baseURL: "https://generativelanguage.googleapis.com",
            input: [.text, .image, .audio]
        )
        let context = Context(messages: [
            .user(UserMessage(content: [.text(TextContent(text: "listen")), .audio(audio)])),
            .assistant(AssistantMessage(
                content: [.toolCall(ToolCall(id: "call_1", name: "read", arguments: .object([:])))],
                api: "google-generative-ai",
                provider: "google",
                model: model.id
            )),
            .toolResult(ToolResultMessage(
                toolCallId: "call_1",
                toolName: "read",
                content: [.audio(audio)]
            )),
        ])
        let client = StubSSEClient(body: GoogleGeminiTests.textSSE)
        let provider = GoogleGeminiProvider(client: client, defaultAPIKey: "test-key")
        let stream = provider.stream(model: model, context: context, options: nil)
        _ = await stream.result()

        let requestBody = try #require(client.lastRequest?.body)
        let body = try #require(try JSONSerialization.jsonObject(with: requestBody) as? [String: Any])
        let contents = try #require(body["contents"] as? [[String: Any]])
        let userParts = try #require(contents[0]["parts"] as? [[String: Any]])
        let inlineAudio = try #require(userParts[1]["inlineData"] as? [String: Any])
        #expect(inlineAudio["mimeType"] as? String == "audio/ogg")
        #expect(inlineAudio["data"] as? String == audio.data)

        // Gemini 4 supports multimodal functionResponse.parts.
        let toolParts = try #require(contents[2]["parts"] as? [[String: Any]])
        let fnResp = try #require(toolParts[0]["functionResponse"] as? [String: Any])
        let respParts = try #require(fnResp["parts"] as? [[String: Any]])
        let toolInline = try #require(respParts[0]["inlineData"] as? [String: Any])
        #expect(toolInline["mimeType"] as? String == "audio/ogg")
    }

    @Test("ModelsCatalog marks Gemini and audio models with .audio input")
    func catalogAudioModality() {
        #expect(ModelsCatalog.model(provider: "openrouter", id: "google/gemini-4-neon")?.input.contains(.audio) == true)
        #expect(ModelsCatalog.model(provider: "openrouter", id: "google/gemini-4-carbon")?.input.contains(.audio) == true)
        #expect(ModelsCatalog.model(provider: "google", id: "gemini-4-neon")?.input.contains(.audio) == true)
        #expect(ModelsCatalog.model(provider: "openrouter", id: "openai/gpt-audio")?.input.contains(.audio) == true)
        #expect(ModelsCatalog.model(provider: "anthropic", id: "claude-opus-5-5")?.input.contains(.audio) == false)
    }
}
