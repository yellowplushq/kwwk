// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "kwwk",
    platforms: [
        .macOS(.v14),
        // iOS 15 is where Swift Concurrency became part of the OS; nothing in
        // the tree needs a later iOS API. SwiftPM raises every target to this
        // floor, so a `--triple arm64-apple-ios15.0` build only gets an iOS 15
        // binary when it says 15 here too.
        .iOS(.v15),
        .macCatalyst(.v15),
    ],
    products: [
        // Provider sign-in, token refresh and subscription usage with no
        // agent or image stack behind it, for host apps (iOS/Mac clients,
        // backend services) that need the vendor wire knowledge but not the agent
        // runtime. KWWKAI re-exports it, so `import KWWKAI` sees all of it.
        .library(name: "KWWKAuth", targets: ["KWWKAuth"]),
        .library(name: "KWWKAI", targets: ["KWWKAI"]),
        .library(name: "KWWKAgent", targets: ["KWWKAgent"]),
        .library(name: "KWWKCli", targets: ["KWWKCli"]),
        .library(name: "KWWKMCP", targets: ["KWWKMCP"]),
        .library(name: "KWWKRuntime", targets: ["KWWKRuntime"]),
        .executable(name: "kwwk", targets: ["kwwk"]),
        .executable(name: "kwwk-generate-models", targets: ["kwwk-generate-models"]),
        .executable(name: "kwwk-generate-cursor-models", targets: ["kwwk-generate-cursor-models"]),
        .executable(name: "kwwk-generate-devin-models", targets: ["kwwk-generate-devin-models"]),
    ],
    dependencies: [
        // swift-crypto's `Crypto` module is source-compatible with Apple's
        // `CryptoKit` and ships on both Apple and Linux — one import, one
        // set of types, regardless of platform.
        .package(url: "https://github.com/apple/swift-crypto.git", "4.0.0"..<"6.0.0"),
        // SwiftNIO backs the OAuth callback server. Replaces the Apple
        // `Network.framework`-only implementation so the OAuth login flow
        // runs the same code on macOS and Linux.
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
        // NIO HTTP/2 + TLS back the Cursor agent transport, which speaks the
        // Connect-RPC protocol over a full-duplex HTTP/2 stream (the client
        // keeps writing heartbeats / exec results while the server streams).
        .package(url: "https://github.com/apple/swift-nio-http2.git", from: "1.44.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.37.0"),
        .package(url: "https://github.com/troughton/Cstb.git", from: "1.0.6"),
        .package(url: "https://github.com/the-swift-collective/libwebp.git", from: "1.4.1"),
        // Vendored zlib (already in the graph through libpng) for gzip framing
        // on the Devin Connect wire, used on Linux only. A private module map
        // over the system zlib.h clashes with both this module and the Apple
        // SDK's `zlib` module in any package graph that loads either.
        .package(url: "https://github.com/the-swift-collective/zlib.git", from: "1.3.1"),
        // Command-line parsing for `kwwk`, `kwwk mcp` and the catalog generators: options, help and
        // usage errors come from one declaration instead of hand-rolled argv loops.
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
        // `Deque` for the FIFO queues on the streaming and input paths, where
        // `Array.removeFirst()` would shift every element on each pop.
        .package(url: "https://github.com/apple/swift-collections.git", from: "1.1.0"),
    ],
    targets: [
        .target(
            name: "KWWKAuth",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "DequeModule", package: "swift-collections"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "ZLibC", package: "zlib", condition: .when(platforms: [.linux])),
            ],
            path: "Sources/KWWKAuth"
        ),
        .target(
            name: "KWWKAI",
            dependencies: [
                "KWWKAuth",
                // Apple platforms use the SDK's own `zlib` module (swift-nio
                // already loads it); the vendored headers would collide with
                // it inside one module graph. Linux has no SDK module.
                .product(name: "ZLibC", package: "zlib", condition: .when(platforms: [.linux])),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "DequeModule", package: "swift-collections"),
                .product(name: "NIOHTTP2", package: "swift-nio-http2"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "stb_image", package: "Cstb"),
                .product(name: "stb_image_resize", package: "Cstb"),
                .product(name: "stb_image_write", package: "Cstb"),
                .product(name: "WebP", package: "libwebp"),
                .product(name: "libwebp", package: "libwebp"),
            ],
            path: "Sources/KWWKAI",
            resources: [.process("Resources")]
        ),
        .target(
            name: "KWWKAgent",
            dependencies: [
                "KWWKAI",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
            ],
            path: "Sources/KWWKAgent"
        ),
        .target(
            name: "KWWKMCP",
            dependencies: [
                "KWWKAI",
                "KWWKAgent",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
            ],
            path: "Sources/KWWKMCP"
        ),
        .target(
            name: "KWWKRuntime",
            dependencies: [
                "KWWKAI",
                "KWWKAuth",
                "KWWKAgent",
                "KWWKMCP",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
            ],
            path: "Sources/KWWKRuntime"
        ),
        .target(
            name: "KWWKCli",
            dependencies: [
                "KWWKAI",
                "KWWKAgent",
                "KWWKMCP",
                "KWWKRuntime",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "DequeModule", package: "swift-collections"),
            ],
            path: "Sources/KWWKCli"
        ),
        .target(
            name: "KWWKGenerateModelsCore",
            path: "Scripts/GenerateModelsCore"
        ),
        .executableTarget(
            name: "kwwk",
            dependencies: [
                "KWWKCli",
                "KWWKRuntime",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/kwwk"
        ),
        .executableTarget(
            name: "kwwk-generate-models",
            dependencies: [
                "KWWKGenerateModelsCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Scripts/GenerateModels"
        ),
        .executableTarget(
            name: "kwwk-generate-cursor-models",
            dependencies: [
                "KWWKAI",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Scripts/GenerateCursorModels"
        ),
        .executableTarget(
            name: "kwwk-generate-devin-models",
            dependencies: [
                "KWWKAI",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Scripts/GenerateDevinModels"
        ),
        .testTarget(
            name: "KWWKAuthTests",
            dependencies: [
                "KWWKAuth",
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
            ],
            path: "Tests/KWWKAuthTests"
        ),
        .testTarget(
            name: "KWWKAITests",
            dependencies: ["KWWKAI", "KWWKAuth", "KWWKGenerateModelsCore"],
            path: "Tests/KWWKAITests",
            // Read from the source tree by path (see ProviderErrorFixtureTests).
            exclude: ["Fixtures"]
        ),
        .testTarget(
            name: "KWWKAgentTests",
            dependencies: ["KWWKAgent", "KWWKAI"],
            path: "Tests/KWWKAgentTests"
        ),
        .testTarget(
            name: "KWWKMCPTests",
            dependencies: ["KWWKMCP", "KWWKAgent", "KWWKAI", .product(name: "Crypto", package: "swift-crypto")],
            path: "Tests/KWWKMCPTests"
        ),
        .testTarget(
            name: "KWWKRuntimeTests",
            dependencies: [
                "KWWKRuntime",
                "KWWKMCP",
                "KWWKAgent",
                "KWWKAI",
                "KWWKAuth",
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
            ],
            path: "Tests/KWWKRuntimeTests"
        ),
        .testTarget(
            name: "KWWKCliTests",
            dependencies: ["KWWKCli", "KWWKAgent", "KWWKAI", "KWWKRuntime"],
            path: "Tests/KWWKCliTests"
        ),
        .testTarget(
            name: "kwwkTests",
            dependencies: ["kwwk"],
            path: "Tests/kwwkTests"
        ),
    ],
    swiftLanguageModes: [.v6]
)
