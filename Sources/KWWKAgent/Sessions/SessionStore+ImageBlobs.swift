import Crypto
import Foundation
import KWWKAI
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

extension SessionStore {

    /// Base64 `ImageContent.data` payloads strictly larger than this threshold
    /// are externalized into content-addressed files under `<dir>/.blobs/<sha256>`
    /// so session JSONL files stay bounded across long sessions and compactions.
    static let externalBlobThresholdBytes = 16 * 1024

    /// Prefix marking an externalized image blob reference inside
    /// `ImageContent.data`. Base64 strings use only `[A-Za-z0-9+/=]` and can
    /// never start with this sentinel, keeping legacy inline JSONL 100%
    /// backward-compatible without changing the wire schema or store version.
    static let blobReferencePrefix = "kwwk-blob:sha256:"

    /// Sibling directory name storing content-addressed image blobs. Hidden
    /// (leading dot) so `SessionStore.list()` skips it automatically.
    static let blobsDirectoryName = ".blobs"

    /// Placeholder text substituted when an externalized blob file is missing
    /// or fails SHA-256 integrity verification on load, preventing invalid
    /// base64 strings from reaching LLM providers.
    static let unavailableImageBlobPlaceholder = "[image blob unavailable]"

    static func blobsDirectory(forSessionFile url: URL) -> URL {
        url.deletingLastPathComponent()
            .appendingPathComponent(blobsDirectoryName, isDirectory: true)
    }

    /// Parse a validated 64-character lowercase hex SHA-256 digest from a blob
    /// reference string, or return `nil` if `value` is not a valid reference.
    static func parseBlobDigest(from value: String) -> String? {
        guard value.hasPrefix(blobReferencePrefix) else { return nil }
        let hex = String(value.dropFirst(blobReferencePrefix.count))
        guard hex.count == 64,
              hex.unicodeScalars.allSatisfy({
                  ("0"..."9").contains($0) || ("a"..."f").contains($0)
              }) else {
            return nil
        }
        return hex
    }

    static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Externalize on write

    func externalizeImages(in message: Message) throws -> Message {
        let blobsDir = directory.appendingPathComponent(Self.blobsDirectoryName, isDirectory: true)
        return try Self.externalizeImages(in: message, blobsDirectory: blobsDir)
    }

    static func externalizeImages(in message: Message, blobsDirectory: URL) throws -> Message {
        switch message {
        case .system:
            return message

        case .user(var user):
            var changed = false
            for idx in user.content.indices {
                if case .image(var img) = user.content[idx],
                   let ref = try externalizeImageDataIfLarge(img.data, blobsDirectory: blobsDirectory) {
                    img.data = ref
                    user.content[idx] = .image(img)
                    changed = true
                }
            }
            return changed ? .user(user) : message

        case .assistant(var assistant):
            var changed = false
            for idx in assistant.content.indices {
                if case .image(var img) = assistant.content[idx],
                   let ref = try externalizeImageDataIfLarge(img.data, blobsDirectory: blobsDirectory) {
                    img.data = ref
                    assistant.content[idx] = .image(img)
                    changed = true
                }
            }
            return changed ? .assistant(assistant) : message

        case .toolResult(var result):
            var changed = false
            for idx in result.content.indices {
                if case .image(var img) = result.content[idx],
                   let ref = try externalizeImageDataIfLarge(img.data, blobsDirectory: blobsDirectory) {
                    img.data = ref
                    result.content[idx] = .image(img)
                    changed = true
                }
            }
            return changed ? .toolResult(result) : message
        }
    }

    private static func externalizeImageDataIfLarge(
        _ dataString: String,
        blobsDirectory: URL
    ) throws -> String? {
        guard dataString.utf8.count > externalBlobThresholdBytes,
              !dataString.hasPrefix(blobReferencePrefix) else {
            return nil
        }
        let payload = Data(dataString.utf8)
        let digest = sha256Hex(of: payload)
        let targetURL = blobsDirectory.appendingPathComponent(digest)
        let fm = FileManager.default
        if !fm.fileExists(atPath: targetURL.path) {
            try fm.createDirectory(
                at: blobsDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let tmpURL = blobsDirectory.appendingPathComponent(
                ".\(digest).\(UUID().uuidString).tmp"
            )
            guard fm.createFile(
                atPath: tmpURL.path,
                contents: payload,
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw SessionStoreError.writeFailed(path: targetURL.path)
            }
            guard rename(tmpURL.path, targetURL.path) == 0 else {
                try? fm.removeItem(at: tmpURL)
                throw SessionStoreError.writeFailed(path: targetURL.path)
            }
        }
        return blobReferencePrefix + digest
    }

    // MARK: - Hydrate on read

    static func hydrateImages(in loaded: LoadedSession, blobsDirectory: URL) -> LoadedSession {
        var cache: [String: String?] = [:]
        let sameDisplay = (loaded.displayMessages == loaded.messages)
        let hydratedMessages = loaded.messages.map {
            hydrateImages(in: $0, blobsDirectory: blobsDirectory, cache: &cache)
        }
        let hydratedDisplay = sameDisplay
            ? hydratedMessages
            : loaded.displayMessages.map {
                hydrateImages(in: $0, blobsDirectory: blobsDirectory, cache: &cache)
            }
        var out = loaded
        out.messages = hydratedMessages
        out.displayMessages = hydratedDisplay
        return out
    }

    static func hydrateImages(
        in message: Message,
        blobsDirectory: URL,
        cache: inout [String: String?]
    ) -> Message {
        switch message {
        case .system:
            return message

        case .user(var user):
            var changed = false
            for idx in user.content.indices {
                if case .image(var img) = user.content[idx],
                   img.data.hasPrefix(blobReferencePrefix) {
                    changed = true
                    if let resolved = resolveBlobData(img.data, blobsDirectory: blobsDirectory, cache: &cache) {
                        img.data = resolved
                        user.content[idx] = .image(img)
                    } else {
                        user.content[idx] = .text(TextContent(text: unavailableImageBlobPlaceholder))
                    }
                }
            }
            return changed ? .user(user) : message

        case .assistant(var assistant):
            var changed = false
            for idx in assistant.content.indices {
                if case .image(var img) = assistant.content[idx],
                   img.data.hasPrefix(blobReferencePrefix) {
                    changed = true
                    if let resolved = resolveBlobData(img.data, blobsDirectory: blobsDirectory, cache: &cache) {
                        img.data = resolved
                        assistant.content[idx] = .image(img)
                    } else {
                        assistant.content[idx] = .text(TextContent(text: unavailableImageBlobPlaceholder))
                    }
                }
            }
            return changed ? .assistant(assistant) : message

        case .toolResult(var result):
            var changed = false
            for idx in result.content.indices {
                if case .image(var img) = result.content[idx],
                   img.data.hasPrefix(blobReferencePrefix) {
                    changed = true
                    if let resolved = resolveBlobData(img.data, blobsDirectory: blobsDirectory, cache: &cache) {
                        img.data = resolved
                        result.content[idx] = .image(img)
                    } else {
                        result.content[idx] = .text(TextContent(text: unavailableImageBlobPlaceholder))
                    }
                }
            }
            return changed ? .toolResult(result) : message
        }
    }

    private static func resolveBlobData(
        _ reference: String,
        blobsDirectory: URL,
        cache: inout [String: String?]
    ) -> String? {
        guard let digest = parseBlobDigest(from: reference) else {
            return nil
        }
        if let cached = cache[digest] {
            return cached
        }
        let blobURL = blobsDirectory.appendingPathComponent(digest)
        guard let raw = try? Data(contentsOf: blobURL),
              sha256Hex(of: raw) == digest,
              let decoded = String(data: raw, encoding: .utf8) else {
            cache[digest] = nil
            return nil
        }
        cache[digest] = decoded
        return decoded
    }
}
