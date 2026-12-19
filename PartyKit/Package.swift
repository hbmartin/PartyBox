// swift-tools-version: 6.2
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "PartyKit",
    platforms: [.iOS(.v26), .tvOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "PartyBoxCore", targets: ["PartyBoxCore"]),
        .library(name: "PartyGameRuntime", targets: ["PartyGameRuntime"]),
        .library(name: "PartySession", targets: ["PartySession"]),
        .library(name: "PartyGames", targets: ["PartyGames"]),
    ],
    dependencies: [
        .package(path: "../PartyNet"),
    ],
    targets: [
        .target(
            name: "PartyBoxCore",
            dependencies: [
                .product(name: "PartyNet", package: "PartyNet"),
            ]
        ),
        .target(
            name: "PartySession",
            dependencies: [
                "PartyBoxCore",
                .product(name: "PartyNet", package: "PartyNet"),
            ]
        ),
        .target(
            name: "PartyGameRuntime",
            dependencies: [
                "PartyBoxCore",
                .product(name: "PartyNet", package: "PartyNet"),
            ]
        ),
        .target(
            name: "PartyGames",
            dependencies: [
                "PartyGameRuntime",
                "PartyBoxCore",
                .product(name: "PartyNet", package: "PartyNet"),
            ]
        ),
        .testTarget(
            name: "PartyBoxCoreTests",
            dependencies: [
                "PartyBoxCore",
                .product(name: "PartyNet", package: "PartyNet"),
            ]
        ),
        .testTarget(
            name: "PartySessionTests",
            dependencies: [
                "PartySession",
                "PartyBoxCore",
                .product(name: "PartyNet", package: "PartyNet"),
            ]
        ),
        .testTarget(
            name: "PartyGamesTests",
            dependencies: [
                "PartyGames",
                "PartyGameRuntime",
                "PartyBoxCore",
                .product(name: "PartyNet", package: "PartyNet"),
            ],
            resources: [.process("Fixtures")]
        ),
    ]
)
