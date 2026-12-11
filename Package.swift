// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CanvasBar",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "CanvasBarCore", targets: ["CanvasBarCore"]),
    ],
    targets: [
        .target(
            name: "CanvasBarCore",
            path: "Sources/CanvasBarCore"
        ),
        .testTarget(
            name: "CanvasBarCoreTests",
            dependencies: ["CanvasBarCore"],
            path: "Tests/CanvasBarCoreTests"
        ),
    ]
)
