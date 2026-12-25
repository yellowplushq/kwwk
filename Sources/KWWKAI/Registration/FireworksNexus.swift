import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Fireworks Nexus: a Fireworks coding subscription with an account and keys
/// of its own (nexus.fireworks.ai). Its key is refused by the platform's
/// features and a platform key carries no Nexus plan, so it is a provider
/// apart from `fireworks`, though both use the same `/inference` endpoints
/// (https://docs.fireworks.ai/nexus/apis-and-sdks).
///
/// It serves Fireworks' open models plus `auto`, Nexus Auto, which picks a
/// model for each user turn. The catalog is therefore `auto` and the bundled
/// `fireworks` entries but Spot's, each on the wire its entry names.
public enum FireworksNexus {
    /// Store id, `model.provider` scope and catalog key alike.
    public static let providerId = "fireworks-nexus"
    public static let displayName = "Fireworks Nexus"
    public static let rootURL = "https://api.fireworks.ai/inference"
    /// The one Nexus Auto id Fireworks documents; its former name,
    /// `firerouter`, is retired there.
    public static let defaultModelId = "auto"

    /// The wires the catalog's entries use.
    public static let wires = ["anthropic-messages", "openai-completions"]

    /// Where `api` is served. The Anthropic transport appends `/v1/messages`
    /// itself.
    public static func baseURL(for api: String) -> String {
        api == "anthropic-messages" ? rootURL : rootURL + "/v1"
    }

    /// Nexus Auto. The window, output cap and image input are what the Nexus
    /// CLI writes into other harnesses
    /// (https://docs.fireworks.ai/nexus/harnesses/opencode). Cost stays zero:
    /// the price follows the model that served the turn.
    public static let auto = Model(
        id: defaultModelId,
        name: "Nexus Auto",
        api: "anthropic-messages",
        provider: providerId,
        baseURL: rootURL,
        reasoning: true,
        input: [.text, .image],
        cost: ModelCost(),
        contextWindow: 1_048_575,
        maxTokens: 131_072,
        compat: {
            // Fireworks' Anthropic endpoint, as the `fireworks` entries
            // declare it.
            var compat = ModelCompat()
            compat.allowEmptySignature = true
            compat.forceAdaptiveThinking = true
            compat.sendSessionAffinityHeaders = true
            compat.supportsCacheControlOnTools = false
            compat.supportsEagerToolInputStreaming = false
            compat.supportsLongCacheRetention = false
            return compat
        }(),
        thinkingLevelMap: [
            "off": "none",
            "minimal": nil,
            "low": "low",
            "medium": "medium",
            "high": "high",
            "xhigh": "xhigh",
            "max": "max",
        ]
    )

    /// `auto` and every `fireworks` entry on a wire Nexus registers, less the
    /// Spot tier: a Nexus key is refused every `-spot` router (403), though
    /// Fireworks' model list names them for it.
    static func catalog(fireworks: [String: Model]) -> [String: Model] {
        var out = fireworks.filter {
            wires.contains($0.value.api) && !$0.key.hasSuffix("-spot")
        }.mapValues { model in
            var nexus = model
            nexus.provider = providerId
            nexus.baseURL = baseURL(for: model.api)
            return nexus
        }
        out[auto.id] = auto
        return out
    }

    /// The model `id` names. Fireworks takes a full id
    /// (`accounts/fireworks/models/glm-5p3`) or its last part (`glm-5p3`,
    /// `glm-latest`), so the short form finds the full one's entry. An id the
    /// catalog does not carry yet is sent as it is, described as `auto`.
    public static func model(id: String) -> Model {
        if let listed = ModelsCatalog.model(provider: providerId, id: id) { return listed }
        for kind in ["models", "routers"] {
            if let listed = ModelsCatalog.model(provider: providerId, id: "accounts/fireworks/\(kind)/\(id)") {
                return listed
            }
        }
        var model = auto
        model.id = id
        model.name = id
        return model
    }
}

extension ProviderVariants {
    /// One provider per wire Nexus serves, each sending the key as a bearer
    /// token and each wrapped in `FireworksNexusRequestProvider`.
    public static func fireworksNexusProviders(
        apiKey: String?,
        client: HTTPClient = URLSessionHTTPClient()
    ) -> [any APIProvider] {
        let bearer: @Sendable (String) -> [String: String] = { key in
            ["Authorization": bearerHeaderValue(key)]
        }
        let wires: [any APIProvider] = [
            AnthropicProvider(client: client, defaultAPIKey: apiKey, authHeaderBuilder: bearer),
            OpenAICompletionsProvider(client: client, defaultAPIKey: apiKey, authHeaderBuilder: bearer),
        ]
        return wires.map { FireworksNexusRequestProvider(base: $0) }
    }
}

/// Sends each request to its wire's own base. A `/model` pick keeps the
/// session's `baseURL`, and Nexus's two wires differ there, so without this a
/// session started on `auto` would ask for `glm-5p3` at a path that does not
/// exist.
struct FireworksNexusRequestProvider: APIProvider, APIProviderSessionLifecycle {
    let base: any APIProvider

    var api: String { base.api }

    func stream(model: Model, context: Context, options: StreamOptions?) -> AssistantMessageStream {
        var routed = model
        routed.baseURL = FireworksNexus.baseURL(for: api)
        return base.stream(model: routed, context: context, options: options)
    }

    func closeSession(sessionId: String) async {
        await (base as? any APIProviderSessionLifecycle)?.closeSession(sessionId: sessionId)
    }
}

/// Register Nexus's wires on `APIRegistry.shared` under its scope and return
/// the session's model: `modelOverride`, else `defaultModel` (a login's
/// optional default), else `auto`. The registered wires hold no key: it comes
/// from `authResolver` on each request.
func registerFireworksNexus(
    modelOverride: String?,
    defaultModel: String?,
    authResolver: @escaping @Sendable (Model, String?) async throws -> ResolvedProviderAuth?
) async -> ResolvedAuth {
    for provider in ProviderVariants.fireworksNexusProviders(apiKey: nil) {
        await APIRegistry.shared.register(provider, scope: FireworksNexus.providerId)
    }
    let picked = [modelOverride, defaultModel].lazy.compactMap { $0 }.first { !$0.isEmpty }
    let model = FireworksNexus.model(id: picked ?? FireworksNexus.defaultModelId)
    return ResolvedAuth(
        model: model,
        modelLabel: "\(model.name) · \(FireworksNexus.displayName)",
        authResolver: authResolver
    )
}

/// `registerFireworksNexus` for a key held by the caller (an environment
/// variable) rather than a credential store.
public func registerFireworksNexus(apiKey: String, modelOverride: String? = nil) async -> ResolvedAuth {
    await registerFireworksNexus(modelOverride: modelOverride, defaultModel: nil) { _, _ in
        ResolvedProviderAuth(token: apiKey, scheme: .bearer)
    }
}
