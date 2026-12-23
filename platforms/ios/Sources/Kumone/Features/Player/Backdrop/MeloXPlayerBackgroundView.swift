// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import MelismaBackground

/// Player-page backdrop, ported from MeloX's `NowPlayingBackground`.
///
/// Cyanic adaptation: artwork arrives as an in-memory image plus
/// its cache key (the player page already holds both), so every
/// style renders from `artworkImage` directly and the flowing
/// light palette is extracted from its CGImage. Style dispatch,
/// veil opacities, legibility gradients and the 0.55s style-switch
/// animation are MeloX's. The root is opaque from the first frame
/// (black underlay), matching Cyanic's #104 background rule.
/// 背景层（#136 Equatable 隔离）：== 只比封面图
/// 身份/缓存键与是否歌词态，进度与歌词行发布不
/// 触发背景重算（背景自身 Metal 逐帧渲染不受
/// 影响）。背景样式等设置经 @Observable 在 body
/// 内直读登记依赖，设置变化自失效重跑；调色板
/// task 的 id 含封面身份与样式，随 body 重跑更新。
struct MeloXPlayerBackgroundView: View, Equatable {
    @Environment(AppSettings.self) private var settings
    @Environment(\.accessibilityReduceMotion)
    private var accessibilityReduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var scenePhase

    /// Melisma 流体音乐响应频谱观察状态（fix174）：
    /// 与 Apple Music 背景同口径引用计数启停。
    @State private var isObservingAudioSpectrum = false

    /// 受限降档的电源/热状态（fix227-B）：与两
    /// SwiftUI 背景同口径自观察，状态变化即重算
    /// 流体配置（== 不含 @State，内部变化照常
    /// 失效 body）。
    @State private var isLowPowerModeEnabled =
        ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var thermalState =
        ProcessInfo.processInfo.thermalState

    let artworkImage: PlatformImage?
    let artworkKey: String?
    let isBehindLyrics: Bool
    /// 播放态（Melisma 流体背景的流动/暂停驱动）：
    /// 进 == 比较，播放/暂停切换即重算背景。
    let isPlaying: Bool
    /// 父级已同步提取的主色（#139 背景两态修复）：
    /// 异步 3×3 色板落地前以同色相种子作首帧，
    /// 不再闪蓝紫 fallback。
    let seedColors: ArtworkColors

    @State private var flowingLightPalette:
        ArtworkFlowingLightPalette

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.artworkKey == rhs.artworkKey
            && lhs.isBehindLyrics == rhs.isBehindLyrics
            && lhs.isPlaying == rhs.isPlaying
            && lhs.artworkImageIdentity == rhs.artworkImageIdentity
            && lhs.seedColors == rhs.seedColors
    }

    private var artworkImageIdentity: ObjectIdentifier? {
        artworkImage.map { ObjectIdentifier($0) }
    }

    init(
        artworkImage: PlatformImage?,
        artworkKey: String?,
        isBehindLyrics: Bool,
        isPlaying: Bool = false,
        seedColors: ArtworkColors = .fallback
    ) {
        self.artworkImage = artworkImage
        self.artworkKey = artworkKey
        self.isBehindLyrics = isBehindLyrics
        self.isPlaying = isPlaying
        self.seedColors = seedColors
        _flowingLightPalette = State(
            initialValue:
                FlowingLightPaletteExtractor
                    .cachedPalette(forKey: artworkKey)
                    ?? Self.seedPalette(
                        artworkImage: artworkImage,
                        seedColors: seedColors
                    )
        )
    }

    /// 同色相种子（#139 背景两态修复）：有图且父级
    /// 已提取主色时派生同色相色板；无图时回退
    /// fallback（尚无任何色源）。
    private static func seedPalette(
        artworkImage: PlatformImage?,
        seedColors: ArtworkColors
    ) -> ArtworkFlowingLightPalette {
        guard artworkImage != nil else { return .fallback }
        return .seed(
            hue: seedColors.hue,
            saturation: seedColors.saturation,
            brightness: seedColors.brightness
        )
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black

                backgroundContent(in: proxy.size)
                    .transition(.opacity)

                if backgroundVeilOpacity > 0 {
                    Color.black.opacity(backgroundVeilOpacity)
                }

                if !legibilityGradientColors.isEmpty {
                    LinearGradient(
                        colors: legibilityGradientColors,
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            }
            .frame(
                width: proxy.size.width,
                height: proxy.size.height
            )
            .clipped()
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
        .animation(
            accessibilityReduceMotion
                ? nil
                : Theme.Animation.emphasis,
            value: settings.playerBackgroundStyle
        )
        .task(id: paletteTaskID) {
            await loadFlowingLightPalette()
        }
        // Melisma 流体音乐响应（fix174）：频谱观察仅在
        // 流体样式、音乐响应开、播放中、前台且非减少
        // 动态时开启，消失即停（能耗口径与 Apple Music
        // 背景一致）。
        .onChange(of: melismaNeedsAudioSpectrum, initial: true) {
            _, needsSpectrum in
            updateAudioSpectrumObservation(needsSpectrum)
        }
        .onDisappear {
            updateAudioSpectrumObservation(false)
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: Notification.Name.NSProcessInfoPowerStateDidChange
            )
        ) { _ in
            isLowPowerModeEnabled =
                ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: ProcessInfo.thermalStateDidChangeNotification
            )
        ) { _ in
            thermalState = ProcessInfo.processInfo.thermalState
        }
    }

    /// 流体音乐响应是否需要频谱观察（fix174）。
    private var melismaNeedsAudioSpectrum: Bool {
        settings.playerBackgroundStyle == .melismaFluid
            && settings.playerBackgroundAudioResponseEnabled
            && isPlaying
            && !accessibilityReduceMotion
            && scenePhase == .active
    }

    /// 流体逐帧电平源（fix174）：此前只设
    /// audioReactivity 灵敏度、从未喂电平，音乐响应
    /// 恒为零。provider 逐帧读播放链三频段频谱快照
    /// （原子读、无分配），映射到 Melisma 四频段；
    /// 频谱观察启停由 melismaNeedsAudioSpectrum 管。
    private var melismaAudioEnergyProvider:
        (@MainActor () -> BackdropAudioEnergy)?
    {
        guard settings.playerBackgroundAudioResponseEnabled,
              !accessibilityReduceMotion else {
            return nil
        }
        let store = PlayerService.shared.meloPlayerStore
        return {
            let spectrum = store.currentAudioSpectrum
            return BackdropAudioEnergy(
                bass: spectrum.low,
                lowMid: spectrum.mid,
                midHigh: (spectrum.mid + spectrum.high) / 2,
                presence: spectrum.high
            )
        }
    }

    private func updateAudioSpectrumObservation(
        _ shouldObserve: Bool
    ) {
        guard shouldObserve != isObservingAudioSpectrum else {
            return
        }
        isObservingAudioSpectrum = shouldObserve
        if shouldObserve {
            PlayerService.shared.meloPlayerStore
                .beginAudioSpectrumObservation()
        } else {
            PlayerService.shared.meloPlayerStore
                .endAudioSpectrumObservation()
        }
    }

    @ViewBuilder
    private func backgroundContent(
        in size: CGSize
    ) -> some View {
        switch settings.playerBackgroundStyle {
        case .appleMusicBackdrop:
            #if os(iOS)
            NowPlayingAppleMusicBackground(
                artworkImage: artworkImage,
                artworkKey: artworkKey,
                isBehindLyrics: isBehindLyrics,
                motionIntensity:
                    settings.playerBackgroundMotionIntensity,
                saturation:
                    settings.playerBackgroundSaturation,
                audioResponseEnabled:
                    settings
                        .playerBackgroundAudioResponseEnabled,
                renderQuality:
                    settings.playerBackgroundRenderQuality
            )
            .frame(
                width: size.width,
                height: size.height
            )
            #else
            blurredArtworkBackground(in: size)
            #endif

        case .flowingLight:
            NowPlayingFlowingLightBackground(
                size: size,
                palette: flowingLightPalette,
                isBehindLyrics: isBehindLyrics,
                motionIntensity:
                    settings.playerBackgroundMotionIntensity,
                saturation:
                    settings.playerBackgroundSaturation,
                beatEffectsEnabled:
                    settings
                        .playerBackgroundBeatEffectsEnabled,
                renderQuality:
                    settings.playerBackgroundRenderQuality
            )
            .frame(
                width: size.width,
                height: size.height
            )

        case .blurredArtwork:
            blurredArtworkBackground(in: size)

        case .melismaFluid:
            // MelismaBackground 流体背景（2026-12-18 全量
            // 接入）：封面驱动的 Metal 流体洗，参数映射
            // 现行背景设置（色彩/动态速度/画质/音乐响应）。
            MelismaBackdropView(
                artwork: artworkCGImage,
                configuration: melismaBackdropConfiguration,
                isPlaying: isPlaying,
                audioEnergyProvider: melismaAudioEnergyProvider
            )
            .frame(
                width: size.width,
                height: size.height
            )
        }
    }

    /// Melisma 流体背景参数映射：色彩以 Melisma 基准
    /// 1.80 为 100%，动态速度直映射，画质映射目标
    /// 帧率；减少动态效果时流动速度归零（静态洗）。
    private var melismaBackdropConfiguration: BackdropConfiguration {
        var configuration = BackdropConfiguration.standard
        configuration.saturation =
            Float(settings.playerBackgroundSaturation) * 1.8
        configuration.flowSpeed = accessibilityReduceMotion
            ? 0
            : Float(settings.playerBackgroundMotionIntensity)
        configuration.audioReactivity =
            settings.playerBackgroundAudioResponseEnabled ? 0.85 : 0
        switch settings.playerBackgroundRenderQuality {
        case .automatic:
            // fix223 F6：自动档流体洗 60→30fps，
            // 全屏 Metal 洗的流动为慢速形变、30fps
            // 无肉眼顿挫；显式 standard 档保留 60
            // （用户主动选的画质档不降）。
            configuration.preferredFramesPerSecond = 30
        case .standard:
            configuration.preferredFramesPerSecond = 60
        case .high:
            configuration.preferredFramesPerSecond = 120
        case .low:
            configuration.preferredFramesPerSecond = 30
        }
        // 受限降档（fix227-B ⑤）：流体洗此前不读
        // 电源/热状态，受限时统一封顶 12fps（与
        // 两 SwiftUI 背景受限档同值）；包持有
        // drawable、无空间分辨率旋钮，像素预算以
        // 帧率吞吐落地（像素/秒随帧率同比例降）。
        // 读设置开关登记依赖、切换即时生效。
        if PowerConstraintPolicy.isConstrained(
            lowPower: isLowPowerModeEnabled,
            thermalState: thermalState,
            appPowerSaving: settings.powerSavingRenderEnabled || settings.globalPowerSavingEnabled
        ) {
            configuration.preferredFramesPerSecond = min(
                configuration.preferredFramesPerSecond,
                Int(RenderPowerPolicy.constrainedBackgroundFPS)
            )
        }
        return configuration
    }

    @ViewBuilder
    private func blurredArtworkBackground(
        in size: CGSize
    ) -> some View {
        let blur = max(CGFloat(settings.playerBackgroundBlur), 0)
        let scale = max(displayScale, 1)
        let longestPixelEdge = max(size.width * scale, size.height * scale, 1)
        let downscale: CGFloat = blur > 2
            ? min(360 / longestPixelEdge, 1)
            : 1
        let renderWidth = max((size.width * downscale).rounded(.up), 1)
        let renderHeight = max((size.height * downscale).rounded(.up), 1)
        let effectiveBlur = blur * downscale

        if let artworkImage {
            let artworkLayer = Image(platformImage: artworkImage)
                .resizable()
                .scaledToFill()
                .frame(
                    width: renderWidth,
                    height: renderHeight
                )
                .clipped()
                .scaleEffect(1.35)
                .blur(radius: effectiveBlur, opaque: true)
                .saturation(settings.playerBackgroundSaturation)
                .frame(width: renderWidth, height: renderHeight)
                .clipped()

            if downscale < 0.999 {
                artworkLayer
                    .drawingGroup(opaque: true)
                    .scaleEffect(
                        x: size.width / renderWidth,
                        y: size.height / renderHeight
                    )
                    .frame(width: size.width, height: size.height)
            } else {
                artworkLayer
            }
        }
    }

    private var backgroundVeilOpacity: Double {
        switch settings.playerBackgroundStyle {
        case .appleMusicBackdrop:
            0
        case .flowingLight:
            0.02
        case .blurredArtwork:
            0.10
        case .melismaFluid:
            0.04
        }
    }

    private var legibilityGradientColors: [Color] {
        switch settings.playerBackgroundStyle {
        case .appleMusicBackdrop:
            []
        case .flowingLight:
            [
                .black.opacity(0.015),
                .black.opacity(0.05),
                .black.opacity(0.36),
            ]
        case .blurredArtwork:
            [
                .black.opacity(0.04),
                .black.opacity(0.12),
                .black.opacity(0.48),
            ]
        case .melismaFluid:
            [
                .black.opacity(0.02),
                .black.opacity(0.08),
                .black.opacity(0.40),
            ]
        }
    }

    private var paletteTaskID:
        MeloXPlayerBackgroundPaletteTaskID {
        MeloXPlayerBackgroundPaletteTaskID(
            artworkKey: artworkKey,
            artworkIdentity: artworkImage.map {
                ObjectIdentifier($0)
            },
            usesFlowingLight:
                settings.playerBackgroundStyle
                    == .flowingLight
        )
    }

    private func loadFlowingLightPalette() async {
        guard settings.playerBackgroundStyle
            == .flowingLight else {
            return
        }
        // 切歌/换图后先同步重种子（#139 背景两态
        // 修复）：缓存命中直接用缓存，未命中先落
        // 同色相种子再等异步提取，首帧即本曲色相，
        // 不闪上一首色板或蓝紫 fallback。
        if let cached =
            FlowingLightPaletteExtractor
                .cachedPalette(forKey: artworkKey) {
            if cached != flowingLightPalette {
                flowingLightPalette = cached
            }
            return
        }
        let seed = Self.seedPalette(
            artworkImage: artworkImage,
            seedColors: seedColors
        )
        if seed != flowingLightPalette {
            flowingLightPalette = seed
        }
        let palette =
            await FlowingLightPaletteExtractor
                .shared
                .palette(
                    for: artworkCGImage,
                    key: artworkKey
                )
        guard !Task.isCancelled,
              palette != flowingLightPalette else {
            return
        }
        withAnimation(
            accessibilityReduceMotion
                ? nil
                : Theme.Animation.ambient
        ) {
            flowingLightPalette = palette
        }
    }

    private var artworkCGImage: CGImage? {
        #if os(iOS)
        artworkImage?.cgImage
        #else
        artworkImage?.cgImageRef
        #endif
    }
}

private struct MeloXPlayerBackgroundPaletteTaskID:
    Equatable {
    let artworkKey: String?
    /// Image instance identity, so a late-arriving or swapped
    /// image under an unchanged key still re-extracts.
    let artworkIdentity: ObjectIdentifier?
    let usesFlowingLight: Bool
}
