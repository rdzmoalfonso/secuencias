// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "SequenceCore",
    defaultLocalization: "es",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "SequenceCore",
            targets: ["SequenceCore"]
        )
    ],
    targets: [
        .target(
            name: "SequenceCore",
            dependencies: []
        ),
        .testTarget(
            name: "SequenceCoreTests",
            dependencies: ["SequenceCore"]
        )
    ]
)
