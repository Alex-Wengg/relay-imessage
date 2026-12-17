// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RelayCore",
    platforms: [.iOS("26.0"), .macOS(.v15)],
    products: [
        .library(name: "RelayCore", targets: ["RelayCore"]),
        .executable(name: "relay-eval", targets: ["relay-eval"]),
        .executable(name: "relay-lab", targets: ["relay-lab"]),
    ],
    targets: [
        .target(name: "RelayCore", swiftSettings: [.swiftLanguageMode(.v5)]),
        // The reference evals on the mock chats, shared by relay-eval and relay-lab.
        .target(name: "RelayEvals", dependencies: ["RelayCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "relay-eval", dependencies: ["RelayCore", "RelayEvals"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // A Mac app for trying requests and running the reference evals: swift run relay-lab
        .executableTarget(name: "relay-lab", dependencies: ["RelayCore", "RelayEvals"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "RelayCoreTests", dependencies: ["RelayCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
