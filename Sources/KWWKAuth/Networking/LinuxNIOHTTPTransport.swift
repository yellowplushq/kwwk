#if os(Linux)
import Foundation
import FoundationNetworking
#if canImport(Musl)
import Musl
#else
import Glibc
#endif
import NIOCore
import NIOConcurrencyHelpers
import NIOHTTP1
import NIOPosix
import NIOSSL
import ZLibC

/// Linux streaming HTTP/1.1 + TLS transport backed by SwiftNIO.
///
/// Why this exists instead of `FoundationNetworking.URLSession`:
/// `swift-corelibs-foundation`'s `URLSession._MultiHandle._SocketSources.createSources`
/// creates a `DispatchSourceWrite` (`EPOLLOUT`) when libcurl requests `CURL_POLL_OUT`
/// or `CURL_POLL_INOUT` (during connect / TLS / request send), and never cancels it
/// when libcurl transitions the socket to `CURL_POLL_IN` while waiting for response
/// headers or streaming SSE chunks. Because a connected TCP socket is almost always
/// writable, `epoll_pwait` wakes immediately on `EPOLLOUT` ~65k–86k times/sec on
/// native Linux (~25k–31k/sec under gVisor), pinning a full CPU core per in-flight
/// request. Running HTTP/1.1 directly on SwiftNIO's epoll event loop eliminates the
/// spin completely while reusing the NIO + NIOSSL + ZLibC stack already in kwwk.
final class LinuxNIOHTTPTransport: Sendable {
    static let shared = LinuxNIOHTTPTransport()

    private static let maxRedirects = 20
    private static let maxIdleConnectionsPerKey = 6
    private static let idleConnectionTTLSeconds: TimeInterval = 60

    private let group: MultiThreadedEventLoopGroup
    private let sslContextBox: NIOLockedValueBox<Result<NIOSSLContext, Error>?>
    private let pool: ConnectionPool

    // At least 2 event loops so NIOPosix's per-EventLoop serial
    // GetaddrinfoResolver offloadQueue cannot stall every concurrent HTTP/SSE
    // connect in the process behind a single slow DNS lookup.
    init(numberOfThreads: Int = 2) {
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: numberOfThreads)
        self.sslContextBox = NIOLockedValueBox(nil)
        self.pool = ConnectionPool(
            maxPerKey: Self.maxIdleConnectionsPerKey,
            idleTTLSeconds: Self.idleConnectionTTLSeconds
        )
    }

    func stream(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        cancellation: CancellationHandle?,
        timeoutSeconds: TimeInterval,
        redirects: URLSessionHTTPClient.RedirectPolicy
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        let effectiveTimeout = timeoutSeconds > 0 ? timeoutSeconds : URLSessionHTTPClient.defaultIdleTimeoutSeconds
        var currentURL = url
        var currentMethod = method.uppercased()
        var currentHeaders = headers
        var currentBody = body
        var hops = 0

        while true {
            try Task.checkCancellation()
            if cancellation?.isCancelled == true {
                throw Self.urlError(NSURLErrorCancelled, "cancelled")
            }

            let (response, stream, abort) = try await performSingleHop(
                url: currentURL,
                method: currentMethod,
                headers: currentHeaders,
                body: currentBody,
                cancellation: cancellation,
                timeoutSeconds: effectiveTimeout
            )

            if let redirectTarget = Self.redirectTarget(for: response, baseURL: currentURL) {
                guard redirects.follows(from: currentURL, to: redirectTarget) else {
                    return (response, stream)
                }

                // Do not leak the redirect response's socket; close it and follow.
                abort()
                hops += 1
                guard hops <= Self.maxRedirects else {
                    throw Self.urlError(NSURLErrorHTTPTooManyRedirects, "too many HTTP redirects")
                }

                let sameOrigin = Self.isSameOrigin(currentURL, redirectTarget)
                let becomesGET = response.statusCode == 303
                    || ((response.statusCode == 301 || response.statusCode == 302) && currentMethod == "POST")

                if becomesGET {
                    currentMethod = "GET"
                    currentBody = nil
                    currentHeaders = Self.removingHeaders(
                        ["content-length", "content-type", "content-encoding"],
                        from: currentHeaders
                    )
                }
                if !sameOrigin {
                    currentHeaders = Self.removingHeaders(["authorization"], from: currentHeaders)
                }
                currentURL = redirectTarget
                continue
            }

            return (response, stream)
        }
    }

    // MARK: - Single HTTP/1.1 hop (with stale keep-alive retry)

    private func performSingleHop(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        cancellation: CancellationHandle?,
        timeoutSeconds: TimeInterval
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>, @Sendable () -> Void) {
        let endpoint = try Endpoint(url: url)

        // Attempt once on a pooled keep-alive connection (if available). Retry
        // on a fresh connection ONLY when the pooled socket dropped with
        // `URLError.networkConnectionLost` (never `.timedOut`) AND either the
        // HTTP method is idempotent or no request bytes were written yet.
        if let pooled = pool.checkout(for: endpoint) {
            let requestBytesWritten = NIOLockedValueBox(false)
            do {
                return try await executeOnChannel(
                    pooled,
                    endpoint: endpoint,
                    url: url,
                    method: method,
                    headers: headers,
                    body: body,
                    cancellation: cancellation,
                    timeoutSeconds: timeoutSeconds,
                    allowKeepAlive: true,
                    requestBytesWritten: requestBytesWritten
                )
            } catch {
                if error is CancellationError { throw error }
                try Task.checkCancellation()
                if cancellation?.isCancelled == true {
                    throw Self.urlError(NSURLErrorCancelled, "cancelled")
                }
                let wroteBytes = requestBytesWritten.withLockedValue { $0 }
                guard Self.shouldRetryPooledFailure(
                    error,
                    method: method,
                    requestBytesWritten: wroteBytes
                ) else {
                    throw error
                }
                // Fall through to open a fresh connection.
            }
        }

        let channel = try await openChannel(
            endpoint: endpoint,
            cancellation: cancellation,
            timeoutSeconds: timeoutSeconds
        )
        return try await executeOnChannel(
            channel,
            endpoint: endpoint,
            url: url,
            method: method,
            headers: headers,
            body: body,
            cancellation: cancellation,
            timeoutSeconds: timeoutSeconds,
            allowKeepAlive: true
        )
    }

    private func openChannel(
        endpoint: Endpoint,
        cancellation: CancellationHandle?,
        timeoutSeconds: TimeInterval
    ) async throws -> Channel {
        try Task.checkCancellation()
        if cancellation?.isCancelled == true {
            throw Self.urlError(NSURLErrorCancelled, "cancelled")
        }

        let sslContext: NIOSSLContext? = endpoint.isTLS ? try resolvedSSLContext() : nil
        let connectTimeout = TimeAmount.nanoseconds(
            Int64(max(1.0, min(timeoutSeconds, 30.0)) * 1_000_000_000)
        )
        let sniHost: String? = (endpoint.isTLS && !Self.isIPAddress(endpoint.host)) ? endpoint.host : nil

        let bootstrap = ClientBootstrap(group: group)
            .connectTimeout(connectTimeout)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    if let sslContext {
                        let sslHandler = try NIOSSLClientHandler(
                            context: sslContext,
                            serverHostname: sniHost
                        )
                        try channel.pipeline.syncOperations.addHandler(sslHandler)
                    }
                    try channel.pipeline.syncOperations.addHTTPClientHandlers(
                        position: .last,
                        leftOverBytesStrategy: .dropBytes
                    )
                }
            }

        let connectFuture = bootstrap.connect(host: endpoint.host, port: endpoint.port)
        let cancelReg = cancellation?.onCancel { _ in
            connectFuture.whenSuccess { $0.close(promise: nil) }
        }
        defer { cancelReg?.cancel() }

        let channel: Channel
        do {
            channel = try await withTaskCancellationHandler {
                try await connectFuture.get()
            } onCancel: {
                connectFuture.whenSuccess { $0.close(promise: nil) }
            }
        } catch {
            if error is CancellationError { throw error }
            try Task.checkCancellation()
            if cancellation?.isCancelled == true {
                throw Self.urlError(NSURLErrorCancelled, "cancelled")
            }
            throw Self.mapError(error)
        }
        if Task.isCancelled {
            channel.close(promise: nil)
            throw CancellationError()
        }
        if cancellation?.isCancelled == true {
            channel.close(promise: nil)
            throw Self.urlError(NSURLErrorCancelled, "cancelled")
        }
        return channel
    }

    private func executeOnChannel(
        _ channel: Channel,
        endpoint: Endpoint,
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        cancellation: CancellationHandle?,
        timeoutSeconds: TimeInterval,
        allowKeepAlive: Bool,
        requestBytesWritten: NIOLockedValueBox<Bool>? = nil
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>, @Sendable () -> Void) {
        let pool = self.pool
        let state = RequestState(
            url: url,
            endpoint: endpoint,
            method: method,
            channel: channel,
            timeoutSeconds: timeoutSeconds,
            allowKeepAlive: allowKeepAlive,
            pool: pool
        )

        let cancelReg = cancellation?.onCancel { _ in
            state.abort(error: Self.urlError(NSURLErrorCancelled, "cancelled"))
        }
        state.setCancelRegistration(cancelReg)

        let bodyStream = AsyncThrowingStream<Data, Error> { continuation in
            state.attachBodyContinuation(continuation)
            continuation.onTermination = { _ in
                state.consumerTerminated()
            }
        }

        let handler = NIOHTTPStreamHandler(state: state)
        let nioHeaders = Self.buildHTTPHeaders(
            endpoint: endpoint,
            method: method,
            headers: headers,
            bodyCount: body?.count
        )
        let uri = Self.requestURI(for: url)
        let head = HTTPRequestHead(
            version: .http1_1,
            method: HTTPMethod(rawValue: method),
            uri: uri,
            headers: nioHeaders
        )

        // Install handler and write request on the channel's EventLoop so all
        // pipeline mutations and idle timer scheduling are serialized.
        channel.eventLoop.execute {
            guard channel.isActive else {
                state.fail(Self.urlError(NSURLErrorNetworkConnectionLost, "connection closed"))
                return
            }
            do {
                try channel.pipeline.syncOperations.addHandler(handler)
            } catch {
                state.fail(Self.mapError(error))
                channel.close(promise: nil)
                return
            }

            state.armIdleTimerOnEventLoop()
            requestBytesWritten?.withLockedValue { $0 = true }
            channel.write(HTTPClientRequestPart.head(head), promise: nil)
            if let body, !body.isEmpty {
                var buffer = channel.allocator.buffer(capacity: body.count)
                buffer.writeBytes(body)
                channel.write(HTTPClientRequestPart.body(.byteBuffer(buffer)), promise: nil)
            }
            channel.writeAndFlush(HTTPClientRequestPart.end(nil)).whenFailure { error in
                state.fail(Self.mapError(error))
                channel.close(promise: nil)
            }
        }

        do {
            let response = try await withTaskCancellationHandler {
                try await state.awaitResponseHead()
            } onCancel: {
                // Settle the header continuation with `CancellationError` BEFORE
                // closing the channel so `channelInactive` / `abort` cannot
                // replace it with an `NSURLError`.
                state.cancelResponseHead()
                state.abort(error: CancellationError())
            }
            let abortClosure: @Sendable () -> Void = {
                state.abort(error: Self.urlError(NSURLErrorCancelled, "cancelled"))
            }
            return (response, bodyStream, abortClosure)
        } catch {
            state.abort(error: error)
            throw error
        }
    }

    // MARK: - SSL context

    private func resolvedSSLContext() throws -> NIOSSLContext {
        let cached = sslContextBox.withLockedValue { $0 }
        if let cached { return try cached.get() }

        let result: Result<NIOSSLContext, Error> = Result {
            var config = TLSConfiguration.makeClientConfiguration()
            config.applicationProtocols = ["http/1.1"]
            if let certFile = ProcessInfo.processInfo.environment["SSL_CERT_FILE"], !certFile.isEmpty {
                config.trustRoots = .file(certFile)
            }
            return try NIOSSLContext(configuration: config)
        }
        sslContextBox.withLockedValue { box in
            if box == nil { box = result }
        }
        return try result.get()
    }

    // MARK: - Helpers

    struct Endpoint: Hashable, Sendable {
        let scheme: String
        let host: String
        let port: Int
        var isTLS: Bool { scheme == "https" }
        var isDefaultPort: Bool { (scheme == "https" && port == 443) || (scheme == "http" && port == 80) }

        init(url: URL) throws {
            guard let rawScheme = url.scheme?.lowercased(),
                  rawScheme == "http" || rawScheme == "https",
                  let rawHost = url.host, !rawHost.isEmpty
            else {
                throw LinuxNIOHTTPTransport.urlError(NSURLErrorUnsupportedURL, "unsupported URL")
            }
            self.scheme = rawScheme
            self.host = rawHost
            self.port = url.port ?? (rawScheme == "https" ? 443 : 80)
        }
    }

    static func requestURI(for url: URL) -> String {
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: true) {
            let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
            if let query = components.percentEncodedQuery {
                return "\(path)?\(query)"
            }
            return path
        }
        let path = url.path.isEmpty ? "/" : url.path
        if let query = url.query {
            return "\(path)?\(query)"
        }
        return path
    }

    static func buildHTTPHeaders(
        endpoint: Endpoint,
        method: String,
        headers: [String: String],
        bodyCount: Int?
    ) -> HTTPHeaders {
        var result = HTTPHeaders()
        var lowerNames = Set<String>()
        for (name, value) in headers {
            result.add(name: name, value: value)
            lowerNames.insert(name.lowercased())
        }
        if !lowerNames.contains("host") {
            let hostHeader: String
            let formattedHost = endpoint.host.contains(":") && !endpoint.host.hasPrefix("[")
                ? "[\(endpoint.host)]"
                : endpoint.host
            hostHeader = endpoint.isDefaultPort ? formattedHost : "\(formattedHost):\(endpoint.port)"
            result.add(name: "Host", value: hostHeader)
        }
        if !lowerNames.contains("content-length") && !lowerNames.contains("transfer-encoding") {
            if let bodyCount, bodyCount > 0 {
                result.add(name: "Content-Length", value: String(bodyCount))
            } else if method == "POST" || method == "PUT" || method == "PATCH" {
                result.add(name: "Content-Length", value: "0")
            }
        }
        if !lowerNames.contains("connection") {
            result.add(name: "Connection", value: "keep-alive")
        }
        if !lowerNames.contains("user-agent") {
            result.add(name: "User-Agent", value: "kwwk/1.0")
        }
        return result
    }

    static func redirectTarget(for response: HTTPURLResponse, baseURL: URL) -> URL? {
        guard [301, 302, 303, 307, 308].contains(response.statusCode),
              let location = response.value(forHTTPHeaderField: "Location"),
              !location.isEmpty,
              let resolved = URL(string: location, relativeTo: baseURL)?.absoluteURL
        else { return nil }
        return resolved
    }

    static func isSameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let ls = lhs.scheme?.lowercased(), let rs = rhs.scheme?.lowercased(), ls == rs,
              let lh = lhs.host?.lowercased(), let rh = rhs.host?.lowercased(), lh == rh
        else { return false }
        let lp = lhs.port ?? (ls == "https" ? 443 : 80)
        let rp = rhs.port ?? (rs == "https" ? 443 : 80)
        return lp == rp
    }

    static func removingHeaders(_ lowerNames: Set<String>, from headers: [String: String]) -> [String: String] {
        headers.filter { !lowerNames.contains($0.key.lowercased()) }
    }

    static func isIPAddress(_ host: String) -> Bool {
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 { return true }
        var ipv6 = in6_addr()
        let stripped = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if inet_pton(AF_INET6, stripped, &ipv6) == 1 { return true }
        return false
    }

    static func isIdempotentMethod(_ method: String) -> Bool {
        switch method.uppercased() {
        case "GET", "HEAD", "OPTIONS", "PUT", "DELETE":
            return true
        default:
            return false
        }
    }

    static func shouldRetryPooledFailure(
        _ error: Error,
        method: String,
        requestBytesWritten: Bool
    ) -> Bool {
        let isConnectionLost: Bool
        if let urlError = error as? URLError {
            isConnectionLost = urlError.code == .networkConnectionLost
        } else {
            let nsError = error as NSError
            isConnectionLost = nsError.domain == NSURLErrorDomain
                && nsError.code == NSURLErrorNetworkConnectionLost
        }
        guard isConnectionLost else { return false }
        return !requestBytesWritten || isIdempotentMethod(method)
    }

    static func urlError(_ code: Int, _ message: String, underlying: Error? = nil) -> NSError {
        var userInfo: [String: Any] = [NSLocalizedDescriptionKey: message]
        if let underlying {
            userInfo[NSUnderlyingErrorKey] = underlying
        }
        return NSError(domain: NSURLErrorDomain, code: code, userInfo: userInfo)
    }

    static func mapError(_ error: Error) -> Error {
        if error is CancellationError { return error }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return ns }
        if let sslError = error as? NIOSSLError {
            if case .uncleanShutdown = sslError {
                return urlError(NSURLErrorNetworkConnectionLost, "TLS connection closed unexpectedly", underlying: error)
            }
            return urlError(NSURLErrorSecureConnectionFailed, String(describing: sslError), underlying: error)
        }
        if let connError = error as? NIOConnectionError {
            if connError.connectionErrors.isEmpty && (connError.dnsAError != nil || connError.dnsAAAAError != nil) {
                return urlError(NSURLErrorCannotFindHost, "cannot find host: \(connError.host)", underlying: error)
            }
            if let first = connError.connectionErrors.first {
                return mapError(first.error)
            }
            return urlError(NSURLErrorCannotConnectToHost, String(describing: connError), underlying: error)
        }
        if let channelError = error as? ChannelError {
            switch channelError {
            case .connectTimeout:
                return urlError(NSURLErrorTimedOut, "connection timed out", underlying: error)
            case .eof, .ioOnClosedChannel, .outputClosed:
                return urlError(NSURLErrorNetworkConnectionLost, "network connection lost", underlying: error)
            default:
                return urlError(NSURLErrorCannotConnectToHost, String(describing: channelError), underlying: error)
            }
        }
        if let ioError = error as? IOError {
            switch ioError.errnoCode {
            case ETIMEDOUT:
                return urlError(NSURLErrorTimedOut, ioError.localizedDescription, underlying: error)
            case ECONNREFUSED, ENETUNREACH, EHOSTUNREACH:
                return urlError(NSURLErrorCannotConnectToHost, ioError.localizedDescription, underlying: error)
            case ECONNRESET, EPIPE, ECONNABORTED, ENOTCONN:
                return urlError(NSURLErrorNetworkConnectionLost, ioError.localizedDescription, underlying: error)
            default:
                return urlError(NSURLErrorNetworkConnectionLost, ioError.localizedDescription, underlying: error)
            }
        }
        return urlError(NSURLErrorUnknown, error.localizedDescription, underlying: error)
    }
}

// MARK: - Per-request state bridging NIO EventLoop -> Swift Concurrency

private final class RequestState: @unchecked Sendable {
    private struct Locked {
        var headerContinuation: CheckedContinuation<HTTPURLResponse, Error>?
        var pendingHeader: Result<HTTPURLResponse, Error>?
        var headerResolved = false

        var bodyContinuation: AsyncThrowingStream<Data, Error>.Continuation?
        var pendingChunks: [Data] = []
        var pendingCompletion: Error??
        var bodyFinished = false

        var cancelRegistration: CancellationRegistration?
        var aborted = false
    }

    private let locked = NIOLockedValueBox(Locked())
    let url: URL
    let endpoint: LinuxNIOHTTPTransport.Endpoint
    let method: String
    let channel: Channel
    let timeoutSeconds: TimeInterval
    let allowKeepAlive: Bool
    let pool: ConnectionPool

    // EventLoop-confined state (accessed only on `channel.eventLoop`):
    private var idleTimer: Scheduled<Void>?
    private var responseKeepAlive = false
    private var responseCompleted = false
    private var inflater: StreamingInflater?

    init(
        url: URL,
        endpoint: LinuxNIOHTTPTransport.Endpoint,
        method: String,
        channel: Channel,
        timeoutSeconds: TimeInterval,
        allowKeepAlive: Bool,
        pool: ConnectionPool
    ) {
        self.url = url
        self.endpoint = endpoint
        self.method = method
        self.channel = channel
        self.timeoutSeconds = timeoutSeconds
        self.allowKeepAlive = allowKeepAlive
        self.pool = pool
    }

    func setCancelRegistration(_ reg: CancellationRegistration?) {
        locked.withLockedValue { $0.cancelRegistration = reg }
    }

    func cancelResponseHead() {
        let cont: CheckedContinuation<HTTPURLResponse, Error>? = locked.withLockedValue { st in
            st.aborted = true
            guard !st.headerResolved else { return nil }
            st.headerResolved = true
            if let c = st.headerContinuation {
                st.headerContinuation = nil
                return c
            }
            st.pendingHeader = .failure(CancellationError())
            return nil
        }
        cont?.resume(throwing: CancellationError())
    }

    func awaitResponseHead() async throws -> HTTPURLResponse {
        let response = try await withCheckedThrowingContinuation { cont in
            let immediate: Result<HTTPURLResponse, Error>? = locked.withLockedValue { st in
                if let pending = st.pendingHeader {
                    st.pendingHeader = nil
                    return pending
                }
                if Task.isCancelled {
                    st.aborted = true
                    st.headerResolved = true
                    return .failure(CancellationError())
                }
                st.headerContinuation = cont
                return nil
            }
            if let immediate {
                cont.resume(with: immediate)
            }
        }
        try Task.checkCancellation()
        return response
    }

    func attachBodyContinuation(_ continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        let (chunks, completion): ([Data], Error??) = locked.withLockedValue { st in
            st.bodyContinuation = continuation
            let chunks = st.pendingChunks
            st.pendingChunks.removeAll()
            let comp = st.pendingCompletion
            st.pendingCompletion = nil
            if comp != nil { st.bodyFinished = true }
            return (chunks, comp)
        }
        for chunk in chunks {
            continuation.yield(chunk)
        }
        if let completion {
            if let err = completion {
                continuation.finish(throwing: err)
            } else {
                continuation.finish()
            }
        }
    }

    func armIdleTimerOnEventLoop() {
        channel.eventLoop.preconditionInEventLoop()
        idleTimer?.cancel()
        guard !responseCompleted else { return }
        let delay = TimeAmount.nanoseconds(Int64(max(0.1, timeoutSeconds) * 1_000_000_000))
        idleTimer = channel.eventLoop.scheduleTask(in: delay) { [weak self] in
            guard let self, !self.responseCompleted else { return }
            self.failOnEventLoop(
                LinuxNIOHTTPTransport.urlError(NSURLErrorTimedOut, "The request timed out.")
            )
            self.channel.close(promise: nil)
        }
    }

    func receiveHeadOnEventLoop(_ head: HTTPResponseHead) {
        channel.eventLoop.preconditionInEventLoop()
        armIdleTimerOnEventLoop()
        // Ignore 1xx informational responses (e.g. 100 Continue) except 101 Switching Protocols.
        if head.status.code >= 100 && head.status.code < 200 && head.status.code != 101 {
            return
        }
        responseKeepAlive = allowKeepAlive && head.isKeepAlive

        // Merge duplicate response headers per RFC 9110.
        var headerFields: [String: String] = [:]
        var canonicalKeyByLower: [String: String] = [:]
        for (name, value) in head.headers {
            let lower = name.lowercased()
            if let existingKey = canonicalKeyByLower[lower], let existingVal = headerFields[existingKey] {
                headerFields[existingKey] = "\(existingVal), \(value)"
            } else {
                canonicalKeyByLower[lower] = name
                headerFields[name] = value
            }
        }

        if method != "HEAD",
           let encodingKey = canonicalKeyByLower["content-encoding"],
           let encoding = headerFields[encodingKey]?.lowercased() {
            if encoding.contains("gzip") || encoding.contains("deflate") {
                inflater = StreamingInflater()
            }
        }

        let response = HTTPURLResponse(
            url: url,
            statusCode: Int(head.status.code),
            httpVersion: "HTTP/\(head.version.major).\(head.version.minor)",
            headerFields: headerFields
        )!

        let cont: CheckedContinuation<HTTPURLResponse, Error>? = locked.withLockedValue { st in
            guard !st.headerResolved else { return nil }
            st.headerResolved = true
            if let c = st.headerContinuation {
                st.headerContinuation = nil
                return c
            }
            st.pendingHeader = .success(response)
            return nil
        }
        cont?.resume(returning: response)
    }

    func receiveBodyOnEventLoop(_ buffer: ByteBuffer) {
        channel.eventLoop.preconditionInEventLoop()
        armIdleTimerOnEventLoop()
        guard buffer.readableBytes > 0 else { return }
        let raw = Data(buffer.readableBytesView)
        let data: Data
        if let inflater {
            do {
                data = try inflater.decompressChunk(raw)
            } catch {
                failOnEventLoop(
                    LinuxNIOHTTPTransport.urlError(
                        NSURLErrorCannotDecodeContentData,
                        error.localizedDescription,
                        underlying: error
                    )
                )
                channel.close(promise: nil)
                return
            }
        } else {
            data = raw
        }
        guard !data.isEmpty else { return }

        let cont: AsyncThrowingStream<Data, Error>.Continuation? = locked.withLockedValue { st in
            guard !st.bodyFinished && !st.aborted else { return nil }
            if let c = st.bodyContinuation {
                return c
            }
            st.pendingChunks.append(data)
            return nil
        }
        cont?.yield(data)
    }

    func receiveEndOnEventLoop(handler: NIOHTTPStreamHandler) {
        channel.eventLoop.preconditionInEventLoop()
        guard !responseCompleted else { return }
        responseCompleted = true
        idleTimer?.cancel()
        idleTimer = nil

        if let inflater {
            let tail = (try? inflater.finish()) ?? Data()
            self.inflater = nil
            if !tail.isEmpty {
                let cont: AsyncThrowingStream<Data, Error>.Continuation? = locked.withLockedValue { st in
                    guard !st.bodyFinished && !st.aborted else { return nil }
                    if let c = st.bodyContinuation { return c }
                    st.pendingChunks.append(tail)
                    return nil
                }
                cont?.yield(tail)
            }
        }

        let (bodyCont, cancelReg): (AsyncThrowingStream<Data, Error>.Continuation?, CancellationRegistration?) =
            locked.withLockedValue { st in
                let reg = st.cancelRegistration
                st.cancelRegistration = nil
                if st.bodyFinished { return (nil, reg) }
                st.bodyFinished = true
                if let c = st.bodyContinuation {
                    st.bodyContinuation = nil
                    return (c, reg)
                }
                st.pendingCompletion = .some(nil)
                return (nil, reg)
            }
        cancelReg?.cancel()
        bodyCont?.finish()

        let shouldPool = responseKeepAlive && channel.isActive && !locked.withLockedValue { $0.aborted }
        if shouldPool {
            channel.pipeline.removeHandler(handler).whenComplete { [channel, endpoint, pool] result in
                if case .success = result, channel.isActive {
                    pool.checkin(channel, for: endpoint)
                } else {
                    channel.close(promise: nil)
                }
            }
        } else {
            channel.close(promise: nil)
        }
    }

    func failOnEventLoop(_ error: Error) {
        channel.eventLoop.preconditionInEventLoop()
        guard !responseCompleted else { return }
        responseCompleted = true
        idleTimer?.cancel()
        idleTimer = nil
        inflater = nil
        deliverFailure(error)
    }

    func fail(_ error: Error) {
        if channel.eventLoop.inEventLoop {
            failOnEventLoop(error)
        } else {
            channel.eventLoop.execute { self.failOnEventLoop(error) }
        }
    }

    func abort(error: Error) {
        locked.withLockedValue { $0.aborted = true }
        channel.eventLoop.execute {
            self.failOnEventLoop(error)
            self.channel.close(promise: nil)
        }
    }

    func consumerTerminated() {
        let wasCompleted = locked.withLockedValue { st -> Bool in
            let done = st.bodyFinished
            st.aborted = true
            st.bodyContinuation = nil
            return done
        }
        if !wasCompleted {
            channel.eventLoop.execute {
                self.failOnEventLoop(LinuxNIOHTTPTransport.urlError(NSURLErrorCancelled, "cancelled"))
                self.channel.close(promise: nil)
            }
        }
    }

    private func deliverFailure(_ error: Error) {
        let mapped = LinuxNIOHTTPTransport.mapError(error)
        let (headerCont, bodyCont, cancelReg): (
            CheckedContinuation<HTTPURLResponse, Error>?,
            AsyncThrowingStream<Data, Error>.Continuation?,
            CancellationRegistration?
        ) = locked.withLockedValue { st in
            let reg = st.cancelRegistration
            st.cancelRegistration = nil

            var hCont: CheckedContinuation<HTTPURLResponse, Error>?
            if !st.headerResolved {
                st.headerResolved = true
                if let c = st.headerContinuation {
                    st.headerContinuation = nil
                    hCont = c
                } else {
                    st.pendingHeader = .failure(mapped)
                }
            }

            var bCont: AsyncThrowingStream<Data, Error>.Continuation?
            if !st.bodyFinished {
                st.bodyFinished = true
                if let c = st.bodyContinuation {
                    st.bodyContinuation = nil
                    bCont = c
                } else {
                    st.pendingCompletion = .some(mapped)
                }
            }
            return (hCont, bCont, reg)
        }
        cancelReg?.cancel()
        headerCont?.resume(throwing: mapped)
        bodyCont?.finish(throwing: mapped)
    }
}

// MARK: - NIO ChannelInboundHandler

private final class NIOHTTPStreamHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart

    private let state: RequestState

    init(state: RequestState) {
        self.state = state
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            state.receiveHeadOnEventLoop(head)
        case .body(let buffer):
            state.receiveBodyOnEventLoop(buffer)
        case .end:
            state.receiveEndOnEventLoop(handler: self)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        state.failOnEventLoop(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        state.failOnEventLoop(
            LinuxNIOHTTPTransport.urlError(NSURLErrorNetworkConnectionLost, "connection closed before response ended")
        )
        context.fireChannelInactive()
    }
}

// MARK: - Keep-alive connection pool

private final class IdlePoolChannelHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart

    private let onEvict: @Sendable () -> Void
    private var evicted = false

    init(onEvict: @escaping @Sendable () -> Void) {
        self.onEvict = onEvict
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // Unsolicited data on an idle HTTP/1.1 connection means protocol desync; drop it.
        evict(context: context)
    }

    func channelInactive(context: ChannelHandlerContext) {
        evict(context: context)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        evict(context: context)
    }

    private func evict(context: ChannelHandlerContext) {
        guard !evicted else { return }
        evicted = true
        onEvict()
        context.close(promise: nil)
    }
}

private final class ConnectionPool: @unchecked Sendable {
    private final class Entry: @unchecked Sendable {
        let id: UUID
        let channel: Channel
        // Set once on `channel.eventLoop` before publishing into `entries`;
        // cancelled/removed only on `channel.eventLoop`.
        let idleHandler: IdlePoolChannelHandler
        let expiryTask: Scheduled<Void>

        init(
            id: UUID,
            channel: Channel,
            idleHandler: IdlePoolChannelHandler,
            expiryTask: Scheduled<Void>
        ) {
            self.id = id
            self.channel = channel
            self.idleHandler = idleHandler
            self.expiryTask = expiryTask
        }
    }

    private let maxPerKey: Int
    private let idleTTLSeconds: TimeInterval
    private let entries = NIOLockedValueBox<[LinuxNIOHTTPTransport.Endpoint: [Entry]]>([:])

    init(maxPerKey: Int, idleTTLSeconds: TimeInterval) {
        self.maxPerKey = maxPerKey
        self.idleTTLSeconds = idleTTLSeconds
    }

    func checkout(for endpoint: LinuxNIOHTTPTransport.Endpoint) -> Channel? {
        while true {
            let candidate: Entry? = entries.withLockedValue { map in
                guard var list = map[endpoint], !list.isEmpty else { return nil }
                // LIFO reuse prefers the freshest warm connection.
                let entry = list.removeLast()
                if list.isEmpty { map[endpoint] = nil } else { map[endpoint] = list }
                return entry
            }
            guard let entry = candidate else { return nil }
            if entry.channel.isActive {
                Self.teardownOnEventLoop(entry, closeChannel: false)
                return entry.channel
            }
            Self.teardownOnEventLoop(entry, closeChannel: true)
        }
    }

    func checkin(_ channel: Channel, for endpoint: LinuxNIOHTTPTransport.Endpoint) {
        let ttl = TimeAmount.nanoseconds(Int64(idleTTLSeconds * 1_000_000_000))
        channel.eventLoop.execute { [weak self] in
            guard let self else {
                channel.close(promise: nil)
                return
            }
            guard channel.isActive else {
                channel.close(promise: nil)
                return
            }
            let entryId = UUID()
            let evict: @Sendable () -> Void = { [weak self] in
                _ = self?.remove(id: entryId, for: endpoint)
            }
            let idleHandler = IdlePoolChannelHandler(onEvict: evict)
            do {
                try channel.pipeline.syncOperations.addHandler(idleHandler)
            } catch {
                channel.close(promise: nil)
                return
            }
            let expiryTask = channel.eventLoop.scheduleTask(in: ttl) { [weak self] in
                // Only close if this entry was still idle in the pool; a
                // concurrent `checkout` may have already claimed the channel.
                if self?.remove(id: entryId, for: endpoint) == true {
                    channel.close(promise: nil)
                }
            }
            let entry = Entry(
                id: entryId,
                channel: channel,
                idleHandler: idleHandler,
                expiryTask: expiryTask
            )
            let evictedOld: Entry? = self.entries.withLockedValue { map in
                var list = map[endpoint] ?? []
                list.append(entry)
                let dropped = list.count > self.maxPerKey ? list.removeFirst() : nil
                map[endpoint] = list
                return dropped
            }
            if let evictedOld {
                Self.teardownOnEventLoop(evictedOld, closeChannel: true)
            }
        }
    }

    private static func teardownOnEventLoop(_ entry: Entry, closeChannel: Bool) {
        entry.channel.eventLoop.execute {
            entry.expiryTask.cancel()
            _ = entry.channel.pipeline.removeHandler(entry.idleHandler)
            if closeChannel {
                entry.channel.close(promise: nil)
            }
        }
    }

    @discardableResult
    private func remove(id: UUID, for endpoint: LinuxNIOHTTPTransport.Endpoint) -> Bool {
        let removed: Entry? = entries.withLockedValue { map in
            guard var list = map[endpoint], let idx = list.firstIndex(where: { $0.id == id }) else { return nil }
            let entry = list.remove(at: idx)
            if list.isEmpty { map[endpoint] = nil } else { map[endpoint] = list }
            return entry
        }
        guard let removed else { return false }
        if removed.channel.eventLoop.inEventLoop {
            removed.expiryTask.cancel()
        } else {
            removed.channel.eventLoop.execute {
                removed.expiryTask.cancel()
            }
        }
        return true
    }
}

// MARK: - Streaming gzip / deflate inflater (for Content-Encoding responses)

private final class StreamingInflater {
    private var stream = z_stream()
    private var initialized = false
    private static let chunkSize = 16 * 1024

    init?() {
        // 15 + 32 auto-detects gzip and zlib (deflate) headers.
        let status = inflateInit2_(&stream, 15 + 32, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else { return nil }
        initialized = true
    }

    deinit {
        if initialized {
            inflateEnd(&stream)
        }
    }

    func decompressChunk(_ input: Data) throws -> Data {
        guard initialized, !input.isEmpty else { return Data() }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: Self.chunkSize)
        var source = [UInt8](input)
        let sourceCount = source.count

        let code: Int32 = source.withUnsafeMutableBufferPointer { srcPtr in
            stream.next_in = srcPtr.baseAddress
            stream.avail_in = uInt(sourceCount)
            var status: Int32 = Z_OK
            while stream.avail_in > 0 {
                status = buffer.withUnsafeMutableBufferPointer { outPtr in
                    stream.next_out = outPtr.baseAddress
                    stream.avail_out = uInt(outPtr.count)
                    let res = inflate(&stream, Z_SYNC_FLUSH)
                    let produced = outPtr.count - Int(stream.avail_out)
                    if produced > 0 {
                        output.append(outPtr.baseAddress!, count: produced)
                    }
                    return res
                }
                if status == Z_STREAM_END || status == Z_BUF_ERROR { break }
                if status != Z_OK { return status }
            }
            return status
        }

        if code != Z_OK && code != Z_STREAM_END && code != Z_BUF_ERROR {
            throw NSError(
                domain: NSURLErrorDomain,
                code: NSURLErrorCannotDecodeContentData,
                userInfo: [NSLocalizedDescriptionKey: "zlib inflate failed (code \(code))"]
            )
        }
        return output
    }

    func finish() throws -> Data {
        guard initialized else { return Data() }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: Self.chunkSize)
        stream.next_in = nil
        stream.avail_in = 0
        while true {
            let status: Int32 = buffer.withUnsafeMutableBufferPointer { outPtr in
                stream.next_out = outPtr.baseAddress
                stream.avail_out = uInt(outPtr.count)
                let res = inflate(&stream, Z_FINISH)
                let produced = outPtr.count - Int(stream.avail_out)
                if produced > 0 {
                    output.append(outPtr.baseAddress!, count: produced)
                }
                return res
            }
            if status != Z_OK { break }
        }
        return output
    }
}
#endif
