import SwiftUI
import MelismaControls
#if os(iOS)
import MediaPlayer
import UIKit
#endif

/// 播放页控件（#139 自 NowPlayingView.swift 机械拆分，行为不变）：
/// 控件自动收起、••• 菜单、传输/音量/次级控件、进度条与人声分离。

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
            || showQueueOnMobile || moreMenuOpen || headerSheetOpen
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
                let remaining = 4 - Date().timeIntervalSince(lastControlsInteraction)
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
    @ViewBuilder
    private func nowPlayingMoreMenuContent(_ track: Track) -> some View {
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

    func leftColumn(artworkSize: CGFloat) -> some View {
        VStack(spacing: 26) {
            artworkView(size: artworkSize)
            trackMetaView

            autoHideControls {
                VStack(spacing: 18) {
                    NowPlayingScrubber(
                        onShowQuality: {},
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
                        playSymbolSize: 30,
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
                        playSymbolSize: 30,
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
                        playSymbolSize: 30,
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
                    Image(enabled ? "TranslateGlyphFilled" : "TranslateGlyphOutline")
                        .resizable()
                        .scaledToFit()
                        .foregroundStyle(.white)
                        .frame(width: 37, height: 37)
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
            FeedbackCenter.shared.show(target ? "已收藏" : "已取消收藏", kind: .success)
            return
        }
        PendingFavoriteSyncStore.shared.record(track, liked: target, platform: platform)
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
    @State private var isToggling = false

    var onControlsInteraction: (() -> Void)? = nil

    init(onControlsInteraction: (() -> Void)? = nil) {
        self.onControlsInteraction = onControlsInteraction
    }

    var body: some View {
        // 收藏按钮不参与无操作渐隐（#97 用户要求）：控件
        // 渐隐后星星始终可见可点，点按直接收藏/取消并
        // 顺带重置渐隐计时。
        if let track = player.currentTrack {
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
            // 官方喜欢索引未回读过的平台，切歌时补回读一次，
            // 星星随后按官方状态亮/灭（回读失败保持本地镜像）。
            .task(id: track.playbackKey) {
                guard let platform = OfficialCollectionsService.trackPlatform(track),
                      platform != .wy,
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

    init(onInteraction: (() -> Void)? = nil) {
        self.onInteraction = onInteraction
    }

    var body: some View {
        // Melisma 弹簧控件（2026-12-18 全量接入）：开启时
        // 三键换形变/接力控件，几何与下方经典版逐项一致；
        // 关闭回退经典字形。
        if settings.melismaControlsEnabled {
            MelismaTransportControls(onInteraction: onInteraction)
        } else {
            classicTransportControls
        }
    }

    private var classicTransportControls: some View {
        // 官方同款：三键居中成簇（间距 48），上一首/下
        // 一首字形 34、播放字形 54。
        HStack(spacing: 48) {
            Button {
                onInteraction?()
                if player.isFMMode {
                    PlayerService.shared.fmTrash()
                } else {
                    PlayerService.shared.previous()
                }
            } label: {
                Image(systemName: player.isFMMode ? "trash" : "backward.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .frame(width: 56, height: 64)
            }
            .accessibilityLabel(player.isFMMode ? "不喜欢" : "上一首")

            Button {
                onInteraction?()
                PlayerService.shared.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 54, weight: .bold))
                    .contentTransition(.opacity)
                    .frame(width: 72, height: 72)
            }
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

            Button {
                onInteraction?()
                PlayerService.shared.next()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .frame(width: 56, height: 64)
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

    init(onInteraction: (() -> Void)? = nil) {
        self.onInteraction = onInteraction
    }

#if os(iOS)
    var body: some View {
        HStack(spacing: Theme.Spacing.xxl) {
            Image(systemName: "speaker.fill")
                .font(.system(size: 12))
            MPSystemVolumeSlider(onInteraction: onInteraction)
                .frame(height: 40)
            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 15))
            // 官方同款：AirPlay 在音量行右端。
            RoutePickerButton(
                diameter: 44, glyphSize: 20, onInteraction: onInteraction
            )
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
        slider.accessibilityLabel = "系统音量"
        slider.addTarget(
            coordinator,
            action: #selector(Coordinator.sliderTouched),
            for: [.touchDown, .valueChanged]
        )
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
    let onToggleLyrics: () -> Void
    let onToggleQueue: () -> Void
    var onComments: (() -> Void)? = nil
    /// 任意键点按的交互回调（播放页重置收起计时；
    /// 悬浮歌词键在内部直调 toggle，靠此回调覆盖）。
    var onInteraction: (() -> Void)? = nil

    init(
        showsLyrics: Bool,
        showsQueue: Bool,
        onToggleLyrics: @escaping () -> Void,
        onToggleQueue: @escaping () -> Void,
        onComments: (() -> Void)? = nil,
        onInteraction: (() -> Void)? = nil
    ) {
        self.showsLyrics = showsLyrics
        self.showsQueue = showsQueue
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
                secondaryButton(icon: "text.bubble", label: "评论") { onComments() }
            }

            #if os(iOS)
            // 悬浮歌词开关直读 @Observable 控制器：
            // 翻转只失效本功能行。
            secondaryButton(
                icon: PlayerService.shared.floatingLyricsController.isActive ? "pip.exit" : "pip.enter",
                label: "悬浮歌词",
                isActive: PlayerService.shared.floatingLyricsController.isActive
            ) { PlayerService.shared.floatingLyricsController.toggle() }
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
                .foregroundStyle(isActive ? Theme.accent : .white.opacity(0.65))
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
private struct QueueModeBadge: View {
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
/// 的低频属性（总时长/音质徽标，按读追踪），2Hz 进度发布只重算下方
/// 两个 PlaybackClock 子视图（轨道与时间行），
/// 音质胶囊与播放页其余层不陪跑。拖动状态由本
/// 体持有供轨道与时间行同步，拖动写直调
/// PlayerService.shared。几何与改前逐项一致：
/// 轨道命中框 32、胶囊行 44、时间行上移 10。
struct NowPlayingScrubber: View {
    private var player = PlayerService.shared
    let onShowQuality: (() -> Void)?
    /// 拖动/点按定位的交互回调（播放页重置控件收起
    /// 计时；拖动期另有 isScrubbing 阻断收起）。
    let onInteraction: (() -> Void)?
    /// 音质菜单开合回调：打开期间播放页阻断收起，
    /// 否则菜单锚点随控件簇移除、菜单被系统收掉。
    let onMenuOpenChange: ((Bool) -> Void)?

    @State private var isDragging = false
    @State private var dragProgress: Double = 0

    init(
        onShowQuality: (() -> Void)? = nil,
        onInteraction: (() -> Void)? = nil,
        onMenuOpenChange: ((Bool) -> Void)? = nil
    ) {
        self.onShowQuality = onShowQuality
        self.onInteraction = onInteraction
        self.onMenuOpenChange = onMenuOpenChange
    }

    var body: some View {
        VStack(spacing: Theme.Spacing.sm) {
            ScrubberTrackView(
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
                    // 音质选择走系统原生菜单（液态玻璃胀开），
                    // 不再弹 sheet；选中后当前歌曲按新档位重新取流。
                    QualityPreferenceMenu(
                        appliesToCurrentTrack: true,
                        onOpenChange: onMenuOpenChange
                    ) {
                        Group {
                            if #available(iOS 26.0, macOS 26.0, *) {
                                Label(qualityDisplayName, systemImage: "waveform")
                                    .padding(.horizontal, Theme.Spacing.lg)
                                    .padding(.vertical, Theme.Spacing.sm)
                                    .compatGlass(interactive: true, flattenOnWallpaper: false, in: Capsule())
                            } else {
                                Label(qualityDisplayName, systemImage: "waveform")
                                    .padding(.horizontal, Theme.Spacing.lg)
                                    .padding(.vertical, Theme.Spacing.sm)
                                    .artistGlass(interactive: true, in: Capsule())
                                    .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.8))
                            }
                        }
                        .font(AppFont.font(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.78))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("选择播放音质，当前为\(qualityDisplayName)")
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

    private var qualityDisplayName: String {
        // 单一事实源：实际播放档位（已归一
        // 化），解析未落定时为检测中；PlayerService
        // 内部以曲目 key 守卫，上一首的迟到结果不会
        // 漏进来。
        player.servedQualityBadgeText
    }
}

/// 进度轨道（#136）：只观察 PlaybackClock，进度
/// 发布只重算本视图。拖动写直调 PlayerService
/// .shared（isScrubbing/预览/seek）。
private struct ScrubberTrackView: View {
    @State private var clock = PlayerService.shared.clock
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

    private var fraction: Double {
        guard duration > 0 else { return 0 }
        let value = isDragging ? dragProgress : clock.progress
        return min(max(value / duration, 0), 1)
    }

    /// 进度条加粗（#88）：静置 6pt，拖动时 9pt 跟手；拇指
    /// 与命中区（32pt 高）同步放大，拖动不丢手。
    private var trackHeight: CGFloat { isDragging ? 9 : 6 }

    private var thumbDiameter: CGFloat {
        isDragging ? 24 : (isHovering ? 18 : 16)
    }

    /// VoiceOver 进度读数：「已播放 / 总时长」。
    private var accessibilityProgressText: String {
        let elapsed = isDragging ? dragProgress : clock.progress
        let clamped = duration > 0 ? min(max(elapsed, 0), duration) : max(elapsed, 0)
        return "\(Formatters.duration(clamped)) / \(Formatters.duration(duration))"
    }

    var body: some View {
        GeometryReader { geo in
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
                    .frame(width: max(trackHeight, width * fraction), height: trackHeight)
                    .padding(.top, 10 - trackHeight / 2)
                Circle()
                    .fill(.white)
                    .frame(width: thumbDiameter, height: thumbDiameter)
                    .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                    // F4-20：拇指中心钳制在轨道内，两端
                    // 不溢出轨道（旧 offset 在 0/1 处各
                    // 溢出半个拇指）。
                    .offset(x: min(max(width * fraction - thumbDiameter / 2, 0),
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
            .accessibilityValue(Text(verbatim: accessibilityProgressText))
            .accessibilityAdjustableAction { direction in
                guard duration > 0 else { return }
                let base = isDragging ? dragProgress : clock.progress
                let target: TimeInterval
                switch direction {
                case .increment: target = min(base + 10, duration)
                case .decrement: target = max(base - 10, 0)
                @unknown default: return
                }
                PlayerService.shared.seek(to: target)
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

/// 进度时间行（#136）：只观察 PlaybackClock，与
/// 轨道同为 2Hz 发布时仅有的重算面。
private struct ScrubberTimesView: View {
    @State private var clock = PlayerService.shared.clock
    let duration: TimeInterval
    let isDragging: Bool
    let dragProgress: Double

    /// 显示的已播放时间同时受总时长约束。
    private var elapsedDisplay: TimeInterval {
        let value = isDragging ? dragProgress : clock.progress
        return duration > 0 ? min(value, duration) : value
    }

    /// 右端剩余时间（灵动岛 Live Activity 同款）：负号 +
    /// 分:秒，随播放实时递减，拖动时跟随拖动位置。
    private var remainingDisplay: String {
        guard duration > 0 else {
            return Formatters.duration(duration)
        }
        return "-" + Formatters.duration(max(duration - elapsedDisplay, 0))
    }

    var body: some View {
        // 时间行：左已播放（永远不超过总时长，音源长度
        // 与曲库元数据不一致时真实位置可能先超过元数据
        // 时长）、右剩余。上移 10pt 使文字顶落在块顶下
        // 28pt（轨道底下 15pt）；不拦截触摸，进度拖动
        // 区不受影响。
        HStack(alignment: .center, spacing: Theme.Spacing.md) {
            Text(Formatters.duration(elapsedDisplay))
                .lineLimit(1)
            Spacer()
            Text(remainingDisplay)
        }
        .offset(y: -10)
        .allowsHitTesting(false)
    }
}

#if os(iOS)
/// 人声分离推子（竖版）：居中为原声，向上推偏人声，向下推偏伴奏。
struct VocalSeparationControl: View {
    private var equalizer = MoumusicEqualizer.shared
    /// 推子拖动的交互回调（播放页重置收起计时）。
    var onInteraction: (() -> Void)? = nil
    @State private var isDragging = false

    /// 显式初始化器：`private var equalizer` 使成员
    /// 初始化器降为 private，外部构造点传 onInteraction
    /// 会报 takes no arguments（#144 构建实测）。
    init(onInteraction: (() -> Void)? = nil) {
        self.onInteraction = onInteraction
    }

    private var steps: Int { equalizer.vocalSteps }
    private var maximum: Int { MoumusicEqualizer.vocalStepMaximum }

    private var stageName: String {
        if steps > 0 { return "人声 +\(steps)" }
        if steps < 0 { return "伴奏 -\(abs(steps))" }
        return "原声"
    }

    var body: some View {
        VStack(spacing: 7) {
            Text("人声")
                .font(AppFont.font(size: 9, weight: .semibold))
                .foregroundStyle(.white.opacity(0.68))

            GeometryReader { geo in
                let height = geo.size.height
                let span = max(height - 24, 1)
                ZStack {
                    // 凹槽
                    Capsule()
                        .fill(Color.black.opacity(0.30))
                        .frame(width: 8)
                    Capsule()
                        .fill(Color.white.opacity(0.10))
                        .frame(width: 6)

                    // 刻度：中间那道最长最亮
                    ForEach(-maximum...maximum, id: \.self) { tick in
                        Capsule()
                            .fill(tick == 0 ? Color.white.opacity(0.78) : Color.white.opacity(0.26))
                            .frame(width: tick == 0 ? 16 : 8, height: tick == 0 ? 2 : 1.5)
                            .offset(y: -CGFloat(tick) / CGFloat(maximum) * span / 2)
                    }

                    // 从中点向当前档位的填充
                    Capsule()
                        .fill(Theme.accent)
                        .frame(width: 6,
                               height: abs(CGFloat(steps)) / CGFloat(maximum) * span / 2)
                        .offset(y: -CGFloat(steps) / CGFloat(maximum) * span / 4)
                        .opacity(steps == 0 ? 0 : 1)

                    Circle()
                        .fill(Color.white.opacity(0.45))
                        .frame(width: 4, height: 4)

                    // 滑块：白底 + 红色描边
                    Circle()
                        .fill(
                            LinearGradient(colors: [.white, Color(white: 0.86)],
                                           startPoint: .top, endPoint: .bottom)
                        )
                        .overlay {
                            Circle().strokeBorder(Theme.accent, lineWidth: 2.5)
                        }
                        .frame(width: isDragging ? 24 : 20, height: isDragging ? 24 : 20)
                        .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
                        .offset(y: -CGFloat(steps) / CGFloat(maximum) * span / 2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            // 节流喂交互：仅起拖与档位
                            // 变化时喂，避免每 tick 写
                            // @State 失效整页。
                            let wasDragging = isDragging
                            isDragging = true
                            let offset = value.location.y - height / 2
                            let changed = apply(Int((-offset / (span / 2) * CGFloat(maximum)).rounded()))
                            if !wasDragging || changed {
                                onInteraction?()
                            }
                        }
                        .onEnded { _ in
                            isDragging = false
                            onInteraction?()
                        }
                )
                .animation(Theme.Animation.springSnappy, value: steps)
            }
            .frame(width: 40, height: 168)

            Text("伴奏")
                .font(AppFont.font(size: 9, weight: .semibold))
                .foregroundStyle(.white.opacity(0.68))

            Text(stageName)
                .font(AppFont.font(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(Theme.accent)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 7)
                .padding(.vertical, Theme.Spacing.micro)
                .frame(minWidth: 48)
                .background(Theme.accent.opacity(0.16), in: Capsule())
        }
        .padding(.vertical, Theme.Spacing.xxl)
        .padding(.horizontal, 9)
        .compatGlass(flattenOnWallpaper: false, in: RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
                .strokeBorder(.white.opacity(0.14), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("人声分离")
        .accessibilityValue(Text(verbatim: stageName))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: apply(steps + 1)
            case .decrement: apply(steps - 1)
            @unknown default: break
            }
        }
    }

    @discardableResult
    private func apply(_ value: Int) -> Bool {
        let clamped = min(maximum, max(-maximum, value))
        guard clamped != equalizer.vocalSteps else { return false }
        let wasNeutral = equalizer.vocalSteps == 0
        Haptics.tick()
        equalizer.setVocalSteps(clamped)
        // 第一次离开原声时切到引擎链，让处理立即生效。
        if wasNeutral, clamped != 0, !AudioSpectrum.shared.isLive {
            PlayerService.shared.restartCurrentForAudioProcessing()
        }
        return true
    }
}

#endif
