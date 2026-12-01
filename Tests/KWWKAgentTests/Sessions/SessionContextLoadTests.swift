import Foundation
import Testing
@testable import KWWKAgent
@testable import KWWKAI

/// `load(scope: .context)` skips every entry before the newest compaction
/// marker. It must project exactly the context, count and metadata a full
/// replay projects; only the visual history differs.
@Suite("SessionStore context load")
struct SessionContextLoadTests {

    @Test("context load matches a full replay across compactions, rewinds and metadata")
    func matchesFullReplay() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = "mixed"
        let cwd = "/w"

        try await store.append(id: id, cwd: cwd, messages: [user("a"), assistant("b")], model: "m0", provider: "p0")
        try await store.appendMeta(id: id, model: "m1", thinkingLevel: "high")
        try await store.setTitle(id: id, cwd: cwd, title: "before the marker")
        try await store.append(id: id, cwd: cwd, messages: [user("c"), assistant("d"), user("e")])
        try await store.appendCompaction(
            id: id,
            cwd: cwd,
            replacementMessages: [user("summary 1")],
            messagesCompacted: 5,
            reason: .compact
        )
        try await store.append(id: id, cwd: cwd, messages: [assistant("f"), user("g"), assistant("h")])
        try await store.appendCompaction(
            id: id,
            cwd: cwd,
            replacementMessages: [user("summary 1"), assistant("f")],
            messagesCompacted: 2,
            reason: .rewind
        )
        try await store.appendMeta(id: id, provider: "p2")
        try await store.append(id: id, cwd: cwd, messages: [user("i"), assistant("j")])

        let full = try await store.load(id: id)
        let context = try await store.load(id: id, scope: .context)
        #expect(context.messages == full.messages)
        #expect(context.persistedContextCount == full.persistedContextCount)
        #expect(context.model == "m1")
        #expect(context.provider == "p2")
        #expect(context.thinkingLevel == "high")
        #expect(context.title == "before the marker")
        #expect(context.header == full.header)
        #expect(context.displayMessages == context.messages)
        #expect(full.displayMessages != full.messages)
    }

    @Test("a session without a compaction marker replays every entry")
    func noMarker() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.append(id: "plain", cwd: "/w", messages: [user("a"), assistant("b"), user("c")])

        let full = try await store.load(id: "plain")
        let context = try await store.load(id: "plain", scope: .context)
        #expect(context.messages == full.messages)
        #expect(context.persistedContextCount == 3)
    }

    @Test("legacy markers without a reason still project their replacement")
    func legacyMarker() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = "legacy"
        try await store.append(id: id, cwd: "/w", messages: [user("a"), assistant("b"), user("c")])
        try await store.appendCompaction(
            id: id,
            cwd: "/w",
            replacementMessages: [user("a")],
            messagesCompacted: 2,
            reason: .rewind
        )
        try await store.append(id: id, cwd: "/w", message: assistant("d"))
        let file = dir.appendingPathComponent("\(id).jsonl")
        let raw = try String(contentsOf: file, encoding: .utf8)
        try raw.replacingOccurrences(of: #""reason":"rewind","#, with: "")
            .write(to: file, atomically: true, encoding: .utf8)

        let full = try await store.load(id: id)
        let context = try await store.load(id: id, scope: .context)
        #expect(context.messages == full.messages)
        #expect(texts(context.messages) == ["a", "d"])
    }

    @Test("marker-shaped text inside a message is not taken for a marker")
    func markerTextInsideMessage() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = "lookalike"
        try await store.append(id: id, cwd: "/w", message: user("a"))
        try await store.appendCompaction(
            id: id,
            cwd: "/w",
            replacementMessages: [user("summary")],
            messagesCompacted: 1,
            reason: .compact
        )
        try await store.append(id: id, cwd: "/w", messages: [
            user(#"{"type":"compaction"} and "type":"meta" as plain text"#),
            assistant("ok"),
        ])

        let full = try await store.load(id: id)
        let context = try await store.load(id: id, scope: .context)
        #expect(context.messages == full.messages)
        #expect(context.messages.count == 3)
    }

    @Test("an entry before the newest marker is never decoded")
    func skipsEntriesBeforeTheMarker() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = "old-corruption"
        try await store.append(id: id, cwd: "/w", message: user("a"))
        try appendRaw(#"{"message":"not-an-object","timestamp":1,"type":"message"}"#, id: id, dir: dir)
        try await store.appendCompaction(
            id: id,
            cwd: "/w",
            replacementMessages: [user("summary")],
            messagesCompacted: 2,
            reason: .compact
        )
        try await store.append(id: id, cwd: "/w", message: assistant("b"))

        let context = try await store.load(id: id, scope: .context)
        #expect(texts(context.messages) == ["summary", "b"])
        await #expect(throws: SessionStore.SessionStoreError.self) {
            _ = try await store.load(id: id)
        }
    }

    @Test("an undecodable entry after the newest marker throws with its line")
    func throwsAfterTheMarker() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = "new-corruption"
        try await store.append(id: id, cwd: "/w", message: user("a"))
        try await store.appendCompaction(
            id: id,
            cwd: "/w",
            replacementMessages: [user("summary")],
            messagesCompacted: 1,
            reason: .compact
        )
        try appendRaw(#"{"message":"not-an-object","timestamp":1,"type":"message"}"#, id: id, dir: dir)

        let url = dir.appendingPathComponent("\(id).jsonl")
        var caught: SessionStore.SessionStoreError?
        do {
            _ = try await store.load(id: id, scope: .context)
        } catch let error as SessionStore.SessionStoreError {
            caught = error
        }
        #expect(caught == .undecodableEntry(path: url.path, line: 4))
    }

    @Test("resolveResume passes the scope through")
    func resolveResumeScope() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = "resume"
        try await store.append(id: id, cwd: "/w", messages: [user("a"), assistant("b")])
        try await store.appendCompaction(
            id: id,
            cwd: "/w",
            replacementMessages: [user("summary")],
            messagesCompacted: 2,
            reason: .compact
        )
        try await store.append(id: id, cwd: "/w", message: user("c"))

        let resolved = try await store.resolveResume(.id(id), cwd: "/w", scope: .context)
        #expect(resolved.resumed)
        #expect(texts(resolved.messages) == ["summary", "c"])
        #expect(resolved.displayMessages == resolved.messages)
        #expect(resolved.persistedCount == 2)
    }

    @Test("context load across fresh SessionStore preserves pre-compaction metadata from compaction snapshot")
    func freshStorePreservesSnapshotMetadata() async throws {
        let (writer, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = "restarted"
        let cwd = "/w"

        try await writer.append(id: id, cwd: cwd, messages: [user("a"), assistant("b")], model: "m0", provider: "p0")
        try await writer.appendMeta(id: id, model: "m1", thinkingLevel: "high")
        try await writer.setTitle(id: id, cwd: cwd, title: "persisted title")
        try await writer.appendCompaction(
            id: id,
            cwd: cwd,
            replacementMessages: [user("summary")],
            messagesCompacted: 2,
            reason: .compact
        )
        try await writer.appendMeta(id: id, provider: "p2")
        try await writer.append(id: id, cwd: cwd, message: user("after"))

        // A brand-new store (fresh process) with no in-memory cache still sees
        // pre-compaction metadata via the compaction snapshot + post-compaction meta.
        let reader = SessionStore(directory: dir)
        let context = try await reader.load(id: id, scope: .context)
        let full = try await reader.load(id: id, scope: .full)
        #expect(context.messages == full.messages)
        #expect(context.model == "m1")
        #expect(context.provider == "p2")
        #expect(context.thinkingLevel == "high")
        #expect(context.title == "persisted title")
    }

    @Test("tail chunk scan handles tiny chunks, multi-chunk lines, blank lines, and no trailing newline")
    func multiChunkTailBoundaries() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = "chunked"
        let cwd = "/w"
        let bigPayload = String(repeating: "x", count: 512)

        try await store.append(id: id, cwd: cwd, messages: [user("old1"), assistant("old2")], model: "m0", provider: "p0")
        try await store.appendMeta(id: id, model: "m1", thinkingLevel: "medium")
        try await store.appendCompaction(
            id: id,
            cwd: cwd,
            replacementMessages: [user("summary-" + bigPayload)],
            messagesCompacted: 2,
            reason: .compact
        )
        try await store.append(id: id, cwd: cwd, messages: [
            user("after-1-" + bigPayload),
            assistant("after-2"),
        ])

        let url = dir.appendingPathComponent("\(id).jsonl")
        // Inject blank lines and strip the trailing newline to exercise edge cases.
        var raw = try String(contentsOf: url, encoding: .utf8)
        raw = "\n\n" + raw.replacingOccurrences(of: "\n", with: "\n\n")
        while raw.hasSuffix("\n") { raw.removeLast() }
        try raw.write(to: url, atomically: true, encoding: .utf8)

        let full = try await store.load(at: url, scope: .full)
        // Exercise chunk sizes smaller than a single line (32, 64, 127 bytes).
        for chunkSize in [32, 64, 127, 4096] {
            let context = try await store.loadContext(at: url, tailChunkSize: chunkSize)
            #expect(context.messages == full.messages)
            #expect(context.model == "m1")
            #expect(context.provider == "p0")
            #expect(context.thinkingLevel == "medium")
            #expect(context.header == full.header)
        }
    }

    @Test("context load ignores unreadable corruption far before the marker and reports exact line after it")
    func largePrefixNeverReadOnHappyPath() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = "large-prefix"
        let cwd = "/w"

        try await store.create(id: id, cwd: cwd, model: "m0", provider: "p0")
        let url = dir.appendingPathComponent("\(id).jsonl")

        // Write ~2 MiB of invalid non-UTF8 / corrupt JSON lines before the compaction marker.
        // A tail-only reader must never touch or decode them.
        do {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            var garbageLine = Data([0xFF, 0xFE, 0x7B])
            garbageLine.append(Data(repeating: 0x41, count: 64 * 1024))
            garbageLine.append(0x0A)
            for _ in 0..<32 {
                handle.write(garbageLine)
            }
        }

        try await store.appendCompaction(
            id: id,
            cwd: cwd,
            replacementMessages: [user("compacted")],
            messagesCompacted: 32,
            reason: .compact
        )
        try await store.append(id: id, cwd: cwd, message: assistant("live"))

        let context = try await store.load(id: id, scope: .context)
        #expect(texts(context.messages) == ["compacted", "live"])
        #expect(context.persistedContextCount == 2)

        // Appending a corrupt line after the marker still reports its exact 1-based line number:
        // 1 (header) + 32 (garbage lines) + 1 (compaction) + 1 (assistant) + 1 (corrupt) = 36.
        try appendRaw(#"{"message":"bad","timestamp":1,"type":"message"}"#, id: id, dir: dir)
        var caught: SessionStore.SessionStoreError?
        do {
            _ = try await store.load(id: id, scope: .context)
        } catch let error as SessionStore.SessionStoreError {
            caught = error
        }
        #expect(caught == .undecodableEntry(path: url.path, line: 36))
    }

    @Test("header-only session loads empty context")
    func headerOnlySession() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.create(id: "empty", cwd: "/w", model: "m0", provider: "p0")

        let context = try await store.load(id: "empty", scope: .context)
        #expect(context.messages.isEmpty)
        #expect(context.model == "m0")
        #expect(context.provider == "p0")
    }

    @Test("full load skips decoding superseded compaction replacementMessages while preserving displayMessages, rewinds, and metadata")
    func fullLoadSkipsSupersededCompactionsEquivalently() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = "multi-compact-full"
        let cwd = "/w"

        try await store.append(id: id, cwd: cwd, messages: [user("u1"), assistant("a1")], model: "m0", provider: "p0")
        try await store.appendMeta(id: id, model: "m1", thinkingLevel: "medium")
        try await store.setTitle(id: id, cwd: cwd, title: "early title")

        // Superseded compaction #1 (.compact) with a large replacement payload + metadata snapshot.
        let largeBlob = String(repeating: "Z", count: 50_000)
        try await store.appendCompaction(
            id: id,
            cwd: cwd,
            replacementMessages: [user("<previous-session-summary>s1 \(largeBlob)</previous-session-summary>")],
            messagesCompacted: 2,
            reason: .compact
        )
        try await store.append(id: id, cwd: cwd, messages: [
            user("u2"),
            assistant("a2"),
            user(#"lookalike {"type":"compaction","replacementMessages":[1,2,3]} text"#),
            assistant("a3"),
        ])

        // Superseded compaction #2 (.rewind) drops the last 2 display messages (lookalike + a3).
        try await store.appendMeta(id: id, provider: "p1")
        try await store.appendCompaction(
            id: id,
            cwd: cwd,
            replacementMessages: [user("s1"), user("u2"), assistant("a2")],
            messagesCompacted: 2,
            reason: .rewind
        )
        try await store.append(id: id, cwd: cwd, messages: [user("u3"), assistant("a4")])

        // Superseded compaction #3 (.compact) after a title/thinking change.
        try await store.appendMeta(id: id, thinkingLevel: "high", title: "mid title")
        try await store.appendCompaction(
            id: id,
            cwd: cwd,
            replacementMessages: [user("<previous-session-summary>s3 \(largeBlob)</previous-session-summary>")],
            messagesCompacted: 5,
            reason: .compact
        )
        try await store.append(id: id, cwd: cwd, messages: [user("u4"), assistant("a5")])

        // Final compaction #4 (.compact) — the only one whose replacementMessages must project to `messages`.
        try await store.appendCompaction(
            id: id,
            cwd: cwd,
            replacementMessages: [user("<previous-session-summary>final summary</previous-session-summary>"), user("u4"), assistant("a5")],
            messagesCompacted: 3,
            reason: .compact
        )
        try await store.append(id: id, cwd: cwd, message: user("u5"))

        // Reopen with a brand-new SessionStore to guarantee no in-memory cache shortcuts.
        let reopened = SessionStore(directory: dir)
        let full = try await reopened.load(id: id, scope: .full)
        let context = try await reopened.load(id: id, scope: .context)

        #expect(texts(full.messages) == ["<previous-session-summary>final summary</previous-session-summary>", "u4", "a5", "u5"])
        #expect(full.messages == context.messages)
        #expect(full.persistedContextCount == 4)
        #expect(context.persistedContextCount == 4)
        // Display messages include u1, a1, u2, a2 (lookalike + a3 were rewound), u3, a4, u4, a5, u5.
        #expect(texts(full.displayMessages) == ["u1", "a1", "u2", "a2", "u3", "a4", "u4", "a5", "u5"])
        #expect(full.model == "m1")
        #expect(full.provider == "p1")
        #expect(full.thinkingLevel == "high")
        #expect(full.title == "mid title")
        #expect(context.model == full.model)
        #expect(context.provider == full.provider)
        #expect(context.thinkingLevel == full.thinkingLevel)
        #expect(context.title == full.title)

        // Listing should count the raw message entries (11 appended messages) and surface latest meta.
        let info = try #require(await reopened.list().first { $0.id == id })
        #expect(info.messageCount == 11)
        #expect(info.title == "mid title")
        #expect(info.model == "m1")
        #expect(info.provider == "p1")
    }

    @Test("full load preserves legacy (reason == nil) superseded compaction displayMessages behavior")
    func fullLoadHandlesSupersededLegacyCompaction() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = "superseded-legacy"
        let cwd = "/w"

        try await store.append(id: id, cwd: cwd, messages: [user("u1"), assistant("a1"), user("u2")])
        try await store.appendCompaction(
            id: id,
            cwd: cwd,
            replacementMessages: [user("legacy-kept")],
            messagesCompacted: 2,
            reason: .rewind
        )
        try await store.append(id: id, cwd: cwd, message: user("u3"))
        try await store.appendCompaction(
            id: id,
            cwd: cwd,
            replacementMessages: [user("newest-recap")],
            messagesCompacted: 2,
            reason: .compact
        )
        try await store.append(id: id, cwd: cwd, message: assistant("a4"))

        // Strip `"reason":"rewind",` from the first compaction to make it a legacy marker.
        let url = dir.appendingPathComponent("\(id).jsonl")
        let raw = try String(contentsOf: url, encoding: .utf8)
        let mutated = raw.replacingOccurrences(of: #""reason":"rewind","#, with: "")
        #expect(mutated != raw)
        try mutated.write(to: url, atomically: true, encoding: .utf8)

        let full = try await store.load(id: id, scope: .full)
        #expect(texts(full.messages) == ["newest-recap", "a4"])
        // Legacy compaction replaced displayMessages with ["legacy-kept"], then u3 and a4 appended.
        #expect(texts(full.displayMessages) == ["legacy-kept", "u3", "a4"])
    }

    @Test("strippingReplacementMessages handles nested JSON, escapes, and rejects malformed or non-compaction lines")
    func strippingReplacementMessagesEdgeCases() throws {
        let valid = Data(#"{"messagesCompacted":4,"model":"m1","reason":"compact","replacementMessages":[{"content":[{"text":"brackets [ ] { } \"escaped\" \\\\ done","type":"text"}],"role":"user"}],"timestamp":9,"type":"compaction"}"#.utf8)
        let stripped = try #require(SessionStore.strippingReplacementMessages(from: valid))
        let strippedText = String(decoding: stripped, as: UTF8.self)
        #expect(strippedText == #"{"messagesCompacted":4,"model":"m1","reason":"compact","replacementMessages":[],"timestamp":9,"type":"compaction"}"#)

        // Truncated inside replacementMessages -> nil (falls back to strict decode / recovery).
        let truncated = Data(#"{"messagesCompacted":4,"reason":"compact","replacementMessages":[{"text":"cut"#.utf8)
        #expect(SessionStore.strippingReplacementMessages(from: truncated) == nil)

        // Mismatched brace inside replacementMessages -> nil.
        let unbalanced = Data(#"{"messagesCompacted":4,"reason":"compact","replacementMessages":[{"a":1],"timestamp":9,"type":"compaction"}"#.utf8)
        #expect(SessionStore.strippingReplacementMessages(from: unbalanced) == nil)

        // Fused two objects on one line -> nil.
        let fused = Data(#"{"messagesCompacted":1,"reason":"compact","replacementMessages":[],"type":"compaction"}{"type":"message"}"#.utf8)
        #expect(SessionStore.strippingReplacementMessages(from: fused) == nil)

        // Ordinary message whose text mentions `"replacementMessages"` -> nil (not top-level key).
        let messageLine = Data(#"{"message":{"content":[{"text":"\"replacementMessages\":[1,2]","type":"text"}],"role":"user","timestamp":1},"timestamp":1,"type":"message"}"#.utf8)
        #expect(SessionStore.strippingReplacementMessages(from: messageLine) == nil)
    }

    @Test("full load still throws exact line number on a truncated superseded compaction line")
    func fullLoadThrowsOnTruncatedSupersededCompaction() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = "corrupt-superseded-compact"

        try await store.append(id: id, cwd: "/w", message: user("u1"))
        try appendRaw(#"{"messagesCompacted":1,"reason":"compact","replacementMessages":[{"role":"user","content":[{"text":"cut"#, id: id, dir: dir)
        try await store.appendCompaction(
            id: id,
            cwd: "/w",
            replacementMessages: [user("valid-later-compaction")],
            messagesCompacted: 1,
            reason: .compact
        )

        let url = dir.appendingPathComponent("\(id).jsonl")
        var caught: SessionStore.SessionStoreError?
        do {
            _ = try await store.load(id: id, scope: .full)
        } catch let error as SessionStore.SessionStoreError {
            caught = error
        }
        #expect(caught == .undecodableEntry(path: url.path, line: 3))

        // Recovery still repairs the corrupt superseded compaction line on full scope.
        let recovered = try await store.loadRecoveringCorruptEntries(id: id, scope: .full)
        #expect(recovered.recoveredCorruptLines == 1)
        #expect(texts(recovered.loaded.messages) == ["valid-later-compaction"])
        #expect(texts(recovered.loaded.displayMessages) == ["u1"])
    }

    private func tempStore() -> (SessionStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwsess-context-\(UUID().uuidString)")
        return (SessionStore(directory: dir), dir)
    }

    private func appendRaw(_ line: String, id: String, dir: URL) throws {
        let handle = try FileHandle(forWritingTo: dir.appendingPathComponent("\(id).jsonl"))
        defer { try? handle.close() }
        try handle.seekToEnd()
        handle.write(Data((line + "\n").utf8))
    }

    /// Message text only: each constructed message carries its own timestamp.
    private func texts(_ messages: [Message]) -> [String] {
        messages.map { message in
            switch message {
            case .user(let user):
                return user.content.compactMap { if case .text(let t) = $0 { t.text } else { nil } }.joined()
            case .assistant(let assistant):
                return assistant.content.compactMap { if case .text(let t) = $0 { t.text } else { nil } }.joined()
            default:
                return ""
            }
        }
    }

    private func user(_ text: String) -> Message {
        .user(UserMessage(text: text))
    }

    private func assistant(_ text: String) -> Message {
        .assistant(AssistantMessage(
            content: [.text(TextContent(text: text))],
            api: "anthropic",
            provider: "anthropic",
            model: "claude-test"
        ))
    }
}
