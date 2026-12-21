// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "VidplayerKit",
    platforms: [
        .macOS("27.0"),
    ],
    products: [
        .library(name: "VidplayerModels", targets: ["VidplayerModels"]),
        .library(name: "VidplayerDesignSystem", targets: ["VidplayerDesignSystem"]),
        .library(name: "VidplayerPlatform", targets: ["VidplayerPlatform"]),
        .library(name: "VidplayerData", targets: ["VidplayerData"]),
        .library(name: "VidplayerPlayback", targets: ["VidplayerPlayback"]),
        .library(name: "VidplayerIntelligence", targets: ["VidplayerIntelligence"]),
        .library(name: "VidplayerFeatures", targets: ["VidplayerFeatures"]),
    ],
    dependencies: [
        .package(url: "https://github.com/harshav167/clipstral-coreai.git", branch: "main"),
        .package(url: "https://github.com/mpvkit/MPVKit.git", from: "1.1.1"),
        .package(path: "../VidplayerPhonon"),
    ],
    targets: [
        .target(
            name: "VidplayerModels",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "VidplayerDesignSystem",
            dependencies: ["VidplayerModels"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "VidplayerPlatform",
            dependencies: ["VidplayerModels"],
            swiftSettings: [.swiftLanguageMode(.v6)],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("LocalAuthentication"),
                .linkedFramework("IOKit"),
            ]
        ),
        .target(
            name: "VidplayerData",
            dependencies: [
                "VidplayerModels",
                "VidplayerPlatform",
            ],
            swiftSettings: [.swiftLanguageMode(.v6)],
            linkerSettings: [
                .linkedFramework("SwiftData"),
                .linkedFramework("QuickLookThumbnailing"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Network"),
            ]
        ),
        .target(
            name: "VidplayerPlayback",
            dependencies: [
                "VidplayerModels",
                "VidplayerDesignSystem",
                "VidplayerPlatform",
                .product(name: "MPVKit", package: "MPVKit"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("AVKit"),
                .linkedFramework("MediaPlayer"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
            ]
        ),
        .target(
            name: "VidplayerIntelligence",
            dependencies: [
                "VidplayerModels",
                "VidplayerData",
                "VidplayerPlatform",
                .product(name: "MistralMultimodalEmbed", package: "clipstral-coreai"),
                .product(name: "VidplayerPhonon", package: "VidplayerPhonon"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)],
            linkerSettings: [
                .linkedFramework("CoreAI"),
                .linkedFramework("CoreML"),
                .linkedFramework("Accelerate"),
                .linkedFramework("MediaIntelligence"),
                .linkedFramework("Speech"),
                .linkedFramework("Translation"),
                .linkedFramework("AVFoundation"),
            ]
        ),
        .target(
            name: "VidplayerFeatures",
            dependencies: [
                "VidplayerModels",
                "VidplayerDesignSystem",
                "VidplayerPlatform",
                "VidplayerData",
                "VidplayerPlayback",
                "VidplayerIntelligence",
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "VidplayerKitTests",
            dependencies: [
                "VidplayerModels",
                "VidplayerData",
                "VidplayerPlayback",
                "VidplayerIntelligence",
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
