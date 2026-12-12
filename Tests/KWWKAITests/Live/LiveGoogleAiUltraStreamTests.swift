import Foundation
import Testing
@testable import KWWKAI

/// Explicit opt-in only (`KWWK_LIVE_GOOGLE_AI_ULTRA=1`): streams one reply on
/// the stored Google AI Ultra login and prints when each kind of event
/// arrived, so a stream that only shows up at the end is visible. No
/// credentials or reply text are printed.
@Suite("Google AI Ultra live stream", .serialized)
struct LiveGoogleAiUltraStreamTests {
    @Test func eventsArriveAsTheyStream() async throws {
        guard ProcessInfo.processInfo.environment["KWWK_LIVE_GOOGLE_AI_ULTRA"] == "1" else { return }
        let store = try OAuthStore(url: OAuthStore.defaultURL())
        let registered = try #require(try await registerStored(storeId: "google-ai-ultra", store: store, primeToken: false))
        let auth = try await registered.authResolver?(registered.model, nil)
        var options = StreamOptions(resolvedAuth: auth)
        options.reasoning = .medium
        let withTools = ProcessInfo.processInfo.environment["KWWK_LIVE_TOOLS"] == "1"
        let tools = withTools ? [Tool(name: "read_file", description: "Read a file from disk", parameters: .object([
            "type": "object", "properties": .object(["path": .object(["type": "string"])]), "required": .array(["path"]),
        ]))] : nil
        let events = try await stream(model: registered.model, context: Context(
            systemPrompt: withTools ? "You are a coding agent. Use tools when needed." : nil,
            messages: [.user(UserMessage(text: "Explain in about 300 words why the sky is blue."))],
            tools: tools
        ), options: options)
        let start = Date()
        var timeline: [(Double, String)] = []
        for await event in events {
            let t = Date().timeIntervalSince(start)
            switch event {
            case .thinkingStart: timeline.append((t, "thinking_start"))
            case .thinkingDelta(_, let d, _): timeline.append((t, "thinking_delta \(d.count)"))
            case .thinkingEnd: timeline.append((t, "thinking_end"))
            case .textStart: timeline.append((t, "text_start"))
            case .textDelta(_, let d, _): timeline.append((t, "text_delta \(d.count)"))
            case .textEnd: timeline.append((t, "text_end"))
            case .done, .error: timeline.append((t, event.type))
            default: break
            }
        }
        for (t, label) in timeline { print(String(format: "%7.3fs %@", t, label)) }
        let result = await events.result()
        #expect(result.stopReason == .stop)
    }
}
