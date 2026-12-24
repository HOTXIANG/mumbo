// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MumboApple",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "MumboCore",
            targets: ["MumboCore"]
        ),
        .library(
            name: "MumboUI",
            targets: ["MumboUI"]
        ),
        .executable(
            name: "MumboAppleMCP",
            targets: ["MumboAppleMCP"]
        )
    ],
    dependencies: [
        // LiveKit Swift SDK snaps into MumboCore's VoiceTransport protocol in M2:
        // .package(url: "https://github.com/livekit/client-sdk-swift.git", from: "2.0.0")
    ],
    targets: [
        .target(
            name: "MumboCore",
            dependencies: []
        ),
        .target(
            name: "MumboUI",
            dependencies: ["MumboCore"]
        ),
        .executableTarget(
            name: "MumboAppleMCP",
            dependencies: ["MumboCore"]
        ),
        .testTarget(
            name: "MumboCoreTests",
            dependencies: ["MumboCore"]
        )
    ]
)
