// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SprotoKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "SprotoKit", targets: ["SprotoKit"]),
        .executable(name: "sproto-scenarios", targets: ["sproto-scenarios"]),
        .library(name: "SwiftologyEngine", targets: ["SwiftologyEngine"]),
        .executable(name: "swiftology-engine", targets: ["swiftology-engine"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.80.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.30.0"),
    ],
    targets: [
        .target(name: "CMD4", cSettings: [.unsafeFlags(["-O3"])]),
        .target(name: "SprotoKit", dependencies: [
            "CMD4",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOSSL", package: "swift-nio-ssl"),
        ]),
        .executableTarget(name: "sproto-scenarios", dependencies: ["SprotoKit", "SwiftologyEngine"]),
        .target(name: "SwiftologyEngine", dependencies: ["SprotoKit"]),
        .executableTarget(name: "swiftology-engine", dependencies: ["SwiftologyEngine", "SprotoKit"]),
        .testTarget(name: "SprotoKitTests", dependencies: [
            "SprotoKit", "sproto-scenarios",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOSSL", package: "swift-nio-ssl"),
        ], swiftSettings: [
            // The CommandLineTools toolchain ships the Swift Testing macro plugin but `swift test` does not load it.
            .unsafeFlags(["-plugin-path", "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"]),
        ]),
        .testTarget(name: "SwiftologyEngineTests", dependencies: ["SwiftologyEngine", "SprotoKit"], swiftSettings: [
            .unsafeFlags(["-plugin-path", "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"]),
        ]),
    ]
)
