// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SceneKitWatchdog",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "SceneKitWatchdog",
            path: "Sources"
        )
    ]
)
