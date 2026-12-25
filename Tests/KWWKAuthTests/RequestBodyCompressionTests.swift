import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing
@testable import KWWKAuth

private final class CompressionTestServer: @unchecked Sendable {
    let group: MultiThreadedEventLoopGroup
    let channel: Channel
    let port: Int
    var baseURL: String { "http://127.0.0.1:\(port)" }

    private init(group: MultiThreadedEventLoopGroup, channel: Channel, port: Int) {
        self.group = group
        self.channel = channel
        self.port = port
    }

    static func start(
        handler: @escaping @Sendable (HTTPRequestHead, Data, Channel) -> Void
    ) async throws -> CompressionTestServer {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let channel = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { ch in
                ch.pipeline.configureHTTPServerPipeline(withPipeliningAssistance: false).flatMap {
                    ch.pipeline.addHandler(Handler(onRequest: handler))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        return CompressionTestServer(group: group, channel: channel, port: channel.localAddress!.port!)
    }

    func stop() async {
        try? await channel.close().get()
        try? await group.shutdownGracefully()
    }

    static func writeResponse(
        channel: Channel,
        version: HTTPVersion,
        status: HTTPResponseStatus,
        body: String
    ) {
        let data = Data(body.utf8)
        let head = HTTPResponseHead(
            version: version,
            status: status,
            headers: HTTPHeaders([
                ("Content-Type", "application/json"),
                ("Content-Length", "\(data.count)"),
            ])
        )
        channel.write(HTTPServerResponsePart.head(head), promise: nil)
        var buf = channel.allocator.buffer(capacity: data.count)
        buf.writeBytes(data)
        channel.write(HTTPServerResponsePart.body(.byteBuffer(buf)), promise: nil)
        channel.writeAndFlush(HTTPServerResponsePart.end(nil), promise: nil)
    }

    private final class Handler: ChannelInboundHandler, @unchecked Sendable {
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
                    let captured = body
                    currentHead = nil
                    body = Data()
                    onRequest(head, captured, context.channel)
                }
            }
        }
    }
}

@Suite("RequestBodyCompression")
struct RequestBodyCompressionTests {
    private static func makeLargeJSON(repeats: Int = 400) -> Data {
        let chunk = #"{"role":"user","content":"Analyze the Swift compiler output and trace the sandbox memory profile."}"#
        let payload = "{\"messages\":[" + Array(repeating: chunk, count: repeats).joined(separator: ",") + "]}"
        return Data(payload.utf8)
    }

    @Test("compresses large JSON requests and skips ineligible payloads")
    func eligibilityRules() throws {
        let url = URL(string: "https://api.anthropic.com/v1/messages")!
        let largeJSON = Self.makeLargeJSON()
        #expect(largeJSON.count > 20_000)

        // Eligible JSON POST: compressed, smaller, strips stale Content-Length.
        let prepared = RequestBodyCompression.prepare(
            url: url,
            method: "POST",
            headers: [
                "Content-Type": "application/json; charset=utf-8",
                "Content-Length": "\(largeJSON.count)",
                "x-api-key": "test",
            ],
            body: largeJSON
        )
        #expect(prepared.compressed)
        #expect(prepared.headers["Content-Encoding"] == "gzip")
        #expect(prepared.headers["Content-Length"] == nil)
        let compressedBody = try #require(prepared.body)
        #expect(Gzip.isGzip(compressedBody))
        #expect(compressedBody.count < largeJSON.count / 5)
        #expect(try Gzip.decompress(compressedBody) == largeJSON)

        // Below threshold: untouched.
        let small = Data(#"{"hello":"world"}"#.utf8)
        let smallPrepared = RequestBodyCompression.prepare(
            url: url,
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: small
        )
        #expect(!smallPrepared.compressed)
        #expect(smallPrepared.body == small)

        // GET: untouched.
        #expect(!RequestBodyCompression.prepare(
            url: url,
            method: "GET",
            headers: ["Content-Type": "application/json"],
            body: largeJSON
        ).compressed)

        // Non-JSON (protobuf / form): untouched.
        for contentType in ["application/proto", "application/connect+proto", "application/x-www-form-urlencoded"] {
            #expect(!RequestBodyCompression.prepare(
                url: url,
                method: "POST",
                headers: ["Content-Type": contentType],
                body: largeJSON
            ).compressed)
        }

        // Already has Content-Encoding: untouched.
        #expect(!RequestBodyCompression.prepare(
            url: url,
            method: "POST",
            headers: ["Content-Type": "application/json", "content-encoding": "br"],
            body: largeJSON
        ).compressed)

        // AWS SigV4 signed requests (e.g. Bedrock): untouched so body SHA-256 stays valid.
        #expect(!RequestBodyCompression.prepare(
            url: URL(string: "https://bedrock-runtime.us-east-1.amazonaws.com/model/x/invoke")!,
            method: "POST",
            headers: [
                "Content-Type": "application/json",
                "Authorization": "AWS4-HMAC-SHA256 Credential=abc",
            ],
            body: largeJSON
        ).compressed)
        #expect(!RequestBodyCompression.prepare(
            url: url,
            method: "POST",
            headers: [
                "Content-Type": "application/json",
                "X-Amz-Content-Sha256": "deadbeef",
            ],
            body: largeJSON
        ).compressed)

        // Qoder COSY body-signed requests: untouched so MD5 body signature stays valid.
        #expect(!RequestBodyCompression.prepare(
            url: URL(string: "https://openapi.qoder.sh/algo/api/v2/service/pro/sse/agent_chat_generation")!,
            method: "POST",
            headers: [
                "Content-Type": "application/json",
                "Authorization": "Bearer COSY.payload.sig",
                "Cosy-Key": "wrapped-key",
            ],
            body: largeJSON
        ).compressed)

        // GCS resumable PUT with Content-Range: untouched so wire byte range
        // and x-upload-content-length stay exact (otherwise GCS rejects with HTTP 400).
        let gcsResumable = RequestBodyCompression.prepare(
            url: URL(string: "https://storage.googleapis.com/bucket/chat-attachments/file.json?upload_id=abc")!,
            method: "PUT",
            headers: [
                "Content-Type": "application/json",
                "Content-Length": String(largeJSON.count),
                "Content-Range": "bytes 0-\(largeJSON.count - 1)/\(largeJSON.count)",
            ],
            body: largeJSON
        )
        #expect(!gcsResumable.compressed)
        #expect(gcsResumable.body == largeJSON)
        #expect(gcsResumable.headers["Content-Encoding"] == nil)
        #expect(gcsResumable.headers["Content-Length"] == String(largeJSON.count))

        // Google SigV4 and Content-MD5 body-signed/hashed requests: untouched.
        #expect(!RequestBodyCompression.prepare(
            url: URL(string: "https://storage.googleapis.com/bucket/object.json")!,
            method: "POST",
            headers: [
                "Content-Type": "application/json",
                "Authorization": "GOOG4-HMAC-SHA256 Credential=abc",
            ],
            body: largeJSON
        ).compressed)
        #expect(!RequestBodyCompression.prepare(
            url: URL(string: "https://storage.googleapis.com/bucket/object.json")!,
            method: "PUT",
            headers: [
                "Content-Type": "application/json",
                "X-Goog-Content-Sha256": "deadbeef",
            ],
            body: largeJSON
        ).compressed)
        #expect(!RequestBodyCompression.prepare(
            url: url,
            method: "PUT",
            headers: [
                "Content-Type": "application/json",
                "Content-MD5": "1B2M2Y8AsgTpgAmY7PhCfg==",
            ],
            body: largeJSON
        ).compressed)

        // Retry / negative-cache decision rules for 415/501/400/422.
        #expect(RequestBodyCompression.shouldRetryUncompressed(statusCode: 415, cachedSupport: .supported))
        #expect(RequestBodyCompression.shouldRetryUncompressed(statusCode: 501, cachedSupport: .supported))
        #expect(RequestBodyCompression.shouldRetryUncompressed(statusCode: 400, cachedSupport: .unknown))
        #expect(RequestBodyCompression.shouldRetryUncompressed(statusCode: 422, cachedSupport: .unknown))
        #expect(!RequestBodyCompression.shouldRetryUncompressed(statusCode: 400, cachedSupport: .supported))
        #expect(!RequestBodyCompression.shouldRetryUncompressed(statusCode: 422, cachedSupport: .supported))
        #expect(!RequestBodyCompression.shouldRetryUncompressed(statusCode: 401, cachedSupport: .unknown))
        #expect(RequestBodyCompression.retryProvesUnsupported(compressedStatusCode: 422, uncompressedStatusCode: 200))
        #expect(!RequestBodyCompression.retryProvesUnsupported(compressedStatusCode: 422, uncompressedStatusCode: 422))

        // Already-known unsupported endpoint in cache: untouched.
        let cache = RequestBodyCompression.SupportCache()
        cache.record(.unsupported, for: RequestBodyCompression.endpointKey(for: url))
        #expect(!RequestBodyCompression.prepare(
            url: url,
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: largeJSON,
            cache: cache
        ).compressed)

        // Environment escape hatch.
        #expect(RequestBodyCompression.isEnabledByEnvironment([:]))
        #expect(RequestBodyCompression.isEnabledByEnvironment([RequestBodyCompression.envFlag: "1"]))
        #expect(!RequestBodyCompression.isEnabledByEnvironment([RequestBodyCompression.envFlag: "0"]))
        #expect(!RequestBodyCompression.isEnabledByEnvironment([RequestBodyCompression.envFlag: "false"]))
        #expect(!RequestBodyCompression.isEnabledByEnvironment([RequestBodyCompression.envFlag: "off"]))
    }

    @Test("URLSessionHTTPClient sends gzip to capable endpoints and does not retry semantic 400s once confirmed")
    func wireGzipAndConfirmedSemantic400() async throws {
        struct Observed: Sendable {
            let contentEncoding: String?
            let bodyCount: Int
            let inflatedCount: Int?
        }
        let observed = NIOLockedValueBox<[Observed]>([])
        let returnSemantic400 = NIOLockedValueBox<Bool>(false)

        let server = try await CompressionTestServer.start { head, body, channel in
            let enc = head.headers.first(name: "content-encoding")
            let inflated = enc == "gzip" ? (try? Gzip.decompress(body)) : body
            observed.withLockedValue {
                $0.append(Observed(contentEncoding: enc, bodyCount: body.count, inflatedCount: inflated?.count))
            }
            if returnSemantic400.withLockedValue({ $0 }) {
                CompressionTestServer.writeResponse(
                    channel: channel,
                    version: head.version,
                    status: .badRequest,
                    body: #"{"error":"context_length_exceeded"}"#
                )
            } else {
                CompressionTestServer.writeResponse(
                    channel: channel,
                    version: head.version,
                    status: .ok,
                    body: #"{"ok":true}"#
                )
            }
        }
        defer { Task { await server.stop() } }

        let client = URLSessionHTTPClient(compressRequestBodies: true)
        let url = URL(string: "\(server.baseURL)/v1/messages")!
        let largeJSON = Self.makeLargeJSON()

        // Turn 1: gzipped -> 200 OK -> endpoint marked supported.
        let (r1, d1) = try await client.request(
            url: url,
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: largeJSON
        )
        #expect(r1.statusCode == 200)
        #expect(String(decoding: d1, as: UTF8.self) == #"{"ok":true}"#)

        // Turn 2: semantic 400 on confirmed endpoint -> must NOT trigger an uncompressed retry.
        returnSemantic400.withLockedValue { $0 = true }
        let (r2, d2) = try await client.request(
            url: url,
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: largeJSON
        )
        #expect(r2.statusCode == 400)
        #expect(String(decoding: d2, as: UTF8.self).contains("context_length_exceeded"))

        let hits = observed.withLockedValue { $0 }
        #expect(hits.count == 2)
        #expect(hits[0].contentEncoding == "gzip")
        #expect(hits[0].bodyCount < largeJSON.count / 5)
        #expect(hits[0].inflatedCount == largeJSON.count)
        #expect(hits[1].contentEncoding == "gzip")
    }

    @Test("URLSessionHTTPClient falls back to uncompressed on 415/400 and caches unsupported endpoints")
    func wireFallbackAndNegativeCache() async throws {
        let encodings = NIOLockedValueBox<[String?]>([])
        let server = try await CompressionTestServer.start { head, body, channel in
            let enc = head.headers.first(name: "content-encoding")
            encodings.withLockedValue { $0.append(enc) }
            if enc != nil {
                // Gateway that rejects gzipped request bodies with 400.
                CompressionTestServer.writeResponse(
                    channel: channel,
                    version: head.version,
                    status: .badRequest,
                    body: #"{"error":"invalid JSON: unexpected byte 0x1f"}"#
                )
            } else {
                CompressionTestServer.writeResponse(
                    channel: channel,
                    version: head.version,
                    status: .ok,
                    body: #"{"bytes":\#(body.count)}"#
                )
            }
        }
        defer { Task { await server.stop() } }

        let client = URLSessionHTTPClient(compressRequestBodies: true)
        let url = URL(string: "\(server.baseURL)/v1/chat/completions")!
        let largeJSON = Self.makeLargeJSON()

        // First call: sends gzip -> 400 -> transparently retries uncompressed -> 200 OK.
        let (r1, d1) = try await client.request(
            url: url,
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: largeJSON
        )
        #expect(r1.statusCode == 200)
        #expect(String(decoding: d1, as: UTF8.self) == #"{"bytes":\#(largeJSON.count)}"#)

        // Second call: endpoint is cached unsupported -> sends uncompressed directly (1 hit).
        let (r2, _) = try await client.request(
            url: url,
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: largeJSON
        )
        #expect(r2.statusCode == 200)
        #expect(encodings.withLockedValue { $0 } == ["gzip", nil, nil])
    }

    @Test("URLSessionHTTPClient does not blacklist endpoint when both compressed and uncompressed return 400")
    func wireSemantic400OnFirstCallDoesNotBlacklist() async throws {
        let encodings = NIOLockedValueBox<[String?]>([])
        let failAll = NIOLockedValueBox<Bool>(true)
        let server = try await CompressionTestServer.start { head, _, channel in
            let enc = head.headers.first(name: "content-encoding")
            encodings.withLockedValue { $0.append(enc) }
            if failAll.withLockedValue({ $0 }) {
                CompressionTestServer.writeResponse(
                    channel: channel,
                    version: head.version,
                    status: .badRequest,
                    body: #"{"error":"invalid_model"}"#
                )
            } else {
                CompressionTestServer.writeResponse(
                    channel: channel,
                    version: head.version,
                    status: .ok,
                    body: #"{"ok":true}"#
                )
            }
        }
        defer { Task { await server.stop() } }

        let client = URLSessionHTTPClient(compressRequestBodies: true)
        let url = URL(string: "\(server.baseURL)/v1/responses")!
        let largeJSON = Self.makeLargeJSON()

        let (r1, d1) = try await client.request(
            url: url,
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: largeJSON
        )
        #expect(r1.statusCode == 400)
        #expect(String(decoding: d1, as: UTF8.self).contains("invalid_model"))

        // Next valid call should still attempt gzip (not blacklisted).
        failAll.withLockedValue { $0 = false }
        let (r2, _) = try await client.request(
            url: url,
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: largeJSON
        )
        #expect(r2.statusCode == 200)
        #expect(encodings.withLockedValue { $0 } == ["gzip", nil, "gzip"])
    }

    @Test("URLSessionHTTPClient respects compressRequestBodies: false")
    func wireOptOut() async throws {
        let encodings = NIOLockedValueBox<[String?]>([])
        let server = try await CompressionTestServer.start { head, _, channel in
            encodings.withLockedValue { $0.append(head.headers.first(name: "content-encoding")) }
            CompressionTestServer.writeResponse(
                channel: channel,
                version: head.version,
                status: .ok,
                body: #"{"ok":true}"#
            )
        }
        defer { Task { await server.stop() } }

        let client = URLSessionHTTPClient(compressRequestBodies: false)
        let (r, _) = try await client.request(
            url: URL(string: "\(server.baseURL)/v1/messages")!,
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: Self.makeLargeJSON()
        )
        #expect(r.statusCode == 200)
        #expect(encodings.withLockedValue { $0 } == [nil])
    }
}
