import Observation
import SwiftUI

// MARK: - Lyrics panel

struct LyricsPanel: View {
    /// iPad 迷你栏原地大弹窗复用（2026-12-31）：
    /// 弹窗形态放宽面板、关闭走回调关弹窗；
    /// 播放页面板形态保持原宽与 activePanel 关闭。
    var panelWidth: CGFloat = 320
    /// iPad 右侧抽屉形态（build-272 换实现）：270/271
    /// 点歌词键同栈崩（MetricKit 全系统帧、内存警告
    /// 93 次峰值 1.6GB），隔离修法（AnyView/固定尺寸/
    /// 玻璃改背景层）未治。抽屉形态改简化面板：内容
    /// 延后到滑入动画落定后挂载、静态列表无
    /// ScrollViewReader 自动滚动、无逐行 blur/动画、
    /// 玻璃非交互。播放页面板保持原形态不变。
    var drawerMode: Bool = false
    var onClose: (() -> Void)? = nil
    @Environment(PlayerService.self) private var player

    @State private var isUserScrolling = false
    @State private var drawerContentReady = false
    @State private var resumeTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: Theme.Spacing.none) {
            header
            Divider().opacity(0.3)
            if drawerMode && !drawerContentReady {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if drawerMode {
                drawerContent
            } else {
                content
            }
        }
        .task {
            guard drawerMode, !drawerContentReady else { return }
#if os(iOS)
            CrashCatcher.mark("抽屉歌词面板挂载")
#endif
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            drawerContentReady = true
#if os(iOS)
            CrashCatcher.mark("抽屉歌词内容挂载")
#endif
        }
        .frame(width: panelWidth)
        .frame(maxHeight: .infinity)
        // 玻璃只挂背景形状、不挂滚动内容本体
        // （与 QueuePanel drawerGlass 同口径；
        // build-270 抽屉点歌词键崩的隔离修法）。
        .background {
            Color.clear.compatGlass(
                interactive: !drawerMode, flattenOnWallpaper: false,
                in: RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    /// 抽屉简化歌词列表：静态行、无自动滚动跟随、
    /// 无逐行 blur/动画；当前行只换字重与不透明度。
    @ViewBuilder
    private var drawerContent: some View {
        let lines = player.lyricsStore.lyrics
        if !lines.isEmpty {
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: Theme.Spacing.page) {
                    ForEach(lines) { line in
                        let isActive = line.id == player.highlightedLyricID
                        Button {
                            player.seek(toLyricLine: line)
                        } label: {
                            Text(line.text)
                                .font(AppFont.font(size: 20, weight: isActive ? .bold : .medium))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .opacity(isActive ? 1 : 0.6)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, Theme.Spacing.section)
                .padding(.vertical, Theme.Spacing.section)
            }
        } else if let plain = player.lyricsStore.plainText {
            ScrollView(showsIndicators: false) {
                Text(plain)
                    .font(AppFont.font(size: 15))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.Spacing.section)
            }
        } else {
            EmptyStateView(icon: "quote.bubble", title: "暂无歌词")
        }
    }

    private var header: some View {
        HStack {
            Text("歌词")
                .font(AppFont.font(.headline))
            Spacer()
            Button {
                if let onClose { onClose() } else { player.activePanel = nil }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.pressable)
        }
        .padding(.horizontal, Theme.Spacing.page)
        .padding(.vertical, Theme.Spacing.xxl)
    }

    @ViewBuilder
    private var content: some View {
        let lines = player.lyricsStore.lyrics
        if !lines.isEmpty {
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.page) {
                        Color.clear.frame(height: 120)
                        ForEach(lines) { line in
                            lyricLine(line, isActive: line.id == player.highlightedLyricID)
                                .id(line.id)
                        }
                        Color.clear.frame(height: 160)
                    }
                    .padding(.horizontal, Theme.Spacing.section)
                }
                .onChange(of: player.highlightedLyricID) { id in
                    guard !isUserScrolling, let id else { return }
                    withAnimation(Theme.Animation.springGentle) {
                        proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: 0.36))
                    }
                }
                .onAppear {
                    if let id = player.highlightedLyricID {
                        // ScrollViewProxy is main-actor bound; hop via a
                        // MainActor task instead of a GCD closure, which
                        // is a nonisolated @Sendable context.
                        Task { @MainActor in
                            proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: 0.36))
                        }
                    }
                }
                .onChange(of: player.currentTrack?.id) { _ in
                    proxy.scrollTo(lines.first?.id, anchor: .top)
                }
                .simultaneousGesture(
                    DragGesture().onChanged { _ in
                        isUserScrolling = true
                        resumeTask?.cancel()
                        resumeTask = Task {
                            try? await Task.sleep(for: .seconds(3))
                            guard !Task.isCancelled else { return }
                            isUserScrolling = false
                        }
                    }
                )
            }
        } else if player.lyricsStore.plainText != nil {
            ScrollView(showsIndicators: false) {
                Text(player.lyricsStore.plainText ?? "")
                    .font(AppFont.font(size: 15))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.Spacing.section)
            }
        } else if player.lyricsStore.isLoading {
            VStack(spacing: Theme.Spacing.lg) {
                ProgressView().controlSize(.small)
                Text("歌词加载中…")
                    .font(AppFont.font(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            EmptyStateView(icon: "quote.bubble", title: "暂无歌词")
        }
    }

    private func lyricLine(_ line: LyricLine, isActive: Bool) -> some View {
        Button {
            player.seek(toLyricLine: line)
        } label: {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                if AppSettings.shared.lyricsRomanizationEnabled,
                   let romanization = line.romanization,
                   !romanization.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(romanization)
                        .font(AppFont.font(size: 12))
                        .foregroundStyle(isActive ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                }
                Text(line.text)
                    .font(AppFont.font(size: 20, weight: .bold))
                    .foregroundStyle(.primary)
                if AppSettings.shared.lyricsTranslationEnabled,
                   let translation = line.translation,
                   !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(translation)
                        .font(AppFont.font(size: 13))
                        .foregroundStyle(isActive ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .opacity(isActive ? 1 : 0.75)
            .blur(radius: isActive ? 0 : 0.3)
        }
        .buttonStyle(.plain)
        .animation(Theme.Animation.springGentle, value: isActive)
    }
}

// MARK: - Queue panel

struct QueuePanel: View {
    var panelWidth: CGFloat = 340
    var onClose: (() -> Void)? = nil
    /// iPad 右侧抽屉形态：系统液态玻璃（compatGlass
    /// 即 iOS 26 glassEffect）；播放页面板保持静态材质。
    var drawerGlass: Bool = false
    // F4-18：队列行红心与播放页队列同源同口径。
    private var favorites = FavoritesStore.shared
    private var cloudFavorites = CloudFavoriteStore.shared
    private var player: PlayerService { PlayerService.shared }
    // fix230/232：全行尾随手柄拖动排序状态（与播放
    // 页队列共用 QueueDragState，两处口径一致）。
    @State private var dragState = QueueDragState()
    @State private var locateRequest = 0

    var body: some View {
        // 队列条目单次求值（#139 批 4）：queueEntries 为
        // O(n) 计算属性，ForEach 与头部计数共用同一份。
        let entries = player.queueEntries
        return VStack(spacing: Theme.Spacing.none) {
            header(count: entries.count)
            Divider().opacity(0.3)
            if player.currentTrack != nil {
                // 完整队列（#125 不限量）：已播段在当前行
                // 上方可向上翻看；打开时一次性定位当前行。
                // fix230 拖动排序：行尾随手柄拖动
                // （Apple Music 同款），行身长按菜单与
                // 左滑移除不受影响——长按静止出菜单、
                // 拖手柄排序，两方触发面分开。原口径靠
                // List .onMove 长按拖动，但行上
                // contextMenu 截走长按、拖动永不触发；
                // onMove 保留给 VoiceOver 移动动作。
                // fix232：已播行与当前行同样有手柄可
                // 拖、落点不限段（语义见 moveQueueEntries）。
                // 拖动中锁定列表滚动。
                ScrollViewReader { proxy in
                    List {
                        ForEach(entries) { entry in
                            queueRow(entry: entry, count: entries.count)
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(
                                    top: Theme.Spacing.micro,
                                    leading: Theme.Spacing.lg,
                                    bottom: Theme.Spacing.micro,
                                    trailing: Theme.Spacing.lg))
                        }
                        .onMove { player.moveQueueEntries(fromOffsets: $0, toOffset: $1) }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .scrollIndicators(.hidden)
                    .scrollDisabled(dragState.draggingPosition != nil)
                    // F4-06：锚点与播放页队列统一 .center；
                    // 大队列目标未物化时首帧后两次重试
                    // （约 0.5 秒窗），任务随面板消失取消。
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
            } else {
                EmptyStateView(icon: "list.bullet", title: "播放队列是空的",
                               subtitle: "播放一些音乐吧")
            }
        }
        .frame(width: panelWidth)
        .frame(maxHeight: .infinity)
        // fix241-C ②：用户进入队列面即相关面，放行
        // 冷启动延迟的 LX 预热/预解析；面板消失时
        // 结算未松手的拖动重排（手势被打断兜底）。
        .onAppear { player.notePlaybackSurfaceEntered() }
        .onDisappear { player.settleQueueDragReorder() }
        .background {
            if drawerGlass {
                Color.clear.compatGlass(
                    interactive: true, flattenOnWallpaper: false,
                    in: RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
                    .fill(Theme.Glass.staticMaterial)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    /// 队列单行（#125 全量队列）：当前行固定 id 供打开时
    /// 一次性定位；已播行不可移除。行构建独立成函数，
    /// 不在 List 内容闭包内写局部声明。
    @ViewBuilder
    private func queueRow(entry: QueueEntry, count: Int) -> some View {
        let isCurrent = entry.position == player.currentIndex
        // 「下一首播放」走移动语义（#135）：待播行把
        // 该出现位置提到下一首；当前行、已播行与已经
        // 是下一首的行隐藏该项。
        let playNextAction: TrackPlayNextAction =
            entry.position > player.currentIndex + 1
            ? .move(position: entry.position)
            : .hidden
        HStack(spacing: 0) {
            QueueRow(
                track: entry.track, isCurrent: isCurrent,
                isPlayingCurrent: isCurrent && player.isPlaying,
                isFavorite: favorites.contains(entry.track)
                    || cloudFavorites.displayContains(entry.track),
                canRemove: entry.position > player.currentIndex,
                playNextAction: playNextAction,
                onJump: { player.jumpToQueuePosition(entry.position) },
                onRemove: { player.removeUpcoming(atPosition: entry.position) }
            )
            .equatable()
            QueueDragHandleSlot(
                position: entry.position,
                entryCount: count,
                isMovable: true,
                tint: .secondary,
                dragState: dragState)
        }
        .modifier(QueueDragRowChrome(
            position: entry.position,
            dragState: dragState,
            highlight: Color.primary.opacity(0.08),
            highlightStroke: Color.primary.opacity(0.18)))
    }

    private func header(count: Int) -> some View {
        HStack(spacing: 8) {
            Text("播放队列")
                .font(AppFont.font(.headline))
            Spacer()
            if count > 0 && player.currentTrack != nil {
                QueueLocateCurrentButton {
                    locateRequest += 1
                }
            }
            Text("\(count) 首")
                .font(AppFont.font(size: 11))
                .foregroundStyle(.tertiary)
            Button {
                if let onClose { onClose() } else { player.activePanel = nil }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.pressable)
        }
        .padding(.horizontal, Theme.Spacing.page)
        .padding(.vertical, Theme.Spacing.xxl)
    }
}

private struct QueueRow: View, Equatable {
    var fontVersion: Int = AppFont.version
    let track: Track
    let isCurrent: Bool
    /// Snapshot inputs: the row no longer observes PlayerService, so a
    /// lyric-line publish does not re-render the whole queue.
    let isPlayingCurrent: Bool
    /// 已收藏指示（F4-18）：与播放页队列同口径。
    var isFavorite: Bool = false
    /// 已播段行不可移除（#125 全量队列）：不显示移除钮。
    var canRemove: Bool = true
    /// 「下一首播放」动作形态（#135）：待播行 move，
    /// 当前/已播/已是下一首的行 hidden。参与 == 比较：
    /// 位置随队列变化时菜单动作须同步刷新。
    var playNextAction: TrackPlayNextAction = .hidden
    let onJump: () -> Void
    let onRemove: () -> Void

    static func == (lhs: QueueRow, rhs: QueueRow) -> Bool {
        // 与 TrackRow 同口径（审计 #3）：只比行展示字段，
        // 不深比整个 Track。
        lhs.fontVersion == rhs.fontVersion
            && lhs.track.playbackKey == rhs.track.playbackKey
            && lhs.track.album == rhs.track.album
            && lhs.track.artists == rhs.track.artists
            && lhs.track.durationMS == rhs.track.durationMS
            && lhs.isCurrent == rhs.isCurrent
            && lhs.isPlayingCurrent == rhs.isPlayingCurrent
            && lhs.isFavorite == rhs.isFavorite
            && lhs.canRemove == rhs.canRemove
            && lhs.playNextAction == rhs.playNextAction
    }

    @State private var isHovering = false

    var body: some View {
        Button {
            guard !isCurrent else { return }
            onJump()
        } label: {
            HStack(spacing: Theme.Spacing.lg) {
                // 当前行声波占行首槽位（与单曲行同口径），
                // 槽位恒定宽，非当前行留空。
                ZStack {
                    if isCurrent {
                        PlayingIndicator(animating: isPlayingCurrent)
                    }
                }
                .frame(width: SpectrumBarsView.width)
                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(96), animated: false, maxPixelSize: 96)
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    Text(track.name)
                        .font(AppFont.font(size: 12.5, weight: .medium))
                        .foregroundStyle(isCurrent ? Theme.accent : .primary)
                        .lineLimit(1)
                    Text(track.artistNames)
                        .font(AppFont.font(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: Theme.Spacing.none)
                // F4-18：已收藏红心在尾随簇最左，
                // 与播放页队列、全软件单曲行同口径；
                // 当前行声波在行首槽位。
                if isFavorite {
                    Image(systemName: "heart.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.red)
                        .accessibilityLabel("已收藏")
                }
                if isHovering, canRemove {
                    Button {
                        onRemove()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.pressable)
                }
            }
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, Theme.Spacing.sm)
            .contentShape(Rectangle())
        }
        .buttonStyle(.interactiveRow)
        // 面板是浮层、无导航栈承接：前往专辑/艺人走
        // openDestination 关面板后 push 到当前 tab 栈。
        .trackContextMenu(track: track,
                          playNextAction: playNextAction,
                          onNavigate: { PlayerService.shared.openDestination($0) }) {
            // F4-04：菜单条件与执行端守卫一致——仅待播
            // 行（position > 当前序位置）显示移除，已播
            // 行与当前行不显示（旧条件 !isCurrent 让已播
            // 行点了静默无效）。
            if canRemove {
                Button(role: .destructive) {
                    onRemove()
                } label: {
                    Label("从队列移除", systemImage: "trash")
                }
            }
        }
        .onHover { isHovering = $0 }
    }
}

// MARK: - 队列拖动排序（fix230，两处队列共用）

/// 队列手柄拖动状态盒：被拖生效序位置、起拖位置与
/// 纵向位移。只在 MainActor 上读写（手势回调在主
/// 线程）；rowHeight 由行几何测量写入、拖动中不更新
/// 防反馈。offsetY 把模型已移动的行数折回视觉位移，
/// 被拖行跟手、其余行由 List 布局让位。
@MainActor
@Observable
final class QueueDragState {
    private(set) var draggingPosition: Int?
    private(set) var startPosition: Int?
    private(set) var translationY: CGFloat = 0
    @ObservationIgnored var rowHeight: CGFloat = 0

    func begin(position: Int) {
        draggingPosition = position
        startPosition = position
        translationY = 0
    }

    func update(translationY: CGFloat) {
        self.translationY = translationY
    }

    func moved(to position: Int) {
        draggingPosition = position
    }

    func end() {
        draggingPosition = nil
        startPosition = nil
        translationY = 0
    }

    func offsetY(for position: Int) -> CGFloat {
        guard draggingPosition == position, let startPosition,
              rowHeight > 0 else { return 0 }
        return translationY - CGFloat(position - startPosition) * rowHeight
    }
}

/// 行尾随拖动手柄槽（fix232 全行）：每行都显示
/// 手柄可拖起。拖动跨行只改本地生效序
/// （fix241-C ④ 去抖：中间顺序不付 AutoMix 作废
/// 与 LX 预解析成本），松手一次结算
/// noteManualQueueReorder + refreshLXPreResolves；
/// 已播行拖入待播
/// 段重新排入待播、待播行拖入已播段移出待播、
/// 拖当前行只改位置不中断播放。随机模式下改的
/// 是随机生效序，下一首按拖后顺序；关随机回原
/// 序时手动序不保留（toggleShuffle 既有口径）。
struct QueueDragHandleSlot: View {
    let position: Int
    let entryCount: Int
    let isMovable: Bool
    let tint: Color
    let dragState: QueueDragState

    var body: some View {
        if isMovable {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 36, height: 44)
                .contentShape(Rectangle())
                .highPriorityGesture(dragGesture)
                .accessibilityLabel("拖动排序")
        } else {
            Color.clear
                .frame(width: 36, height: 44)
        }
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                let player = PlayerService.shared
                if dragState.draggingPosition == nil {
                    dragState.begin(position: position)
#if os(iOS)
                    Haptics.tick()
#endif
                }
                dragState.update(translationY: value.translation.height)
                guard let dragging = dragState.draggingPosition,
                      let start = dragState.startPosition,
                      dragState.rowHeight > 0 else { return }
                let steps = Int((value.translation.height
                    / dragState.rowHeight).rounded())
                let desired = min(max(start + steps, 0), entryCount - 1)
                guard desired != dragging else { return }
                withAnimation(Theme.Animation.springSnappy) {
                    player.moveQueueEntries(
                        fromOffsets: IndexSet(integer: dragging),
                        toOffset: desired > dragging ? desired + 1 : desired,
                        settle: false)
                }
                dragState.moved(to: desired)
            }
            .onEnded { _ in
                // fix241-C ④：松手一次结算（作废+预解析
                // 刷新只付一次）；未跨行拖动时结算为
                // 无操作。
                PlayerService.shared.settleQueueDragReorder()
                withAnimation(Theme.Animation.springSnappy) { dragState.end() }
            }
    }
}

/// 被拖行视觉层：跟手偏移、置顶与高亮底，行高测量
/// 供拖动步进换算。偏移与高亮在 Equatable 行外层，
/// 拖动帧不重渲染行内容。
struct QueueDragRowChrome: ViewModifier {
    let position: Int
    let dragState: QueueDragState
    let highlight: Color
    let highlightStroke: Color

    func body(content: Content) -> some View {
        let isDragging = dragState.draggingPosition == position
        content
            .background {
                // fix238：队列背景透明后被拖行高亮加描边
                // 保可读（流体/玻璃底上边界清晰），非拖
                // 动行无底色、背景全透。
                if isDragging {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(highlight)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(highlightStroke, lineWidth: 0.5)
                        )
                }
            }
            .offset(y: dragState.offsetY(for: position))
            .zIndex(isDragging ? 1 : 0)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                if dragState.draggingPosition == nil, height > 0 {
                    dragState.rowHeight = height
                }
            }
    }
}
