// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LotusDownloadEngine",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "LotusDownloadEngine",
            targets: ["LotusDownloadEngine"]
        ),
        .executable(
            name: "LotusBenchmarkCLI",
            targets: ["LotusBenchmarkCLI"]
        )
    ],
    targets: [
        .target(
            name: "LotusDownloadEngine",
            path: "Sources/LotusDownloadEngine"
        ),
        .executableTarget(
            name: "LotusBenchmarkCLI",
            dependencies: ["LotusDownloadEngine"],
            path: "Sources/LotusBenchmarkCLI"
        ),
        .testTarget(
            name: "LotusDownloadEngineTests",
            dependencies: ["LotusDownloadEngine"],
            path: "Tests/LotusDownloadEngineTests"
        )
    ]
)
