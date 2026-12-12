import Foundation
import Testing
@testable import KWWKAI

@Suite("Google Interactions provider (Google AI Ultra plan)")
struct GoogleInteractionsTests {
    static let model = ModelsCatalog.model(provider: "google-ai-ultra", id: "gemini-4-hydrogen")!
    static let auth = ResolvedProviderAuth(token: "token", scheme: .bearer)

    static func frame(_ json: String) -> String {
        let type = (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["event_type"] as? String ?? ""
        return "event: \(type)\ndata: \(json)\n\n"
    }

    static func options(reasoning: ReasoningLevel? = nil) -> StreamOptions {
        var options = StreamOptions()
        options.resolvedAuth = auth
        options.reasoning = reasoning
        return options
    }

    @Test("turns thought, text and function_call steps into one message")
    func toolTurn() async throws {
        let body = [
            #"{"event_type":"step.start","index":0,"step":{"type":"thought"}}"#,
            #"{"event_type":"step.delta","index":0,"delta":{"type":"thought_summary","content":{"type":"text","text":"Need the file."}}}"#,
            #"{"event_type":"step.delta","index":0,"delta":{"type":"thought_signature","signature":"c2ln"}}"#,
            #"{"event_type":"step.stop","index":0}"#,
            #"{"event_type":"step.start","index":1,"step":{"type":"model_output"}}"#,
            #"{"event_type":"step.delta","index":1,"delta":{"type":"text","text":"Reading it."}}"#,
            #"{"event_type":"step.stop","index":1}"#,
            #"{"event_type":"step.start","index":2,"step":{"type":"function_call","id":"call_1","name":"read_file","arguments":{}}}"#,
            #"{"event_type":"step.delta","index":2,"delta":{"type":"arguments_delta","arguments":"{\"path\":"}}"#,
            #"{"event_type":"step.delta","index":2,"delta":{"type":"arguments_delta","arguments":"\"a.py\"}"}}"#,
            #"{"event_type":"step.stop","index":2}"#,
            #"{"event_type":"interaction.completed","interaction":{"id":"int_1","status":"requires_action","usage":{"total_tokens":184,"total_input_tokens":114,"total_cached_tokens":10,"total_output_tokens":26,"total_thought_tokens":44}}}"#,
        ].map(Self.frame).joined() + "event: done\ndata: [DONE]\n\n"
        let client = StubSSEClient(body: body)
        let s = GoogleInteractionsProvider(client: client).stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "Read a.py"))]),
            options: Self.options()
        )
        var thinking = ""
        var text = ""
        var ended: ToolCall?
        for await event in s {
            switch event {
            case .thinkingDelta(_, let d, _): thinking += d
            case .textDelta(_, let d, _): text += d
            case .toolCallEnd(_, let call, _): ended = call
            default: break
            }
        }
        let result = await s.result()
        #expect(thinking == "Need the file.")
        #expect(text == "Reading it.")
        #expect(ended?.arguments == .object(["path": "a.py"]))
        #expect(result.stopReason == .toolUse)
        #expect(result.responseId == "int_1")
        #expect(result.content == [
            .thinking(ThinkingContent(thinking: "Need the file.", thinkingSignature: "c2ln")),
            .text(TextContent(text: "Reading it.")),
            .toolCall(ToolCall(id: "call_1", name: "read_file", arguments: .object(["path": "a.py"]))),
        ])
        #expect(result.usage.input == 104)
        #expect(result.usage.cacheRead == 10)
        #expect(result.usage.output == 70)
        #expect(result.usage.reasoning == 44)
        #expect(result.usage.totalTokens == 184)

        let request = try #require(client.lastRequest)
        #expect(request.url.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions:createPerUserQuota")
        #expect(request.headers["Authorization"] == "Bearer token")
    }

    @Test("a stream that closes before interaction.completed is a retryable failure")
    func truncated() async throws {
        let body = [
            #"{"event_type":"step.start","index":0,"step":{"type":"model_output"}}"#,
            #"{"event_type":"step.delta","index":0,"delta":{"type":"text","text":"Partial"}}"#,
        ].map(Self.frame).joined()
        let s = GoogleInteractionsProvider(client: StubSSEClient(body: body)).stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: Self.options()
        )
        for await _ in s {}
        let result = await s.result()
        #expect(result.stopReason == .error)
        #expect(result.errorMessage?.contains("Google stream ended before interaction.completed") == true)
        #expect(result.failure?.isRetryable == true)
    }

    @Test("a request without credentials fails before sending")
    func noCredentials() async throws {
        let client = StubSSEClient(body: "")
        let s = GoogleInteractionsProvider(client: client).stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: nil
        )
        for await _ in s {}
        let result = await s.result()
        #expect(result.stopReason == .error)
        #expect(client.lastRequest == nil)
    }

    @Test("sends a stateless request with the nearest supported thinking level and no sampling settings")
    func request() throws {
        var options = Self.options(reasoning: .minimal)
        options.temperature = 0.5
        let root = GoogleInteractionsProvider.buildRequest(
            model: Self.model,
            context: Context(
                systemPrompt: "Be brief.",
                messages: [.user(UserMessage(text: "Hi"))],
                tools: [Tool(name: "read_file", description: "Read a file", parameters: .object(["type": "object"]))]
            ),
            options: options
        )
        #expect(root["model"] as? String == "gemini-4-hydrogen")
        #expect(root["store"] as? Bool == false)
        #expect(root["stream"] as? Bool == true)
        #expect(root["system_instruction"] as? String == "Be brief.")
        let tools = try #require(root["tools"] as? [[String: Any]])
        #expect(tools.first?["type"] as? String == "function")
        #expect(tools.first?["name"] as? String == "read_file")
        let config = try #require(root["generation_config"] as? [String: Any])
        // Gemini 4 has no "minimal"; the nearest level up is sent.
        #expect(config["thinking_level"] as? String == "low")
        #expect(config["thinking_summaries"] as? String == "auto")
        #expect(config["temperature"] == nil)
        // Reasoning off still thinks at the lowest level the model has.
        let off = GoogleInteractionsProvider.buildRequest(
            model: Self.model, context: Context(messages: [.user(UserMessage(text: "Hi"))]), options: Self.options()
        )
        #expect((off["generation_config"] as? [String: Any])?["thinking_level"] as? String == "low")
        let xhigh = GoogleInteractionsProvider.buildRequest(
            model: Self.model, context: Context(messages: [.user(UserMessage(text: "Hi"))]), options: Self.options(reasoning: .xhigh)
        )
        #expect((xhigh["generation_config"] as? [String: Any])?["thinking_level"] as? String == "xhigh")
    }

    static func history(from source: (api: String, provider: String, model: String)) -> [Message] {
        [
            .user(UserMessage(text: "Read a.py")),
            .assistant(AssistantMessage(
                content: [
                    .thinking(ThinkingContent(thinking: "Read the file first.", thinkingSignature: "c2lnbmF0dXJl")),
                    .toolCall(ToolCall(id: "call_1", name: "read_file", arguments: .object(["path": "a.py"]))),
                ],
                api: source.api, provider: source.provider, model: source.model, stopReason: .toolUse
            )),
            .toolResult(ToolResultMessage(toolCallId: "call_1", toolName: "read_file", content: [.text(TextContent(text: "x = 1"))], isError: false)),
        ]
    }

    @Test("replays the model's own signed thought before its function call")
    func replaySameModel() throws {
        let steps = GoogleInteractionsProvider.convertMessages(
            model: Self.model,
            messages: TransformMessages.normalize(
                Self.history(from: ("google-interactions", "google-ai-ultra", "gemini-4-hydrogen")), model: Self.model
            )
        )
        #expect(steps.map { $0["type"] as? String } == ["user_input", "thought", "function_call", "function_result"])
        #expect(steps[1]["signature"] as? String == "c2lnbmF0dXJl")
        #expect((steps[1]["summary"] as? [[String: Any]])?.first?["text"] as? String == "Read the file first.")
        #expect(steps[2]["id"] as? String == "call_1")
        #expect(steps[3]["call_id"] as? String == "call_1")
        #expect(steps[3]["result"] as? String == "x = 1")
    }

    @Test("marks another model's function calls with Google's skip sentinel")
    func replayOtherModel() throws {
        let steps = GoogleInteractionsProvider.convertMessages(
            model: Self.model,
            messages: TransformMessages.normalize(
                Self.history(from: ("anthropic-messages", "anthropic", "claude-opus-5-5")), model: Self.model
            )
        )
        let call = try #require(steps.firstIndex { $0["type"] as? String == "function_call" })
        #expect(steps[call - 1]["type"] as? String == "thought")
        #expect(steps[call - 1]["signature"] as? String == "skip_thought_signature_validator")
        #expect(!steps.contains { $0["signature"] as? String == "c2lnbmF0dXJl" })
    }

    @Test("an HTTP error carries Google's text and the plan's hint")
    func httpError() async throws {
        let client = StubSSEClient(body: #"{"error":{"code":403,"message":"Permission denied.","status":"PERMISSION_DENIED"}}"#, statusCode: 403)
        let s = GoogleInteractionsProvider(client: client).stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: Self.options()
        )
        for await _ in s {}
        let result = await s.result()
        #expect(result.stopReason == .error)
        #expect(result.errorMessage?.hasPrefix("403 Permission denied.") == true)
        #expect(result.errorMessage?.contains("https://ai.dev/ultra") == true)
    }
}

@Suite("Google AI Ultra plan errors")
struct GoogleInteractionsErrorsTests {
    @Test("the monthly allowance is final, keeps Google's text and says when it resets")
    func allowance() {
        let body = #"{"error":{"code":429,"message":"You've reached your monthly Google AI Ultra allowance in third-party apps.","status":"RESOURCE_EXHAUSTED"}}"#
        let now = Date(timeIntervalSince1970: 1_000_000)
        let failure = GoogleInteractionsErrors.failure(status: 429, body: body, retryAfterSeconds: 7200, modelId: "gemini-4-neon", now: now)
        #expect(failure.message == "429 You've reached your monthly Google AI Ultra allowance in third-party apps. Resets in 2h 0m. Learn more: https://ai.dev/connect")
        #expect(failure.isRetryable == false)
        #expect(failure.category == .quota)
        #expect(failure.resetsAt == 1_007_200)
    }

    @Test("an unexplained allowance violation gets kwwk's own explanation")
    func allowanceFromQuota() {
        let body = #"[{"error":{"code":429,"message":"Resource has been exhausted.","details":[{"@type":"type.googleapis.com/google.rpc.QuotaFailure","violations":[{"quotaId":"PerUserPerMonth","quotaValue":"1000"}]}]}}]"#
        let failure = GoogleInteractionsErrors.failure(status: 429, body: body, retryAfterSeconds: nil, modelId: "gemini-4-neon")
        #expect(failure.message.contains("Monthly Google AI Ultra allowance reached. Use a Gemini API key until then."))
        #expect(failure.isRetryable == false)
    }

    @Test("a per-minute limit is retried")
    func perMinute() {
        let body = #"{"error":{"code":429,"message":"Rate limit exceeded. Please retry in 20s."}}"#
        let failure = GoogleInteractionsErrors.failure(status: 429, body: body, retryAfterSeconds: 20, modelId: "gemini-4-neon")
        #expect(failure.isRetryable)
        #expect(failure.retryAfterMs == 20_000)
    }

    @Test("a model outside the plan is final and says to choose another")
    func notOnPlan() {
        let zero = #"{"error":{"code":429,"message":"Quota exceeded.","details":[{"@type":"type.googleapis.com/google.rpc.QuotaFailure","violations":[{"quotaId":"PerMinute","quotaValue":"0"}]}]}}"#
        let failure = GoogleInteractionsErrors.failure(status: 429, body: zero, retryAfterSeconds: nil, modelId: "gemini-x")
        #expect(failure.message.hasSuffix("gemini-x is not available on the Google AI Ultra plan. Choose another model."))
        #expect(failure.isRetryable == false)
        let unsupported = GoogleInteractionsErrors.failure(
            status: 400, body: #"{"error":{"message":"Model is not supported for per-user quota."}}"#,
            retryAfterSeconds: nil, modelId: "gemini-x"
        )
        #expect(unsupported.message.contains("Choose another model."))
    }

    @Test("auth failures ask to sign in again, from any body shape")
    func auth() {
        let array = #"[{"error":{"code":401,"message":"Request had invalid authentication credentials."}}]"#
        #expect(GoogleInteractionsErrors.failure(status: 401, body: array, retryAfterSeconds: nil, modelId: "m").message
            == "401 Request had invalid authentication credentials. Run /login to sign in again.")
        let sse = "event: error\ndata: {\"error\":{\"message\":\"Request had insufficient authentication scopes.\"}}\n\n"
        #expect(GoogleInteractionsErrors.failure(status: 403, body: sse, retryAfterSeconds: nil, modelId: "m").message
            == "403 Request had insufficient authentication scopes. Run /login to sign in again.")
        #expect(GoogleInteractionsErrors.failure(status: 500, body: "oops", retryAfterSeconds: nil, modelId: "m").message == "500 oops")
    }

    @Test("durations round up to whole minutes")
    func durations() {
        #expect(GoogleInteractionsErrors.formatDuration(61) == "2m")
        #expect(GoogleInteractionsErrors.formatDuration(5 * 3600 + 18 * 60) == "5h 18m")
        #expect(GoogleInteractionsErrors.formatDuration(12 * 86400 + 4 * 3600) == "12d 4h")
    }
}
