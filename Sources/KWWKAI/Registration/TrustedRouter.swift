import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// TrustedRouter: a gateway to many vendors' models behind one key, on the
/// Chat Completions wire and with OpenRouter's `vendor/model` ids.
///
/// Its models are not bundled. The public list (`modelsURL`) is read live
/// into `ModelsCatalog`; `seedRows` stand in before it has answered.
public enum TrustedRouter {
    /// Store id, `model.provider` scope and catalog key alike.
    public static let providerId = "trustedrouter"
    public static let displayName = "TrustedRouter"
    public static let baseURL = "https://api.trustedrouter.com/v1"
    /// OpenRouter's default here too.
    public static let defaultModelId = "anthropic/claude-sonnet-5"

    /// The text models, in the list's short form. Public: it takes no key.
    static let modelsURL = URL(string: baseURL + "/models?output_modalities=text&view=compact")!

    // MARK: - Rows

    /// Written in so the default model and the gateway's own router have a
    /// row while the list cannot be read. Prices are left to the list.
    static let seedRows: [Model] = [
        row(
            id: defaultModelId,
            name: "Anthropic: Claude Sonnet 5",
            input: [.text, .image],
            contextWindow: 1_000_000,
            maxTokens: 128_000,
            thinkingLevelMap: [
                "off": "none",
                "minimal": nil,
                "low": "low",
                "medium": "medium",
                "high": "high",
                "xhigh": "xhigh",
                "max": "max",
            ]
        ),
        row(
            id: "trustedrouter/auto",
            name: "TrustedRouter Auto",
            reasoning: false,
            input: [.text, .image],
            contextWindow: 1_050_000
        ),
    ]

    /// The catalog's rows (`ModelsCatalog`).
    static var seed: [String: Model] {
        Dictionary(uniqueKeysWithValues: seedRows.map { ($0.id, $0) })
    }

    /// The model `id` names. Every listed id has a vendor in front, so a bare
    /// one is the gateway's own: `--model trustedrouter/auto` arrives here as
    /// `auto`. An id the list does not carry is sent as it is.
    public static func model(id: String) -> Model {
        let id = id.contains("/") ? id : "\(providerId)/\(id)"
        return ModelsCatalog.model(provider: providerId, id: id) ?? row(id: id, name: id)
    }

    /// `maxTokens` 0 is "not known", as elsewhere in the catalog.
    static func row(
        id: String,
        name: String,
        reasoning: Bool = true,
        input: [InputModality] = [.text],
        cost: ModelCost = ModelCost(),
        contextWindow: Int = 131_072,
        maxTokens: Int = 0,
        thinkingLevelMap: [String: String?]? = nil
    ) -> Model {
        // What kwwk does for OpenRouter and this gateway takes too.
        var compat = ModelCompat()
        compat.sendSessionAffinityHeaders = true
        compat.sessionAffinityFormat = "openrouter"
        if id.hasPrefix("anthropic/") { compat.cacheControlFormat = "anthropic" }
        // It refuses `prompt_cache_retention`.
        compat.supportsLongCacheRetention = false
        return Model(
            id: id,
            name: name,
            api: "openai-completions",
            provider: providerId,
            baseURL: baseURL,
            reasoning: reasoning,
            input: input,
            cost: cost,
            contextWindow: contextWindow,
            maxTokens: maxTokens,
            compat: compat,
            thinkingLevelMap: thinkingLevelMap
        )
    }

    /// The wire its requests go out on, which names kwwk to the gateway. It
    /// holds no key: one comes with each request.
    static func wire(client: HTTPClient) -> OpenAICompletionsProvider {
        OpenAICompletionsProvider(
            client: client,
            extraHeaders: ProviderAttribution.attributionHeaders(provider: providerId) ?? [:]
        )
    }

    // MARK: - Live list

    /// How long the list is waited for.
    static let listTimeout: TimeInterval = 10

    /// The gateway's models as catalog rows, read live and without a key.
    public static func fetchModels(client: HTTPClient = URLSessionHTTPClient()) async throws -> [Model] {
        let (response, stream) = try await client.stream(
            url: modelsURL,
            method: "GET",
            headers: ["Accept": "application/json"],
            body: nil,
            cancellation: nil,
            timeoutSeconds: listTimeout
        )
        guard response.statusCode == 200 else {
            throw ProviderFailure(message: "\(displayName)'s model list answered \(response.statusCode)")
        }
        var answer = Data()
        for try await chunk in stream {
            answer.append(chunk)
            guard answer.count <= 8 * 1024 * 1024 else {
                throw ProviderFailure(message: "\(displayName)'s model list is too large")
            }
        }
        let models = rows(in: answer)
        guard !models.isEmpty else {
            throw ProviderFailure(message: "\(displayName)'s model list names no models")
        }
        return models
    }

    /// The one public list, under the empty account.
    static let listings = AccountListingCache<[Model]>()

    /// Put the live list in `ModelsCatalog`, at most one read every ten
    /// minutes. A list that cannot be read leaves the catalog as it was.
    public static func refreshCatalog(client: HTTPClient = URLSessionHTTPClient()) async {
        await refreshCatalog(client: client, listings: listings)
    }

    static func refreshCatalog(client: HTTPClient, listings: AccountListingCache<[Model]>) async {
        if let kept = listings.listing(for: "") {
            ModelsCatalog.register(provider: providerId, models: kept)
        } else if let models = try? await fetchModels(client: client) {
            listings.keep(models, for: "")
            ModelsCatalog.register(provider: providerId, models: models)
        }
    }

    /// The models of one list answer that take tools, each id once. An entry
    /// that cannot be read is left out, not the list.
    static func rows(in answer: Data) -> [Model] {
        let root = (try? JSONSerialization.jsonObject(with: answer)) as? [String: Any]
        var seen: Set<String> = []
        return (root?["data"] as? [Any] ?? []).compactMap { entry in
            guard let listed = entry as? [String: Any],
                  let row = row(listed),
                  seen.insert(row.id).inserted else { return nil }
            return row
        }
    }

    private static func row(_ listed: [String: Any]) -> Model? {
        guard let id = listed["id"] as? String, !id.isEmpty else { return nil }
        let parameters = listed["supported_parameters"] as? [String]
        // The agent sends its tools with every request.
        if let parameters, !parameters.contains("tools") { return nil }

        let top = listed["top_provider"] as? [String: Any]
        let contextWindow = tokens(listed["context_length"]) ?? tokens(top?["context_length"]) ?? 131_072
        // A limit of the whole window, or of 90% of it, is an estimate.
        var maxTokens = tokens(top?["max_completion_tokens"]) ?? 0
        if maxTokens >= contextWindow || maxTokens == contextWindow * 9 / 10 { maxTokens = 0 }

        let modalities = (listed["architecture"] as? [String: Any])?["input_modalities"] as? [String] ?? []
        let input = modalities.compactMap(InputModality.init(rawValue:)).filter { $0 != .text }

        let reasoning = listed["reasoning"] as? [String: Any]
        let takesEffort = parameters?.contains("reasoning_effort") ?? false
        let reasons = reasoning != nil || takesEffort || parameters?.contains("reasoning") == true
        return row(
            id: id,
            name: listed["name"] as? String ?? id,
            reasoning: reasons,
            input: [.text] + input,
            cost: cost(listed["pricing"] as? [String: Any] ?? [:]),
            contextWindow: contextWindow,
            maxTokens: maxTokens,
            thinkingLevelMap: reasons ? thinkingLevels(reasoning, takesEffort: takesEffort) : nil
        )
    }

    /// The levels a model names, and no other. One that names none but takes
    /// `reasoning_effort` keeps kwwk's own levels; one that does neither is
    /// offered none.
    private static func thinkingLevels(_ reasoning: [String: Any]?, takesEffort: Bool) -> [String: String?]? {
        let efforts = reasoning?["supported_efforts"] as? [String] ?? []
        var map: [String: String?] = [:]
        if !efforts.isEmpty || !takesEffort {
            for level in ModelThinkingLevel.allCases where level != .off {
                map.updateValue(efforts.contains(level.rawValue) ? level.rawValue : nil, forKey: level.rawValue)
            }
        }
        if reasoning?["mandatory"] as? Bool == true {
            map.updateValue(nil, forKey: "off")
        } else if efforts.contains("none") {
            map["off"] = "none"
        }
        return map.isEmpty ? nil : map
    }

    // MARK: - Prices

    /// The list prices a model by its first tier; each later tier starts
    /// where the one before it ends.
    private static func cost(_ pricing: [String: Any]) -> ModelCost {
        let base = prices(pricing)
        var tiers: [ModelCostTier] = []
        var start: Int?
        for tier in pricing["tiers"] as? [[String: Any]] ?? [] {
            if let start {
                let price = prices(tier)
                tiers.append(ModelCostTier(
                    inputTokensAbove: start,
                    input: price.input,
                    output: price.output,
                    cacheRead: price.cacheRead,
                    cacheWrite: price.input
                ))
            }
            start = tokens(tier["max_prompt_tokens"])
        }
        return ModelCost(
            input: base.input,
            output: base.output,
            cacheRead: base.cacheRead,
            cacheWrite: base.input,
            tiers: tiers.isEmpty ? nil : tiers
        )
    }

    /// Cached tokens with no price of their own count as input.
    private static func prices(_ listed: [String: Any]) -> (input: Double, output: Double, cacheRead: Double) {
        let input = perMillion(listed["prompt"]) ?? 0
        return (input, perMillion(listed["completion"]) ?? 0, perMillion(listed["input_cache_read"]) ?? input)
    }

    /// The list's USD per token as USD per 1M. nil for a missing price, and
    /// for -1: the price is the picked model's.
    private static func perMillion(_ value: Any?) -> Double? {
        guard let price = number(value), price >= 0 else { return nil }
        return (price * 1e12).rounded() / 1e6
    }

    private static func tokens(_ value: Any?) -> Int? {
        guard let count = number(value), count >= 1, count < 1e12 else { return nil }
        return Int(count)
    }

    private static func number(_ value: Any?) -> Double? {
        let number: Double? = switch value {
        case let number as NSNumber: number.doubleValue
        case let text as String: Double(text)
        default: nil
        }
        return number.flatMap { $0.isFinite ? $0 : nil }
    }
}

/// Register TrustedRouter's wire on `APIRegistry.shared` under its scope and
/// return the session's model: `modelOverride`, else `defaultModel` (a login's
/// optional default), else `TrustedRouter.defaultModelId`. The key comes from
/// `authResolver` on each request.
///
/// `listModels` is false for a login that is not the active one at launch; its
/// models are listed when `/model` opens.
func registerTrustedRouter(
    modelOverride: String?,
    defaultModel: String?,
    listModels: Bool,
    client: HTTPClient = URLSessionHTTPClient(),
    listings: AccountListingCache<[Model]> = TrustedRouter.listings,
    authResolver: @escaping @Sendable (Model, String?) async throws -> ResolvedProviderAuth?
) async -> ResolvedAuth {
    if listModels {
        await TrustedRouter.refreshCatalog(client: client, listings: listings)
    }
    await APIRegistry.shared.register(TrustedRouter.wire(client: client), scope: TrustedRouter.providerId)
    let picked = [modelOverride, defaultModel].lazy.compactMap { $0 }.first { !$0.isEmpty }
    let model = TrustedRouter.model(id: picked ?? TrustedRouter.defaultModelId)
    return ResolvedAuth(
        model: model,
        modelLabel: "\(model.id) · \(TrustedRouter.displayName)",
        authResolver: authResolver
    )
}

/// `registerTrustedRouter` for a key held by the caller (an environment
/// variable) rather than a credential store.
public func registerTrustedRouter(apiKey: String, modelOverride: String? = nil) async -> ResolvedAuth {
    await registerTrustedRouter(modelOverride: modelOverride, defaultModel: nil, listModels: true) { _, _ in
        ResolvedProviderAuth(token: apiKey, scheme: .bearer)
    }
}
