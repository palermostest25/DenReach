// swift-tools-version:6.1
import PackageDescription

let package = Package(
    name: "DenReach",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "DenReachProtocol", targets: ["DenReachProtocol"]),
        .library(name: "DenReachNet", targets: ["DenReachNet"]),
        .library(name: "DenReachHostCore", targets: ["DenReachHostCore"]),
        .executable(name: "denreach-probe", targets: ["denreach-probe"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.86.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.34.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.14.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", "3.12.0"..<"6.0.0"),
    ],
    targets: [
        .target(name: "DenReachProtocol"),
        .target(name: "DenReachNet", dependencies: [
            "DenReachProtocol",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOTLS", package: "swift-nio"),
            .product(name: "NIOSSL", package: "swift-nio-ssl"),
            .product(name: "X509", package: "swift-certificates"),
            .product(name: "Crypto", package: "swift-crypto"),
        ]),
        .target(name: "DenReachHostCore", dependencies: [
            "DenReachNet",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
        ]),
        // Command-line client: measures and scripts a real host. Not shipped in the apps.
        .executableTarget(name: "denreach-probe", dependencies: ["DenReachNet"]),
        // Stand-in host for testing clients on Linux. Not shipped.
        .target(name: "DenReachTesting", dependencies: ["DenReachHostCore"]),
        .executableTarget(name: "denreach-fixture-host", dependencies: ["DenReachTesting"]),
        .testTarget(name: "DenReachProtocolTests", dependencies: ["DenReachProtocol"]),
        .testTarget(name: "DenReachHostCoreTests", dependencies: ["DenReachTesting"]),
    ],
    swiftLanguageModes: [.v5]
)
