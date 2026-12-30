// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TestRelay",
    platforms: [.macOS(.v14)],
    products: [.library(name: "TestRelayKit", targets: ["TestRelayKit"]),
               .executable(name: "testrelay", targets: ["testrelay"])],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.9.6")],
    targets: [
        .target(name: "TestRelayKit"),
        .target(name: "DisplayBridge"),
        .executableTarget(
            name: "testrelay",
            dependencies: ["DisplayBridge", "TestRelayKit", .product(name: "Sparkle", package: "Sparkle")],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(name: "TestRelayTests", dependencies: ["testrelay", "TestRelayKit"])
    ]
)
