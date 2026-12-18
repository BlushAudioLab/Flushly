// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Flushly",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Flushly",
            path: "Sources/Flushly"
        )
    ]
)
