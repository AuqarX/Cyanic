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
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.9.5"),
        .package(url: "https://github.com/kmgcc/melismakit.git", exact: "0.5.2"),
    ],
    targets: [
        .target(
            name: "KumoneCore",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle", condition: .when(platforms: [.macOS])),
                .product(name: "MelismaKit", package: "melismakit"),
            ],
            path: "Sources/Kumone",
            // Core/Player/Lyrics holds only retired empty stubs of the old
            // Coda lyrics engine. They must stay out of the target: SwiftPM
            // emits <basename>.stringsdata per Swift file, and 13 stub
            // basenames collide with the real MeloX files in Core/Lyrics
            // and Features/Player/MeloXLyrics/Shared ("Multiple commands
            // produce ...stringsdata").
            exclude: ["Resources", "Core/Player/Lyrics", "Core/Player/LockScreenAnimatedArtwork.swift", "Features/Player/MeloXLyrics/Skyline", "Features/Player/MeloXLyrics/EVA", "Features/Player/MeloXLyrics/TextPV", "Core/API/BilibiliAPI.swift", "Core/Storage/BilibiliSessionStore.swift", "Core/Storage/MiguSessionStore.swift", "Features/Pages/BilibiliContentView.swift", "Core/API/KuwoAPI.swift", "Core/API/MiguAPI.swift", "Core/Storage/BilibiliDownloadManager.swift", "Features/Pages/BilibiliBeansAccount.swift", "Features/Pages/BilibiliDownloadSheet.swift", "Features/Pages/BilibiliHLS.swift", "Features/Pages/BilibiliLiveDanmaku.swift", "Features/Pages/BilibiliLiveView.swift", "Features/Pages/BilibiliLoginSheet.swift", "Features/Pages/BilibiliMessagesViews.swift", "Features/Pages/BilibiliNativePlayer.swift", "Features/Pages/BilibiliSearchEmbedded.swift", "Features/Pages/BilibiliSearchSuggestions.swift", "Features/Pages/BilibiliSettingsView.swift", "Core/API/LXCommentsService.swift", "Core/Storage/PlayerAmbienceStore.swift", "Features/Pages/IOSUpdateLog.swift", "Features/Pages/SourceDashboardView.swift", "Features/Player/MeloXLyrics/FloatingLyrics/FloatingLyricsButton.swift", "Features/Player/MeloXLyrics/Shared/LyricAnnotationLayout.swift", "BrandIcons/BrandBilibili.png", "BrandIcons/BrandKugou.png", "BrandIcons/BrandKuwo.png", "BrandIcons/BrandMigu.png", "BrandIcons/BrandNetease.png", "BrandIcons/BrandQQ.png", "BrandIcons/BrandQishui.png", "BrandIcons/HealthAppIcon.png", "Core/Health", "Features/Pages/AudioDevicesView.swift", "Features/Pages/WorkoutView.swift"],
            resources: [
                .copy("LXUserAPIPreload.js"),
                .copy("QishuiVerification"),
                // BrandIcons is an explicit allowlist, not the whole folder:
                // only the startup artwork (IOSStartup) still loads a brand
                // PNG. The Kuwo/Migu/Bilibili marks lost their last code
                // reference when those platforms were removed, the
                // Netease/QQ/Kugou/Qishui marks were replaced by vector
                // line icons, and HealthAppIcon was never referenced. The
                // unused PNGs stay in the repo (snapshot pushes cannot
                // delete files) but are excluded below so they no longer
                // ship in the resource bundle. Per-file .process still
                // lands at the bundle top level, so the existing
                // UIImage(named:in:.module) / url(forResource:) lookups
                // keep working unchanged.
                .process("BrandIcons/BrandAppIcon.png"),
                .process("BrandIcons/BrandAppIconDark.png"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5),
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
                .product(name: "Sparkle", package: "Sparkle", condition: .when(platforms: [.macOS])),
            ],
            path: "Sources/KumoneLauncher",
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ],
            linkerSettings: [
                // Sparkle.framework is embedded in Contents/Frameworks by Scripts/build-app.sh.
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
            ]
        ),
    ]
)
