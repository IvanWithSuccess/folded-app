// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FoldedCore",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "FoldedCore",
            targets: ["FoldedCore"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0")
    ],
    targets: [
        .target(
            name: "FoldedCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift")
            ],
            resources: [
                .process("Resources")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "FoldedCoreTests",
            dependencies: ["FoldedCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)

