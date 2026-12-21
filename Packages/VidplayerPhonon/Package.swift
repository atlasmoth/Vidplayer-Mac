// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "VidplayerPhonon",
    platforms: [
        .macOS("27.0"),
    ],
    products: [
        .library(name: "VidplayerPhonon", type: .dynamic, targets: ["VidplayerPhonon"]),
    ],
    dependencies: [
        .package(url: "https://github.com/gradium-ai/xn-ptts.git", from: "0.10.0"),
    ],
    targets: [
        .target(
            name: "VidplayerPhonon",
            dependencies: [
                .product(name: "ptts", package: "xn-ptts"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)],
            linkerSettings: [
                .linkedFramework("CoreML"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Accelerate"),
                .linkedFramework("AVFoundation"),
            ]
        ),
    ]
)
