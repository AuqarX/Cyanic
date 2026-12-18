import SwiftUI
#if os(iOS)
import UIKit
#endif

enum TrackRowStyle: Equatable {
    /// Artwork + album column (playlists, search, daily).
    case full
    /// Track number, no artwork (album pages).
    case albumTrack
    /// Compact with artwork, no album column (artist hot songs, panels).
    case compact
    /// Artist page rows: 50pt artwork, album subtitle, visible … menu,
    /// current-track highlight (MeloX-style artist detail).
    case artist
    /// Playlist/album detail rows: index or playing state, 50pt artwork,
    /// artist subtitle, visible … menu, current-track highlight.
    case playlist
    /// Search result rows (Apple Music search shape): 50pt artwork,
    /// title with VIP/SVIP badge, artist below, trailing … menu,
    /// hairline divider between rows.
    case search
}

// MARK: - Row

/// Shared favorite toggle for track rows: rows receive favorite
/// snapshots and report the tap upward instead of observing the store.
/// 与播放页星星/菜单共用 TrackFavoriteAction：两平台已登录
/// 走官方写→回读→镜像，未登录/无官方接口走本地存储。
@MainActor
func toggleTrackFavoriteWithToast(_ track: Track) {
    // 收藏触觉下沉到行层入口（#138 G7）：菜单/红心路径
    // 无 pressable 按压触觉，在此补一次；播放页星星走
    // pressable 样式自带触觉，不经此入口、无重复。
    #if os(iOS)
    Haptics.tap()
    #endif
    TrackFavoriteAction.toggle(track)
}

struct TrackRow: View, Equatable {
    let track: Track
    /// 行构造时算一次的播放键（性能治理，审计 #3）：
    /// == 比较与父级收藏/当前判定共用，不再每帧重复
    /// 构造含字典查找与歌手名拼接的 playbackKey。
    let playbackKey: String
    let index: Int
    var style: TrackRowStyle = .full
    var playability: TrackPlayability = .playable
    /// Extra trailing text (e.g. play count for recents).
    var trailingText: String?
    /// Set when the row lives inside a user's own playlist (enables 删除).
    var removableFromPlaylistID: Int?
    /// Playback/favorite snapshots resolved by the parent list. The row
    /// deliberately does not observe PlayerService or the favorite
    /// stores: PlayerService republishes on
    /// every lyric-line change, which used to re-render every visible
    /// row in every list. Parents observe once and pass plain values;
    /// Equatable then skips rows whose snapshot did not change.
    var isCurrent = false
    var isPlayingCurrent = false
    var servedQuality: String?
    var isLocallyFavorite = false
    var isCloudFavorite = false
    var onRemoved: (() -> Void)?
    /// Set in the library downloads segment: adds 删除下载 to the
    /// original long-press menu without replacing its other items.
    var onDeleteDownload: (() -> Void)?
    /// 资料库已下载段传入：行封面登记为专辑详情 zoom 转场源。
    /// 同一专辑只给首行登记，避免同 ID 多源。
    var zoomSourceID: String?
    /// 搜索单曲行传入：.full 行也露出菜单「去歌手/去专辑」
    /// 入口（搜索结果的详情入口），入口走值型
    /// NavigationLink 直达 push。
    var showsDestinationEntries = false
    /// 左滑操作开关（#138 C18）：默认开；手动排序/批量
    /// 选择等手势占用场景由宿主关掉（资料库手动排序
    /// 模式的关闭接线在 LibraryView 侧）。macOS 无
    /// 滑动呈现，开关不生效。
    var allowsSwipeActions = true
    var onToggleFavorite: () -> Void = {}
    /// Font version at init: part of equality so a font
    /// import re-renders rows instead of reusing them.
    let fontVersion: Int
    let onPlay: () -> Void

    init(track: Track,
         playbackKey: String? = nil,
         index: Int,
         style: TrackRowStyle = .full,
         playability: TrackPlayability = .playable,
         trailingText: String? = nil,
         removableFromPlaylistID: Int? = nil,
         isCurrent: Bool = false,
         isPlayingCurrent: Bool = false,
         servedQuality: String? = nil,
         isLocallyFavorite: Bool = false,
         isCloudFavorite: Bool = false,
         onRemoved: (() -> Void)? = nil,
         onDeleteDownload: (() -> Void)? = nil,
         zoomSourceID: String? = nil,
         showsDestinationEntries: Bool = false,
         allowsSwipeActions: Bool = true,
         onToggleFavorite: @escaping () -> Void = {},
         onPlay: @escaping () -> Void) {
        self.track = track
        self.playbackKey = playbackKey ?? track.playbackKey
        self.index = index
        self.style = style
        self.playability = playability
        self.trailingText = trailingText
        self.removableFromPlaylistID = removableFromPlaylistID
        self.isCurrent = isCurrent
        self.isPlayingCurrent = isPlayingCurrent
        self.servedQuality = servedQuality
        self.isLocallyFavorite = isLocallyFavorite
        self.isCloudFavorite = isCloudFavorite
        self.onRemoved = onRemoved
        self.onDeleteDownload = onDeleteDownload
        self.zoomSourceID = zoomSourceID
        self.showsDestinationEntries = showsDestinationEntries
        self.allowsSwipeActions = allowsSwipeActions
        self.onToggleFavorite = onToggleFavorite
        self.onPlay = onPlay
        self.fontVersion = AppFont.version
    }

    static func == (lhs: TrackRow, rhs: TrackRow) -> Bool {
        // 只比行展示真正用到的字段（#120 性能治理，审计 #3）：
        // 整 Track 深比较含 sourceMetadata 字典与音频可用性，
        // 每帧每行都跑成本高。playbackKey 已含来源/曲目 id/
        // 歌名/歌手名；其余展示字段逐个列全，菜单动作依赖的
        // 歌手/专辑 id、MV、云盘、版权标记都在比较内。
        lhs.fontVersion == rhs.fontVersion
            && lhs.playbackKey == rhs.playbackKey
            && lhs.track.album == rhs.track.album
            && lhs.track.artists == rhs.track.artists
            && lhs.track.vipLevel == rhs.track.vipLevel
            && lhs.track.subtitle == rhs.track.subtitle
            && lhs.track.fee == rhs.track.fee
            && lhs.track.durationMS == rhs.track.durationMS
            && lhs.track.mvID == rhs.track.mvID
            && lhs.track.isCloud == rhs.track.isCloud
            && lhs.track.noCopyright == rhs.track.noCopyright
            && lhs.track.audioAvailability == rhs.track.audioAvailability
            // 菜单/制作人员页依赖的字段（#138 G10）：曲序
            // 与碟号进制作人员名单，来源与专辑原生 ID
            // 决定「前往专辑/艺人」目标与电台平台；此前
            // 不在比较内，源数据补齐这些字段时菜单会
            // 滞后一帧才跟上。
            && lhs.track.trackNo == rhs.track.trackNo
            && lhs.track.disc == rhs.track.disc
            && lhs.track.source == rhs.track.source
            && lhs.track.sourceMetadata["source"] == rhs.track.sourceMetadata["source"]
            && lhs.track.sourceMetadata["albumMid"] == rhs.track.sourceMetadata["albumMid"]
            && lhs.track.sourceMetadata["albumId"] == rhs.track.sourceMetadata["albumId"]
            && lhs.index == rhs.index
            && lhs.style == rhs.style
            && lhs.playability == rhs.playability
            && lhs.trailingText == rhs.trailingText
            && lhs.removableFromPlaylistID == rhs.removableFromPlaylistID
            && lhs.isCurrent == rhs.isCurrent
            && lhs.isPlayingCurrent == rhs.isPlayingCurrent
            && lhs.servedQuality == rhs.servedQuality
            && lhs.isLocallyFavorite == rhs.isLocallyFavorite
            && lhs.isCloudFavorite == rhs.isCloudFavorite
            && (lhs.onRemoved == nil) == (rhs.onRemoved == nil)
            && (lhs.onDeleteDownload == nil) == (rhs.onDeleteDownload == nil)
            && lhs.zoomSourceID == rhs.zoomSourceID
            && lhs.showsDestinationEntries == rhs.showsDestinationEntries
            && lhs.allowsSwipeActions == rhs.allowsSwipeActions
    }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ScaledMetric(relativeTo: .body) private var compactArtworkSize: CGFloat = 48
    @ScaledMetric(relativeTo: .body) private var compactRowHeight: CGFloat = 64
    @ScaledMetric(relativeTo: .body) private var compactAlbumRowHeight: CGFloat = 50
    @State private var isHovering = false
    @State private var showCredits = false
    @State private var showAddToPlaylist = false
    #if os(iOS)
    @State private var showDownloadOptions = false
    #endif
    private var isPlayable: Bool { playability == .playable }
    private var showsArtwork: Bool { style != .albumTrack }
    private var showsVIPBadge: Bool {
        track.isVIP
    }

    /// Search rows label their source platform (build131
    /// aggregate results mix platforms in one list) and
    /// mark preview-only tracks so a 30-second preview is
    /// never mistaken for the full song.
    private var searchSourcePlatform: LXCatalogPlatform? {
        guard style == .search else { return nil }
        let raw = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
        return LXCatalogPlatform(rawValue: raw)
    }

    private var showsPreviewBadge: Bool {
        style == .search && track.sourceMetadata["previewOnly"] == "1"
    }

    private var hidesLeadingIndex: Bool {
        if style == .artist { return true }
        if style == .search { return true }
        if style == .playlist { return false }
        // 列表型详情页（云盘/本地等 .compact 行，build126）：
        // 与歌单/专辑详情同口径显示序号，不再因紧凑隐藏。
        if style == .compact { return false }
        #if os(iOS)
        return isCompact && showsArtwork
        #else
        return false
        #endif
    }

    private var isCompact: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone || horizontalSizeClass == .compact
        #else
        return false
        #endif
    }

    var body: some View {
        swipeWrappedRow
            .sheet(isPresented: $showCredits) {
                TrackCreditsSheet(track: track)
            }
            .sheet(isPresented: $showAddToPlaylist) {
                AddToPlaylistSheet(track: track)
            }
            #if os(iOS)
            .sheet(isPresented: $showDownloadOptions) {
                DownloadOptionsSheet(tracks: [track])
            }
            #endif
    }

    /// 行本体 + 左滑操作（#138 C18）：滑动容器只在
    /// iOS 且开关开启、场景有动作时挂载；长按菜单
    /// 挂在行本体上，滑出的按钮区不触发菜单。
    @ViewBuilder
    private var swipeWrappedRow: some View {
        #if os(iOS)
        if allowsSwipeActions, !swipeActions.isEmpty {
            TrackSwipeReveal(actions: swipeActions,
                             fullSwipeActionID: fullSwipeActionID,
                             rowHeight: rowHeight) {
                rowContent
            }
        } else {
            rowContent
        }
        #else
        rowContent
        #endif
    }

    /// 左滑动作（#138 C18，场景口径对齐 Apple Music）：
    /// 自建/本地歌单行只有删除（红）；已下载行只有
    /// 删除下载（红）；其余普通行加入歌单 + 收藏
    /// （收藏靠右边缘、全滑触发）。删除走与长按菜单
    /// 同一既有逻辑与反馈条。
    private var swipeActions: [TrackSwipeAction] {
        if onRemoved != nil {
            return [TrackSwipeAction(
                id: "removeFromPlaylist", title: "删除",
                systemImage: "trash", tint: .red) {
                onRemoved?()
                FeedbackCenter.shared.show(String(localized: "已从歌单中删除"), kind: .success)
            }]
        }
        if onDeleteDownload != nil {
            return [TrackSwipeAction(
                id: "deleteDownload", title: "删除下载",
                systemImage: "trash", tint: .red) {
                onDeleteDownload?()
            }]
        }
        let favorite = isLocallyFavorite || isCloudFavorite
        return [
            TrackSwipeAction(
                id: "addToPlaylist", title: "加入歌单",
                systemImage: "text.badge.plus", tint: Theme.accent) {
                showAddToPlaylist = true
            },
            TrackSwipeAction(
                id: "favorite", title: favorite ? "取消收藏" : "收藏",
                systemImage: favorite ? "heart.slash" : "heart.fill",
                tint: .red) {
                onToggleFavorite()
            }
        ]
    }

    private var fullSwipeActionID: String? {
        if onRemoved != nil { return "removeFromPlaylist" }
        if onDeleteDownload != nil { return "deleteDownload" }
        return "favorite"
    }

    private var rowContent: some View {
        HStack(spacing: Theme.Spacing.xl) {
            if style == .artist {
                // 歌手排行行（build126）：左侧名次序号与发现
                // 页榜单同口径（SF 粗体窄体），正在播放时
                // 序号让位声波（封面不压徽标）。
                ZStack {
                    if isCurrent {
                        PlayingIndicator(animating: isPlayingCurrent)
                    } else {
                        Text(String(index))
                            .font(RankNumeralFont.font(size: 15))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.65)
                    }
                }
                .frame(width: 36)
            } else if !hidesLeadingIndex {
                leadingIndicator
            } else {
                // 无序号行（搜索/紧凑）：声波占行首槽位，
                // 槽位恒定宽，非当前行留空，行高与对齐不变。
                ZStack {
                    if isCurrent {
                        PlayingIndicator(animating: isPlayingCurrent)
                    }
                }
                .frame(width: 36)
            }

            if showsArtwork {
                artwork
                    .libraryZoomSource(zoomSourceID)
            }

            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                HStack(spacing: Theme.Spacing.sm) {
                    Text(track.name)
                        .font(style == .search
                              ? AppFont.font(size: 16, weight: .medium)
                              : (isCompact ? AppFont.font(.callout, weight: .medium) : AppFont.font(size: 13, weight: .medium)))
                        .foregroundStyle(isCurrent ? Theme.accent : .primary)
                        .lineLimit(1)
                    if let subtitle = track.subtitle, !isCompact {
                        Text("(\(subtitle))")
                            .font(AppFont.font(size: 12))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    if showsVIPBadge {
                        VIPBadge(level: track.vipLevel)
                    }
                    if showsPreviewBadge {
                        Text("试听")
                            .font(AppFont.font(size: 8.5, weight: .bold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, Theme.Spacing.xs)
                            .padding(.vertical, Theme.Spacing.micro)
                            .overlay(
                                RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous)
                                    .stroke(Color.secondary.opacity(0.5), lineWidth: 0.5))
                            .accessibilityLabel("仅 30 秒试听")
                    }
                    if let searchSourcePlatform {
                        PlatformGlyph(platform: searchSourcePlatform, size: 13)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(Text(verbatim: searchSourcePlatform.displayName))
                    }
                }
                Text(style == .artist && !track.album.name.isEmpty ? track.album.name : track.artistNames)
                    .font(isCompact ? AppFont.font(.footnote) : AppFont.font(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if style == .full && !isCompact {
                Text(track.album.name)
                    .font(AppFont.font(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: 220, alignment: .leading)
            }

            if let reason = playability.reason {
                Text(reason)
                    .font(AppFont.font(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, Theme.Spacing.sm)
                    .padding(.vertical, Theme.Spacing.micro)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous))
            }

            // 右侧簇：红心（已收藏才出现）→ 尾随文本（如
            // 听歌排行「N 次」）→ •••；红心增减只影响
            // 歌名可用宽，••• 位置恒定。
            HStack(spacing: Theme.Spacing.lg) {
                if isLocallyFavorite || isCloudFavorite {
                    Image(systemName: "heart.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.red)
                        .accessibilityLabel("已收藏")
                }

                if let trailingText {
                    Text(trailingText)
                        .font(AppFont.font(size: 11).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }

                // 专辑行（#138 C5 改 .albumTrack）保留可见
                // •••：与原 .playlist 样式同口径，长按之外
                // 仍有显式菜单入口（Apple Music 专辑行同款）。
                if style == .artist || style == .search || style == .playlist || style == .albumTrack {
                    artistMenuButton
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, isCompact ? 6 : 5)
        // Fixed row height keeps lazy-stack height estimation exact,
        // preventing scroll-offset jumps in long lists (#3).
        .frame(height: rowHeight)
        .opacity(isPlayable ? 1 : 0.45)
        .background(
            RoundedRectangle(cornerRadius: style == .artist ? Theme.Radius.large : Theme.Radius.standard, style: .continuous)
                .fill(rowBackground)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(AppAnimation.quick) { isHovering = hovering }
        }
        #if os(macOS)
        .onTapGesture(count: 2) {
            if isPlayable { onPlay() }
        }
        #else
        .onTapGesture {
            if isPlayable { onPlay() }
        }
        #endif
        .contextMenu { trackMenuItems } preview: {
            EntityPreviewHeader(
                coverURL: track.album.picUrl?.resizedImageURL(256),
                title: track.name,
                subtitle: track.artistNames,
                detail: track.album.name.isEmpty ? nil : track.album.name,
                destination: TrackMenuDestinations.previewDestination(for: track))
        }
    }

    private var rowBackground: Color {
        if style == .artist || style == .playlist, isCurrent {
            return Theme.accent.opacity(0.16)
        }
        return isHovering ? Color.primary.opacity(0.06) : .clear
    }

    private var artistMenuButton: some View {
        Menu {
            trackMenuItems
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 36, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("更多操作")
    }

    @ViewBuilder
    private var artwork: some View {
        if style == .artist || style == .playlist || style == .search {
            CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(160), animated: false, maxPixelSize: 160)
                .frame(width: 50, height: 50)
                // 正在播放指示统一在行首槽位，封面不压徽标。
                .compositingGroup()
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
        } else if isCompact {
            CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(160), animated: false, maxPixelSize: 160)
                .frame(width: compactArtworkSize, height: compactArtworkSize)
                .compositingGroup()
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
        } else {
            CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(96), animated: false, maxPixelSize: 96)
                .frame(width: 42, height: 42)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
        }
    }

    private var rowHeight: CGFloat {
        if style == .artist || style == .playlist || style == .search {
            return 64
        }
        if style == .albumTrack {
            return isCompact ? compactAlbumRowHeight : 46
        }
        return isCompact ? compactRowHeight : 52
    }

    @ViewBuilder
    private var leadingIndicator: some View {
        ZStack {
            if isCurrent {
                PlayingIndicator(animating: isPlayingCurrent)
            } else if isHovering, isPlayable {
                Button(action: onPlay) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.pressable)
            } else {
                // 详情页序号（build126）：与发现页排行榜同
                // 口径（SF 粗体窄体、行首定宽），三位数靠
                // 缩放不挤压封面；正在播放时声波替换序号。
                Text(String(index))
                    .font(RankNumeralFont.font(size: 15))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
            }
        }
        .frame(width: 36)
    }

    /// 单曲统一菜单（#120 长按菜单统一轮）：长按与 •••
    /// 共用 EntityMenus 的 TrackMenuContent（参考图二），
    /// 收藏状态在菜单呈现时现读 TrackFavoriteAction 的
    /// O(1) 快照（#138 G10：不再用行构造时快照，行被
    /// Equatable 跳过重渲染时菜单收藏态也不滞后），
    /// 上下文项（从本地歌单删除/删除下载）保留在规格
    /// 项之后。
    private var trackMenuItems: some View {
        TrackMenuContent(
            track: track,
            isFavorite: { TrackFavoriteAction.isLiked(track) },
            onToggleFavorite: { onToggleFavorite() },
            onAddToPlaylist: { PlayerService.shared.addToQueue([track]) },
            onShowCredits: { showCredits = true },
            onDownload: downloadAction
        ) {
            if onRemoved != nil {
                Button("从本地歌单中删除", role: .destructive) {
                    onRemoved?()
                    FeedbackCenter.shared.show(String(localized: "已从歌单中删除"), kind: .success)
                }
            }
            if onDeleteDownload != nil {
                Button("删除下载", role: .destructive) {
                    onDeleteDownload?()
                }
            }
        }
    }

    private var downloadAction: (@MainActor () -> Void)? {
        #if os(iOS)
        return { showDownloadOptions = true }
        #else
        return nil
        #endif
    }
}

// MARK: - 左滑操作（#138 C18）

/// 单曲行左滑动作：标题/图标/底色与执行闭包。
/// 动作顺序即视觉左→右顺序，靠右边缘的动作可全滑
/// 触发（见 TrackSwipeReveal.fullSwipeActionID）。
struct TrackSwipeAction: Identifiable {
    let id: String
    let title: String
    let systemImage: String
    let tint: Color
    let action: () -> Void
}

/// 单曲行左滑揭示容器：TrackListView 是 LazyVStack
/// 嵌在各页 ScrollView 内、不是 List，系统
/// swipeActions 在此不生效，故自研揭示手势对齐
/// Apple Music 的滑动呈现：左滑露出尾随动作、全滑
/// 触发边缘动作、滑开后点行收起不点播。手势用
/// simultaneous + 方向锁定与纵向滚动共存：首帧
/// 纵向占优即放弃本轮手势，滚动不受影响；长按
/// 菜单需静止按住，横滑移动即取消长按、两者不
/// 冲突。按钮区宽度随揭示量伸缩，行内容透明底
/// 滑开后露出区恰为按钮区，不需要不透明衬底、
/// 沉浸背景下不出现色块。
private struct TrackSwipeReveal<Content: View>: View {
    let actions: [TrackSwipeAction]
    var fullSwipeActionID: String? = nil
    let rowHeight: CGFloat
    @ViewBuilder var content: () -> Content

    @State private var revealed = false
    @State private var dragTranslation: CGFloat = 0
    @State private var isSwiping = false
    @State private var gestureLockedOut = false

    private let actionWidth: CGFloat = 68
    private var actionsWidth: CGFloat { CGFloat(actions.count) * actionWidth }

    private var offset: CGFloat {
        let base: CGFloat = revealed ? -actionsWidth : 0
        let raw = base + dragTranslation
        if raw > 0 { return 0 }
        if raw < -actionsWidth {
            return -actionsWidth + (raw + actionsWidth) * 0.35
        }
        return raw
    }

    init(
        actions: [TrackSwipeAction],
        fullSwipeActionID: String? = nil,
        rowHeight: CGFloat,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.actions = actions
        self.fullSwipeActionID = fullSwipeActionID
        self.rowHeight = rowHeight
        self.content = content
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            HStack(spacing: Theme.Spacing.none) {
                ForEach(actions) { action in
                    Button {
                        perform(action)
                    } label: {
                        VStack(spacing: Theme.Spacing.xs) {
                            Image(systemName: action.systemImage)
                                .font(.system(size: 17, weight: .semibold))
                            Text(action.title)
                                .font(AppFont.font(size: 11, weight: .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: rowHeight)
                        .background(action.tint)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: action.title))
                }
            }
            .frame(width: max(0, -offset))
            .clipped()
            .allowsHitTesting(revealed)
            .accessibilityHidden(!revealed)

            content()
                .offset(x: offset)
                .overlay {
                    if revealed {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { close() }
                            .accessibilityHidden(true)
                    }
                }
                .simultaneousGesture(swipeGesture)
        }
        .clipped()
    }

    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 14, coordinateSpace: .local)
            .onChanged { value in
                if gestureLockedOut { return }
                if !isSwiping {
                    // 首帧定轴：纵向占优放弃本轮手势，
                    // 纵向滚动全程不受滑动容器影响。
                    if abs(value.translation.height) > abs(value.translation.width) {
                        gestureLockedOut = true
                        return
                    }
                    isSwiping = true
                }
                dragTranslation = value.translation.width
            }
            .onEnded { value in
                defer {
                    isSwiping = false
                    gestureLockedOut = false
                }
                guard isSwiping else { return }
                let base: CGFloat = revealed ? -actionsWidth : 0
                let total = base + value.translation.width
                if let fullSwipeActionID,
                   total < -(actionsWidth + 56),
                   let action = actions.first(where: { $0.id == fullSwipeActionID }) {
                    perform(action)
                    return
                }
                let shouldReveal = total < -actionsWidth / 2
                if shouldReveal != revealed {
                    #if os(iOS)
                    Haptics.tap()
                    #endif
                }
                withAnimation(Theme.Animation.springSnappy) {
                    revealed = shouldReveal
                    dragTranslation = 0
                }
            }
    }

    private func perform(_ action: TrackSwipeAction) {
        #if os(iOS)
        Haptics.tap()
        #endif
        withAnimation(Theme.Animation.springSnappy) {
            revealed = false
            dragTranslation = 0
        }
        action.action()
    }

    private func close() {
        withAnimation(Theme.Animation.springSnappy) {
            revealed = false
            dragTranslation = 0
        }
    }
}

// MARK: - Playing indicator

/// The four bars beside the row that's playing.
///
/// Deliberately not a SwiftUI animation. Driving these from `TimelineView` —
/// as this did for a long time — makes SwiftUI re-evaluate and re-lay-out the
/// enclosing tree on every tick, and with the now-playing page presented as an
/// overlay that tree is the entire window. Profiling put the cost at roughly
/// 30% of a core, for four 14pt bars.
///
/// Scaling plain `CALayer`s instead is a compositing change: no `draw`, no
/// layout invalidation, nothing above it in the tree ever learns a frame
/// happened.
struct PlayingIndicator: View {
    var animating: Bool

    var body: some View {
        SpectrumBars(animating: animating)
            .frame(width: SpectrumBarsView.width, height: SpectrumBarsView.maxHeight)
    }
}

#if os(macOS)
private struct SpectrumBars: NSViewRepresentable {
    var animating: Bool
    func makeNSView(context: Context) -> SpectrumBarsView { SpectrumBarsView() }
    func updateNSView(_ view: SpectrumBarsView, context: Context) {
        view.animating = animating
    }
    static func dismantleNSView(_ view: SpectrumBarsView, coordinator: ()) {
        view.animating = false
    }
}
#else
private struct SpectrumBars: UIViewRepresentable {
    var animating: Bool
    func makeUIView(context: Context) -> SpectrumBarsView { SpectrumBarsView() }
    func updateUIView(_ view: SpectrumBarsView, context: Context) {
        view.animating = animating
    }
    static func dismantleUIView(_ view: SpectrumBarsView, coordinator: ()) {
        view.animating = false
    }
}
#endif

final class SpectrumBarsView: PlatformView {
    static let minHeight: CGFloat = 3
    static let maxHeight: CGFloat = 14
    static let barWidth: CGFloat = 2.5
    static let spacing: CGFloat = 2
    static let width =
        CGFloat(AudioSpectrum.bandCount) * barWidth
        + CGFloat(AudioSpectrum.bandCount - 1) * spacing

    private var bars: [CALayer] = []
    private var timer: Timer?
    private var startedAt = CACurrentMediaTime()
    #if os(iOS)
    private var lifecycleObservers: [NSObjectProtocol] = []
    #endif
    #if os(macOS)
    private var motionObservers: [NSObjectProtocol] = []
    #endif

    var animating = false {
        didSet { refreshEffectiveAnimating() }
    }

    /// Whether the bars are actually moving right now: the row
    /// wants animation and the system allows motion. The FFT
    /// gate counts this rather than the raw request, so Reduce
    /// Motion doesn't keep the analyzer running for static bars.
    private var effectiveAnimating = false

    private var motionAllowed: Bool {
        #if os(macOS)
        !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #else
        !UIAccessibility.isReduceMotionEnabled
        #endif
    }

    private func refreshEffectiveAnimating() {
        let target = animating && motionAllowed
        guard target != effectiveAnimating else { return }
        effectiveAnimating = target
        // The FFT only runs while at least one bars view is
        // animating (see AudioSpectrum.noteBarsAnimating).
        AudioSpectrum.shared.noteBarsAnimating(target ? 1 : -1)
        target ? start() : stop()
    }

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: Self.width, height: Self.maxHeight))
        #if os(macOS)
        wantsLayer = true
        #endif
        buildBars()
        #if os(iOS)
        // 后台停表：音频保活使主 RunLoop 在后台继续派发，
        // 30 Hz 定时器此前在后台对不可见的条做层变换。
        // animating 状态保留，回前台按原状态恢复。
        let center = NotificationCenter.default
        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        })
        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.effectiveAnimating else { return }
                self.start()
            }
        })
        // Reduce Motion toggled while the row is on screen:
        // settle into (or out of) the static pose immediately.
        lifecycleObservers.append(center.addObserver(
            forName: UIAccessibility.reduceMotionStatusDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshEffectiveAnimating() }
        })
        #endif
        #if os(macOS)
        motionObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshEffectiveAnimating() }
        })
        #endif
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        if effectiveAnimating {
            // dismantle normally flips `animating` first; this is
            // the safety net for a view dropped without dismantle.
            if Thread.isMainThread {
                MainActor.assumeIsolated { AudioSpectrum.shared.noteBarsAnimating(-1) }
            } else {
                Task { @MainActor in AudioSpectrum.shared.noteBarsAnimating(-1) }
            }
        }
        timer?.invalidate()
        #if os(iOS)
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        #endif
        #if os(macOS)
        for observer in motionObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        #endif
    }

    /// `NSView.layer` is optional; `UIView.layer` is not.
    private var hostLayer: CALayer? { layer }

    private func buildBars() {
        guard let host = hostLayer else { return }
        let color = PlatformColor(Theme.accent).cgColor
        for _ in 0..<AudioSpectrum.bandCount {
            let bar = CALayer()
            bar.backgroundColor = color
            bar.cornerRadius = 1
            // Centered anchor so a scale grows the bar symmetrically.
            bar.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            bar.bounds = CGRect(x: 0, y: 0, width: Self.barWidth, height: Self.maxHeight)
            host.addSublayer(bar)
            bars.append(bar)
        }
        applyStaticPose()
    }

    #if os(macOS)
    override func layout() {
        super.layout()
        positionBars()
    }
    #else
    override func layoutSubviews() {
        super.layoutSubviews()
        positionBars()
    }
    #endif

    private func positionBars() {
        for (i, bar) in bars.enumerated() {
            bar.position = CGPoint(
                x: CGFloat(i) * (Self.barWidth + Self.spacing) + Self.barWidth / 2,
                y: bounds.midY)
        }
    }

    private func start() {
        guard timer == nil else { return }
        startedAt = CACurrentMediaTime()
        // Common mode so the bars keep moving while a list is being scrolled.
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // 允许系统合并唤醒：条动画对 10 ms 级抖动不敏感。
        timer.tolerance = 0.01
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        applyStaticPose()
    }

    @MainActor
    private func tick() {
        let spectrum = AudioSpectrum.shared
        let live: Bool
        switch spectrum.tapState {
        case .tapped, .preparing:
            // Samples may still be a few hundred milliseconds out while the
            // source buffers. Hold the static pose through that rather than
            // animating, which reads as a glitch right as a song starts.
            // `.preparing` with live samples means the feed is already
            // delivering for the new track (the per-track store swap raced
            // the tap-state flip), so animate on the real levels.
            live = spectrum.isLive
            guard live else {
                applyStaticPose()
                return
            }
        case .untappable:
            live = false
        case .idle:
            applyStaticPose()
            return
        }

        let elapsed = CACurrentMediaTime() - startedAt
        let span = Self.maxHeight - Self.minHeight

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in bars.enumerated() {
            // Real band levels when the tap is feeding us; otherwise the old
            // decorative sine, so untappable sources still look alive.
            let level = live
                ? CGFloat(spectrum.level(at: i))
                : CGFloat(abs(sin(elapsed * 2.4 + Double(i) * 0.9)))
            let height = Self.minHeight + span * level
            bar.transform = CATransform3DMakeScale(1, height / Self.maxHeight, 1)
        }
        CATransaction.commit()
    }

    /// Bar heights (as 0...1 levels) for the paused / Reduce
    /// Motion pose: varied heights so the indicator still reads
    /// as a waveform instead of four dots, while staying
    /// clearly distinct from the animated state.
    private static let staticLevels: [CGFloat] = [0.35, 0.8, 0.55, 0.95]

    private func applyStaticPose() {
        let span = Self.maxHeight - Self.minHeight
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in bars.enumerated() {
            let level = Self.staticLevels[i % Self.staticLevels.count]
            let height = Self.minHeight + span * level
            bar.transform = CATransform3DMakeScale(1, height / Self.maxHeight, 1)
        }
        CATransaction.commit()
    }
}

// MARK: - Track list

#if os(iOS)
struct TrackBatchDownloadButton: View {
    let tracks: [Track]
    @State private var showBatchDownload = false

    var body: some View {
        if tracks.count > 1 {
            Button {
                showBatchDownload = true
            } label: {
                Label("批量下载", systemImage: "arrow.down.circle")
                    .font(AppFont.font(.footnote, weight: .medium))
                    .padding(.horizontal, Theme.Spacing.lg)
                    .padding(.vertical, Theme.Spacing.sm)
                    .overlay {
                        RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                            .strokeBorder(.primary.opacity(0.28), lineWidth: 1)
                    }
            }
            .buttonStyle(.plain)
            .fixedSize()
            .sheet(isPresented: $showBatchDownload) {
                DownloadOptionsSheet(tracks: tracks)
            }
        }
    }
}
#endif

/// Finds the `ordinal`-th (1-based) occurrence of `key` in a
/// queue list, for occurrence-accurate starts from filtered
/// detail lists. Falls back to the first occurrence, then to
/// the head of the queue, matching the old startAt behaviour
/// for rows whose occurrence cannot be located.
func queueOccurrenceIndex(queue: [Track], key: String, ordinal: Int) -> Int? {
    guard !queue.isEmpty else { return nil }
    var seen = 0
    for (index, track) in queue.enumerated() where track.playbackKey == key {
        seen += 1
        if seen == ordinal { return index }
    }
    return queue.firstIndex { $0.playbackKey == key } ?? 0
}

/// 行出现序标识（#137 C4）：playbackKey + 本列表内
/// 出现序。同歌单同曲重复出现时旧身份（纯
/// playbackKey）碰撞，行状态/菜单/选择态串扰；
/// 出现序只在本列表内计数，跨源 playbackKey
/// 口径不变。
func occurrenceRowIDs(for tracks: [Track]) -> [String] {
    var counts: [String: Int] = [:]
    return tracks.map { track in
        let key = track.playbackKey
        let ordinal = (counts[key] ?? 0) + 1
        counts[key] = ordinal
        return "\(key)#\(ordinal)"
    }
}

/// 每行出现序（1 起，#137 C4）：与 occurrenceRowIDs
/// 同一遍计数，高亮与点播映射直接查表，不逐行
/// 回扫前缀（千首列表逐行 filter 是 O(n²)）。
func occurrenceOrdinals(for tracks: [Track]) -> [Int] {
    var counts: [String: Int] = [:]
    return tracks.map { track in
        let key = track.playbackKey
        let ordinal = (counts[key] ?? 0) + 1
        counts[key] = ordinal
        return ordinal
    }
}

/// 当前播放曲在给定队列中的出现序（1 起，#137 C4）：
/// 队列与播放队列同源（同长且首/中/末探针键一致）
/// 时按生效序当前位的原始下标数出现序，高亮落在
/// 真正正在播的那一处；跨列表播放时回退首个出现，
/// 只高亮一处，不再同曲多处同亮。无当前曲返回 nil。
@MainActor
func currentOccurrenceOrdinal(queue: [Track]) -> Int? {
    guard let currentKey = PlayerService.shared.currentTrack?.playbackKey else { return nil }
    let player = PlayerService.shared
    let playingQueue = player.queue
    guard playingQueue.count == queue.count, !queue.isEmpty,
          player.effectiveOrder.indices.contains(player.currentIndex) else {
        return 1
    }
    let probes = [0, queue.count / 2, queue.count - 1]
    guard probes.allSatisfy({ playingQueue[$0].playbackKey == queue[$0].playbackKey }) else {
        return 1
    }
    let originalIndex = player.effectiveOrder[player.currentIndex]
    guard queue.indices.contains(originalIndex),
          queue[originalIndex].playbackKey == currentKey else {
        return 1
    }
    return queue[0...originalIndex].filter { $0.playbackKey == currentKey }.count
}

struct TrackListView: View {
    let tracks: [Track]
    /// The full, unfiltered context list the playback queue is
    /// built from. Detail pages pass their complete track list
    /// here while `tracks` carries the in-page search filter
    /// result for display: filtering is a view concern and must
    /// never shrink the queue. Nil (the default) queues from
    /// `tracks` itself, as before.
    var queueTracks: [Track]? = nil
    var style: TrackRowStyle = .full
    var privileges: [Int: TrackPrivilege] = [:]
    var source: PlaySource = .none
    /// The place this list belongs to, for the Dock menu's recents.
    var context: PlayContext?
    var removableFromPlaylistID: Int?
    var onRemoved: ((Track) -> Void)?
    /// 已下载段传入：行菜单与左滑出现「删除下载」
    /// （#138 C18 接线：此前 TrackListView 未转发此
    /// 回调，下载段只能直构 TrackRow）。nil 时行为
    /// 不变。
    var onDeleteDownload: ((Track) -> Void)? = nil
    /// 左滑操作开关（#138 C18）：默认开；批量选择
    /// 模式由 selectedTrackKeys 非空自动关闭，其余
    /// 手势占用场景可传 false 关闭。
    var allowsSwipeActions: Bool = true
    /// 专辑分碟分组（#138 C5）：.albumTrack 样式下
    /// 多碟专辑按碟插「碟 N」标题行，单碟不显示。
    /// 碟号来源见 discNumbers 计算注释。
    var groupsByDisc: Bool = false
    /// Optional selection binding used by local-playlist batch actions.
    /// Existing callers stay in the normal, non-selectable mode.
    var selectedTrackKeys: Binding<Set<String>>? = nil
    /// Home and explore already show their own section title.
    var showsSummary: Bool = true
    /// Home and explore place the button on the section title row instead.
    var showsBatchDownload: Bool = true
    /// Progressive rendering for large detail lists: paint the first
    /// batch immediately, then grow in batches so opening a
    /// thousand-track playlist does not build every row up front.
    /// nil (the default) renders the whole list at once, as before.
    /// Playback, counts and batch download always use the full list.
    var progressiveBatchSize: Int? = nil
    /// 搜索单曲分区传入：行封面登记为专辑详情 zoom 源
    /// （同专辑只首行登记，避免同 ID 多源），菜单「去专辑」
    /// 随之走封面形变。默认关，其他列表行为不变。
    var registersAlbumZoomSources: Bool = false
    /// 搜索单曲分区传入：行菜单露出「去歌手/去专辑」
    /// 入口（见 TrackRow.showsDestinationEntries）。
    var showsDestinationEntries: Bool = false
    /// 推荐/发现两页传入的收藏快照（playbackKey 集合，#120
    /// 性能治理，审计 #3）：行构造时 O(1) 查找，替代每行
    /// 线性扫描收藏存储。nil（默认）保持原有逐行查询，
    /// 其他页面行为不变。
    var localFavoriteKeys: Set<String>? = nil
    var cloudFavoriteKeys: Set<String>? = nil

    #if os(iOS)
    @State private var showBatchDownload = false
    #endif
    @State private var visibleCount = 0

    /// 派生缓存（build130 长时退化治理）：行 playbackKey
    /// 数组、出现序标识、可播出现序与专辑 zoom 首行
    /// 集合原在 body 每次求值时全量重算（千首列表
    /// 每次发布都付 O(n) 字符串构造与扫描）；改为按
    /// 派生指纹缓存，指纹不变时 body 只做数组引用。
    /// 指纹逐曲混入 playbackKey 全部构成字段、专辑
    /// id 与可播输入（含 privilege 值），中段任意
    /// 位置替换或可播性翻转都会改变指纹；构成字段
    /// 直接入哈希，不构造 playbackKey 字符串，千首
    /// 列表单次指纹仍是无分配的字段扫描。
    @State private var cachedRowKeys: [String] = []
    /// 行出现序标识与可播出现序（#137 C4）：与
    /// cachedRowKeys 同签名缓存，行身份与当前曲
    /// 高亮都按出现序走。
    @State private var cachedRowIDs: [String] = []
    @State private var cachedPlayableOrdinals: [Int] = []
    @State private var cachedAlbumZoomOffsets: Set<Int> = []

    private struct RowRef: Identifiable {
        let offset: Int
        let id: String
    }

    /// 派生指纹（详情页滑动治理）：派生缓存的全部
    /// 决定项逐曲混入（播放键构成、专辑 id、可播
    /// 输入含 privilege 值与内嵌 privilege、队列
    /// 上下文逐曲播放键构成与可播输入、可播全局
    /// 量），任一决定项变化必改指纹（64 位哈希
    /// 概率相等，碰撞概率约 2^-64/次比较）；逐曲
    /// 只做字段哈希与一次 privilege 字典查找，不
    /// 构造 playbackKey 字符串、不逐曲扫描 LX 选
    /// 中源。body 以指纹命中走缓存数组，未命中
    /// 当场算一份保正确，.task 以同指纹为 id
    /// 刷新缓存。
    @State private var cachedFingerprint = Int.min
    /// 枚举行引用与可播队列同缓存：body 不再每次
    /// 分配 enumerated 数组、过滤全量队列。
    @State private var cachedRowRefs: [RowRef] = []
    @State private var cachedPlayableQueue: [Track] = []

    private func derivedFingerprint(for visibleTracks: [Track], flags: PlayabilityFlags) -> Int {
        var hasher = Hasher()
        hasher.combine(visibleTracks.count)
        hasher.combine(registersAlbumZoomSources)
        hasher.combine(flags.lxSelected)
        hasher.combine(flags.modeUsesCustom)
        hasher.combine(flags.isLoggedIn)
        hasher.combine(flags.vipType)
        for track in visibleTracks {
            // playbackKey 构成：来源（source 优先于
            // sourceMetadata["source"]）、平台曲目 id
            // （songmid/songId/hash/copyrightId 优先于
            // 数字 id）、歌名、歌手名序。逐项原样混入。
            hasher.combine(track.source)
            hasher.combine(track.sourceMetadata["source"])
            hasher.combine(track.id)
            hasher.combine(track.sourceMetadata["songmid"])
            hasher.combine(track.sourceMetadata["songId"])
            hasher.combine(track.sourceMetadata["hash"])
            hasher.combine(track.sourceMetadata["copyrightId"])
            hasher.combine(track.name)
            hasher.combine(track.artists.count)
            for artist in track.artists {
                hasher.combine(artist.name)
            }
            // zoom 首行集合的决定项：专辑 id 序。
            hasher.combine(track.album.id)
            // 可播出现序的决定项：曲目自带 fee/
            // noCopyright/内嵌 privilege 与 privilege
            // 表值（TrackPrivilege 为 Hashable，整值
            // 混入，值变化必改指纹）。
            hasher.combine(track.fee)
            hasher.combine(track.noCopyright)
            hasher.combine(track.embeddedPrivilege)
            hasher.combine(privileges[track.id])
        }
        // 队列上下文（可播队列缓存的决定项）：页内
        // 搜索过滤时展示列表不变而完整队列仍在
        // 补齐；逐曲混入与可见循环相同的播放键
        // 构成与可播输入（出现序按 key 计数，key
        // 变化必改指纹），队列中段变化必改指纹。
        let queueContext = queueTracks ?? tracks
        hasher.combine(queueContext.count)
        for track in queueContext {
            hasher.combine(track.source)
            hasher.combine(track.sourceMetadata["source"])
            hasher.combine(track.id)
            hasher.combine(track.sourceMetadata["songmid"])
            hasher.combine(track.sourceMetadata["songId"])
            hasher.combine(track.sourceMetadata["hash"])
            hasher.combine(track.sourceMetadata["copyrightId"])
            hasher.combine(track.name)
            hasher.combine(track.artists.count)
            for artist in track.artists {
                hasher.combine(artist.name)
            }
            hasher.combine(track.album.id)
            hasher.combine(track.fee)
            hasher.combine(track.noCopyright)
            hasher.combine(track.embeddedPrivilege)
            hasher.combine(privileges[track.id])
        }
        return hasher.finalize()
    }

    /// 可播出现序（#137 C4）：每行是同 key 可播出现
    /// 中的第几处（不可播行为 0），与播放队列的
    /// 出现序同口径，供当前曲高亮定位。
    private func playableOrdinals(for visibleTracks: [Track], flags: PlayabilityFlags) -> [Int] {
        var counts: [String: Int] = [:]
        return visibleTracks.map { track in
            guard playability(of: track, flags: flags) == .playable else { return 0 }
            let key = track.playbackKey
            let ordinal = (counts[key] ?? 0) + 1
            counts[key] = ordinal
            return ordinal
        }
    }

    private func refreshDerivedCache() {
        let visibleTracks = displayedTracks
        let flags = playabilityFlags
        cachedRowKeys = visibleTracks.map(\.playbackKey)
        cachedRowIDs = occurrenceRowIDs(for: visibleTracks)
        cachedPlayableOrdinals = playableOrdinals(for: visibleTracks, flags: flags)
        cachedAlbumZoomOffsets = registersAlbumZoomSources
            ? Self.firstAlbumRowOffsets(visibleTracks) : []
        cachedRowRefs = cachedRowIDs.enumerated().map { RowRef(offset: $0.offset, id: $0.element) }
        cachedPlayableQueue = (queueTracks ?? tracks).filter {
            playability(of: $0, flags: flags) == .playable
        }
        cachedFingerprint = derivedFingerprint(for: visibleTracks, flags: flags)
    }

    private var displayedTracks: [Track] {
        guard let progressiveBatchSize, progressiveBatchSize > 0,
              selectedTrackKeys == nil else { return tracks }
        return Array(tracks.prefix(max(visibleCount, progressiveBatchSize)))
    }

    /// Restarts batch growth when the underlying list changes (new
    /// playlist, filter edit, progressively fetched tracks arriving).
    private var progressiveGrowthKey: String {
        "\(tracks.count)|\(tracks.first?.playbackKey ?? "")|\(progressiveBatchSize ?? 0)"
    }

    /// 专辑 zoom 源 ID：与菜单「去专辑」的目标同口径
    /// （仅网易云曲目有专辑详情入口，与菜单门控一致）。
    private static func albumZoomID(for track: Track) -> String? {
        guard track.source == nil || track.source == "wy",
              track.album.id > 0 else { return nil }
        return Destination.album(track.album.id).zoomSourceID
    }

    /// 同一专辑只给首行登记源，避免同 ID 多源让系统
    /// 选错形变起点。
    private static func firstAlbumRowOffsets(_ tracks: [Track]) -> Set<Int> {
        var seen: Set<String> = []
        var offsets: Set<Int> = []
        for (offset, track) in tracks.enumerated() {
            guard let id = albumZoomID(for: track), !seen.contains(id) else { continue }
            seen.insert(id)
            offsets.insert(offset)
        }
        return offsets
    }

    /// 播放状态直读 @Observable（#139 批 4）：progress
    /// 与歌词发布不再触发列表重算；播放动作走 shared。
    private var player: PlayerService { PlayerService.shared }
    @Environment(AccountStore.self) private var account
    private var favorites = FavoritesStore.shared
    private var cloudFavorites = CloudFavoriteStore.shared
    private var pendingSync = PendingFavoriteSyncStore.shared

    init(
        tracks: [Track],
        queueTracks: [Track]? = nil,
        style: TrackRowStyle = .full,
        privileges: [Int: TrackPrivilege] = [:],
        source: PlaySource = .none,
        context: PlayContext? = nil,
        removableFromPlaylistID: Int? = nil,
        onRemoved: ((Track) -> Void)? = nil,
        onDeleteDownload: ((Track) -> Void)? = nil,
        allowsSwipeActions: Bool = true,
        groupsByDisc: Bool = false,
        selectedTrackKeys: Binding<Set<String>>? = nil,
        showsSummary: Bool = true,
        showsBatchDownload: Bool = true,
        progressiveBatchSize: Int? = nil,
        registersAlbumZoomSources: Bool = false,
        showsDestinationEntries: Bool = false,
        localFavoriteKeys: Set<String>? = nil,
        cloudFavoriteKeys: Set<String>? = nil
    ) {
        self.tracks = tracks
        self.queueTracks = queueTracks
        self.style = style
        self.privileges = privileges
        self.source = source
        self.context = context
        self.removableFromPlaylistID = removableFromPlaylistID
        self.onRemoved = onRemoved
        self.onDeleteDownload = onDeleteDownload
        self.allowsSwipeActions = allowsSwipeActions
        self.groupsByDisc = groupsByDisc
        self.selectedTrackKeys = selectedTrackKeys
        self.showsSummary = showsSummary
        self.showsBatchDownload = showsBatchDownload
        self.progressiveBatchSize = progressiveBatchSize
        self.registersAlbumZoomSources = registersAlbumZoomSources
        self.showsDestinationEntries = showsDestinationEntries
        self.localFavoriteKeys = localFavoriteKeys
        self.cloudFavoriteKeys = cloudFavoriteKeys
    }

    var body: some View {
        // 展示列表、可播全局量与派生指纹在 body 顶层
        // 算一次，行区与 .task(id:) 共用，不再各算
        // 一遍（详情页滑动治理）。
        let visibleTracks = displayedTracks
        let flags = playabilityFlags
        let fingerprint = derivedFingerprint(for: visibleTracks, flags: flags)
        // 根容器改 LazyVStack 直挂（审计 #6）：汇总行与歌曲
        // 行同栈懒加载，不再 VStack 包 LazyVStack 打折。
        LazyVStack(spacing: Theme.Spacing.micro) {
            #if os(iOS)
            if tracks.count > 1, showsSummary || showsBatchDownload {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.md) {
                    if showsSummary {
                        Text("\(tracks.count) 首歌曲")
                            .font(AppFont.font(.footnote))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: Theme.Spacing.none)
                    if showsBatchDownload {
                        Button {
                            showBatchDownload = true
                        } label: {
                            Label("批量下载", systemImage: "arrow.down.circle")
                                .font(AppFont.font(.footnote, weight: .medium))
                                .padding(.horizontal, Theme.Spacing.lg)
                                .padding(.vertical, Theme.Spacing.sm)
                                .overlay {
                                    RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                                        .strokeBorder(.primary.opacity(0.28), lineWidth: 1)
                                }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, Theme.Spacing.lg)
                .padding(.bottom, Theme.Spacing.xs)
            }
            #endif

            // Resolve playback snapshots once per list render; rows are
            // Equatable value views and skip re-rendering when their
            // snapshot is unchanged. Snapshot reads only — progress
            // and lyric publishes never re-run this body.
            let currentKey = player.currentTrack?.playbackKey
            let playingCurrent = player.isPlaying && !player.showNowPlaying
            let currentServedQuality = player.servedQuality
            // 派生缓存（build130 + 详情页滑动治理）：
            // 指纹命中走缓存数组（枚举行引用与可播
            // 队列同缓存，body 不再分配 enumerated
            // 数组、不再过滤全量队列）；未命中（首帧/
            // 列表刚变）当场算一份保正确，.task(id:
            // 指纹) 随后刷新缓存。
            let cacheHit = fingerprint == cachedFingerprint
                && cachedRowKeys.count == visibleTracks.count
                && cachedRowIDs.count == visibleTracks.count
                && cachedPlayableOrdinals.count == visibleTracks.count
                && cachedRowRefs.count == visibleTracks.count
            let rowKeys = cacheHit ? cachedRowKeys : visibleTracks.map(\.playbackKey)
            let rowIDs = cacheHit ? cachedRowIDs : occurrenceRowIDs(for: visibleTracks)
            let rowPlayableOrdinals = cacheHit ? cachedPlayableOrdinals
                : playableOrdinals(for: visibleTracks, flags: flags)
            let albumZoomOffsets = cacheHit ? cachedAlbumZoomOffsets
                : (registersAlbumZoomSources ? Self.firstAlbumRowOffsets(visibleTracks) : [])
            let rowRefs = cacheHit ? cachedRowRefs
                : rowIDs.enumerated().map { RowRef(offset: $0.offset, id: $0.element) }
            // 当前曲出现序（#137 C4）：高亮只落在真正
            // 正在播的那一处出现，重复曲目不再多处同亮。
            let currentOrdinal = currentOccurrenceOrdinal(
                queue: cacheHit ? cachedPlayableQueue : playableQueueTracks)
            // 分碟（#138 C5）：碟号按完整上下文曲目表
            // 计算再映射到展示行（页内搜索过滤后碟号
            // 不漂移）；多碟才插标题行。
            let discNumbers = groupsByDisc && style == .albumTrack
                ? displayedDiscNumbers(visibleTracks: visibleTracks) : []
            let isMultiDisc = Set(discNumbers).count > 1
                || (discNumbers.max() ?? 1) > 1
            // 行身份用出现序标识（#137 C4）：旧写法以
            // 纯 playbackKey 为 id，同曲重复出现时身份
            // 碰撞、行状态串扰；下标集合 + 缓存标识
            // O(1) 取身份，不重算 playbackKey。
            ForEach(rowRefs) { pair in
                let index = pair.offset
                if isMultiDisc, index < discNumbers.count,
                   index == 0 || discNumbers[index] != discNumbers[index - 1] {
                    discHeader(discNumbers[index])
                }
                let track = visibleTracks[index]
                // playbackKey 每行只算一次（构造含字典查找与
                // 字符串分配），选择键、收藏判定与行 == 共用。
                let rowKey = rowKeys[index]
                HStack(spacing: Theme.Spacing.sm) {
                    if let selection = selectedTrackKeys {
                        Button {
                            var keys = selection.wrappedValue
                            if keys.contains(rowKey) {
                                keys.remove(rowKey)
                            } else {
                                keys.insert(rowKey)
                            }
                            selection.wrappedValue = keys
                        } label: {
                            Image(systemName: selection.wrappedValue.contains(rowKey)
                                  ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(selection.wrappedValue.contains(rowKey)
                                                 ? Theme.accent : .secondary)
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(selection.wrappedValue.contains(rowKey)
                                            ? "取消选择 \(track.name)" : "选择 \(track.name)")
                    }

                    TrackRow(
                        track: track,
                        playbackKey: rowKey,
                        index: style == .albumTrack ? (track.trackNo > 0 ? track.trackNo : index + 1) : index + 1,
                        style: style,
                        playability: playability(of: track, flags: flags),
                        removableFromPlaylistID: removableFromPlaylistID,
                        isCurrent: rowKey == currentKey
                            && rowPlayableOrdinals[index] == currentOrdinal,
                        isPlayingCurrent: rowKey == currentKey
                            && rowPlayableOrdinals[index] == currentOrdinal && playingCurrent,
                        servedQuality: rowKey == currentKey
                            && rowPlayableOrdinals[index] == currentOrdinal
                            ? currentServedQuality : nil,
                        isLocallyFavorite: localFavoriteKeys?.contains(rowKey) ?? favorites.contains(key: rowKey),
                        isCloudFavorite: cloudFavoriteKeys?.contains(rowKey) ?? cloudFavorites.displayContains(playbackKey: rowKey, track: track),
                        onRemoved: onRemoved.map { callback in { callback(track) } },
                        onDeleteDownload: onDeleteDownload.map { callback in { callback(track) } },
                        zoomSourceID: albumZoomOffsets.contains(index)
                            ? Self.albumZoomID(for: track) : nil,
                        showsDestinationEntries: showsDestinationEntries,
                        allowsSwipeActions: allowsSwipeActions && selectedTrackKeys == nil,
                        onToggleFavorite: { toggleTrackFavoriteWithToast(track) }
                    ) {
                        player.play(tracks: playableQueueTracks, source: source,
                                    startAtIndex: queueStartIndex(forDisplayIndex: index),
                                    context: context)
                    }
                    .equatable()
                }
                .onAppear {
                    // 滚动窗口预取（#137 + 详情页滑动
                    // 治理）：每 16 行触发一次、窗口 32
                    // 行，覆盖连续不重叠；逐行触发时
                    // 快速滚动每秒数百次 URL 变换与
                    // 缓存过滤挤占主线程。
                    if index % 16 == 0 {
                        prefetchCovers(from: index + 1, count: 32)
                    }
                }
                if style == .playlist || style == .search || style == .albumTrack,
                   index < visibleTracks.count - 1 {
                    // 分隔线左缩进对齐歌名起始：行内距 10 +
                    // 序号区 36 + 间距 12 = 58（专辑行无
                    // 封面）；歌单行再加封面 50 + 间距 12。
                    Divider()
                        .padding(.leading, style == .search ? 72 : (style == .albumTrack ? 58 : 120))
                        .padding(.trailing, Theme.Spacing.page)
                }
            }
            if let progressiveBatchSize, visibleTracks.count < tracks.count {
                // Fast scrollers reach the sentinel before the timed
                // batch growth below; expand immediately on sight.
                Color.clear
                    .frame(height: 1)
                    .onAppear {
                        visibleCount = min(tracks.count,
                                           max(visibleCount, progressiveBatchSize) + progressiveBatchSize)
                    }
            }
        }
        .task(id: fingerprint) {
            // 派生缓存刷新（build130）：指纹变化时
            // 重算行 key、zoom 首行集合与可播队列，
            // body 后续求值走缓存。
            refreshDerivedCache()
        }
        .task(id: progressiveGrowthKey) {
            // 封面预取窗口（审计 #5d）：首批与下一批行封面
            // 提前进缓存，快速滚动时不现场解码。行封面
            // 50pt，按 160 档预取与行内加载同键。
            prefetchCovers(from: 0, count: 60)
            guard let progressiveBatchSize, progressiveBatchSize > 0,
                  selectedTrackKeys == nil else { return }
            if visibleCount < progressiveBatchSize {
                visibleCount = progressiveBatchSize
            }
            // Grow batch by batch after the first frame so the full
            // list materialises without one long initial layout.
            while visibleCount < tracks.count {
                try? await Task.sleep(for: .milliseconds(60))
                if Task.isCancelled { return }
                visibleCount = min(tracks.count, visibleCount + progressiveBatchSize)
                prefetchCovers(from: visibleCount, count: progressiveBatchSize * 2)
            }
        }
        #if os(iOS)
        .sheet(isPresented: $showBatchDownload) {
            DownloadOptionsSheet(tracks: tracks)
        }
        #endif
    }

    /// 碟标题行（#138 C5）：左缩进对齐歌名起始
    /// （行内距 10 + 序号区 36 + 间距 12 = 58），
    /// 与专辑行分隔线同缩进。
    private func discHeader(_ disc: Int) -> some View {
        Text("碟 \(disc)")
            .font(AppFont.font(.subheadline, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 58)
            .padding(.top, Theme.Spacing.xl)
            .padding(.bottom, Theme.Spacing.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }

    /// 展示行碟号（#138 C5）：先在完整上下文曲目表
    /// （queueTracks ?? tracks）上逐曲定碟，再按
    /// 出现序映射到展示行，页内搜索过滤后碟号不
    /// 漂移。定碟口径：模型 disc 字段（网易云 cd，
    /// 如 "01"）可解析为正整数时以它为准；无碟号
    /// 时按曲序回绕推断（trackNo 不大于上一首即
    /// 新碟）；两者皆无（如 QQ LX 曲目模型未带
    /// trackNo/disc）归单碟、不显示碟标题。
    private func displayedDiscNumbers(visibleTracks: [Track]) -> [Int] {
        let contextTracks = queueTracks ?? tracks
        var discsByKey: [String: [Int]] = [:]
        var currentDisc = 1
        var previousTrackNo = 0
        for track in contextTracks {
            if let parsed = Self.parsedDiscNumber(track.disc) {
                currentDisc = parsed
            } else if track.trackNo > 0, previousTrackNo > 0,
                      track.trackNo <= previousTrackNo {
                currentDisc += 1
            }
            if track.trackNo > 0 {
                previousTrackNo = track.trackNo
            }
            discsByKey[track.playbackKey, default: []].append(currentDisc)
        }
        var ordinals: [String: Int] = [:]
        return visibleTracks.map { track in
            let key = track.playbackKey
            let ordinal = (ordinals[key] ?? 0) + 1
            ordinals[key] = ordinal
            guard let discs = discsByKey[key], !discs.isEmpty else { return 1 }
            return discs[min(ordinal - 1, discs.count - 1)]
        }
    }

    /// disc 字段解析：取首个正整数（"01"→1、"1/2"→1）；
    /// 无数字或非正返回 nil，走曲序回绕推断。
    private static func parsedDiscNumber(_ disc: String?) -> Int? {
        guard let disc else { return nil }
        let digits = disc.prefix { $0.isNumber }
        guard let value = Int(digits), value > 0 else { return nil }
        return value
    }

    private func prefetchCovers(from start: Int, count: Int) {
        guard start < tracks.count else { return }
        let end = min(tracks.count, start + count)
        let urls = tracks[start..<end].compactMap { $0.album.picUrl?.resizedImageURL(160) }
        // 档位与行请求一致（160）：非网易云 URL 无尺寸声明时
        // 预热不再落进 1024 档而行请求落空。
        ImageCache.prefetch(urls: urls, maxPixelSize: 160)
    }

    /// The queue a row tap builds: the full context list (or
    /// the display list when no separate context was passed),
    /// minus unplayable tracks — the same playability filter
    /// the queue always went through.
    private var playableQueueTracks: [Track] {
        let flags = playabilityFlags
        return (queueTracks ?? tracks).filter { playability(of: $0, flags: flags) == .playable }
    }

    /// Maps a tapped display row to its occurrence in the
    /// playable queue. Occurrences are counted by playbackKey
    /// in display order; a filter matches every occurrence of
    /// a key or none (its predicates read the same fields the
    /// key is built from), so the display ordinal equals the
    /// queue ordinal even under an active search filter.
    private func queueStartIndex(forDisplayIndex index: Int) -> Int? {
        let flags = playabilityFlags
        let queue = playableQueueTracks
        guard tracks.indices.contains(index), !queue.isEmpty else { return nil }
        let key = tracks[index].playbackKey
        var ordinal = 0
        for displayIndex in 0...index
        where tracks[displayIndex].playbackKey == key
            && playability(of: tracks[displayIndex], flags: flags) == .playable {
            ordinal += 1
        }
        return queueOccurrenceIndex(queue: queue, key: key, ordinal: ordinal)
    }

    /// 可播判定全局量（详情页滑动治理）：LX 选中源
    /// 是线性扫描、设置与账号态是存储读取，逐曲
    /// 判定前先算一次，签名/序数/队列过滤共用，
    /// 不再每曲重复扫描。
    private struct PlayabilityFlags {
        var lxSelected = false
        var modeUsesCustom = false
        var isLoggedIn = false
        var vipType = 0
    }

    private var playabilityFlags: PlayabilityFlags {
        var flags = PlayabilityFlags()
        #if os(iOS)
        flags.lxSelected = CodaChainCustomSourceStore.shared.hasEnabledSources
        #endif
        flags.modeUsesCustom = SettingsManager.shared.playbackSourceMode.usesCustom
        flags.isLoggedIn = account.isLoggedIn
        flags.vipType = account.vipType
        return flags
    }

    private func playability(of track: Track, flags: PlayabilityFlags) -> TrackPlayability {
        // NetEase catalogue metadata can mark a track as VIP-only even when
        // a custom source can resolve its public playback URL — but
        // only when the source mode actually asks the custom
        // sources (Coda's mode-aware playability).
        if flags.lxSelected, flags.modeUsesCustom { return .playable }
        return track.playability(
            privilege: privileges[track.id],
            isLoggedIn: flags.isLoggedIn,
            vipType: flags.vipType
        )
    }


}

// MARK: - Add to playlist

struct AddToPlaylistSheet: View {
    let tracks: [Track]

    init(track: Track) {
        tracks = [track]
    }

    init(tracks: [Track]) {
        self.tracks = tracks
    }

    @Environment(\.dismiss) private var dismiss
    @State private var localStore = LocalPlaylistStore.shared
    @State private var newName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.none) {
            Text("收藏到歌单")
                .font(AppFont.font(.headline))
                .padding(Theme.Spacing.page)
            Divider().opacity(0.4)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    Text("本地歌单")
                        .font(AppFont.font(.subheadline, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, Theme.Spacing.lg)
                        .padding(.top, Theme.Spacing.md)
                    if localStore.playlists.isEmpty {
                        Text("还没有本地歌单，可在下方新建")
                            .font(AppFont.font(.footnote))
                            .foregroundStyle(.tertiary)
                            .padding(Theme.Spacing.lg)
                    } else {
                        ForEach(localStore.playlists) { playlist in
                            Button {
                                add(to: playlist)
                            } label: {
                                playlistRow(
                                    name: playlist.name,
                                    count: playlist.tracks.count,
                                    coverURL: playlist.coverURL
                                )
                            }
                            .buttonStyle(.interactiveRow)
                        }
                    }

                }
                .padding(Theme.Spacing.md)
            }
            .frame(height: 300)
            Divider().opacity(0.4)
            HStack {
                TextField("新建本地歌单", text: $newName)
                    .textFieldStyle(.roundedBorder)
                Button("创建") {
                    createLocalAndAdd()
                }
                .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(Theme.Spacing.xl)
        }
        .frame(width: 340)
    }

    private func playlistRow(name: String, count: Int, coverURL: String?) -> some View {
        HStack(spacing: Theme.Spacing.lg) {
            CachedAsyncImage(url: coverURL?.resizedImageURL(80), animated: false, maxPixelSize: 96)
                .frame(width: 36, height: 36)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                .overlay {
                    if coverURL == nil {
                        Image(systemName: "music.note.list")
                            .font(.caption)
                            .foregroundStyle(Theme.accent)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                Text(name)
                    .font(AppFont.font(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("\(count) 首")
                    .font(AppFont.font(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.sm)
        .contentShape(Rectangle())
    }

    private func add(to playlist: LocalPlaylist) {
        let added = localStore.add(tracks, to: playlist.id)
        if added > 0 {
            Task {
                await AccountStore.shared.syncAddedTracksToOfficialPlaylist(
                    tracks,
                    localPlaylistID: playlist.id
                )
            }
            FeedbackCenter.shared.show("已添加 \(added) 首歌曲", kind: .success)
        }
        dismiss()
    }

    private func createLocalAndAdd() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let playlistID = localStore.create(name: name, tracks: tracks)
        if let playlistID {
            Task {
                await AccountStore.shared.syncAddedTracksToOfficialPlaylist(
                    tracks,
                    localPlaylistID: playlistID
                )
            }
        }
        FeedbackCenter.shared.show("已收藏到「\(name)」", kind: .success)
        dismiss()
    }

}
