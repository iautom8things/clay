// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "clay-capture",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "clay-capture", path: "Sources/clay-capture")
    ]
)
