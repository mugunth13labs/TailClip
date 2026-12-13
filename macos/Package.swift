// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "TailClip",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "TailClip", targets: ["TailClip"])
    ],
    targets: [
        .executableTarget(
            name: "TailClip",
            path: "Sources/TailClip"
        ),
        .testTarget(
            name: "TailClipTests",
            dependencies: ["TailClip"],
            path: "Tests/TailClipTests"
        )
    ]
)
