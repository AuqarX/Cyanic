import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Full-window now-playing page in the Apple Music/AMLL style
/// (official Apple Music layout over a blurred-artwork backdrop).
/// #139 拆分后本体保留组装、顶栏、封面、标题行与呈现逻辑；
/// 背景/控件/队列/歌词列/歌手链接组件见同目录 Player*.swift。

struct NowPlayingView: View {
    /// iPad 双栏布局把播放页嵌进右栏常驻显示：不再占满
    /// 窗口、不再显示关闭按钮。
    var embedded = false
    /// iPad 双栏里功能栏收起后，右侧播放页占满整窗：半屏与全屏各用一套版式。
    var fillsWindow = false

    @MainActor
    init(embedded: Bool = false, fillsWindow: Bool = false) {
        self.embedded = embedded
        self.fillsWindow = fillsWindow
        // 封面同步种子（#112）：zoom 呈现首帧即带真封面
        // 与取色。旧路径首帧为占位矩形+渐变背景，768
        // 变体异步到达后封面在形变中途跳入（实测团块
        // 帧 3-5 帧、封面于终值 71-89% 处单帧跳入）。
        // 种子优先 1500 高清变体（fix173，与
        // loadArtwork 同档）、其次迷你栏已缓存的
        // 128 变体（点按展开时必然在内存）；随后
        // loadArtwork 异步升级 1500 裁方版。
        let seed = Self.seedArtwork()
        _artworkImage = State(initialValue: seed?.image)
        _artworkPlaybackKey = State(initialValue: seed?.key)
        _colors = State(initialValue: seed?.colors ?? .fallback)
    }

    /// 当前曲目的同步封面种子：内存缓存命中才返回，
    /// 不触发磁盘/网络。取色走 ArtworkPalette 缓存
    /// （cacheKey 与 loadArtwork 同口径：原始 picUrl）。
    @MainActor
    static func seedArtwork() -> (image: PlatformImage, key: String, colors: ArtworkColors)? {
        guard let track = PlayerService.shared.currentTrack,
              let picUrl = track.album.picUrl else {
            return nil
        }
        let image = picUrl.resizedImageURL(1500).flatMap { ImageCache.shared.cachedImage(for: $0) }
            ?? picUrl.resizedImageURL(768).flatMap { ImageCache.shared.cachedImage(for: $0) }
            ?? picUrl.resizedImageURL(128).flatMap { ImageCache.shared.cachedImage(for: $0) }
        guard let image else { return nil }
        return (image, track.playbackKey, ArtworkPalette.extract(from: image, cacheKey: picUrl))
    }

    enum ActiveSheet: String, Identifiable {
        case lyricsOptions
        case playbackSettings
        case downloads
        case addToPlaylist
        case lyricPoster
        /// 音源优选（Coda PlaybackSourcePicker）：描边音质
        /// 胶囊点按打开，与其他 sheet 共用同一 item 呈现口。
        case qualityPicker
        /// 舞台模式歌词分享（呈现数据在
        /// stageSharePresentation，与其他 sheet 共用
        /// 同一个 item 呈现口，避免双 sheet 同帧冲突）。
        case stageLyricShare
        var id: String { rawValue }
    }

    /// 重拍分析任务标识（#131，MeloX NowPlayingBeatAnalysisTaskID
    /// 口径）：曲目/就绪/启用任一变化即重跑分析任务。
    private struct BeatAnalysisTaskID: Equatable {
        let songKey: String?
        let isPlaybackReady: Bool
        let isEnabled: Bool
        /// Analysis is foreground-only; folding the scene
        /// phase in re-runs the task on return from the
        /// background so a background-skipped or
        /// background-cancelled analysis still lands.
        /// `.inactive` stays in the same identity so a
        /// transient Control Center pull does not cancel
        /// an in-flight analysis.
        let isInBackground: Bool
    }

    /// 播放页观察面（#139 批 4）：直读 @Observable 的
    /// PlayerService，按读追踪——body 只读低频属性，
    /// progress（约 2Hz）与逐句歌词等未读属性变化不
    /// 触发整页 body 重算（进度走 PlaybackClock 子树、
    /// 歌词走歌词层宿主各自追踪）。
    @Environment(SettingsManager.self) private var settings
    var player: PlayerService { PlayerService.shared }
    /// 播放器外观设置（背景样式/常亮/暂停缩小，#131）走 MeloX
    /// AppSettings 环境（根已注入），设置页改档即时生效。
    @Environment(AppSettings.self) var appSettings
    @Environment(\.scenePhase) var scenePhase
    #if os(iOS)
    var backgroundStore = BackgroundImageStore.shared
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.dismissNowPlayingAction) private var dismissNowPlayingAction
    #endif

    @State var artworkImage: PlatformImage?
    @State var artworkPlaybackKey: String?
    @State var colors: ArtworkColors = .fallback
    /// 沉浸背景恒不透明（#104 对齐 Apple Music 官方
    /// 模型）：官方卡背景第一帧即不透明模糊渐变，底下
    /// 页面从不透出。#111 起呈现走 MeloX 的系统 zoom
    /// （fullScreenCover + navigationTransition(.zoom)），
    /// 背景仍恒不透明。
    @State var showLyricsOnMobile = false
    /// 舞台生效判定用的布局状态（fix174）：横屏手机
    /// 版式与宽屏双栏版式下歌词列常驻可见，舞台须
    /// 同样生效；由 playerContent 按当前尺寸同步。
    @State var stagePhoneLandscape = false
    @State var stageWideLyricsLayout = false
    /// MelismaStage 歌词区帧（歌词页占位经偏好键上报）。
    @State var stageLyricsFrameValue = StageLyricsFrameValue()
    /// 舞台模式歌词分享呈现（普通模式由歌词页自理）。
    @State var stageSharePresentation: LyricSharePresentation?
    @State var activeSheet: ActiveSheet?
    /// 音源优选 sheet 是否在场：关闭时据此复位控件收起
    /// 阻断（moreMenuOpen），不误伤其他 sheet 的关闭。
    @State var qualityPickerPresented = false
    /// 歌手页呈现（iPhone 全屏播放页内）：点歌手名时在播放页
    /// 之上盖一层歌手页，播放页不收起，返回即回到播放页。
    @State var artistPresentation: PlayerArtistPresentation?
    @State var showQueueOnMobile = false
    /// 评论态（fix239）：与歌词/队列同级内嵌播放页，
    /// 旧评论 sheet 已删。开合与播放控件渐隐同事务，
    /// 下方四功能键不动。
    @State var showCommentsOnMobile = false
    /// 横屏歌词列显隐（F4-02）：横屏默认与旧口径
    /// 一致显示歌词列，功能行歌词键可收起让封面
    /// 居中；队列打开时右列换队列层。
    @State var landscapeShowsLyrics = true
    /// iPad 双栏歌词列显隐：功能键在歌词区右下（Apple
    /// Music iPad 同款），关歌词时左栏整组滑到屏幕
    /// 中央、歌词区淡出，开歌词滑回左栏。
    @State var padShowsLyrics = true
    /// 底部控件簇自动收起：播放中无操作约 4 秒后渐隐收起，
    /// 歌词区扩展占满；任意点按/拖动恢复。暂停、弹窗、菜单、
    /// 拖动进度期间不收起。仅 iOS 非嵌入（iPad 双栏常驻）时生效
    /// （状态跨平台声明，macOS 上恒为不收起）。
    @State var controlsHidden = false
    /// 队列/歌词开合时歌名行（含星星与 •••）的连续形变命名空间。
    @Namespace var headerMorphNamespace
    /// 封顶下沉计算用的实测高度（封面组/控件簇/标题行）：
    /// 控件收起后其高度偏好消失，合并时保留最后一次实测值。
    @State var playerMeasuredHeights: [PlayerHeightSlot: CGFloat] = [:]
    /// 跑马灯形变冻结（F4-16）：呈现 zoom 与歌名行
    /// 形变（队列/歌词开合）期间冻结跑马灯，形变
    /// 引起的 ViewThatFits 分支翻转不重启停留计时；
    /// 形变结束自冻结处恢复。
    @State var marqueeMorphFrozen = true
    @State var marqueeFreezeTask: Task<Void, Never>?
    @State var lastControlsInteraction = Date()
    @State var controlsAutoHideTask: Task<Void, Never>?
    @State var moreMenuOpen = false
    /// Apple Music 头部自带菜单的弹窗（歌词设置等）打开期间同样不收起。
    @State var headerSheetOpen = false

    /// 评论/队列态背景遮挡同步（fix241）：背景
    /// shader 据此封 15fps。开合经 onChange 同
    /// 步、进入播放页经 onAppear 对齐初值；离
    /// 开播放页不清除（评论/队列态保留，下次进
    /// 入 onAppear 重对齐，页外无背景消费方）。
    private func syncBackdropOcclusion() {
        #if os(iOS)
        PlayerBackdropOcclusionState.shared.isOccluded =
            showQueueOnMobile || showCommentsOnMobile
        #endif
    }

    /// 背景层（拆出 body 防类型检查超时，行为不变）。
    /// MelismaStage 单画布舞台开启且处于歌词态时，背景
    /// 层换舞台（流体背景+歌词同画布，歌词区帧由歌词
    /// 页占位上报）；其余情况走现行背景。
    @ViewBuilder
    private var playerBackground: some View {
        #if os(iOS)
        if melismaStageActive {
            MelismaStageBackdropView(
                artworkImage: artworkImage,
                artworkKey: artworkPlaybackKey,
                seedColors: colors,
                lyricsFrame: stageLyricsFrameValue.frame,
                lyricsHorizontalPadding:
                    stageLyricsFrameValue.horizontalPadding,
                isInterfaceHidden: controlsHidden,
                onInterfaceInteraction: { noteControlsInteraction() },
                onInterfaceVisibilityChange: { shows in
                    if shows { noteControlsInteraction() }
                },
                onShareLyric: { line in
                    guard let track = player.currentTrack else { return }
                    stageSharePresentation = LyricSharePresentation(
                        song: Song(
                            track: track,
                            neteaseID: player.resolvedNeteaseLyricID
                        ),
                        lyrics: player.lyricsStore.lyrics,
                        initialLyricID: line.id,
                        officialURL: OfficialShareLinkBuilder
                            .trackURL(track)
                    )
                    activeSheet = .stageLyricShare
                }
            )
            .ignoresSafeArea()
        } else if embedded {
            MeloXPlayerBackgroundView(
                artworkImage: artworkImage,
                artworkKey: artworkPlaybackKey,
                isBehindLyrics: showLyricsOnMobile,
                isPlaying: player.isPlaying,
                seedColors: colors
            )
            .equatable()
            // 空白区点按恢复控件：识别器挂背景层本身，
            // 不是控件祖先，不 cancel 控件 touches。
            .onTapGesture { noteControlsInteraction() }
        } else {
            backdrop
                .onTapGesture { noteControlsInteraction() }
        }
        #else
        if embedded {
            artworkBackdrop
        } else {
            backdrop
        }
        #endif
    }

    /// 单画布舞台生效条件：iOS、歌词列可见、舞台
    /// 开关开、Melisma 渲染器开、Apple Music 歌词样式。
    /// 壁纸同步到播放页时不生效（#131 背景优先级：
    /// 壁纸 > 播放器背景，舞台属背景层不得绕过）。
    /// 歌词为空时舞台背景视图内部回退现行背景。
    /// internal：歌词列扩展（PlayerLyricsColumn）同判。
    var melismaStageActive: Bool {
        #if os(iOS)
        stageLyricsColumnVisible
            && appSettings.melismaStageEnabled
            && appSettings.usesMelismaRenderer
            && appSettings.lyricsStyle == .appleMusic
            && !effectiveWallpaperSyncToPlayer
        #else
        false
        #endif
    }

    #if os(iOS)
    /// 舞台的歌词列可见判定（fix174 舞台横屏补齐）：
    /// 竖屏歌词态、手机横屏歌词列、宽屏双栏歌词列
    /// 任一可见即舞台生效。此前只认竖屏歌词态，
    /// 横屏与 iPad 双栏下舞台恒不生效。嵌入右栏
    /// （功能栏未收起）时舞台画布原点不在屏幕原点、
    /// 全局帧对不上，保持不生效；嵌入但占满整窗
    /// 时与全屏同口径生效。队列打开时歌词列被队列
    /// 替代，舞台随之停（避免旧帧残留）。
    private var stageLyricsColumnVisible: Bool {
        (!embedded || fillsWindow)
            && ((!stagePhoneLandscape
                    && !stageWideLyricsLayout
                    && showLyricsOnMobile
                    && !showQueueOnMobile
                    && !showCommentsOnMobile)
                || (stagePhoneLandscape
                    && landscapeShowsLyrics
                    && hasLyricsColumn
                    && !showQueueOnMobile
                    && !showCommentsOnMobile)
                || (stageWideLyricsLayout && padShowsLyrics
                    && hasLyricsColumn
                    && !showQueueOnMobile
                    && !showCommentsOnMobile))
    }
    #endif

    /// 布局分支（拆出 body 防类型检查超时，行为不变）。
    @ViewBuilder
    private func layoutContent(
        size: CGSize, isCompact: Bool, phoneLandscape: Bool, topSafeInset: CGFloat
    ) -> some View {
        #if os(iOS)
        if phoneLandscape {
            phoneLandscapeLayout(size: size)
        } else if isPadPortrait(size: size) {
            padPortraitLayout(size: size, topSafeInset: topSafeInset)
        } else if embedded && !fillsWindow {
            padPaneLayout(size: size)
        } else if isCompact {
            compactLayout(size: size)
        } else {
            wideLayout(size: size)
        }
        #else
        if phoneLandscape {
            phoneLandscapeLayout(size: size)
        } else if isCompact {
            compactLayout(size: size)
        } else {
            regularLayout(size: size)
        }
        #endif
    }

    /// 左上收回钮（拆出 body 防类型检查超时，行为不变）。
    @ViewBuilder
    private func closeChromeOverlay(isCompact: Bool) -> some View {
        if !embedded, showsCloseChrome(isCompact: isCompact) {
            Button {
                close()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.white.opacity(0.14), in: Circle())
            }
            .buttonStyle(.pressable)
            .padding(.top, chromeTopPadding)
            .padding(.leading, Theme.Spacing.section)
        }
    }

    /// 右上星星与 •••（拆出 body 防类型检查超时，行为不变）。
    @ViewBuilder
    private func trailingChromeOverlay(isCompact: Bool) -> some View {
        #if !os(iOS)
        HStack(spacing: Theme.Spacing.md) {
            if !isCompact {
                TrackFavoriteStarButton(
                    onControlsInteraction: { noteControlsInteraction() }
                )
                nowPlayingMoreMenu
            }
        }
        .padding(.top, chromeTopPadding)
        .padding(.trailing, Theme.Spacing.section)
        #endif
    }

    /// GeometryReader 内容（拆出 body 防类型检查超时，行为不变）。
    @ViewBuilder
    private func playerContent(size: CGSize, topSafeInset: CGFloat) -> some View {
        let isCompact = size.width < 720
        let phoneLandscape = isPhoneLandscape(size: size)
        // 宽屏双栏版式（fix174 舞台判定）：与
        // layoutContent 的 wide 分支同条件。iPad 竖屏
        // 单栏不算双栏，舞台走竖屏歌词态判定。
        let wideLyricsLayout = !phoneLandscape
            && !isPadPortrait(size: size)
            && !isCompact
            && !(embedded && !fillsWindow)
        ZStack {
            // 背景恒不透明（#104）：旧玻璃形变层
            // （ultraThinMaterial 承接层）已删——展开
            // 时它让底下页面透出播放页（重影期），收
            // 回时涨满成霜卡洗淡迷你栏（#102）。官方
            // 卡背景第一帧即不透明，此处背景直接铺满
            // 不透明，无承接层、无淡入。
            playerBackground
            // 沉浸背景恒不透明（#104）：呈现第一帧即
            // 完整封面色，zoom 形变中底下页面不透
            // 出；嵌入常驻同口径。
            layoutContent(
                size: size, isCompact: isCompact,
                phoneLandscape: phoneLandscape, topSafeInset: topSafeInset
            )
        }
        // Pin to the screen width so an intrinsically-wide child can never
        // stretch the ZStack and push the corner overlays off-screen.
        .frame(width: size.width, height: size.height)
        // 舞台布局状态同步（fix174）：背景层与歌词列
        // 同读这两项判定舞台，旋转后一帧内对齐。
        .onChange(of: phoneLandscape, initial: true) {
            _, value in
            stagePhoneLandscape = value
        }
        .onChange(of: wideLyricsLayout, initial: true) {
            _, value in
            stageWideLyricsLayout = value
        }
        // 横竖旋转歌词状态同源：横屏 padShowsLyrics
        // 为开时转竖屏直接落歌词页，关时落封面页
        // （评论/队列在场不抢）。初次呈现不触发，
        // 仍按 syncModePresentation 回封面页。
        .onChange(of: isPadPortrait(size: size)) { _, portrait in
            if portrait, !showQueueOnMobile, !showCommentsOnMobile {
                showLyricsOnMobile = padShowsLyrics
            }
        }
        .onPreferenceChange(StageLyricsFrameKey.self) { value in
            if value != stageLyricsFrameValue {
                stageLyricsFrameValue = value
            }
        }
        // 控件自动收起的交互感知不走整页手势：整页
        // simultaneous TapGesture 的识别器在识别时会
        // cancel 掉命中 UIView 的 touches，Melisma 弹簧
        // 按钮（UIViewRepresentable + touchesBegan/Ended）
        // 只收到 touchesCancelled、动作永不提交（#142
        // 真机「切不了歌、不能暂停」根因）。交互感知改
        // 由各控件自身回调（传输/进度/音量/功能行）、
        // 背景层点按（空白区恢复）、封面/歌词/队列/
        // 头部点按分担，均不挂在控件祖先上。整页同样
        // 不挂 DragGesture，避免与系统 zoom 下滑收回
        // 竞争。收起状态下歌词行点按 seek 由歌词层按
        // isInterfaceHidden 自行拦截（只恢复不 seek）。
        // 下滑收回走系统 zoom 呈现的 .resizes 交互
        // （#111 MeloX 机制），本页不自绘收回手势；左
        // 边缘收回走呈现层的边缘手势（见
        // NowPlayingPresentation）。
        .overlay(alignment: .topLeading) { closeChromeOverlay(isCompact: isCompact) }
        .overlay(alignment: .topTrailing) { trailingChromeOverlay(isCompact: isCompact) }
        #if os(iOS)
        .modifier(FloatingLyricsAlertModifier())
        #endif
    }

    var body: some View {
        GeometryReader { geo in
            playerContent(size: geo.size, topSafeInset: geo.safeAreaInsets.top)
        }
        #if os(macOS)
        // The window toolbar is hidden while this page is up, but SwiftUI keeps
        // reserving its safe area, which pushed the whole immersive layout —
        // close button included — a toolbar's height down from the window top.
        // iOS keeps its safe area: there the inset is the status bar / notch.
        .ignoresSafeArea()
        #endif
        // 嵌入 iPad 右栏时不强制整窗深色，否则左侧功能栏会跟着一起变暗。
        .preferredColorScheme(embedded ? nil : .dark)
        .keepsScreenAwake(keepsPlayerScreenAwake)
        .task(id: player.currentTrack?.playbackKey) {
            await loadArtwork()
        }
        // F4-16 形变冻结跨平台接线（呈现/队列/歌词
        // 开合），与 iOS 控件计时互不依赖。
        .onAppear {
            freezeMarqueeBriefly(milliseconds: 650)
        }
        .onChange(of: showQueueOnMobile) { _ in
            freezeMarqueeBriefly(milliseconds: 500)
            syncBackdropOcclusion()
        }
        .onChange(of: showLyricsOnMobile) { _ in
            freezeMarqueeBriefly(milliseconds: 500)
        }
        .onChange(of: showCommentsOnMobile) { _ in
            freezeMarqueeBriefly(milliseconds: 500)
            syncBackdropOcclusion()
        }
        .task(id: beatAnalysisTaskID) {
            await loadBeatTimeline()
        }
        #if os(iOS)
        .onAppear {
            syncModePresentation()
            syncBackdropOcclusion()
            lastControlsInteraction = Date()
            startControlsAutoHideLoop()
        }
        .onChange(of: player.currentTrack?.playbackKey) { _ in
            // 切歌后控件短暂显示，再按计时收起。
            noteControlsInteraction()
        }
        .onChange(of: scenePhase) { phase in
            // 后台直接停环（不再 5 秒醒来空转）；回前台
            // 按一次交互重启，控件先露面再计时收起。
            if phase == .active {
                noteControlsInteraction()
            } else {
                controlsAutoHideTask?.cancel()
                controlsAutoHideTask = nil
            }
        }
        .onDisappear {
            controlsAutoHideTask?.cancel()
            controlsAutoHideTask = nil
            marqueeFreezeTask?.cancel()
            marqueeFreezeTask = nil
        }
        // 封面以上拖动收起区点按（fix233）：拖动面盖住
        // 背景层，点按经通知回到此处恢复控件，与原背景
        // 点按同口径。
        .onReceive(
            NotificationCenter.default.publisher(
                for: .cyanicNowPlayingTopAreaTapped
            )
        ) { _ in
            noteControlsInteraction()
        }
        #endif
        #if os(macOS)
        .onExitCommand {
            close()
        }
        #endif
        // One item-driven sheet prevents SwiftUI from trying to present
        // several sheets in the same update when the user taps transport,
        // comments and quality controls quickly in succession.
        .sheet(item: $activeSheet, onDismiss: {
            if qualityPickerPresented {
                qualityPickerPresented = false
                moreMenuOpen = false
                lastControlsInteraction = Date()
            }
        }) { sheet in
            switch sheet {
            case .qualityPicker:
                #if os(iOS)
                if let track = player.currentTrack {
                    PlaybackSourcePicker(track: track, dataSource: CodaChainQualityPickerDataSource(player: PlayerService.shared))
                } else {
                    EmptyView()
                }
                #else
                EmptyView()
                #endif
            case .lyricsOptions:
                LyricPresentationSheet()
            case .playbackSettings:
                PlaybackSettingsSheet()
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
            case .stageLyricShare:
                #if os(iOS)
                if let presentation = stageSharePresentation {
                    LyricsShareExperienceView(presentation: presentation)
                        .presentationDetents([.large])
                } else {
                    EmptyView()
                }
                #else
                EmptyView()
                #endif
            }
        }
        #if os(iOS)
        // 歌手名点按走播放页内呈现：歌手页盖在播放页之上，
        // 不收起播放页（showNowPlaying 不动），返回即回到播
        // 放页、播放不中断。iPad 双栏嵌入形态不注入，歌手
        // 名回退到 openArtist 的 tab 栈 push 语义。
        .environment(\.openPlayerArtistAction, embedded ? nil : openArtistInPlayer)
        .fullScreenCover(item: $artistPresentation) { presentation in
            playerArtistCover(for: presentation.destination)
        }
        #endif
        // 队列菜单前往专辑/艺人：openDestinationInPlayer 自带
        // 嵌入回退（tab 栈 push），两平台无条件注入。
        .environment(\.openPlayerDestinationAction, openDestinationInPlayer)
    }

    /// 打开音源优选：阻断控件自动收起（sheet 在场期间
    /// moreMenuOpen 为真，关闭时由 sheet 的 onDismiss 复位）。
    func openQualityPicker() {
        // 音源优选面板走 CodaChain 契约（iOS 专属）；macOS 上
        // 胶囊只显示档位，点按不开面板。
        #if os(iOS)
        guard player.currentTrack != nil else { return }
        moreMenuOpen = true
        qualityPickerPresented = true
        activeSheet = .qualityPicker
        #endif
    }

    /// 歌手名点按（播放页内）：按当前曲平台解析歌手页路由
    /// 后在本页之上呈现；不可跳转（无歌手名/平台不支持）
    /// 时无动作，绝不收起播放页。
    private func openArtistInPlayer(_ artist: ArtistRef, for track: Track) {
        guard let destination = player.artistDestination(for: artist, track: track) else { return }
        noteControlsInteraction()
        artistPresentation = PlayerArtistPresentation(destination: destination)
    }

    /// 队列菜单前往专辑/艺人：与歌手名点按同口径——
    /// iPhone 全屏播放页内在播放页之上呈现详情栈；
    /// iPad 嵌入/macOS 回退 tab 栈 push。
    private func openDestinationInPlayer(_ destination: Destination) {
        #if os(iOS)
        if !embedded {
            noteControlsInteraction()
            artistPresentation = PlayerArtistPresentation(destination: destination)
            return
        }
        #endif
        player.openDestination(destination)
    }

    #if os(iOS)
    /// 播放页之上盖的歌手页：自带导航栈（专辑/相似歌手等
    /// 下级页在栈内 push，栈根返回即关掉这一层回到播放
    /// 页）。顶栏锚定与 tab 栈同口径：栈外量状态栏 inset
    /// 注入，抵消隐藏导航栏后多出的 inset。
    private func playerArtistCover(for destination: Destination) -> some View {
        GeometryReader { proxy in
            NavigationStack {
                playerArtistRoot(for: destination)
                    .appDestinations()
                    .background(FullScreenPopGestureInstaller())
                    .containerBackground(Color.black, for: .navigation)
            }
            .environment(\.detailTopBarInset, proxy.safeAreaInsets.top)
        }
        .background { Color.black.ignoresSafeArea() }
        .environment(PlayerService.shared)
        .environment(settings)
    }

    @ViewBuilder
    private func playerArtistRoot(for destination: Destination) -> some View {
        switch destination {
        case .artist(let id, let seedName, let seedAvatarURL):
            ArtistDetailView(artistID: id, seedName: seedName, seedAvatarURL: seedAvatarURL)
        case .lxArtist(let source, let name, let avatarURL, let artistID):
            LXArtistDetailView(source: source, artistName: name, avatarURL: avatarURL,
                               artistID: artistID)
        case .album(let id):
            AlbumDetailView(albumID: id)
        case .lxAlbum(let source, let id, let name, let artistName, let coverURL):
            LXAlbumDetailView(source: source, albumID: id, albumName: name,
                              artistName: artistName, coverURL: coverURL)
        case .playlist(let id):
            PlaylistDetailView(playlistID: id)
        case .toplist(let id):
            PlaylistDetailView(playlistID: id, isToplist: true)
        case .lxPlaylist(let source, let id):
            LXPlaylistDetailView(source: source, playlistID: id)
        default:
            EmptyView()
        }
    }
    #endif

    var hasLyricsColumn: Bool {
        // 歌词门控直读（有歌词或加载中，#139 批 4）：
        // 版式判定读门控两字段，歌词数组替换时整页
        // body 重算一次（播放中数组稳定，多失效有限）。
        (!player.lyricsStore.lyrics.isEmpty || player.lyricsStore.isLoading)
    }

    /// 屏幕常亮（#131）：按 AppSettings 的 PlayerScreenAwakeMode
    /// 决定本页当前是否阻止自动锁屏，经 ScreenAwakeCoordinator
    /// 汇总（不可见/非活跃时自动释放）。
    @MainActor
    private var keepsPlayerScreenAwake: Bool {
        switch appSettings.playerScreenAwakeMode {
        case .disabled:
            false
        case .player:
            true
        case .lyrics:
            showLyricsOnMobile
        case .hiddenLyricsInterface:
            showLyricsOnMobile && controlsHidden
        }
    }

    @MainActor
    private var beatAnalysisTaskID: BeatAnalysisTaskID {
        BeatAnalysisTaskID(
            songKey: player.currentTrack?.playbackKey,
            isPlaybackReady: !player.isBuffering,
            isEnabled: appSettings.playerBackgroundStyle == .flowingLight
                && appSettings.playerBackgroundBeatEffectsEnabled,
            isInBackground: scenePhase == .background
        )
    }

    @MainActor
    private func loadBeatTimeline() async {
        let taskID = beatAnalysisTaskID
        guard taskID.isEnabled else {
            player.meloPlayerStore.clearCurrentSongBeatAnalysis()
            return
        }
        guard !taskID.isInBackground else { return }
        guard taskID.isPlaybackReady, taskID.songKey != nil else {
            return
        }
        await player.meloPlayerStore.analyzeCurrentSongBeats()
    }

    private func close() {
        // 收回信号（F4-10）：程序收回（关闭按钮与
        // 无呈现动作时的回退路径）同样装 Melisma
        // 转场模糊门。
        NotificationCenter.default.post(
            name: .cyanicNowPlayingDismissalBegan, object: nil)
        #if os(iOS)
        if let dismissNowPlayingAction {
            dismissNowPlayingAction()
        } else {
            withAnimation(NowPlayingPresentationMetrics.presentationAnimation) {
                player.showNowPlaying = false
            }
        }
        #else
        player.showNowPlaying = false
        #endif
    }

    /// 左上关闭按钮：宽屏（iPad）显示；手机宽度靠顶部拖动条
    /// 点按与下滑/侧滑收回。
    private func showsCloseChrome(isCompact: Bool) -> Bool {
        #if os(iOS)
        return false
        #else
        return true
        #endif
    }
    // MARK: - Layouts

    @ViewBuilder
    private func phoneLandscapeLayout(size: CGSize) -> some View {
        // Landscape iPhones have very little vertical space.  Keep the
        // title, content and transport areas bounded instead of allowing a
        // maxHeight spacer to push the controls below the visual centre.
        let headerHeight: CGFloat = 48
        // 控件簇实测高（F4-01）：旧写死 92pt 小于实际
        // （Scrubber 轨道 32+间距 6+胶囊行 44=82，传输
        // 行 72，行间距 6，合计 160）必然裁切。改实测：
        // 首帧以构成值 160 兜底，实测落地后以实测为
        // 准，内容区随之扣减；控件收起时高度归零、内
        // 容区扩展占满（实测值保留，恢复时不跳）。
        let controlsHeight: CGFloat = controlsHidden
            ? 0
            : measuredHeight(.landscapeControls, fallback: 160)
        let verticalSpacing: CGFloat = 8
        let contentHeight = max(
            96,
            size.height - headerHeight - controlsHeight - verticalSpacing * 3 - 16
        )
        let artworkSize = min(156, max(84, contentHeight - 18))
        let showsLyricsColumn = landscapeShowsLyrics && hasLyricsColumn

        VStack(spacing: verticalSpacing) {
            // All compact modes use this same title position.  It remains
            // stable when lyrics are toggled and when the device rotates.
            landscapeTrackHeader
                .frame(height: headerHeight, alignment: .leading)

            HStack(alignment: .center, spacing: 18) {
                artworkView(size: artworkSize)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .onTapGesture { noteControlsInteraction() }

                #if os(iOS)
                if showCommentsOnMobile, let track = player.currentTrack {
                    SongCommentsView(track: track)
                        .frame(maxWidth: .infinity, maxHeight: contentHeight)
                        .transition(.opacity)
                } else if showQueueOnMobile {
                    // 横屏队列与竖屏同形态（F4-02）：右列
                    // 换成同一队列层（CompactQueueContent），
                    // 封面留在左列。
                    CompactQueueContent()
                        .frame(maxWidth: .infinity, maxHeight: contentHeight)
                        .simultaneousGesture(
                            TapGesture().onEnded { noteControlsInteraction() }
                        )
                } else if showsLyricsColumn {
                    lyricsColumn
                        .frame(maxWidth: .infinity, maxHeight: contentHeight)
                }
                #else
                if showsLyricsColumn {
                    lyricsColumn
                        .frame(maxWidth: .infinity, maxHeight: contentHeight)
                } else {
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: contentHeight)
                }
                #endif
            }
            .frame(maxWidth: .infinity)
            .frame(height: contentHeight)

            // 评论态控件簇变矮（fix256）：弹性占位吸收
            // 高度差，头部/内容区与四功能键位置全程
            // 固定；非评论态不挂占位，布局与原口径一致。
            // contentHeight 公式已预扣三段间距，含占位
            // 的总高恰好填满，不溢出不露底。
            if showCommentsOnMobile {
                Spacer(minLength: Theme.Spacing.none)
            }

            autoHideControls {
                VStack(spacing: Theme.Spacing.sm) {
                    if !showCommentsOnMobile {
                    NowPlayingScrubber(
                        onShowQuality: { openQualityPicker() },
                        onInteraction: { noteControlsInteraction() },
                        onMenuOpenChange: { open in
                            moreMenuOpen = open
                            if !open { lastControlsInteraction = Date() }
                        },
                        qualityCapsuleOffsetY: -16
                    )
                        .padding(.horizontal, Theme.Spacing.page)
                        .transition(.opacity)
                    }
                    #if os(iOS)
                    // 传输 + 音量（含 AirPlay）+ 功能行
                    // （歌词/评论/悬浮/队列）同行紧凑排
                    // 布（F4-02）：行高由传输键 72 决定，
                    // 音量与功能行 44 居中对齐。
                    HStack(spacing: Theme.Spacing.section) {
                        if !showCommentsOnMobile {
                            CompactTransportControls(onInteraction: { noteControlsInteraction() })
                                // 三键与音质胶囊整体上移 16，居进度/音量中间（2026-12-30）
                                .offset(y: -16)
                                .frame(maxWidth: 320)
                                .transition(.opacity)
                            CompactVolumeControl(onInteraction: { noteControlsInteraction() })
                                // 与三键同行同移 16 保持对齐，功能行不动
                                .offset(y: -16)
                                .frame(maxWidth: .infinity)
                                .transition(.opacity)
                        } else {
                            Spacer(minLength: Theme.Spacing.none)
                        }
                        CompactSecondaryControls(
                            showsLyrics: landscapeShowsLyrics,
                            showsQueue: showQueueOnMobile,
                            showsComments: showCommentsOnMobile,
                            onToggleLyrics: {
                                noteControlsInteraction()
                                toggleLandscapeLyrics()
                            },
                            onToggleQueue: {
                                noteControlsInteraction()
                                toggleAppleMusicQueue()
                            },
                            onComments: {
                                noteControlsInteraction()
                                toggleAppleMusicComments()
                            },
                            onInteraction: { noteControlsInteraction() }
                        )
                        .frame(width: 200)
                    }
                    #else
                    controls
                        .frame(maxWidth: 360)
                    #endif
                }
                .modifier(measureHeight(.landscapeControls))
            }
        }
        .padding(.horizontal, Theme.Spacing.section)
        .padding(.vertical, Theme.Spacing.md)
        .onPreferenceChange(PlayerHeightPreferenceKey.self) { values in
            absorbMeasuredHeights(values)
        }
    }

    #if os(iOS)
    private func toggleLandscapeLyrics() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            if showQueueOnMobile || showCommentsOnMobile {
                showQueueOnMobile = false
                showCommentsOnMobile = false
                landscapeShowsLyrics = true
            } else {
                landscapeShowsLyrics.toggle()
            }
        }
    }
    #endif

    /// 宽屏版式：Apple Music/AMLL 双栏（左封面、右歌词）。
    @ViewBuilder
    private func wideLayout(size: CGSize) -> some View {
        #if os(iOS)
        padSplitLayout(size: size, full: true)
        #else
        regularLayout(size: size)
        #endif
    }

    #if os(iOS)
    /// iPad 双栏右半屏（功能栏还露着）的版式。宽度够就左右分栏，
    /// 太窄才退回竖向排版；不再直接把手机竖屏版式套在 iPad 上。
    @ViewBuilder
    private func padPaneLayout(size: CGSize) -> some View {
        // 横屏（宽大于高）一律走横屏版式；只有竖着且不够宽时才退回竖向排版。
        // 之前按宽度一刀切，iPad 横屏右栏稍窄就把手机竖屏版式硬套上来。
        if size.width > size.height || size.width >= 540 {
            padSplitLayout(size: size, full: false)
        } else {
            compactLayout(size: size)
        }
    }

    /// 宽屏两栏：左边封面 + 右边歌词，底部一整条控制条。
    /// `full` 为 true 时是 iPad 全屏双栏版式（对齐 Apple Music iPad：左栏封面+标题+播控+功能行，右栏独立滚动歌词/队列/评论）。
    private func padSplitLayout(size: CGSize, full: Bool) -> some View {
        let horizontalPadding = full ? max(28, size.width * 0.045) : 20
        let columnSpacing: CGFloat = full ? 40 : 22
        // 全屏左栏贴 Apple Music iPad 量测：1194pt 宽时
        // 左栏约 452，播放态封面贴满左栏宽（图4），
        // 暂停态缩到约 0.73 倍居中于左栏（图1）。
        let leftColumnWidth = full
            ? min(452, max(320, size.width * 0.385))
            : min(420, max(280, size.width * 0.42))
        let artworkLimit = min(leftColumnWidth, size.height * (full ? 0.54 : 0.40))
        let artworkSize = max(180, min(452, artworkLimit))
        // 右列在场：歌词开、或队列/评论打开（队列/评论
        // 占右列，歌词开关只管歌词列本身）。
        let showsRightColumn = padShowsLyrics
            || showQueueOnMobile || showCommentsOnMobile

        return HStack(alignment: .center, spacing: columnSpacing) {
            VStack(spacing: Theme.Spacing.lg) {
                // AM 量测：横屏封面/歌名/歌手/星星/•••
                // 整组与进度条、三键同左移 28 对齐
                // （此前只移条与三键，封面组右偏约 30pt）；
                // 星星/••• 44pt 几何不变、只移位置。
                padSplitArtwork(size: artworkSize)
                    .offset(x: size.width > size.height ? -28 : 0,
                        y: size.width > size.height ? -12 : 0)

                CompactTrackHeader(
                    showsExpandedArtwork: true,
                    menuOpen: $moreMenuOpen,
                    sheetOpen: $headerSheetOpen,
                    controlsHidden: controlsHidden,
                    onControlsInteraction: { noteControlsInteraction() },
                    morphNamespace: headerMorphNamespace,
                    marqueeFrozen: marqueeMorphFrozen
                )
                .offset(x: size.width > size.height ? -28 : 0)

                autoHideControls {
                    // 控件紧凑排布（Apple Music iPad 同款）：
                    // 评论态左半区同样保留进度条、音质胶囊、
                    // 播放控件、音量条与 AirPlay，不再藏起。
                    VStack(spacing: Theme.Spacing.sm) {
                        NowPlayingScrubber(
                            onShowQuality: { openQualityPicker() },
                            onInteraction: { noteControlsInteraction() },
                            onMenuOpenChange: { open in
                                moreMenuOpen = open
                                if !open { lastControlsInteraction = Date() }
                            },
                            qualityCapsuleOffsetY: -16,
                            trackHeight: 7
                        )
                        // AM 量测：横屏进度条左端较现状左移
                        // 约 28、长度收 8（两侧各 4），与图2
                        // 端点对齐；只移条，标题/封面不动。
                        .padding(.horizontal, 4)
                        .offset(x: -28)
                        CompactTransportControls(
                            onInteraction: { noteControlsInteraction() },
                            keySpacing: size.width > size.height ? 66 : 36,
                            playSymbolSize: size.width > size.height ? 38 : 42,
                            skipSymbolSize: size.width > size.height ? 39 : 28,
                            melismaSkipStage: size.width > size.height ? 65 : 47
                        )
                        // 三键照 AM 横屏量测：与进度/音量条
                        // 同左移 28 对齐条中心（上一包只移条
                        // 致三键右偏约 34pt 错位），上移 28
                        // 使圆心居进度—音量正中间；圆心距
                        // 52+66=118 与 AM 一致。
                        .offset(
                            x: size.width > size.height ? -28 : 0,
                            y: size.width > size.height ? -28 : -16
                        )
                        CompactVolumeControl(onInteraction: { noteControlsInteraction() })
                        // 音量轨道长度已与 AM 一致，整体左移
                        // 28 对齐图2端点（喇叭图标随行同移）；
                        // 横屏再上移 24 对齐 AM 音量行高
                        // （量测 Cyanic 低约 31pt）。
                        .offset(
                            x: -28,
                            y: size.width > size.height ? -24 : 0
                        )
                    }
                }
            }
            .frame(width: leftColumnWidth)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

            if showsRightColumn {
                padSplitLyrics
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // AM 量测：横屏歌词区左缘较 Cyanic
                    // 左约 55pt，左移 40 靠拢（留列距
                    // 防压封面组）；竖屏不动。
                    .offset(x: size.width > size.height ? -40 : 0)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.top, chromeTopPadding + 12)
        .padding(.bottom, full ? 28 : 16)
        // 歌词/评论/悬浮/队列四键放歌词区右下（Apple
        // Music iPad 同款）；关歌词后仍钉右下角可重开，
        // 评论态上移避开底部回复框。控件自动收起时
        // 同步渐隐。
        .overlay(alignment: .bottomTrailing) {
            if !controlsHidden {
                CompactSecondaryControls(
                    showsLyrics: padShowsLyrics
                        && !showQueueOnMobile && !showCommentsOnMobile,
                    showsQueue: showQueueOnMobile,
                    showsComments: showCommentsOnMobile,
                    onToggleLyrics: {
                        noteControlsInteraction()
                        withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) {
                            if showQueueOnMobile || showCommentsOnMobile {
                                showQueueOnMobile = false
                                showCommentsOnMobile = false
                                padShowsLyrics = true
                            } else {
                                padShowsLyrics.toggle()
                            }
                        }
                    },
                    onToggleQueue: {
                        noteControlsInteraction()
                        withAnimation(AppAnimation.standard) {
                            showCommentsOnMobile = false
                            showQueueOnMobile.toggle()
                        }
                    },
                    onComments: {
                        noteControlsInteraction()
                        withAnimation(AppAnimation.standard) {
                            showQueueOnMobile = false
                            showCommentsOnMobile.toggle()
                        }
                    },
                    onInteraction: { noteControlsInteraction() }
                )
                .frame(width: 232)
                .padding(.trailing, full ? 36 : 16)
                .padding(.bottom, showCommentsOnMobile ? 96 : 24)
                .transition(.opacity)
            }
        }
        .animation(
            .spring(response: 0.45, dampingFraction: 0.86),
            value: showsRightColumn
        )
    }

    @ViewBuilder
    private func padSplitArtwork(size: CGFloat) -> some View {
        artworkView(size: size, pausedScale: 0.73)
            .contentShape(Rectangle())
            .onTapGesture {
                if controlsHidden {
                    noteControlsInteraction()
                    return
                }
                withAnimation(AppAnimation.standard) {
                    showQueueOnMobile = false
                    showCommentsOnMobile = false
                }
            }
    }

    @ViewBuilder
    private var padSplitLyrics: some View {
        if showCommentsOnMobile, let track = player.currentTrack {
            SongCommentsView(track: track)
                .transition(.opacity)
        } else if showQueueOnMobile {
            CompactQueueContent()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .simultaneousGesture(
                    TapGesture().onEnded { noteControlsInteraction() }
                )
                .transition(.opacity)
        } else {
            IOSImmersiveLyricsColumn(
                isInterfaceHidden: controlsHidden,
                stageActive: melismaStageActive,
                onInterfaceInteraction: { noteControlsInteraction() }
            )
        }
    }
    #endif

    private func regularLayout(size: CGSize) -> some View {
        // Everything below the artwork needs ~300pt; shrink the artwork on
        // short displays (iPhone landscape) instead of clipping it.
        let artworkSize = max(120, min(340, size.width * 0.32, size.height - 300))
        return HStack(spacing: Theme.Spacing.none) {
            leftColumn(artworkSize: artworkSize)
                .frame(maxWidth: .infinity)
            if hasLyricsColumn {
                lyricsColumn
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 48)
        .padding(.vertical, size.height < 500 ? 16 : 24)
    }

    @ViewBuilder
    private func compactLayout(size: CGSize) -> some View {
        #if os(iOS)
        appleMusicCompactLayout(size: size)
        #else
        regularLayout(size: size)
        #endif
    }
    // MARK: - Views

    private func sourceName(_ source: String?) -> String {
        LXCatalogPlatform.displayName(for: source)
    }

    /// iPad 竖屏判定：设备为 pad 且高大于宽（全屏
    /// 834×1194 与双栏右栏竖向窗格同口径）。横屏
    /// （宽大于高）仍走双栏，iPhone 永不命中。
    private func isPadPortrait(size: CGSize) -> Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad
            && size.height > size.width
        #else
        return false
        #endif
    }

    private func isPhoneLandscape(size: CGSize) -> Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone
            && size.width > size.height
        #else
        return false
        #endif
    }

    func artworkView(size: CGFloat, pausedScale: CGFloat = 0.78) -> some View {
        Group {
            if let artworkImage {
                Image(platformImage: artworkImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Rectangle()
                    .fill(.white.opacity(0.06))
                    .overlay(
                        Image(systemName: "music.note")
                            .font(.system(size: 48, weight: .light))
                            .foregroundStyle(.white.opacity(0.3))
                    )
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
        .shadow(color: .black.opacity(0.35), radius: 28, y: 12)
        // 与沉浸封面同口径：播放全尺寸、暂停约 0.78 倍
        // （暂停缩小关闭时保持全尺寸，#131）。
        .scaleEffect(player.isPlaying || !appSettings.shrinksPausedArtwork ? 1 : pausedScale)
        .animation(AppAnimation.bouncy, value: player.isPlaying)
        .animation(AppAnimation.bouncy, value: appSettings.shrinksPausedArtwork)
    }

    var trackMetaView: some View {
        VStack(alignment: .leading, spacing: 5) {
            PlayerTitleRow(
                name: player.currentTrack?.name ?? "",
                vipLevel: player.currentTrack?.vipLevel ?? 0,
                titleSize: 21,
                centered: false,
                resetToken: player.currentTrack?.playbackKey,
                marqueeFrozen: marqueeMorphFrozen
            )
            PlayerArtistLink(font: AppFont.font(size: 13.5), opacity: 0.65,
                             uiFont: AppFont.uiFont(size: 13.5), centered: false,
                             marqueeFrozen: marqueeMorphFrozen)
        }
        .frame(maxWidth: 400, alignment: .leading)
    }

    /// Compact player metadata deliberately omits the source/album helper
    /// line.  The source is still shown in the quality sheet, while the
    /// player keeps one stable large title + artist header.
    private var compactTrackMetaView: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
            PlayerTitleRow(
                name: player.currentTrack?.name ?? "",
                vipLevel: player.currentTrack?.vipLevel ?? 0,
                titleSize: 21,
                centered: false,
                resetToken: player.currentTrack?.playbackKey,
                marqueeFrozen: marqueeMorphFrozen
            )
            PlayerArtistLink(font: AppFont.font(size: 13.5), opacity: 0.65,
                             uiFont: AppFont.uiFont(size: 13.5), centered: false,
                             marqueeFrozen: marqueeMorphFrozen)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // contentShape 让标题/歌手旁边的空白也算头部区域。
        .contentShape(Rectangle())
        .onTapGesture { noteControlsInteraction() }
    }

    /// The landscape header intentionally contains only the stable song
    /// identity.  Action capsules belong to the transport area; putting them
    /// under the artwork made the title wrap and pushed the controls down.
    private var landscapeTrackHeader: some View {
        VStack(alignment: .leading, spacing: 3) {
            PlayerTitleRow(
                name: player.currentTrack?.name ?? "",
                vipLevel: player.currentTrack?.vipLevel ?? 0,
                titleSize: 20,
                centered: false,
                resetToken: player.currentTrack?.playbackKey,
                marqueeFrozen: marqueeMorphFrozen
            )
            PlayerArtistLink(font: AppFont.font(size: 13.5), opacity: 0.65,
                             uiFont: AppFont.uiFont(size: 13.5),
                             marqueeFrozen: marqueeMorphFrozen)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { noteControlsInteraction() }
    }
}

/// Title plus VIP badge. The badge is pinned after the name and never scrolls.
/// A VIP song gives the marquee a narrower lane so the badge stays visible.
/// 长歌名溢出即跑马灯（#106：字号恒定、不缩字号、不截断），
/// 文本列限宽不变（不压星星与 •••）。
struct PlayerTitleRow: View {
    let name: String
    let vipLevel: Int
    let titleSize: CGFloat
    var centered = false
    /// 跑马灯重置令牌（当前曲 playbackKey）。
    var resetToken: String? = nil
    /// 形变期冻结跑马灯（F4-16）。
    var marqueeFrozen: Bool = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(name)
                .font(AppFont.font(size: titleSize, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            LoopMarqueeText(
                text: name,
                font: AppFont.font(size: titleSize, weight: .semibold),
                uiFont: AppFont.uiFont(size: titleSize, weight: .semibold),
                color: .white,
                frozen: marqueeFrozen,
                resetToken: resetToken
            )
        }
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
        .clipped()
    }
}
