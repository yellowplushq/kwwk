import Foundation

public enum AudioNormalizationError: Error, LocalizedError, Sendable, Equatable {
    case emptyData
    case unsupportedFormat
    case sourceTooLarge(byteCount: Int, maximumBytes: Int)

    public var errorDescription: String? {
        switch self {
        case .emptyData:
            return "audio file is empty"
        case .unsupportedFormat:
            return "unsupported audio format"
        case .sourceTooLarge(let byteCount, let maximumBytes):
            return "audio file is too large (\(byteCount) bytes; limit \(maximumBytes))"
        }
    }
}

public enum AudioFileFormat: String, Codable, Sendable, Hashable, CaseIterable {
    case wav
    case mp3
    case ogg
    case flac
    case aac
    case m4a
    case aiff
    case webm

    public var mimeType: String {
        switch self {
        case .wav: return "audio/wav"
        case .mp3: return "audio/mpeg"
        case .ogg: return "audio/ogg"
        case .flac: return "audio/flac"
        case .aac: return "audio/aac"
        case .m4a: return "audio/mp4"
        case .aiff: return "audio/aiff"
        case .webm: return "audio/webm"
        }
    }

    /// Format token expected by OpenAI/OpenRouter `input_audio.format`.
    public var inputAudioFormat: String {
        rawValue
    }

    public init?(data: Data, declaredMimeType: String? = nil, pathExtension: String? = nil) {
        guard !data.isEmpty else { return nil }
        let bytes = [UInt8](data.prefix(64))
        let count = bytes.count
        let normalizedMime = declaredMimeType?
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let normalizedExt = pathExtension?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))

        // RIFF....WAVE
        if count >= 12,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x41, bytes[10] == 0x56, bytes[11] == 0x45 {
            self = .wav
            return
        }

        // fLaC
        if count >= 4,
           bytes[0] == 0x66, bytes[1] == 0x4C, bytes[2] == 0x61, bytes[3] == 0x43 {
            self = .flac
            return
        }

        // OggS
        if count >= 4,
           bytes[0] == 0x4F, bytes[1] == 0x67, bytes[2] == 0x67, bytes[3] == 0x53 {
            self = .ogg
            return
        }

        // FORM....AIFF / FORM....AIFC
        if count >= 12,
           bytes[0] == 0x46, bytes[1] == 0x4F, bytes[2] == 0x52, bytes[3] == 0x4D,
           bytes[8] == 0x41, bytes[9] == 0x49, bytes[10] == 0x46,
           (bytes[11] == 0x46 || bytes[11] == 0x43) {
            self = .aiff
            return
        }

        // ID3 (MP3 with ID3v2 tag)
        if count >= 3,
           bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33 {
            self = .mp3
            return
        }

        // ISO Base Media File Format (`....ftyp`): M4A/M4B audio or audio-declared MP4.
        if count >= 12,
           bytes[4] == 0x66, bytes[5] == 0x74, bytes[6] == 0x79, bytes[7] == 0x70 {
            if Self.hasAudioISOBrand(bytes)
                || normalizedMime?.hasPrefix("audio/") == true
                || normalizedExt == "m4a"
                || normalizedExt == "m4b" {
                self = .m4a
                return
            }
            return nil
        }

        // EBML (WebM/Matroska): accept only when explicitly audio.
        if count >= 4,
           bytes[0] == 0x1A, bytes[1] == 0x45, bytes[2] == 0xDF, bytes[3] == 0xA3 {
            if normalizedMime == "audio/webm" || normalizedExt == "weba" {
                self = .webm
                return
            }
            return nil
        }

        // ADTS AAC frame header (syncword 0xFFF, layer 00, valid sample rate index).
        if count >= 7,
           bytes[0] == 0xFF,
           (bytes[1] & 0xF6) == 0xF0 {
            let sampleRateIndex = (bytes[2] & 0x3C) >> 2
            let frameLength = (Int(bytes[3] & 0x03) << 11)
                | (Int(bytes[4]) << 3)
                | (Int(bytes[5] & 0xE0) >> 5)
            if sampleRateIndex != 15, frameLength >= 7 {
                self = .aac
                return
            }
        }

        // Raw MPEG Layer III frame header (no ID3v2 header).
        if count >= 4,
           bytes[0] == 0xFF,
           (bytes[1] & 0xE0) == 0xE0 {
            let versionBits = (bytes[1] & 0x18) >> 3
            let layerBits = (bytes[1] & 0x06) >> 1
            let bitrateIndex = (bytes[2] & 0xF0) >> 4
            let sampleRateIndex = (bytes[2] & 0x0C) >> 2
            if versionBits != 1, layerBits == 1, bitrateIndex != 0xF, sampleRateIndex != 0x3 {
                self = .mp3
                return
            }
        }

        return nil
    }

    private static func hasAudioISOBrand(_ bytes: [UInt8]) -> Bool {
        func isAudioBrand(_ offset: Int) -> Bool {
            guard offset + 4 <= bytes.count else { return false }
            let brand = String(bytes: bytes[offset..<(offset + 4)], encoding: .ascii)
            return brand == "M4A " || brand == "M4B "
        }
        if isAudioBrand(8) { return true }
        let boxSize = (Int(bytes[0]) << 24)
            | (Int(bytes[1]) << 16)
            | (Int(bytes[2]) << 8)
            | Int(bytes[3])
        let end = min(bytes.count, max(16, boxSize))
        var offset = 16
        while offset + 4 <= end {
            if isAudioBrand(offset) { return true }
            offset += 4
        }
        return false
    }
}

public struct NormalizedAudio: Sendable, Hashable {
    public let content: AudioContent
    public let byteCount: Int
    public let format: AudioFileFormat

    public init(content: AudioContent, byteCount: Int, format: AudioFileFormat) {
        self.content = content
        self.byteCount = byteCount
        self.format = format
    }
}

public enum AudioNormalizer {
    /// 20 MiB raw audio ceiling — matches Gemini inlineData limits while
    /// keeping base64 request payloads bounded.
    public static let defaultMaximumBytes = 20 * 1024 * 1024

    public static func detectMimeType(
        from data: Data,
        declaredMimeType: String? = nil,
        pathExtension: String? = nil
    ) -> String? {
        AudioFileFormat(
            data: data,
            declaredMimeType: declaredMimeType,
            pathExtension: pathExtension
        )?.mimeType
    }

    public static func normalize(
        _ data: Data,
        declaredMimeType: String? = nil,
        pathExtension: String? = nil,
        maximumBytes: Int = defaultMaximumBytes
    ) throws -> NormalizedAudio {
        guard !data.isEmpty else {
            throw AudioNormalizationError.emptyData
        }
        guard data.count <= maximumBytes else {
            throw AudioNormalizationError.sourceTooLarge(
                byteCount: data.count,
                maximumBytes: maximumBytes
            )
        }
        guard let format = AudioFileFormat(
            data: data,
            declaredMimeType: declaredMimeType,
            pathExtension: pathExtension
        ) else {
            throw AudioNormalizationError.unsupportedFormat
        }
        return NormalizedAudio(
            content: AudioContent(
                data: data.base64EncodedString(),
                mimeType: format.mimeType
            ),
            byteCount: data.count,
            format: format
        )
    }

    /// Maps a MIME type to the short format string expected by OpenAI and
    /// OpenRouter `input_audio.format` payloads.
    public static func inputAudioFormat(forMimeType mimeType: String) -> String {
        let base = mimeType
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        switch base {
        case "audio/wav", "audio/x-wav", "audio/wave", "audio/vnd.wave":
            return "wav"
        case "audio/mpeg", "audio/mp3", "audio/mpeg3", "audio/x-mpeg-3":
            return "mp3"
        case "audio/ogg", "audio/opus", "audio/oga":
            return "ogg"
        case "audio/flac", "audio/x-flac":
            return "flac"
        case "audio/aac", "audio/x-aac":
            return "aac"
        case "audio/mp4", "audio/m4a", "audio/x-m4a", "audio/mp4a-latm":
            return "m4a"
        case "audio/aiff", "audio/x-aiff":
            return "aiff"
        case "audio/webm":
            return "webm"
        case "audio/pcm", "audio/l16":
            return "pcm16"
        default:
            if base.hasPrefix("audio/") {
                return String(base.dropFirst("audio/".count))
            }
            return base.isEmpty ? "wav" : base
        }
    }
}
