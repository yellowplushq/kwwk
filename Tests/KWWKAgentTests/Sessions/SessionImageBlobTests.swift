import Foundation
import Testing
@testable import KWWKAgent
@testable import KWWKAI

@Suite("SessionStore image blob externalization")
struct SessionImageBlobTests {

    private func tempStore() -> (SessionStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwsess-blobs-\(UUID().uuidString)")
        return (SessionStore(directory: dir), dir)
    }

    /// Generates a deterministic valid-base64 payload strictly larger than
    /// `SessionStore.externalBlobThresholdBytes`.
    private func largeBase64(_ seed: String, bytes: Int = 24 * 1024) -> String {
        let pattern = Data(seed.utf8)
        var raw = Data(capacity: bytes)
        while raw.count < bytes {
            raw.append(pattern)
        }
        return raw.prefix(bytes).base64EncodedString()
    }

    @Test("large images in user, assistant, and toolResult externalize to .blobs and round-trip identically")
    func largeImagesExternalizeAndRoundTrip() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let id = "sess-ext-rt"
        let userImg = ImageContent(data: largeBase64("USER-IMG-1-"), mimeType: "image/png")
        let assistantImg = ImageContent(
            data: largeBase64("ASST-IMG-2-"),
            mimeType: "image/webp",
            thoughtSignature: "gemini-sig-xyz"
        )
        let toolImg = ImageContent(data: largeBase64("TOOL-IMG-3-"), mimeType: "image/jpeg")

        let messages: [Message] = [
            .user(UserMessage(content: [
                .text(TextContent(text: "inspect this")),
                .image(userImg),
            ])),
            .assistant(AssistantMessage(
                content: [
                    .text(TextContent(text: "generated")),
                    .image(assistantImg),
                ],
                api: "google-generative-ai",
                provider: "google",
                model: "gemini-3-pro"
            )),
            .toolResult(ToolResultMessage(
                toolCallId: "shot-1",
                toolName: "screenshot",
                content: [
                    .text(TextContent(text: "captured")),
                    .image(toolImg),
                ]
            )),
        ]

        try await store.append(id: id, cwd: "/w", messages: messages)

        // JSONL file must NOT contain the huge base64 payloads and stays tiny.
        let jsonlURL = dir.appendingPathComponent("\(id).jsonl")
        let jsonlBytes = try Data(contentsOf: jsonlURL)
        #expect(jsonlBytes.count < 4_096, "JSONL should store tiny blob refs, got \(jsonlBytes.count) B")
        let jsonlText = String(decoding: jsonlBytes, as: UTF8.self)
        #expect(jsonlText.contains(SessionStore.blobReferencePrefix))
        #expect(!jsonlText.contains(String(userImg.data.prefix(128))))
        #expect(!jsonlText.contains(String(assistantImg.data.prefix(128))))
        #expect(!jsonlText.contains(String(toolImg.data.prefix(128))))

        // .blobs directory contains 3 distinct content-addressed 0600 files.
        let blobsDir = dir.appendingPathComponent(SessionStore.blobsDirectoryName)
        let blobFiles = try FileManager.default.contentsOfDirectory(atPath: blobsDir.path)
        #expect(blobFiles.count == 3)
        for name in blobFiles {
            let mode = try #require(
                (try FileManager.default.attributesOfItem(
                    atPath: blobsDir.appendingPathComponent(name).path
                )[.posixPermissions]) as? Int
            )
            #expect(mode == 0o600)
        }

        // SessionStore.list() ignores .blobs/ and counts the 3 messages.
        let listed = await store.list()
        #expect(listed.count == 1)
        #expect(listed[0].messageCount == 3)

        // Full and context loads both hydrate back to exact bit-for-bit equality.
        let reopened = SessionStore(directory: dir)
        let full = try await reopened.load(id: id, scope: .full)
        #expect(full.messages == messages)
        #expect(full.displayMessages == messages)

        let ctx = try await reopened.load(id: id, scope: .context)
        #expect(ctx.messages == messages)
    }

    @Test("small images at or below threshold stay inline without creating .blobs")
    func smallImagesStayInline() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let id = "sess-small-inline"
        let small = ImageContent(data: String(repeating: "A", count: 1024), mimeType: "image/png")
        let msg = Message.toolResult(ToolResultMessage(
            toolCallId: "t1",
            toolName: "read",
            content: [.image(small)]
        ))
        try await store.append(id: id, cwd: "/w", message: msg)

        let blobsDir = dir.appendingPathComponent(SessionStore.blobsDirectoryName)
        #expect(!FileManager.default.fileExists(atPath: blobsDir.path))
        let loaded = try await store.load(id: id)
        #expect(loaded.messages == [msg])
    }

    @Test("identical images across turns and compactions deduplicate to one blob file")
    func deduplicatesAcrossMessagesAndCompactions() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let id = "sess-dedup"
        let sameImg = ImageContent(data: largeBase64("REPEATED-SCREENSHOT-"), mimeType: "image/png")
        let shot = Message.toolResult(ToolResultMessage(
            toolCallId: "c1",
            toolName: "browser_screenshot",
            content: [.image(sameImg)]
        ))

        try await store.append(id: id, cwd: "/w", messages: [shot, shot])
        try await store.appendCompaction(
            id: id,
            cwd: "/w",
            replacementMessages: [.user(UserMessage(text: "summary")), shot],
            messagesCompacted: 1,
            reason: .compact
        )
        try await store.appendCompaction(
            id: id,
            cwd: "/w",
            replacementMessages: [.user(UserMessage(text: "summary 2")), shot],
            messagesCompacted: 2,
            reason: .compact
        )

        let blobsDir = dir.appendingPathComponent(SessionStore.blobsDirectoryName)
        let blobFiles = try FileManager.default.contentsOfDirectory(atPath: blobsDir.path)
        #expect(blobFiles.count == 1)

        let jsonlSize = try Data(contentsOf: dir.appendingPathComponent("\(id).jsonl")).count
        #expect(jsonlSize < 4_096)

        let full = try await store.load(id: id, scope: .full)
        #expect(full.messages.count == 2)
        #expect(full.messages[1] == shot)
        #expect(full.displayMessages == [shot, shot])

        let ctx = try await store.load(id: id, scope: .context)
        #expect(ctx.messages == full.messages)
    }

    @Test("legacy inline base64 JSONL without .blobs remains 100% readable")
    func legacyInlineBase64RemainsReadable() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let id = "sess-legacy-inline"
        let bigImg = ImageContent(data: largeBase64("LEGACY-INLINE-"), mimeType: "image/png")
        let msg = Message.toolResult(ToolResultMessage(
            toolCallId: "legacy-1",
            toolName: "read",
            content: [.image(bigImg)]
        ))

        // Write a raw v1 JSONL file directly with inline base64 (bypassing externalization).
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let headerLine = try encoder.encode(SessionStore.Header(id: id, cwd: "/w"))
        let entryLine = try encoder.encode(SessionStore.Entry.message(timestamp: 1_000, message: msg))
        var raw = Data()
        raw.append(headerLine)
        raw.append(0x0A)
        raw.append(entryLine)
        raw.append(0x0A)
        try raw.write(to: dir.appendingPathComponent("\(id).jsonl"))

        let full = try await store.load(id: id, scope: .full)
        #expect(full.messages == [msg])
        let ctx = try await store.load(id: id, scope: .context)
        #expect(ctx.messages == [msg])
    }

    @Test("missing or corrupted blob files degrade cleanly to placeholder text without breaking load")
    func missingAndCorruptBlobsDegradeGracefully() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let id = "sess-blob-recovery"
        let okImg = ImageContent(data: largeBase64("GOOD-IMAGE-"), mimeType: "image/png")
        let missingImg = ImageContent(data: largeBase64("MISSING-IMAGE-"), mimeType: "image/png")
        let corruptImg = ImageContent(data: largeBase64("CORRUPT-IMAGE-"), mimeType: "image/png")

        try await store.append(id: id, cwd: "/w", messages: [
            .user(UserMessage(content: [.text(TextContent(text: "u1")), .image(okImg)])),
            .toolResult(ToolResultMessage(toolCallId: "t-miss", toolName: "read", content: [.image(missingImg)])),
            .assistant(AssistantMessage(
                content: [.image(corruptImg), .text(TextContent(text: "kept"))],
                api: "google-generative-ai",
                provider: "google",
                model: "gemini-3-pro"
            )),
        ])

        let blobsDir = dir.appendingPathComponent(SessionStore.blobsDirectoryName)
        let missingDigest = SessionStore.sha256Hex(of: Data(missingImg.data.utf8))
        let corruptDigest = SessionStore.sha256Hex(of: Data(corruptImg.data.utf8))

        // Delete one blob and tamper with the second.
        try FileManager.default.removeItem(at: blobsDir.appendingPathComponent(missingDigest))
        try Data("tampered-bytes".utf8).write(to: blobsDir.appendingPathComponent(corruptDigest))

        // Also inject a malformed/traversal blob reference directly into the JSONL.
        let traversalMsg = Message.user(UserMessage(content: [
            .image(ImageContent(data: "\(SessionStore.blobReferencePrefix)../etc/passwd", mimeType: "image/png")),
        ]))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var badLine = try encoder.encode(SessionStore.Entry.message(timestamp: 2_000, message: traversalMsg))
        badLine.append(0x0A)
        let handle = try FileHandle(forUpdating: dir.appendingPathComponent("\(id).jsonl"))
        try handle.seekToEnd()
        try handle.write(contentsOf: badLine)
        try handle.close()

        let loaded = try await store.load(id: id)
        #expect(loaded.messages.count == 4)

        // Message 0: intact image hydrated cleanly.
        guard case .user(let u0) = loaded.messages[0] else {
            Issue.record("expected user 0"); return
        }
        #expect(u0.content == [.text(TextContent(text: "u1")), .image(okImg)])

        // Message 1: missing blob degraded to placeholder text (no invalid base64).
        guard case .toolResult(let t1) = loaded.messages[1] else {
            Issue.record("expected toolResult 1"); return
        }
        #expect(t1.content == [.text(TextContent(text: SessionStore.unavailableImageBlobPlaceholder))])

        // Message 2: corrupted blob degraded, sibling text preserved.
        guard case .assistant(let a2) = loaded.messages[2] else {
            Issue.record("expected assistant 2"); return
        }
        #expect(a2.content == [
            .text(TextContent(text: SessionStore.unavailableImageBlobPlaceholder)),
            .text(TextContent(text: "kept")),
        ])

        // Message 3: traversal ref rejected and degraded cleanly.
        guard case .user(let u3) = loaded.messages[3] else {
            Issue.record("expected user 3"); return
        }
        #expect(u3.content == [.text(TextContent(text: SessionStore.unavailableImageBlobPlaceholder))])
    }

    @Test("SessionRecorder rewriteRemovingImages and corrupt-entry recovery work with externalized blobs")
    func rewriteAndCorruptLineRecoveryWithBlobs() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let id = "sess-blob-corrupt-line"
        let bigImg = ImageContent(data: largeBase64("SURVIVES-RECOVERY-"), mimeType: "image/png")
        let imgMsg = Message.toolResult(ToolResultMessage(
            toolCallId: "shot-recover",
            toolName: "screenshot",
            content: [.image(bigImg)]
        ))
        try await store.append(id: id, cwd: "/w", message: imgMsg)

        // Append a truncated corrupt line after the externalized image entry.
        let url = dir.appendingPathComponent("\(id).jsonl")
        let handle = try FileHandle(forUpdating: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"message":{"role":"assistant","truncated"#.utf8))
        try handle.close()

        let recovered = try await store.resolveResume(.id(id), cwd: "/w", freshId: id, scope: .context)
        #expect(recovered.resumed)
        #expect(recovered.recoveredCorruptLines == 1)
        #expect(recovered.messages == [imgMsg])

        // Removing images via SessionRecorder strips the externalized ref from JSONL.
        let recorder = SessionRecorder(store: store, sessionId: id, cwd: "/w", persistedCount: 1)
        let removed = await recorder.rewriteRemovingImages()
        #expect(removed == 1)

        let afterRemoval = try await store.load(id: id)
        guard case .toolResult(let stripped) = afterRemoval.messages.first else {
            Issue.record("expected stripped toolResult"); return
        }
        #expect(stripped.content == [.text(TextContent(text: "[image removed]"))])
        let rawAfter = try String(contentsOf: url, encoding: .utf8)
        #expect(!rawAfter.contains(SessionStore.blobReferencePrefix))
    }
}
