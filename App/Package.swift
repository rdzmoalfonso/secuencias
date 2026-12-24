// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "SecuenciasApp",
    defaultLocalization: "es",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "SecuenciasAppCore",
            targets: ["SecuenciasAppCore"]
        ),
        .executable(
            name: "Secuencias",
            targets: ["Secuencias"]
        )
    ],
    dependencies: [
        .package(path: "../Packages/SequenceCore")
    ],
    targets: [
        .target(
            name: "SecuenciasAppCore",
            dependencies: [
                .product(name: "SequenceCore", package: "SequenceCore")
            ],
            path: "Sources/SecuenciasAppCore"
        ),
        .executableTarget(
            name: "Secuencias",
            dependencies: ["SecuenciasAppCore"],
            path: "Sources/Secuencias"
        ),
        .testTarget(
            name: "SecuenciasAppTests",
            dependencies: [
                "SecuenciasAppCore",
                .product(name: "SequenceCore", package: "SequenceCore")
            ],
            path: "Tests/SecuenciasAppTests"
        )
    ]
)
