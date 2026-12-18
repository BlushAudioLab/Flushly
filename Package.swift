// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SquareSnap",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "SquareSnap",
            path: "Sources/SquareSnap"
        )
    ]
)
