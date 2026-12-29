import Foundation
import Testing
@testable import KWWKAI
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Entries in the shape of the public list
/// (`https://api.trustedrouter.com/v1/models?output_modalities=text&view=compact`),
/// then ones no list should carry.
private let list = #"""
{"data":[
  {"id":"anthropic/claude-sonnet-5","name":"Anthropic: Claude Sonnet 5","context_length":1000000,
   "architecture":{"input_modalities":["text","image"],"output_modalities":["text"]},
   "pricing":{"prompt":"0.00000211","completion":"0.00001055","input_cache_read":"0.000000211"},
   "top_provider":{"context_length":1000000,"max_completion_tokens":128000},
   "supported_parameters":["tools","reasoning","reasoning_effort"],
   "reasoning":{"mandatory":false,"default_enabled":true,"supported_efforts":["max","xhigh","high","medium","low","none"],"default_effort":"high"}},
  {"id":"openai/gpt-6.1-sol","name":"OpenAI: GPT-6.1 Sol","context_length":1050000,
   "architecture":{"input_modalities":["image","text"]},
   "pricing":{"prompt":"0.00000211","completion":"0.00001055","input_cache_read":"0.0000001055","tiers":[
     {"max_prompt_tokens":272000,"prompt":"0.00000211","completion":"0.00001055","input_cache_read":"0.0000001055"},
     {"max_prompt_tokens":null,"prompt":"0.00000422","completion":"0.000015825","input_cache_read":"0.000000211"}]},
   "top_provider":{"max_completion_tokens":128000},
   "supported_parameters":["tools","reasoning","reasoning_effort"],
   "reasoning":{"mandatory":true,"default_enabled":true,"supported_efforts":["max","xhigh","high","medium","low"],"default_effort":"medium"}},
  {"id":"vendor/effort-unnamed","context_length":1048576,
   "pricing":{"prompt":"0.000001","completion":"0.000002"},
   "top_provider":{"max_completion_tokens":943718},
   "supported_parameters":["tools","reasoning_effort"],
   "reasoning":{"mandatory":false,"supported_efforts":[]}},
  {"id":"vendor/thinks-its-own-way","context_length":200000,
   "top_provider":{"max_completion_tokens":200000},
   "supported_parameters":["tools","reasoning"],"reasoning":{"mandatory":true,"supported_efforts":[]}},
  {"id":"trustedrouter/picks-a-model","name":"Picks a model","context_length":null,
   "architecture":{"input_modalities":["text","hologram"]},
   "pricing":{"prompt":"-1","completion":"-1"},
   "top_provider":{"max_completion_tokens":null},"supported_parameters":["tools"],"reasoning":null},
  {"id":"vendor/no-tools","context_length":8192,"supported_parameters":["temperature"]},
  {"id":"vendor/odd","name":7,"context_length":"32000","architecture":"none","pricing":[1],"top_provider":4,
   "supported_parameters":null,"reasoning":true},
  {"id":"vendor/odd","name":"Again"},
  {"id":""},{"name":"No id"},null,"text",[]
]}
"""#

/// Answers a GET with `answer` and any other request with an empty stream.
private final class GatewayStub: HTTPClient, @unchecked Sendable {
    typealias Request = (url: URL, method: String, headers: [String: String], body: Data?)
    private let lock = NSLock()
    private let answer: String
    private let status: Int
    private var requests: [Request] = []
    var asked: [Request] { lock.withLock { requests } }

    init(_ answer: String = list, status: Int = 200) {
        self.answer = answer
        self.status = status
    }

    func stream(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        cancellation: CancellationHandle?
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        lock.withLock { requests.append((url, method, headers, body)) }
        let listing = method == "GET"
        let response = HTTPURLResponse(
            url: url, statusCode: listing ? status : 200, httpVersion: "HTTP/1.1", headerFields: nil
        )!
        let data = Data(listing ? answer.utf8 : "".utf8)
        return (response, AsyncThrowingStream { continuation in
            continuation.yield(data)
            continuation.finish()
        })
    }
}

/// Nothing here touches the shared catalog or registry; what does is in
/// `TrustedRouterAuthTests`, behind that target's lock.
@Suite("TrustedRouter")
struct TrustedRouterTests {
    private func listed() throws -> [String: Model] {
        let rows = TrustedRouter.rows(in: Data(list.utf8))
        #expect(rows.map(\.id) == [
            "anthropic/claude-sonnet-5", "openai/gpt-6.1-sol", "vendor/effort-unnamed",
            "vendor/thinks-its-own-way", "trustedrouter/picks-a-model", "vendor/odd",
        ])
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
    }

    @Test("each listed model that takes tools is a row, and an odd entry costs only itself")
    func rows() throws {
        let rows = try listed()
        #expect(rows.values.allSatisfy {
            $0.provider == "trustedrouter" && $0.api == "openai-completions"
                && $0.baseURL == "https://api.trustedrouter.com/v1"
        })

        let sonnet = try #require(rows["anthropic/claude-sonnet-5"])
        #expect(sonnet.name == "Anthropic: Claude Sonnet 5")
        #expect(sonnet.input == [.text, .image])
        #expect(sonnet.contextWindow == 1_000_000)
        #expect(sonnet.maxTokens == 128_000)

        let odd = try #require(rows["vendor/odd"])
        #expect(odd.name == "vendor/odd")
        #expect(odd.contextWindow == 32_000)
        #expect(odd.input == [.text])
        #expect(odd.cost == ModelCost())

        let router = try #require(rows["trustedrouter/picks-a-model"])
        #expect(router.input == [.text])
        #expect(router.contextWindow == 131_072)
        #expect(!router.reasoning)

        for unreadable in ["", "<html>", "[]", #"{"data":{}}"#, #"{"data":null}"#] {
            #expect(TrustedRouter.rows(in: Data(unreadable.utf8)).isEmpty)
        }
    }

    @Test("an output limit of the whole window or 90% of it is an estimate and left out")
    func outputLimits() throws {
        let rows = try listed()
        #expect(rows["openai/gpt-6.1-sol"]?.maxTokens == 128_000)
        #expect(rows["vendor/effort-unnamed"]?.maxTokens == 0)
        #expect(rows["vendor/thinks-its-own-way"]?.maxTokens == 0)
        #expect(rows["trustedrouter/picks-a-model"]?.maxTokens == 0)
    }

    @Test("prices are per 1M tokens, a later tier starts where the one before it ends, and -1 is no price")
    func prices() throws {
        let rows = try listed()
        #expect(rows["anthropic/claude-sonnet-5"]?.cost
            == ModelCost(input: 2.11, output: 10.55, cacheRead: 0.211, cacheWrite: 2.11))
        #expect(rows["openai/gpt-6.1-sol"]?.cost == ModelCost(
            input: 2.11, output: 10.55, cacheRead: 0.1055, cacheWrite: 2.11,
            tiers: [ModelCostTier(
                inputTokensAbove: 272_000, input: 4.22, output: 15.825, cacheRead: 0.211, cacheWrite: 4.22
            )]
        ))
        // No price of their own: cached tokens are input.
        #expect(rows["vendor/effort-unnamed"]?.cost == ModelCost(input: 1, output: 2, cacheRead: 1, cacheWrite: 1))
        #expect(rows["trustedrouter/picks-a-model"]?.cost == ModelCost())
    }

    @Test("the levels offered are the ones a model names")
    func thinkingLevels() throws {
        let rows = try listed()
        func levels(_ id: String) throws -> [ModelThinkingLevel] {
            let row = try #require(rows[id])
            return supportedThinkingLevels(row)
        }
        #expect(try levels("anthropic/claude-sonnet-5") == [.off, .low, .medium, .high, .xhigh, .max])
        #expect(try levels("openai/gpt-6.1-sol") == [.low, .medium, .high, .xhigh, .max])
        #expect(try levels("vendor/effort-unnamed") == [.off, .minimal, .low, .medium, .high])
        #expect(try levels("vendor/thinks-its-own-way").isEmpty)
        #expect(try levels("trustedrouter/picks-a-model") == [.off])
    }

    @Test("the list is asked for without a key")
    func listRequest() async throws {
        let gateway = GatewayStub()
        #expect(try await TrustedRouter.fetchModels(client: gateway).count == 6)
        #expect(gateway.asked.count == 1)
        let request = try #require(gateway.asked.first)
        #expect(request.method == "GET")
        #expect(request.url.absoluteString
            == "https://api.trustedrouter.com/v1/models?output_modalities=text&view=compact")
        #expect(request.headers == ["Accept": "application/json"])
        #expect(request.body == nil)
    }

    @Test("a list that cannot be read is an error, not an empty list")
    func unreadableList() async {
        for gateway in [GatewayStub("<html>"), GatewayStub(status: 503), GatewayStub(#"{"data":[]}"#)] {
            await #expect(throws: ProviderFailure.self) { _ = try await TrustedRouter.fetchModels(client: gateway) }
        }
    }

    @Test("a request goes out as kwwk with the login's key and only fields the gateway takes", arguments: [
        ("anthropic/claude-sonnet-5", true),
        ("openai/gpt-6.1-sol", false),
    ])
    func chatRequest(id: String, marksCache: Bool) async throws {
        let model = try #require(try listed()[id])
        let gateway = GatewayStub()
        let stream = TrustedRouter.wire(client: gateway).stream(
            model: model,
            context: Context(systemPrompt: "You are kwwk.", messages: [.user(UserMessage(text: "hi"))]),
            options: StreamOptions(
                cacheRetention: .long,
                sessionId: "session-1",
                resolvedAuth: ResolvedProviderAuth(token: "sk-tr-test", scheme: .bearer),
                reasoning: .high
            )
        )
        for await _ in stream {}
        #expect(gateway.asked.count == 1)
        let request = try #require(gateway.asked.first)
        #expect(request.method == "POST")
        #expect(request.url.absoluteString == "https://api.trustedrouter.com/v1/chat/completions")
        #expect(request.headers == [
            "content-type": "application/json",
            "accept": "text/event-stream",
            "Authorization": "Bearer sk-tr-test",
            "X-Title": "kwwk",
            "x-session-id": "session-1",
        ])
        let sent = try #require(request.body)
        let body = try #require(JSONSerialization.jsonObject(with: sent) as? [String: Any])
        #expect(body["model"] as? String == id)
        #expect(body["reasoning_effort"] as? String == "high")
        // Fields the gateway refuses, that are OpenRouter's own, or that
        // would name a limit nobody asked for.
        for field in ["prompt_cache_key", "prompt_cache_retention", "reasoning", "provider", "usage",
                      "max_completion_tokens", "max_tokens"] {
            #expect(body[field] == nil, "\(field)")
        }
        #expect(OutputTokenPolicy.effectiveLimit(for: model, requested: 8_192) == 8_192)
        #expect(OutputTokenPolicy.usesSmallAnswerReserve(for: model))
        let text = String(decoding: sent, as: UTF8.self)
        #expect(text.contains(#""cache_control":{"type":"ephemeral"}"#) == marksCache)
        #expect(!text.contains("ttl"))
    }
}
