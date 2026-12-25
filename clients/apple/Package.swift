// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MumboApple",
    defaultLocalization: "en",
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
        .library(
            name: "MumboLiveKit",
            targets: ["MumboLiveKit"]
        ),
        .executable(
            name: "MumboApp",
            targets: ["MumboApp"]
        ),
        .executable(
            name: "MumboAppleMCP",
            targets: ["MumboAppleMCP"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/livekit/client-sdk-swift.git", from: "2.0.0")
    ],
    targets: [
        .target(
            name: "CMumboAtomics",
            dependencies: [],
            publicHeadersPath: "include"
        ),
        .target(
            name: "MumboCore",
            dependencies: ["CMumboAtomics"]
        ),
        .target(
            name: "MumboUI",
            dependencies: ["MumboCore"],
            resources: [.process("Resources")]
        ),
        .target(
            name: "MumboLiveKit",
            dependencies: [
                "MumboCore",
                .product(name: "LiveKit", package: "client-sdk-swift")
            ]
        ),
        .executableTarget(
            name: "MumboApp",
            dependencies: ["MumboCore", "MumboUI", "MumboLiveKit"]
        ),
        .executableTarget(
            name: "MumboAppleMCP",
            dependencies: ["MumboCore"]
        ),
        .testTarget(
            name: "MumboCoreTests",
            dependencies: ["MumboCore"]
        ),
        .testTarget(
            name: "MumboUITests",
            dependencies: ["MumboUI"]
        ),
        .testTarget(
            name: "MumboLiveKitTests",
            dependencies: ["MumboCore", "MumboLiveKit"]
        )
    ]
)
