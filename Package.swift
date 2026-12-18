// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "prefixlens",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "PrefixLensCore",
            targets: ["PrefixLensCore"]
        ),
        .executable(
            name: "prefixlens",
            targets: ["PrefixLensCLI"]
        )
    ],
    targets: [
        .target(
            name: "PrefixLensCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedLibrary("z")
            ]
        ),
        .executableTarget(
            name: "PrefixLensCLI",
            dependencies: ["PrefixLensCore"]
        ),
        .testTarget(
            name: "PrefixLensCoreTests",
            dependencies: ["PrefixLensCore"]
        )
    ],
    swiftLanguageModes: [.v6]
)
