import Foundation

/// AI API (aiapi.network): a hosted gateway to models from several labs behind
/// one key, on Chat Completions (https://docs.aiapi.network). It is not AI/ML
/// API (aimlapi.com). Model ids carry no vendor prefix.
///
/// pi's catalog does not have it, so three models are written in here; any
/// other id from `GET /v1/models` is sent as typed.
public enum AIAPINetwork {
    /// Store id, `model.provider` scope and catalog key alike.
    public static let providerId = "aiapi-network"
    public static let displayName = "AI API (aiapi.network)"
    public static let baseURL = "https://api.aiapi.network/v1"
    public static let defaultModelId = "deepseek-v4.1-flash"

    /// Windows, limits and rates from https://aiapi.network/pricing.md and
    /// each model's page, read 2026-12-31. The thinking levels are the ones
    /// the bundled catalog gives the same models elsewhere.
    static let catalog: [String: Model] = {
        var out: [String: Model] = [:]
        for model in [
            model(
                "deepseek-v4.1-flash", "DeepSeek V4.1 Flash",
                cost: ModelCost(input: 0.07695, output: 0.285, cacheRead: 0.002356, cacheWrite: 0.07695),
                contextWindow: 1_048_576, maxTokens: 384_000,
                thinking: ["off": "none", "minimal": nil, "low": "low", "medium": nil, "high": "high", "xhigh": nil, "max": "max"],
                replaysReasoning: true
            ),
            model(
                "glm-5.3-flash", "GLM 5.3 Flash",
                cost: ModelCost(input: 0.048, output: 0.16, cacheRead: 0.0096, cacheWrite: 0.048),
                contextWindow: 1_048_576, maxTokens: 131_072,
                thinking: ["off": nil, "minimal": nil, "low": "low", "medium": nil, "high": "high", "xhigh": nil, "max": "max"]
            ),
            model(
                "gpt-6.1-terra", "GPT-6.1 Terra",
                cost: ModelCost(input: 0.68, output: 3.4, cacheRead: 0.034, cacheWrite: 0.85),
                contextWindow: 1_050_000, maxTokens: 128_000,
                thinking: ["off": "none", "minimal": nil, "low": "low", "medium": "medium", "high": "high", "xhigh": "xhigh", "max": "max"]
            ),
        ] {
            out[model.id] = model
        }
        return out
    }()

    /// The model `id` names. An id the catalog does not carry is sent as it
    /// is, with a cautious window and no price.
    public static func model(id: String) -> Model {
        if let listed = ModelsCatalog.model(provider: providerId, id: id) { return listed }
        return model(id, id, cost: ModelCost(), contextWindow: 131_072, maxTokens: 32_000, input: [.text], thinking: nil)
    }

    private static func model(
        _ id: String,
        _ name: String,
        cost: ModelCost,
        contextWindow: Int,
        maxTokens: Int,
        input: [InputModality] = [.text, .image],
        thinking: [String: String?]?,
        replaysReasoning: Bool? = nil
    ) -> Model {
        var compat = ModelCompat()
        compat.maxTokensField = "max_tokens"
        compat.supportsStore = false
        compat.supportsLongCacheRetention = false
        compat.requiresReasoningContentOnAssistantMessages = replaysReasoning
        return Model(
            id: id,
            name: name,
            api: "openai-completions",
            provider: providerId,
            baseURL: baseURL,
            reasoning: true,
            input: input,
            cost: cost,
            contextWindow: contextWindow,
            maxTokens: maxTokens,
            compat: compat,
            thinkingLevelMap: thinking
        )
    }
}

/// Register AI API on `APIRegistry.shared` under its scope and return the
/// session's model: `modelOverride`, else `defaultModel` (a login's optional
/// default), else `AIAPINetwork.defaultModelId`. The registered provider holds
/// no key: it comes from `authResolver` on each request.
func registerAIAPINetwork(
    modelOverride: String?,
    defaultModel: String?,
    authResolver: @escaping @Sendable (Model, String?) async throws -> ResolvedProviderAuth?
) async -> ResolvedAuth {
    await APIRegistry.shared.register(OpenAICompletionsProvider(), scope: AIAPINetwork.providerId)
    let picked = [modelOverride, defaultModel].lazy.compactMap { $0 }.first { !$0.isEmpty }
    let model = AIAPINetwork.model(id: picked ?? AIAPINetwork.defaultModelId)
    return ResolvedAuth(
        model: model,
        modelLabel: "\(model.id) · \(AIAPINetwork.displayName)",
        authResolver: authResolver
    )
}

/// `registerAIAPINetwork` for a key held by the caller (an environment
/// variable) rather than a credential store.
public func registerAIAPINetwork(apiKey: String, modelOverride: String? = nil) async -> ResolvedAuth {
    await registerAIAPINetwork(modelOverride: modelOverride, defaultModel: nil) { _, _ in
        ResolvedProviderAuth(token: apiKey, scheme: .bearer)
    }
}
