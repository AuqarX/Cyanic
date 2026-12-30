import SwiftUI
import MelismaControls
#if os(iOS)
import MediaPlayer
import UIKit
#endif

/// 播放页控件（#139 自 NowPlayingView.swift 机械拆分，行为不变）：
/// 控件自动收起、••• 菜单、传输/音量/次级控件与进度条。


/// 播放页 ••• 菜单内容（共享）：播放页与 iPad 迷你栏
/// 同一菜单、同一动作；需 sheet 的动作经 onSheet 交回
/// 宿主呈现，迷你栏不展开播放页也能用全项。
struct NowPlayingMoreMenuContent: View {
    enum Sheet: String, Identifiable {
        case addToPlaylist
        case lyricPoster
        case lyricsOptions
        case playbackSettings
        case downloads
        var id: String { rawValue }
    }

    let track: Track
    let onSheet: (Sheet) -> Void
    private var player: PlayerService { PlayerService.shared }

    var body: some View {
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
                onSheet(.addToPlaylist)
            } label: {
                Label("加入歌单", systemImage: "music.note.list")
            }
        }

#if os(iOS)
        Section {
            Button {
                onSheet(.lyricPoster)
            } label: {
                Label("分享歌词海报", systemImage: "text.quote")
            }
        }
#endif

        Section {
            MeloXLyricsSourceMenu()
#if os(iOS)
            Button {
                PlayerService.shared.floatingLyricsController.toggle()
            } label: {
                let active = PlayerService.shared.floatingLyricsController.isActive
                Label(active ? "关闭悬浮歌词" : "悬浮歌词", systemImage: active ? "pip.exit" : "pip.enter")
            }
#endif
            Button {
                onSheet(.lyricsOptions)
            } label: {
                Label("歌词设置", systemImage: "slider.horizontal.3")
            }
            Button {
                onSheet(.playbackSettings)
            } label: {
                Label("播放设置", systemImage: "play.circle")
            }
        }

        Section {
            SleepTimerMenu()
            Button { player.queueSimilarSongs() } label: { Label("播放相似歌曲", systemImage: "wand.and.stars") }
        }

#if os(iOS)
        Section {
            Button {
                onSheet(.downloads)
            } label: {
                Label("下载歌曲", systemImage: "arrow.down.circle")
            }
        }
#endif
    }
}

extension NowPlayingView {

    // MARK: - 底部控件自动收起

    /// 任意用户交互（点按、拖动、滚动歌词、切歌）都走这里：
    /// 控件已收起时先恢复，并重置收起计时。
    func noteControlsInteraction() {
        lastControlsInteraction = Date()
        if controlsHidden {
            withAnimation(controlsHideAnimation) { controlsHidden = false }
        }
        // 自动隐藏环是事件驱动的：交互后重启计时，
        // 否则环可能正处在隐藏后的长睡里。
        startControlsAutoHideLoop()
    }

    private var controlsHideAnimation: Animation {
        #if os(iOS)
        Theme.Animation.gated(
            Theme.Animation.smooth,
            reduceMotion: UIAccessibility.isReduceMotionEnabled
        )
        #else
        Theme.Animation.smooth
        #endif
    }

    /// 收起被阻断的情形：暂停、弹窗/菜单打开、拖动进度中、
    /// iPad 双栏嵌入、VoiceOver 开启。阻断期间控件保持可见，
    /// 且计时持续重置，解除阻断后重新等满约 4 秒才收起。
    private var controlsAutoHideBlocked: Bool {
        // isScrubbing 为 PlayerService 普通变量（非
        // @Published，无发布者可镜像）：本判定由收起
        // 环在期限/500ms 节点现读实时值，拖动开始
        // 后至多一个环周期即阻断收起，不需要反应式
        // 镜像。
        if embedded || !player.isPlaying || activeSheet != nil
            || artistPresentation != nil
            || showQueueOnMobile || showCommentsOnMobile
            || moreMenuOpen || headerSheetOpen
            || player.isScrubbing {
            return true
        }
        #if os(iOS)
        if UIAccessibility.isVoiceOverRunning { return true }
        #endif
        return false
    }

        /// F4-16：形变窗内冻结跑马灯，窗后自冻结处
    /// 恢复（LoopMarqueeText 的 frozen 语义）；重复
    /// 触发只顺延解冻，不重启停留计时。
    func freezeMarqueeBriefly(milliseconds: Int) {
        marqueeMorphFrozen = true
        marqueeFreezeTask?.cancel()
        marqueeFreezeTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(milliseconds))
            guard !Task.isCancelled else { return }
            marqueeMorphFrozen = false
        }
    }

    func startControlsAutoHideLoop() {
        #if os(iOS)
        controlsAutoHideTask?.cancel()
        controlsAutoHideTask = nil
        // 后台不启动本环：scenePhase 回到 active 时由
        // onChange 重启，省去后台每 5 秒醒来空转的唤醒。
        guard scenePhase == .active else { return }
        // 事件驱动而非 250 ms 轮询：睡到隐藏期限再判定；
        // 隐藏后长睡，交互时 noteControlsInteraction 重启
        // 本环。
        controlsAutoHideTask = Task { @MainActor in
            while !Task.isCancelled {
                if scenePhase != .active {
                    controlsAutoHideTask = nil
                    return
                }
                if controlsAutoHideBlocked {
                    lastControlsInteraction = Date()
                    if controlsHidden {
                        withAnimation(controlsHideAnimation) { controlsHidden = false }
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                    continue
                }
                let delay = appSettings.lyricsStyle == .appleMusic
                    ? max(appSettings.appleMusicLyricsInterfaceAutoHideDelay, 1)
                    : 4
                let remaining = delay - Date().timeIntervalSince(lastControlsInteraction)
                if remaining > 0 {
                    try? await Task.sleep(for: .seconds(remaining))
                    continue
                }
                if !controlsHidden {
                    withAnimation(controlsHideAnimation) { controlsHidden = true }
                }
                try? await Task.sleep(for: .seconds(30))
            }
        }
        #endif
    }

    /// 底部控件簇的统一收起包装：收起时整簇渐隐并轻微下移
    /// 离开布局，上方歌词/封面区随之平滑扩展；恢复时反向。
    @ViewBuilder
    func autoHideControls<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        if !controlsHidden {
            content()
                // 与自动收起的 transition 叠乘、互不冲突。
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

    /// Beans-style overflow menu for the player layouts.  The
    /// heart is intentionally local so every LX track can be saved without a
    /// provider login; provider account likes remain a separate feature.
    /// 右上星星与 ••• 为裸字形按钮（无圆形衬底，
    /// 2026-12-18 用户定版），命中区恒 44pt。

    var nowPlayingMoreMenu: some View {
        Menu {
            Group {
                if let track = player.currentTrack {
                    nowPlayingMoreMenuContent(track)
                }
            }
            // 菜单展开期间不自动收起控件；关闭后重新计时。
            .onAppear { moreMenuOpen = true }
            .onDisappear {
                moreMenuOpen = false
                lastControlsInteraction = Date()
            }
        } label: {
            // 与星星同组件（裸字形，44pt 命中区）；展开菜单仍走系统 Menu 液态玻璃。
            PlayerBareGlyph {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("更多播放操作")
        .accessibilityHint("收藏、分享、加入歌单、歌词和下载")
    }

    /// ••• 菜单布局（#136 定版）：首排三键（收藏/分享/
    /// 加入歌单），其后按 Section 分组——分享歌词海报；
    /// 歌词来源/歌词设置；定时关闭/播放相似歌曲；下载歌曲。
    /// 歌词样式切换与逐字开关在设置页，菜单内不重复设入口。
    /// 内容抽为共享组件，iPad 迷你栏 ••• 复用同一菜单，
    /// sheet 由各自宿主呈现。
    @ViewBuilder
    private func nowPlayingMoreMenuContent(_ track: Track) -> some View {
        NowPlayingMoreMenuContent(track: track) { sheet in
            switch sheet {
            case .addToPlaylist: activeSheet = .addToPlaylist
            case .lyricPoster: activeSheet = .lyricPoster
            case .lyricsOptions: activeSheet = .lyricsOptions
            case .playbackSettings: activeSheet = .playbackSettings
            case .downloads: activeSheet = .downloads
            }
        }
    }

    func leftColumn(artworkSize: CGFloat) -> some View {
        VStack(spacing: 26) {
            artworkView(size: artworkSize)
            trackMetaView

            autoHideControls {
                VStack(spacing: 18) {
                    NowPlayingScrubber(
                        onShowQuality: { openQualityPicker() },
                        onInteraction: { noteControlsInteraction() },
                        onMenuOpenChange: { open in
                            moreMenuOpen = open
                            if !open { lastControlsInteraction = Date() }
                        }
                    )
                        .frame(maxWidth: 440)
                    controls
                }
            }

        }
        .frame(maxHeight: .infinity, alignment: .center)
        .padding(.trailing, hasLyricsColumn ? 30 : 0)
    }

    var controls: some View {
        // Keep the bottom row focused on transport. Shuffle, repeat, AirPlay,
        // lyrics and collection actions live in the top-right overflow menu.
        // Melisma 弹簧控件开启时三键换形变/接力控件，
        // 命中框与圆形衬底几何不变（2026-12-18 全量接入）。
        HStack(spacing: Theme.Spacing.none) {
            if player.isFMMode {
                circleButton(icon: "trash", size: 18) {
                    player.fmTrash()
                }
                .frame(maxWidth: .infinity)
            } else if appSettings.melismaControlsEnabled {
                SkipButton(
                    direction: .previous,
                    configuration: MelismaTransport.configuration(
                        settings: appSettings,
                        tint: .white.opacity(0.8),
                        hitSize: 40,
                        playSymbolSize: 25,
                        skipSymbolSize: 34
                    )
                ) {
                    player.previous()
                }
                .background(.white.opacity(0.1), in: Circle())
                .frame(maxWidth: .infinity)
            } else {
                circleButton(icon: "backward.fill", size: 20) {
                    player.previous()
                }
                .frame(maxWidth: .infinity)
            }

            playPauseButton
                .frame(maxWidth: .infinity)

            if appSettings.melismaControlsEnabled {
                SkipButton(
                    direction: .next,
                    configuration: MelismaTransport.configuration(
                        settings: appSettings,
                        tint: .white.opacity(0.8),
                        hitSize: 40,
                        playSymbolSize: 25,
                        skipSymbolSize: 34
                    )
                ) {
                    player.next()
                }
                .background(.white.opacity(0.1), in: Circle())
                .frame(maxWidth: .infinity)
            } else {
                circleButton(icon: "forward.fill", size: 20) {
                    player.next()
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var playPauseButton: some View {
        ZStack {
            Circle()
                .fill(.white)
                .frame(width: 68, height: 68)
                .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
            if appSettings.melismaControlsEnabled {
                PlayPauseButton(
                    isPlaying: player.isPlaying,
                    configuration: MelismaTransport.configuration(
                        settings: appSettings,
                        tint: .black.opacity(0.85),
                        hitSize: 68,
                        playSymbolSize: 25,
                        skipSymbolSize: 34
                    )
                ) {
                    player.togglePlayPause()
                }
            } else {
                Button {
                    player.togglePlayPause()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 25, weight: .bold))
                        .foregroundStyle(.black.opacity(0.85))
                        .contentTransition(.opacity)
                        .frame(width: 68, height: 68)
                        .contentShape(Circle())
                }
                .buttonStyle(.pressable)
            }
        }
    }

    private func circleButton(icon: String, size: CGFloat,
                              tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(tint ?? .white.opacity(0.8))
                .frame(width: 40, height: 40)
                .background(.white.opacity(0.1), in: Circle())
        }
        .buttonStyle(.pressable)
    }

}

/// 沉浸歌词左下翻译开关（Apple Music 式）：仅当前歌词带
/// 翻译行时出现，绑定 MeloX 既有翻译状态（与歌词设置页
/// 双向同步、跨歌保留）。沉浸态常驻，不随控件渐隐消失。
struct LyricsTranslationToggleButton: View {
    /// 点按交互回调（播放页重置收起计时；沉浸态
    /// 常驻键，收起状态下点按同时恢复控件）。
    var onControlsInteraction: (() -> Void)? = nil

    var body: some View {
        // 歌词层叶子直读 @Observable 歌词库：翻译
        // 可用性变化只失效本按钮，不牵连播放页。
        if PlayerService.shared.lyricsStore.lyrics.contains(where: \.hasTranslation) {
            let enabled = AppSettings.shared.lyricsTranslationEnabled
            Button {
                onControlsInteraction?()
                AppSettings.shared.lyricsTranslationEnabled.toggle()
            } label: {
                // 与 ••• 同组件（裸字形，44pt 命中区）。字形为
                // 用户基准图提取的模板图（图5：左气泡描边+A、
                // 右气泡实心+文镂空；描边版右气泡改描边+文
                // 描边），字形宽占原圆径 0.72（图5 量测），
                // 画布内占比 0.86，故图框 37pt（裸字形后尺寸不变）。
                PlayerBareGlyph {
                    Image("TranslateGlyphFilled")
                        .resizable()
                        .renderingMode(.template)
                        .scaledToFit()
                        .foregroundStyle(enabled ? Color.black.opacity(0.85) : .white.opacity(0.95))
                        .frame(width: 29, height: 29)
                        .frame(width: 38, height: 38)
                        .background(
                            enabled ? Color.white : Color.white.opacity(0.14),
                            in: Circle()
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    enabled ? Color.clear : Color.white.opacity(0.28),
                                    lineWidth: 0.6
                                )
                        )
                }
            }
            .buttonStyle(.pressable)
            // 遮蔽歌词列祖先长按（切换歌词样式），长按按钮不误触发。
            .onLongPressGesture(minimumDuration: 0.45) {}
            .accessibilityLabel(enabled ? "隐藏歌词翻译" : "显示歌词翻译")
            .accessibilityAddTraits(enabled ? .isSelected : [])
            .accessibilityIdentifier("lyricsTranslationToggle")
        }
    }

}

/// 播放页裸字形共享组件：星星 / ••• / 翻译开关只保留
/// 字形本身、无圆形衬底（与传输三键同为裸字形风格，
/// 2026-12-18 用户定版）；44pt 透明命中区恒定，字形
/// 居中，尺寸由各调用点字形决定。
struct PlayerBareGlyph<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}

#if os(iOS)

#endif

/// 曲目收藏的共享状态与切换逻辑：星星按钮与各处 ••• 菜单
/// 共用。本地优先：点按先更新本地收藏并即时显示，随后
/// 异步官方同步（写→回读验证）；同步失败保留本地意图并
/// 进待同步队列，反馈条说明真实原因。显示状态 = 本地
/// 明确意图优先，其次官方镜像。
@MainActor
enum TrackFavoriteAction {
    static func isLiked(_ track: Track) -> Bool {
        if let intent = PendingFavoriteSyncStore.shared.intent(for: track) {
            return intent
        }
        if let official = OfficialCollectionsService.trackLikedState(track) {
            return official || FavoritesStore.shared.contains(track)
        }
        return FavoritesStore.shared.contains(track)
    }

    static func toggle(_ track: Track) {
        setLiked(track, liked: !isLiked(track))
    }

    static func setLiked(_ track: Track, liked target: Bool) {
        // 本地意图立即落盘，星星/红心立刻跟随，不等官方。
        FavoritesStore.shared.setTrack(track, liked: target)
        guard let platform = OfficialCollectionsService.trackPlatform(track) else {
            #if os(iOS)
            // fix192：桌面小组件星星与 App 内收藏同步翻面。
            PlayerService.shared.republishWidgetState()
            #endif
            FeedbackCenter.shared.show(target ? "已收藏" : "已取消收藏", kind: .success)
            return
        }
        PendingFavoriteSyncStore.shared.record(track, liked: target, platform: platform)
        #if os(iOS)
        // fix192：record 之后再重发——isLiked 先读待同步意图，
        // 取消收藏时官方镜像为 true 也能正确翻面。
        PlayerService.shared.republishWidgetState()
        #endif
        guard OfficialCollectionsService.isLoggedIn(platform) else {
            FeedbackCenter.shared.show(target ? "已收藏" : "已取消收藏", kind: .success)
            return
        }
        Task { @MainActor in
            let (ok, reason) = await PendingFavoriteSyncStore.shared.syncNow(
                kind: "track", source: platform.rawValue, providerID: track.playbackKey)
            if ok {
                FeedbackCenter.shared.show(target ? "已收藏" : "已取消收藏", kind: .success)
            } else {
                FeedbackCenter.shared.show(target
                    ? "已收藏，官方同步失败（\(reason ?? "请稍后重试")）"
                    : "已取消收藏，官方同步失败（\(reason ?? "请稍后重试")）", kind: .failure)
            }
        }
    }
}

/// 收藏星星按钮（Apple Music 式）：••• 左侧的独立裸字形
/// 按钮，命中区与 ••• 对齐。点按即收藏并恢复控件、
/// 重置收起计时（收起/在场同口径）。
struct TrackFavoriteStarButton: View {
    private var player = PlayerService.shared
    private var favorites = FavoritesStore.shared
    private var account = AccountStore.shared
    private var cloudFavorites = CloudFavoriteStore.shared
    private var pendingSync = PendingFavoriteSyncStore.shared
    private var settings = SettingsManager.shared
    @State private var isToggling = false

    /// 当前活跃平台（与「我的」页 activeProfilePlatform、
    /// IOSMainWindow padHomePlatform 同口径）。body 读它
    /// 登记 @Observable 追踪：点头像轮换平台写
    /// homeRecommendationMode/Platform 后星星立即失效
    /// 重算、按新平台重查当前曲收藏态。此前星星不读
    /// settings，切平台不触发重绘、收藏态滞后。
    private var activeProfilePlatform: LXCatalogPlatform {
        settings.homeRecommendationMode == .netease ? .wy : settings.homeRecommendationPlatform
    }

    var onControlsInteraction: (() -> Void)? = nil

    init(onControlsInteraction: (() -> Void)? = nil) {
        self.onControlsInteraction = onControlsInteraction
    }

    var body: some View {
        // 收藏按钮不参与无操作渐隐（#97 用户要求）：控件
        // 渐隐后星星始终可见可点，点按直接收藏/取消并
        // 顺带重置渐隐计时。
        if let track = player.currentTrack {
            let activePlatform = activeProfilePlatform
            let liked = TrackFavoriteAction.isLiked(track)
            Button {
                onControlsInteraction?()
                guard !isToggling else { return }
                isToggling = true
                TrackFavoriteAction.toggle(track)
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(600))
                    isToggling = false
                }
            } label: {
                PlayerBareGlyph {
                    starGlyph(liked: liked)
                }
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(liked ? "取消收藏" : "收藏歌曲")
            .accessibilityAddTraits(liked ? .isSelected : [])
            .accessibilityIdentifier("trackFavoriteStar")
            // 官方喜欢索引未回读过的平台，切歌或切平台时
            // 补回读一次，星星随后按该平台官方状态亮/灭
            // （回读失败保持本地镜像）。task id 纳入活跃
            // 平台：播放中点头像切到当前曲所属平台时重跑
            // 本任务重查。网易云分片平日由资料库刷新喂数、
            // 切歌不单独回读（防限流，原口径），仅当活跃
            // 平台即网易云时放行补回读。
            .task(id: "\(track.playbackKey)|\(activePlatform.rawValue)") {
                guard let platform = OfficialCollectionsService.trackPlatform(track),
                      platform != .wy || platform == activePlatform,
                      OfficialCollectionsService.isLoggedIn(platform),
                      !CloudFavoriteStore.shared.hasLoaded(platform) else { return }
                try? await CloudFavoriteStore.shared.refreshPlatform(platform)
            }
        }
    }

    private func starGlyph(liked: Bool) -> some View {
        // 命中区由 PlayerBareGlyph 统一 44pt；星形字形 20pt。
        // 已收藏实心白、未收藏空心白。
        Image(systemName: liked ? "star.fill" : "star")
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(.white)
    }
}

#if os(iOS)
struct CompactTransportControls: View {
    private var player = PlayerService.shared
    @Environment(AppSettings.self) private var settings
    /// 任意键点按的交互回调（播放页重置控件收起计时；
    /// 整页 simultaneous TapGesture 已移除，见
    /// MelismaTransportControls 注释）。
    var onInteraction: (() -> Void)? = nil
    /// 三键间距：iPhone 恒 48；iPad 横屏照 AM 量测传 66。
    var keySpacing: CGFloat = 48
    /// 播放/跳曲字形尺寸（经典版字号）：默认 42/28；
    /// iPad 横屏照 AM 量测传 38/39（跳曲字形约 43×24、
    /// 播放字形约 34×38）。
    var playSymbolSize: CGFloat = 42
    var skipSymbolSize: CGFloat = 28
    /// Melisma 跳曲字形舞台：默认 47；iPad 横屏传 65，
    /// 使跳曲字形放大到 AM 量测宽约 43。
    var melismaSkipStage: CGFloat = 47

    init(
        onInteraction: (() -> Void)? = nil,
        keySpacing: CGFloat = 48,
        playSymbolSize: CGFloat = 42,
        skipSymbolSize: CGFloat = 28,
        melismaSkipStage: CGFloat = 47
    ) {
        self.onInteraction = onInteraction
        self.keySpacing = keySpacing
        self.playSymbolSize = playSymbolSize
        self.skipSymbolSize = skipSymbolSize
        self.melismaSkipStage = melismaSkipStage
    }

    var body: some View {
        // Melisma 弹簧控件（2026-12-18 全量接入）：开启时
        // 三键换形变/接力控件，几何与下方经典版逐项一致；
        // 关闭回退经典字形。
        if settings.melismaControlsEnabled {
            MelismaTransportControls(
                onInteraction: onInteraction,
                keySpacing: keySpacing,
                playSymbolSize: playSymbolSize,
                melismaSkipStage: melismaSkipStage
            )
        } else {
            classicTransportControls
        }
    }

    private var classicTransportControls: some View {
        // 官方同款：三键居中成簇（间距 48），上一首/下
        // 一首字形 28（框 48×52）、播放字形 42（框 56×56）。
        HStack(spacing: keySpacing) {
            Button {
                onInteraction?()
                if player.isFMMode {
                    PlayerService.shared.fmTrash()
                } else {
                    PlayerService.shared.previous()
                }
            } label: {
                Image(systemName: player.isFMMode ? "trash" : "backward.fill")
                    .font(.system(size: skipSymbolSize, weight: .semibold))
                    .frame(width: 48, height: 52)
            }
            .accessibilityLabel(player.isFMMode ? "不喜欢" : "上一首")

            Button {
                onInteraction?()
                PlayerService.shared.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: playSymbolSize, weight: .bold))
                    .contentTransition(.opacity)
                    .frame(width: 56, height: 56)
            }
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

            Button {
                onInteraction?()
                PlayerService.shared.next()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: skipSymbolSize, weight: .semibold))
                    .frame(width: 48, height: 52)
            }
            .accessibilityLabel("下一首")
        }
        .frame(maxWidth: .infinity)
        .foregroundStyle(.white)
        .buttonStyle(.pressable)
    }
}

struct CompactVolumeControl: View {
    /// 音量拖动也算用户交互：回调播放页重置控件收起计时。
    var onInteraction: (() -> Void)? = nil
    /// AirPlay 是否挂音量行右端：iPad 竖屏版式把
    /// AirPlay 移到底部三键中间，此处关掉。
    var showsRoutePicker = false
    /// 音量轨道与进度条同宽两端对齐（iPad 竖屏，
    /// 2026-12-30 用户令）：轨道占满行宽，喇叭图标
    /// 移到轨道两端外侧。默认关，其余版式不变。
    var alignTrackToEdges = false

    init(
        onInteraction: (() -> Void)? = nil,
        showsRoutePicker: Bool = false,
        alignTrackToEdges: Bool = false
    ) {
        self.onInteraction = onInteraction
        self.showsRoutePicker = showsRoutePicker
        self.alignTrackToEdges = alignTrackToEdges
    }

#if os(iOS)
    var body: some View {
        Group {
            if alignTrackToEdges {
                // 轨道占满行宽与进度条两端同一竖线，喇叭
                // 图标挂轨道两端外侧（边距区内，不挤轨道）。
                MPSystemVolumeSlider(onInteraction: onInteraction)
                    .frame(height: 40)
                    .overlay(alignment: .leading) {
                        Image(systemName: "speaker.fill")
                            .font(.system(size: 12))
                            .offset(x: -26)
                    }
                    .overlay(alignment: .trailing) {
                        Image(systemName: "speaker.wave.3.fill")
                            .font(.system(size: 15))
                            .offset(x: 30)
                    }
            } else {
                HStack(spacing: Theme.Spacing.xxl) {
                    Image(systemName: "speaker.fill")
                        .font(.system(size: 12))
                    MPSystemVolumeSlider(onInteraction: onInteraction)
                        .frame(height: 40)
                    Image(systemName: "speaker.wave.3.fill")
                        .font(.system(size: 15))
                    if showsRoutePicker {
                        // 官方同款：AirPlay 在音量行右端。
                        RoutePickerButton(
                            diameter: 44, glyphSize: 20, onInteraction: onInteraction
                        )
                    }
                }
            }
        }
        // 行高钉死 44（与 AirPlay 圆钮直径一致，即改前
        // HStack 的实际高度，静止位置不变）：音量行高度
        // 不再随 MPVolumeView 的内在尺寸协商浮动，控件簇
        // 实测高度在播放/暂停、队列开合、控件收起/恢复
        // 各状态下恒定，封面缩放动画与实测高度反馈环都
        // 牵动不到音量条的位置与几何。
        .frame(height: 44)
        .foregroundStyle(.white.opacity(0.65))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("系统音量")
    }
#else
    private var player = PlayerService.shared
    @State private var isDragging = false

    var body: some View {
        HStack(spacing: Theme.Spacing.xxl) {
            Image(systemName: "speaker.fill")
                .font(.system(size: 13))
            // One GeometryReader with the gesture on the ZStack. A nested
            // GeometryReader (the old TranslucentSliderTrack) silently dropped
            // the drag, so the volume slider did nothing (#37).
            GeometryReader { geo in
                let width = geo.size.width
                let fraction = min(max(CGFloat(player.volume), 0), 1)
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.28))
                    Capsule().fill(.white.opacity(0.78))
                        .frame(width: width * fraction)
                }
                .frame(height: isDragging ? 13 : 8)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            isDragging = true
                            onInteraction?()
                            updateVolume(at: value.location.x, width: width)
                        }
                        .onEnded { value in
                            updateVolume(at: value.location.x, width: width)
                            isDragging = false
                        }
                )
                .animation(.spring(response: 0.24, dampingFraction: 0.82), value: isDragging)
            }
            .frame(height: 32)
            .accessibilityElement()
            .accessibilityLabel("音量")
            .accessibilityValue("\(Int((player.volume * 100).rounded()))%")
            .accessibilityAdjustableAction(adjustVolume)
            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 16))
        }
        .foregroundStyle(.white.opacity(0.7))
    }

    private func updateVolume(at location: CGFloat, width: CGFloat) {
        guard width > 0 else { return }
        PlayerService.shared.volume = Float(min(max(location / width, 0), 1))
    }

    private func adjustVolume(_ direction: AccessibilityAdjustmentDirection) {
        let step: Float = 0.05
        // 步进读实时音量：镜像经发布者异步一跳，
        // 连按时读镜像会丢步。
        switch direction {
        case .increment:
            PlayerService.shared.volume = min(PlayerService.shared.volume + step, 1)
        case .decrement:
            PlayerService.shared.volume = max(PlayerService.shared.volume - step, 0)
        @unknown default:
            break
        }
    }
#endif
}

#if os(iOS)
/// MPVolumeView keeps its slider near the top of its bounds, so next to the speaker icons the track sat higher
/// than their centre line. Pin the slider to the full bounds on every layout pass: a UISlider centres its
/// track and thumb vertically inside its own bounds, so a full-bounds slider puts the track centre exactly
/// on this view's centre line — the same line the speaker icons and the AirPlay button are centred on.
/// The previous version only centred the slider's own (system-chosen) height and only looked for the slider
/// among direct subviews; when the slider was not a direct subview (iOS 26 MPVolumeView internals) the
/// centring silently did nothing and the track stayed at MPVolumeView's top placement, 11pt above the icons
/// (measured on device, 2026-12-17). Play/pause toggles surfaced it because they re-render the player page
/// and cycle the controls cluster, and MPVolumeView re-lays its slider out for route/volume state changes.
private final class CenteredVolumeView: MPVolumeView {
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0,
              let slider = Self.volumeSlider(in: self),
              let sliderSuperview = slider.superview else { return }
        // Convert this view's bounds into the slider's superview
        // coordinates so the pin stays correct whether the slider
        // is a direct subview or nested in an internal container.
        let target = sliderSuperview.convert(bounds, from: self)
        if slider.frame != target {
            slider.frame = target
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // MPVolumeView re-lays its slider out when it enters a
        // window and when the audio route changes; force one
        // more layout pass so the full-bounds pin is re-applied
        // after any such internal rearrangement.
        setNeedsLayout()
    }

    /// Finds the volume slider anywhere in the subtree. The
    /// slider's depth inside MPVolumeView is not a public
    /// contract and changed across system versions, so a
    /// direct-subview lookup is not reliable.
    static func volumeSlider(in view: UIView) -> UISlider? {
        for subview in view.subviews {
            if let slider = subview as? UISlider {
                return slider
            }
            if let slider = volumeSlider(in: subview) {
                return slider
            }
        }
        return nil
    }
}

private struct MPSystemVolumeSlider: UIViewRepresentable {
    var onInteraction: (() -> Void)? = nil

    final class Coordinator: NSObject {
        var onInteraction: (() -> Void)?
        /// Identity of the slider instance already styled and
        /// wired, so styling is applied exactly once per slider
        /// even when MPVolumeView builds its slider lazily or
        /// replaces it after a route change.
        var styledSliderID: ObjectIdentifier?
        @objc func sliderTouched() { onInteraction?() }
    }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator()
        coordinator.onInteraction = onInteraction
        return coordinator
    }

    func makeUIView(context: Context) -> MPVolumeView {
        let view = CenteredVolumeView(frame: .zero)
        view.showsRouteButton = false
        view.showsVolumeSlider = true
        view.tintColor = .white
        styleSliderIfNeeded(in: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {
        context.coordinator.onInteraction = onInteraction
        // The slider may only appear (or be replaced) after the
        // view enters a window or the route changes; re-check
        // on every SwiftUI update so styling and the touch
        // target are never silently missing.
        styleSliderIfNeeded(in: uiView, coordinator: context.coordinator)
        // Re-assert the layout pass that pins the slider to the
        // full bounds, so no internal MPVolumeView rearrangement
        // between updates can leave the track off-centre.
        uiView.setNeedsLayout()
    }

    /// Pins the representable's size to SwiftUI's proposal
    /// (height 40 from the caller's frame) instead of letting
    /// MPVolumeView's intrinsic size — which varies with its
    /// internal route/slider state — negotiate the height.
    /// With a constant bounds height the slider's track and
    /// thumb geometry are identical in every player state.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MPVolumeView, context: Context) -> CGSize? {
        var width: CGFloat = 120
        if let proposedWidth = proposal.width, proposedWidth.isFinite {
            width = proposedWidth
        } else if uiView.intrinsicContentSize.width > 0 {
            width = uiView.intrinsicContentSize.width
        }
        var height: CGFloat = 40
        if let proposedHeight = proposal.height, proposedHeight.isFinite {
            height = proposedHeight
        }
        return CGSize(width: width, height: height)
    }

    private func styleSliderIfNeeded(in view: MPVolumeView, coordinator: Coordinator) {
        guard let slider = CenteredVolumeView.volumeSlider(in: view) else { return }
        let sliderID = ObjectIdentifier(slider)
        guard coordinator.styledSliderID != sliderID else { return }
        coordinator.styledSliderID = sliderID
        slider.minimumTrackTintColor = .white
        slider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.28)
        // 去掉大椭圆滑块键、只要条（2026-12-30 用户令，
        // 照 Apple Music 式）：thumb 换透明图，轨道换
        // 7pt 圆角条（已填充白、未填充白 28%），拖动
        // 命中仍走整条轨道、功能不变。
        let clearThumb = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1))
            .image { _ in }
        slider.setThumbImage(clearThumb, for: .normal)
        slider.setThumbImage(clearThumb, for: .highlighted)
        slider.setMinimumTrackImage(
            Self.trackImage(color: .white), for: .normal)
        slider.setMaximumTrackImage(
            Self.trackImage(color: UIColor.white.withAlphaComponent(0.28)),
            for: .normal)
        slider.accessibilityLabel = "系统音量"
        slider.addTarget(
            coordinator,
            action: #selector(Coordinator.sliderTouched),
            for: [.touchDown, .valueChanged]
        )
    }

    /// 7pt 高圆角轨道图（左右 cap 拉伸）：无 thumb 时
    /// 已填充段右端即当前音量位置，圆角收口。
    private static func trackImage(color: UIColor) -> UIImage {
        let height: CGFloat = 7
        let image = UIGraphicsImageRenderer(
            size: CGSize(width: height, height: height)
        ).image { _ in
            color.setFill()
            UIBezierPath(
                roundedRect: CGRect(x: 0, y: 0, width: height, height: height),
                cornerRadius: height / 2
            ).fill()
        }
        return image.resizableImage(
            withCapInsets: UIEdgeInsets(
                top: 0, left: height / 2, bottom: 0, right: height / 2))
    }
}
#endif

/// 底部功能行（参考视频布局）：左歌词/评论、中画中画、
/// 右队列（随机开启时右上角叠随机徽标）。全部裸字形、
/// 无圆形/玻璃底，只显示主体；激活态点亮主题色。
/// AirPlay 已移音量行右端。
struct CompactSecondaryControls: View {
    private var player = PlayerService.shared
    let showsLyrics: Bool
    let showsQueue: Bool
    var showsComments: Bool = false
    let onToggleLyrics: () -> Void
    let onToggleQueue: () -> Void
    var onComments: (() -> Void)? = nil
    /// 任意键点按的交互回调（播放页重置收起计时；
    /// 悬浮歌词键在内部直调 toggle，靠此回调覆盖）。
    var onInteraction: (() -> Void)? = nil

    init(
        showsLyrics: Bool,
        showsQueue: Bool,
        showsComments: Bool = false,
        onToggleLyrics: @escaping () -> Void,
        onToggleQueue: @escaping () -> Void,
        onComments: (() -> Void)? = nil,
        onInteraction: (() -> Void)? = nil
    ) {
        self.showsLyrics = showsLyrics
        self.showsQueue = showsQueue
        self.showsComments = showsComments
        self.onToggleLyrics = onToggleLyrics
        self.onToggleQueue = onToggleQueue
        self.onComments = onComments
        self.onInteraction = onInteraction
    }

    var body: some View {
        // 官方同款：四键等宽均布整行。
        HStack(spacing: Theme.Spacing.none) {
            secondaryButton(
                icon: showsLyrics && !showsQueue ? "quote.bubble.fill" : "quote.bubble",
                label: showsLyrics ? "显示封面" : "显示歌词",
                isActive: showsLyrics && !showsQueue
            ) { onToggleLyrics() }

            if let onComments {
                secondaryButton(
                    icon: showsComments ? "text.bubble.fill" : "text.bubble",
                    label: showsComments ? "关闭评论" : "评论",
                    isActive: showsComments
                ) { onComments() }
            }

            #if os(iOS)
            RoutePickerButton(
                diameter: 44,
                glyphSize: 23,
                tint: .white.opacity(0.65),
                background: .clear,
                onInteraction: onInteraction
            )
            .frame(maxWidth: .infinity, minHeight: 44)
            #endif

            Button {
                onInteraction?()
                onToggleQueue()
            } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(showsQueue ? Color.black.opacity(0.85) : .white.opacity(0.65))
                    .frame(width: 36, height: 36)
                    .background(showsQueue ? Color.white : Color.clear, in: Circle())
                    // 模式徽标紧贴队列图标右上角（官方同款）：
                    // 参考图量测徽标直径≈图标宽的 0.80 倍、
                    // 圆心位于图标右上角外侧（右 0.45 图标宽、
                    // 上 0.54 图标高）。徽标挂在图标本体上定位；
                    // 此前挂在整格 maxWidth 容器右上角，导致
                    // 徽标漂移到格子右缘（图2/图3 残影根因）。
                    .overlay(alignment: .topTrailing) {
                        if let badgeSymbol {
                            queueModeBadge(symbol: badgeSymbol)
                                .offset(x: 13, y: -9)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(showsQueue ? "关闭播放队列" : "显示播放队列")
            .accessibilityAddTraits(showsQueue ? .isSelected : [])
        }
    }

    private func secondaryButton(
        icon: String,
        label: String,
        isActive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            onInteraction?()
            action()
        } label: {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(isActive ? Color.black.opacity(0.85) : .white.opacity(0.65))
                .frame(width: 36, height: 36)
                .background(isActive ? Color.white : Color.clear, in: Circle())
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private var badgeSymbol: String? {
        QueueModeBadge.symbol(
            shuffleEnabled: player.shuffleEnabled,
            repeatMode: player.repeatMode,
            autoPlayEnabled: player.autoPlayEnabled
        )
    }

    private func queueModeBadge(symbol: String) -> some View {
        QueueModeBadge(symbol: symbol, showsQueue: showsQueue)
    }
}

/// 队列按钮模式徽标：白色实心圆 + 深色字形，紧贴队列
/// 图标右上角。字形优先级：随机 > 循环（单曲 repeat.1）
/// > 自动续播；全关无徽标；自动过渡不进徽标。队列打开
/// 态按钮本体为白圆时加一圈浅描边区分徽标边缘。
struct QueueModeBadge: View {
    let symbol: String
    var showsQueue: Bool = false

    static func symbol(
        shuffleEnabled: Bool,
        repeatMode: RepeatMode,
        autoPlayEnabled: Bool
    ) -> String? {
        if shuffleEnabled { return "shuffle" }
        switch repeatMode {
        case .one: return "repeat.1"
        case .all: return "repeat"
        case .off: break
        }
        if autoPlayEnabled { return "infinity" }
        return nil
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(.white)
            if showsQueue {
                Circle()
                    .strokeBorder(.black.opacity(0.14), lineWidth: 0.5)
            }
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.black.opacity(0.85))
        }
        .frame(width: 18, height: 18)
        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
        .allowsHitTesting(false)
    }
}

/// 自动过渡字形（Apple Music 官方）：两个横向重叠的圆，
/// 左圆描边、右圆实心带中心孔。SF Symbols 无同款符号，
/// 用 Path 自绘；onLight 为白底胶囊上的深色版，onDark
/// 为深色胶囊/横幅上的白色版。量测（图1，3px/pt）：
/// 字形 83×49px≈27.7×16.3pt，圆径 16.3pt、圆心距
/// 11.4pt、描边 2.3pt、中心孔径为圆径的 0.36 倍。
struct AutoTransitionGlyph: View {
    var height: CGFloat = 17
    var onLight: Bool = false

    var body: some View {
        Canvas { context, size in
            let d = size.height
            let r = d / 2
            let centerDistance = d * 0.70
            let leftCenter = CGPoint(x: r, y: r)
            let rightCenter = CGPoint(x: r + centerDistance, y: r)
            let ringColor: Color = onLight ? .black.opacity(0.35) : .white.opacity(0.55)
            let fillColor: Color = onLight ? .black.opacity(0.82) : .white

            let ringLineWidth = d * 0.14
            var ring = Path()
            ring.addEllipse(in: CGRect(
                x: leftCenter.x - r + ringLineWidth / 2,
                y: leftCenter.y - r + ringLineWidth / 2,
                width: d - ringLineWidth, height: d - ringLineWidth
            ))
            context.stroke(
                ring,
                with: .color(ringColor),
                style: StrokeStyle(lineWidth: ringLineWidth)
            )

            var disc = Path()
            disc.addEllipse(in: CGRect(
                x: rightCenter.x - r, y: rightCenter.y - r,
                width: d, height: d
            ))
            let holeR = r * 0.36
            disc.addEllipse(in: CGRect(
                x: rightCenter.x - holeR, y: rightCenter.y - holeR,
                width: holeR * 2, height: holeR * 2
            ))
            context.fill(disc, with: .color(fillColor), style: FillStyle(eoFill: true))
        }
        .frame(width: height * 1.70, height: height)
    }
}

#endif

// MARK: - Scrubber (white-on-dark variant)

/// 进度条（#136 时钟隔离）：本体直读 PlayerService
/// 的低频属性（总时长/音质徽标，按读追踪）。fix227-C
/// ⑦ 后下方两个子视图以 TimelineView 读外推时钟
/// 逐帧呈现，2Hz 进度发布不再驱动其重算，音质胶囊
/// 与播放页其余层不陪跑。拖动状态由本
/// 体持有供轨道与时间行同步，拖动写直调
/// PlayerService.shared。几何与改前逐项一致：
/// 轨道命中框 32、胶囊行 44、时间行上移 10。
struct NowPlayingScrubber: View {
    private var player = PlayerService.shared
    let onShowQuality: (() -> Void)?
    /// 拖动/点按定位的交互回调（播放页重置控件收起
    /// 计时；拖动期另有 isScrubbing 阻断收起）。
    let onInteraction: (() -> Void)?
    /// 音源优选 sheet 开合回调：打开期间播放页阻断控件
    /// 自动收起（sheet 关闭时由播放页复位）。
    let onMenuOpenChange: ((Bool) -> Void)?
    /// 音质胶囊视觉上移量（2026-12-30 用户令：胶囊与
    /// 传输三键整体上移、居进度条与音量条中间）。只做
    /// offset 不动布局：簇总高、进度条与音量条位置
    /// 全不变，胶囊命中区随 offset 同移。
    var qualityCapsuleOffsetY: CGFloat = 0
    /// 静置轨道粗度：默认 6；iPad 传 7 对齐 Apple
    /// Music 量测（2026-12-30 四图逐像素：AM 横竖
    /// 进度/音量轨道均约 7pt）。拖动 9 不变。
    var trackHeight: CGFloat = 6

    @State private var isDragging = false
    @State private var dragProgress: Double = 0

    init(
        onShowQuality: (() -> Void)? = nil,
        onInteraction: (() -> Void)? = nil,
        onMenuOpenChange: ((Bool) -> Void)? = nil,
        qualityCapsuleOffsetY: CGFloat = 0,
        trackHeight: CGFloat = 6
    ) {
        self.onShowQuality = onShowQuality
        self.onInteraction = onInteraction
        self.onMenuOpenChange = onMenuOpenChange
        self.qualityCapsuleOffsetY = qualityCapsuleOffsetY
        self.trackHeight = trackHeight
    }

    var body: some View {
        VStack(spacing: Theme.Spacing.sm) {
            ScrubberTrackView(
                restingTrackHeight: trackHeight,
                duration: player.duration,
                isDragging: $isDragging,
                dragProgress: $dragProgress,
                onInteraction: onInteraction
            )

            // 时间与音质胶囊解耦（#91）：胶囊行保持原布局
            // 原位（行高 44、中心在块顶下 60pt），时间单独
            // 成行贴到轨道下方（轨道底 13 + 15pt = 块顶下
            // 28pt）。ZStack 自然高度与改前一致（胶囊 44 /
            // 无胶囊 15），块总高不变，胶囊与下方控件的
            // 相对关系不被带动。
            ZStack(alignment: .top) {
            HStack(alignment: .center, spacing: Theme.Spacing.md) {
                Spacer()
                if onShowQuality != nil {
                    // 描边小胶囊（Coda NowPlayingQualityControl）：
                    // 文案为当前实际档位，无损及以上带波浪标；
                    // 点按开音源优选 sheet，旧音质菜单已退役。
                    // 胶囊行几何（44pt）与改前一致，时间行与
                    // 下方控件不动。
                    NowPlayingQualityCapsule {
                        onMenuOpenChange?(true)
                        onShowQuality?()
                    }
                    .offset(y: qualityCapsuleOffsetY)
                }
                Spacer()
            }
            ScrubberTimesView(
                duration: player.duration,
                isDragging: isDragging,
                dragProgress: dragProgress
            )
            }
            .font(AppFont.font(size: 12).monospacedDigit())
            .foregroundStyle(.white.opacity(0.6))
        }
    }

}

/// 进度轨道（#136）：fix227-C ⑦ 后以 TimelineView
/// 读外推时钟（clock 仅供 isPlaying 停表镜像）。
/// 拖动写直调 PlayerService.shared（isScrubbing/
/// 预览/seek）。
private struct ScrubberTrackView: View {
    @State private var clock = PlayerService.shared.clock
    var restingTrackHeight: CGFloat = 6
    let duration: TimeInterval
    @Binding var isDragging: Bool
    @Binding var dragProgress: Double
    var onInteraction: (() -> Void)? = nil

    @State private var isHovering = false
    /// 本轮拖动是否已判定为横向 scrub（F4-20）：竖向
    /// 主导的拖动不接管、不 seek，把下滑收回让给系统
    /// zoom 的 .resizes 交互。
    @State private var scrubEngaged = false
    @State private var scrubRejected = false

    /// fix227-C ⑦ 轨道读外推值：TimelineView 每帧以
    /// context.date 读外推时钟，2Hz 发布不再决定轨道
    /// 平滑度；拖动期仍跟手 dragProgress。
    private func fraction(at date: Date) -> Double {
        guard duration > 0 else { return 0 }
        let value = isDragging
            ? dragProgress
            : PlayerService.shared.estimatedPlaybackTime(at: date)
        return min(max(value / duration, 0), 1)
    }

    /// 进度条加粗（#88）：静置 6pt，拖动时 9pt 跟手；拇指
    /// 与命中区（32pt 高）同步放大，拖动不丢手。
    private var trackHeight: CGFloat { isDragging ? 9 : restingTrackHeight }

    private var thumbDiameter: CGFloat {
        isDragging ? 24 : (isHovering ? 18 : 16)
    }

    /// VoiceOver 进度读数：「已播放 / 总时长」。
    private func accessibilityProgressText(at date: Date) -> String {
        let elapsed = isDragging
            ? dragProgress
            : PlayerService.shared.estimatedPlaybackTime(at: date)
        let clamped = duration > 0 ? min(max(elapsed, 0), duration) : max(elapsed, 0)
        return "\(Formatters.duration(clamped)) / \(Formatters.duration(duration))"
    }

    var body: some View {
        // fix227-C ⑦ 外推驱动：播放中逐帧读外推值，
        // 暂停/拖动时停表；受限态（温控/低电量/省电）
        // 降至 12Hz。
        let interval = PowerConstraintPolicy.isConstrainedNow ? (0.85 / 12.0) : (0.85 / 30.0)
        TimelineView(.animation(minimumInterval: interval, paused: !clock.isPlaying || isDragging)) { context in
        GeometryReader { geo in
            let trackFraction = fraction(at: context.date)
            let width = geo.size.width
            // 轨道中心上移到命中框内 10pt 处（原居中
            // 16）：歌手名→轨道距离按参考图收紧（顶距
            // 10 + 轨道顶 7 = 17pt），命中框高度与块
            // 总高不变，下方胶囊与控件不动。拖动拇指
            // 24pt 时顶边溢出命中框 2pt，GeometryReader
            // 不裁剪、距歌手名仍有 15pt，不遮挡文字。
            ZStack(alignment: .topLeading) {
                Capsule()
                    .fill(.white.opacity(0.25))
                    .frame(height: trackHeight)
                    .padding(.top, 10 - trackHeight / 2)
                Capsule()
                    .fill(.white)
                    .frame(width: max(trackHeight, width * trackFraction), height: trackHeight)
                    .padding(.top, 10 - trackHeight / 2)
                Circle()
                    .fill(.white)
                    .frame(width: thumbDiameter, height: thumbDiameter)
                    .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                    // F4-20：拇指中心钳制在轨道内，两端
                    // 不溢出轨道（旧 offset 在 0/1 处各
                    // 溢出半个拇指）。
                    .offset(x: min(max(width * trackFraction - thumbDiameter / 2, 0),
                                   max(width - thumbDiameter, 0)),
                            y: 10 - thumbDiameter / 2)
                    .opacity(isHovering || isDragging ? 1 : 0)
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .contentShape(Rectangle())
            .gesture(
                // F4-20 手势仲裁：起手先看方向——竖向
                // 主导（下滑收回意图）整轮不接管 scrub、
                // 不 seek、不置 isScrubbing，把收回让给
                // 系统 zoom 的 .resizes 交互；横向位移
                // 达 6pt 才进入拖动；位移不足 6pt 的
                // 松手按点按轨道定位处理。
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0, !scrubRejected else { return }
                        if !scrubEngaged {
                            let dx = abs(value.translation.width)
                            let dy = abs(value.translation.height)
                            if dy > 8, dy > dx * 1.5 {
                                scrubRejected = true
                                return
                            }
                            guard dx >= 6 else { return }
                            scrubEngaged = true
                            onInteraction?()
                        }
                        isDragging = true
                        PlayerService.shared.isScrubbing = true
                        dragProgress = min(max(value.location.x / width, 0), 1) * duration
                        PlayerService.shared.updateScrubPreview(dragProgress)
                    }
                    .onEnded { value in
                        let engaged = scrubEngaged
                        let rejected = scrubRejected
                        scrubEngaged = false
                        scrubRejected = false
                        guard duration > 0, !rejected else { return }
                        if engaged {
                            isDragging = false
                            PlayerService.shared.seek(to: dragProgress)
                        } else if abs(value.translation.width) < 6,
                                  abs(value.translation.height) < 6 {
                            // 点按轨道：直接定位到点按处。
                            onInteraction?()
                            let target = min(max(value.location.x / width, 0), 1) * duration
                            PlayerService.shared.seek(to: target)
                        } else {
                            // 微斜拖（既不 engage 也不算
                            // 点按）同样是交互，重置计时。
                            onInteraction?()
                        }
                    }
            )
            // G13：VoiceOver 可调进度（上下滑动 ±10 秒）。
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("播放进度")
            .accessibilityValue(Text(verbatim: accessibilityProgressText(at: context.date)))
            .accessibilityAdjustableAction { direction in
                guard duration > 0 else { return }
                let base = isDragging
                    ? dragProgress
                    : PlayerService.shared.estimatedPlaybackTime()
                let target: TimeInterval
                switch direction {
                case .increment: target = min(base + 10, duration)
                case .decrement: target = max(base - 10, 0)
                @unknown default: return
                }
                PlayerService.shared.seek(to: target)
            }
        }
        }
        .frame(height: 32)
        .onHover { hovering in
            withAnimation(AppAnimation.quick) { isHovering = hovering }
        }
        .onDisappear {
            // 拖动中途视图被移除时 onEnded 不会来：按松手处理，
            // 否则 isScrubbing 残留会冻结歌词时钟。
            if isDragging {
                isDragging = false
                PlayerService.shared.seek(to: dragProgress)
            }
            scrubEngaged = false
            scrubRejected = false
        }
    }
}

/// 进度时间行（#136）：fix227-C ⑦ 后与轨道同读
/// 外推时钟（clock 仅供 isPlaying 停表镜像）。
private struct ScrubberTimesView: View {
    @State private var clock = PlayerService.shared.clock
    let duration: TimeInterval
    let isDragging: Bool
    let dragProgress: Double

    /// 显示的已播放时间同时受总时长约束。fix227-C ⑦
    /// 读外推值：秒数随外推时钟逐帧推进，2Hz 发布
    /// 不再决定时间行刷新。
    private func elapsedDisplay(at date: Date) -> TimeInterval {
        let value = isDragging
            ? dragProgress
            : PlayerService.shared.estimatedPlaybackTime(at: date)
        return duration > 0 ? min(value, duration) : value
    }

    /// 右端剩余时间（灵动岛 Live Activity 同款）：负号 +
    /// 分:秒，随播放实时递减，拖动时跟随拖动位置。
    private func remainingDisplay(at date: Date) -> String {
        guard duration > 0 else {
            return Formatters.duration(duration)
        }
        return "-" + Formatters.duration(max(duration - elapsedDisplay(at: date), 0))
    }

    var body: some View {
        // 时间行：左已播放（永远不超过总时长，音源长度
        // 与曲库元数据不一致时真实位置可能先超过元数据
        // 时长）、右剩余。上移 10pt 使文字顶落在块顶下
        // 28pt（轨道底下 15pt）；不拦截触摸，进度拖动
        // 区不受影响。fix227-C ⑦ 播放中 TimelineView
        // 读外推值，暂停/拖动停表。fix241 封顶 2Hz：
        // 时间行只显示秒级读数，0.85/2 与秒边界最
        // 大偏差约 0.43s 内必刷新一帧、读数不跳秒，
        // 不再逐帧格式化两个时长字符串。
        TimelineView(.animation(minimumInterval: 0.85 / 2.0, paused: !clock.isPlaying || isDragging)) { context in
            HStack(alignment: .center, spacing: Theme.Spacing.md) {
                Text(Formatters.duration(elapsedDisplay(at: context.date)))
                    .lineLimit(1)
                Spacer()
                Text(remainingDisplay(at: context.date))
            }
        }
        .offset(y: -10)
        .allowsHitTesting(false)
    }
}
