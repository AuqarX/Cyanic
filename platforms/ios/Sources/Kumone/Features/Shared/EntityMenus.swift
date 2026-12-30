import SwiftUI

// MARK: - 全软件统一长按菜单（#120 长按菜单统一轮）
//
// 歌单/专辑/单曲/歌手在全软件出现处共用同一套系统
// contextMenu 构建：带预览头（封面+标题+副标题，点
// 预览进详情），专辑/歌单按参考图一、单曲按参考图二、
// 歌手保持现行镜像详情 ••• 的内容。菜单构建集中在本
// 文件，各页只传实体模型与页面专属附加项，不再各写一份。
//
// 性能口径（审计 #3）：菜单内容在呈现时才构建，收藏/
// 关注状态走 O(1) 集合快照（FavoritesStore 集合、
// PendingFavoriteSyncStore 意图字典、官方镜像集合），
// 行 body 内不做重活；状态一律以 provider 闭包在菜单
// 呈现时现读，Equatable 行跳过重渲染也不会让菜单状态
// 过期。

// MARK: 预览头

/// contextMenu 预览头：封面 + 标题 + 副标题。
/// 有详情目标时整头可点进详情；无目标（如云端账号歌单
/// 走视图型导航）时只展示信息。预览头不带 › 箭头
/// （#138 C14）：contextMenu 预览内的链接不可交互、
/// 点按预览等同点按源视图，箭头暗示的「前往」落空，
/// 去掉暗示、点按语义不变。
struct EntityPreviewHeader: View {
    let coverURL: URL?
    let title: String
    var subtitle: String? = nil
    var detail: String? = nil
    var destination: Destination? = nil
    var isCircular: Bool = false
    /// 无导航栈承接面（播放器队列等浮层）传回调走宿主
    /// 呈现；nil 时用 NavigationLink 交当前栈承接。
    var onNavigate: ((Destination) -> Void)? = nil

    var body: some View {
        if let destination, let onNavigate {
            Button {
                onNavigate(destination)
            } label: {
                content
            }
            .buttonStyle(.plain)
        } else if let destination {
            NavigationLink(value: destination) { content }
                .buttonStyle(.plain)
        } else {
            content
        }
    }

    private var content: some View {
        HStack(spacing: Theme.Spacing.xl) {
            CachedAsyncImage(url: coverURL, maxPixelSize: 256) {
                RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                    .fill(.quaternary.opacity(0.35))
            }
            .frame(width: 56, height: 56)
            .clipShape(isCircular
                       ? AnyShape(Circle())
                       : AnyShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)))
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                Text(title)
                    .font(AppFont.font(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(AppFont.font(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(AppFont.font(size: 12))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: Theme.Spacing.none)
        }
        .padding(Theme.Spacing.xl)
        .frame(width: 300)
        .contentShape(Rectangle())
    }
}

// MARK: 单曲目标解析

/// 从一首曲目解析「前往专辑 / 前往艺人」的导航目标与
/// 所属平台。LX 曲目的专辑 id 存在 sourceMetadata 的
/// albumMid/albumId（QQ 双写同值，见各曲目构造处），
/// 取不到时退回 album.id 数字形态；专辑名为空时不给
/// 目标（不编造）。
enum TrackMenuDestinations {
    /// 平台判定走 OfficialCollectionsService（@MainActor
    /// 枚举）的 trackPlatform，故本解析链整体标 @MainActor；
    /// 调用点均在菜单构建/呈现的 MainActor 上下文，判定
    /// 结果与时机不变。
    @MainActor
    static func platform(for track: Track) -> LXCatalogPlatform? {
        if let platform = OfficialCollectionsService.trackPlatform(track) {
            return platform
        }
        // Search-only sources (build131) resolve here for
        // menu destinations; official-account semantics in
        // trackPlatform stay wy/tx-only.
        switch (track.source ?? track.sourceMetadata["source"] ?? "").lowercased() {
        case "kg": return .kg
        case "kw": return .kw
        // Legacy am/dz/ytm tracks (build132) resolve to
        // no catalogue platform: their menu destinations
        // (album/artist/radio) have no source left, while
        // playback still works through the LX chain.
        default: break
        }
        // 网易云曲目 source 为 nil 且带数字 id；本地文件
        // 带 local 来源标记，不在此列。
        if track.source == nil, track.id > 0 {
            return .wy
        }
        return nil
    }

    @MainActor
    static func albumDestination(for track: Track) -> Destination? {
        guard let platform = platform(for: track) else { return nil }
        switch platform {
        case .wy:
            return track.album.id > 0 ? .album(track.album.id) : nil
        case .tx:
            let name = track.album.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let albumID = [track.sourceMetadata["albumMid"],
                           track.sourceMetadata["albumId"]]
                .compactMap { $0 }
                .first { !$0.isEmpty && $0 != "0" }
                ?? (track.album.id > 0 ? String(track.album.id) : nil)
            return .lxAlbum(source: platform, id: albumID, name: name,
                            artistName: track.artists.first?.name ?? "",
                            coverURL: track.album.picUrl)
        case .qs, .kg, .kw:
            let name = track.album.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let albumID = [track.sourceMetadata["albumId"]]
                .compactMap { $0 }
                .first { !$0.isEmpty && $0 != "0" }
            return .lxAlbum(source: platform, id: albumID, name: name,
                            artistName: track.artists.first?.name ?? "",
                            coverURL: track.album.picUrl)
        case .aggregate:
            return nil
        }
    }

    @MainActor
    static func artistDestination(for track: Track) -> Destination? {
        guard let platform = platform(for: track),
              let artist = track.artists.first,
              !artist.name.isEmpty else { return nil }
        switch platform {
        case .wy:
            return artist.id > 0 ? .artist(artist.id, seedName: artist.name, seedAvatarURL: artist.picUrl?.resizedImageURL(512)) : nil
        case .tx, .qs, .kg, .kw:
            return .lxArtist(source: platform, name: artist.name,
                             avatarURL: artist.picUrl,
                             artistID: artist.providerID
                                 ?? (artist.id > 0 ? String(artist.id) : nil))
        case .aggregate:
            return nil
        }
    }

    /// 预览头点按目标：专辑优先，其次艺人。
    @MainActor
    static func previewDestination(for track: Track) -> Destination? {
        albumDestination(for: track) ?? artistDestination(for: track)
    }
}

// MARK: 制作电台

/// 「制作电台」：以该曲为种子生成相似电台队列。网易云
/// 走官方相似歌曲接口（种子 id 缺失时先按歌名/歌手/
/// 时长匹配官方曲目）；QQ 走官方推荐流并同歌手优先
/// （与自动续播同款种子逻辑）。本地/未知来源无相似
/// 来源，canMakeRadio 为假、菜单项置灰。
enum TrackRadio {
    @MainActor
    static func canMakeRadio(for track: Track) -> Bool {
        TrackMenuDestinations.platform(for: track) != nil
    }

    @MainActor
    static func makeRadio(seed: Track) async -> [Track] {
        guard let platform = TrackMenuDestinations.platform(for: seed) else { return [] }
        var fetched: [Track] = []
        switch platform {
        case .wy:
            // 阶段4 插件单路：种子 id 缺失时经目录匹配
            // 入口找网易云记录，相似歌曲走 LX 入口。
            var seedTrack = seed
            if seedTrack.id <= 0 {
                guard let matched = await LXCatalogService.matchingTrack(seed, on: "wy") else {
                    return []
                }
                seedTrack = matched
            }
            fetched = (try? await LXCatalogService.similarSongs(
                track: seedTrack, limit: 30)) ?? []
        case .tx, .qs:
            let batch = (try? await LXCatalogService.recommendedTracks(
                platform: platform, limit: 30)) ?? []
            let seedArtists = Set(seed.artists.map(\.name))
            fetched = batch.sorted { lhs, rhs in
                let lhsSame = lhs.artists.contains { seedArtists.contains($0.name) }
                let rhsSame = rhs.artists.contains { seedArtists.contains($0.name) }
                return lhsSame && !rhsSame
            }
        case .kg, .kw:
            // No similarity endpoint on the search-only
            // sources: the radio is the seed artist's own
            // catalogue from official search, same-artist
            // rows first (real directory data, not invented
            // similarity).
            let artistName = seed.artists.first?.name ?? ""
            guard !artistName.isEmpty else { return [] }
            fetched = (try? await LXCatalogService.search(
                artistName, platform: platform, page: 1, limit: 30)) ?? []
        case .aggregate:
            return []
        }
        var seen: Set<String> = [seed.playbackKey]
        var queue = [seed]
        for track in fetched.map({ $0.normalizedForLXPlayback() })
        where seen.insert(track.playbackKey).inserted {
            queue.append(track)
        }
        return queue.count > 1 ? queue : []
    }

    @MainActor
    static func startRadio(seed: Track) {
        Task { @MainActor in
            let queue = await makeRadio(seed: seed)
            guard !queue.isEmpty else {
                FeedbackCenter.shared.show(String(localized: "暂时无法生成电台"), kind: .failure)
                return
            }
            PlayerService.shared.play(tracks: queue, source: .none)
            FeedbackCenter.shared.show(String(localized: "已开启电台"), kind: .success)
        }
    }
}

// MARK: 检视制作人员名单

/// 「检视制作人员名单」：只列曲目真实元数据（歌名/
/// 艺人/专辑/时长/曲序/来源等）。各平台接口均未提供
/// 制作人员名单数据，页面明示未提供，绝不编造名单。
struct TrackCreditsSheet: View {
    let track: Track

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    creditRow("歌名", track.name)
                    creditRow("艺人", track.artistNames)
                    if !track.album.name.isEmpty {
                        creditRow("专辑", track.album.name)
                    }
                    creditRow("时长", Self.durationText(track.duration))
                    if track.trackNo > 0 {
                        creditRow("曲目编号", String(track.trackNo))
                    }
                    if let disc = track.disc, !disc.isEmpty {
                        creditRow("碟片", disc)
                    }
                    if let subtitle = track.subtitle, !subtitle.isEmpty {
                        creditRow("别名", subtitle)
                    }
                    creditRow("来源", sourceText)
                }
                Section {
                    Text("该平台未提供这首歌的制作人员名单，这里只列歌曲的基本信息。")
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("歌曲信息")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
                #else
                ToolbarItem(placement: .primaryAction) {
                    Button("完成") { dismiss() }
                }
                #endif
            }
        }
    }

    @MainActor
    private var sourceText: String {
        if let platform = TrackMenuDestinations.platform(for: track) {
            return platform.displayName
        }
        return track.isCloud ? String(localized: "音乐云盘") : String(localized: "本地")
    }

    private func creditRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer(minLength: Theme.Spacing.xl)
            Text(value)
                .multilineTextAlignment(.trailing)
        }
        .font(AppFont.font(.subheadline))
    }

    private static func durationText(_ duration: TimeInterval) -> String {
        let total = max(0, Int(duration.rounded()))
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }
}

// MARK: 单曲菜单

/// 单曲菜单「下一首播放」的动作形态（#135）：
/// - insert：普通单曲行——新插入一份到当前曲之后
///   一位（重复曲目不移动已有出现位置）；
/// - move：播放队列内的待播行——把该出现位置移到
///   下一首（对齐 Apple Music 的队列内移动口径）；
/// - hidden：队列当前行/已播行/已经是下一首的行
///   不显示该项（移动无意义）。
enum TrackPlayNextAction: Equatable {
    case insert
    case move(position: Int)
    case hidden
}

/// 单曲统一菜单（参考图二，用户 10:33 修正顶部只剩
/// 加入喜好项目/分享两键）：下一首播放（#135，
/// Play Next，紧贴当前曲之后）+ 加入播放列表
/// （往后排听）+ 制作电台 + 前往专辑
/// （副标题专辑名）/前往艺人/检视制作人员名单 + 页面
/// 专属附加项（下载/删除/复制等）+ 减少建议。••• 与
/// 长按共用本构建，内容恒一致。
struct TrackMenuContent<Extra: View>: View {
    let track: Track
    /// 收藏状态 provider：菜单呈现时现读（O(1) 快照）。
    var isFavorite: @MainActor () -> Bool
    var onToggleFavorite: @MainActor () -> Void
    /// 「下一首播放」动作形态：默认插入；队列行传
    /// move/hidden（见 TrackPlayNextAction）。
    var playNextAction: TrackPlayNextAction = .insert
    /// 「加入播放列表」：往后排听——把这首歌排进播放
    /// 队列尾部稍后听（用户 2026-12-16 10:33 修正语义，
    /// 不是选歌单加入）。
    var onAddToPlaylist: @MainActor () -> Void
    var onShowCredits: @MainActor () -> Void
    var onDownload: (@MainActor () -> Void)? = nil
    /// 无导航栈承接面（播放器队列等浮层）传回调走宿主
    /// 呈现；nil 时前往专辑/艺人用 NavigationLink。
    var onNavigate: ((Destination) -> Void)? = nil
    @ViewBuilder var extraItems: () -> Extra

    var body: some View {
        let favorite = isFavorite()
        ControlGroup {
            Button {
                onToggleFavorite()
            } label: {
                Label(favorite ? "已加入喜好项目" : "加入喜好项目",
                      systemImage: favorite ? "star.fill" : "star")
            }
            OfficialShareLink(content: OfficialShareLinkBuilder.trackContent(track)) {
                Label("分享", systemImage: "square.and.arrow.up")
            }
        }
        Divider()
        // 「下一首播放」在「加入播放列表」之前（#135，
        // 对齐 Apple Music 的 Play Next / Play Last
        // 相邻且 Play Next 在前）。图标用首行插入字形
        // text.line.first.and.arrowtriangle.forward，
        // 与播放页 ••• 既有同项一致。
        switch playNextAction {
        case .insert:
            Button {
                PlayerService.shared.playNext([track])
            } label: {
                Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
        case .move(let position):
            Button {
                PlayerService.shared.moveToPlayNext(atPosition: position)
            } label: {
                Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
        case .hidden:
            EmptyView()
        }
        Button {
            onAddToPlaylist()
        } label: {
            Label("加入播放列表", systemImage: "text.badge.plus")
        }
        Button {
            TrackRadio.startRadio(seed: track)
        } label: {
            Label("制作电台", systemImage: "dot.radiowaves.left.and.right")
        }
        .disabled(!TrackRadio.canMakeRadio(for: track))
        Divider()
        if let albumDestination = TrackMenuDestinations.albumDestination(for: track) {
            // 标题+副标题按 Apple 文档的兄弟写法：Label 与
            // 第二个 Text 并列，菜单才镜像为副标题。
            if let onNavigate {
                Button {
                    onNavigate(albumDestination)
                } label: {
                    Label("前往专辑", systemImage: "opticaldisc")
                    Text(track.album.name)
                }
            } else {
                NavigationLink(value: albumDestination) {
                    Label("前往专辑", systemImage: "opticaldisc")
                    Text(track.album.name)
                }
            }
        }
        if let artistDestination = TrackMenuDestinations.artistDestination(for: track) {
            if let onNavigate {
                Button {
                    onNavigate(artistDestination)
                } label: {
                    Label("前往艺人", systemImage: "music.mic")
                }
            } else {
                NavigationLink(value: artistDestination) {
                    Label("前往艺人", systemImage: "music.mic")
                }
            }
        }
        Button {
            onShowCredits()
        } label: {
            Label("检视制作人员名单", systemImage: "info.circle")
        }
        Divider()
        if let onDownload {
            Button {
                onDownload()
            } label: {
                Label("下载", systemImage: "arrow.down.circle")
            }
        }
        extraItems()
        Button {
            Platform.copyToPasteboard(string: "\(track.name) - \(track.artistNames)")
            FeedbackCenter.shared.show(String(localized: "歌曲信息已复制"), kind: .success)
        } label: {
            Label("复制歌曲信息", systemImage: "doc.on.doc")
        }
        Divider()
        Button(role: .destructive) {
            NotInterestedStore.shared.markTrack(track)
        } label: {
            Label("减少建议", systemImage: "hand.thumbsdown")
        }
    }
}

/// 单曲长按菜单修饰符：自带制作人员名单/下载 sheet
/// 的呈现状态，行与卡直接挂载即可。
struct TrackContextMenuModifier<Extra: View>: ViewModifier {
    let track: Track
    /// nil 时用默认动作：状态现读 TrackFavoriteAction 的
    /// O(1) 快照、收藏走本地优先 toggle。TrackRow 传
    /// 页面快照与回调。
    var isFavorite: (@MainActor () -> Bool)? = nil
    var onToggleFavorite: (@MainActor () -> Void)? = nil
    /// 「下一首播放」动作形态：队列行传 move/hidden，
    /// 其余行默认 insert（#135）。
    var playNextAction: TrackPlayNextAction = .insert
    /// 无导航栈承接面（播放器队列等浮层）传回调走宿主呈现。
    var onNavigate: ((Destination) -> Void)? = nil
    @ViewBuilder var extraItems: () -> Extra

    @State private var showCredits = false
    #if os(iOS)
    @State private var showDownloadOptions = false
    #endif

    func body(content: Content) -> some View {
        content
            .contextMenu {
                TrackMenuContent(
                    track: track,
                    isFavorite: isFavorite ?? { TrackFavoriteAction.isLiked(track) },
                    onToggleFavorite: onToggleFavorite ?? { toggleTrackFavoriteWithToast(track) },
                    playNextAction: playNextAction,
                    onAddToPlaylist: { PlayerService.shared.addToQueue([track]) },
                    onShowCredits: { showCredits = true },
                    onDownload: downloadAction,
                    onNavigate: onNavigate
                ) {
                    extraItems()
                }
            } preview: {
                EntityPreviewHeader(
                    coverURL: track.album.picUrl?.resizedImageURL(256),
                    title: track.name,
                    subtitle: track.artistNames,
                    detail: track.album.name.isEmpty ? nil : track.album.name,
                    destination: TrackMenuDestinations.previewDestination(for: track),
                    onNavigate: onNavigate)
            }
            .sheet(isPresented: $showCredits) {
                TrackCreditsSheet(track: track)
            }
            #if os(iOS)
            .sheet(isPresented: $showDownloadOptions) {
                DownloadOptionsSheet(tracks: [track])
            }
            #endif
    }

    private var downloadAction: (@MainActor () -> Void)? {
        #if os(iOS)
        return { showDownloadOptions = true }
        #else
        return nil
        #endif
    }
}

extension View {
    /// 单曲统一长按菜单。默认动作：下一首播放走
    /// PlayerService.playNext（当前曲之后一位插入，
    /// #135；队列行经 playNextAction 改走移动/隐藏），
    /// 加入播放列表走 PlayerService.addToQueue
    /// （队列尾部排听），收藏走本地优先的
    /// TrackFavoriteAction，状态现读
    /// TrackFavoriteAction 的 O(1) 快照。
    func trackContextMenu<Extra: View>(
        track: Track,
        isFavorite: (@MainActor () -> Bool)? = nil,
        onToggleFavorite: (@MainActor () -> Void)? = nil,
        playNextAction: TrackPlayNextAction = .insert,
        onNavigate: ((Destination) -> Void)? = nil,
        @ViewBuilder extraItems: @escaping () -> Extra
    ) -> some View {
        modifier(TrackContextMenuModifier(
            track: track,
            isFavorite: isFavorite,
            onToggleFavorite: onToggleFavorite,
            playNextAction: playNextAction,
            onNavigate: onNavigate,
            extraItems: extraItems))
    }

    func trackContextMenu(track: Track) -> some View {
        trackContextMenu(track: track) {
            EmptyView()
        }
    }
}

// MARK: - 紧凑单曲行行尾 ••• 菜单键

/// 行尾 ••• 菜单键（自带制作人员名单/下载 sheet 承载）：
/// 供不整行走 TrackRow 的紧凑单曲行使用（发现页榜单卡、
/// 推荐页横滑列等）。菜单内容与长按完全同源 TrackMenuContent。
struct TrackEllipsisMenuButton: View {
    let track: Track
    var accessibilityLabel: String = "更多操作"
    @State private var showCredits = false
    #if os(iOS)
    @State private var showDownloadOptions = false
    #endif

    var body: some View {
        Menu {
            TrackMenuContent(
                track: track,
                isFavorite: { TrackFavoriteAction.isLiked(track) },
                onToggleFavorite: { toggleTrackFavoriteWithToast(track) },
                onAddToPlaylist: { PlayerService.shared.addToQueue([track]) },
                onShowCredits: { showCredits = true },
                onDownload: downloadAction
            ) {
                EmptyView()
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 40, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .sheet(isPresented: $showCredits) {
            TrackCreditsSheet(track: track)
        }
        #if os(iOS)
        .sheet(isPresented: $showDownloadOptions) {
            DownloadOptionsSheet(tracks: [track])
        }
        #endif
    }

    private var downloadAction: (@MainActor () -> Void)? {
        #if os(iOS)
        return { showDownloadOptions = true }
        #else
        return nil
        #endif
    }
}

// MARK: 专辑/歌单菜单

/// 专辑/歌单统一菜单的实体模型。各页用工厂方法或
/// 手工组装传入：收藏状态以 provider 在呈现时现读，
/// 曲目以 fetchTracks 异步拉取（与详情页同源接口）。
struct CollectionMenuModel {
    var title: String
    var subtitle: String? = nil
    var detail: String? = nil
    var coverURL: URL? = nil
    var destination: Destination? = nil
    var shareContent: OfficialShareContent
    /// nil 表示该实体无收藏语义（本地歌单/自己的歌单），
    /// 顶部不显示星星键。闭包均在菜单呈现（MainActor）
    /// 时调用，标 @MainActor 与收藏服务隔离对齐。
    var isCollected: (@MainActor () -> Bool)? = nil
    var toggleCollect: (@MainActor () -> Void)? = nil
    var fetchTracks: @MainActor () async -> [Track]
    var playSource: PlaySource = .none
    var playContext: PlayContext? = nil
    var artistDestination: Destination? = nil
    /// nil 表示不显示「减少建议」（自己的歌单/本地歌单）。
    var notInterested: (@MainActor () -> Void)? = nil
    var emptyTracksMessage: String = String(localized: "暂时无法读取歌曲")
}

/// 专辑/歌单统一菜单（参考图一，用户 10:33 修正顶部
/// 只剩加入喜好项目/分享两键）：播放/
/// 随机播放 + 下一首播放（#135，整组插队）+
/// 加入播放列表 + 前往艺人 + 页面专属附加
/// 项 + 减少建议。播放/随机走详情页同款完整队列。
struct CollectionMenuContent<Extra: View>: View {
    let model: CollectionMenuModel
    @ViewBuilder var extraItems: () -> Extra

    var body: some View {
        ControlGroup {
            if let isCollected = model.isCollected, let toggleCollect = model.toggleCollect {
                let collected = isCollected()
                Button {
                    toggleCollect()
                } label: {
                    Label(collected ? "已加入喜好项目" : "加入喜好项目",
                          systemImage: collected ? "star.fill" : "star")
                }
            }
            OfficialShareLink(content: model.shareContent) {
                Label("分享", systemImage: "square.and.arrow.up")
            }
        }
        Divider()
        Button {
            play(shuffled: false)
        } label: {
            Label("播放", systemImage: "play.fill")
        }
        Button {
            play(shuffled: true)
        } label: {
            Label("随机播放", systemImage: "shuffle")
        }
        Divider()
        // 「下一首播放」在「加入播放列表」之前（#135，
        // 对齐 Apple Music 专辑/歌单菜单的 Play Next /
        // Play Last 相邻口径；官方支持整张专辑/歌单
        // Play Next，组内顺序保持）。
        Button {
            playNext()
        } label: {
            Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        Button {
            addToPlaylist()
        } label: {
            Label("加入播放列表", systemImage: "text.badge.plus")
        }
        if let artistDestination = model.artistDestination {
            Divider()
            NavigationLink(value: artistDestination) {
                Label("前往艺人", systemImage: "music.mic")
            }
        }
        extraItems()
        if let notInterested = model.notInterested {
            Divider()
            Button(role: .destructive) {
                notInterested()
            } label: {
                Label("减少建议", systemImage: "hand.thumbsdown")
            }
        }
    }

    private func play(shuffled: Bool) {
        Task { @MainActor in
            let tracks = await model.fetchTracks()
            guard !tracks.isEmpty else {
                FeedbackCenter.shared.show(model.emptyTracksMessage, kind: .failure)
                return
            }
            PlayerService.shared.play(
                tracks: tracks, source: model.playSource,
                startAtIndex: shuffled ? nil : 0,
                context: model.playContext, shuffleOrder: shuffled)
        }
    }

    /// 「下一首播放」：整组插队——全部曲目按原顺序
    /// 成块插到当前曲之后一位起播（#135，对齐
    /// Apple Music 整张专辑/歌单 Play Next）。队列
    /// 为空时 playNext 整批成队列并开始播放；操作后
    /// 反馈条提示下一首播放与集合名、首数。
    private func playNext() {
        Task { @MainActor in
            let tracks = await model.fetchTracks()
            guard !tracks.isEmpty else {
                FeedbackCenter.shared.show(model.emptyTracksMessage, kind: .failure)
                return
            }
            PlayerService.shared.playNext(
                tracks, source: model.playSource,
                context: model.playContext, collectionTitle: model.title)
        }
    }

    /// 「加入播放列表」：往后排听——全部曲目排进播放
    /// 队列尾部稍后听（用户 2026-12-16 10:33 修正语义）。
    /// 队列为空时 addToQueue 按现行播放逻辑整批成队列
    /// 并开始播放；操作后反馈条提示已加入播放列表。
    private func addToPlaylist() {
        Task { @MainActor in
            let tracks = await model.fetchTracks()
            guard !tracks.isEmpty else {
                FeedbackCenter.shared.show(model.emptyTracksMessage, kind: .failure)
                return
            }
            PlayerService.shared.addToQueue(
                tracks, source: model.playSource, context: model.playContext)
        }
    }
}

/// 专辑/歌单长按菜单修饰符。
struct CollectionContextMenuModifier<Extra: View>: ViewModifier {
    let model: CollectionMenuModel
    @ViewBuilder var extraItems: () -> Extra

    func body(content: Content) -> some View {
        content
            .contextMenu {
                CollectionMenuContent(model: model) {
                    extraItems()
                }
            } preview: {
                EntityPreviewHeader(
                    coverURL: model.coverURL,
                    title: model.title,
                    subtitle: model.subtitle,
                    detail: model.detail,
                    destination: model.destination)
            }
    }
}

extension View {
    func collectionContextMenu<Extra: View>(
        _ model: CollectionMenuModel,
        @ViewBuilder extraItems: @escaping () -> Extra
    ) -> some View {
        modifier(CollectionContextMenuModifier(model: model, extraItems: extraItems))
    }

    func collectionContextMenu(_ model: CollectionMenuModel) -> some View {
        collectionContextMenu(model) { EmptyView() }
    }
}

// MARK: 专辑/歌单菜单工厂

extension CollectionMenuModel {
    /// 网易云歌单（推荐/雷达/榜单共用）。自己的歌单不
    /// 显示星星与减少建议；收藏走本地优先实体收藏。
    /// 工厂标 @MainActor：菜单模型在各页 body（MainActor）
    /// 构建，「自己的歌单」判定需读 AccountStore.profile，
    /// 构建时机与判定结果不变。
    @MainActor
    static func netEasePlaylist(_ playlist: PlaylistSummary) -> CollectionMenuModel {
        netEasePlaylist(id: playlist.id, name: playlist.name,
                        coverURL: playlist.coverURL,
                        subtitle: playlist.copywriter ?? playlist.creator?.nickname,
                        detail: playlist.trackCount > 0 ? "\(playlist.trackCount) 首" : nil,
                        creatorUserID: playlist.creator?.userId,
                        creatorName: playlist.creator?.nickname,
                        officialSubscribed: playlist.subscribed)
    }

    @MainActor
    static func netEasePlaylist(id: Int, name: String, coverURL: String?,
                                subtitle: String?, detail: String?,
                                creatorUserID: Int?, creatorName: String?,
                                officialSubscribed: Bool?) -> CollectionMenuModel {
        // profile 先在 MainActor 上下文取值存 let，再进
        // && 的 autoclosure 比较（autoclosure 非隔离，不能
        // 在其中引用 MainActor 隔离属性）。
        let currentUserID = AccountStore.shared.profile?.userId
        let isOwn = creatorUserID != nil
            && creatorUserID == currentUserID
        let isCollected: (@MainActor () -> Bool)?
        let toggleCollect: (@MainActor () -> Void)?
        let notInterested: (@MainActor () -> Void)?
        if isOwn {
            isCollected = nil
            toggleCollect = nil
            notInterested = nil
        } else {
            isCollected = {
                OfficialCollectionsService.entityDisplayCollected(
                    kind: .playlist, platform: .wy, providerID: String(id),
                    officialState: officialSubscribed)
            }
            toggleCollect = {
                let target = !OfficialCollectionsService.entityDisplayCollected(
                    kind: .playlist, platform: .wy, providerID: String(id),
                    officialState: officialSubscribed)
                OfficialCollectionsService.setEntityCollected(
                    kind: .playlist, platform: .wy, providerID: String(id),
                    name: name, coverURL: coverURL, subtitle: subtitle,
                    collected: target)
            }
            notInterested = {
                NotInterestedStore.shared.markPlaylist(platform: .wy, id: String(id))
            }
        }
        return CollectionMenuModel(
            title: name,
            subtitle: subtitle,
            detail: detail,
            coverURL: coverURL?.resizedImageURL(256),
            destination: .playlist(id),
            shareContent: OfficialShareLinkBuilder.playlistContent(
                platform: .wy, id: String(id), title: name,
                coverURL: coverURL?.resizedImageURL(512), author: creatorName),
            isCollected: isCollected,
            toggleCollect: toggleCollect,
            fetchTracks: {
                (try? await PlayerService.shared.resolve(
                    .playlist(id: id, name: name)))?.tracks ?? []
            },
            playSource: .playlist(id),
            playContext: .playlist(id: id, name: name),
            notInterested: notInterested)
    }

    /// 网易云官方榜单（歌单实体）。
    @MainActor
    static func toplist(_ toplist: ToplistItem) -> CollectionMenuModel {
        netEasePlaylist(id: toplist.id, name: toplist.name,
                        coverURL: toplist.coverImgUrl,
                        subtitle: toplist.updateFrequency,
                        detail: nil, creatorUserID: nil, creatorName: nil,
                        officialSubscribed: nil)
    }

    /// LX 歌单（QQ/网易云 LX 形态）。曲目走
    /// LXCatalogService.playlistDetail（top: 前缀榜单由
    /// 其内部转榜单详情，与详情页同源）。
    static func lxPlaylist(_ playlist: LXPlaylistSummary) -> CollectionMenuModel {
        CollectionMenuModel(
            title: playlist.name,
            subtitle: playlist.author,
            detail: playlist.trackCount > 0 ? "\(playlist.trackCount) 首" : nil,
            coverURL: playlist.coverURL?.resizedImageURL(256),
            destination: .lxPlaylist(source: playlist.source, id: playlist.id),
            shareContent: OfficialShareLinkBuilder.playlistContent(
                platform: playlist.source, id: playlist.id, title: playlist.name,
                coverURL: playlist.coverURL?.resizedImageURL(512),
                author: playlist.author),
            isCollected: {
                OfficialCollectionsService.entityDisplayCollected(
                    kind: .playlist, platform: playlist.source,
                    providerID: playlist.id, officialState: nil)
            },
            toggleCollect: {
                let target = !OfficialCollectionsService.entityDisplayCollected(
                    kind: .playlist, platform: playlist.source,
                    providerID: playlist.id, officialState: nil)
                OfficialCollectionsService.setEntityCollected(
                    kind: .playlist, platform: playlist.source,
                    providerID: playlist.id, name: playlist.name,
                    coverURL: playlist.coverURL, subtitle: playlist.author,
                    collected: target)
            },
            fetchTracks: {
                (try? await LXCatalogService.playlistDetail(
                    source: playlist.source, id: playlist.id))?.tracks ?? []
            },
            notInterested: {
                NotInterestedStore.shared.markPlaylist(
                    platform: playlist.source, id: playlist.id)
            })
    }

    /// 网易云专辑。歌手数字 ID 未知时不给「前往艺人」
    /// （不编造）；歌手页内的专辑卡由页面传入目标。
    static func netEaseAlbum(_ album: AlbumSummary,
                             artistDestination: Destination? = nil) -> CollectionMenuModel {
        CollectionMenuModel(
            title: album.name,
            subtitle: album.artistName,
            detail: album.size > 0 ? "\(album.size) 首歌曲" : nil,
            coverURL: album.picUrl?.resizedImageURL(256),
            destination: .album(album.id),
            shareContent: OfficialShareLinkBuilder.albumContent(
                platform: .wy, id: String(album.id), title: album.name,
                coverURL: album.picUrl?.resizedImageURL(512),
                artistName: album.artistName),
            isCollected: {
                OfficialCollectionsService.entityDisplayCollected(
                    kind: .album, platform: .wy, providerID: String(album.id),
                    officialState: nil)
            },
            toggleCollect: {
                let target = !OfficialCollectionsService.entityDisplayCollected(
                    kind: .album, platform: .wy, providerID: String(album.id),
                    officialState: nil)
                OfficialCollectionsService.setEntityCollected(
                    kind: .album, platform: .wy, providerID: String(album.id),
                    name: album.name, coverURL: album.picUrl,
                    subtitle: album.artistName, collected: target)
            },
            fetchTracks: {
                (try? await PlayerService.shared.resolve(
                    .album(id: album.id, name: album.name)))?.tracks ?? []
            },
            playSource: .album(album.id),
            playContext: .album(id: album.id, name: album.name),
            artistDestination: artistDestination,
            notInterested: {
                NotInterestedStore.shared.markAlbum(
                    platform: .wy, id: String(album.id), artistName: album.artistName)
            })
    }

    /// LX 专辑（QQ）。曲目走
    /// LXCatalogService.albumTracks（与专辑详情页同源）。
    static func lxAlbum(source: LXCatalogPlatform, id: String?, name: String,
                        artistName: String, coverURL: String?,
                        artistDestination: Destination? = nil) -> CollectionMenuModel {
        let collectID = id.flatMap { $0.isEmpty ? nil : $0 }
        var isCollectedProvider: (@MainActor () -> Bool)? = nil
        var toggleCollectAction: (@MainActor () -> Void)? = nil
        if let collectID {
            isCollectedProvider = {
                OfficialCollectionsService.entityDisplayCollected(
                    kind: .album, platform: source, providerID: collectID,
                    officialState: nil)
            }
            toggleCollectAction = {
                let target = !OfficialCollectionsService.entityDisplayCollected(
                    kind: .album, platform: source, providerID: collectID,
                    officialState: nil)
                OfficialCollectionsService.setEntityCollected(
                    kind: .album, platform: source, providerID: collectID,
                    name: name, coverURL: coverURL, subtitle: artistName,
                    collected: target)
            }
        }
        return CollectionMenuModel(
            title: name,
            subtitle: artistName,
            coverURL: coverURL?.resizedImageURL(256),
            destination: .lxAlbum(source: source, id: id, name: name,
                                  artistName: artistName, coverURL: coverURL),
            shareContent: OfficialShareLinkBuilder.albumContent(
                platform: source, id: collectID ?? "", title: name,
                coverURL: coverURL?.resizedImageURL(512), artistName: artistName),
            isCollected: isCollectedProvider,
            toggleCollect: toggleCollectAction,
            fetchTracks: {
                (try? await LXCatalogService.albumTracks(
                    source: source, albumID: id, name: name,
                    artistName: artistName)) ?? []
            },
            artistDestination: artistDestination ?? (artistName.isEmpty ? nil
                : .lxArtist(source: source, name: artistName,
                            avatarURL: nil, artistID: nil)),
            notInterested: {
                NotInterestedStore.shared.markAlbum(
                    platform: source, id: collectID ?? "name:\(name)",
                    artistName: artistName)
            })
    }
}

// MARK: 歌手菜单

/// 歌手热门曲目拉取（歌手菜单「播放热门歌曲」共用）：
/// 网易云走官方歌手接口，QQ 走歌手名精确过滤搜索
/// （与歌手页/资料库同款口径）。
enum ArtistHotTracks {
    static func fetch(platform: LXCatalogPlatform, name: String,
                      artistID: String?) async -> [Track] {
        if platform == .wy, let id = artistID.flatMap(Int.init) {
            return (try? await LXCatalogService.artistDetail(artistID: id))?.hotSongs ?? []
        }
        let results = (try? await LXCatalogService.search(
            name, platform: platform, limit: 100)) ?? []
        let target = name.folding(
            options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .filter { !$0.isWhitespace }
        let exact = results.filter { track in
            track.artists.contains { artist in
                let value = artist.name.folding(
                    options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                    .filter { !$0.isWhitespace }
                return !value.isEmpty && !target.isEmpty
                    && (value == target || value.contains(target) || target.contains(value))
            }
        }
        return exact.isEmpty ? results : exact
    }
}

/// 歌手统一菜单模型。内容与现行镜像详情 ••• 一致
/// （艺人简介/关注/播放热门歌曲/随机播放/分享），只
/// 补齐此前缺失的出现处，不改既有菜单内容。
struct ArtistMenuModel {
    var name: String
    var avatarURL: URL? = nil
    var destination: Destination? = nil
    var platform: LXCatalogPlatform
    var artistID: String? = nil
    var isFollowed: @MainActor () -> Bool
    var toggleFollow: @MainActor () -> Void
    var fetchHotTracks: @MainActor () async -> [Track]
    var shareContent: OfficialShareContent
    var playSource: PlaySource = .none
    var playContext: PlayContext? = nil
}

struct ArtistMenuContent: View {
    let model: ArtistMenuModel
    var onShowInfo: () -> Void

    var body: some View {
        // 关注状态只读一次：文案与图标同帧一致。
        let followed = model.isFollowed()
        Button {
            onShowInfo()
        } label: {
            Label("艺人简介", systemImage: "info.circle")
        }
        Button {
            model.toggleFollow()
        } label: {
            Label(followed ? "取消关注" : "关注歌手",
                  systemImage: followed ? "star.fill" : "star")
        }
        Divider()
        Button {
            playHot(shuffled: false)
        } label: {
            Label("播放热门歌曲", systemImage: "play.fill")
        }
        Button {
            playHot(shuffled: true)
        } label: {
            Label("随机播放", systemImage: "shuffle")
        }
        Divider()
        OfficialShareLink(content: model.shareContent) {
            Label("分享", systemImage: "square.and.arrow.up")
        }
    }

    private func playHot(shuffled: Bool) {
        Task { @MainActor in
            let tracks = await model.fetchHotTracks()
            guard !tracks.isEmpty else {
                FeedbackCenter.shared.show(String(localized: "暂无热门歌曲"), kind: .failure)
                return
            }
            PlayerService.shared.play(
                tracks: tracks, source: model.playSource,
                startAtIndex: shuffled ? nil : 0,
                context: model.playContext, shuffleOrder: shuffled)
        }
    }
}

/// 歌手长按菜单修饰符：自带艺人简介 sheet。
struct ArtistContextMenuModifier: ViewModifier {
    let model: ArtistMenuModel

    @State private var showInfo = false

    func body(content: Content) -> some View {
        content
            .contextMenu {
                ArtistMenuContent(model: model, onShowInfo: { showInfo = true })
            } preview: {
                EntityPreviewHeader(
                    coverURL: model.avatarURL,
                    title: model.name,
                    subtitle: model.platform.displayName,
                    destination: model.destination,
                    isCircular: true)
            }
            .sheet(isPresented: $showInfo) {
                ArtistBriefSheet(model: model)
            }
    }
}

extension View {
    func artistContextMenu(_ model: ArtistMenuModel) -> some View {
        modifier(ArtistContextMenuModifier(model: model))
    }
}

/// 艺人简介页：官方简介接口读取，读不到时诚实空态，
/// 不编造内容（与搜索页同款口径）。
struct ArtistBriefSheet: View {
    let model: ArtistMenuModel

    @Environment(\.dismiss) private var dismiss
    @State private var brief: String?
    @State private var isLoading = true

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.page) {
                    HStack(spacing: Theme.Spacing.xxl) {
                        ZStack {
                            Circle().fill(.quaternary.opacity(0.35))
                            if let url = model.avatarURL {
                                CachedAsyncImage(url: url, maxPixelSize: 256) {
                                    Image(systemName: "person.crop.circle")
                                        .font(.system(size: 40, weight: .light))
                                        .foregroundStyle(.secondary)
                                }
                                .clipShape(Circle())
                            } else {
                                Image(systemName: "person.crop.circle")
                                    .font(.system(size: 40, weight: .light))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(width: 72, height: 72)
                        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                            Text(model.name)
                                .font(AppFont.font(.title3, weight: .semibold))
                            Text(model.platform.displayName)
                                .font(AppFont.font(.footnote))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    if isLoading {
                        ProgressView()
                            .frame(maxWidth: .infinity, minHeight: 120)
                    } else if let brief, !brief.isEmpty {
                        Text(brief)
                            .font(AppFont.font(.body))
                            .lineSpacing(4)
                    } else {
                        Text("暂无该歌手的简介")
                            .font(AppFont.font(.body))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(Theme.Spacing.section)
            }
            .navigationTitle("艺人简介")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
                #else
                ToolbarItem(placement: .primaryAction) {
                    Button("完成") { dismiss() }
                }
                #endif
            }
            .task {
                brief = await loadBrief()
                isLoading = false
            }
        }
    }

    private func loadBrief() async -> String? {
        if model.platform == .wy, let id = model.artistID.flatMap(Int.init) {
            return await LXCatalogService.artistIntroduction(artistID: id)
        }
        let text = await LXCatalogService.artistBrief(
            source: model.platform, name: model.name,
            artistID: model.artistID, tracks: [])
        return text.isEmpty ? nil : text
    }
}
