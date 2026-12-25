import Foundation
import Testing
@testable import KWWKAI

@Suite("Fireworks Nexus")
struct FireworksNexusTests {
    @Test("the catalog is auto plus the platform's models but Spot's, each on its own wire")
    func catalog() throws {
        let all = ModelsCatalog.models(for: "fireworks")
        let platform = all.filter { !$0.id.hasSuffix("-spot") }
        #expect(platform.count < all.count)
        let nexus = ModelsCatalog.models(for: FireworksNexus.providerId)
        #expect(!platform.isEmpty)
        #expect(Set(nexus.map(\.id)) == Set(platform.map(\.id)).union(["auto"]))
        #expect(Set(nexus.map(\.api)) == Set(FireworksNexus.wires))
        #expect(nexus.allSatisfy { $0.provider == "fireworks-nexus" })
        for model in platform {
            let same = try #require(ModelsCatalog.model(provider: FireworksNexus.providerId, id: model.id))
            #expect(same.api == model.api)
            #expect(same.baseURL == model.baseURL)
            #expect(same.contextWindow == model.contextWindow)
            #expect(same.compat == model.compat)
            #expect(same.thinkingLevelMap == model.thinkingLevelMap)
        }

        let auto = try #require(ModelsCatalog.model(provider: FireworksNexus.providerId, id: "auto"))
        #expect(auto.api == "anthropic-messages")
        #expect(auto.contextWindow == 1_048_575)
        #expect(auto.maxTokens == 131_072)
        #expect(auto.input == [.text, .image])
    }

    @Test("a short id finds its catalog entry; an unknown one is sent as it is", arguments: [
        ("auto", "auto"),
        ("glm-5p3", "accounts/fireworks/models/glm-5p3"),
        ("glm-latest", "accounts/fireworks/routers/glm-latest"),
        ("accounts/fireworks/models/glm-5p3", "accounts/fireworks/models/glm-5p3"),
        ("future-model", "future-model"),
    ])
    func modelIds(asked: String, sent: String) {
        let model = FireworksNexus.model(id: asked)
        #expect(model.id == sent)
        #expect(model.provider == "fireworks-nexus")
    }

    @Test("each wire goes to its own path whatever base the session carries", arguments: [
        ("anthropic-messages", "auto", "https://api.fireworks.ai/inference/v1/messages"),
        ("openai-completions", "accounts/fireworks/models/glm-5p3",
         "https://api.fireworks.ai/inference/v1/chat/completions"),
    ])
    func wireRoutes(api: String, id: String, url: String) async throws {
        // A `/model` pick keeps the base of the model the session started on.
        for sessionBase in FireworksNexus.wires.map(FireworksNexus.baseURL(for:)) {
            let client = StubSSEClient(body: "")
            let provider = try #require(
                ProviderVariants.fireworksNexusProviders(apiKey: "fw_test", client: client).first { $0.api == api }
            )
            var model = FireworksNexus.model(id: id)
            #expect(model.api == api)
            model.baseURL = sessionBase
            let stream = provider.stream(
                model: model,
                context: Context(messages: [.user(UserMessage(text: "hi"))]),
                options: nil
            )
            for await _ in stream {}
            let request = try #require(client.lastRequest)
            #expect(request.url.absoluteString == url)
            let headers = Dictionary(request.headers.map { ($0.key.lowercased(), $0.value) }) { first, _ in first }
            #expect(headers["authorization"] == "Bearer fw_test")
            #expect(headers["x-api-key"] == nil)
        }
    }
}
