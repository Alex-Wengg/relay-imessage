// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RelayCore",
    platforms: [.iOS("26.0"), .macOS(.v15)],
    products: [
        .library(name: "RelayCore", targets: ["RelayCore"]),
        .executable(name: "relay-lab", targets: ["relay-lab"]),
    ],
    targets: [
        .target(name: "RelayCore", swiftSettings: [.swiftLanguageMode(.v5)]),
        // The mock chats relay-lab runs on.
        .target(name: "RelayMock", dependencies: ["RelayCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // A Mac app for trying requests on the mock chats: swift run relay-lab
        .executableTarget(name: "relay-lab", dependencies: ["RelayCore", "RelayMock"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "RelayCoreTests", dependencies: ["RelayCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
