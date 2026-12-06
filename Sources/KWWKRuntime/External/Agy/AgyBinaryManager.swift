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
    public static let pinnedVersion = "1.5.25"
    public static let pinnedReleaseTag = "1.5.25-4542227695927296"
    public static let stampFilename = "agy.stamp.json"

    /// Injectable archive download seam (`(url, destinationFile) -> Void`) for tests.
    public typealias ArchiveDownloader = @Sendable (_ url: URL, _ destinationFile: URL) async throws -> Void

    /// Pinned official release catalog for `agy v1.5.25` (`1.5.25-4542227695927296`).
    public static let pinnedArtifacts: [AgyPlatform: AgyReleaseArtifact] = [
        .darwinArm64: AgyReleaseArtifact(
            version: pinnedVersion,
            releaseTag: pinnedReleaseTag,
            platform: .darwinArm64,
            url: URL(string: "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.25-4542227695927296/darwin-arm/cli_mac_arm64.tar.gz")!,
            sha256: "e9ed99d5c5fda4dd3e426382e1b4d89965f52bfedea5883f9539225cb3f408c7",
            sha512: "e007426b67a3fbff14bd954c1061cb839b3229562731a5a4968448bddcf4a68c0d6d55e5ed6de0bbf049673e31a4fd3b50522848b6e0c142996ed79352c2e40a"
        ),
        .darwinX64: AgyReleaseArtifact(
            version: pinnedVersion,
            releaseTag: pinnedReleaseTag,
            platform: .darwinX64,
            url: URL(string: "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.25-4542227695927296/darwin-x64/cli_mac_x64.tar.gz")!,
            sha256: "bd2b65c41a0d5790f162de3b47b5769612d2919a264ef0115aa7eada95fe4782",
            sha512: "243220c0275aa4349300cbbe9e59da3ed0eb60c753d0acaada777aa5bfe5862a03cc883df19e2cd126ed3e537d10faf1d38681ec61cb0e4edf278fb6300ccac5"
        ),
        .linuxX64: AgyReleaseArtifact(
            version: pinnedVersion,
            releaseTag: pinnedReleaseTag,
            platform: .linuxX64,
            url: URL(string: "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.25-4542227695927296/linux-x64/cli_linux_x64.tar.gz")!,
            sha256: "1b46028b579c9e14ddff352caa5d921a4e9c6bd81cdfa936ab4c48ec5c217210",
            sha512: "b14aeb6be86ba4111ed327e18c6b7b624bb17d34dbf9d72b9e3abb77af7caf1108a45fe6f480764f1e95adeb684bc4112642bc0ce4d5a7637a6eef74edf85e0a"
        ),
        .linuxArm64: AgyReleaseArtifact(
            version: pinnedVersion,
            releaseTag: pinnedReleaseTag,
            platform: .linuxArm64,
            url: URL(string: "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.25-4542227695927296/linux-arm/cli_linux_arm64.tar.gz")!,
            sha256: "b0b2245872d8d1663d62567ecb8c58138c92597aca8ebaabcdfa30b03bfb9115",
            sha512: "dc0b974affde9623b159eec34d72fd48f0d220538a7fa60c68ff78615e65b732a3e02069f0c46c3c7d25493a19f9a6da6fe60dd71d35dc3eb1dc5718b747d446"
        ),
        .linuxX64Musl: AgyReleaseArtifact(
            version: pinnedVersion,
            releaseTag: pinnedReleaseTag,
            platform: .linuxX64Musl,
            url: URL(string: "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.25-4542227695927296/linux-x64-musl/cli_linux_x64_musl.tar.gz")!,
            sha256: "e8f5894f3bc78d8139da53113110761cd3426aa85362f4e68d8c1b9991df9a9f",
            sha512: "2b61481376d21aae1bd1f940b23b10a84aa7c123e7fd6c07983b9de1899969eabdc1a19a480d4aa94a30eed02ab7f4a6eefae5922c67f486aea93fb8b5f8820a"
        ),
        .linuxArm64Musl: AgyReleaseArtifact(
            version: pinnedVersion,
            releaseTag: pinnedReleaseTag,
            platform: .linuxArm64Musl,
            url: URL(string: "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.25-4542227695927296/linux-arm-musl/cli_linux_arm64_musl.tar.gz")!,
            sha256: "85683f699b605ee5a1866b9e762e1f58bbe692e2cf46db9fcb5a0d7ae3397917",
            sha512: "cb8e95157889f8b38b32eaa75b530473e602cdc800b7026ca30aae31fe3acd0ccfe7ad4f77f682350455f9507756811fe83d6835e7198eb89109cef1bf250195"
        ),
    ]

    /// Default managed binary installation directory (`~/.kwwk/bin`).
    public static func defaultInstallDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        let home = environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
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
        let home = environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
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
            process.standardOutput = Pipe()
            process.standardError = errPipe
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus == 0 {
                let candidateURL = extractDir.appendingPathComponent(entry)
                if FileManager.default.fileExists(atPath: candidateURL.path) {
                    return candidateURL
                }
            } else {
                let data = errPipe.fileHandleForReading.readDataToEndOfFile()
                lastStderr = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        throw AgyBinaryInstallError.extractionFailed(
            lastStderr.isEmpty ? "Archive did not contain expected binary '\(preferredEntry)'" : lastStderr
        )
    }
    #endif
}
