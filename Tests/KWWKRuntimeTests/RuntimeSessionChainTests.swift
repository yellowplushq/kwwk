import Foundation
import KWWKAgent
import KWWKAI
import KWWKMCP
import KWWKRuntime
import NIOConcurrencyHelpers
import Testing

/// Lightweight stub `RuntimeSession` for testing `RuntimeSessionChain`
/// same-engine vs cross-engine switching behavior.
private final class MockRuntimeSession: RuntimeSession {
    let runtimeId: RuntimeIdentifier
    let events: AsyncThrowingStream<RuntimeEvent, Error>

    private let state: NIOLockedValueBox<State>
    private struct State {
        var sessionId: String
        var model: String
        var setModelCalls: [String] = []
    }

    init(runtimeId: RuntimeIdentifier, sessionId: String, model: String) {
        self.runtimeId = runtimeId
        let (stream, cont) = AsyncThrowingStream<RuntimeEvent, Error>.makeStream()
        self.events = stream
        cont.finish()
        self.state = NIOLockedValueBox(State(sessionId: sessionId, model: model))
    }

    var runtimeSessionId: String { get async { state.withLockedValue { $0.sessionId } } }
    var currentModel: String { get async { state.withLockedValue { $0.model } } }
    var setModelCalls: [String] { state.withLockedValue { $0.setModelCalls } }

    func sendPrompt(_ text: String, options: RuntimePromptOptions) async throws {}
    func steer(_ text: String) async throws {}
    func setModel(_ model: String) async throws {
        state.withLockedValue {
            $0.model = model
            $0.setModelCalls.append(model)
        }
    }
    func abort() async {}
    func close() async {}
    func idleCheck() async -> RuntimeIdleState { RuntimeIdleState(isIdle: true) }
}

@Suite("RuntimeSessionChain and KeptTranscript")
struct RuntimeSessionChainTests {
    @Test("sidecars .chain.json and .kept.jsonl preserve SessionStore v1 compatibility")
    func sidecarsPreserveSessionStoreV1() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-chain-test-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionId = "sess-v1-compat"
        let store = SessionStore(directory: dir)
        try await store.create(id: sessionId, cwd: dir.path, model: "claude-sonnet-5", provider: "anthropic")
        try await store.append(
            id: sessionId,
            cwd: dir.path,
            message: .user(UserMessage(text: "Hello from v1")),
            model: "claude-sonnet-5",
            provider: "anthropic"
        )

        let chain = RuntimeSessionChain(directory: dir, sessionId: sessionId)
        try await chain.recordTurn(role: .user, text: "Hello from v1", runtimeId: .native, model: "claude-sonnet-5")
        try await chain.recordTurn(role: .assistant, text: "Hi there!", runtimeId: .native, model: "claude-sonnet-5")
        let seg1 = try await chain.rollSegment(
            runtimeId: .native,
            runtimeSessionId: sessionId,
            model: "claude-sonnet-5"
        )
        #expect(seg1.keptOffset == 2)

        // Verify sidecar files exist next to `<id>.jsonl`.
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(sessionId).chain.json").path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(sessionId).kept.jsonl").path))

        // SessionStore v1 MUST still load and list cleanly with zero undecodableEntry errors!
        let loaded = try await store.load(id: sessionId, scope: .full)
        #expect(loaded.header.id == sessionId)
        #expect(loaded.messages.count == 1)

        let listed = await store.list()
        #expect(listed.count == 1)
        #expect(listed[0].id == sessionId)
    }

    @Test("same-engine switch updates in place; cross-engine switch rolls a new segment immediately")
    func sameEngineVsCrossEngineSwitch() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-switch-test-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let chain = RuntimeSessionChain(directory: dir, sessionId: "sess-switch")
        let nativeSession = MockRuntimeSession(runtimeId: .native, sessionId: "nat-1", model: "claude-sonnet-5")
        _ = try await chain.rollSegment(runtimeId: .native, runtimeSessionId: "nat-1", model: "claude-sonnet-5")
        try await chain.recordTurn(role: .user, text: "Turn 0", runtimeId: .native, model: "claude-sonnet-5")
        try await chain.recordTurn(role: .assistant, text: "Reply 0", runtimeId: .native, model: "claude-sonnet-5")

        // Same-engine switch: stays on nativeSession and calls setModel in-place.
        let sameResult = try await chain.switchRuntimeOrModel(
            to: .native,
            model: "claude-opus-4-8",
            currentSession: nativeSession
        ) { _, _, _ in
            Issue.record("same-engine switch must not open a new session")
            return MockRuntimeSession(runtimeId: .native, sessionId: "unexpected", model: "")
        }
        #expect(sameResult.rolledSegment == nil)
        #expect(nativeSession.setModelCalls == ["claude-opus-4-8"])
        #expect(try await chain.segments().count == 1)
        #expect(try await chain.activeSegment()?.model == "claude-opus-4-8")

        // Cross-engine switch: rolls a new segment at keptOffset == 2 immediately.
        let crossResult = try await chain.switchRuntimeOrModel(
            to: .agy,
            model: "gemini-3.5-pro",
            currentSession: nativeSession
        ) { runtime, model, keptOffset in
            #expect(runtime == .agy)
            #expect(model == "gemini-3.5-pro")
            #expect(keptOffset == 2)
            return MockRuntimeSession(runtimeId: .agy, sessionId: "agy-42", model: model)
        }
        let rolled = try #require(crossResult.rolledSegment)
        #expect(rolled.runtimeId == .agy)
        #expect(rolled.runtimeSessionId == "agy-42")
        #expect(rolled.keptOffset == 2)

        // Reload from disk to verify persistence.
        let reloaded = RuntimeSessionChain(directory: dir, sessionId: "sess-switch")
        let state = try await reloaded.load()
        #expect(state.segments.count == 2)
        #expect(state.segments[0].model == "claude-opus-4-8")
        #expect(state.segments[1].runtimeId == .agy)
        #expect(state.segments[1].keptOffset == 2)
    }

    @Test("session_history tool paginates, tails, searches, and reports segments")
    func sessionHistoryTool() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-history-tool-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let chain = RuntimeSessionChain(directory: dir, sessionId: "sess-hist")
        _ = try await chain.rollSegment(runtimeId: .native, runtimeSessionId: "s1", model: "m1")
        try await chain.recordTurn(role: .user, text: "First question about authentication", runtimeId: .native, model: "m1")
        try await chain.recordTurn(role: .assistant, text: "Use PKCE with loopback", runtimeId: .native, model: "m1")
        try await chain.recordTurn(role: .user, text: "Second question about SQLite WAL", runtimeId: .agy, model: "m2")
        try await chain.recordTurn(role: .assistant, text: "Reject active WAL files", runtimeId: .agy, model: "m2")

        let tool = SessionHistoryTool.makeAgentTool(transcript: chain.keptTranscript, chain: chain)

        // Paginate forward
        let page1 = try await tool.execute("c1", .object(["offset": 0, "limit": 2]), nil, nil)
        let page1Text = page1.content.compactMap { if case .text(let t) = $0 { return t.text } else { return nil } }.joined()
        #expect(page1Text.contains("showing turns 0–1 of 4"))
        #expect(page1Text.contains("hasMore: true"))
        #expect(page1Text.contains("First question"))
        #expect(!page1Text.contains("SQLite WAL"))

        // Tail
        let tailRes = try await tool.execute("c2", .object(["tail": 1, "include_segments": true]), nil, nil)
        let tailText = tailRes.content.compactMap { if case .text(let t) = $0 { return t.text } else { return nil } }.joined()
        #expect(tailText.contains("[3] assistant"))
        #expect(tailText.contains("Segments:"))
        #expect(tailText.contains("model=m1"))

        // Query search
        let queryRes = try await tool.execute("c3", .object(["query": "PKCE"]), nil, nil)
        let queryText = queryRes.content.compactMap { if case .text(let t) = $0 { return t.text } else { return nil } }.joined()
        #expect(queryText.contains("Use PKCE with loopback"))
        #expect(!queryText.contains("SQLite WAL"))
    }
}
