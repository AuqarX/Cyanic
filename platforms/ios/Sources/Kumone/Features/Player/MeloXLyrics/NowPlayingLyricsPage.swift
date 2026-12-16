import SwiftUI

enum NowPlayingLyricsPresentation: Equatable {
    case portrait
    case landscape
    case tablet
}

struct NowPlayingLyricsPage: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(PlayerStore.self) private var player
    @Environment(LyricsStore.self) private var lyricsStore
    @Environment(AppSettings.self) private var settings

    let song: Song
    let lyrics: [LyricLine]
    let errorMessage: String?
    let highlightedLyricID: LyricLine.ID?
    let isActive: Bool
    let presentation: NowPlayingLyricsPresentation
    let isInterfaceHidden: Bool
    // Echo seam: MeloX's artworkNamespace/usesArtworkTransition only fed
    // NowPlayingSongHeader (player chrome, not ported); Echo has its own
    // title area. bottomOverlayHeight replaces the value MeloX derived
    // from NowPlayingBottomControls.overlayHeight.
    let bottomOverlayHeight: CGFloat
    let showsSongHeader: Bool
    let focusAnchorOffset: CGFloat?
    let onInterfaceInteraction: (() -> Void)?
    let onInterfaceVisibilityChange: ((Bool) -> Void)?
    let onInitialFocusPrepared: (() -> Void)?

    @State private var melismaSharePresentation: LyricSharePresentation?

    init(
        song: Song,
        lyrics: [LyricLine],
        errorMessage: String?,
        highlightedLyricID: LyricLine.ID?,
        isActive: Bool = true,
        presentation: NowPlayingLyricsPresentation = .portrait,
        isInterfaceHidden: Bool = false,
        bottomOverlayHeight: CGFloat = 0,
        showsSongHeader: Bool = false,
        focusAnchorOffset: CGFloat? = nil,
        onInterfaceInteraction: (() -> Void)? = nil,
        onInterfaceVisibilityChange: ((Bool) -> Void)? = nil,
        onInitialFocusPrepared: (() -> Void)? = nil
    ) {
        self.song = song
        self.lyrics = lyrics
        self.errorMessage = errorMessage
        self.highlightedLyricID = highlightedLyricID
        self.isActive = isActive
        self.presentation = presentation
        self.isInterfaceHidden = isInterfaceHidden
        self.bottomOverlayHeight = bottomOverlayHeight
        // Echo seam: always take the showsSongHeader == false path; the
        // header is Echo's own title area outside this page.
        self.showsSongHeader = false
        self.focusAnchorOffset = focusAnchorOffset
        self.onInterfaceInteraction = onInterfaceInteraction
        self.onInterfaceVisibilityChange = onInterfaceVisibilityChange
        self.onInitialFocusPrepared = onInitialFocusPrepared
    }

    var body: some View {
        VStack(spacing: lyricsContentSpacing) {
            if presentation == .portrait, showsSongHeader {
                songHeader
            }

            if lyricsStore.songID == song.id, let text = lyricsStore.plainText {
                ScrollView {
                    Text(verbatim: text)
                        .font(AppFont.font(.title2, weight: .semibold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .onAppear { onInitialFocusPrepared?() }
            } else {
                lyricsStyleContent
                    .id(settings.lyricsStyle)
                    .transition(.opacity)
            }
        }
        .padding(.top, sharedSongHeaderInset)
        .padding(.bottom, portraitContentBottomInset)
        .animation(
            accessibilityReduceMotion ? nil : .smooth(duration: 0.3),
            value: settings.lyricsStyle
        )
    }

    // Echo seam: NowPlayingSongHeader is MeloX player chrome and is not
    // ported; Echo renders its own title area above this page.
    private var songHeader: some View {
        EmptyView()
    }

    @ViewBuilder
    private var lyricsStyleContent: some View {
        switch settings.lyricsStyle {
        case .appleMusic where settings.usesMelismaRenderer && !lyrics.isEmpty:
            MelismaLyricsPageContent(
                song: song,
                lyrics: lyrics,
                isActive: isActive,
                presentation: presentation,
                isInterfaceHidden: isInterfaceHidden,
                bottomOverlayHeight: appleMusicBottomOverlayHeight,
                reduceMotion: accessibilityReduceMotion,
                showsTranslation: settings.lyricsTranslationEnabled,
                onInterfaceVisibilityChange: onInterfaceVisibilityChange,
                onInitialFocusPrepared: onInitialFocusPrepared,
                onShareLyric: { line in
                    melismaSharePresentation = LyricSharePresentation(
                        song: song,
                        lyrics: lyrics,
                        initialLyricID: line.id,
                        officialURL: player.currentTrack.flatMap(OfficialShareLinkBuilder.trackURL)
                    )
                }
            )
            .equatable()
            .sheet(item: $melismaSharePresentation) { presentation in
                // Echo seam: lyric sharing sheet is iOS-only (UIKit).
                #if os(iOS)
                LyricsShareExperienceView(presentation: presentation)
                    .presentationDetents([.large])
                #else
                EmptyView()
                #endif
            }
        case .appleMusic:
            AppleMusicLyricsView(
                lyrics: lyrics,
                errorMessage: errorMessage,
                highlightedLyricID: highlightedLyricID,
                isActive: isActive,
                isInterfaceHidden: isInterfaceHidden,
                bottomOverlayHeight: appleMusicBottomOverlayHeight,
                focusAnchorOffset: focusAnchorOffset,
                onInterfaceInteraction: onInterfaceInteraction,
                onInterfaceVisibilityChange:
                    onInterfaceVisibilityChange,
                onInitialFocusPrepared: onInitialFocusPrepared
            )
        case .standard:
            StandardLyricsView(
                lyrics: lyrics,
                errorMessage: errorMessage,
                highlightedLyricID: highlightedLyricID,
                onToggleInterface: onInterfaceInteraction,
                bottomOverlayHeight: bottomOverlayHeight,
                onInitialFocusPrepared: onInitialFocusPrepared,
                isInterfaceHidden: isInterfaceHidden
            )
        }
    }

    // Echo seam: MeloX read NowPlayingBottomControls.overlayHeight (and
    // hardcoded 50 in landscape); the caller now passes the height of
    // Echo's bottom controls via bottomOverlayHeight.
    private var appleMusicBottomOverlayHeight: CGFloat {
        switch presentation {
        case .portrait, .landscape:
            bottomOverlayHeight
        case .tablet:
            0
        }
    }

    private var portraitContentBottomInset: CGFloat {
        guard presentation == .portrait else { return 0 }
        return settings.lyricsStyle == .appleMusic
            ? 12
            : bottomOverlayHeight
    }

    private var usesReferencePortraitLayout: Bool {
        presentation == .portrait && settings.lyricsStyle == .appleMusic
    }

    private var lyricsContentSpacing: CGFloat {
        guard presentation == .portrait else { return 0 }
        return usesReferencePortraitLayout ? 16 : 18
    }

    // Echo seam: MeloX reserved NowPlayingSongHeader.referenceHeight here
    // when the header was rendered in a shared transition layer. Echo's
    // title area is laid out outside this page, so no inset is reserved.
    private var sharedSongHeaderInset: CGFloat {
        0
    }

}

/// Isolates the MelismaKit surface, viewport mask, and additive blend mode from
/// `highlightedLyricID` changes in `NowPlayingLyricsPage` so SwiftUI skips
/// re-evaluating the masked `GeometryReader` subtree on every lyric line switch.
private struct MelismaLyricsPageContent: View, Equatable {
    @Environment(PlayerStore.self) private var player
    @Environment(AppSettings.self) private var settings

    let song: Song
    let lyrics: [LyricLine]
    let isActive: Bool
    let presentation: NowPlayingLyricsPresentation
    let isInterfaceHidden: Bool
    let bottomOverlayHeight: CGFloat
    let reduceMotion: Bool
    /// 翻译开关快照：参与 Equatable 比较，保证沉浸歌词
    /// 翻译按钮切换时 Melisma 立即重建 config 生效。
    let showsTranslation: Bool
    let onInterfaceVisibilityChange: ((Bool) -> Void)?
    let onInitialFocusPrepared: (() -> Void)?
    let onShareLyric: (LyricLine) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.song.id == rhs.song.id,
              lhs.isActive == rhs.isActive,
              lhs.presentation == rhs.presentation,
              lhs.isInterfaceHidden == rhs.isInterfaceHidden,
              lhs.bottomOverlayHeight == rhs.bottomOverlayHeight,
              lhs.reduceMotion == rhs.reduceMotion,
              lhs.showsTranslation == rhs.showsTranslation,
              lhs.lyrics.count == rhs.lyrics.count
        else { return false }
        let sameStorage = lhs.lyrics.withUnsafeBufferPointer { a in
            rhs.lyrics.withUnsafeBufferPointer { b in
                a.baseAddress == b.baseAddress
            }
        }
        return sameStorage || lhs.lyrics == rhs.lyrics
    }

    var body: some View {
        GeometryReader { proxy in
            let viewportHeight = max(proxy.size.height, 1)
            let visibleRatio = min(
                1,
                max(0.45, (viewportHeight - bottomOverlayHeight) / viewportHeight)
            )
            let bottomClear: CGFloat = isInterfaceHidden ? 1.0 : visibleRatio
            let bottomOpaque: CGFloat = isInterfaceHidden ? 0.92 : visibleRatio * 0.84
            MelismaLyricsSurface(
                lines: lyrics,
                player: player,
                settings: settings,
                active: isActive,
                foreground: .white,
                horizontalPadding: presentation == .portrait ? 32 : 20,
                isInterfaceHidden: isInterfaceHidden,
                onInterfaceVisibilityChange: onInterfaceVisibilityChange,
                onShareLyric: onShareLyric
            )
            .mask(
                AppleMusicLyricsView.viewportMask(
                    topOpaque: 0.06,
                    bottomOpaque: bottomOpaque,
                    bottomClear: bottomClear
                )
                .animation(
                    reduceMotion ? nil : .easeInOut(duration: 0.28),
                    value: isInterfaceHidden
                )
            )
            .blendMode(.plusLighter)
            .onAppear { onInitialFocusPrepared?() }
        }
        .padding(.horizontal, presentation == .portrait ? -32 : 0)
    }
}
