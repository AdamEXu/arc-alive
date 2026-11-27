// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ArcAliveUpdate",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "ArcAliveUpdateCore", targets: ["ArcAliveUpdateCore"]),
        .library(name: "ArcAliveUpdater", targets: ["ArcAliveUpdater"]),
        .executable(name: "arc-alive-update", targets: ["arc-alive-update"]),
        .executable(name: "arc-alive-release", targets: ["arc-alive-release"])
    ],
    targets: [
        .target(name: "ArcAliveUpdateCore"),
        .target(
            name: "ArcAliveUpdater",
            dependencies: ["ArcAliveUpdateCore"]
        ),
        .executableTarget(
            name: "arc-alive-update",
            dependencies: ["ArcAliveUpdater", "ArcAliveUpdateCore"]
        ),
        .target(
            name: "ArcAliveReleaseTool",
            dependencies: ["ArcAliveUpdateCore", "ArcAliveUpdater"]
        ),
        .executableTarget(
            name: "arc-alive-release",
            dependencies: ["ArcAliveReleaseTool", "ArcAliveUpdateCore"]
        ),
        .testTarget(
            name: "ArcAliveReleaseToolTests",
            dependencies: ["ArcAliveReleaseTool", "ArcAliveUpdateCore"]
        ),
        .testTarget(
            name: "ArcAliveUpdaterTests",
            dependencies: ["ArcAliveUpdater", "ArcAliveUpdateCore"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "ArcAliveUpdateCoreTests",
            dependencies: ["ArcAliveUpdateCore"],
            resources: [.copy("Fixtures")]
        )
    ]
)
