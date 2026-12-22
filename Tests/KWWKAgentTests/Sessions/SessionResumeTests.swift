import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import KWWKAI
import Testing
@testable import KWWKAgent

private final class LockedAttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

@Suite("SessionResume resolution")
struct SessionResumeTests {
    private func tempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-resume-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("pickInteractive resolves to a fresh session at the agent layer")
    func pickInteractiveFallsBackFresh() async throws {
        let store = SessionStore(directory: tempDir())
        let r = try await store.resolveResume(.pickInteractive, cwd: "/x", freshId: "FIX")
        #expect(r.sessionId == "FIX")
        #expect(r.resumed == false)
    }

    @Test("none resolves to a fresh session")
    func noneFresh() async throws {
        let store = SessionStore(directory: tempDir())
        let r = try await store.resolveResume(.none, cwd: "/x", freshId: "FIX")
        #expect(r.sessionId == "FIX")
        #expect(r.resumed == false)
    }

    @Test("an invalid-format explicit id throws instead of minting a random session")
    func invalidIdThrows() async {
        let store = SessionStore(directory: tempDir())
        await #expect(throws: SessionStore.SessionStoreError.invalidId("has spaces")) {
            _ = try await store.resolveResume(.id("has spaces"), cwd: "/x", freshId: "FIX")
        }
    }

    @Test("the four resume cases are distinct")
    func casesDistinct() {
        let cases: [SessionResume] = [.none, .latestForCwd, .pickInteractive, .id("abc")]
        #expect(Set(cases).count == 4)
    }

    @Test("transient POSIX EIO during resolveResume(.id) retries and recovers history")
    func transientEIORetriesAndRecovers() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(directory: dir)
        let attempts = LockedAttemptCounter()

        let expected = ResolvedResume(
            sessionId: "juicefs-sess",
            messages: [.user(UserMessage(text: "preserved history"))],
            persistedCount: 1,
            resumed: true
        )

        let resolved = try await store.resolveResume(
            .id("juicefs-sess"),
            cwd: "/w",
            freshId: "should-not-use",
            scope: .context,
            retryDelaysNs: [1_000_000, 1_000_000]
        ) { _, _ in
            if attempts.increment() < 3 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            return expected
        }

        #expect(attempts.value == 3)
        #expect(resolved.resumed)
        #expect(resolved.sessionId == "juicefs-sess")
        #expect(resolved.messages.count == 1)
    }

    @Test("persistent POSIX EIO during resolveResume(.id) propagates instead of silently starting fresh")
    func persistentEIOPropagatesError() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(directory: dir)
        let attempts = LockedAttemptCounter()

        do {
            _ = try await store.resolveResume(
                .id("juicefs-sess"),
                cwd: "/w",
                freshId: "should-not-use",
                scope: .context,
                retryDelaysNs: [1_000_000, 1_000_000]
            ) { _, _ in
                _ = attempts.increment()
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            Issue.record("Expected persistent EIO to propagate instead of falling back to a fresh session")
        } catch {
            let nsError = error as NSError
            #expect(nsError.domain == NSPOSIXErrorDomain)
            #expect(nsError.code == Int(EIO))
        }
        #expect(attempts.value == 3)
    }

    @Test("unreadable session file on disk propagates I/O error instead of treating as notFound")
    func unreadableSessionFileDoesNotMasqueradeAsNotFound() async throws {
        #if os(macOS) || os(Linux)
        // Root bypasses POSIX 0o000 read permissions, so skip the chmod assertion when running as root.
        guard geteuid() != 0 else { return }
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(directory: dir)
        let id = "unreadable-sess"
        try await store.append(id: id, cwd: "/w", message: .user(UserMessage(text: "important history")))
        let file = dir.appendingPathComponent("\(id).jsonl")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }

        for scope in [SessionStore.LoadScope.full, .context] {
            do {
                _ = try await store.resolveResume(.id(id), cwd: "/w", freshId: "fresh", scope: scope)
                Issue.record("Expected unreadable session file to throw for scope \(scope)")
            } catch let storeError as SessionStore.SessionStoreError {
                Issue.record("Expected underlying filesystem error, not SessionStoreError.\(storeError)")
            } catch {
                // Propagated non-notFound filesystem error as expected.
            }
        }
        #endif
    }
}
