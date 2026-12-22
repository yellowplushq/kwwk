import Testing
@testable import KWWKAI

@Suite("Output token policy")
struct OutputTokenPolicyTests {
    @Test("OpenAI automatic limits use the shared 64k ceiling")
    func openAIAutomaticLimit() {
        let model = makeModel(
            api: "openai-responses",
            contextWindow: 400_000,
            maxTokens: 128_000
        )

        #expect(OutputTokenPolicy.automaticLimit(for: model) == 64_000)
        #expect(OutputTokenPolicy.effectiveLimit(for: model, requested: 96_000) == 64_000)
    }

    @Test("full-window catalog values are normalized before reaching the wire")
    func invalidCatalogLimit() {
        let model = makeModel(
            api: "anthropic-messages",
            contextWindow: 200_000,
            maxTokens: 200_000
        )

        #expect(OutputTokenPolicy.automaticLimit(for: model) == 50_000)
        #expect(OutputTokenPolicy.effectiveLimit(for: model, requested: 80_000) == 50_000)
    }

    @Test("a limit claiming more than three quarters of the window is normalized like a full-window one")
    func nearFullWindowCatalogLimit() {
        // Bedrock's Qwen3 rows: 262_000 of 262_144 left 144 input tokens.
        let qwen = makeModel(
            api: "bedrock-converse-stream",
            contextWindow: 262_144,
            maxTokens: 262_000
        )
        #expect(OutputTokenPolicy.automaticLimit(for: qwen) == 65_536)

        // Capped 400k window paired with a 393_216 output limit left 6_784 input tokens.
        let magpieDeepSeek = makeModel(
            api: "anthropic-messages",
            contextWindow: 400_000,
            maxTokens: 393_216
        )
        #expect(OutputTokenPolicy.automaticLimit(for: magpieDeepSeek) == 100_000)
        #expect(OutputTokenPolicy.effectiveLimit(for: magpieDeepSeek, requested: 200_000) == 100_000)

        // Exactly three quarters is still taken at face value; one more is not.
        var boundary = makeModel(
            api: "anthropic-messages",
            contextWindow: 200_000,
            maxTokens: 150_000
        )
        #expect(OutputTokenPolicy.automaticLimit(for: boundary) == 150_000)
        boundary.maxTokens = 150_001
        #expect(OutputTokenPolicy.automaticLimit(for: boundary) == 50_000)

        // Ordinary large output limits are unchanged.
        let claude = makeModel(
            api: "anthropic-messages",
            contextWindow: 200_000,
            maxTokens: 128_000
        )
        #expect(OutputTokenPolicy.automaticLimit(for: claude) == 128_000)
    }

    @Test("both OpenRouter wire formats omit only the automatic cap")
    func openRouterOmission() {
        for api in ["openai-completions", "openai-responses"] {
            var model = makeModel(api: api, contextWindow: 200_000, maxTokens: 128_000)
            model.provider = "openrouter"
            model.baseURL = "https://openrouter.ai/api/v1"

            #expect(OutputTokenPolicy.automaticLimit(for: model) == nil)
            #expect(OutputTokenPolicy.effectiveLimit(for: model, requested: 8_192) == 8_192)
        }
    }

    @Test("Codex routes never materialize max_output_tokens")
    func codexOmission() {
        for api in ["chatgpt-codex", "openai-codex-responses"] {
            let model = makeModel(api: api, contextWindow: 200_000, maxTokens: 128_000)
            #expect(OutputTokenPolicy.automaticLimit(for: model) == nil)
            #expect(OutputTokenPolicy.effectiveLimit(for: model, requested: 8_192) == nil)
        }
    }

    @Test("explicit caps work when model metadata uses zero as an omission sentinel")
    func explicitLimitWithZeroMetadata() {
        let model = makeModel(
            api: "anthropic-messages",
            contextWindow: 200_000,
            maxTokens: 0
        )

        #expect(OutputTokenPolicy.automaticLimit(for: model) == nil)
        #expect(OutputTokenPolicy.effectiveLimit(for: model, requested: 4_096) == 4_096)
    }

    private func makeModel(
        api: String,
        contextWindow: Int,
        maxTokens: Int
    ) -> Model {
        Model(
            id: "policy-test",
            api: api,
            provider: "test",
            contextWindow: contextWindow,
            maxTokens: maxTokens
        )
    }
}
