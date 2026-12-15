import SwiftUI

@MainActor
final class LXPlaylistDetailViewModel: ObservableObject {
    @Published private(set) var detail: LXPlaylistDetail?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    /// Monotonic load generation: a superseded load must never
    /// publish over a newer one (re-entry, manual refresh, account
    /// switch while a fetch is in flight).
    private var loadGeneration = 0

    /// Stale-while-revalidate with an account-scoped cache. Qishui
    /// account playlists stream cursor page by cursor page (first
    /// page paints while later pages load); other sources return
    /// their full list in one response.
    func load(source: LXCatalogPlatform, playlistID: String,
              account: String, force: Bool = false) async {
        loadGeneration &+= 1
        let generation = loadGeneration
        let started = Date()
        let cache = LXPlaylistDetailCache.shared
        if !force, let cached = cache.cached(source: source, id: playlistID, account: account) {
            detail = cached.detail
            errorMessage = nil
            PlaylistLoadTiming.log(
                category: "歌单详情", message: "\(source.displayName)歌单缓存命中",
                detail: "歌单：\(playlistID) · 歌曲：\(cached.detail.tracks.count) · 缓存耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms · \(cache.isFresh(cached) ? "新鲜，跳过网络" : "已过期，后台刷新")")
            if cache.isFresh(cached) {
                return
            }
        }

        isLoading = detail == nil
        errorMessage = nil
        defer {
            if generation == loadGeneration { isLoading = false }
        }
        do {
            let networkStarted = Date()
            let loaded: LXPlaylistDetail
            if source == .sd, !playlistID.hasPrefix("top:"),
               !playlistID.hasPrefix("feed:"), !playlistID.hasPrefix("search:") {
                loaded = try await loadQishuiStreaming(
                    playlistID: playlistID, generation: generation, started: started)
            } else {
                loaded = try await LXCatalogService.playlistDetail(source: source, id: playlistID)
            }
            guard generation == loadGeneration, !Task.isCancelled else { return }
            detail = loaded
            cache.save(loaded, account: account)
            PlaylistLoadTiming.log(
                category: "歌单详情", message: "\(source.displayName)歌单加载完成",
                detail: "歌单：\(playlistID) · 歌曲：\(loaded.tracks.count) · 网络耗时：\(PlaylistLoadTiming.milliseconds(since: networkStarted))ms · 总耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms")
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            // Keep a stale but valid detail page usable if the provider has a
            // temporary outage or changes its response envelope.
            if detail == nil {
                errorMessage = error.localizedDescription
            } else {
                PlaylistLoadTiming.warn(
                    category: "歌单详情", message: "\(source.displayName)歌单后台刷新失败，保留缓存",
                    detail: "歌单：\(playlistID) · \(error.localizedDescription)")
            }
        }
    }

    /// Qishui pages 50 tracks per cursor request; publish each
    /// accumulated snapshot so the first page paints immediately.
    private func loadQishuiStreaming(playlistID: String, generation: Int,
                                     started: Date) async throws -> LXPlaylistDetail {
        let credential = QishuiSessionStore.shared.credential
        var firstPaintLogged = false
        let page = try await QishuiCatalogService.playlistDetail(
            id: playlistID, ownerId: "", limit: 1000, credential: credential
        ) { [weak self] snapshot in
            guard !snapshot.tracks.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self, generation == self.loadGeneration,
                      !Task.isCancelled else { return }
                // Snapshots only grow; never let an out-of-order
                // delivery shrink the visible list.
                if let current = self.detail, current.tracks.count > snapshot.tracks.count {
                    return
                }
                self.detail = LXPlaylistDetail(
                    id: playlistID, name: snapshot.name, coverURL: snapshot.coverURL,
                    description: snapshot.description, author: snapshot.author,
                    playCount: 0, tracks: snapshot.tracks, source: .sd)
                self.isLoading = false
                if !firstPaintLogged {
                    firstPaintLogged = true
                    PlaylistLoadTiming.log(
                        category: "歌单详情", message: "汽水歌单首屏就绪",
                        detail: "歌单：\(playlistID) · 首屏歌曲：\(snapshot.tracks.count) · 首屏耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms")
                }
            }
        }
        guard !page.tracks.isEmpty else { throw LXCatalogError.invalidResponse }
        return LXPlaylistDetail(
            id: playlistID, name: page.name, coverURL: page.coverURL,
            description: page.description, author: page.author,
            playCount: 0, tracks: page.tracks, source: .sd)
    }
}

/// Detail page for an LX catalogue songlist. It never converts the ID to a
/// NetEase integer; the source and source-owned ID stay attached all the way
/// to the tracks and their User API resolver.
/// UI 与网易歌单页同一套 MeloX 式布局，数据不足处降级不造假。
struct LXPlaylistDetailView: View {
    let source: LXCatalogPlatform
    let playlistID: String

    @StateObject private var model = LXPlaylistDetailViewModel()
    @StateObject private var favorites = FavoritesStore.shared
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore
    @ObservedObject private var qishui = QishuiSessionStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""
    @State private var searchExpanded = false
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    /// 顶栏折叠进度（滚过封面区 0→1）：驱动渐隐顶栏背景与折叠标题。
    @State private var topBarCollapse: CGFloat = 0
    @State private var previewImage: PreviewImage?
    /// 本页歌单是否为当前账号的官方「我喜欢」歌单
    /// （resolveLikedPlaylist 按平台账号歌单 id 核对）。
    @State private var isLikedPlaylist = false
    /// 官方收藏状态回读结果；nil 表示尚未确定（未登录/无官方接口/读取失败）。
    @State private var officialCollected: Bool?
    /// 本页歌单是否为当前账号自建（官方收藏对自建歌单无意义，走本地）。
    @State private var isOwnPlaylist = false
    @State private var collectBusy = false

    /// Cache scope for this page: platform + signed-in account, so
    /// an account switch never paints the previous account's detail.
    private var accountFingerprint: String {
        switch source {
        case .tx: return PlaylistAccountFingerprint.cookie(platform: .tx, cookie: qqMusic.cookie)
        case .kg: return PlaylistAccountFingerprint.cookie(platform: .kg, cookie: kugou.cookie)
        case .sd: return PlaylistAccountFingerprint.qishui(userId: qishui.credential?.userId)
        case .wy: return PlaylistAccountFingerprint.netease(uid: AccountStore.shared.profile?.userId)
        case .aggregate: return "aggregate:anon"
        }
    }

    /// 榜单/场景/搜索合成页不是可官方收藏的歌单。
    private var isCollectablePlaylist: Bool {
        !playlistID.hasPrefix("top:") && !playlistID.hasPrefix("feed:")
            && !playlistID.hasPrefix("search:")
    }

    private var usesOfficialCollect: Bool {
        OfficialCollectionsService.hasOfficialAccount(source)
            && OfficialCollectionsService.isLoggedIn(source)
            && isCollectablePlaylist && !isOwnPlaylist && !isLikedPlaylist
    }
    #if os(iOS)
    @State private var showBatchDownload = false
    #endif

    private var filteredTracks: [Track] {
        let query = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty, let detail = model.detail else { return model.detail?.tracks ?? [] }
        return detail.tracks.filter {
            $0.name.lowercased().contains(query)
                || $0.artistNames.lowercased().contains(query)
                || $0.album.name.lowercased().contains(query)
        }
    }

    private var isFavorite: Bool {
        if let officialCollected { return officialCollected }
        guard let detail = model.detail else { return false }
        return favorites.contains(kind: .playlist, source: source.rawValue, providerID: detail.id)
    }

    /// 喜欢歌单的沉浸封面：第一首歌曲封面（与列表同源，
    /// 首曲变化后背景随之更新）。
    private var likedCoverURL: URL? {
        model.detail?.tracks.first?.album.picUrl?.resizedImageURL(1024)
    }

    /// 喜欢歌单无封面回退红心渐变（深底）时前景恒为白色，
    /// 不等融合背景的取色回报。
    private var effectiveIsLight: Bool {
        isLikedPlaylist && likedCoverURL == nil ? false : immersiveIsLight
    }

    @ViewBuilder
    private var pageBackground: some View {
        if isLikedPlaylist {
            LikedPlaylistBackground(coverURL: likedCoverURL, isLight: $immersiveIsLight)
        } else {
            ArtistFusedBackground(imageURL: model.detail?.coverURL?.resizedImageURL(512), isLight: $immersiveIsLight)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            // 内容层尊重安全区：只有背景（ArtistFusedBackground 内部
            // ignoresSafeArea）与滚动区帧（detailFullBleedScroll）
            // 延伸到屏幕边缘，顶栏与内容留在安全区内。
            ZStack(alignment: .top) {
                pageBackground

                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        if let detail = model.detail {
                            content(detail, pageWidth: geometry.size.width,
                                    topInset: geometry.safeAreaInsets.top)
                        } else if model.isLoading {
                            DetailLoadingState(text: "正在载入歌单")
                        } else if let errorMessage = model.errorMessage {
                            ErrorStateView(message: errorMessage) {
                                Task { await model.load(source: source, playlistID: playlistID, account: accountFingerprint, force: true) }
                            }
                            .frame(minHeight: 520)
                        }
                        PlayerClearanceSpacer()
                    }
                    .frame(width: geometry.size.width)
                    // 补偿滚动区顶部内容 inset，Hero 顶到屏幕最上沿。
                    .padding(.top, -scrollTopInset)
                }
                .detailFullBleedScroll(topInset: $scrollTopInset)
                .detailTopBarCollapse(pageWidth: geometry.size.width, progress: $topBarCollapse)

                ArtistTopBar(
                    searchQuery: $filter,
                    searchExpanded: $searchExpanded,
                    pageWidth: geometry.size.width,
                    title: model.detail?.name ?? "",
                    collapseProgress: topBarCollapse,
                    showsActions: model.detail != nil,
                    shareContent: OfficialShareLinkBuilder.playlistContent(
                        platform: source,
                        id: model.detail?.id ?? "",
                        title: model.detail?.name ?? source.displayName,
                        coverURL: model.detail?.coverURL?.resizedImageURL(512),
                        author: model.detail?.author
                    ),
                    menuItems: menuItems,
                    onBack: { dismiss() },
                    searchPlaceholder: "在歌单中搜索",
                    searchAccessibilityLabel: "搜索歌单内歌曲",
                    shareAccessibilityLabel: "分享歌单",
                    shareCopiedToast: "歌单信息已复制"
                )
                // 顶栏锚定状态栏顶：先按安全区顶留 6pt，再由
                // detailTopBarAnchored 抵消安全区里多出的导航栏
                // 高度（系统 TabView 下隐藏导航栏后 inset 不塌），
                // 落在状态栏下方 6pt 的正常行位；背景仍全屏。
                .padding(.top, 6)
                .detailTopBarAnchored(safeAreaTop: geometry.safeAreaInsets.top)
                .padding(.horizontal, 16)
                .frame(width: geometry.size.width)
                .zIndex(20)
            }
        }
        .environment(\.colorScheme, effectiveIsLight ? .light : .dark)
        .environment(\.detailInk, effectiveIsLight ? .black : .white)
        .artistNavigationChromeHidden()
        // 歌单详情链入口：进页隐藏底栏 + 迷你播放器，
        // 下级页面靠栈深维持，返回列表恢复。
        .playlistChainEntry()
        .task {
            // Detail, liked-playlist resolution and the official
            // collect read-back are independent requests; run them
            // concurrently instead of chaining three round-trips.
            // The collect mirror inside refreshCollectState reads
            // model.detail, so it runs once more after the detail
            // lands (the concurrent pass may have raced ahead of it).
            async let detailLoad: Void = model.load(
                source: source, playlistID: playlistID, account: accountFingerprint)
            async let likedResolve: Void = resolveLikedPlaylist()
            async let collectRead: Void = refreshCollectState()
            _ = await (detailLoad, likedResolve, collectRead)
            await refreshCollectState()
        }
        #if os(iOS)
        .fullScreenCover(item: $previewImage) { image in
            ImagePreviewViewer(image: image)
        }
        .sheet(isPresented: $showBatchDownload) {
            DownloadOptionsSheet(tracks: filteredTracks)
        }
        #endif
    }

    // MARK: - Content

    @ViewBuilder
    private func content(_ detail: LXPlaylistDetail, pageWidth: CGFloat, topInset: CGFloat) -> some View {
        ZStack(alignment: .top) {
            DetailCoverHero(
                coverURL: isLikedPlaylist ? likedCoverURL : detail.coverURL?.resizedImageURL(1024),
                pageWidth: pageWidth,
                title: detail.name,
                creatorName: detail.author,
                metadataLine: metadataLine(detail),
                onTapCover: { openCover(detail) }
            )
            if isLikedPlaylist && likedCoverURL == nil {
                LikedHeartHeroMark(pageWidth: pageWidth)
            }
        }

        DetailActionRow(
            isPlayEnabled: !detail.tracks.isEmpty,
            isFavorite: isFavorite,
            favoriteLabel: "收藏歌单",
            onShuffle: { playAll(detail, shuffled: true) },
            onPlay: { playAll(detail, shuffled: false) },
            onToggleFavorite: { toggleFavorite(detail) }
        )

        if let description = detail.description, !description.isEmpty {
            DetailExpandableDescription(text: description)
                .frame(maxWidth: .infinity)
        }

        VStack(alignment: .leading, spacing: 8) {
            DetailTracksHeader(count: filteredTracks.count)

            if filteredTracks.isEmpty {
                EmptyStateView(
                    icon: filter.trimmingCharacters(in: .whitespaces).isEmpty ? "music.note.list" : "magnifyingglass",
                    title: filter.trimmingCharacters(in: .whitespaces).isEmpty ? "歌单暂无歌曲" : "没有找到相关歌曲"
                )
                .frame(minHeight: 220)
            } else {
                TrackListView(
                    tracks: filteredTracks,
                    queueTracks: detail.tracks,
                    style: .playlist,
                    showsSummary: false,
                    showsBatchDownload: false,
                    progressiveBatchSize: 80
                )
                .padding(.horizontal, 6)
            }
        }
    }

    private func metadataLine(_ detail: LXPlaylistDetail) -> String {
        let count = detail.trackCount > 0 ? detail.trackCount : detail.tracks.count
        return "\(detail.source.displayName) · \(count) 首"
    }

    // MARK: - … menu

    private var menuItems: [ArtistMenuItem] {
        var items: [ArtistMenuItem] = [
            ArtistMenuItem(id: "playAll", title: "播放全部", systemImage: "play.fill") {
                guard let detail = model.detail, !detail.tracks.isEmpty else {
                    ToastCenter.shared.show(String(localized: "暂无可播放歌曲"))
                    return
                }
                playAll(detail, shuffled: false)
            },
            ArtistMenuItem(id: "shuffle", title: "随机播放", systemImage: "shuffle") {
                guard let detail = model.detail, !detail.tracks.isEmpty else {
                    ToastCenter.shared.show(String(localized: "暂无可播放歌曲"))
                    return
                }
                playAll(detail, shuffled: true)
            },
            ArtistMenuItem(
                id: "favorite",
                title: isFavorite ? "取消收藏" : "收藏歌单",
                systemImage: isFavorite ? "star.fill" : "star",
                isEnabled: !collectBusy,
                showsDividerBefore: true
            ) {
                if let detail = model.detail { toggleFavorite(detail) }
            }
        ]

        #if os(iOS)
        items.append(ArtistMenuItem(id: "batchDownload", title: "批量下载", systemImage: "arrow.down.circle") {
            if filteredTracks.isEmpty {
                ToastCenter.shared.show(String(localized: "暂无可下载歌曲"))
            } else {
                showBatchDownload = true
            }
        })
        #endif

        items.append(ArtistMenuItem(
            id: "refresh",
            title: "刷新",
            systemImage: "arrow.clockwise",
            showsDividerBefore: true
        ) {
            Task { await model.load(source: source, playlistID: playlistID, account: accountFingerprint, force: true) }
        })

        return items
    }

    // MARK: - Actions (unchanged logic)

    private func playAll(_ detail: LXPlaylistDetail, shuffled: Bool) {
        guard !detail.tracks.isEmpty else { return }
        player.play(tracks: detail.tracks,
                    source: .none, startAtIndex: nil, context: .recents,
                    shuffleOrder: shuffled)
    }

    /// 进页回读官方收藏状态（官方为准）并镜像到本地收藏。
    private func refreshCollectState() async {
        guard OfficialCollectionsService.hasOfficialAccount(source),
              OfficialCollectionsService.isLoggedIn(source),
              isCollectablePlaylist else { return }
        if let own = await OfficialCollectionsService.playlistOwnership(
            platform: source, playlistID: playlistID) {
            isOwnPlaylist = own
        }
        guard !isOwnPlaylist, !isLikedPlaylist else { return }
        guard let state = await OfficialCollectionsService.playlistCollectedState(
            platform: source, playlistID: playlistID) else { return }
        officialCollected = state
        if let detail = model.detail {
            OfficialCollectionsService.mirrorPlaylist(
                platform: source, playlistID: detail.id, name: detail.name,
                coverURL: detail.coverURL, collected: state)
        }
    }

    /// 收藏歌单：有官方接口且已登录时同步官方并镜像本地；失败给提示、
    /// 本地不单边改。无官方接口/未登录/自建/榜单页走本地并明说。
    private func toggleFavorite(_ detail: LXPlaylistDetail) {
        guard !collectBusy else {
            ToastCenter.shared.show(String(localized: "正在更新收藏状态"))
            return
        }
        guard usesOfficialCollect else {
            let added = favorites.toggle(
                kind: .playlist,
                source: source.rawValue,
                providerID: detail.id,
                name: detail.name,
                coverURL: detail.coverURL,
                subtitle: detail.author
            )
            if !added {
                ToastCenter.shared.show("已取消本地歌单收藏")
            } else if OfficialCollectionsService.hasOfficialAccount(source)
                        && !OfficialCollectionsService.isLoggedIn(source) {
                ToastCenter.shared.show("已收藏歌单到本地 · 登录\(source.displayName)后可同步官方")
            } else {
                ToastCenter.shared.show("已收藏歌单到本地")
            }
            return
        }
        let target = !isFavorite
        collectBusy = true
        Task {
            defer { collectBusy = false }
            do {
                try await OfficialCollectionsService.setPlaylistCollected(
                    platform: source, playlistID: detail.id, name: detail.name,
                    coverURL: detail.coverURL, collected: target)
                officialCollected = target
                ToastCenter.shared.show(target ? "已收藏歌单" : "已取消收藏")
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func openCover(_ detail: LXPlaylistDetail) {
        // 喜欢歌单预览的是首曲封面，与 Hero/背景同源。
        guard let url = isLikedPlaylist ? likedCoverURL : detail.coverURL?.resizedImageURL(1024) else { return }
        previewImage = PreviewImage(url: url, title: detail.name)
    }

    /// 核对本页歌单是否为当前账号的官方「我喜欢」歌单：
    /// 拉该平台账号歌单列表，按与 LikedSongsView 相同的
    /// 识别口径找到喜欢歌单，再比对 id——只认账号自己的
    /// 官方喜欢歌单，目录里的公开歌单不会误判。
    /// 无账号喜欢歌单入口的来源不参与判定。
    @MainActor
    private func resolveLikedPlaylist() async {
        #if os(iOS)
        switch source {
        case .tx:
            guard let cookie = qqMusic.cookie,
                  let lists = try? await QQMusicAPI.shared.userPlaylists(cookie: cookie) else { return }
            isLikedPlaylist = lists.first(where: { $0.name.contains("我喜欢") })?.id == playlistID
        case .kg:
            guard let cookie = await kugou.cookieWithDevice(),
                  let lists = try? await KugouAPI.shared.userPlaylists(cookie: cookie) else { return }
            isLikedPlaylist = lists.first(where: { $0.name.contains("我喜欢") })?.id == playlistID
        case .sd:
            guard let credential = qishui.credential,
                  let lists = try? await QishuiCatalogService.myPlaylists(credential: credential) else { return }
            isLikedPlaylist = lists.first(where: \.isLiked)?.id == playlistID
        default:
            break
        }
        #endif
    }
}
