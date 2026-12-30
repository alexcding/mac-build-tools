// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TestRelay",
    platforms: [.macOS(.v14)],
    products: [.library(name: "TestRelayKit", targets: ["TestRelayKit"]),
               .executable(name: "testrelay", targets: ["testrelay"])],
    targets: [
        .target(name: "TestRelayKit"),
        .target(name: "DisplayBridge"),
        .executableTarget(name: "testrelay", dependencies: ["DisplayBridge", "TestRelayKit"]),
        .testTarget(name: "TestRelayTests", dependencies: ["testrelay", "TestRelayKit"])
    ]
)
