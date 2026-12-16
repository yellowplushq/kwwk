import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import NIOConcurrencyHelpers

/// Minimal HTTP client abstraction used by streaming providers. Tests inject a
/// stub implementation; production code uses `URLSessionHTTPClient`.
public protocol HTTPClient: Sendable {
    /// Open a streaming POST request and return an async stream of response
    /// body chunks. Each element is one `didReceive data:` chunk exactly as it
    /// arrived off the socket — consumers (e.g. `SSEParser`, `parseAWSEventStream`)
    /// split it into lines/frames themselves. The returned `response` is the
    /// initial HTTP response.
    ///
    /// The stream is single-consumer and finishes (optionally throwing) when the
    /// request completes or errors. Cancelling the consuming task aborts both
    /// the await for response headers and the body stream; `cancellation`
    /// additionally allows out-of-band cancellation from another task.
    func stream(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        cancellation: CancellationHandle?
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>)
    func stream(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        cancellation: CancellationHandle?,
        timeoutSeconds: TimeInterval
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>)
}

extension HTTPClient {
    public func stream(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        cancellation: CancellationHandle?,
        timeoutSeconds: TimeInterval
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        try await stream(url: url, method: method, headers: headers, body: body, cancellation: cancellation)
    }
}

public final class URLSessionHTTPClient: HTTPClient, @unchecked Sendable {
    /// Which redirects a client's session follows.
    public enum RedirectPolicy: Sendable {
        /// Every redirect, as `URLSession` does by default.
        case follow
        /// Only one that stays within the origin that answered it, or moves
        /// plain HTTP to HTTPS on the same host and default ports. Any other
        /// redirect is not followed: the caller gets the 3xx answer itself,
        /// and the request's headers and body never reach the other host.
        case sameOrigin
        /// Refuse every redirect and return the 3xx response directly.
        case never

        /// Whether a redirect from `from` to `to` is followed.
        func follows(from: URL, to: URL) -> Bool {
            switch self {
            case .follow: return true
            case .never: return false
            case .sameOrigin: break
            }
            guard to.user == nil, to.password == nil,
                  let fromHost = from.host?.lowercased(), !fromHost.isEmpty,
                  let toHost = to.host?.lowercased(), fromHost == toHost,
                  let fromScheme = from.scheme?.lowercased(), let toScheme = to.scheme?.lowercased()
            else { return false }
            func port(_ url: URL, _ scheme: String) -> Int? {
                url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : nil)
            }
            switch (fromScheme, toScheme) {
            case ("https", "https"), ("http", "http"):
                return port(from, fromScheme) == port(to, toScheme)
            case ("http", "https"):
                return port(from, fromScheme) == 80 && port(to, toScheme) == 443
            default:
                return false
            }
        }
    }

    /// The long-lived session that owns the connection pool. Reused across every
    /// request so TCP/TLS connections are kept alive between API calls instead
    /// of paying a fresh handshake per request.
    public let session: URLSession
    private let delegate: StreamingSessionDelegate
    private let compressRequestBodies: Bool
    private let compressionSupport = RequestBodyCompression.SupportCache()
    #if os(Linux)
    private let redirects: RedirectPolicy
    /// Internal for the transport regression test.
    let useLinuxNIOTransport: Bool
    #endif

    /// One client that lives as long as the process, for short-lived callers
    /// that follow redirects by default (MCP transports use their own
    /// same-origin singleton). Releasing a `URLSession` while other sessions
    /// have requests in flight aborts the process on
    /// swift-corelibs-foundation ("_MultiHandle deallocated with non-zero
    /// retain count"), so such callers share a process-lifetime instance
    /// instead of making and dropping their own.
    public static let shared = URLSessionHTTPClient()

    public init(
        session: URLSession? = nil,
        redirects: RedirectPolicy = .follow,
        compressRequestBodies: Bool? = nil
    ) {
        let delegate = StreamingSessionDelegate(redirects: redirects)
        self.delegate = delegate
        self.compressRequestBodies = compressRequestBodies ?? RequestBodyCompression.isEnabledByEnvironment()
        // A `URLSession`'s delegate is fixed at creation, so an injected session
        // can only donate its configuration; we build our own session bound to
        // the demultiplexing delegate. Cookies/cache stay disabled either way.
        let configuration = session?.configuration ?? Self.isolatedConfiguration()
        self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        #if os(Linux)
        self.redirects = redirects
        // Keep URLProtocol test stubs working when a caller explicitly injects
        // a session configured with custom protocolClasses; real traffic uses
        // the SwiftNIO transport to avoid swift-corelibs-foundation's EPOLLOUT
        // busy-spin in MultiHandle.swift.
        let customProtocols = session?.configuration.protocolClasses?.filter {
            String(describing: $0) != "_HTTPURLProtocol" && String(describing: $0) != "_FileURLProtocol"
        } ?? []
        self.useLinuxNIOTransport = customProtocols.isEmpty
        #endif
    }

    deinit {
        // Let in-flight tasks drain, then release the delegate the session
        // retains. Without this the session (and its delegate) would leak.
        session.finishTasksAndInvalidate()
    }

    public func stream(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        cancellation: CancellationHandle?
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        try await stream(
            url: url,
            method: method,
            headers: headers,
            body: body,
            cancellation: cancellation,
            timeoutSeconds: session.configuration.timeoutIntervalForRequest
        )
    }

    /// Internal for cancellation and leak tests (`@testable import KWWKAuth`).
    var activeTaskCountForTesting: Int {
        delegate.activeTaskCount
    }

    public func stream(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        cancellation: CancellationHandle?,
        timeoutSeconds: TimeInterval
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        let prepared: RequestBodyCompression.PreparedRequest
        if compressRequestBodies {
            prepared = RequestBodyCompression.prepare(
                url: url,
                method: method,
                headers: headers,
                body: body,
                cache: compressionSupport
            )
        } else {
            prepared = RequestBodyCompression.PreparedRequest(
                headers: headers,
                body: body,
                compressed: false,
                endpointKey: RequestBodyCompression.endpointKey(for: url)
            )
        }

        let (http, stream) = try await sendAttempt(
            url: url,
            method: method,
            headers: prepared.headers,
            body: prepared.body,
            cancellation: cancellation,
            timeoutSeconds: timeoutSeconds
        )

        if prepared.compressed {
            let priorSupport = compressionSupport.state(for: prepared.endpointKey)
            if RequestBodyCompression.shouldRetryUncompressed(
                statusCode: http.statusCode,
                cachedSupport: priorSupport
            ) {
                // Drain a small error body (up to 64 KiB) so keep-alive sockets
                // can be reused cleanly before retrying uncompressed.
                var drained = 0
                do {
                    for try await chunk in stream {
                        drained += chunk.count
                        if drained >= 65_536 { break }
                    }
                } catch {}
                try Task.checkCancellation()

                let (retryHTTP, retryStream) = try await sendAttempt(
                    url: url,
                    method: method,
                    headers: headers,
                    body: body,
                    cancellation: cancellation,
                    timeoutSeconds: timeoutSeconds
                )
                if RequestBodyCompression.retryProvesUnsupported(
                    compressedStatusCode: http.statusCode,
                    uncompressedStatusCode: retryHTTP.statusCode
                ) {
                    compressionSupport.record(.unsupported, for: prepared.endpointKey)
                }
                if retryHTTP.statusCode >= 400 {
                    let teed = await ProviderErrorCapture.tee(
                        method: method,
                        url: url,
                        response: retryHTTP,
                        body: retryStream
                    )
                    try Task.checkCancellation()
                    return (retryHTTP, teed)
                }
                return (retryHTTP, retryStream)
            }

            if (200...299).contains(http.statusCode) {
                compressionSupport.record(.supported, for: prepared.endpointKey)
            }
        }

        if http.statusCode >= 400 {
            let teed = await ProviderErrorCapture.tee(method: method, url: url, response: http, body: stream)
            try Task.checkCancellation()
            return (http, teed)
        }
        return (http, stream)
    }

    private func sendAttempt(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        cancellation: CancellationHandle?,
        timeoutSeconds: TimeInterval
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        try Task.checkCancellation()
        if cancellation?.isCancelled == true {
            throw NSError(
                domain: NSURLErrorDomain,
                code: NSURLErrorCancelled,
                userInfo: [NSLocalizedDescriptionKey: "cancelled"]
            )
        }

        #if os(Linux)
        if useLinuxNIOTransport,
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            let (http, stream) = try await LinuxNIOHTTPTransport.shared.stream(
                url: url,
                method: method,
                headers: headers,
                body: body,
                cancellation: cancellation,
                timeoutSeconds: timeoutSeconds,
                redirects: redirects
            )
            try Task.checkCancellation()
            return (http, stream)
        }
        #endif

        var request = URLRequest(url: url)
        request.timeoutInterval = timeoutSeconds
        request.httpMethod = method
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        request.httpBody = body

        let task = session.dataTask(with: request)
        let id = task.taskIdentifier
        let cancelSlot = NIOLockedValueBox<(reg: CancellationRegistration?, retired: Bool)>((nil, false))
        let retireCancellation: @Sendable () -> Void = {
            let reg = cancelSlot.withLockedValue { slot -> CancellationRegistration? in
                slot.retired = true
                let r = slot.reg
                slot.reg = nil
                return r
            }
            reg?.cancel()
        }
        // Register the body stream before attaching external cancellation or
        // calling `resume()` so an immediate `didCompleteWithError` always
        // finds `states[id]`. The stream aborts the request when the consumer
        // stops iterating (or its task is cancelled); either termination also
        // retires the cancellation listener.
        let stream = delegate.makeBodyStream(for: id, onCancel: { [weak task] in
            task?.cancel()
            retireCancellation()
        })
        // Bridge external cancellation for the request's whole lifetime.
        if let reg = cancellation?.onCancel({ [weak task] _ in task?.cancel() }) {
            let shouldCancelNow = cancelSlot.withLockedValue { slot -> Bool in
                if slot.retired { return true }
                slot.reg = reg
                return false
            }
            if shouldCancelNow { reg.cancel() }
        }
        task.resume()

        do {
            let http = try await delegate.awaitHeader(for: id) { [weak task] in
                task?.cancel()
            }
            try Task.checkCancellation()
            return (http, stream)
        } catch {
            task.cancel()
            retireCancellation()
            delegate.terminateBody(for: id)
            throw error
        }
    }
}

extension URLSessionHTTPClient {
    /// How long a request may go without a byte (before the headers or
    /// between body chunks) before it fails with NSURLErrorTimedOut (-1001),
    /// on Darwin and in FoundationNetworking alike. URLSession's 60 s default
    /// is shorter than a model provider (or a gateway queueing in front of
    /// one) may take to answer a long-context request, so every attempt
    /// timed out. Codex's stream idle timeout is the same 300 s.
    public static let defaultIdleTimeoutSeconds: TimeInterval = 300
}

private extension URLSessionHTTPClient {
    static func isolatedConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = defaultIdleTimeoutSeconds
        return configuration
    }
}

/// A single session-level delegate that demultiplexes callbacks by
/// `dataTask.taskIdentifier` into per-request header/body continuations. One
/// delegate (and one session) serves every concurrent request so the session's
/// connection pool is shared.
private final class StreamingSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// Per-request state. A request is removed once both its header result has
    /// been handed to `awaitHeader`'s continuation and its body stream has
    /// finished — either side may complete first.
    private struct TaskState {
        var headerContinuation: CheckedContinuation<HTTPURLResponse, Error>?
        var pendingHeader: Result<HTTPURLResponse, Error>?
        var headerResolved = false
        var headerDelivered = false
        var bodyContinuation: AsyncThrowingStream<Data, Error>.Continuation?
        /// Completion that arrived before the body stream was constructed.
        var pendingCompletion: Error??
        var bodyFinished = false
    }

    private let states = NIOLockedValueBox<[Int: TaskState]>([:])
    private let redirects: URLSessionHTTPClient.RedirectPolicy

    init(redirects: URLSessionHTTPClient.RedirectPolicy) {
        self.redirects = redirects
    }

    var activeTaskCount: Int {
        states.withLockedValue { $0.count }
    }

    // MARK: - Registration (called from `stream(...)`)

    func makeBodyStream(for id: Int, onCancel: @escaping @Sendable () -> Void) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream<Data, Error> { continuation in
            let pending: Error?? = states.withLockedValue { states in
                var st = states[id] ?? TaskState()
                // Replay a completion that landed before the consumer hooked in
                // (server closed between `didReceive response:` and this call).
                if let p = st.pendingCompletion {
                    st.pendingCompletion = nil
                    st.bodyFinished = true
                    states[id] = st
                    Self.removeIfDoneLocked(id, in: &states)
                    return .some(p)
                }
                st.bodyContinuation = continuation
                states[id] = st
                return nil
            }
            if let pending {
                if let err = pending { continuation.finish(throwing: err) }
                else { continuation.finish() }
            }
            continuation.onTermination = { [weak self] _ in
                self?.terminateBody(for: id)
                onCancel()
            }
        }
    }

    func terminateBody(for id: Int) {
        let bodyCont: AsyncThrowingStream<Data, Error>.Continuation? = states.withLockedValue { states in
            guard var st = states[id] else { return nil }
            let cont = st.bodyContinuation
            st.bodyContinuation = nil
            st.bodyFinished = true
            states[id] = st
            Self.removeIfDoneLocked(id, in: &states)
            return cont
        }
        bodyCont?.finish()
    }

    func awaitHeader(
        for id: Int,
        onCancel: @escaping @Sendable () -> Void
    ) async throws -> HTTPURLResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let pending: Result<HTTPURLResponse, Error>? = states.withLockedValue { states in
                    var st = states[id] ?? TaskState()
                    if let p = st.pendingHeader {
                        st.pendingHeader = nil
                        st.headerDelivered = true
                        states[id] = st
                        Self.removeIfDoneLocked(id, in: &states)
                        return p
                    }
                    if Task.isCancelled {
                        st.headerResolved = true
                        st.headerDelivered = true
                        states[id] = st
                        Self.removeIfDoneLocked(id, in: &states)
                        return .failure(CancellationError())
                    }
                    st.headerContinuation = cont
                    states[id] = st
                    return nil
                }
                if let pending {
                    cont.resume(with: pending)
                }
            }
        } onCancel: {
            // Resolve the header continuation with `CancellationError` BEFORE
            // cancelling the URLSession task so `didCompleteWithError` cannot
            // preempt it with `NSURLErrorCancelled` or double-resume.
            self.deliverHeader(id, .failure(CancellationError()))
            onCancel()
        }
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var next = request
        if next.httpBody == nil, next.httpMethod?.uppercased() == "GET" {
            next.setValue(nil, forHTTPHeaderField: "Content-Encoding")
        }
        switch redirects {
        case .follow:
            completionHandler(next)
            return
        case .never:
            completionHandler(nil)
            return
        case .sameOrigin:
            guard let from = response.url ?? task.currentRequest?.url, let to = next.url,
                  redirects.follows(from: from, to: to)
            else {
                completionHandler(nil)
                return
            }
            completionHandler(next)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let id = dataTask.taskIdentifier
        guard let http = response as? HTTPURLResponse else {
            deliverHeader(id, .failure(HTTPClientError.invalidResponse))
            completionHandler(.cancel)
            return
        }
        let accepted = deliverHeader(id, .success(http))
        completionHandler(accepted ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = dataTask.taskIdentifier
        let cont = states.withLockedValue { $0[id]?.bodyContinuation }
        // Deliver the whole chunk in one yield — one stream element per socket
        // read, not one per byte.
        cont?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let id = task.taskIdentifier
        enum HeaderAction {
            case none, resume(CheckedContinuation<HTTPURLResponse, Error>, Result<HTTPURLResponse, Error>)
        }
        enum BodyAction { case none, finish(AsyncThrowingStream<Data, Error>.Continuation, Error?) }
        // If `didReceive response:` never fired, the header continuation gets
        // the failure (DNS/connect), or the task's own response when it ended
        // cleanly without announcing one: swift-corelibs-foundation completes
        // a redirect the delegate did not follow that way, the 3xx answer as
        // the task's response.
        let header: Result<HTTPURLResponse, Error>
        if error == nil, let http = task.response as? HTTPURLResponse {
            header = .success(http)
        } else {
            header = .failure(error ?? HTTPClientError.invalidResponse)
        }

        let actions: (HeaderAction, BodyAction) = states.withLockedValue { states in
            guard var st = states[id] else { return (.none, .none) }
            var headerAction: HeaderAction = .none
            if !st.headerResolved {
                st.headerResolved = true
                if let cont = st.headerContinuation {
                    st.headerContinuation = nil
                    st.headerDelivered = true
                    headerAction = .resume(cont, header)
                } else {
                    st.pendingHeader = header
                }
            }
            var bodyAction: BodyAction = .none
            if let body = st.bodyContinuation {
                st.bodyContinuation = nil
                st.bodyFinished = true
                bodyAction = .finish(body, error)
            } else {
                st.pendingCompletion = .some(error)
            }
            states[id] = st
            Self.removeIfDoneLocked(id, in: &states)
            return (headerAction, bodyAction)
        }

        switch actions.0 {
        case .none: break
        case .resume(let cont, let result): cont.resume(with: result)
        }
        switch actions.1 {
        case .none: break
        case .finish(let body, let error):
            if let error { body.finish(throwing: error) } else { body.finish() }
        }
    }

    // MARK: - Helpers

    @discardableResult
    private func deliverHeader(_ id: Int, _ result: Result<HTTPURLResponse, Error>) -> Bool {
        let outcome: (accepted: Bool, continuation: CheckedContinuation<HTTPURLResponse, Error>?) = states.withLockedValue { states in
            guard var st = states[id], !st.headerResolved else { return (false, nil) }
            st.headerResolved = true
            if let cont = st.headerContinuation {
                st.headerContinuation = nil
                st.headerDelivered = true
                states[id] = st
                Self.removeIfDoneLocked(id, in: &states)
                return (true, cont)
            }
            st.pendingHeader = result
            states[id] = st
            return (true, nil)
        }
        if let continuation = outcome.continuation {
            continuation.resume(with: result)
        }
        return outcome.accepted
    }

    private static func removeIfDoneLocked(_ id: Int, in states: inout [Int: TaskState]) {
        guard let st = states[id] else { return }
        if st.headerDelivered && st.bodyFinished {
            states[id] = nil
        }
    }
}

public enum HTTPClientError: Error, LocalizedError {
    case invalidResponse
    case unexpectedStatus(Int, body: String)

    public var errorDescription: String? {
        switch self {
        case .invalidResponse: return "invalid HTTP response"
        case .unexpectedStatus(let code, let body):
            return "unexpected HTTP status \(code): \(body)"
        }
    }
}

public extension HTTPClient {
    /// Convenience: issue a one-shot request and collect the entire response
    /// body into a single `Data` buffer. Intended for OAuth token endpoints
    /// and other non-streaming calls.
    func request(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        cancellation: CancellationHandle? = nil,
        timeoutSeconds: TimeInterval? = nil
    ) async throws -> (HTTPURLResponse, Data) {
        try Task.checkCancellation()
        let (response, stream): (HTTPURLResponse, AsyncThrowingStream<Data, Error>)
        if let timeoutSeconds {
            (response, stream) = try await self.stream(
                url: url,
                method: method,
                headers: headers,
                body: body,
                cancellation: cancellation,
                timeoutSeconds: timeoutSeconds
            )
        } else {
            (response, stream) = try await self.stream(
                url: url,
                method: method,
                headers: headers,
                body: body,
                cancellation: cancellation
            )
        }
        var buffer = Data()
        for try await chunk in stream {
            try Task.checkCancellation()
            buffer.append(chunk)
        }
        try Task.checkCancellation()
        return (response, buffer)
    }
}
