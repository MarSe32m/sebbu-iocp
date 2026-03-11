// swift-tools-version: 6.3
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "sebbu-iocp",
    products: [
        .library(
            name: "SebbuIOCP",
            targets: ["SebbuIOCP"]
        ),
    ],
    targets: [
        .target(
            name: "SebbuIOCP",
            linkerSettings: [
                .linkedLibrary("ws2_32")
            ]
        ),
        .executableTarget(
            name: "Development",
            dependencies: [
                "SebbuIOCP"
            ]
        )
    ],
    swiftLanguageModes: [.v6]
)
