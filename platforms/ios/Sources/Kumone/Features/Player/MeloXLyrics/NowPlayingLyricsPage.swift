import SwiftUI

/// MelismaStage 歌词区帧上报（舞台模式）：歌词页占位
/// 把自身全局帧经偏好键报给播放页，播放页背景层的
/// 舞台据此设定 lyricsFrame。舞台铺满全屏、原点为
/// 屏幕原点，全局帧即舞台坐标。
/// MelismaStage 歌词区帧上报值：帧与歌词水平内边距
/// 一并上报，舞台歌词布局与普通表面逐项一致。
struct StageLyricsFrameValue: Equatable {
    var frame: CGRect = .zero
    var horizontalPadding: Double = 32
}

struct StageLyricsFrameKey: PreferenceKey {
    static var defaultValue: StageLyricsFrameValue =
        StageLyricsFrameValue()
    static func reduce(
        value: inout StageLyricsFrameValue,
        nextValue: () -> StageLyricsFrameValue
    ) {
        let next = nextValue()
        if next.frame != .zero { value = next }
    }
}

enum NowPlayingLyricsPresentation: Equatable {
    case portrait
    case landscape
    case tablet
}

struct NowPlayingLyricsPage: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.effectiveLyricsRefreshRate) private var effectiveLyricsRefreshRate
    @Environment(\.scenePhase) private var scenePhase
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
    /// MelismaStage 舞台生效中（播放页判定后传入）：
    /// 为真时 Melisma 内容只占位上报帧。
    let stageActive: Bool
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
    @State private var lastPlainTextInteractionFeed = Date.distantPast

    init(
        song: Song,
        lyrics: [LyricLine],
        errorMessage: String?,
        highlightedLyricID: LyricLine.ID?,
        isActive: Bool = true,
        presentation: NowPlayingLyricsPresentation = .portrait,
        isInterfaceHidden: Bool = false,
        stageActive: Bool = false,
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
        self.stageActive = stageActive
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
                // 纯文本分支与同步歌词同口径：点按/滚动
                // 喂交互回调（收起时恢复控件、重置计时；
                // 滚动节流 0.5 秒一喂，避免每 tick 失效）。
                .onTapGesture { onInterfaceInteraction?() }
                .simultaneousGesture(
                    DragGesture()
                        .onChanged { _ in
                            let now = Date()
                            guard now.timeIntervalSince(
                                lastPlainTextInteractionFeed
                            ) > 0.5 else { return }
                            lastPlainTextInteractionFeed = now
                            onInterfaceInteraction?()
                        }
                        .onEnded { _ in
                            onInterfaceInteraction?()
                        }
                )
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
                settingsSnapshot: melismaSettingsSnapshot,
                onInterfaceInteraction: onInterfaceInteraction,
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

    /// Melisma 有效配置快照（F4-08）：在本页 body 内逐项读取
    /// `MelismaLyricsSurface.update` 实际消费的设置值，@Observable
    /// 据此登记依赖——任一相关设置变化都会重跑本页 body 并生成
    /// 新快照，快照参与 `MelismaLyricsPageContent` 的 Equatable
    /// 比较，变化即放行其 body 重跑、surface 在 updateUIView
    /// 重建 config 立即生效。此前内容视图只把 settings 对象
    /// 透传给 surface、body 不读任何属性，Equatable 又不含
    /// settings，失效链在内容视图处断裂：改字号/字重/模糊/
    /// 辉光/逐字/罗马音/提前量/点按 seek/刷新率都要等切歌
    /// 或界面显隐变化才生效。快照只含 surface 真正消费的
    /// 有效值（派生值取 effective 口径），无关设置变化不
    /// 触发 Melisma 子树重算，逐句高亮的隔离效果不变。
    private var melismaSettingsSnapshot: MelismaSettingsSnapshot {
        MelismaSettingsSnapshot(
            motionProfile: settings.appleMusicLyricsMotionProfile,
            primaryFontSize: settings.effectiveAppleMusicLyricsPrimaryFontSize,
            fontSize: settings.lyricsFontSize,
            fontWeight: settings.lyricsFontWeight,
            blurIntensity: settings.lyricsBlurIntensity,
            distanceBlurScale: settings.lyricsDistanceBlurScale,
            currentLineScale: settings.lyricsCurrentLineScale,
            highlightGradientWidth: settings.lyricsHighlightGradientWidth,
            longSyllableDetectionMode: settings.lyricsLongSyllableDetectionMode,
            glowIntensity: settings.lyricsGlowIntensity,
            glowEnabled: settings.lyricsGlowEnabled,
            translationEnabled: settings.lyricsTranslationEnabled,
            romanizationEnabled: settings.lyricsRomanizationEnabled,
            wordByWord: settings.lyricsWordByWord,
            translationFontScale: settings.lyricsTranslationFontScale,
            translationOpacity: settings.lyricsTranslationOpacity,
            autoFollow: settings.lyricsAutoFollow,
            followDelay: settings.lyricsFollowDelay,
            advanceSyllable: settings.effectiveLyricsAdvanceTime(
                hasSyllableSyncedLyrics: true
            ),
            advancePlain: settings.effectiveLyricsAdvanceTime(
                hasSyllableSyncedLyrics: false
            ),
            scrollHideThreshold: settings.appleMusicLyricsScrollHideThreshold,
            longPressToShare: settings.lyricsLongPressToShare,
            tapToSeek: settings.lyricsTapToSeek,
            refreshRate: effectiveLyricsRefreshRate,
            scenePhase: scenePhase,
            stageEnabled: stageActive,
            obscenityFilter: settings.melismaObscenityFilter,
            importedFontVersion: AppFont.version
        )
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

/// Melisma 有效配置快照（F4-08）：字段与
/// `MelismaLyricsSurface.update` 实际读取的设置一一对应
/// （含派生的有效字号、双口径提前量、有效刷新率与场景
/// 阶段），由 `NowPlayingLyricsPage` 在 body 内逐项读取
/// 生成。快照只承担失效判定：surface 仍读 live settings
/// 重建 config，快照不参与渲染计算。新增 surface 设置
/// 消费点时须同步在此加字段，否则该设置会重蹈失效链
/// 断裂。
private struct MelismaSettingsSnapshot: Equatable {
    let motionProfile: AppleMusicLyricsMotionProfile?
    let primaryFontSize: Double
    let fontSize: Double
    let fontWeight: LyricsFontWeight
    let blurIntensity: Double
    let distanceBlurScale: Double
    let currentLineScale: Double
    let highlightGradientWidth: Double
    let longSyllableDetectionMode: LyricsLongSyllableDetectionMode
    let glowIntensity: Double
    let glowEnabled: Bool
    let translationEnabled: Bool
    let romanizationEnabled: Bool
    let wordByWord: Bool
    let translationFontScale: Double
    let translationOpacity: Double
    let autoFollow: Bool
    let followDelay: Double
    let advanceSyllable: Double
    let advancePlain: Double
    let scrollHideThreshold: Double
    let longPressToShare: Bool
    let tapToSeek: Bool
    let refreshRate: LyricsRefreshRate
    let scenePhase: ScenePhase
    /// 单画布舞台开关：参与 Equatable，切换即重跑
    /// 内容视图在表面/舞台占位间切换。
    let stageEnabled: Bool
    /// 敏感词过滤档位（fix174）：surface 消费，变化即重建 config。
    let obscenityFilter: MelismaObscenityFilterSetting
    /// 导入字体版本（fix174）：字体导入/移除后重建 config，
    /// 使 Melisma 字族映射立即生效。
    let importedFontVersion: Int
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
    /// Melisma 有效配置快照（F4-08）：surface 实际消费的
    /// 设置有效值集合，参与 Equatable 比较。设置变化使
    /// 快照不等 → 本视图 body 重跑 → surface 在
    /// updateUIView 重建 config 立即生效；快照不变时
    /// 逐句高亮仍被隔离、子树不陪跑。
    let settingsSnapshot: MelismaSettingsSnapshot
    /// 歌词滚动活动回调（F4-07）：滚动期间节流喂给
    /// 播放页重置控件收起计时，与显隐信号分开。
    let onInterfaceInteraction: (() -> Void)?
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
              lhs.settingsSnapshot == rhs.settingsSnapshot,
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
            if settingsSnapshot.stageEnabled {
                // 舞台模式：歌词由播放页背景层的
                // MelismaStage 单画布渲染，此处只占位
                // 并上报歌词区帧（舞台 lyricsFrame）。
                Color.clear
                    .preference(
                        key: StageLyricsFrameKey.self,
                        value: StageLyricsFrameValue(
                            frame: proxy.frame(in: .global),
                            horizontalPadding:
                                presentation == .portrait ? 32 : 20
                        )
                    )
                    // 占位不拦截触摸：滚动/点按穿透到
                    // 背景层舞台的歌词视图。
                    .allowsHitTesting(false)
                    .onAppear { onInitialFocusPrepared?() }
            } else {
            MelismaLyricsSurface(
                lines: lyrics,
                player: player,
                settings: settings,
                active: isActive,
                foreground: .white,
                horizontalPadding: presentation == .portrait ? 32 : 20,
                isInterfaceHidden: isInterfaceHidden,
                onInterfaceInteraction: onInterfaceInteraction,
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
        }
        .padding(.horizontal, presentation == .portrait ? -32 : 0)
    }
}
