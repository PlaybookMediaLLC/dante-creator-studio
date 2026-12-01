// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DanteSynthesisKit",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
    ],
    products: [
        .library(
            name: "DanteSynthesisKit",
            targets: ["DanteSynthesisKit"]
        ),
    ],
    dependencies: [
        // Audited clean fork of FluidInference/FluidAudio excluding GPL-3.0 LuxTtsG2pResources
        // and adding offlineOnly enforcement + G2PModel.cleanup().
        .package(
            url: "https://github.com/PlaybookMediaLLC/FluidAudio.git",
            revision: "a522d9ad9a4f2222a7a9a172873840e122c5d6e8"
        ),
    ],
    targets: [
        .target(
            name: "DanteSynthesisKit",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            resources: [
                .process("Resources"),
            ]
        ),
        .testTarget(
            name: "DanteSynthesisKitTests",
            dependencies: ["DanteSynthesisKit"]
        ),
    ]
)
