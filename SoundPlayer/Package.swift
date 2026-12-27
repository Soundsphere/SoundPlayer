// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "SoundPlayer",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "MusicDbParser",
            targets: ["MusicDbParser"]
        ),
        .executable(
            name: "musicdb-tool",
            targets: ["musicdb-tool"]
        ),
    ],
    targets: [
        .systemLibrary(
            name: "CZlib",
            path: "Sources/CZlib"
        ),
        .target(
            name: "MusicDbParser",
            dependencies: ["CZlib"]
        ),
        .executableTarget(
            name: "musicdb-tool",
            dependencies: ["MusicDbParser"]
        ),
        .executableTarget(
            name: "core-loop",
            dependencies: ["MusicDbParser"]
        ),
    ]
)
