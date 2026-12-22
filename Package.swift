// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "YuanyuanTV",
    platforms: [.iOS(.v17), .macOS(.v13)],
    targets: [
        .target(name: "YuanyuanTV", path: "Sources/Core"),
        .testTarget(name: "CoreTests", dependencies: ["YuanyuanTV"], path: "Tests/CoreTests"),
    ]
)
