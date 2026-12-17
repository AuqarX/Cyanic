import SwiftUI

/// Hosts MeloX's lyric page inside Echo's player layouts. Owns the
/// highlighted-line state, runs MeloX's transition synchronizer, and
/// injects the MeloX environment (LyricsStore / PlayerStore / AppSettings)
/// the ported views read. Echo's own title area stays outside this host,
/// so the page always runs with `showsSongHeader: false`.
struct MeloXLyricsHost: View {
    let player: PlayerService
    var presentation: NowPlayingLyricsPresentation = .portrait
    var bottomOverlayHeight: CGFloat = 0
    var focusAnchorOffset: CGFloat? = nil
    /// 播放页底部控件自动收起状态：为真时歌词区扩展占满，
    /// 且歌词行点按只恢复控件、不 seek（由歌词层拦截）。
    var isInterfaceHidden = false
    /// 歌词层一切用户交互（滚动、点按）的回调：播放页据此
    /// 恢复控件并重置收起计时。
    var onInterfaceInteraction: (() -> Void)? = nil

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
            if let track = player.currentTrack {
                NowPlayingLyricsPage(
                    song: Song(track: track, neteaseID: player.resolvedNeteaseLyricID),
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
                    // Melisma 滚动显隐信号：只认「显示」作交互恢复，
                    // 「隐藏」忽略（收起由播放页计时统一驱动）。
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
    let player: PlayerService

    func body(content: Content) -> some View {
        content.alert(
            "悬浮歌词",
            isPresented: Binding(
                get: { player.floatingLyricsController.errorMessage != nil },
                set: { if !$0 { player.floatingLyricsController.dismissError() } })
        ) {
            Button("好", role: .cancel) {}
        } message: {
            Text(player.floatingLyricsController.errorMessage ?? "")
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
    @EnvironmentObject private var player: PlayerService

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
        .disabled(player.currentTrack == nil)
        .accessibilityIdentifier("lyricsSourceMenu")
    }
}
