// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacBuildTools",
    platforms: [.macOS(.v14)],
    products: [.library(name: "MacBuildToolsKit", targets: ["MacBuildToolsKit"]),
               .executable(name: "MacBuildTools", targets: ["MacBuildTools"])],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.9.6")],
    targets: [
        .target(name: "MacBuildToolsKit"),
        .target(name: "DisplayBridge"),
        .executableTarget(
            name: "MacBuildTools",
            dependencies: ["DisplayBridge", "MacBuildToolsKit", .product(name: "Sparkle", package: "Sparkle")],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(name: "MacBuildToolsTests", dependencies: ["MacBuildTools", "MacBuildToolsKit"])
    ]
)
