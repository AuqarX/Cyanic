import SwiftUI
import MelismaControls

#if os(iOS)
import UIKit

// MiniPlayerBar — Cyanic's mini player, written from scratch
// (#115) on the iOS system-native pattern: the bar lives in
// the TabView's bottom accessory, the system supplies the
// liquid-glass capsule, the minimize/inline container
// animation and the zoom transition into Now Playing. Every
// element inside the capsule is a stock SwiftUI component
// (system fonts, SF Symbols, plain buttons); playback data
// comes only from Cyanic's PlayerService.
//
// Landing same-frame guarantee: the inline/expanded layout
// is driven by the accessory's measured width combined with
// the system placement, never by the placement value alone.
// The placement environment flips to `.expanded` measurably
// after the container geometry has settled on dismissal
// (#112 frame measurement: ~767 ms), which is what made the
// artist line and the next button pop in late when content
// was keyed on placement. Width is geometry: the dismissal
// lands in a full-width container, so the expanded content
// is already correct on the landing frame. Content is a
// value-typed, Equatable subview, so unrelated PlayerService
// publications cannot re-run the bar's layout mid-morph.
//
// #116 sizing followed the user's Apple Music reference
// images; #118 redoes the proportions per the user's
// 2026-12-16 instruction: every element sits vertically
// centered in the capsule at roughly 3/5 of the bar
// height. Expanded: artwork 34 pt in a ~56 pt bar with a
// 17 pt leading inset, title 14 pt over artist 12 pt
// in the same color and weight, 18 pt control glyphs in
// 34 pt-tall frames. Inline: artwork 32 pt, title 13 pt
// over artist 11 pt, 18 pt play glyph. (#119 sets the
// type and glyph sizes to the user's exact values,
// down from #118's 15/13, 14/12 and 20 pt glyphs.)
// Title and artist
// form one text-block view unit whose two lines are
// always laid out together in both forms, so landing
// never inserts the artist late.
//
// #118 supplement (2026-12-16): long titles/artists use
// the LoopMarqueeText marquee — both edges fade, the
// text dwells ~3 s then scrolls left in a loop, short
// text stays static, Reduce Motion truncates. The
// marquee freezes while Now Playing is presenting and
// for a short landing window after dismissal, so the
// morph and landing frames stay static; changing track
// resets the scroll.

struct MiniPlayerBar: View {
    // 直读 @Observable 的 PlayerService（#139 批 4）：
    // 按读追踪，迷你栏只读
    // currentTrack/isPlaying/isBuffering/showNowPlaying，
    // progress（约 2Hz）与歌词高亮等未读属性变化不
    // 触发本 body 重算（内容层另有 Equatable 兜底）。
    private var player: PlayerService { PlayerService.shared }
    @Environment(AppSettings.self) private var settings

    let artworkTransitionID: String
    let artworkTransitionNamespace: Namespace.ID
    /// Foreground ink for text and control glyphs. The
    /// accessory layer passes an explicit black/white when
    /// the profile page's immersive backdrop is active
    /// (#125), so the bar stays readable over bright
    /// artwork in dark mode; `.primary` keeps the system
    /// scheme-adaptive behaviour everywhere else.
    var ink: Color = .primary
    let onExpand: () -> Void

    var body: some View {
        if let track = player.currentTrack {
            MiniPlayerBarContent(
                ink: ink,
                title: track.name,
                artist: track.artistNames,
                artworkURL: track.album.picUrl?.resizedImageURL(128),
                isPlaying: player.isPlaying,
                isBuffering: player.isBuffering,
                isPresenting: player.showNowPlaying,
                shuffleEnabled: player.shuffleEnabled,
                repeatMode: player.repeatMode,
                resetToken: track.playbackKey,
                artworkTransitionID: artworkTransitionID,
                artworkTransitionNamespace: artworkTransitionNamespace,
                melismaControls: MelismaMiniControlsConfig(
                    enabled: settings.melismaControlsEnabled,
                    haptics: settings.melismaControlHaptics,
                    springDuration: settings.melismaControlSpringDuration,
                    springBounce: settings.melismaControlSpringBounce
                ),
                onExpand: onExpand,
                onTogglePlayPause: { player.togglePlayPause() },
                onNext: { player.next() },
                onPrevious: { player.previous() },
                onToggleShuffle: { player.toggleShuffle() },
                onCycleRepeat: { player.cycleRepeatMode() }
            )
            .equatable()
        } else {
            MiniPlayerEmptyBarContent(ink: ink)
        }
    }
}

/// 空态迷你栏（2026-12-29 全局常驻）：没有当前
/// 歌曲时底栏 accessory / iPad 悬浮胶囊 / 侧栏迷你
/// 条同样在场，封面位置是圆角浅底 + 音符占位，
/// 标题「未在播放」；播放/下一首与其余传输按钮按
/// 原布局与尺寸置灰、不接收点击（无曲目可操
/// 作）。整条不挂展开入口与缩放手势：空态没有
/// 可展示的播放页，也不登记 zoom 源，点按不
/// 展开，不会出现空播放页或缺失源的转场。
private struct MiniPlayerEmptyBarContent: View {
    let ink: Color

    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @State private var measuredWidth: CGFloat = 0

    /// 与 MiniPlayerBarContent 同口径的形态判定：
    /// inline 只在系统报 inline 且容器确实窄时成立。
    private var isInline: Bool {
        placement == .inline && measuredWidth > 0 && measuredWidth < 300
    }

    private var isSidebarForm: Bool {
        placement == nil
    }

    private var isPadWideLayout: Bool {
        UIDevice.current.userInterfaceIdiom == .pad && !isInline && measuredWidth >= 460
    }

    private var artworkSize: CGFloat {
        if isPadWideLayout { return 44 }
        if isInline { return 32 }
        return isSidebarForm ? 32 : 34
    }

    private var titleFontSize: CGFloat {
        if isPadWideLayout { return 15 }
        if isInline { return 13 }
        return isSidebarForm ? 13 : 14
    }

    private var playButtonWidth: CGFloat {
        if isPadWideLayout { return 44 }
        return isSidebarForm ? 32 : 34
    }

    private var nextButtonWidth: CGFloat {
        if isPadWideLayout { return 40 }
        return isSidebarForm ? 34 : 38
    }

    private var controlButtonHeight: CGFloat {
        if isPadWideLayout { return 44 }
        if isInline { return 32 }
        return isSidebarForm ? 32 : 34
    }

    private var leadingInset: CGFloat {
        if isPadWideLayout { return measuredWidth < 900 ? 24 : 40 }
        if isInline { return 14 }
        return isSidebarForm ? 12 : 17
    }

    /// 空态只需一个轻弱的说明，用中文源字符串
    /// （en.lproj 已收录「未在播放」= Not Playing）。
    private var emptyTitle: String {
        String(localized: "未在播放")
    }

    var body: some View {
        Group {
            if isPadWideLayout {
                HStack(alignment: .center, spacing: 16) {
                    HStack(alignment: .center, spacing: 4) {
                        disabledGlyph("shuffle", size: 13)
                            .frame(width: 30, height: controlButtonHeight)
                        disabledGlyph("backward.fill", size: 18)
                            .frame(width: nextButtonWidth, height: controlButtonHeight)
                        disabledGlyph("play.fill", size: 18)
                            .frame(width: playButtonWidth, height: controlButtonHeight)
                        disabledGlyph("forward.fill", size: 18)
                            .frame(width: nextButtonWidth, height: controlButtonHeight)
                        disabledGlyph("repeat", size: 13)
                            .frame(width: 30, height: controlButtonHeight)
                    }

                    Spacer(minLength: 12)

                    labelBlock
                        .frame(maxWidth: 320, alignment: .leading)
                        .layoutPriority(1)

                    Spacer(minLength: 12)
                }
            } else {
                HStack(alignment: .center, spacing: isInline ? 8 : 10) {
                    labelBlock
                    disabledGlyph("play.fill", size: 18)
                        .frame(width: playButtonWidth, height: controlButtonHeight)
                    if !isInline {
                        disabledGlyph("forward.fill", size: 18)
                            .frame(width: nextButtonWidth, height: controlButtonHeight)
                    }
                }
            }
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, isPadWideLayout ? (measuredWidth < 900 ? 24 : 40) : (isInline ? 10 : (isSidebarForm ? 12 : 14)))
        .padding(.vertical, isInline ? 4 : 6)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            measuredWidth = width
        }
        // 空态无操作：整条只读，不挂按钮/手势，
        // 点击不展开播放页也不触发任何播放动作。
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: emptyTitle))
    }

    private var labelBlock: some View {
        HStack(spacing: 10) {
            artworkPlaceholder
            Text(verbatim: emptyTitle)
                .font(AppFont.font(size: titleFontSize, weight: .semibold))
                .foregroundStyle(ink.opacity(0.55))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var artworkPlaceholder: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
            .fill(ink.opacity(0.1))
            .frame(width: artworkSize, height: artworkSize)
            .overlay {
                Image(systemName: "music.note")
                    .font(.system(size: artworkSize * 0.45, weight: .semibold))
                    .foregroundStyle(ink.opacity(0.42))
            }
            .accessibilityHidden(true)
    }

    private func disabledGlyph(_ name: String, size: CGFloat) -> some View {
        Image(systemName: name)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(ink.opacity(0.28))
    }
}

/// 迷你栏 Melisma 控件配置快照（Equatable 失效判定用）：
/// 父级读设置生成，内容层据此决定经典字形或弹簧控件。
struct MelismaMiniControlsConfig: Equatable {
    let enabled: Bool
    let haptics: MelismaControlHaptics
    let springDuration: Double
    let springBounce: Double
}

private struct MiniPlayerBarContent: View, Equatable {
    var fontVersion: Int = AppFont.version
    let ink: Color
    let title: String
    let artist: String
    let artworkURL: URL?
    let isPlaying: Bool
    let isBuffering: Bool
    /// Whether Now Playing is presented; drives the
    /// marquee freeze during the morph.
    let isPresenting: Bool
    let shuffleEnabled: Bool
    let repeatMode: RepeatMode
    /// Per-track token; changing track resets the
    /// marquee scroll to its dwell start.
    let resetToken: String?
    let artworkTransitionID: String
    let artworkTransitionNamespace: Namespace.ID
    let melismaControls: MelismaMiniControlsConfig
    let onExpand: () -> Void
    let onTogglePlayPause: () -> Void
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onToggleShuffle: () -> Void
    let onCycleRepeat: () -> Void

    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Last laid-out width of the bar. Zero until the first
    /// layout pass; treated as expanded so a cold start never
    /// flashes the inline form. The value survives the Now
    /// Playing presentation, so on dismissal the bar already
    /// knows it is full-width before the landing frame.
    @State private var measuredWidth: CGFloat = 0
    /// Live horizontal offset of the bar content while a
    /// swipe-to-skip drag is in flight. Follows the finger
    /// with rubber-band damping, springs back when the
    /// drag ends below the skip threshold, and springs
    /// the incoming track's content in after a skip.
    @State private var dragOffset: CGFloat = 0
    /// Tap-suppression deadline for the bar's buttons.
    /// The swipe gesture runs simultaneously with the
    /// buttons, and a drag can stay inside the wide
    /// expand button's bounds, so without this the
    /// button's action still fires on release and one
    /// drag would trigger two actions. Drags past their
    /// threshold (horizontal skip, vertical up/down)
    /// push this deadline forward; button actions check
    /// it and stay silent until it passes, leaving the
    /// gesture's onEnded as the single action source.
    /// Taps and sub-threshold drift never set it, so
    /// they still expand through the button.
    @State private var suppressTapUntil: Date = .distantPast
    /// Keeps the marquee frozen briefly after dismissal
    /// so the landing frame and the settle right after it
    /// render statically; released on a timer unless a
    /// new presentation supersedes it.
    @State private var landingFrozen = false
    /// iPad 迷你栏 ••• 菜单的 sheet 呈现（与播放页同一菜单）。
    @State private var moreSheet: NowPlayingMoreMenuContent.Sheet?
    /// iPad 迷你栏歌词/队列原地大弹窗（2026-12-31）：
    /// 点击直接展开简易小页面，不展开播放页、
    /// 迷你栏不隐藏，关闭回原页、播放不断。
    @State private var utilitySheet: MiniUtilitySheet?

    private enum MiniUtilitySheet: String, Identifiable {
        case lyrics
        case queue
        var id: String { rawValue }
    }
    @State private var freezeGeneration = 0
    /// ••• Menu 延后首帧后挂（scene-create 看门狗修）：
    /// Menu.body 是 .ips 465 首帧 metadata 深解码的
    /// 直接触发点；首帧前只出同尺寸裸字形占位，
    /// 首页首帧落定后换真 Menu，点按语义不变。
    @State private var moreMenuReady = false

    static func == (lhs: MiniPlayerBarContent, rhs: MiniPlayerBarContent) -> Bool {
        lhs.fontVersion == rhs.fontVersion
            && lhs.ink == rhs.ink
            && lhs.title == rhs.title
            && lhs.artist == rhs.artist
            && lhs.artworkURL == rhs.artworkURL
            && lhs.isPlaying == rhs.isPlaying
            && lhs.isBuffering == rhs.isBuffering
            && lhs.isPresenting == rhs.isPresenting
            && lhs.shuffleEnabled == rhs.shuffleEnabled
            && lhs.repeatMode == rhs.repeatMode
            && lhs.resetToken == rhs.resetToken
            && lhs.artworkTransitionID == rhs.artworkTransitionID
            && lhs.melismaControls == rhs.melismaControls
    }

    /// The marquee scrolls only at rest: frozen while
    /// Now Playing is presenting (the morph window) and
    /// through the landing window after dismissal.
    private var marqueeFrozen: Bool {
        isPresenting || landingFrozen
    }

    /// Inline (minimized tab bar) form only when the system
    /// reports the inline placement AND the container is
    /// actually narrow. On dismissal the container is full
    /// width while placement still reads `.inline` for a
    /// while, so the expanded content wins immediately.
    /// Outside an accessory (iPad sidebar) placement is nil
    /// and the expanded form always applies.
    private var isInline: Bool {
        placement == .inline && measuredWidth > 0 && measuredWidth < 300
    }

    // MARK: - Element proportions (#118)

    /// The iPad sidebar is outside the bottom accessory, so
    /// placement is nil there. Its 232 pt column takes the
    /// same 3/5 proportions at slightly smaller sizes; the
    /// phone accessory forms use the sizes below.
    private var isSidebarForm: Bool {
        placement == nil
    }

    /// Artwork height is about 3/5 of the bar height
    /// (expanded bar ~56 pt → 34 pt; inline ~48 pt → 32 pt,
    /// close to the expanded size as instructed).
    private var artworkSize: CGFloat {
        if isPadWideLayout { return 44 }
        if isInline { return 32 }
        return isSidebarForm ? 32 : 34
    }

    private var artworkTextSpacing: CGFloat {
        10
    }

    /// Title and artist share one typeface, weight and
    /// color; only the size differs. The two lines plus
    /// their 1 pt spacing stay vertically centered as
    /// one block (#119 exact sizes: expanded 14/12 →
    /// ~33 pt of the ~56 pt bar; inline and sidebar
    /// 13/11).
    private var titleFontSize: CGFloat {
        if isPadWideLayout { return 15 }
        if isInline { return 13 }
        return isSidebarForm ? 13 : 14
    }

    private var artistFontSize: CGFloat {
        if isPadWideLayout { return 13 }
        if isInline { return 11 }
        return isSidebarForm ? 11 : 12
    }

    private var titleFont: Font {
        AppFont.font(size: titleFontSize, weight: .semibold)
    }

    private var artistFont: Font {
        AppFont.font(size: artistFontSize, weight: .regular)
    }

    /// Measurement fonts for the marquee, matching the
    /// SwiftUI fonts above in size and weight.
    private var titleUIFont: UIFont {
        AppFont.uiFont(size: titleFontSize, weight: .semibold)
    }

    private var artistUIFont: UIFont {
        AppFont.uiFont(size: artistFontSize, weight: .regular)
    }

    /// Control glyphs are 18 pt in every form (#119),
    /// well clear of the capsule's top and bottom edges;
    /// the button frames keep their 3/5-height touch
    /// targets around the smaller glyphs.
    private var controlGlyphFont: Font {
        // SF Symbol glyphs keep the system font; imported
        // text fonts must not restyle control icons.
        // iPad 宽栏上一首/下一首略放大，播放键再大一档，
        // 随机/循环反之缩小（2026-12-25 参考 Apple Music）。
        .system(size: isPadWideLayout ? 21 : 18, weight: .semibold)
    }

    private var playGlyphFont: Font {
        .system(size: isPadWideLayout ? 26 : 18, weight: .semibold)
    }

    private var playButtonWidth: CGFloat {
        if isPadWideLayout { return 44 }
        return isSidebarForm ? 32 : 34
    }

    private var nextButtonWidth: CGFloat {
        if isPadWideLayout { return 40 }
        return isSidebarForm ? 34 : 38
    }

    private var controlButtonHeight: CGFloat {
        if isPadWideLayout { return 44 }
        if isInline { return 32 }
        return isSidebarForm ? 32 : 34
    }

    /// Leading inset keeps the artwork clear of the
    /// capsule's left edge.
    private var leadingInset: CGFloat {
        // iPad 宽栏元素往中间集中：两端内缩加大。
        if isPadWideLayout { return measuredWidth < 900 ? 24 : 40 }
        if isInline { return 14 }
        return isSidebarForm ? 12 : 17
    }

    private var isPadWideLayout: Bool {
        UIDevice.current.userInterfaceIdiom == .pad && !isInline && measuredWidth >= 460
    }

    var body: some View {
        Group {
            if isPadWideLayout {
                HStack(alignment: .center, spacing: 16) {
                    HStack(alignment: .center, spacing: 4) {
                        shuffleButton
                        previousButton
                        playPauseButton
                        nextButton
                        repeatButton
                    }

                    Spacer(minLength: 12)

                    expandButton
                        .frame(maxWidth: 320, alignment: .leading)
                        .layoutPriority(1)

                    Spacer(minLength: 12)

                    HStack(alignment: .center, spacing: 8) {
                        moreMenuButton
                        accessoryUtilityButton(icon: "quote.bubble", label: "歌词") {
                            utilitySheet = .lyrics
                        }
                        accessoryUtilityButton(icon: "list.bullet", label: "播放队列") {
                            utilitySheet = .queue
                        }
                    }
                }
            } else {
                HStack(alignment: .center, spacing: isInline ? 8 : 10) {
                    expandButton
                    playPauseButton
                    if !isInline {
                        nextButton
                    }
                }
            }
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, isPadWideLayout ? (measuredWidth < 900 ? 24 : 40) : (isInline ? 10 : (isSidebarForm ? 12 : 14)))
        .padding(.vertical, isInline ? 4 : 6)
        // 胶囊底由系统供给：iPhone 系统 accessory
        // 胶囊；iPad overlay 系统 glassEffect 胶囊。
        // 栏内不自绘底。
        .offset(x: dragOffset)
        .frame(maxWidth: .infinity)
        .contentShape(.rect)
        .matchedTransitionSource(
            id: artworkTransitionID,
            in: artworkTransitionNamespace
        )
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            measuredWidth = width
        }
        // 横滑/上滑走 UIKit pan 识别器（cancelsTouchesInView
        // =false）：SwiftUI DragGesture 识别时会 cancel 掉
        // Melisma 按钮 UIView 的 touches，点按略带漂移
        // （≥12pt）即被取消、动作不提交。UIKit pan 只
        // 观察不取消，按钮 touchesEnded 照常送达，滑动
        // 与点按的互斥继续由 suppressTapUntil 保证。
        .background(
            MiniSwipePanInstaller(
                isEnabled: !isPresenting,
                onChanged: { handleSwipeChanged($0) },
                onEnded: { handleSwipeEnded($0) },
                onCancelled: { handleSwipeCancelled() }
            )
        )
        .onChange(of: isPresenting) { _, presenting in
            if presenting {
                landingFrozen = false
            } else {
                landingFrozen = true
                freezeGeneration += 1
                let generation = freezeGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    if generation == freezeGeneration {
                        landingFrozen = false
                    }
                }
            }
        }
        .accessibilityActions {
            Button(L10n.string("ui.player.previous")) { onPrevious() }
            Button(L10n.string("ui.player.next")) { onNext() }
        }
        .sheet(item: $moreSheet) { sheet in
            miniMoreSheetContent(sheet)
        }
        .sheet(item: $utilitySheet) { sheet in
            miniUtilitySheetContent(sheet)
        }
    }

    /// iPad 迷你栏 •••：直接展开与播放页同一菜单，
    /// 不展开播放页；sheet 项由迷你栏宿主呈现。
    @ViewBuilder
    private var moreMenuButton: some View {
        if moreMenuReady {
            Menu {
                if let track = PlayerService.shared.currentTrack {
                    NowPlayingMoreMenuContent(track: track) { sheet in
                        moreSheet = sheet
                    }
                }
            } label: {
                moreMenuLabel
            }
            .buttonStyle(.plain)
            .accessibilityLabel("更多")
        } else {
            // 首帧前占位：同字形同尺寸，不求值 Menu 类型。
            moreMenuLabel
                .accessibilityLabel("更多")
                .task {
                    await StartupTiming.waitForFirstFrame()
                    moreMenuReady = true
                }
        }
    }

    private var moreMenuLabel: some View {
        Image(systemName: "ellipsis")
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(ink.opacity(0.82))
            .frame(width: 36, height: controlButtonHeight)
            .contentShape(.circle)
    }

    @ViewBuilder
    private func miniMoreSheetContent(
        _ sheet: NowPlayingMoreMenuContent.Sheet
    ) -> some View {
        if let track = PlayerService.shared.currentTrack {
            switch sheet {
            case .addToPlaylist:
                AddToPlaylistSheet(track: track)
            case .lyricPoster:
                LyricPosterSheet(
                    track: track,
                    lyrics: PlayerService.shared.lyricsStore.lyrics,
                    currentTime: PlayerService.shared.karaokeTime
                )
            case .lyricsOptions:
                LyricPresentationSheet()
            case .playbackSettings:
                PlaybackSettingsSheet()
            case .downloads:
                DownloadOptionsSheet(tracks: [track])
            }
        } else {
            EmptyView()
        }
    }

    // MARK: - Elements

    /// Runs a button action unless a horizontal swipe
    /// is in flight or just ended (see suppressTapUntil).
    private func guardedTap(_ action: () -> Void) {
        guard Date() >= suppressTapUntil else { return }
        action()
    }

    private var expandButton: some View {
        Button { guardedTap(onExpand) } label: {
            HStack(spacing: artworkTextSpacing) {
                artwork
                textBlock
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: artist))
    }

    private var artwork: some View {
        CachedAsyncImage(url: artworkURL, animated: false, maxPixelSize: 128)
            .aspectRatio(1, contentMode: .fit)
            .frame(width: artworkSize, height: artworkSize)
            .clipShape(.rect(cornerRadius: Theme.Radius.small))
            .accessibilityHidden(true)
    }

    /// Title and artist are one display unit: both lines are
    /// always present and laid out in the same pass in the
    /// expanded and inline forms, with no conditional split
    /// that could let the artist appear a frame later.
    private var textBlock: some View {
        MiniPlayerTextBlock(
            color: ink,
            title: title,
            artist: artist,
            titleFont: titleFont,
            artistFont: artistFont,
            titleUIFont: titleUIFont,
            artistUIFont: artistUIFont,
            frozen: marqueeFrozen,
            resetToken: resetToken
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// F5-05：缓冲期保留暂停入口——按钮恒可点，
    /// 不再整键替换为不可点的 ProgressView。
    /// 加载转圈徽标已按用户定版（2026-12-19）整删，
    /// 缓冲状态只保留无障碍标签的「，正在缓冲」后缀。
    /// Melisma 弹簧控件开启时换形变按钮（命中框与
    /// 18pt 字形舞台不变）。
    @ViewBuilder
    private var playPauseButton: some View {
        if melismaControls.enabled {
            PlayPauseButton(
                isPlaying: isPlaying,
                configuration: melismaPlayConfiguration
            ) {
                guardedTap(onTogglePlayPause)
            }
            .frame(width: playButtonWidth, height: controlButtonHeight)
        } else {
            classicPlayPauseButton
        }
    }

    /// 命中方框取外框长边：播放/下一首外框宽高不一，
    /// 方框不小于外框任一边，命中区不缩水；字形舞台
    /// 18/30 不变。缓冲时无障碍标签带「，正在缓冲」
    /// 后缀，与经典版一致。
    private var melismaPlayConfiguration: ControlConfiguration {
        MelismaTransport.configuration(
            haptics: melismaControls.haptics,
            springDuration: melismaControls.springDuration,
            springBounce: melismaControls.springBounce,
            tint: ink,
            hitSize: max(playButtonWidth, controlButtonHeight),
            playSymbolSize: isPadWideLayout ? 26 : 18,
            skipSymbolSize: isPadWideLayout ? 35 : 30,
            playAccessibilityLabel: isBuffering
                ? L10n.string("ui.common.play") + "，正在缓冲"
                : nil,
            pauseAccessibilityLabel: isBuffering
                ? L10n.string("ui.player.pause") + "，正在缓冲"
                : nil
        )
    }

    private var melismaPreviousConfiguration: ControlConfiguration {
        MelismaTransport.configuration(
            haptics: melismaControls.haptics,
            springDuration: melismaControls.springDuration,
            springBounce: melismaControls.springBounce,
            tint: ink,
            hitSize: max(nextButtonWidth, controlButtonHeight),
            playSymbolSize: isPadWideLayout ? 26 : 18,
            skipSymbolSize: isPadWideLayout ? 35 : 30
        )
    }

    private var melismaNextConfiguration: ControlConfiguration {
        MelismaTransport.configuration(
            haptics: melismaControls.haptics,
            springDuration: melismaControls.springDuration,
            springBounce: melismaControls.springBounce,
            tint: ink,
            hitSize: max(nextButtonWidth, controlButtonHeight),
            playSymbolSize: isPadWideLayout ? 26 : 18,
            skipSymbolSize: isPadWideLayout ? 35 : 30
        )
    }

    private var classicPlayPauseButton: some View {
        Button { Haptics.tap(); guardedTap(onTogglePlayPause) } label: {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .font(playGlyphFont)
                .foregroundStyle(ink)
                .contentTransition(
                    reduceMotion
                        ? .identity
                        : .symbolEffect(
                            .replace.downUp.wholeSymbol,
                            options: .speed(1.6)
                        )
                )
                .frame(width: playButtonWidth, height: controlButtonHeight)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            Text(
                verbatim: isBuffering
                    ? L10n.string(isPlaying ? "ui.player.pause" : "ui.common.play") + "，正在缓冲"
                    : L10n.string(isPlaying ? "ui.player.pause" : "ui.common.play")
            )
        )
    }

    @ViewBuilder
    private var previousButton: some View {
        if melismaControls.enabled {
            SkipButton(
                direction: .previous,
                configuration: melismaPreviousConfiguration
            ) {
                guardedTap(onPrevious)
            }
            .frame(width: nextButtonWidth, height: controlButtonHeight)
        } else {
            Button { Haptics.tap(); guardedTap(onPrevious) } label: {
                Image(systemName: "backward.fill")
                    .font(controlGlyphFont)
                    .foregroundStyle(ink)
                    .frame(width: nextButtonWidth, height: controlButtonHeight)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: L10n.string("ui.player.previous")))
        }
    }

    private var shuffleButton: some View {
        Button { Haptics.tap(); guardedTap(onToggleShuffle) } label: {
            Image(systemName: "shuffle")
                .font(.system(size: isPadWideLayout ? 13 : 15, weight: .semibold))
                .foregroundStyle(shuffleEnabled ? Theme.accent : ink.opacity(0.68))
                .frame(width: isPadWideLayout ? 26 : 30, height: controlButtonHeight)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("随机播放")
    }

    private var repeatButton: some View {
        Button { Haptics.tap(); guardedTap(onCycleRepeat) } label: {
            Image(systemName: repeatMode == .one ? "repeat.1" : "repeat")
                .font(.system(size: isPadWideLayout ? 13 : 15, weight: .semibold))
                .foregroundStyle(repeatMode != .off ? Theme.accent : ink.opacity(0.68))
                .frame(width: isPadWideLayout ? 26 : 30, height: controlButtonHeight)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("循环模式")
    }

    @ViewBuilder
    private func miniUtilitySheetContent(
        _ sheet: MiniUtilitySheet
    ) -> some View {
        switch sheet {
        case .lyrics:
            LyricsPanel(panelWidth: 560) { utilitySheet = nil }
                .environment(PlayerService.shared)
                .frame(minHeight: 640)
                .presentationDetents([.large])
        case .queue:
            QueuePanel(panelWidth: 560) { utilitySheet = nil }
                .frame(minHeight: 640)
                .presentationDetents([.large])
        }
    }

    private func accessoryUtilityButton(
        icon: String, label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button { Haptics.tap(); guardedTap(action) } label: {
            Image(systemName: icon)
                .font(.system(size: isPadWideLayout ? 17 : 16, weight: .semibold))
                .foregroundStyle(ink.opacity(0.82))
                .frame(width: isPadWideLayout ? 36 : 32, height: controlButtonHeight)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private var nextButton: some View {
        if melismaControls.enabled {
            SkipButton(
                direction: .next,
                configuration: melismaNextConfiguration
            ) {
                guardedTap(onNext)
            }
            .frame(width: nextButtonWidth, height: controlButtonHeight)
        } else {
            Button { Haptics.tap(); guardedTap(onNext) } label: {
                Image(systemName: "forward.fill")
                    .font(controlGlyphFont)
                    .foregroundStyle(ink)
                    .frame(width: nextButtonWidth, height: controlButtonHeight)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: L10n.string("ui.player.next")))
        }
    }

    // MARK: - Gestures

    /// Bar gestures in both forms, arbitrated by the
    /// dominant axis at release so one drag can never
    /// trigger two actions:
    ///
    /// - Horizontal-dominant: swipe-to-skip, matching the
    ///   system mini player. The content follows the
    ///   finger with rubber-band damping, a drag past
    ///   56 pt skips and the incoming track springs in
    ///   from the swipe side, a shorter drag springs
    ///   back. Skipping only changes the track; it never
    ///   expands Now Playing.
    /// - Vertical-dominant upward past 24 pt: expands Now
    ///   Playing through the same action as a tap
    ///   (F5-01). 24 pt is about half the expanded bar
    ///   height: a deliberate up-swipe crosses it before
    ///   the finger leaves the button, while tap drift
    ///   stays under the 12 pt minimum distance and
    ///   never reaches this gesture. The content does
    ///   not follow the finger vertically; the system
    ///   zoom morph owns the motion, so landing geometry
    ///   is untouched.
    /// - Vertical-dominant downward past 24 pt: no action
    ///   (the bar defines no down-swipe), but the drag is
    ///   not a tap, so the buttons' tap actions stay
    ///   suppressed and the release cannot expand.
    /// - Sub-threshold drags in any direction keep plain
    ///   tap semantics: the expand button fires on a
    ///   touch-up inside its bounds.
    ///
    /// Drags past their threshold suppress the buttons'
    /// tap actions while dragging and briefly after
    /// release (suppressTapUntil), so the release that
    /// ends a swipe can never also fire a button; the
    /// up-swipe's expand therefore fires exactly once,
    /// from onEnded, even when the finger releases
    /// inside the button.
    /// UIKit pan 的 changed 回调（识别器见
    /// MiniSwipePanInstaller；pan 在约 10pt 位移后
    /// began，与旧 DragGesture 的 12pt 口径等价）。
    private func handleSwipeChanged(_ translation: CGSize) {
        let width = translation.width
        let height = translation.height
        // 12pt 内仍是点按漂移（与旧 DragGesture 的
        // minimumDistance 同口径）：不抑制、不偏移，
        // 松手由按钮 touchesEnded 正常提交。
        guard max(abs(width), abs(height)) > 12 else {
            suppressTapUntil = .distantPast
            dragOffset = 0
            return
        }
        let horizontalDominant = abs(width) > abs(height)
        if horizontalDominant || abs(height) > 24 {
            // Far deadline while the drag is live:
            // onChanged stops firing when the finger
            // holds still, and the release ending a
            // held swipe must stay suppressed even
            // if the button's action resolves before
            // onEnded. onEnded narrows this to the
            // short post-release window; the bound
            // self-heals if onEnded is ever missed.
            // A vertical drag past 24 pt is no
            // longer a tap in either direction, so
            // it suppresses the same way; onEnded
            // decides expand (up) vs nothing (down).
            suppressTapUntil = Date().addingTimeInterval(10)
        } else {
            // Sub-threshold vertical drift is still
            // tap-like: clear any far deadline an
            // earlier phase of this same drag set,
            // so the touch-up can still fire the
            // button as a tap.
            suppressTapUntil = .distantPast
        }
        guard !reduceMotion else { return }
        guard horizontalDominant else {
            dragOffset = 0
            return
        }
        dragOffset = rubberBanded(width)
    }

    /// pan 被系统取消：不切歌不展开，只回位
    /// （旧 DragGesture 取消不触发 onEnded）。
    private func handleSwipeCancelled() {
        suppressTapUntil = .distantPast
        springBackToRest()
    }

    /// UIKit pan 的 ended 回调：与旧 DragGesture
    /// onEnded 同口径判定。
    private func handleSwipeEnded(_ translation: CGSize) {
        let width = translation.width
        let height = translation.height
        // 12pt 内松手是点按：不抑制，按钮照常提交。
        guard max(abs(width), abs(height)) > 12 else {
            suppressTapUntil = .distantPast
            springBackToRest()
            return
        }
        if abs(width) > abs(height) {
            suppressTapUntil = Date().addingTimeInterval(0.45)
            guard abs(width) > 56 else {
                springBackToRest()
                return
            }
            if width < 0 {
                onNext()
            } else {
                onPrevious()
            }
            springInFromSwipeSide(width < 0 ? 1 : -1)
            return
        }
        // Vertical-dominant: up past the threshold
        // expands through the tap's own action;
        // down past it does nothing. Both suppress
        // the button tap so the release fires at
        // most one action.
        if height < -24 {
            suppressTapUntil = Date().addingTimeInterval(0.45)
            springBackToRest()
            onExpand()
            return
        }
        if height > 24 {
            suppressTapUntil = Date().addingTimeInterval(0.45)
            springBackToRest()
            return
        }
        suppressTapUntil = .distantPast
        springBackToRest()
    }

    /// Damps the drag so the content trails the finger
    /// elastically instead of tracking it one-to-one.
    private func rubberBanded(_ translation: CGFloat) -> CGFloat {
        let limit: CGFloat = 72
        let magnitude = abs(translation)
        let damped = limit * magnitude / (magnitude + limit)
        return translation < 0 ? -damped : damped
    }

    private func springBackToRest() {
        guard !reduceMotion else {
            dragOffset = 0
            return
        }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
            dragOffset = 0
        }
    }

    /// After a skip, the new track's content starts
    /// displaced toward the swipe side and springs to
    /// rest with a slight elastic overshoot.
    private func springInFromSwipeSide(_ direction: CGFloat) {
        guard !reduceMotion else {
            dragOffset = 0
            return
        }
        dragOffset = direction * 28
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.65)) {
                dragOffset = 0
            }
        }
    }
}

/// Single text display layer for the bar: title over
/// artist, built as one view unit with no conditional
/// rendering, so the two lines are measured and drawn
/// together on every frame. Each line is a marquee:
/// overflowing text fades at both edges and scrolls
/// horizontally after a short dwell, short text stays
/// static, and Reduce Motion truncates statically.
/// Both lines freeze together during the morph and the
/// landing window.
private struct MiniPlayerTextBlock: View {
    let color: Color
    let title: String
    let artist: String
    let titleFont: Font
    let artistFont: Font
    let titleUIFont: UIFont
    let artistUIFont: UIFont
    let frozen: Bool
    let resetToken: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            LoopMarqueeText(
                text: title,
                font: titleFont,
                uiFont: titleUIFont,
                color: color,
                frozen: frozen,
                resetToken: resetToken
            )

            LoopMarqueeText(
                text: artist,
                font: artistFont,
                uiFont: artistUIFont,
                color: color,
                frozen: frozen,
                resetToken: resetToken
            )
        }
    }
}

/// 迷你栏横滑/上滑的 UIKit pan 安装器：识别器挂
/// window（与左边缘收回安装器同口径，#108），
/// cancelsTouchesInView=false、双 delays=false，
/// 只观察不取消——Melisma 按钮 UIView 的
/// touchesEnded 照常送达（SwiftUI DragGesture 识别
/// 时会 cancel touches，点按略带漂移即失灵）。
/// shouldReceive 按本栏在 window 中的帧过滤，只接
/// 起手落在本栏内的触摸；与系统及其他识别器同时
/// 识别，滑动/点按互斥由 suppressTapUntil 保证。
private struct MiniSwipePanInstaller: UIViewRepresentable {
    var isEnabled: Bool
    var onChanged: (CGSize) -> Void
    var onEnded: (CGSize) -> Void
    var onCancelled: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> InstallerView {
        let view = InstallerView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        let coordinator = context.coordinator
        coordinator.installerView = view
        view.onWindowAttach = { [weak coordinator] in
            coordinator?.installIfNeeded()
        }
        return view
    }

    func updateUIView(_ uiView: InstallerView, context: Context) {
        context.coordinator.isEnabled = isEnabled
        context.coordinator.onChanged = onChanged
        context.coordinator.onEnded = onEnded
        context.coordinator.onCancelled = onCancelled
        context.coordinator.installIfNeeded()
    }

    static func dismantleUIView(_ uiView: InstallerView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    final class InstallerView: UIView {
        var onWindowAttach: (() -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                onWindowAttach?()
            }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isEnabled = true
        var onChanged: ((CGSize) -> Void)?
        var onEnded: ((CGSize) -> Void)?
        var onCancelled: (() -> Void)?
        weak var installerView: InstallerView?
        private weak var recognizer: UIPanGestureRecognizer?
        private weak var hostView: UIView?

        func installIfNeeded() {
            guard let installerView, let window = installerView.window else { return }
            // 识别器挂 window（与左边缘收回安装器同
            // 口径，#108）：background 分支容器不是内
            // 容祖先，挂它收不到栏内触摸。window 挂载
            // 后以 shouldReceive 的栏帧过滤限定作用域。
            if hostView === window, recognizer != nil { return }
            uninstall()
            let pan = UIPanGestureRecognizer(
                target: self,
                action: #selector(handlePan(_:))
            )
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = false
            pan.delaysTouchesBegan = false
            pan.delaysTouchesEnded = false
            pan.delegate = self
            window.addGestureRecognizer(pan)
            recognizer = pan
            hostView = window
        }

        func uninstall() {
            if let recognizer, let hostView {
                hostView.removeGestureRecognizer(recognizer)
            }
            recognizer = nil
            hostView = nil
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            guard let installerView else { return }
            let referenceView = installerView.window ?? installerView
            let translation = pan.translation(in: referenceView)
            let size = CGSize(width: translation.x, height: translation.y)
            switch pan.state {
            case .began, .changed:
                onChanged?(size)
            case .ended:
                onEnded?(size)
            case .cancelled, .failed:
                onCancelled?()
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(
            _ gestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // 播放页/sheet 呈现期间不开始：呈现层盖住
            // 迷你栏后，底部带横滑（如拖音量）不得
            // 误触发切歌（与左边缘收回安装器同仲裁）。
            guard isEnabled, let window = installerView?.window else {
                return false
            }
            var presenter = window.rootViewController
            while let presented = presenter?.presentedViewController {
                presenter = presented
            }
            return presenter === window.rootViewController
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldReceive touch: UITouch
        ) -> Bool {
            guard isEnabled, let installerView, let window = installerView.window,
                  touch.window === window else {
                return false
            }
            let point = touch.location(in: window)
            let frame = installerView.convert(installerView.bounds, to: window)
            return frame.contains(point)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}

#endif
