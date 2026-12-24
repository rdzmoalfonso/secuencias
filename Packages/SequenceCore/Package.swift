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
            name: "CSequenceAudio",
            dependencies: [],
            publicHeadersPath: "include",
            cSettings: [
                .define("_DARWIN_C_SOURCE", to: "1")
            ]
        ),
        .target(
            name: "SequenceCore",
            dependencies: ["CSequenceAudio"]
        ),
        .testTarget(
            name: "SequenceCoreTests",
            dependencies: ["SequenceCore"]
        )
    ]
)
