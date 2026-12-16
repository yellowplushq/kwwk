import Foundation
import Testing
@testable import KWWKAgent
@testable import KWWKAI

@Suite("Agent loop: assistant images")
struct AssistantImageStreamTests {
    @Test("a generated image reaches subscribers and stays in the transcript")
    func imageReachesSubscribers() async throws {
        let registration = await registerFauxProvider()
        defer { registration.unregister() }
        let image = ImageContent(data: "iVBORw0KGgo=", mimeType: "image/png")
        registration.setResponses([
            .message(fauxAssistantMessage(blocks: [fauxText("Here it is."), .image(image)])),
        ])

        let agent = Agent(initialState: AgentInitialState(model: registration.getModel()))
        let updates = EventLog()
        _ = agent.subscribe { event, _ in
            if case .messageUpdate(_, let update) = event { await updates.append(update.type) }
        }
        try await agent.prompt("Draw a dot.")

        #expect(await updates.values().contains("image"))
        guard case .assistant(let reply)? = agent.state.messages.last else {
            Issue.record("expected the assistant reply last")
            return
        }
        #expect(reply.content.contains(.image(image)))
    }
}
