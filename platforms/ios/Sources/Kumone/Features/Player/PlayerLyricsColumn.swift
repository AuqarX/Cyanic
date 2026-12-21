import SwiftUI
#if os(iOS)
import UIKit
#endif

/// 播放页歌词列与紧凑沉浸布局（#139 自 NowPlayingView.swift 机械拆分，
/// 行为不变）：高度实测、Apple Music 紧凑布局、歌词列与紧凑标题头。

extension NowPlayingView {

    /// 实测高度（无实测时用估算兜底：首帧控件可见、4 秒后才收起，
    /// 收起前必有实测值，估算只覆盖极端首帧）。
    func measuredHeight(_ slot: PlayerHeightSlot, fallback: CGFloat) -> CGFloat {
        playerMeasuredHeights[slot] ?? fallback
    }

    /// 封顶下沉的顶部留白：控件可见时返回原布局的顶部留白；
    /// 控件收起后，封面组（封面+歌名/歌手/•••）只下沉到组
    /// 中心位于屏高 57% 处（中间偏下），不再被无上限的弹性
    /// 留白推到贴底。钳制保证：不高于可见时位置（只下沉不
    /// 上浮）、组底不越出屏底（标题完整可见）。恢复显示时
    /// 随 controlsHidden 的动画平滑回到原位。
    private func sinkCappedTopSpace(
        screenHeight: CGFloat,
        fixedTop: CGFloat,
        groupHeight: CGFloat,
        shownTopSpace: CGFloat
    ) -> CGFloat {
        guard controlsHidden else { return shownTopSpace }
        let target = screenHeight * 0.57 - groupHeight / 2 - fixedTop
        let maxTop = max(shownTopSpace, screenHeight - fixedTop - groupHeight)
        return min(max(target, shownTopSpace), maxTop)
    }

    /// 把实测高度上报到 playerMeasuredHeights 的修饰。
    func measureHeight(_ slot: PlayerHeightSlot) -> some ViewModifier {
        PlayerHeightMeasureModifier(slot: slot)
    }

    /// 接收各槽位实测高度并合并（消失的槽位保留旧值）。
    func absorbMeasuredHeights(_ values: [PlayerHeightSlot: CGFloat]) {
        for (slot, height) in values where height > 0 {
            playerMeasuredHeights[slot] = height
        }
    }

    /// iPad 全屏时右上角按钮与左侧展开按钮齐平。
    var chromeTopPadding: CGFloat {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad, fillsWindow { return 26 }
        #endif
        return 20
    }

    #if os(iOS)
    /// Apple Music/AMLL 样式（原沉浸模式）：按官方 Apple Music
    /// 播放页排布——大封面居中，歌名/歌手居左、••• 在歌名行
    /// 右侧，进度条（已播/剩余小字，音质在进度行中部），播放
    /// 控件居中，音量条，底部功能行（歌词、评论、AirPlay、
    /// 队列）。点封面或底部歌词按钮进入现有歌词视图，歌词态
    /// 封面缩到歌名行左侧（官方同款形变），点小封面返回大
    /// 封面。背景为 MeloX 播放器背景（见 MeloXPlayerBackgroundView）。
    /// 下滑/左边缘侧滑收回、控件静置自动收起、点歌手名进
    /// 歌手页均沿用原机制。
    func appleMusicCompactLayout(size: CGSize) -> some View {
        let contentWidth = max(size.width - 48, 0)
        // 官方量测：播放态封面宽 = 屏宽×0.853（440pt 屏 375pt），
        // 暂停态为其 0.733 倍绕中心缩放（暂停缩小关闭时不缩，
        // #131）；屏高不足时按
        // 「封面底边→歌名块顶边 42pt」等比收（歌名以下锚定）。
        let topInsetForArtwork = NowPlayingPresentationMetrics.immersiveHeaderTopInset
        let controlsHeightForArtwork = measuredHeight(.appleMusicControls, fallback: 270)
        let heightCap = size.height - topInsetForArtwork - controlsHeightForArtwork - 88
        let artworkDimension = max(120, min(size.width * 0.853, heightCap))
        let showsExpandedArtwork = !showLyricsOnMobile && !showQueueOnMobile

        return VStack(spacing: Theme.Spacing.none) {
            // 纯占位顶距：不挡命中，背景层点按恢复
            // 控件可穿透到这一带。
            Color.clear.frame(
                height: NowPlayingPresentationMetrics.immersiveHeaderTopInset
            )
            .allowsHitTesting(false)

            Group {
                if showsExpandedArtwork {
                    // 官方同款紧凑组：弹性留白全部放在封面上方，
                    // 封面→歌名/歌手→进度条→时间贴紧成组，不再
                    // 在歌名与进度条之间留大片空白。顶部留白改为
                    // 按实测高度计算：控件收起后封面组只下沉到
                    // 中间偏下（组中心约屏高 57%），不再贴底。
                    let topInset = NowPlayingPresentationMetrics.immersiveHeaderTopInset
                    let groupHeight = measuredHeight(
                        .appleMusicGroup,
                        fallback: artworkDimension + 18 + 62
                    )
                    let controlsHeight = measuredHeight(.appleMusicControls, fallback: 270)
                    let shownTopSpace = max(
                        8,
                        size.height - topInset - controlsHeight - groupHeight
                    )
                    let topSpace = sinkCappedTopSpace(
                        screenHeight: size.height,
                        fixedTop: topInset,
                        groupHeight: groupHeight,
                        shownTopSpace: shownTopSpace
                    )
                    VStack(spacing: Theme.Spacing.none) {
                        // 纯占位：不挡命中，背景层点按
                        // 恢复控件可穿透到这一带。
                        Color.clear.frame(height: topSpace)
                            .allowsHitTesting(false)
                        VStack(spacing: Theme.Spacing.none) {
                            Color.clear
                                .frame(width: artworkDimension, height: artworkDimension)
                                .anchorPreference(
                                    key: ImmersiveArtworkFramePreferenceKey.self,
                                    value: .bounds
                                ) { [.expanded: $0] }
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if controlsHidden {
                                        noteControlsInteraction()
                                    } else {
                                        showAppleMusicLyrics()
                                    }
                                }
                                .accessibilityLabel("显示歌词")
                                .accessibilityAddTraits(.isButton)

                            CompactTrackHeader(
                                showsExpandedArtwork: true,
                                menuOpen: $moreMenuOpen,
                                sheetOpen: $headerSheetOpen,
                                controlsHidden: controlsHidden,
                                onControlsInteraction: { noteControlsInteraction() },
                                morphNamespace: headerMorphNamespace,
                                marqueeFrozen: marqueeMorphFrozen
                            )
                            .contentShape(Rectangle())
                            .padding(.top, 18)
                            // fix207 展开时序：歌名贴封面
                            // 底边跟随（lift）并随封面落
                            // 位淡入；收起时两值恒 0/1，
                            // 整页刚性平移不受影响。
                            .opacity(morphTitleOpacity)
                            .offset(y: morphContentLift)
                        }
                        .modifier(measureHeight(.appleMusicGroup))
                        Spacer(minLength: Theme.Spacing.none)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: Theme.Spacing.xl) {
                        CompactTrackHeader(
                            showsExpandedArtwork: false,
                            menuOpen: $moreMenuOpen,
                            sheetOpen: $headerSheetOpen,
                            controlsHidden: controlsHidden,
                            onControlsInteraction: { noteControlsInteraction() },
                            morphNamespace: headerMorphNamespace,
                            marqueeFrozen: marqueeMorphFrozen,
                            onArtworkTap: {
                                if controlsHidden {
                                    noteControlsInteraction()
                                } else {
                                    showAppleMusicArtwork()
                                }
                            }
                        )
                        .contentShape(Rectangle())

                        // 展开锚点在歌词/队列态也要挂载（高度为零、
                        // 不可见）：封面形变靠它与小封面锚点两帧
                        // 定位，缺了它封面层会整帧消失。
                        Color.clear
                            .frame(width: artworkDimension, height: 0)
                            .anchorPreference(
                                key: ImmersiveArtworkFramePreferenceKey.self,
                                value: .bounds
                            ) { [.expanded: $0] }
                            .accessibilityHidden(true)

                        if showQueueOnMobile {
                            CompactQueueContent()
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .simultaneousGesture(
                                    TapGesture().onEnded { noteControlsInteraction() }
                                )
                                .transition(.asymmetric(
                                    insertion: .opacity
                                        .combined(with: .offset(y: 14))
                                        .animation(Theme.Animation.springStandard.delay(0.06)),
                                    removal: .opacity.animation(Theme.Animation.micro)
                                ))
                        } else {
                            IOSImmersiveLyricsColumn(
                                isInterfaceHidden: controlsHidden,
                                stageActive: melismaStageActive,
                                onInterfaceInteraction: { noteControlsInteraction() }
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            autoHideControls {
                appleMusicControls
            }
        }
        .frame(width: contentWidth)
        .padding(.horizontal, Theme.Spacing.wide)
        .onPreferenceChange(PlayerHeightPreferenceKey.self) { values in
            absorbMeasuredHeights(values)
        }
        .overlayPreferenceValue(ImmersiveArtworkFramePreferenceKey.self) { frames in
            GeometryReader { proxy in
                if let compactAnchor = frames[.compact],
                   let expandedAnchor = frames[.expanded] {
                    let compactFrame = proxy[compactAnchor]
                    let expandedFrame = proxy[expandedAnchor]
                    let targetFrame = showsExpandedArtwork ? expandedFrame : compactFrame
                    let targetCenterX = showsExpandedArtwork
                        ? size.width / 2
                        : compactFrame.midX

                    // fix206：目标几何上报给 overlay 形变。
                    // 布局帧与下方封面面同口径（帧宽高 +
                    // 目标中心），换算到全局坐标；可见帧
                    // 按暂停缩放（展开态 0.733）绕中心
                    // 换算。歌词/队列态目标为紧凑帧，
                    // overlay 封面随之缩到歌名行左侧。
                    let layoutFrame = CGRect(
                        x: targetCenterX - targetFrame.width / 2,
                        y: targetFrame.minY,
                        width: targetFrame.width,
                        height: targetFrame.height
                    )
                    let pauseScale: CGFloat = showsExpandedArtwork
                        && !player.isPlaying
                        && appSettings.shrinksPausedArtwork ? 0.733 : 1
                    let proxyOrigin = proxy.frame(in: .global).origin
                    let globalLayoutFrame = layoutFrame.offsetBy(
                        dx: proxyOrigin.x,
                        dy: proxyOrigin.y
                    )
                    Color.clear.preference(
                        key: NowPlayingArtworkTargetPreferenceKey.self,
                        value: NowPlayingArtworkTargetGeometry(
                            layoutFrame: globalLayoutFrame,
                            visualFrame: globalLayoutFrame.scaledAroundCenter(by: pauseScale),
                            visualCornerRadius: (showsExpandedArtwork
                                ? Theme.Radius.large
                                : Theme.Radius.standard) * pauseScale
                        )
                    )

                    if !externalArtwork {
                        immersiveArtworkSurface(isExpanded: showsExpandedArtwork)
                            .frame(width: targetFrame.width, height: targetFrame.height)
                            .position(x: targetCenterX, y: targetFrame.midY)
                            // 沉浸封面（zoom 形变源为迷你栏
                            // 封面，系统缩放本页呈现）。
                            .accessibilityIdentifier("immersiveArtwork")
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }

    /// 底部控件簇（官方顺序）：进度条、播放控件、音量条、
    /// 功能行（歌词、评论、AirPlay、队列）。
    private var appleMusicControls: some View {
        VStack(spacing: Theme.Spacing.xxl) {
            NowPlayingScrubber(
                onShowQuality: { openQualityPicker() },
                onInteraction: { noteControlsInteraction() },
                onMenuOpenChange: { open in
                    moreMenuOpen = open
                    if !open { lastControlsInteraction = Date() }
                }
            )
            CompactTransportControls(onInteraction: { noteControlsInteraction() })
            CompactVolumeControl(onInteraction: { noteControlsInteraction() })
            CompactSecondaryControls(
                showsLyrics: showLyricsOnMobile,
                showsQueue: showQueueOnMobile,
                onToggleLyrics: {
                    noteControlsInteraction()
                    toggleAppleMusicLyrics()
                },
                onToggleQueue: {
                    noteControlsInteraction()
                    toggleAppleMusicQueue()
                },
                onComments: {
                    noteControlsInteraction()
                    activeSheet = .comments
                },
                onInteraction: { noteControlsInteraction() }
            )
        }
        // 顶距保持 10：歌手→轨道 = 10 + 轨道顶距 7 =
        // 17pt（参考图 16–18），收紧全靠轨道在命中框内
        // 上移，簇高不变，音质胶囊绝对位置不变。
        .padding(.top, Theme.Spacing.lg)
        .padding(.bottom, Theme.Spacing.section)
        .modifier(measureHeight(.appleMusicControls))
        .accessibilityIdentifier("immersiveControls")
        // fix207 展开时序：控件最后淡入并跟随封面
        // 底边（lift 与标题同量，标题-控件间距恒
        // 定）；歌词/队列态封面目标为紧凑帧，不施
        // lift 免锚点反馈。收起时恒 1/0。
        .opacity(morphControlsOpacity)
        .offset(
            y: (showLyricsOnMobile || showQueueOnMobile)
                ? 0
                : morphContentLift
        )
    }

    private func immersiveArtworkSurface(isExpanded: Bool) -> some View {
        Group {
            if let artworkImage {
                Image(platformImage: artworkImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Rectangle()
                    .fill(.white.opacity(isExpanded ? 0.06 : 0.1))
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: isExpanded ? 48 : 18, weight: .light))
                            .foregroundStyle(.white.opacity(isExpanded ? 0.3 : 0.45))
                    }
            }
        }
        .clipShape(
            RoundedRectangle(
                cornerRadius: isExpanded ? Theme.Radius.large : Theme.Radius.standard,
                style: .continuous
            )
        )
        .shadow(
            color: .black.opacity(shadowOpacity(isExpanded: isExpanded)),
            radius: shadowRadius(isExpanded: isExpanded),
            y: shadowOffsetY(isExpanded: isExpanded)
        )
        // 官方量测：暂停/播放宽比 0.733，绕封面中心缩放
        // （布局帧不变，歌名与控件两态同位）；弹簧
        // response 0.45 / damping 0.78，放大带一次过冲。
        // 尺寸状态与队列形变（帧插值）正交叠乘，形变中
        // 点播放/暂停只改缩放目标、不跳变。
        .scaleEffect(isExpanded && !player.isPlaying && appSettings.shrinksPausedArtwork ? 0.733 : 1)
        .animation(Theme.Animation.springGentle, value: player.isPlaying)
        .animation(Theme.Animation.springGentle, value: appSettings.shrinksPausedArtwork)
        .animation(ImmersiveArtworkTransition.animation, value: isExpanded)
    }

    private func shadowOpacity(isExpanded: Bool) -> Double {
        guard isExpanded else { return 0.22 }
        return player.isPlaying ? 0.38 : 0.28
    }

    private func shadowRadius(isExpanded: Bool) -> CGFloat {
        guard isExpanded else { return 10 }
        return player.isPlaying ? 30 : 20
    }

    private func shadowOffsetY(isExpanded: Bool) -> CGFloat {
        guard isExpanded else { return 4 }
        return player.isPlaying ? 14 : 9
    }

    private func toggleAppleMusicLyrics() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            if showQueueOnMobile {
                showQueueOnMobile = false
                showLyricsOnMobile = true
            } else {
                showLyricsOnMobile.toggle()
            }
        }
    }

    private func showAppleMusicLyrics() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            showQueueOnMobile = false
            showLyricsOnMobile = true
        }
    }

    private func showAppleMusicArtwork() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            showQueueOnMobile = false
            showLyricsOnMobile = false
        }
    }

    func toggleAppleMusicQueue() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            showQueueOnMobile.toggle()
        }
    }

    func syncModePresentation() {
        // 进入播放页回到封面页：Apple Music/AMLL 默认显示大
        // 封面（官方同款），歌词与队列由底部功能行进入。
        // 横屏歌词列恢复默认显示（横屏旧口径恒显示）。
        showLyricsOnMobile = false
        showQueueOnMobile = false
        landscapeShowsLyrics = true
    }

    var compactTitleTopPadding: CGFloat {
        #if os(iOS)
        // iPad 全屏时左上角浮着功能栏展开按钮，标题行跟着它一起往下让一点，
        // 之前贴在最顶部会和圆角按钮错位。
        let padExtra: CGFloat = (UIDevice.current.userInterfaceIdiom == .pad && fillsWindow) ? 12 : 0
        return NowPlayingPresentationMetrics.immersiveHeaderTopInset + padExtra
        #else
        return 18
        #endif
    }

    #endif

    // MARK: - Lyrics column

    var lyricsColumn: some View {
        // MeloX's lyric page owns scrolling, focus cascade, browsing and
        // tap-to-seek; Echo only hosts it.
        MeloXLyricsHost(
            presentation: .portrait,
            isInterfaceHidden: controlsHidden,
            stageActive: melismaStageActive,
            onInterfaceInteraction: { noteControlsInteraction() }
        )
            .equatable()
            .onLongPressGesture(minimumDuration: 0.45) {
                if controlsHidden {
                    noteControlsInteraction()
                    return
                }
                withAnimation(Theme.Animation.springStandard) {
                    AppSettings.shared.lyricsStyle = AppSettings.shared.lyricsStyle.next
                }
                FeedbackCenter.shared.show(AppSettings.shared.lyricsStyle.title, kind: .info)
            }
            .overlay(alignment: .bottomLeading) {
                LyricsTranslationToggleButton(
                    onControlsInteraction: { noteControlsInteraction() }
                )
                    .padding(.leading, Theme.Spacing.xs)
                    .padding(.bottom, Theme.Spacing.xl)
            }
    }

}

/// Player-page lyric settings: MeloX's own settings hub (style, word
/// timing, translation, annotation, offset, colors, layout, source),
/// replacing the retired Coda presentation sheet.
struct LyricPresentationSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LyricsSettingsView()
                .navigationTitle("歌词设置")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
        // 环境挂在 NavigationStack 本身上（与设置总览 SettingsSheetView
        // 一致）：之前挂在根内容 LyricsSettingsView 上，push 出的二级页
        // 读不到 @Observable 环境，首次访问即触发 SwiftUI 运行时 fatal
        // 闪退（#47/#48 歌词设置点任意一项即崩）。App 根另有一份注入
        // 兜底，这里保留显式注入让 sheet 自带完整环境。
        .environment(AppSettings.shared)
        .environment(PlayerService.shared.meloPlayerStore)
        #if os(iOS)
        .environment(PlayerService.shared.lyricsNotificationController)
        .environment(PlayerService.shared.floatingLyricsController)
        #endif
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
    }
}

#if os(iOS)
struct IOSImmersiveLyricsColumn: View {
    var isInterfaceHidden = false
    var stageActive = false
    var onInterfaceInteraction: (() -> Void)? = nil

    var body: some View {
        MeloXLyricsHost(
            presentation: .portrait,
            isInterfaceHidden: isInterfaceHidden,
            stageActive: stageActive,
            onInterfaceInteraction: onInterfaceInteraction
        )
            .equatable()
            .onLongPressGesture(minimumDuration: 0.45) {
                if isInterfaceHidden {
                    onInterfaceInteraction?()
                    return
                }
                withAnimation(Theme.Animation.springStandard) {
                    AppSettings.shared.lyricsStyle = AppSettings.shared.lyricsStyle.next
                }
                FeedbackCenter.shared.show(AppSettings.shared.lyricsStyle.title, kind: .info)
            }
            .accessibilityIdentifier("syncedLyricsScroll")
            .overlay(alignment: .bottomLeading) {
                LyricsTranslationToggleButton(
                    onControlsInteraction: onInterfaceInteraction
                )
                    .padding(.leading, Theme.Spacing.xs)
                    .padding(.bottom, Theme.Spacing.xl)
            }
    }
}

// MARK: - Compact now-playing sections

#endif

enum ImmersiveArtworkTransition {
    /// A time-based ease-out curve stays fluid at the display's native refresh rate.
    static let animation = Theme.Animation.springStandard
    static let compactArtworkDimension: CGFloat = 62
    static let compactHeaderSpacing: CGFloat = 13
}

private enum ImmersiveArtworkFrame: Hashable {
    case compact
    case expanded
}

private struct ImmersiveArtworkFramePreferenceKey: PreferenceKey {
    static var defaultValue: [ImmersiveArtworkFrame: Anchor<CGRect>] = [:]

    static func reduce(
        value: inout [ImmersiveArtworkFrame: Anchor<CGRect>],
        nextValue: () -> [ImmersiveArtworkFrame: Anchor<CGRect>]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

/// 封顶下沉计算要实测的高度槽位。
enum PlayerHeightSlot: Hashable {
    case appleMusicGroup
    case appleMusicControls
    case landscapeControls
}

struct PlayerHeightPreferenceKey: PreferenceKey {
    static var defaultValue: [PlayerHeightSlot: CGFloat] = [:]

    static func reduce(
        value: inout [PlayerHeightSlot: CGFloat],
        nextValue: () -> [PlayerHeightSlot: CGFloat]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

/// 把视图自身高度上报为 PlayerHeightPreferenceKey 的修饰。
private struct PlayerHeightMeasureModifier: ViewModifier {
    let slot: PlayerHeightSlot

    func body(content: Content) -> some View {
        content.background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: PlayerHeightPreferenceKey.self,
                    value: [slot: proxy.size.height]
                )
            }
        )
    }
}

#if os(iOS)
/// 歌名行在「大封面下方」与「队列/歌词头部」两态间的连续
/// 形变：同一行视图按 matchedGeometry 插值位置，不交叉淡入。
private struct HeaderMorphModifier: ViewModifier {
    let namespace: Namespace.ID?

    func body(content: Content) -> some View {
        if let namespace {
            content.matchedGeometryEffect(
                id: "trackHeader", in: namespace, properties: .position
            )
        } else {
            content
        }
    }
}

struct CompactTrackHeader: View {
    private enum ActiveSheet: String, Identifiable {
        case addToPlaylist
        case comments
        case lyricsOptions
        case downloads
        case lyricPoster
        var id: String { rawValue }
    }

    private var player: PlayerService { PlayerService.shared }
    @State private var activeSheet: ActiveSheet?

    let showsExpandedArtwork: Bool
    /// 与播放页共享：菜单/弹窗打开期间暂停底部控件自动收起。
    var menuOpen: Binding<Bool>? = nil
    var sheetOpen: Binding<Bool>? = nil
    /// 控件收起时星星点按只恢复控件（与封面点按同口径）。
    var controlsHidden: Bool = false
    var onControlsInteraction: (() -> Void)? = nil
    /// 大封面态与队列/歌词态之间歌名行的连续形变命名空间。
    var morphNamespace: Namespace.ID? = nil
    /// 跑马灯形变冻结（F4-16，宿主形变窗驱动）。
    /// 声明序与调用点参数序一致（成员初始化器要求）。
    var marqueeFrozen: Bool = false
    /// 歌词/队列态点小封面返回大封面页（官方同款）；大封面
    /// 态小封面槽被歌名行盖住，不传即不响应。
    var onArtworkTap: (() -> Void)? = nil

    var body: some View {
        // 文本列宽精确计算：内容宽 −（星星框 44 + 间距 13 +
        // ••• 框 44 + 星星-••• 间距 5）−（紧凑态封面槽
        // 62 + 间距 13）。展开态封面槽宽收为 0 把宽度还给
        // 文本列（此前靠 offset 视觉左移、布局仍预留槽宽，
        // 文本道被压窄 75pt 且跑马灯在窄道内滚动）。按钮
        // 位置两态不变（星星/••• 圆心距 49pt 与官方一致）。
        GeometryReader { geo in
            let textWidth = max(
                geo.size.width - 106
                    - (showsExpandedArtwork
                        ? 0
                        : ImmersiveArtworkTransition.compactArtworkDimension
                            + ImmersiveArtworkTransition.compactHeaderSpacing),
                60
            )
            HStack(spacing: Theme.Spacing.none) {
                Color.clear
                    .frame(
                        width: showsExpandedArtwork
                            ? 0
                            : ImmersiveArtworkTransition.compactArtworkDimension,
                        height: ImmersiveArtworkTransition.compactArtworkDimension
                    )
                    .anchorPreference(
                        key: ImmersiveArtworkFramePreferenceKey.self,
                        value: .bounds
                    ) { [.compact: $0] }
                    .contentShape(Rectangle())
                    .onTapGesture { onArtworkTap?() }

                Color.clear.frame(
                    width: showsExpandedArtwork
                        ? 0
                        : ImmersiveArtworkTransition.compactHeaderSpacing,
                    height: 1
                )

                // 歌名/歌手行距按参考图收紧（4→2）；文本列
                // 硬性截断，文字不越出列外、不与按钮重叠。
                VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    PlayerTitleRow(
                        name: player.currentTrack?.name ?? "",
                        vipLevel: player.currentTrack?.vipLevel ?? 0,
                        titleSize: showsExpandedArtwork ? 20 : 18,
                        centered: false,
                        resetToken: player.currentTrack?.playbackKey,
                        marqueeFrozen: marqueeFrozen
                    )
                    PlayerArtistLink(
                        font: AppFont.font(size: showsExpandedArtwork ? 17 : 15),
                        opacity: 0.6,
                        uiFont: AppFont.uiFont(size: showsExpandedArtwork ? 17 : 15),
                        marqueeFrozen: marqueeFrozen
                    )
                }
                .frame(width: textWidth, alignment: .leading)
                .clipped()
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("immersiveTrackMetadata")

                Color.clear.frame(width: 13, height: 1)

            if let track = player.currentTrack {
                TrackFavoriteStarButton(
                    onControlsInteraction: onControlsInteraction
                )
                Color.clear.frame(width: 5, height: 1)
                Menu {
                    Group {
                    // ••• 菜单布局与宽屏菜单同口径（#136 定版）：
                    // 首排三键 + Section 分组。
                    let liked = TrackFavoriteAction.isLiked(track)
                    ControlGroup {
                        Button {
                            Haptics.tap()
                            TrackFavoriteAction.toggle(track)
                        } label: {
                            Label(liked ? "已收藏" : "收藏", systemImage: liked ? "star.fill" : "star")
                        }
                        OfficialShareLink(content: OfficialShareLinkBuilder.trackContent(track)) {
                            Label("分享", systemImage: "square.and.arrow.up")
                        }
                        Button {
                            activeSheet = .addToPlaylist
                        } label: {
                            Label("加入歌单", systemImage: "music.note.list")
                        }
                    }

#if os(iOS)
                    Section {
                        Button {
                            activeSheet = .lyricPoster
                        } label: {
                            Label("分享歌词海报", systemImage: "text.quote")
                        }
                    }
#endif

                    Section {
                        MeloXLyricsSourceMenu()
                        Button {
                            activeSheet = .lyricsOptions
                        } label: {
                            Label("歌词设置", systemImage: "slider.horizontal.3")
                        }
                    }

                    Section {
                        SleepTimerMenu()
                        Button { player.queueSimilarSongs() } label: { Label("播放相似歌曲", systemImage: "wand.and.stars") }
                    }

#if os(iOS)
                    Section {
                        Button {
                            activeSheet = .downloads
                        } label: {
                            Label("下载歌曲", systemImage: "arrow.down.circle")
                        }
                    }
#endif
                    }
                    .onAppear { menuOpen?.wrappedValue = true }
                    .onDisappear { menuOpen?.wrappedValue = false }
                } label: {
                    // 与星星同组件（裸字形，44pt 命中区）；展开菜单仍走系统 Menu 液态玻璃。
                    PlayerBareGlyph {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                    }
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("更多操作")
                .accessibilityIdentifier("immersiveMoreMenu")
            }
            }
            .animation(ImmersiveArtworkTransition.animation, value: showsExpandedArtwork)
        }
        .frame(height: ImmersiveArtworkTransition.compactArtworkDimension)
        .modifier(HeaderMorphModifier(namespace: morphNamespace))
        .accessibilityElement(children: .contain)
        .contentShape(Rectangle())
        // 头部空白点按恢复控件（星星/菜单/歌手名各自
        // 按钮优先命中，互不抢占）。
        .onTapGesture { onControlsInteraction?() }
        .onLongPressGesture(minimumDuration: 0.45) {
            onControlsInteraction?()
            withAnimation(Theme.Animation.springStandard) {
                AppSettings.shared.lyricsStyle = AppSettings.shared.lyricsStyle.next
            }
            FeedbackCenter.shared.show(AppSettings.shared.lyricsStyle.title, kind: .info)
        }
        .accessibilityHint(String(localized: "长按歌曲信息切换歌词样式"))
        .onChange(of: activeSheet) { _, sheet in
            sheetOpen?.wrappedValue = sheet != nil
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .addToPlaylist:
                if let track = player.currentTrack {
                    AddToPlaylistSheet(track: track)
                } else {
                    EmptyView()
                }
            case .lyricPoster:
                #if os(iOS)
                if let track = player.currentTrack {
                    LyricPosterSheet(track: track, lyrics: player.lyricsStore.lyrics, currentTime: player.karaokeTime)
                } else {
                    EmptyView()
                }
                #else
                EmptyView()
                #endif
            case .comments:
                if let track = player.currentTrack {
                    SongCommentsSheet(track: track)
                } else {
                    EmptyView()
                }
            case .lyricsOptions:
                LyricPresentationSheet()
            case .downloads:
                #if os(iOS)
                if let track = player.currentTrack {
                    DownloadOptionsSheet(tracks: [track])
                } else {
                    EmptyView()
                }
                #else
                EmptyView()
                #endif
            }
        }
    }
}

#endif
