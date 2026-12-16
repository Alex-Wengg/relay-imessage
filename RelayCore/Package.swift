// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RelayCore",
    platforms: [.iOS("26.0"), .macOS(.v15)],
    products: [
        .library(name: "RelayCore", targets: ["RelayCore"]),
        .executable(name: "relay-eval", targets: ["relay-eval"]),
    ],
    targets: [
        .target(name: "RelayCore", swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "relay-eval", dependencies: ["RelayCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "RelayCoreTests", dependencies: ["RelayCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
