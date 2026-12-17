import SwiftUI

/// Hosts MeloX's lyric page inside Echo's player layouts. Owns the
/// highlighted-line state, runs MeloX's transition synchronizer, and
/// injects the MeloX environment (LyricsStore / PlayerStore / AppSettings)
/// the ported views read. Echo's own title area stays outside this host,
/// so the page always runs with `showsSongHeader: false`.
/// 歌词层宿主（#136 Equatable 隔离）：== 只比 chrome
/// 输入（版式/界面显隐/底栏高/焦点偏移），父视图
/// 因 chrome 变化重跑时输入不变即跳过本层 body。
/// 层内动态量全部自观察、不靠父视图传递：当前曲与
/// 网易云解析 id 读 PlaybackSnapshot，歌词数组读
/// @Observable 的 LyricsStore，高亮行走本视图 @State
/// 同步器，歌词设置经 @Observable 在本页与
/// NowPlayingLyricsPage 的 body 内直读登记依赖
/// （含 F4-08 的 MelismaSettingsSnapshot）——设置
/// 变化自失效重跑，不被 == 挡住；逐句高亮只重算
/// 本层，Melisma 子树仍由其内容视图 == 隔离。
struct MeloXLyricsHost: View, Equatable {
    var presentation: NowPlayingLyricsPresentation = .portrait
    var bottomOverlayHeight: CGFloat = 0
    var focusAnchorOffset: CGFloat? = nil
    /// 播放页底部控件自动收起状态：为真时歌词区扩展占满，
    /// 且歌词行点按只恢复控件、不 seek（由歌词层拦截）。
    var isInterfaceHidden = false
    /// 歌词层一切用户交互（滚动、点按）的回调：播放页据此
    /// 恢复控件并重置收起计时。
    var onInterfaceInteraction: (() -> Void)? = nil

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.presentation == rhs.presentation
            && lhs.bottomOverlayHeight == rhs.bottomOverlayHeight
            && lhs.focusAnchorOffset == rhs.focusAnchorOffset
            && lhs.isInterfaceHidden == rhs.isInterfaceHidden
    }

    @ObservedObject private var playback = PlaybackSnapshot.shared
    private var player: PlayerService { PlayerService.shared }

    @State private var highlightedLyricID: LyricLine.ID?
    @State private var isLowPowerModeEnabled =
        ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var thermalState =
        ProcessInfo.processInfo.thermalState

    /// User refresh-rate setting capped by power/thermal
    /// state. This injection is what makes the setting (and
    /// Low Power Mode) reach the SwiftUI lyric timelines at
    /// all; without it they ran at the 120 FPS default.
    private var effectiveRefreshRate: LyricsRefreshRate {
        LyricsRefreshRate.effective(
            user: AppSettings.shared.lyricsRefreshRate,
            lowPower: isLowPowerModeEnabled,
            thermalState: thermalState
        )
    }

    var body: some View {
        Group {
            if let track = playback.currentTrack {
                NowPlayingLyricsPage(
                    song: Song(track: track, neteaseID: playback.resolvedNeteaseLyricID),
                    lyrics: player.lyricsStore.lyrics,
                    errorMessage: player.lyricsStore.errorMessage,
                    highlightedLyricID: highlightedLyricID,
                    isActive: true,
                    presentation: presentation,
                    isInterfaceHidden: isInterfaceHidden,
                    bottomOverlayHeight: bottomOverlayHeight,
                    showsSongHeader: false,
                    focusAnchorOffset: focusAnchorOffset,
                    onInterfaceInteraction: onInterfaceInteraction,
                    // 滚动显隐信号：只认「显示」作交互恢复，
                    // 「隐藏」忽略（收起由播放页计时统一驱动）。
                    // F4-07 后滚动活动本身经 onInterfaceInteraction
                    // 节流重置收起计时（Apple Music / Melisma /
                    // 标准三路均在滚动源头喂），向下浏览不再被
                    // 计时收起打断；隐藏信号仅作追踪器状态机
                    // 内部推进，不直接收起控件。
                    onInterfaceVisibilityChange: { shows in
                        if shows { onInterfaceInteraction?() }
                    })
            } else {
                Color.clear
            }
        }
        .background {
            NowPlayingLyricSynchronizer(
                lyrics: player.lyricsStore.lyrics,
                highlightedLyricID: $highlightedLyricID)
        }
        .environment(player.lyricsStore)
        .environment(player.meloPlayerStore)
        .environment(AppSettings.shared)
        .environment(\.effectiveLyricsRefreshRate, effectiveRefreshRate)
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
}

extension LyricsStyle {
    /// Long-press cycle used by the player layouts (MeloX cycles its
    /// styles the same way from the style menu).
    var next: LyricsStyle {
        let all = Self.allCases
        guard let index = all.firstIndex(of: self) else { return self }
        return all[(index + 1) % all.count]
    }
}

#if os(iOS)
/// Surfaces FloatingLyricsController errors (unsupported PiP, no current
/// song) as an alert, mirroring MeloX's player wiring.
struct FloatingLyricsAlertModifier: ViewModifier {
    func body(content: Content) -> some View {
        // 在 body 内直读 @Observable 控制器的
        // errorMessage 登记依赖：开启失败置错时本
        // 修饰自失效呈现弹窗，不依赖播放页整页重算
        // 顺带刷新（#136 拆分后播放页不再观察
        // PlayerService 全量，原靠逐句歌词发布顺带
        // 重算的路径已不存在）。
        let errorMessage = PlayerService.shared.floatingLyricsController.errorMessage
        return content.alert(
            "悬浮歌词",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { PlayerService.shared.floatingLyricsController.dismissError() } })
        ) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }
}
#endif

/// MeloX lyric style picker used by every player layout's overflow menu.
struct MeloXLyricsStyleMenu: View {
    var body: some View {
        Menu {
            ForEach(LyricsStyle.allCases) { style in
                Button {
                    withAnimation(AppAnimation.standard) {
                        AppSettings.shared.lyricsStyle = style
                    }
                } label: {
                    if style == AppSettings.shared.lyricsStyle {
                        Label(style.title, systemImage: "checkmark")
                    } else {
                        Text(style.title)
                    }
                }
            }
        } label: {
            Label("歌词样式：\(AppSettings.shared.lyricsStyle.title)", systemImage: "textformat")
        }
    }
}

/// MeloX lyric source picker: choosing a preference reloads the current
/// track's lyrics through MeloX's source race; the footer names the source
/// that actually supplied the displayed lyrics.
struct MeloXLyricsSourceMenu: View {
    @ObservedObject private var playback = PlaybackSnapshot.shared
    private var player: PlayerService { PlayerService.shared }

    private var currentSourceInfo: String {
        let store = player.lyricsStore
        if store.isLoading { return "自动优选中…" }
        guard let source = store.source else { return "" }
        let format: String
        if store.plainText != nil {
            format = "纯文本歌词"
        } else if store.lyrics.contains(where: \.isSyllableSynced) {
            format = "逐字歌词"
        } else {
            format = "逐行歌词"
        }
        return "当前：\(source.title) · \(format)"
    }

    var body: some View {
        Menu {
            ForEach(LyricSourcePreference.allCases) { preference in
                Button {
                    AppSettings.shared.lyricsSourcePreference = preference
                    player.reloadLyrics()
                } label: {
                    if preference == AppSettings.shared.lyricsSourcePreference {
                        Label(preference.title, systemImage: "checkmark")
                    } else {
                        Text(preference.title)
                    }
                }
            }
            if !currentSourceInfo.isEmpty {
                Divider()
                Text(currentSourceInfo)
            }
        } label: {
            Label(player.lyricsStore.isLoading ? "歌词来源（加载中…）" : "歌词来源", systemImage: "quote.bubble")
        }
        .disabled(playback.currentTrack == nil)
        .accessibilityIdentifier("lyricsSourceMenu")
    }
}
