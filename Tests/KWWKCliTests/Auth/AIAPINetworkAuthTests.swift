import Foundation
import Testing
@testable import KWWKAI
@testable import KWWKCli

@Suite("AI API login")
struct AIAPINetworkAuthTests {
    private static let id = AIAPINetwork.providerId

    @Test("a stored key starts on the default model, the login's own or the override")
    func storedKey() async throws {
        try await withSharedAPIRegistry {
            await APIRegistry.shared.unregisterScope(Self.id)
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("kwwk-aiapi-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = try OAuthStore(url: dir.appendingPathComponent("oauth.json"))
            try await store.set(OAuthCredentials(access: "aiapi_test", refresh: "", expires: .max), for: Self.id)

            let resolved = try #require(try await registerStored(storeId: Self.id, store: store))
            #expect(resolved.model.id == "deepseek-v4.1-flash")
            let auth = try #require(try await resolved.authResolver?(resolved.model, nil))
            #expect(auth.token == "aiapi_test")
            #expect(auth.scheme == .bearer)
            #expect(await APIRegistry.shared.provider(scope: Self.id, api: "openai-completions") != nil)

            try await store.set(
                OAuthCredentials(access: "aiapi_test", refresh: "", expires: .max, extras: ["defaultModel": .string("glm-5.3-flash")]),
                for: Self.id
            )
            #expect(try await registerStored(storeId: Self.id, store: store)?.model.id == "glm-5.3-flash")
            #expect(try await registerStored(
                storeId: Self.id, store: store, modelOverride: "gpt-6.1-terra"
            )?.model.id == "gpt-6.1-terra")

            await APIRegistry.shared.unregisterScope(Self.id)
        }
    }

    @Test("AIAPI_NETWORK_API_KEY starts on the default or the model named; a generic AI_API_KEY does not", arguments: [
        (nil, "deepseek-v4.1-flash"),
        ("aiapi-network/glm-5.3-flash", "glm-5.3-flash"),
        ("aiapi-network/future-model", "future-model"),
    ] as [(String?, String)])
    func environmentKey(asked: String?, id: String) async throws {
        try await withSharedAPIRegistry {
            await APIRegistry.shared.unregisterScope(Self.id)
            let resolved = try #require(await resolveEnvAuth(
                modelOverride: asked,
                environment: ["AIAPI_NETWORK_API_KEY": "aiapi_env"]
            ))
            #expect(resolved.model.id == id)
            #expect(resolved.model.provider == Self.id)
            #expect(try await resolved.authResolver?(resolved.model, nil)?.token == "aiapi_env")
            #expect(await resolveEnvAuth(modelOverride: asked, environment: ["AI_API_KEY": "other"]) == nil)
            await APIRegistry.shared.unregisterScope(Self.id)
        }
    }
}
