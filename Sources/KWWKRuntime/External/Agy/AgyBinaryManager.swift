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

/// Target OS/architecture/libc tuple for official unmodified `agy` releases.
public enum AgyPlatform: String, Codable, Sendable, Hashable, CaseIterable {
    case darwinArm64 = "darwin-arm64"
    case darwinX64 = "darwin-x64"
    case linuxX64 = "linux-x64"
    case linuxArm64 = "linux-arm64"
    case linuxX64Musl = "linux-x64-musl"
    case linuxArm64Musl = "linux-arm64-musl"

    /// Detect the current host platform, or `nil` on unsupported OS/arch pairs (e.g. iOS).
    public static var current: AgyPlatform? {
        #if os(macOS)
            #if arch(arm64)
            return .darwinArm64
            #elseif arch(x86_64)
            return .darwinX64
            #else
            return nil
            #endif
        #elseif os(Linux)
            let isMusl = Self.detectLinuxMusl()
            #if arch(arm64)
            return isMusl ? .linuxArm64Musl : .linuxArm64
            #elseif arch(x86_64)
            return isMusl ? .linuxX64Musl : .linuxX64
            #else
            return nil
            #endif
        #else
            return nil
        #endif
    }

    #if os(Linux)
    private static func detectLinuxMusl() -> Bool {
        #if canImport(Musl)
        return true
        #else
        let fm = FileManager.default
        return fm.fileExists(atPath: "/lib/libc.musl-x86_64.so.1")
            || fm.fileExists(atPath: "/lib/libc.musl-aarch64.so.1")
        #endif
    }
    #endif
}

/// Pinned official `agy` release archive metadata with hardcoded cryptographic digests.
public struct AgyReleaseArtifact: Codable, Sendable, Hashable {
    public var version: String
    public var releaseTag: String
    public var platform: AgyPlatform
    public var url: URL
    public var sha256: String
    public var sha512: String?
    public var archiveBinaryEntry: String

    public init(
        version: String,
        releaseTag: String,
        platform: AgyPlatform,
        url: URL,
        sha256: String,
        sha512: String? = nil,
        archiveBinaryEntry: String = "antigravity"
    ) {
        self.version = version
        self.releaseTag = releaseTag
        self.platform = platform
        self.url = url
        self.sha256 = sha256
        self.sha512 = sha512
        self.archiveBinaryEntry = archiveBinaryEntry
    }
}

/// Metadata written to `<installDir>/agy.stamp.json` after a verified installation.
public struct AgyInstallStamp: Codable, Sendable, Hashable {
    public var version: String
    public var releaseTag: String
    public var platform: String
    public var sha256: String
    public var sha512: String?
    public var installedAt: Int64
    public var binaryPath: String

    public init(
        version: String,
        releaseTag: String,
        platform: String,
        sha256: String,
        sha512: String? = nil,
        installedAt: Int64 = Timestamp.now(),
        binaryPath: String
    ) {
        self.version = version
        self.releaseTag = releaseTag
        self.platform = platform
        self.sha256 = sha256
        self.sha512 = sha512
        self.installedAt = installedAt
        self.binaryPath = binaryPath
    }
}

/// Errors thrown by `AgyBinaryManager` during verified download & installation.
public enum AgyBinaryInstallError: Error, LocalizedError, Sendable, Equatable {
    case unsupportedPlatform(String)
    case downloadFailed(String)
    case checksumMismatch(algorithm: String, expected: String, actual: String)
    case extractionFailed(String)
    case installFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedPlatform(let detail):
            return "Automatic agy installation is unsupported on this platform: \(detail)"
        case .downloadFailed(let detail):
            return "Failed to download official agy archive: \(detail)"
        case .checksumMismatch(let algorithm, let expected, let actual):
            return "Official agy archive \(algorithm) mismatch (expected \(expected.prefix(16))…, got \(actual.prefix(16))…); installation aborted"
        case .extractionFailed(let detail):
            return "Failed to extract agy binary from verified archive: \(detail)"
        case .installFailed(let detail):
            return "Failed to install agy binary: \(detail)"
        }
    }
}

/// Resolves an existing unmodified official `agy` binary or installs a pinned,
/// SHA-256 + SHA-512 verified official `agy` release into `~/.kwwk/bin/agy`.
///
/// The proprietary `agy` binary is NEVER bundled in git; `kwwk` downloads the
/// official release archive on demand and verifies hardcoded digests before
/// extracting a single byte.
public enum AgyBinaryManager {
    /// Pinned official `agy` version installed on demand.
    public static let pinnedVersion = "1.6.1"
    public static let pinnedReleaseTag = "1.6.1-5833254750781440"
    public static let stampFilename = "agy.stamp.json"

    /// Injectable archive download seam (`(url, destinationFile) -> Void`) for tests.
    public typealias ArchiveDownloader = @Sendable (_ url: URL, _ destinationFile: URL) async throws -> Void

    /// Pinned official release catalog for `agy v1.6.1` (`1.6.1-5833254750781440`).
    public static let pinnedArtifacts: [AgyPlatform: AgyReleaseArtifact] = [
        .darwinArm64: AgyReleaseArtifact(
            version: pinnedVersion,
            releaseTag: pinnedReleaseTag,
            platform: .darwinArm64,
            url: URL(string: "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.6.1-5833254750781440/darwin-arm/cli_mac_arm64.tar.gz")!,
            sha256: "9308bbf606a651a87bce3aa554c29aad4f4e3f7cec3af0c1b1099a7446dfccaf",
            sha512: "d520f3b82986213f36b05220ce6fd4b249b4d41a5ac6b18de3db81631d79bbb6cf996550ebe74e7c46c638e11e9e01a3af05a9d95c375df4be956aac4c961e78"
        ),
        .darwinX64: AgyReleaseArtifact(
            version: pinnedVersion,
            releaseTag: pinnedReleaseTag,
            platform: .darwinX64,
            url: URL(string: "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.6.1-5833254750781440/darwin-x64/cli_mac_x64.tar.gz")!,
            sha256: "09c458affd73bce52fb1336bd94795401dfafa2c8dbadb176ce48df89072b5a2",
            sha512: "9c1679e9c8bee175a1bfea011b31df1621e3078a9f60e5d4b83a065f64af80f08617b9d40d98d50574a8d09345b6c1cb2ccf62a5f292ca009386ca8d7cb7215e"
        ),
        .linuxX64: AgyReleaseArtifact(
            version: pinnedVersion,
            releaseTag: pinnedReleaseTag,
            platform: .linuxX64,
            url: URL(string: "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.6.1-5833254750781440/linux-x64/cli_linux_x64.tar.gz")!,
            sha256: "773d7e6bdcd48d5d522e09ffa100b56d3247a95d570f41ad72fe4ce4dd2f963b",
            sha512: "30b9f46b8d3574f6b264ea4599d98ef026e32b46e0bcb1605221d8e2796968adf7ab5e5fafefde73719bca5fc3cc481fdc2716061d0463c76961533e3ebcf2c0"
        ),
        .linuxArm64: AgyReleaseArtifact(
            version: pinnedVersion,
            releaseTag: pinnedReleaseTag,
            platform: .linuxArm64,
            url: URL(string: "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.6.1-5833254750781440/linux-arm/cli_linux_arm64.tar.gz")!,
            sha256: "ca5075ade756035c111c4e7a94387e28aa51d07e2eba7f3cdebd44a01ae895aa",
            sha512: "285b61051acd1d6ff45caf837e7ec8c967fd19ebaae3f9f497f1e1518d90c7eed0cff59a5d210d59f52488655868e405f4fef4cd3d9c9908cd7288edf75cd474"
        ),
        .linuxX64Musl: AgyReleaseArtifact(
            version: pinnedVersion,
            releaseTag: pinnedReleaseTag,
            platform: .linuxX64Musl,
            url: URL(string: "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.6.1-5833254750781440/linux-x64-musl/cli_linux_x64_musl.tar.gz")!,
            sha256: "0e5b22d92b4b1198aa5d04c480c29af2e63c5b40a5db51ce23a854e5e6cf89d8",
            sha512: "3083fa3981831e7d5e232e789fbf10fe8fe890448f223b8a2910991846904cc463760535d1f854649ea95e12996116b435c086dc9cff0b0af5241516ed03cd3a"
        ),
        .linuxArm64Musl: AgyReleaseArtifact(
            version: pinnedVersion,
            releaseTag: pinnedReleaseTag,
            platform: .linuxArm64Musl,
            url: URL(string: "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.6.1-5833254750781440/linux-arm-musl/cli_linux_arm64_musl.tar.gz")!,
            sha256: "b63aae5aca5037cb5f40513b24f4d9aa53e3eaaf3bdbf33a9abf6f9581f45b6a",
            sha512: "cb52ad3c4b7a4886b4b31c06b884843680d044aa182d27f45dc93a83e318f89adba92eb95f97747e4ec5e5b1f346fd96dd196a062ad6e297e5fc0ac9b6775134"
        ),
    ]

    /// Default managed binary installation directory (`~/.kwwk/bin`).
    public static func defaultInstallDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        let home = environment["HOME"] ?? AgyAuthPaths.currentUserHomePath()
        return URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent(".kwwk", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
    }

    /// Resolve the `agy` executable path in strict precedence order:
    /// 1. Explicit `explicit` binary (if non-default path or custom executable name)
    /// 2. `KWWK_AGY_BINARY` environment variable
    /// 3. `PATH` (`StdioProcessSupervisor.findExecutable("agy")`)
    /// 4. `~/.antigravity-cli/bin/agy`
    /// 5. `~/.local/bin/agy`
    /// 6. `<installDir>/agy` (default `~/.kwwk/bin/agy`)
    public static func resolveBinary(
        explicit: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        installDir: URL? = nil
    ) -> String? {
        #if os(macOS) || os(Linux)
        let home = environment["HOME"] ?? AgyAuthPaths.currentUserHomePath()
        let searchPath = environment["PATH"]

        func expandTilde(_ raw: String) -> String {
            if raw == "~" { return home }
            if raw.hasPrefix("~/") { return home + String(raw.dropFirst(1)) }
            return raw
        }

        if let explicit = explicit?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty,
           explicit != "agy" {
            let expanded = expandTilde(explicit)
            return StdioProcessSupervisor.findExecutable(expanded, path: searchPath)
        }

        if let envBin = environment["KWWK_AGY_BINARY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envBin.isEmpty {
            let expanded = expandTilde(envBin)
            if let found = StdioProcessSupervisor.findExecutable(expanded, path: searchPath) {
                return found
            }
        }

        if let onPath = StdioProcessSupervisor.findExecutable("agy", path: searchPath) {
            return onPath
        }

        let homeURL = URL(fileURLWithPath: home, isDirectory: true)
        let managedDir = installDir ?? defaultInstallDirectory(environment: environment)
        let fallbacks = [
            homeURL.appendingPathComponent(".antigravity-cli/bin/agy").path,
            homeURL.appendingPathComponent(".local/bin/agy").path,
            managedDir.appendingPathComponent("agy").path,
        ]
        for candidate in fallbacks {
            if let found = StdioProcessSupervisor.findExecutable(candidate, path: searchPath) {
                return found
            }
        }
        return nil
        #else
        return nil
        #endif
    }

    /// Resolve an existing `agy` binary or download & install the pinned release
    /// into `installDir` (default `~/.kwwk/bin`) after verifying its SHA-256 digest.
    public static func ensureInstalled(
        explicit: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        installDir: URL? = nil,
        downloader: ArchiveDownloader? = nil,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        if let existing = resolveBinary(explicit: explicit, environment: environment, installDir: installDir) {
            return existing
        }
        guard let platform = AgyPlatform.current,
              let artifact = pinnedArtifacts[platform] else {
            throw AgyBinaryInstallError.unsupportedPlatform("No pinned agy artifact for current host platform")
        }
        let targetDir = installDir ?? defaultInstallDirectory(environment: environment)
        let installedURL = try await install(
            artifact: artifact,
            installDir: targetDir,
            downloader: downloader,
            onProgress: onProgress
        )
        return installedURL.path
    }

    /// Download `artifact`, verify SHA-256 (and SHA-512 when specified) BEFORE
    /// extracting, atomically install `<installDir>/agy`, and write `agy.stamp.json`.
    @discardableResult
    public static func install(
        artifact: AgyReleaseArtifact,
        installDir: URL = defaultInstallDirectory(),
        downloader: ArchiveDownloader? = nil,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> URL {
        #if os(macOS) || os(Linux)
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory
            .appendingPathComponent("kwwk-agy-install-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(
            at: stagingDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? fm.removeItem(at: stagingDir) }

        let archiveFile = stagingDir.appendingPathComponent("agy.tar.gz")
        onProgress?("Downloading official agy v\(artifact.version) (\(artifact.platform.rawValue))…")
        if let downloader {
            do {
                try await downloader(artifact.url, archiveFile)
            } catch let err as AgyBinaryInstallError {
                throw err
            } catch {
                throw AgyBinaryInstallError.downloadFailed(error.localizedDescription)
            }
        } else {
            try await downloadArchive(from: artifact.url, to: archiveFile)
        }

        // Verify cryptographic digests BEFORE touching tar or extracting anything.
        onProgress?("Verifying SHA-256 digest…")
        let (actualSHA256, actualSHA512) = try computeDigests(of: archiveFile)
        let expectedSHA256 = artifact.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !expectedSHA256.isEmpty, actualSHA256 == expectedSHA256 else {
            throw AgyBinaryInstallError.checksumMismatch(
                algorithm: "SHA-256",
                expected: expectedSHA256,
                actual: actualSHA256
            )
        }
        if let expected512 = artifact.sha512?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !expected512.isEmpty {
            guard actualSHA512 == expected512 else {
                throw AgyBinaryInstallError.checksumMismatch(
                    algorithm: "SHA-512",
                    expected: expected512,
                    actual: actualSHA512
                )
            }
        }

        // Extract verified archive inside stagingDir.
        onProgress?("Extracting agy binary…")
        let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        let extractedBinary = try extractBinary(
            from: archiveFile,
            to: extractDir,
            preferredEntry: artifact.archiveBinaryEntry
        )

        // Atomically install into `<installDir>/agy`.
        try fm.createDirectory(at: installDir, withIntermediateDirectories: true)
        let destBinary = installDir.appendingPathComponent("agy")
        let tempDest = installDir.appendingPathComponent(".agy.\(UUID().uuidString.lowercased()).tmp")
        defer { try? fm.removeItem(at: tempDest) }

        do {
            try fm.copyItem(at: extractedBinary, to: tempDest)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempDest.path)
            guard rename(tempDest.path, destBinary.path) == 0 else {
                throw AgyBinaryInstallError.installFailed(
                    "rename failed: \(String(cString: strerror(errno)))"
                )
            }
        } catch let err as AgyBinaryInstallError {
            throw err
        } catch {
            throw AgyBinaryInstallError.installFailed(error.localizedDescription)
        }

        #if os(macOS)
        // Best-effort quarantine clear on macOS so Gatekeeper does not prompt.
        let xattr = Process()
        xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattr.arguments = ["-d", "com.apple.quarantine", destBinary.path]
        xattr.standardOutput = Pipe()
        xattr.standardError = Pipe()
        try? xattr.run()
        xattr.waitUntilExit()
        #endif

        // Write stamp file atomically.
        let stamp = AgyInstallStamp(
            version: artifact.version,
            releaseTag: artifact.releaseTag,
            platform: artifact.platform.rawValue,
            sha256: actualSHA256,
            sha512: actualSHA512,
            binaryPath: destBinary.path
        )
        let stampURL = installDir.appendingPathComponent(stampFilename)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let stampData = try encoder.encode(stamp)
        try stampData.write(to: stampURL, options: .atomic)
        onProgress?("Installed agy v\(artifact.version) to \(destBinary.path)")
        return destBinary
        #else
        throw AgyBinaryInstallError.unsupportedPlatform("Subprocess extraction unavailable on this platform")
        #endif
    }

    /// Read the installation stamp from `<installDir>/agy.stamp.json`, if present.
    public static func readStamp(
        installDir: URL = defaultInstallDirectory()
    ) -> AgyInstallStamp? {
        let stampURL = installDir.appendingPathComponent(stampFilename)
        guard let data = try? Data(contentsOf: stampURL) else { return nil }
        return try? JSONDecoder().decode(AgyInstallStamp.self, from: data)
    }

    /// Compute streaming SHA-256 and SHA-512 hex digests for `fileURL`.
    public static func computeDigests(of fileURL: URL) throws -> (sha256: String, sha512: String) {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher256 = SHA256()
        var hasher512 = SHA512()
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher256.update(data: chunk)
            hasher512.update(data: chunk)
        }
        let hex256 = hasher256.finalize().map { String(format: "%02x", $0) }.joined()
        let hex512 = hasher512.finalize().map { String(format: "%02x", $0) }.joined()
        return (hex256, hex512)
    }

    // MARK: - Private helpers

    #if os(macOS) || os(Linux)
    private static let downloadClient = URLSessionHTTPClient()

    private static func downloadArchive(from url: URL, to destination: URL) async throws {
        do {
            let (response, stream) = try await downloadClient.stream(
                url: url,
                method: "GET",
                headers: ["Accept": "application/octet-stream"],
                body: nil,
                cancellation: nil,
                timeoutSeconds: 300
            )
            guard (200..<300).contains(response.statusCode) else {
                throw AgyBinaryInstallError.downloadFailed("HTTP \(response.statusCode) from \(url.absoluteString)")
            }
            guard FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw AgyBinaryInstallError.downloadFailed("Could not create staging file at \(destination.path)")
            }
            let handle = try FileHandle(forWritingTo: destination)
            defer { try? handle.close() }
            for try await chunk in stream {
                if !chunk.isEmpty {
                    try handle.write(contentsOf: chunk)
                }
            }
        } catch let err as AgyBinaryInstallError {
            throw err
        } catch {
            throw AgyBinaryInstallError.downloadFailed(error.localizedDescription)
        }
    }

    private static func extractBinary(
        from archive: URL,
        to extractDir: URL,
        preferredEntry: String
    ) throws -> URL {
        guard let tarPath = StdioProcessSupervisor.findExecutable("tar") else {
            throw AgyBinaryInstallError.extractionFailed("'tar' executable not found on PATH")
        }

        let candidates = preferredEntry == "agy" ? ["agy"] : [preferredEntry, "agy"]
        var lastStderr = ""
        for entry in candidates {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tarPath)
            process.arguments = ["-xzf", archive.path, "-C", extractDir.path, entry]
            let errPipe = Pipe()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = errPipe
            try process.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if process.terminationStatus == 0 {
                let candidateURL = extractDir.appendingPathComponent(entry)
                if FileManager.default.fileExists(atPath: candidateURL.path) {
                    return candidateURL
                }
            } else {
                lastStderr = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        throw AgyBinaryInstallError.extractionFailed(
            lastStderr.isEmpty ? "Archive did not contain expected binary '\(preferredEntry)'" : lastStderr
        )
    }
    #endif
}
