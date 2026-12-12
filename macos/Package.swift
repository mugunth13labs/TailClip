// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "TailClip13",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "TailClip13", targets: ["TailClip13"])
    ],
    targets: [
        .executableTarget(
            name: "TailClip13",
            path: "Sources/TailClip13"
        ),
        .testTarget(
            name: "TailClip13Tests",
            dependencies: ["TailClip13"],
            path: "Tests/TailClip13Tests"
        )
    ]
)
