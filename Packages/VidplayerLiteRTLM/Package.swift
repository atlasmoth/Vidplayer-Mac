// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "VidplayerLiteRTLM",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "VidplayerLiteRTLM",
            targets: ["VidplayerLiteRTLM"]
        ),
    ],
    targets: [
        .binaryTarget(
            name: "CLiteRTLM_mac",
            url: "https://github.com/google-ai-edge/LiteRT-LM/releases/download/v0.21.0/CLiteRTLM_mac.xcframework.zip",
            checksum: "66eaa42dd57674203788a013d002fc6ac16da82a2608b84ebe25f98ac5da224e"
        ),
        .target(
            name: "VidplayerLiteRTLM",
            dependencies: ["CLiteRTLM_mac"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
