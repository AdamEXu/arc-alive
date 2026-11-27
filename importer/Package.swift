// swift-tools-version: 5.9
import Foundation
import PackageDescription

// The SQLCipher static library is built from pinned source by
// scripts/build-sqlcipher.sh into <repo>/build/sqlcipher before this package builds.
let sqlcipherLib = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("build/sqlcipher/lib").path

let package = Package(
    name: "ArcAliveImport",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "ArcAliveImport", targets: ["ArcAliveImport"]),
        .executable(name: "arc-alive-import", targets: ["arc-alive-import"])
    ],
    targets: [
        .systemLibrary(name: "CSQLCipher", path: "Sources/CSQLCipher"),
        .target(
            name: "ArcAliveImport",
            dependencies: ["CSQLCipher"],
            linkerSettings: [
                .unsafeFlags(["-L", sqlcipherLib]),
                .linkedFramework("Security"),
                .linkedFramework("CoreServices")
            ]
        ),
        .executableTarget(
            name: "arc-alive-import",
            dependencies: ["ArcAliveImport"]
        ),
        .testTarget(
            name: "ArcAliveImportTests",
            dependencies: ["ArcAliveImport"],
            resources: [.copy("Fixtures")]
        )
    ]
)
