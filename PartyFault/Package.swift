// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "PartyFault",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "PartyFault", targets: ["PartyFault"]),
        .executable(name: "partyfault", targets: ["PartyFaultCLI"]),
    ],
    targets: [
        .target(name: "PartyFault"),
        // The CLI target must not differ from the library only by case: SwiftPM's native build
        // system gives each target a `<name>.build` folder, and they collide on case-insensitive disks.
        .executableTarget(name: "PartyFaultCLI", dependencies: ["PartyFault"]),
        .testTarget(name: "PartyFaultTests", dependencies: ["PartyFault"]),
    ]
)
