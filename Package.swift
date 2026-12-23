// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "PaperTrail",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(
            name: "PaperTrailCore",
            targets: ["PaperTrailCore"]
        ),
        .executable(
            name: "PaperTrailApp",
            targets: ["PaperTrailApp"]
        )
    ],
    targets: [
        .target(
            name: "PaperTrailCore",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "PaperTrailApp",
            dependencies: ["PaperTrailCore"]
        ),
        .testTarget(
            name: "PaperTrailCoreTests",
            dependencies: ["PaperTrailCore"]
        )
    ]
)
