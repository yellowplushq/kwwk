import Foundation
import Testing
@testable import KWWKAI

@Suite("Models catalog")
struct ModelsCatalogTests {
    @Test("loads providers and at least a few hundred models from the JSON bundle")
    func loadsCatalog() {
        let providers = ModelsCatalog.providers
        #expect(providers.count >= 15)
        #expect(providers.contains("anthropic"))
        #expect(providers.contains("openai"))
        #expect(providers.contains("google"))
        #expect(providers.contains("google-vertex"))
        #expect(providers.contains("amazon-bedrock"))
        #expect(!providers.contains("google-gemini-cli"))
        #expect(!providers.contains("google-antigravity"))
        #expect(!providers.contains("antigravity"))
        #expect(!providers.contains("agy"))

        let total = ModelsCatalog.all.count
        #expect(total >= 500)   // pi ships 900+; allow headroom for future trims
    }

    @Test("lookup returns a fully-decoded Model")
    func lookup() throws {
        let sonnet = ModelsCatalog.model(provider: "anthropic", id: "claude-sonnet-4-6")
        #expect(sonnet != nil)
        #expect(sonnet?.api == "anthropic-messages")
        #expect(sonnet?.provider == "anthropic")
        #expect(sonnet?.contextWindow ?? 0 >= 100_000)
    }

    @Test("models(for:) returns a sorted list for a known provider")
    func modelsForProvider() {
        let anthropic = ModelsCatalog.models(for: "anthropic")
        #expect(anthropic.count >= 5)
        // Sorted by id.
        let ids = anthropic.map(\.id)
        #expect(ids == ids.sorted())
    }

    @Test("missing provider returns empty list")
    func missingProvider() {
        #expect(ModelsCatalog.models(for: "does-not-exist").isEmpty)
    }

    @Test("decodes per-model compat blocks")
    func compatDecoded() {
        // pi ships `compat.forceAdaptiveThinking` on the Opus 4.6 family.
        let opus = ModelsCatalog.models(for: "anthropic").first { $0.id.contains("opus-4-6") }
        #expect(opus?.compat?.forceAdaptiveThinking == true)

        // At least a meaningful number of models carry a compat block.
        let withCompat = ModelsCatalog.all.filter { $0.compat != nil }
        #expect(withCompat.count >= 100)
    }

    @Test("decodes thinkingLevelMap incl. explicit-null entries")
    func thinkingLevelMapDecoded() {
        // New catalogs expose max as a distinct level on Opus 4.6.
        let bedrock = ModelsCatalog.models(for: "amazon-bedrock").first { $0.id.contains("opus-4-6") }
        if let map = bedrock?.thinkingLevelMap, let max = map["max"] {
            #expect(max == "max")
        } else {
            Issue.record("expected Bedrock Opus 4.6 to declare max thinking")
        }
        let withMap = ModelsCatalog.all.filter { $0.thinkingLevelMap != nil }
        #expect(withMap.count >= 100)
    }

    @Test("thinking-level helpers clamp and resolve via the map")
    func thinkingHelpers() {
        // A non-reasoning model only supports `.off`.
        if let nonReasoning = ModelsCatalog.all.first(where: { !$0.reasoning }) {
            #expect(supportedThinkingLevels(nonReasoning) == [.off])
            #expect(resolveThinkingLevel(nonReasoning, .high) == nil)
        }
        // Bedrock Opus 4.6 supports max but not native xhigh. Upstream clamping
        // searches upward first, preserving old xhigh callers by routing them
        // to the new max level.
        if let bedrock = ModelsCatalog.models(for: "amazon-bedrock").first(where: { $0.id.contains("opus-4-6") }) {
            #expect(resolveThinkingLevel(bedrock, .max) == "max")
            #expect(resolveThinkingLevel(bedrock, .xhigh) == "max")
        } else {
            Issue.record("expected Bedrock Opus 4.6 in the catalog")
        }
    }

    /// Claude Opus 5.6 and Sonnet 5.6 (pi d115dd497, omp 971bfb7, 2026-12-21)
    /// take Claude 5.5's catalog contract on every route that lists them:
    /// adaptive thinking only, low to max effort, no thinking-off level (the
    /// 5.6 Messages API refuses `thinking: disabled`), no temperature, 1M
    /// context; and the id rules read 5.6 like 5.5.
    @Test("Claude 5.6 rows take Claude 5.5's contract", arguments: [
        ("anthropic", "claude-opus-5-6", "claude-opus-5-5"),
        ("anthropic", "claude-sonnet-5-6", "claude-sonnet-5-5"),
        ("openrouter", "anthropic/claude-opus-5.6", "anthropic/claude-opus-5.5"),
        ("openrouter", "anthropic/claude-sonnet-5.6", "anthropic/claude-sonnet-5.5"),
        ("vercel-ai-gateway", "anthropic/claude-opus-5.6", "anthropic/claude-opus-5.5"),
        ("vercel-ai-gateway", "anthropic/claude-sonnet-5.6", "anthropic/claude-sonnet-5.5"),
        ("opencode", "claude-opus-5-6", "claude-opus-5-5"),
        ("opencode", "claude-sonnet-5-6", "claude-sonnet-5-5"),
        ("cloudflare-ai-gateway", "claude-opus-5-6", "claude-opus-5-5"),
        ("cloudflare-ai-gateway", "claude-sonnet-5-6", "claude-sonnet-5-5"),
    ])
    func claude56(provider: String, id: String, sibling: String) throws {
        let model = try #require(ModelsCatalog.model(provider: provider, id: id))
        let older = try #require(ModelsCatalog.model(provider: provider, id: sibling))
        #expect(model.api == "anthropic-messages")
        #expect(model.reasoning)
        #expect(model.input == [.text, .image])
        #expect(model.contextWindow == 1_000_000)
        #expect(model.maxTokens == 128_000)
        #expect(model.compat?.forceAdaptiveThinking == true)
        #expect(model.compat?.supportsTemperature == false)
        #expect(model.compat?.supportsMidConvoSystemMessages == older.compat?.supportsMidConvoSystemMessages)
        #expect(model.compat?.supportsMidConvoToolChanges == older.compat?.supportsMidConvoToolChanges)
        #expect(model.thinkingLevelMap == older.thinkingLevelMap)
        #expect(model.thinkingLevelMap?.keys.contains("off") == true)
        #expect(model.thinkingLevelMap?["off"] ?? nil == nil)
        #expect(model.thinkingLevelMap?["xhigh"] ?? nil == "xhigh")
        #expect(model.thinkingLevelMap?["max"] ?? nil == "max")
        #expect(supportedThinkingLevels(model) == supportedThinkingLevels(older))
        #expect(!supportedThinkingLevels(model).contains(.off))
        #expect(AnthropicProvider.refusesTemperature(id))
        #expect(AnthropicProvider.refusesForcedToolChoice(id))
        if provider == "anthropic" {
            #expect(AnthropicProvider.supportsNativeCompaction(model: model))
            #expect(model.cost == older.cost)
        }
    }

    /// Copilot serves less than Claude's native window and Radius rides
    /// pi-messages, and Bedrock rides Converse, so these rows are held to their
    /// 5.5 siblings instead.
    @Test("Claude 5.6 on Bedrock, Copilot and Radius matches Claude 5.5 there", arguments: [
        ("amazon-bedrock", "global.anthropic.claude-opus-5-6", "global.anthropic.claude-opus-5-5"),
        ("amazon-bedrock", "global.anthropic.claude-sonnet-5-6", "global.anthropic.claude-sonnet-5-5"),
        ("amazon-bedrock", "us.anthropic.claude-opus-5-6", "us.anthropic.claude-opus-5-5"),
        ("amazon-bedrock", "us.anthropic.claude-sonnet-5-6", "us.anthropic.claude-sonnet-5-5"),
        ("github-copilot", "claude-opus-5.6", "claude-opus-5.5"),
        ("github-copilot", "claude-sonnet-5.6", "claude-sonnet-5.5"),
        ("radius", "claude-opus-5-6", "claude-opus-5-5"),
        ("radius", "claude-sonnet-5-6", "claude-sonnet-5-5"),
    ])
    func claude56MatchesSibling(provider: String, id: String, sibling: String) throws {
        let model = try #require(ModelsCatalog.model(provider: provider, id: id))
        let older = try #require(ModelsCatalog.model(provider: provider, id: sibling))
        #expect(model.api == older.api)
        #expect(model.reasoning)
        #expect(model.input == older.input)
        #expect(model.contextWindow == older.contextWindow)
        #expect(model.maxTokens == older.maxTokens)
        #expect(model.cost == older.cost)
        #expect(model.compat == older.compat)
        #expect(model.thinkingLevelMap == older.thinkingLevelMap)
        #expect(!supportedThinkingLevels(model).contains(.off))
        #expect(AnthropicProvider.refusesTemperature(id))
        #expect(AnthropicProvider.refusesForcedToolChoice(id))
    }

    /// models.dev lists no off level for it, but OpenCode Go takes
    /// `reasoning_effort: "none"` (magpie a572151437, 2026-12-22).
    @Test("OpenCode Go's DeepSeek V4.1 Flash turns thinking off with effort none")
    func openCodeGoDeepSeekFlashOff() throws {
        let model = try #require(ModelsCatalog.model(provider: "opencode-go", id: "deepseek-v4.1-flash"))
        #expect(supportedThinkingLevels(model) == [.off, .low, .high, .max])
        let context = Context(messages: [.user(UserMessage(text: "hi"))])
        let off = try OpenAICompletionsProvider.encodeBodyDict(model: model, context: context, options: nil)
        #expect(off["reasoning_effort"] as? String == "none")
        #expect(off["thinking"] == nil)
        let high = try OpenAICompletionsProvider.encodeBodyDict(
            model: model, context: context, options: StreamOptions(reasoning: .high))
        #expect(high["reasoning_effort"] as? String == "high")
        #expect(high["thinking"] == nil)
    }

    @Test("A Claude newer than the catalog takes its family's newest row",
          arguments: ["claude-sonnet-9-1", "claude-opus-9", "claude-haiku-9-1-20300101"])
    func newerClaude(id: String) throws {
        #expect(ModelsCatalog.model(provider: "anthropic", id: id) == nil)
        let model = try #require(ModelsCatalog.modelOrNewerClaude(provider: "anthropic", id: id))
        #expect(model.id == id)
        #expect(model.name == id)
        #expect(model.provider == "anthropic")
        #expect(model.api == "anthropic-messages")
        #expect(model.compat?.forceAdaptiveThinking == true)
        #expect(model.contextWindow == 1_000_000)
        // Nobody has published its price.
        #expect(model.cost == ModelCost())
    }

    @Test("Only a newer Claude on Anthropic's own route is taken on trust", arguments: [
        ("anthropic", "sonnet"),
        ("anthropic", "claude-sonnet"),
        ("anthropic", "claude-sonnet-9.1"),
        ("anthropic", "claude-sonnet-9-1-fast"),
        ("anthropic", "claude-sonnet-9-1-1"),
        ("anthropic", "claude-unknown-9-1"),
        ("anthropic", "claude-opus-4-1"),
        ("anthropic", "gpt-9"),
        ("openai", "claude-sonnet-9-1"),
        ("openrouter", "anthropic/claude-sonnet-9.1"),
        ("uncatalogued-relay", "claude-sonnet-9-1"),
    ])
    func notTakenOnTrust(provider: String, id: String) {
        #expect(ModelsCatalog.modelOrNewerClaude(provider: provider, id: id) == nil)
    }

    @Test("A listed model resolves to its own row")
    func listedModelIsUnchanged() throws {
        for provider in ["anthropic", "openai"] {
            for row in ModelsCatalog.models(for: provider) {
                #expect(ModelsCatalog.modelOrNewerClaude(provider: provider, id: row.id) == row)
            }
        }
    }

    @Test("cost values are parsed as Doubles (per 1M tokens)")
    func costDecoded() {
        let models = ModelsCatalog.all.filter { $0.cost.input > 0 }
        #expect(!models.isEmpty)
        // A sanity bound: per-1M prices are well under $100.
        for m in models {
            #expect(m.cost.input < 500)
            #expect(m.cost.output < 1000)
        }

        let tiered = ModelsCatalog.all.filter { !($0.cost.tiers ?? []).isEmpty }
        #expect(!tiered.isEmpty)
        #expect(
            ModelsCatalog.model(provider: "openai", id: "gpt-5.4")?
                .cost.tiers?.first?.inputTokensAbove == 272_000
        )
        #expect(tiered.allSatisfy { model in
            model.cost.tiers?.allSatisfy { $0.inputTokensAbove > 0 } == true
        })
    }
}
