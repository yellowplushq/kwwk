import Foundation
import Testing
@testable import KWWKAI

@Suite("AI API (aiapi.network)")
struct AIAPINetworkTests {
    @Test("the catalog lists the written-in models on Chat Completions")
    func catalog() throws {
        let models = ModelsCatalog.models(for: AIAPINetwork.providerId)
        #expect(Set(models.map(\.id)) == ["deepseek-v4.1-flash", "glm-5.3-flash", "gpt-6.1-terra"])
        #expect(models.allSatisfy { $0.provider == "aiapi-network" && $0.api == "openai-completions" })
        #expect(ModelsCatalog.model(provider: "aiapi-network", id: AIAPINetwork.defaultModelId) != nil)
    }

    @Test("a request goes to AI API with the bearer key, and an unknown id is sent as typed", arguments: [
        "deepseek-v4.1-flash", "future-model",
    ])
    func request(id: String) async throws {
        let client = StubSSEClient(body: "")
        let model = AIAPINetwork.model(id: id)
        #expect(model.provider == "aiapi-network")
        let stream = OpenAICompletionsProvider(client: client, defaultAPIKey: "aiapi_test").stream(
            model: model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: nil
        )
        for await _ in stream {}
        let request = try #require(client.lastRequest)
        #expect(request.url.absoluteString == "https://api.aiapi.network/v1/chat/completions")
        let headers = Dictionary(request.headers.map { ($0.key.lowercased(), $0.value) }) { first, _ in first }
        #expect(headers["authorization"] == "Bearer aiapi_test")
        let data = try #require(request.body)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["model"] as? String == id)
        #expect(body["max_tokens"] as? Int == (id == "future-model" ? 32_000 : 64_000))
        #expect(body["store"] == nil)
    }
}
