// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Loom",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "LoomCore",
            targets: ["LoomCore"]
        ),
        .executable(
            name: "LoomApp",
            targets: ["LoomApp"]
        )
    ],
    targets: [
        .target(
            name: "LoomCore"
        ),
        .executableTarget(
            name: "LoomApp",
            dependencies: ["LoomCore"]
        ),
        .testTarget(
            name: "LoomCoreTests",
            dependencies: ["LoomCore"]
        )
    ]
)
