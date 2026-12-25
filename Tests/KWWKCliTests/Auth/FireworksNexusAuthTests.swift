import Foundation
import Testing
@testable import KWWKAI
@testable import KWWKCli

@Suite("Fireworks Nexus login")
struct FireworksNexusAuthTests {
    private static let id = FireworksNexus.providerId

    @Test("a stored key starts on auto, its default model or the override, with both wires registered")
    func storedKey() async throws {
        try await withSharedAPIRegistry {
            await APIRegistry.shared.unregisterScope(Self.id)
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("kwwk-nexus-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = try OAuthStore(url: dir.appendingPathComponent("oauth.json"))
            try await store.set(OAuthCredentials(access: "fw_test", refresh: "", expires: .max), for: Self.id)

            let resolved = try #require(try await registerStored(storeId: Self.id, store: store))
            #expect(resolved.model == FireworksNexus.auto)
            #expect(resolved.modelLabel == "Nexus Auto · Fireworks Nexus")
            let auth = try #require(try await resolved.authResolver?(resolved.model, nil))
            #expect(auth.token == "fw_test")
            #expect(auth.scheme == .bearer)
            for api in FireworksNexus.wires {
                #expect(await APIRegistry.shared.provider(scope: Self.id, api: api) is FireworksNexusRequestProvider)
            }

            try await store.set(
                OAuthCredentials(access: "fw_test", refresh: "", expires: .max, extras: ["defaultModel": .string("glm-5p3")]),
                for: Self.id
            )
            let stored = try #require(try await registerStored(storeId: Self.id, store: store))
            #expect(stored.model.id == "accounts/fireworks/models/glm-5p3")
            #expect(stored.model.api == "openai-completions")
            let override = try #require(try await registerStored(
                storeId: Self.id, store: store, modelOverride: "auto"
            ))
            #expect(override.model.id == "auto")

            await APIRegistry.shared.unregisterScope(Self.id)
        }
    }

    @Test("FIREWORKS_NEXUS_API_KEY starts on auto or the model named", arguments: [
        (nil, "auto"),
        ("fireworks-nexus/glm-5p3", "accounts/fireworks/models/glm-5p3"),
        ("fireworks-nexus/accounts/fireworks/models/kimi-k3", "accounts/fireworks/models/kimi-k3"),
    ] as [(String?, String)])
    func environmentKey(asked: String?, id: String) async throws {
        try await withSharedAPIRegistry {
            await APIRegistry.shared.unregisterScope(Self.id)
            let resolved = try #require(await resolveEnvAuth(
                modelOverride: asked,
                environment: ["FIREWORKS_NEXUS_API_KEY": "fw_env"]
            ))
            #expect(resolved.model.id == id)
            #expect(resolved.model.provider == Self.id)
            #expect(resolved.modelLabel.hasSuffix("Fireworks Nexus (env)"))
            #expect(try await resolved.authResolver?(resolved.model, nil)?.token == "fw_env")
            await APIRegistry.shared.unregisterScope(Self.id)
        }
    }

    @Test("Nexus is an API-key login apart from plain Fireworks")
    func listed() {
        guard case .apiKey(let fields, let extrasKeys)? = loginProviders.first(where: { $0.id == Self.id })?.flow else {
            Issue.record("fireworks-nexus has no API-key login")
            return
        }
        #expect(fields.map(\.key) == ["apiKey", "defaultModel"])
        #expect(extrasKeys == ["defaultModel"])
        #expect(providerDisplayName(forStoreId: Self.id) == "Fireworks Nexus")
        #expect(EnvAPIKeys.envVars[Self.id] == ["FIREWORKS_NEXUS_API_KEY"])
        #expect(EnvAPIKeys.envVars["fireworks"] == ["FIREWORKS_API_KEY"])
    }
}
