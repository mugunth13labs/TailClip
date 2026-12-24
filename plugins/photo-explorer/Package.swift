// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "TailClipPhotoExplorer",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(
            name: "tailclip-plugin-photos",
            targets: ["TailClipPhotoExplorer"]
        )
    ],
    dependencies: [],
    targets: [
        .executableTarget(
            name: "TailClipPhotoExplorer",
            dependencies: [],
            path: "Sources/TailClipPhotoExplorer"
        ),
        .testTarget(
            name: "TailClipPhotoExplorerTests",
            dependencies: ["TailClipPhotoExplorer"],
            path: "Tests/TailClipPhotoExplorerTests"
        )
    ]
)
