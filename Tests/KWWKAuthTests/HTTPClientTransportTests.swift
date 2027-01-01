import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing
@testable import KWWKAuth

/// Minimal in-process NIO HTTP/1.1 test server covering SSE streaming, slow
/// headers, keep-alive reuse, redirects, and error responses without external
/// binaries.
private final class LocalTestHTTPServer: @unchecked Sendable {
    let group: MultiThreadedEventLoopGroup
    let channel: Channel
    let port: Int
    let baseURL: String

    private init(group: MultiThreadedEventLoopGroup, channel: Channel, port: Int) {
        self.group = group
        self.channel = channel
        self.port = port
        self.baseURL = "http://127.0.0.1:\(port)"
    }

    static func start(
        handler: @escaping @Sendable (HTTPRequestHead, Data, Channel) -> Void
    ) async throws -> LocalTestHTTPServer {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let channel = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { ch in
                // Disable pipelining assistance so HTTPServerPipelineHandler
                // does not suppress socket reads while a response is pending —
                // otherwise client-initiated TCP FINs go unobserved by tests.
                ch.pipeline.configureHTTPServerPipeline(withPipeliningAssistance: false).flatMap {
                    ch.pipeline.addHandler(ServerHandler(onRequest: handler))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let port = channel.localAddress!.port!
        return LocalTestHTTPServer(group: group, channel: channel, port: port)
    }

    func stop() async {
        try? await channel.close().get()
        try? await group.shutdownGracefully()
    }

    private final class ServerHandler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart

        private let onRequest: @Sendable (HTTPRequestHead, Data, Channel) -> Void
        private var currentHead: HTTPRequestHead?
        private var body = Data()

        init(onRequest: @escaping @Sendable (HTTPRequestHead, Data, Channel) -> Void) {
            self.onRequest = onRequest
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            switch unwrapInboundIn(data) {
            case .head(let head):
                currentHead = head
                body = Data()
            case .body(let buf):
                body.append(contentsOf: buf.readableBytesView)
            case .end:
                if let head = currentHead {
                    let capturedBody = body
                    currentHead = nil
                    body = Data()
                    onRequest(head, capturedBody, context.channel)
                }
            }
        }
    }
}

@Suite("URLSessionHTTPClient streaming transport")
struct HTTPClientTransportTests {
    #if os(Linux)
    private static func readIOSyscalls(path: String) -> (syscr: Int, syscw: Int)? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        var syscr: Int?
        var syscw: Int?
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: ":")
            guard parts.count == 2, let value = Int(parts[1].trimmingCharacters(in: .whitespaces)) else { continue }
            if parts[0] == "syscr" { syscr = value }
            if parts[0] == "syscw" { syscw = value }
        }
        guard let r = syscr, let w = syscw else { return nil }
        return (r, w)
    }

    /// Read/write syscall counters of every live thread in this process,
    /// keyed by thread id (`/proc/self/task/<tid>/io`).
    private static func readPerThreadIOSyscalls() -> [String: (syscr: Int, syscw: Int)]? {
        guard let tids = try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/task") else { return nil }
        var counters: [String: (syscr: Int, syscw: Int)] = [:]
        for tid in tids {
            if let io = readIOSyscalls(path: "/proc/self/task/\(tid)/io") { counters[tid] = io }
        }
        return counters.isEmpty ? nil : counters
    }
    #endif

    @Test("streams chunked SSE responses without EPOLLOUT busy-spin on Linux")
    func streamingSSEHasNoSpin() async throws {
        let server = try await LocalTestHTTPServer.start { head, _, channel in
            let responseHead = HTTPResponseHead(
                version: head.version,
                status: .ok,
                headers: HTTPHeaders([
                    ("Content-Type", "text/event-stream"),
                    ("Transfer-Encoding", "chunked"),
                    ("Connection", "keep-alive"),
                ])
            )
            channel.writeAndFlush(HTTPServerResponsePart.head(responseHead), promise: nil)

            // Trickle 3 SSE events over 1.2s so any EPOLLOUT spin would fire tens of thousands of times.
            for index in 0..<3 {
                let delay = TimeAmount.milliseconds(Int64(index * 450))
                channel.eventLoop.scheduleTask(in: delay) {
                    var buf = channel.allocator.buffer(capacity: 32)
                    buf.writeString("data: event-\(index)\n\n")
                    channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(buf)), promise: nil)
                    if index == 2 {
                        channel.writeAndFlush(HTTPServerResponsePart.end(nil), promise: nil)
                    }
                }
            }
        }
        defer { Task { await server.stop() } }

        let client = URLSessionHTTPClient()
        #if os(Linux)
        // The deterministic half of the regression guard: real HTTP traffic
        // must not go through swift-corelibs-foundation's URLSession.
        #expect(client.useLinuxNIOTransport)
        let before = Self.readPerThreadIOSyscalls()
        let measureStart = Date()
        #endif

        let (response, stream) = try await client.stream(
            url: URL(string: "\(server.baseURL)/sse")!,
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"prompt":"hi"}"#.utf8),
            cancellation: nil
        )
        #expect(response.statusCode == 200)
        var received = Data()
        for try await chunk in stream {
            received.append(chunk)
        }

        #if os(Linux)
        if let before, let after = Self.readPerThreadIOSyscalls() {
            // swift-corelibs-foundation's URLSession spins at ~65,000–86,000
            // eventfd read/write syscalls/sec during this ~1s wait, all on the
            // thread draining its multi-handle queue. The process-wide
            // /proc/self/io count also includes every other suite `swift test`
            // runs in parallel, which alone reached 18k–40k on loaded CI
            // runners and failed this test without any spin. So measure each
            // thread on its own and compare its rate with the spin's: one
            // thread doing over 40k syscalls/sec is the busy loop, while the
            // parallel suites spread their I/O over many threads.
            let elapsed = max(Date().timeIntervalSince(measureStart), 0.5)
            var maxReadRate = 0.0
            var maxWriteRate = 0.0
            for (tid, end) in after {
                let start = before[tid] ?? (0, 0)
                // A reused thread id can count from zero again; skip it.
                guard end.syscr >= start.syscr, end.syscw >= start.syscw else { continue }
                maxReadRate = max(maxReadRate, Double(end.syscr - start.syscr) / elapsed)
                maxWriteRate = max(maxWriteRate, Double(end.syscw - start.syscw) / elapsed)
            }
            #expect(maxReadRate < 40_000, "a thread spun on read syscalls: \(Int(maxReadRate))/s")
            #expect(maxWriteRate < 40_000, "a thread spun on write syscalls: \(Int(maxWriteRate))/s")
        }
        #endif

        let text = String(decoding: received, as: UTF8.self)
        #expect(text == "data: event-0\n\ndata: event-1\n\ndata: event-2\n\n")
    }

    @Test("enforces idle timeout and surfaces NSURLErrorTimedOut")
    func idleTimeout() async throws {
        let server = try await LocalTestHTTPServer.start { _, _, _ in
            // Intentionally never answer.
        }
        defer { Task { await server.stop() } }

        let client = URLSessionHTTPClient()
        do {
            _ = try await client.stream(
                url: URL(string: "\(server.baseURL)/hang")!,
                method: "GET",
                headers: [:],
                body: nil,
                cancellation: nil,
                timeoutSeconds: 0.4
            )
            Issue.record("expected timeout error")
        } catch {
            let ns = error as NSError
            #expect(ns.domain == NSURLErrorDomain)
            #expect(ns.code == NSURLErrorTimedOut)
        }
    }

    @Test("external CancellationHandle aborts an in-flight request")
    func externalCancellation() async throws {
        let server = try await LocalTestHTTPServer.start { _, _, _ in
            // Intentionally never answer.
        }
        defer { Task { await server.stop() } }

        let client = URLSessionHTTPClient()
        let handle = CancellationHandle()
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            handle.cancel(reason: "test abort")
        }
        do {
            _ = try await client.stream(
                url: URL(string: "\(server.baseURL)/hang")!,
                method: "GET",
                headers: [:],
                body: nil,
                cancellation: handle,
                // Far past the 150ms cancel: a 10s timeout won the race on a
                // stalled macOS CI runner (NSURLErrorTimedOut, not Cancelled).
                timeoutSeconds: 120
            )
            Issue.record("expected cancellation error")
        } catch {
            let ns = error as NSError
            #expect(ns.domain == NSURLErrorDomain)
            #expect(ns.code == NSURLErrorCancelled)
        }
    }

    @Test("RedirectPolicy.never returns 3xx directly without following")
    func neverRedirects() async throws {
        let server = try await LocalTestHTTPServer.start { head, _, channel in
            let body = "redirecting"
            let responseHead = HTTPResponseHead(
                version: head.version,
                status: .temporaryRedirect,
                headers: HTTPHeaders([
                    ("Location", "/final"),
                    ("Content-Length", String(body.utf8.count)),
                ])
            )
            channel.write(HTTPServerResponsePart.head(responseHead), promise: nil)
            var buf = channel.allocator.buffer(capacity: body.utf8.count)
            buf.writeString(body)
            channel.write(HTTPServerResponsePart.body(.byteBuffer(buf)), promise: nil)
            channel.writeAndFlush(HTTPServerResponsePart.end(nil), promise: nil)
        }
        defer { Task { await server.stop() } }

        let client = URLSessionHTTPClient(redirects: .never)
        let (response, data) = try await client.request(
            url: URL(string: "\(server.baseURL)/start")!,
            method: "GET",
            headers: [:],
            body: nil
        )
        #expect(response.statusCode == 307)
        #expect(response.value(forHTTPHeaderField: "Location") == "/final")
        #expect(String(decoding: data, as: UTF8.self) == "redirecting")
    }

    @Test("keep-alive connection reuse works across sequential requests")
    func keepAliveReuse() async throws {
        let server = try await LocalTestHTTPServer.start { head, body, channel in
            let reply = "\(head.method.rawValue) \(head.uri) \(body.count)"
            let responseHead = HTTPResponseHead(
                version: head.version,
                status: .ok,
                headers: HTTPHeaders([
                    ("Content-Length", String(reply.utf8.count)),
                    ("Connection", "keep-alive"),
                ])
            )
            channel.write(HTTPServerResponsePart.head(responseHead), promise: nil)
            var buf = channel.allocator.buffer(capacity: reply.utf8.count)
            buf.writeString(reply)
            channel.write(HTTPServerResponsePart.body(.byteBuffer(buf)), promise: nil)
            channel.writeAndFlush(HTTPServerResponsePart.end(nil), promise: nil)
        }
        defer { Task { await server.stop() } }

        let client = URLSessionHTTPClient()
        for i in 0..<5 {
            let payload = Data("msg-\(i)".utf8)
            let (response, data) = try await client.request(
                url: URL(string: "\(server.baseURL)/echo/\(i)")!,
                method: "POST",
                headers: [:],
                body: payload
            )
            #expect(response.statusCode == 200)
            #expect(String(decoding: data, as: UTF8.self) == "POST /echo/\(i) \(payload.count)")
        }
    }

    @Test("decompresses gzip responses transparently")
    func gzipDecompression() async throws {
        // Pre-compressed gzip payload for "hello gzip streaming world\n"
        let gzipped = Data([
            0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0xff,
            0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0x48, 0xaf, 0xca, 0x2c,
            0x50, 0x28, 0x2e, 0x29, 0x4a, 0x4d, 0xcc, 0xcd, 0xcc, 0x4b,
            0x57, 0x28, 0xcf, 0x2f, 0xca, 0x49, 0xe1, 0x02, 0x00, 0xbd,
            0xa4, 0xf3, 0x4c, 0x1b, 0x00, 0x00, 0x00,
        ])
        let server = try await LocalTestHTTPServer.start { head, _, channel in
            let responseHead = HTTPResponseHead(
                version: head.version,
                status: .ok,
                headers: HTTPHeaders([
                    ("Content-Encoding", "gzip"),
                    ("Content-Length", String(gzipped.count)),
                ])
            )
            channel.write(HTTPServerResponsePart.head(responseHead), promise: nil)
            // Send in two chunks to exercise streaming inflate.
            let mid = gzipped.count / 2
            var b1 = channel.allocator.buffer(capacity: mid)
            b1.writeBytes(gzipped[..<mid])
            channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(b1)), promise: nil)
            var b2 = channel.allocator.buffer(capacity: gzipped.count - mid)
            b2.writeBytes(gzipped[mid...])
            channel.write(HTTPServerResponsePart.body(.byteBuffer(b2)), promise: nil)
            channel.writeAndFlush(HTTPServerResponsePart.end(nil), promise: nil)
        }
        defer { Task { await server.stop() } }

        let client = URLSessionHTTPClient()
        let (response, data) = try await client.request(
            url: URL(string: "\(server.baseURL)/gz")!,
            method: "GET",
            headers: ["Accept-Encoding": "gzip"],
            body: nil
        )
        #expect(response.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self) == "hello gzip streaming world\n")
    }

    private static func withLocalTestServer(
        handler: @escaping @Sendable (HTTPRequestHead, Data, Channel) -> Void,
        body: (LocalTestHTTPServer) async throws -> Void
    ) async throws {
        let server = try await LocalTestHTTPServer.start(handler: handler)
        do {
            try await body(server)
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    @Test("Task.cancel() during await-headers throws CancellationError, closes connection, and leaks no task state")
    func taskCancellationDuringHeaderWait() async throws {
        let requestArrived = AtomicFlag()
        let connectionClosed = AtomicFlag()
        try await Self.withLocalTestServer(handler: { _, _, channel in
            requestArrived.set()
            channel.closeFuture.whenComplete { _ in connectionClosed.set() }
            // Intentionally never send response headers.
        }) { server in
            let client = URLSessionHTTPClient()
            let requestTask = Task {
                try await client.stream(
                    url: URL(string: "\(server.baseURL)/hang-headers")!,
                    method: "GET",
                    headers: [:],
                    body: nil,
                    cancellation: nil,
                    timeoutSeconds: 120
                )
            }

            #expect(await requestArrived.waitUntilSet(timeout: .seconds(10)))
            let start = ContinuousClock.now
            requestTask.cancel()

            await #expect(throws: CancellationError.self) {
                _ = try await requestTask.value
            }
            #expect(ContinuousClock.now - start < .seconds(15))
            #expect(await connectionClosed.waitUntilSet(timeout: .seconds(5)))
            #if canImport(Darwin)
            #expect(client.activeTaskCountForTesting == 0)
            #endif
        }
    }

    @Test("pre-cancelled Task throws CancellationError immediately without sending a request")
    func preCancelledTaskDoesNotSendRequest() async throws {
        let requestCount = AtomicCounter()
        try await Self.withLocalTestServer(handler: { head, _, channel in
            requestCount.increment()
            let responseHead = HTTPResponseHead(
                version: head.version,
                status: .ok,
                headers: HTTPHeaders([("Content-Length", "0")])
            )
            channel.write(HTTPServerResponsePart.head(responseHead), promise: nil)
            channel.writeAndFlush(HTTPServerResponsePart.end(nil), promise: nil)
        }) { server in
            let client = URLSessionHTTPClient()

            let streamTask = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                _ = try await client.stream(
                    url: URL(string: "\(server.baseURL)/pre-cancelled-stream")!,
                    method: "GET",
                    headers: [:],
                    body: nil,
                    cancellation: nil
                )
            }
            await #expect(throws: CancellationError.self) {
                try await streamTask.value
            }

            let requestTask = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                _ = try await client.request(
                    url: URL(string: "\(server.baseURL)/pre-cancelled-request")!,
                    method: "GET",
                    headers: [:],
                    body: nil
                )
            }
            await #expect(throws: CancellationError.self) {
                try await requestTask.value
            }

            #expect(requestCount.value == 0)
            #if canImport(Darwin)
            #expect(client.activeTaskCountForTesting == 0)
            #endif
        }
    }

    @Test("pre-cancelled CancellationHandle throws NSURLErrorCancelled immediately without sending a request")
    func preCancelledHandleDoesNotSendRequest() async throws {
        let requestCount = AtomicCounter()
        try await Self.withLocalTestServer(handler: { head, _, channel in
            requestCount.increment()
            let responseHead = HTTPResponseHead(
                version: head.version,
                status: .ok,
                headers: HTTPHeaders([("Content-Length", "0")])
            )
            channel.write(HTTPServerResponsePart.head(responseHead), promise: nil)
            channel.writeAndFlush(HTTPServerResponsePart.end(nil), promise: nil)
        }) { server in
            let client = URLSessionHTTPClient()
            let handle = CancellationHandle()
            handle.cancel(reason: "pre-cancelled")

            do {
                _ = try await client.stream(
                    url: URL(string: "\(server.baseURL)/pre-cancelled-handle-stream")!,
                    method: "GET",
                    headers: [:],
                    body: nil,
                    cancellation: handle
                )
                Issue.record("expected NSURLErrorCancelled from stream")
            } catch {
                let ns = error as NSError
                #expect(ns.domain == NSURLErrorDomain)
                #expect(ns.code == NSURLErrorCancelled)
            }

            do {
                _ = try await client.request(
                    url: URL(string: "\(server.baseURL)/pre-cancelled-handle-request")!,
                    method: "GET",
                    headers: [:],
                    body: nil,
                    cancellation: handle
                )
                Issue.record("expected NSURLErrorCancelled from request")
            } catch {
                let ns = error as NSError
                #expect(ns.domain == NSURLErrorDomain)
                #expect(ns.code == NSURLErrorCancelled)
            }

            #expect(requestCount.value == 0)
            #if canImport(Darwin)
            #expect(client.activeTaskCountForTesting == 0)
            #endif
        }
    }

    @Test("Task.cancel() during request() body stream throws CancellationError instead of returning truncated 200")
    func taskCancellationDuringRequestBodyStream() async throws {
        let firstChunkSent = AtomicFlag()
        let connectionClosed = AtomicFlag()
        try await Self.withLocalTestServer(handler: { head, _, channel in
            channel.closeFuture.whenComplete { _ in connectionClosed.set() }
            let responseHead = HTTPResponseHead(
                version: head.version,
                status: .ok,
                headers: HTTPHeaders([
                    ("Content-Type", "text/plain"),
                    ("Transfer-Encoding", "chunked"),
                ])
            )
            channel.write(HTTPServerResponsePart.head(responseHead), promise: nil)
            var buf = channel.allocator.buffer(capacity: 16)
            buf.writeString("partial-body")
            channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(buf))).whenComplete { _ in
                firstChunkSent.set()
            }
            // Intentionally never send `.end`.
        }) { server in
            let client = URLSessionHTTPClient()
            let requestTask = Task {
                try await client.request(
                    url: URL(string: "\(server.baseURL)/partial-hang")!,
                    method: "GET",
                    headers: [:],
                    body: nil,
                    timeoutSeconds: 120
                )
            }

            #expect(await firstChunkSent.waitUntilSet(timeout: .seconds(10)))
            // Give the client a moment to consume the header and first chunk so cancellation hits the body-wait window.
            try? await Task.sleep(for: .milliseconds(100))

            let start = ContinuousClock.now
            requestTask.cancel()

            await #expect(throws: CancellationError.self) {
                _ = try await requestTask.value
            }
            #expect(ContinuousClock.now - start < .seconds(15))
            #expect(await connectionClosed.waitUntilSet(timeout: .seconds(5)))
            #if canImport(Darwin)
            #expect(client.activeTaskCountForTesting == 0)
            #endif
        }
    }

    @Test("concurrent header delivery and Task/CancellationHandle cancellation race never double-resumes or leaks")
    func headerResponseAndCancellationRaceStress() async throws {
        try await Self.withLocalTestServer(handler: { head, _, channel in
            let index = Int(head.uri.split(separator: "/").last ?? "0") ?? 0
            let delayMs = Int64(index % 6)
            channel.eventLoop.scheduleTask(in: .milliseconds(delayMs)) {
                guard channel.isActive else { return }
                let body = "ok"
                let responseHead = HTTPResponseHead(
                    version: head.version,
                    status: .ok,
                    headers: HTTPHeaders([
                        ("Content-Length", String(body.utf8.count)),
                        ("Connection", "close"),
                    ])
                )
                channel.write(HTTPServerResponsePart.head(responseHead), promise: nil)
                var buf = channel.allocator.buffer(capacity: body.utf8.count)
                buf.writeString(body)
                channel.write(HTTPServerResponsePart.body(.byteBuffer(buf)), promise: nil)
                channel.writeAndFlush(HTTPServerResponsePart.end(nil), promise: nil)
            }
        }) { server in
            let client = URLSessionHTTPClient()
            let baseURL = server.baseURL

            // Run 50 races in 5 batches of 10 concurrent requests so the stress
            // test exercises concurrent races without flooding small CI runners'
            // cooperative thread pool during full-suite parallel test runs.
            for batch in 0..<5 {
                await withTaskGroup(of: Void.self) { group in
                    for offset in 0..<10 {
                        let i = batch * 10 + offset
                        group.addTask {
                            let handle = CancellationHandle()
                            let url = URL(string: "\(baseURL)/race/\(i)")!
                            let requestTask = Task {
                                let (_, stream) = try await client.stream(
                                    url: url,
                                    method: "GET",
                                    headers: [:],
                                    body: nil,
                                    cancellation: handle,
                                    timeoutSeconds: 30
                                )
                                for try await _ in stream {}
                            }
                            let cancelDelayMs = UInt64(i % 5)
                            if cancelDelayMs > 0 {
                                try? await Task.sleep(for: .milliseconds(cancelDelayMs))
                            }
                            switch i % 3 {
                            case 0:
                                requestTask.cancel()
                            case 1:
                                handle.cancel(reason: "race-\(i)")
                            default:
                                requestTask.cancel()
                                handle.cancel(reason: "race-both-\(i)")
                            }
                            do {
                                try await requestTask.value
                            } catch is CancellationError {
                                // Expected when Task cancellation wins.
                            } catch {
                                let ns = error as NSError
                                #expect(
                                    ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled,
                                    "unexpected error in race \(i): \(error)"
                                )
                            }
                        }
                    }
                }
            }

            #if canImport(Darwin)
            #expect(client.activeTaskCountForTesting == 0)
            #endif
        }
    }
}

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set() {
        lock.withLock { flag = true }
    }

    var value: Bool {
        lock.withLock { flag }
    }

    func waitUntilSet(timeout: Duration = .seconds(2)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !value {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.withLock { count += 1 }
    }

    var value: Int {
        lock.withLock { count }
    }
}
