import SwiftUI

/// 播放页队列面板（#139 自 NowPlayingView.swift 机械拆分，行为不变）。

#if os(iOS)

struct CompactQueueContent: View {
    // F4-18：队列行红心指示与单曲行同源（本地收藏
    // + 云端镜像显示口径），父视图直读、行收值。
    private var favorites = FavoritesStore.shared
    private var cloudFavorites = CloudFavoriteStore.shared
    private var player: PlayerService { PlayerService.shared }
    // fix230/232：全行尾随手柄拖动排序状态（与面板
    // 队列共用 QueueDragState，两处口径一致）。
    @State private var dragState = QueueDragState()
    @State private var locateRequest = 0
    @Environment(\.openPlayerDestinationAction) private var openDestinationAction


    var body: some View {
        // 队列条目单次求值（#139 批 4）：queueEntries 为
        // O(n) 计算属性，计数/空态/ForEach 共用同一份。
        let entries = player.queueEntries
        return VStack(alignment: .leading, spacing: 15) {
            // Apple Music 四胶囊：随机 / 循环 / 自动续播 / 自动过渡。
            // 量测（图1，3px/pt）：胶囊高 114px=38pt、间距
            // 40px≈13pt、圆角为半高、图标字形高约 19pt；
            // 胶囊宽随内容区等分（官方 251px≈84pt、边距
            // 98px≈32.7pt，Cyanic 头部边距 24pt，故宽等分
            // 约 88pt、两端与头部封面对齐）。
            HStack(spacing: 13) {
                modeButton(
                    label: player.shuffleEnabled ? "关闭随机播放" : "随机播放",
                    isActive: player.shuffleEnabled,
                    action: toggleShuffleWithBanner
                ) {
                    Image(systemName: "shuffle")
                }
                modeButton(
                    label: repeatLabel,
                    isActive: player.repeatMode != .off,
                    action: cycleRepeatWithBanner
                ) {
                    Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                }
                modeButton(
                    label: autoPlayLabel,
                    isActive: player.autoPlayEnabled,
                    isEnabled: player.autoPlayAvailable,
                    action: toggleAutoPlayWithBanner
                ) {
                    Image(systemName: "infinity")
                }
                modeButton(
                    label: player.autoMixEnabled ? "关闭 AutoMix" : "AutoMix",
                    isActive: player.autoMixEnabled,
                    action: toggleTransitionWithBanner
                ) {
                    AutoTransitionGlyph(height: 17, onLight: player.autoMixEnabled)
                }
            }

            HStack(alignment: .center, spacing: 10) {
                Text("继续播放")
                    .font(AppFont.font(.title3, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                if !entries.isEmpty && player.currentTrack != nil {
                    QueueLocateCurrentButton {
                        Haptics.selectionHaptic()
                        locateRequest += 1
                    }
                }
                Text("\(entries.count) 首")
                    .font(AppFont.font(.caption).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.46))
            }

            if entries.isEmpty && player.currentTrack == nil {
                VStack(spacing: Theme.Spacing.md) {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 28, weight: .light))
                    Text("播放队列是空的")
                        .font(AppFont.font(.subheadline, weight: .semibold))
                }
                .foregroundStyle(.white.opacity(0.5))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    // 完整队列渲染（#125 不限量）：已播段在
                    // 当前行上方，可向上翻看；打开时一次性
                    // 定位当前行，之后自由滚动不回弹锁定；
                    // 切歌不强制拉回（用户翻看中不打扰）。
                    List {
                        ForEach(entries) { entry in
                            queueRow(entry: entry, count: entries.count)
                        }
                        // fix230：拖动排序走行尾随手柄
                        // （QueueDragHandleSlot），行身长按
                        // 菜单截走长按使 onMove 长按拖动
                        // 永不触发；onMove 保留给
                        // VoiceOver 移动动作。fix232：已播
                        // 段与当前行同样有手柄可拖。
                        .onMove { player.moveQueueEntries(fromOffsets: $0, toOffset: $1) }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .scrollIndicators(.hidden)
                    .scrollDisabled(dragState.draggingPosition != nil)
                    // 单曲行向两边延伸（照 Apple 图4）：
                    // 列表吃掉父容器左右 padding 的一部
                    // 分。左 -18 恰抵行内封面 leading
                    // 18，封面与四胶囊/头部封面左缘对齐
                    // （父边距 24 时封面 x=24、收藏星
                    // x=9 在其左侧边距内）；右 -8 使拖
                    // 动手柄右缘边距 24→16，不贴屏边。
                    // 胶囊与「继续播放」行不随之移动。
                    // 横屏/iPad 列间距与右 padding 均
                    // ≥ 此延伸量，星/手柄不溢出列外。
                    .padding(.leading, -18)
                    .padding(.trailing, -8)
                    // 渐隐停靠点收在末端（F4-03）：旧三色
                    // 等距渐变自 50% 高度起线性淡出，队尾
                    // 行长期半透明；改 0/0.92/1.0 后仅末端
                    // 8% 羽化，队尾行可读。
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .black, location: 0),
                                .init(color: .black, location: 0.92),
                                .init(color: .clear, location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    // 打开队列时定位到当前行（官方行为），
                    // 不再保留手动「定位当前」控件。锚点
                    // 与 Panels QueuePanel 统一为 .center
                    // （F4-06：.top 使已播段不可见）；大
                    // 队列下目标行可能尚未物化，首帧后
                    // 两次重试定位，任务随视图消失取消，
                    // 用户开始滚动后不再打扰（重试窗仅
                    // 打开后约 0.5 秒）。
                    .task {
                        let target = player.currentIndex
                        proxy.scrollTo(target, anchor: .center)
                        try? await Task.sleep(for: .milliseconds(150))
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo(target, anchor: .center)
                        try? await Task.sleep(for: .milliseconds(350))
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo(target, anchor: .center)
                    }
                    .onChange(of: locateRequest) { _, _ in
                        let target = player.currentIndex
                        proxy.scrollTo(target, anchor: .center)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                            withAnimation(Theme.Animation.springGentle) {
                                proxy.scrollTo(target, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
        // 四胶囊上移（照 Apple 图4）：去掉原顶部
        // Theme.Spacing.sm padding，胶囊直接贴父
        // 容器给定的头部间距，不再额外下沉一档；
        // 与「继续播放」的 15pt 栈间距不变。
        // 模式说明走统一反馈条（#138 G9）：原队列内官方深色
        // 横幅已迁 FeedbackCenter，全软件反馈样式收一。
    }

    private var repeatLabel: String {
        switch player.repeatMode {
        case .off: return "开启列表循环"
        case .all: return "切换为单曲循环"
        case .one: return "关闭循环播放"
        }
    }

    /// 队列单行（#125 全量队列）：当前行固定 id 供打开时
    /// 一次性定位；全行可拖排序（fix232），已播行无移除
    /// 钮、待播行可左滑移除。行构建独立成函数，避免
    /// List 内容闭包内条件分支与修饰符链叠加加重类型
    /// 推断负担。
    @ViewBuilder
    private func queueRow(entry: QueueEntry, count: Int) -> some View {
        // F4-18：红心口径与 TrackRow 一致（本地收藏
        // 或云端镜像显示命中）。
        let isFavorite = favorites.contains(entry.track)
            || cloudFavorites.displayContains(entry.track)
        if entry.position == player.currentIndex {
            HStack(spacing: 0) {
                CompactQueueRow(
                    track: entry.track, isCurrent: true,
                    currentQueuePosition: player.currentIndex,
                    isPlayingCurrent: player.isPlaying,
                    isFavorite: isFavorite,
                    onNavigate: openDestinationAction
                )
                .equatable()
                QueueDragHandleSlot(
                    position: entry.position,
                    entryCount: count,
                    isMovable: true,
                    tint: .white.opacity(0.46),
                    dragState: dragState)
            }
            // F4-18：当前行不再多加纵向 padding，
            // 与普通行同高，切歌不行高跳动。
            // fix232：当前行可拖（只改队列位置、播放
            // 不中断），拖动视觉层与普通行同口径。
            .modifier(QueueDragRowChrome(
                position: entry.position,
                dragState: dragState,
                highlight: Color.white.opacity(0.12),
                highlightStroke: Color.white.opacity(0.28)))
            // fix238：行背景/分隔线/缩进直接挂行最外层。
            // 原自定义 ViewModifier 包裹时 listRow*
            // 整组未生效（真机整块纯黑+分隔线露出），
            // 与 Panels QueuePanel 同口径直接挂，
            // 流体背景透出。
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
        } else {
            HStack(spacing: 0) {
                CompactQueueRow(
                    track: entry.track, position: entry.position,
                    currentQueuePosition: player.currentIndex,
                    isPlayingCurrent: false,
                    isFavorite: isFavorite,
                    onNavigate: openDestinationAction
                )
                .equatable()
                QueueDragHandleSlot(
                    position: entry.position,
                    entryCount: count,
                    isMovable: true,
                    tint: .white.opacity(0.46),
                    dragState: dragState)
            }
            .modifier(QueueDragRowChrome(
                position: entry.position,
                dragState: dragState,
                highlight: Color.white.opacity(0.12),
                highlightStroke: Color.white.opacity(0.28)))
            // fix238：同当前行，listRow* 直接挂行最外层。
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
            // fix230 手势仲裁：行身长按静止出菜单
            // （trackContextMenu），尾随手柄拖动排序，
            // 触发面分开不互抢。原口径指望 List
            // .onMove 长按拖动，但 contextMenu 截走
            // 长按、拖动永不触发（与资料库 A14 同
            // 结论）。fix232：全行手柄可拖、落点不
            // 限段，VoiceOver onMove 同口径。
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                if entry.position > player.currentIndex {
                    Button(role: .destructive) {
                        player.removeUpcoming(atPosition: entry.position)
                    } label: {
                        Label("移除", systemImage: "trash")
                    }
                }
            }
        }
    }

    private func modeButton<Glyph: View>(
        label: String,
        isActive: Bool,
        isEnabled: Bool = true,
        action: @escaping () -> Void,
        @ViewBuilder glyph: () -> Glyph
    ) -> some View {
        Button(action: action) {
            glyph()
                .font(AppFont.font(size: 20, weight: .semibold))
                .foregroundStyle(
                    isActive
                        ? Color.black.opacity(0.85)
                        : .white.opacity(isEnabled ? 1 : 0.30)
                )
                .frame(maxWidth: .infinity, minHeight: 38)
                .background(
                    isActive ? AnyShapeStyle(.white.opacity(0.96)) : AnyShapeStyle(.white.opacity(0.14)),
                    in: Capsule()
                )
        }
        .buttonStyle(.pressable)
        .disabled(!isEnabled)
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    // MARK: - 模式切换与说明横幅

    // 模式切换后读 player 实时值定横幅文案（切换
    // 同步落盘，直读即新值）。
    private func toggleShuffleWithBanner() {
        player.toggleShuffle()
        showModeBanner(player.shuffleEnabled
            ? (title: "随机播放已打开", subtitle: "歌曲将以随机顺序播放。")
            : (title: "随机播放已关闭", subtitle: "歌曲将按顺序播放。"))
    }

    /// 自动续播胶囊文案（fix194）：单曲循环不续播
    /// 为明示例外，胶囊标签直接注明。
    private var autoPlayLabel: String {
        let base = player.autoPlayEnabled ? "关闭自动续播" : "自动续播"
        return player.repeatMode == .one ? "\(base)（单曲循环时不续播）" : base
    }

    private func cycleRepeatWithBanner() {
        player.cycleRepeatMode()
        switch player.repeatMode {
        case .all:
            showModeBanner((title: "循环播放已打开", subtitle: "播放列表将循环播放；自动续播开启时队尾会先追加新歌。"))
        case .one:
            showModeBanner((title: "单曲循环已打开", subtitle: "当前歌曲将重复播放（单曲循环时不自动续播）。"))
        case .off:
            showModeBanner((title: "循环播放已关闭", subtitle: "播放列表播完后将停止播放。"))
        }
    }

    private func toggleAutoPlayWithBanner() {
        // 续播不可用时按钮已置灰禁用，不弹横幅。
        guard player.autoPlayAvailable else { return }
        player.toggleAutoPlay()
        showModeBanner(player.autoPlayEnabled
            ? (title: "自动续播已打开", subtitle: "队列播到末尾时将自动追加相似歌曲继续播放（单曲循环时不续播）。")
            : (title: "自动续播已关闭", subtitle: "播放列表结束后将停止播放。"))
    }

    private func toggleTransitionWithBanner() {
        player.toggleAutoMix()
        showModeBanner(player.autoMixEnabled
            ? (title: "AutoMix 已打开", subtitle: "歌曲将按节拍与响度平滑过渡至下一首。")
            : (title: "AutoMix 已关闭", subtitle: "歌曲之间将直接切换。"))
    }

    /// 模式切换说明走统一反馈条（#138 G9）：标题与说明
    /// 合成一条文案，样式、停留时长、触觉与全软件一致。
    private func showModeBanner(_ banner: (title: String, subtitle: String)) {
        Haptics.tick()
        FeedbackCenter.shared.show("\(banner.title)：\(banner.subtitle)", kind: .info)
    }
}

/// 队列行（#136 Equatable 隔离）：只比行展示字段
/// 与派生动作（与 Panels QueueRow 同口径），队列
/// 刷新时未变化行跳过 body；当前序位置与播放态
/// 由父视图以值传入，行不观察任何播放对象。
private struct CompactQueueRow: View, Equatable {
    var fontVersion: Int = AppFont.version
    let track: Track
    var isCurrent: Bool = false
    /// 生效序位置（待播行点播用）；当前行无位置。
    var position: Int? = nil
    /// 当前生效序位置（父视图直读 player.currentIndex）：派生移除可见性与
    /// 「下一首播放」动作形态。
    var currentQueuePosition: Int = -1
    /// 当前行声波动画开关（父视图直读 player.isPlaying）。
    var isPlayingCurrent: Bool = false
    /// 已收藏指示（F4-18）：父视图按 TrackRow 同
    /// 口径解析后以值传入。
    var isFavorite: Bool = false
    /// 菜单前往专辑/艺人：播放页内无导航栈，回调宿主
    /// 在播放页之上呈现详情（与歌手名点按同口径）。
    var onNavigate: ((Destination) -> Void)? = nil

    static func == (lhs: CompactQueueRow, rhs: CompactQueueRow) -> Bool {
        lhs.fontVersion == rhs.fontVersion
            && lhs.track.playbackKey == rhs.track.playbackKey
            && lhs.track.album == rhs.track.album
            && lhs.track.artists == rhs.track.artists
            && lhs.track.durationMS == rhs.track.durationMS
            && lhs.track.vipLevel == rhs.track.vipLevel
            && lhs.isCurrent == rhs.isCurrent
            && lhs.position == rhs.position
            && lhs.canRemove == rhs.canRemove
            && lhs.playNextAction == rhs.playNextAction
            && lhs.isPlayingCurrent == rhs.isPlayingCurrent
            && lhs.isFavorite == rhs.isFavorite
    }

    /// F4-04：与执行端 removeUpcoming 守卫一致——仅
    /// 待播行（position > 当前序位置）可移除，已播
    /// 行与当前行不显示移除项（Panels canRemove 同
    /// 口径）。
    private var canRemove: Bool {
        guard let position else { return false }
        return position > currentQueuePosition
    }

    /// 「下一首播放」走移动语义（#135）：待播行把该
    /// 出现位置提到下一首；当前行（无位置）、已播行
    /// 与已经是下一首的行隐藏该项。位置在菜单呈现
    /// 时现读，moveToPlayNext 执行时再守卫一次。
    private var playNextAction: TrackPlayNextAction {
        guard let position, position > currentQueuePosition + 1 else {
            return .hidden
        }
        return .move(position: position)
    }

    var body: some View {
        Button {
            guard !isCurrent, let position else { return }
            PlayerService.shared.jumpToQueuePosition(position)
        } label: {
            HStack(spacing: 12) {
                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(120), animated: false)
                    .frame(width: 46, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        if isCurrent {
                            PlayingIndicator(animating: isPlayingCurrent)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 2.5)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(Color.black.opacity(0.45))
                                )
                                .padding(3)
                        }
                    }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(track.name)
                            .font(AppFont.font(.subheadline, weight: .semibold))
                            .foregroundStyle(isCurrent ? Theme.accent : .white.opacity(0.9))
                            .lineLimit(1)
                    }
                    Text(track.artistNames)
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.white.opacity(0.48))
                        .lineLimit(1)
                }

                Spacer(minLength: Theme.Spacing.xs)
            }
            .padding(.leading, 18)
            .padding(.vertical, Theme.Spacing.xs + 1)
            .overlay(alignment: .leading) {
                if isFavorite {
                    Image(systemName: "star.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                        .padding(.leading, 3)
                        .accessibilityLabel("已收藏")
                }
            }
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Color.white.opacity(0.1))
                    .frame(height: 0.5)
                    .padding(.leading, 18 + 46 + 12)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .trackContextMenu(track: track, playNextAction: playNextAction,
                          onNavigate: onNavigate) {
            if canRemove, let position {
                Button(role: .destructive) {
                    PlayerService.shared.removeUpcoming(atPosition: position)
                } label: {
                    Label("从队列移除", systemImage: "trash")
                }
            }
        }
        .accessibilityLabel("\(track.name)，\(track.artistNames)")
    }
}

#endif

/// 自绘瞄准准星图标（外圈 + 四向准星线 + 中心实心点），用于播放队列「定位当前」按钮。
struct QueueLocateTargetGlyph: View {
    var size: CGFloat = 12
    var color: Color

    var body: some View {
        Canvas { context, canvasSize in
            let w = canvasSize.width
            let h = canvasSize.height
            let center = CGPoint(x: w * 0.5, y: h * 0.5)
            let ringRadius = min(w, h) * 0.34
            let strokeStyle = StrokeStyle(lineWidth: 1.25, lineCap: .round)

            var ring = Path()
            ring.addEllipse(in: CGRect(
                x: center.x - ringRadius,
                y: center.y - ringRadius,
                width: ringRadius * 2,
                height: ringRadius * 2
            ))
            context.stroke(ring, with: .color(color), style: strokeStyle)

            let innerTick = ringRadius - min(w, h) * 0.08
            let outerTick = ringRadius + min(w, h) * 0.14
            var ticks = Path()
            // Top
            ticks.move(to: CGPoint(x: center.x, y: center.y - outerTick))
            ticks.addLine(to: CGPoint(x: center.x, y: center.y - innerTick))
            // Bottom
            ticks.move(to: CGPoint(x: center.x, y: center.y + innerTick))
            ticks.addLine(to: CGPoint(x: center.x, y: center.y + outerTick))
            // Left
            ticks.move(to: CGPoint(x: center.x - outerTick, y: center.y))
            ticks.addLine(to: CGPoint(x: center.x - innerTick, y: center.y))
            // Right
            ticks.move(to: CGPoint(x: center.x + innerTick, y: center.y))
            ticks.addLine(to: CGPoint(x: center.x + outerTick, y: center.y))
            context.stroke(ticks, with: .color(color), style: strokeStyle)

            let dotRadius = min(w, h) * 0.115
            var dot = Path()
            dot.addEllipse(in: CGRect(
                x: center.x - dotRadius,
                y: center.y - dotRadius,
                width: dotRadius * 2,
                height: dotRadius * 2
            ))
            context.fill(dot, with: .color(color))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// 播放队列「定位当前」按钮：红字 + 自绘瞄准图标。
struct QueueLocateCurrentButton: View {
    private static let locateRed = Color(red: 1.0, green: 0.27, blue: 0.34)
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                QueueLocateTargetGlyph(size: 12, color: Self.locateRed)
                Text("定位当前")
                    .font(AppFont.font(.caption, weight: .semibold))
                    .foregroundStyle(Self.locateRed)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("定位当前播放歌曲")
    }
}

