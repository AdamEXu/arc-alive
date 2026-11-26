// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ArcAliveUpdate",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "ArcAliveUpdateCore", targets: ["ArcAliveUpdateCore"])
    ],
    targets: [
        .target(name: "ArcAliveUpdateCore"),
        .testTarget(
            name: "ArcAliveUpdateCoreTests",
            dependencies: ["ArcAliveUpdateCore"],
            resources: [.copy("Fixtures")]
        )
    ]
)
