// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentRelay",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "RelayCore", resources: [.process("Resources")]),
        .executableTarget(name: "AgentRelay", dependencies: ["RelayCore"]),
        // Test-only stand-in for the real clients. Never copied into the app bundle.
        .executableTarget(name: "FakeClient"),
        .testTarget(name: "RelayCoreTests", dependencies: ["RelayCore", "FakeClient"]),
    ]
)
