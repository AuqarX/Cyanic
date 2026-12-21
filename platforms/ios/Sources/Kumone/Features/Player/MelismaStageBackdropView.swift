import SwiftUI

/// MelismaStage 单画布舞台背景层（2026-12-18 全量
/// 接入）：播放页背景层在舞台模式下渲染舞台——流体
/// 背景与歌词同 Metal 画布合成。本视图自读歌词库
/// （@Observable 按读追踪，歌词变化只失效本层，
/// 不牵连播放页 body）；歌词为空时回退现行
/// MeloXPlayerBackgroundView，与歌词页占位口径一致
/// （占位仅在有歌词时上报帧）。
#if os(iOS)
struct MelismaStageBackdropView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.accessibilityReduceMotion)
    private var accessibilityReduceMotion
    @Environment(\.scenePhase) private var scenePhase

    /// 舞台音乐响应频谱观察状态（fix174）：与流体
    /// 背景同口径引用计数启停。
    @State private var isObservingAudioSpectrum = false

    /// 刷新率注入与 MeloXLyricsHost 同口径：用户设置
    /// 经低电量/热状态封顶后注入舞台歌词表面（舞台在
    /// 宿主子树之外，须自带注入，否则走环境默认值）。
    @State private var isLowPowerModeEnabled =
        ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var thermalState =
        ProcessInfo.processInfo.thermalState

    private var effectiveRefreshRate: LyricsRefreshRate {
        LyricsRefreshRate.effective(
            user: settings.lyricsRefreshRate,
            constrained: PowerConstraintPolicy.isConstrained(
                lowPower: isLowPowerModeEnabled,
                thermalState: thermalState,
                appPowerSaving: settings.powerSavingRenderEnabled
            )
        )
    }

    let artworkImage: PlatformImage?
    let artworkKey: String?
    let seedColors: ArtworkColors
    let lyricsFrame: CGRect
    let lyricsHorizontalPadding: Double
    let isInterfaceHidden: Bool
    var onInterfaceInteraction: (() -> Void)? = nil
    var onInterfaceVisibilityChange: ((Bool) -> Void)? = nil
    var onShareLyric: ((LyricLine) -> Void)? = nil

    init(
        artworkImage: PlatformImage?,
        artworkKey: String?,
        seedColors: ArtworkColors,
        lyricsFrame: CGRect,
        lyricsHorizontalPadding: Double = 32,
        isInterfaceHidden: Bool,
        onInterfaceInteraction: (() -> Void)? = nil,
        onInterfaceVisibilityChange: ((Bool) -> Void)? = nil,
        onShareLyric: ((LyricLine) -> Void)? = nil
    ) {
        self.artworkImage = artworkImage
        self.artworkKey = artworkKey
        self.seedColors = seedColors
        self.lyricsFrame = lyricsFrame
        self.lyricsHorizontalPadding = lyricsHorizontalPadding
        self.isInterfaceHidden = isInterfaceHidden
        self.onInterfaceInteraction = onInterfaceInteraction
        self.onInterfaceVisibilityChange = onInterfaceVisibilityChange
        self.onShareLyric = onShareLyric
    }

    var body: some View {
        let player = PlayerService.shared
        let lyrics = player.lyricsStore.lyrics
        // 舞台音乐响应频谱观察（fix174）：仅在舞台
        // 表面真实呈现、音乐响应开、播放中、前台且
        // 非减少动态时开启；电平 provider 由舞台
        // 表面逐帧采样，观察停时快照归零。
        let needsAudioSpectrum =
            settings.playerBackgroundAudioResponseEnabled
            && player.isPlaying
            && !accessibilityReduceMotion
            && scenePhase == .active
            && !lyrics.isEmpty
            && lyricsFrame != .zero
        ZStack {
            Color.black
            // 歌词区帧未量测（零帧）时先走现行背景，
            // 避免舞台以全幅布局闪一帧歌词。
            if lyrics.isEmpty || lyricsFrame == .zero {
                MeloXPlayerBackgroundView(
                    artworkImage: artworkImage,
                    artworkKey: artworkKey,
                    isBehindLyrics: true,
                    isPlaying: player.isPlaying,
                    seedColors: seedColors
                )
                .equatable()
            } else {
                MelismaStageSurface(
                    lines: lyrics,
                    player: player.meloPlayerStore,
                    settings: settings,
                    active: true,
                    isPlaying: player.isPlaying,
                    artwork: artworkImage?.cgImage,
                    lyricsFrame: lyricsFrame,
                    horizontalPadding: lyricsHorizontalPadding,
                    isInterfaceHidden: isInterfaceHidden,
                    onInterfaceInteraction: onInterfaceInteraction,
                    onInterfaceVisibilityChange:
                        onInterfaceVisibilityChange,
                    onShareLyric: onShareLyric
                )
                .environment(
                    \.effectiveLyricsRefreshRate,
                    effectiveRefreshRate
                )
            }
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
        .onChange(of: needsAudioSpectrum, initial: true) {
            _, needsSpectrum in
            updateAudioSpectrumObservation(needsSpectrum)
        }
        .onDisappear {
            updateAudioSpectrumObservation(false)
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
}
#endif
