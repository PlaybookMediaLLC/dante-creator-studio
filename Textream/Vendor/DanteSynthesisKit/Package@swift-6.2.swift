// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "DanteSynthesisKit",
    platforms: [
        .macOS(.v15),
        .iOS(.v26),
    ],
    products: [
        .library(
            name: "DanteSynthesisKit",
            targets: ["DanteSynthesisKit"]
        ),
    ],
    dependencies: [
        // Audited clean fork of FluidInference/FluidAudio excluding GPL-3.0 LuxTtsG2pResources,
        // opting into TTS + NemoTextProcessing traits only (excluding Diarizer).
        .package(
            url: "https://github.com/PlaybookMediaLLC/FluidAudio.git",
            revision: "a522d9ad9a4f2222a7a9a172873840e122c5d6e8",
            traits: ["TTS", "NemoTextProcessing"]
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
