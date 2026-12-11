// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ListeningApp",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "ListeningApp", path: "Sources/ListeningApp")
    ]
)
