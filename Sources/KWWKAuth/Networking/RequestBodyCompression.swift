import Foundation
import NIOConcurrencyHelpers

/// Automatic `Content-Encoding: gzip` compression for large JSON HTTP request
/// bodies, with transparent uncompressed fallback and per-endpoint capability
/// caching.
///
/// Multi-turn LLM API requests re-send large JSON conversation histories on
/// every turn (often tens to hundreds of kilobytes of code and tool output),
/// which typically shrink 75–85% under gzip. Because not every third-party
/// relay or custom gateway decompresses incoming request bodies, endpoints are
/// probed opportunistically: a `415`/`501` (or `400` on an unconfirmed
/// endpoint) retries once uncompressed and caches endpoints that reject gzip
/// so subsequent turns pay zero extra round-trips.
public enum RequestBodyCompression {
    /// Payloads smaller than this threshold are sent uncompressed.
    public static let defaultMinimumBytes = 4_096

    /// Environment variable escape hatch (`0`, `false`, `off`, `no` disables
    /// request-body gzip compression globally).
    public static let envFlag = "KWWK_GZIP_REQUEST_BODIES"

    public enum EndpointSupport: Sendable, Equatable {
        case unknown
        case supported
        case unsupported
    }

    public struct PreparedRequest: Sendable, Equatable {
        public let headers: [String: String]
        public let body: Data?
        public let compressed: Bool
        public let endpointKey: String
    }

    /// Thread-safe, bounded per-endpoint support cache (`origin + path`).
    public final class SupportCache: Sendable {
        private static let maxEntries = 512
        private let box = NIOLockedValueBox<[String: EndpointSupport]>([:])

        public init() {}

        public func state(for key: String) -> EndpointSupport {
            box.withLockedValue { $0[key] ?? .unknown }
        }

        public func record(_ state: EndpointSupport, for key: String) {
            box.withLockedValue { map in
                if map.count >= Self.maxEntries, map[key] == nil {
                    map.removeAll(keepingCapacity: true)
                }
                map[key] = state
            }
        }
    }

    public static func isEnabledByEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let raw = environment[envFlag]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty
        else { return true }
        return !["0", "false", "off", "no"].contains(raw)
    }

    /// Normalized `(scheme, host, port, path)` key without query parameters.
    public static func endpointKey(for url: URL) -> String {
        let scheme = (url.scheme ?? "").lowercased()
        let host = (url.host ?? "").lowercased()
        let port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : 0)
        let path = url.path.isEmpty ? "/" : url.path
        return "\(scheme)://\(host):\(port)\(path)"
    }

    /// Compress `body` with gzip when the request is an eligible, unsigned,
    /// uncompressed JSON mutation of at least `minimumBytes` and the endpoint
    /// is not known to reject gzip.
    public static func prepare(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        minimumBytes: Int = defaultMinimumBytes,
        cache: SupportCache? = nil
    ) -> PreparedRequest {
        let key = endpointKey(for: url)
        let passThrough = PreparedRequest(headers: headers, body: body, compressed: false, endpointKey: key)

        let upperMethod = method.uppercased()
        guard upperMethod == "POST" || upperMethod == "PUT" || upperMethod == "PATCH" else {
            return passThrough
        }
        guard let body, body.count >= minimumBytes else {
            return passThrough
        }
        if cache?.state(for: key) == .unsupported {
            return passThrough
        }
        guard isEligibleHeaders(headers) else {
            return passThrough
        }
        guard let compressed = try? Gzip.compress(body), compressed.count < body.count else {
            return passThrough
        }

        var updatedHeaders: [String: String] = [:]
        updatedHeaders.reserveCapacity(headers.count + 1)
        for (name, value) in headers where name.lowercased() != "content-length" {
            updatedHeaders[name] = value
        }
        updatedHeaders["Content-Encoding"] = "gzip"
        return PreparedRequest(headers: updatedHeaders, body: compressed, compressed: true, endpointKey: key)
    }

    /// Whether a compressed request's HTTP response status warrants a single
    /// uncompressed retry.
    /// - `415` (Unsupported Media Type) and `501` (Not Implemented) always
    ///   retry because gateways use them explicitly to reject `Content-Encoding`.
    /// - `400` and `422` retry only while the endpoint has not yet been proven
    ///   to accept gzip (some proxies/frameworks — e.g. FastAPI/Pydantic — fail
    ///   JSON decoding with `400` or `422` when given raw gzip bytes). Once an
    ///   endpoint returns `2xx` to a gzipped request, later semantic `400`/`422`s
    ///   (e.g. context limits) skip retry.
    public static func shouldRetryUncompressed(
        statusCode: Int,
        cachedSupport: EndpointSupport
    ) -> Bool {
        if statusCode == 415 || statusCode == 501 { return true }
        if (statusCode == 400 || statusCode == 422) && cachedSupport != .supported { return true }
        return false
    }

    /// Whether the retry outcome proves the endpoint does not accept gzip.
    /// If both compressed and uncompressed attempts returned the same `400`/
    /// `422` status, the error is semantic rather than encoding-related and the
    /// endpoint is not blacklisted.
    public static func retryProvesUnsupported(
        compressedStatusCode: Int,
        uncompressedStatusCode: Int
    ) -> Bool {
        if compressedStatusCode == 415 || compressedStatusCode == 501 {
            return uncompressedStatusCode != compressedStatusCode
        }
        if compressedStatusCode == 400 || compressedStatusCode == 422 {
            return uncompressedStatusCode != compressedStatusCode
        }
        return false
    }

    private static func isEligibleHeaders(_ headers: [String: String]) -> Bool {
        var hasJSONContentType = false
        for (name, value) in headers {
            let lower = name.lowercased()
            if lower == "content-encoding" {
                return false
            }
            // Byte-range uploads (such as GCS resumable PUTs) and integrity-
            // hashed bodies bind the exact wire byte length/digest; gzipping
            // changes the wire payload and causes HTTP 400 mismatches.
            if lower == "content-range" || lower == "content-md5" {
                return false
            }
            // Body-signed protocols invalidate their signature if the body
            // bytes change after signing:
            // - AWS SigV4 (e.g. Bedrock) signs the request body SHA-256.
            // - Google SigV4 (GCS XML API) signs `x-goog-content-sha256`.
            // - Qoder COSY signs an MD5 over the wire body.
            if lower == "x-amz-date"
                || lower == "x-amz-content-sha256"
                || lower == "x-goog-date"
                || lower == "x-goog-content-sha256"
                || lower == "cosy-key"
            {
                return false
            }
            if lower == "authorization" {
                let trimmed = value.trimmingCharacters(in: .whitespaces)
                if trimmed.uppercased().hasPrefix("AWS4-HMAC-SHA256")
                    || trimmed.uppercased().hasPrefix("GOOG4-HMAC-SHA256")
                    || trimmed.hasPrefix("Bearer COSY.") {
                    return false
                }
            }
            if lower == "content-type" {
                let mediaType = value.split(separator: ";", maxSplits: 1).first?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() ?? ""
                if mediaType == "application/json" || mediaType.hasSuffix("+json") {
                    hasJSONContentType = true
                }
            }
        }
        return hasJSONContentType
    }
}
