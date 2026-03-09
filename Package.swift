// swift-tools-version: 6.3
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "sebbu-iocp",
    products: [
        // Products define the executables and libraries a package produces, making them visible to other packages.
        .library(
            name: "SebbuIOCP",
            targets: ["SebbuIOCP"]
        ),
    ],
    targets: [
        .target(
            name: "CSebbuIOCP",
            linkerSettings: [
                .linkedLibrary("ws2_32")
            ]
        ),
        .target(
            name: "SebbuIOCP",
            dependencies: [
                "CSebbuIOCP"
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
