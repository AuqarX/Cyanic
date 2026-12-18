import SwiftUI

// MARK: - Lyrics panel

struct LyricsPanel: View {
    @Environment(PlayerService.self) private var player

    @State private var isUserScrolling = false
    @State private var resumeTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: Theme.Spacing.none) {
            header
            Divider().opacity(0.3)
            content
        }
        .frame(width: 320)
        .frame(maxHeight: .infinity)
        .compatGlass(interactive: true, flattenOnWallpaper: false, in: RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    private var header: some View {
        HStack {
            Text("歌词")
                .font(AppFont.font(.headline))
            Spacer()
            Button {
                player.activePanel = nil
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
    // F4-18：队列行红心与播放页队列同源同口径。
    private var favorites = FavoritesStore.shared
    private var cloudFavorites = CloudFavoriteStore.shared
    private var player: PlayerService { PlayerService.shared }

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
                // F4-05 与播放页队列同步：List .onMove 拖动
                // 排序 + 长按菜单两方仲裁（长按静止出菜单、
                // 长按拖动排序），已播行与当前行
                // moveDisabled 不可拖起，落点守卫在
                // moveQueueEntries。原 ScrollView 无排序
                // 能力，两处队列手势口径不一致。
                ScrollViewReader { proxy in
                    List {
                        ForEach(entries) { entry in
                            queueRow(entry: entry)
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(
                                    top: Theme.Spacing.micro,
                                    leading: Theme.Spacing.lg,
                                    bottom: Theme.Spacing.micro,
                                    trailing: Theme.Spacing.lg))
                                .moveDisabled(
                                    entry.position <= player.currentIndex)
                        }
                        .onMove { player.moveQueueEntries(fromOffsets: $0, toOffset: $1) }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .scrollIndicators(.hidden)
                    // F4-06：锚点与播放页队列统一 .center；
                    // 大队列目标未物化时首帧后两次重试
                    // （约 0.5 秒窗），任务随面板消失取消。
                    .task {
                        proxy.scrollTo("queue-panel-current", anchor: .center)
                        try? await Task.sleep(for: .milliseconds(150))
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo("queue-panel-current", anchor: .center)
                        try? await Task.sleep(for: .milliseconds(350))
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo("queue-panel-current", anchor: .center)
                    }
                }
            } else {
                EmptyStateView(icon: "list.bullet", title: "播放队列是空的",
                               subtitle: "播放一些音乐吧")
            }
        }
        .frame(width: 340)
        .frame(maxHeight: .infinity)
        .background(Theme.Glass.staticMaterial)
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
    private func queueRow(entry: QueueEntry) -> some View {
        let isCurrent = entry.position == player.currentIndex
        // 「下一首播放」走移动语义（#135）：待播行把
        // 该出现位置提到下一首；当前行、已播行与已经
        // 是下一首的行隐藏该项。
        let playNextAction: TrackPlayNextAction =
            entry.position > player.currentIndex + 1
            ? .move(position: entry.position)
            : .hidden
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
        .id(isCurrent ? "queue-panel-current" : "queue-panel-\(entry.position)")
    }

    private func header(count: Int) -> some View {
        HStack {
            Text("播放队列")
                .font(AppFont.font(.headline))
            Text("\(count) 首")
                .font(AppFont.font(size: 11))
                .foregroundStyle(.tertiary)
            Spacer()
            Button {
                player.activePanel = nil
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
                    HStack(spacing: Theme.Spacing.sm) {
                        Text(track.name)
                            .font(AppFont.font(size: 12.5, weight: .medium))
                            .foregroundStyle(isCurrent ? Theme.accent : .primary)
                            .lineLimit(1)
                        if track.isVIP { VIPBadge(level: track.vipLevel) }
                    }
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
