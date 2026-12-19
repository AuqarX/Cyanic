// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Kumone",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS("15.0"), .iOS("26.0")],
    products: [
        .executable(name: "Kumone", targets: ["KumoneLauncher"]),
        .library(name: "KumoneCore", targets: ["KumoneCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/kmgcc/melismakit.git", exact: "1.1.1"),
    ],
    targets: [
        .target(
            name: "KumoneCore",
            dependencies: [
                .product(name: "MelismaKit", package: "melismakit"),
                .product(name: "MelismaControls", package: "melismakit"),
                .product(name: "MelismaFormats", package: "melismakit"),
                .product(name: "MelismaBackground", package: "melismakit"),
                .product(name: "MelismaStage", package: "melismakit"),
            ],
            path: "Sources/Kumone",
            exclude: ["Resources", "BeatNet-NOTICE.md", "Features/Player/MeloXLyrics/Skyline", "Features/Player/MeloXLyrics/EVA", "Features/Player/MeloXLyrics/TextPV", "Features/Player/MeloXLyrics/FloatingLyrics/FloatingLyricsButton.swift", "Features/Player/MeloXLyrics/Shared/LyricAnnotationLayout.swift"],
            resources: [
                .copy("Fonts"),
                .copy("Core/Player/CodaChain/AutoMix017/BeatNet"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5),
                // AutoMix chain stays at -O (2026-12-19): KumoneCore
                // hosts the whole Coda playback chain (BeatNet
                // analysis, transition planning, deck rendering).
                // -Osize slowed its pure-Swift hot loops enough to
                // miss prepare windows and fall back to fixed fades
                // (build-157 device report), so this target returns
                // to -O, matching Coda 0.1.7's Release setting.
                // The app shell, Widget and KumoneIOSFeature keep
                // -Osize + ThinLTO. unsafeFlags is permitted
                // because this package is a local path dependency.
                .unsafeFlags(["-O"], .when(configuration: .release)),
            ]
        ),
        .testTarget(
            name: "KumoneCoreTests",
            dependencies: ["KumoneCore"],
            path: "Tests/KumoneCoreTests"
        ),
        .executableTarget(
            name: "KumoneLauncher",
            dependencies: [
                "KumoneCore",
            ],
            path: "Sources/KumoneLauncher",
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),
    ]
)
