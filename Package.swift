// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Skydive",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "SkydiveCore",
            targets: ["SkydiveCore"]
        ),
        .executable(
            name: "SkydiveApp",
            targets: ["SkydiveApp"]
        )
    ],
    targets: [
        .target(
            name: "SkydiveCore"
        ),
        .executableTarget(
            name: "SkydiveApp",
            dependencies: ["SkydiveCore"]
        ),
        .testTarget(
            name: "SkydiveCoreTests",
            dependencies: ["SkydiveCore"]
        )
    ]
)
