#if os(iOS)
import SwiftUI

struct NeteaseAccountPlaylistsView: View {
    @EnvironmentObject private var account: AccountStore

    var body: some View {
        List {
            if account.userPlaylists.isEmpty {
                Text(account.isLoggedIn ? "暂无网易云歌单" : "登录网易云后查看歌单")
                    .foregroundStyle(.secondary)
            }
            ForEach(account.userPlaylists) { playlist in
                NavigationLink(value: Destination.playlist(playlist.id)) {
                    HStack(spacing: 12) {
                        CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(160)) {
                            Color.secondary.opacity(0.15)
                        }
                        .frame(width: 52, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .libraryZoomSource(Destination.playlist(playlist.id).zoomSourceID)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(playlist.name).font(.body.weight(.semibold)).lineLimit(1)
                            Text("\(playlist.trackCount) 首").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .collectionContextMenu(.netEasePlaylist(playlist))
            }
        }
        .navigationTitle("网易云歌单")
        .navigationBarTitleDisplayMode(.inline)
        .task { if account.isLoggedIn { await account.refreshLibrary() } }
        .refreshable { if account.isLoggedIn { await account.refreshLibrary() } }
    }
}

extension CollectionMenuModel {
    /// 账号歌单长按菜单模型（统一轮）：自己的账号歌单
    /// 无收藏/减少建议语义，曲目走各平台账号歌单接口
    /// （与详情页同源）。列表行与红心页卡片共用。
    static func kugouAccountPlaylist(_ list: KugouAPI.CloudPlaylist) -> CollectionMenuModel {
        CollectionMenuModel(
            title: list.name,
            detail: "\(list.count) 首",
            coverURL: list.coverURL?.resizedImageURL(256),
            shareContent: OfficialShareLinkBuilder.playlistContent(
                platform: .kg, id: list.shareSpecialID, title: list.name,
                coverURL: list.coverURL?.resizedImageURL(512)),
            fetchTracks: {
                let cookie = await KugouSessionStore.shared.cookieWithDevice() ?? ""
                let rows = (try? await KugouAPI.shared.cloudPlaylistSongs(
                    id: list.id, cookie: cookie)) ?? []
                return rows.compactMap { AccountPlaylistsView.kugouTrack($0) }
            },
            emptyTracksMessage: String(localized: "暂时无法读取这张歌单的歌曲"))
    }

    static func qqAccountPlaylist(_ list: QQMusicAPI.AccountPlaylist) -> CollectionMenuModel {
        CollectionMenuModel(
            title: list.name,
            detail: "\(list.count) 首",
            coverURL: list.coverURL?.resizedImageURL(256),
            shareContent: OfficialShareLinkBuilder.playlistContent(
                platform: .tx, id: list.id, title: list.name,
                coverURL: list.coverURL?.resizedImageURL(512)),
            fetchTracks: {
                (try? await LXCatalogService.playlistDetail(
                    source: .tx, id: list.id))?.tracks ?? []
            },
            emptyTracksMessage: String(localized: "暂时无法读取这张歌单的歌曲"))
    }

    static func qishuiAccountPlaylist(
        _ list: QishuiCatalogService.PlaylistSummary
    ) -> CollectionMenuModel {
        CollectionMenuModel(
            title: list.name,
            coverURL: list.coverURL?.resizedImageURL(256),
            shareContent: OfficialShareLinkBuilder.playlistContent(
                platform: .sd, id: list.id, title: list.name,
                coverURL: list.coverURL?.resizedImageURL(512)),
            fetchTracks: {
                let credential = await MainActor.run { QishuiSessionStore.shared.credential }
                return (try? await QishuiCatalogService.playlistDetail(
                    id: list.id, ownerId: list.ownerId, limit: 1000,
                    credential: credential))?.tracks ?? []
            },
            emptyTracksMessage: String(localized: "暂时无法读取这张歌单的歌曲"))
    }
}

/// Playlists of the signed-in Kugou and QQ Music accounts.
struct AccountPlaylistsView: View {
    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore
    /// zoom 转场命名空间（栈根注入）：歌单详情目标承接形变。
    @Environment(\.libraryZoomNamespace) private var zoomNamespace

    @State private var kugouLists: [KugouAPI.CloudPlaylist] = []
    @State private var qqLists: [QQMusicAPI.AccountPlaylist] = []
    @State private var isLoading = false
    @State private var kugouError: String?
    @State private var qqError: String?

    var body: some View {
        List {
            if !kugou.isLoggedIn && !qqMusic.isLoggedIn {
                Text("登录酷狗音乐或 QQ 音乐后，这里会显示你的歌单。")
                    .foregroundStyle(.secondary)
            }
            if kugou.isLoggedIn {
                Section {
                    if let kugouError, kugouLists.isEmpty {
                        Text(kugouError).font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(kugouLists) { list in
                        NavigationLink {
                            AccountPlaylistTracksView(
                                title: list.name,
                                coverURL: list.coverURL?.resizedImageURL(1024),
                                platformName: "酷狗音乐",
                                shareContent: OfficialShareLinkBuilder.playlistContent(
                                    platform: .kg, id: list.shareSpecialID,
                                    title: list.name,
                                    coverURL: list.coverURL?.resizedImageURL(512)
                                ),
                                isLikedList: list.name.contains("我喜欢"),
                                cacheKey: "kg|\(PlaylistAccountFingerprint.cookie(platform: .kg, cookie: kugou.cookie))|\(list.id)",
                                progressiveLoad: { publish in
                                    let cookie = await KugouSessionStore.shared.cookieWithDevice() ?? ""
                                    let rows = try await KugouAPI.shared.cloudPlaylistSongs(
                                        id: list.id, cookie: cookie
                                    ) { accumulated in
                                        let batch = accumulated.compactMap { Self.kugouTrack($0) }
                                        Task { @MainActor in publish(batch) }
                                    }
                                    return rows.compactMap { Self.kugouTrack($0) }
                                }
                            ) {
                                let cookie = await KugouSessionStore.shared.cookieWithDevice() ?? ""
                                let rows = try await KugouAPI.shared.cloudPlaylistSongs(
                                    id: list.id, cookie: cookie)
                                return rows.compactMap { Self.kugouTrack($0) }
                            }
                            .libraryZoomDestination("playlist|kg|\(list.id)", in: zoomNamespace)
                        } label: {
                            row(name: list.name, count: list.count, cover: list.coverURL,
                                zoomSourceID: "playlist|kg|\(list.id)")
                        }
                        .collectionContextMenu(.kugouAccountPlaylist(list))
                    }
                } header: {
                    HStack(spacing: 8) {
                        PlatformGlyph(platform: .kg, size: 20)
                            .foregroundStyle(.primary)
                        Text("酷狗音乐")
                    }
                }
            }
            if qqMusic.isLoggedIn {
                Section {
                    if let qqError, qqLists.isEmpty {
                        Text(qqError).font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(qqLists) { list in
                        NavigationLink {
                            AccountPlaylistTracksView(
                                title: list.name,
                                coverURL: list.coverURL?.resizedImageURL(1024),
                                platformName: "QQ 音乐",
                                shareContent: OfficialShareLinkBuilder.playlistContent(
                                    platform: .tx, id: list.id,
                                    title: list.name,
                                    coverURL: list.coverURL?.resizedImageURL(512)
                                ),
                                isLikedList: list.name.contains("我喜欢"),
                                cacheKey: "tx|\(PlaylistAccountFingerprint.cookie(platform: .tx, cookie: qqMusic.cookie))|\(list.id)"
                            ) {
                                try await LXCatalogService.playlistDetail(source: .tx, id: list.id).tracks
                            }
                            .libraryZoomDestination("playlist|tx|\(list.id)", in: zoomNamespace)
                        } label: {
                            row(name: list.name, count: list.count, cover: list.coverURL,
                                zoomSourceID: "playlist|tx|\(list.id)")
                        }
                        .collectionContextMenu(.qqAccountPlaylist(list))
                    }
                } header: {
                    HStack(spacing: 8) {
                        PlatformGlyph(platform: .tx, size: 20)
                            .foregroundStyle(.primary)
                        Text("QQ 音乐")
                    }
                }
            }
        }
        .navigationTitle("账号歌单")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if isLoading && kugouLists.isEmpty && qqLists.isEmpty { ProgressView() }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private func row(name: String, count: Int, cover: String?, zoomSourceID: String? = nil) -> some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: cover?.resizedImageURL(160), animated: false) {
                Color.secondary.opacity(0.15)
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .libraryZoomSource(zoomSourceID)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.body.weight(.semibold)).lineLimit(1)
                if count > 0 {
                    Text("\(count) 首").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Both platforms load concurrently through the shared list
    /// cache: cached lists paint instantly, each platform's failure
    /// stays in its own section, and the 「我的」 sections share the
    /// same in-flight requests instead of duplicating them.
    @MainActor
    private func load() async {
        let started = Date()
        let cache = PlatformPlaylistListCache.shared
        let kugouAccount = PlaylistAccountFingerprint.cookie(platform: .kg, cookie: kugou.cookie)
        let qqAccount = PlaylistAccountFingerprint.cookie(platform: .tx, cookie: qqMusic.cookie)

        if kugou.isLoggedIn, let entry = cache.entry(platform: .kg, account: kugouAccount) {
            kugouLists = entry.summaries.map {
                KugouAPI.CloudPlaylist(id: $0.id, name: $0.name, count: $0.trackCount, coverURL: $0.coverURL)
            }
        }
        if qqMusic.isLoggedIn, let entry = cache.entry(platform: .tx, account: qqAccount) {
            qqLists = entry.summaries.map {
                QQMusicAPI.AccountPlaylist(id: $0.id, name: $0.name, count: $0.trackCount, coverURL: $0.coverURL)
            }
        }
        isLoading = kugouLists.isEmpty && qqLists.isEmpty
        defer { isLoading = false }

        async let kugouLoad: Void = loadKugou(cache: cache, account: kugouAccount, started: started)
        async let qqLoad: Void = loadQQ(cache: cache, account: qqAccount, started: started)
        _ = await (kugouLoad, qqLoad)
    }

    @MainActor
    private func loadKugou(cache: PlatformPlaylistListCache, account: String, started: Date) async {
        guard kugou.isLoggedIn else { return }
        if let entry = cache.entry(platform: .kg, account: account), cache.isFresh(entry) {
            PlaylistLoadTiming.log(
                category: "我的页分区", message: "酷狗歌单列表缓存命中",
                detail: "歌单数：\(entry.summaries.count) · 缓存耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms · 新鲜，跳过网络")
            return
        }
        guard let cookie = await kugou.cookieWithDevice() else { return }
        do {
            let networkStarted = Date()
            let summaries = try await cache.load(platform: .kg, account: account) {
                let lists = try await KugouAPI.shared.userPlaylists(cookie: cookie)
                var seen = Set<String>()
                return lists.filter { seen.insert($0.id).inserted }.map {
                    CachedPlaylistSummary(id: $0.id, name: $0.name,
                                          coverURL: $0.coverURL, trackCount: $0.count)
                }
            }
            kugouLists = summaries.map {
                KugouAPI.CloudPlaylist(id: $0.id, name: $0.name, count: $0.trackCount, coverURL: $0.coverURL)
            }
            kugouError = kugouLists.isEmpty ? "没有读取到歌单，详情见 设置 → 诊断日志" : nil
            PlaylistLoadTiming.log(
                category: "我的页分区", message: "酷狗歌单列表已加载",
                detail: "歌单数：\(kugouLists.count) · 网络耗时：\(PlaylistLoadTiming.milliseconds(since: networkStarted))ms")
        } catch {
            if kugouLists.isEmpty {
                kugouError = "酷狗歌单读取失败：\(error.localizedDescription)"
            }
            DiagnosticLogStore.shared.append(level: .error, category: "Kugou", message: "云歌单读取失败", detail: "\(error)")
        }
    }

    @MainActor
    private func loadQQ(cache: PlatformPlaylistListCache, account: String, started: Date) async {
        guard qqMusic.isLoggedIn else { return }
        if let entry = cache.entry(platform: .tx, account: account), cache.isFresh(entry) {
            PlaylistLoadTiming.log(
                category: "我的页分区", message: "QQ 歌单列表缓存命中",
                detail: "歌单数：\(entry.summaries.count) · 缓存耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms · 新鲜，跳过网络")
            return
        }
        guard let cookie = qqMusic.cookie else { return }
        do {
            let networkStarted = Date()
            let summaries = try await cache.load(platform: .tx, account: account) {
                let lists = try await QQMusicAPI.shared.userPlaylists(cookie: cookie)
                var seen = Set<String>()
                return lists.filter { seen.insert($0.id).inserted }.map {
                    CachedPlaylistSummary(id: $0.id, name: $0.name,
                                          coverURL: $0.coverURL, trackCount: $0.count)
                }
            }
            qqLists = summaries.map {
                QQMusicAPI.AccountPlaylist(id: $0.id, name: $0.name, count: $0.trackCount, coverURL: $0.coverURL)
            }
            qqError = qqLists.isEmpty ? "没有读取到歌单，详情见 设置 → 诊断日志" : nil
            PlaylistLoadTiming.log(
                category: "我的页分区", message: "QQ 歌单列表已加载",
                detail: "歌单数：\(qqLists.count) · 网络耗时：\(PlaylistLoadTiming.milliseconds(since: networkStarted))ms")
        } catch {
            if qqLists.isEmpty {
                qqError = "QQ 音乐歌单读取失败：\(error.localizedDescription)"
            }
            DiagnosticLogStore.shared.append(level: .error, category: "QQ 音乐", message: "账号歌单读取失败", detail: "\(error)")
        }
    }

    /// Cloud-playlist rows name the song "歌手 - 歌名"; split it for the shared track parser.
    static func kugouTrack(_ raw: [String: Any]) -> Track? {
        var item = raw
        if item["songname"] == nil, let full = (raw["name"] ?? raw["filename"]) as? String {
            let parts = full.components(separatedBy: " - ")
            if parts.count >= 2 {
                item["singername"] = item["singername"] ?? parts[0]
                item["songname"] = parts.dropFirst().joined(separator: " - ")
            } else {
                item["songname"] = full
            }
        }
        if item["timelength"] == nil, let seconds = raw["timelen"] as? Int { item["timelength"] = seconds }
        return LXCatalogService.parseTrack(item, source: .kg)
    }
}

/// 官方同步云端歌单详情（QQ 音乐 / 酷狗 / 汽水共用）：
/// 与六个沉浸详情页同一骨架——封面融合背景、玻璃顶栏、
/// 居中大封面 Hero、玻璃操作行、.playlist 行列表。
/// 网易云走 PlaylistDetailView、QQ 分区走 LXPlaylistDetailView，
/// 本视图覆盖其余账号歌单入口。
struct AccountPlaylistTracksView: View {
    let title: String
    var coverURL: URL? = nil
    var platformName: String? = nil
    /// 官方分享内容（平台歌单链接）；为空时分享回退文本。
    var shareContent: OfficialShareContent? = nil
    /// 官方「我喜欢」歌单：背景与 Hero 改用第一首歌曲封面
    /// （无封面回退红心渐变），不使用歌单自带封面。
    var isLikedList = false
    /// Account-scoped cache key (platform + account + playlist).
    /// nil disables the stale-while-revalidate cache.
    var cacheKey: String? = nil
    /// Paginated loader: publishes accumulated batches as pages
    /// arrive, then returns the full list. Preferred over `load`
    /// when present. The publish callback is `@escaping` because
    /// loaders hand it to the providers' progress callbacks and
    /// hop to the main actor through unstructured tasks, so it
    /// can be invoked after the progress call itself returns;
    /// the receiver guards on the load generation and batch
    /// growth, so a late delivery is dropped, never applied.
    var progressiveLoad: ((@escaping @MainActor ([Track]) -> Void) async throws -> [Track])? = nil
    let load: () async throws -> [Track]

    private var player: PlayerService { PlayerService.shared }
    @Environment(\.dismiss) private var dismiss

    @State private var tracks: [Track] = []
    @State private var filter = ""
    @State private var isLoading = true
    @State private var loadGeneration = 0
    @State private var errorMessage: String?
    @State private var searchExpanded = false
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    @State private var previewImage: PreviewImage?
    @State private var showBatchDownload = false

    private var filteredTracks: [Track] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return tracks }
        return tracks.filter { track in
            track.name.localizedCaseInsensitiveContains(query)
                || track.artistNames.localizedCaseInsensitiveContains(query)
                || track.album.name.localizedCaseInsensitiveContains(query)
        }
    }

    private var heroCoverURL: URL? {
        // 喜欢歌单只认第一首封面（与列表同源，首曲变化
        // 背景随之更新）；普通歌单优先歌单封面。
        if isLikedList {
            return tracks.first?.album.picUrl?.resizedImageURL(1024)
        }
        return coverURL ?? tracks.first?.album.picUrl?.resizedImageURL(1024)
    }

    /// 喜欢歌单无封面回退红心渐变（深底）时前景恒为白色，
    /// 不等融合背景的取色回报。
    private var effectiveIsLight: Bool {
        isLikedList && heroCoverURL == nil ? false : immersiveIsLight
    }

    @ViewBuilder
    private var pageBackground: some View {
        if isLikedList {
            LikedPlaylistBackground(coverURL: heroCoverURL, isLight: $immersiveIsLight)
        } else {
            ArtistFusedBackground(imageURL: heroCoverURL, isLight: $immersiveIsLight)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                pageBackground

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        ZStack(alignment: .top) {
                            DetailCoverHero(
                                coverURL: heroCoverURL,
                                pageWidth: geometry.size.width,
                                title: title,
                                metadataLine: metadataLine,
                                onTapCover: heroCoverURL.map { url in
                                    { previewImage = PreviewImage(url: url, title: title) }
                                }
                            )
                            if isLikedList && heroCoverURL == nil {
                                LikedHeartHeroMark(pageWidth: geometry.size.width)
                            }
                        }

                        DetailActionRow(
                            isPlayEnabled: !tracks.isEmpty,
                            isFavorite: false,
                            favoriteSystemImage: "arrow.down.circle",
                            favoriteFilledSystemImage: "arrow.down.circle",
                            favoriteLabel: "批量下载",
                            onShuffle: { playAll(shuffled: true) },
                            onPlay: { playAll(shuffled: false) },
                            onToggleFavorite: { batchDownload() }
                        )

                        tracksSection

                        PlayerClearanceSpacer()
                    }
                    .frame(width: geometry.size.width)
                    // 补偿滚动区顶部内容 inset，Hero 顶到屏幕最上沿。
                    .padding(.top, -scrollTopInset)
                }
                .detailFullBleedScroll(topInset: $scrollTopInset)
                .detailTopBarCollapseHost(pageWidth: geometry.size.width, safeAreaTop: geometry.safeAreaInsets.top) { progress in

                ArtistTopBar(
                    searchQuery: $filter,
                    searchExpanded: $searchExpanded,
                    pageWidth: geometry.size.width,
                    title: title,
                    collapseProgress: progress,
                    showsActions: true,
                    shareContent: shareContent ?? OfficialShareContent(
                        url: nil, title: title, coverURL: coverURL,
                        fallbackText: platformName.map { "\(title) - \($0)" } ?? title
                    ),
                    menuItems: menuItems,
                    onBack: { dismiss() },
                    searchPlaceholder: "在歌单中搜索",
                    searchAccessibilityLabel: "搜索歌单内歌曲",
                    shareAccessibilityLabel: "分享歌单",
                    shareCopiedToast: "歌单信息已复制"
                )
                }
            }
        }
        .environment(\.colorScheme, effectiveIsLight ? .light : .dark)
        .environment(\.detailInk, effectiveIsLight ? .black : .white)
        .artistNavigationChromeHidden()
        .fullScreenCover(item: $previewImage) { image in
            ImagePreviewViewer(image: image)
        }
        .sheet(isPresented: $showBatchDownload) {
            DownloadOptionsSheet(tracks: filteredTracks)
        }
        .task { await reload() }
    }

    private var metadataLine: String {
        var parts: [String] = []
        if let platformName, !platformName.isEmpty {
            parts.append(platformName)
        }
        parts.append("\(tracks.count) 首")
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var tracksSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DetailTracksHeader(count: filteredTracks.count)

            if isLoading {
                DetailLoadingState(text: "正在载入歌单")
            } else if let errorMessage, tracks.isEmpty {
                ErrorStateView(message: errorMessage) {
                    Task { await reload(force: true) }
                }
                .frame(minHeight: 280)
            } else if filteredTracks.isEmpty {
                EmptyStateView(
                    icon: filter.trimmingCharacters(in: .whitespaces).isEmpty ? "music.note.list" : "magnifyingglass",
                    title: filter.trimmingCharacters(in: .whitespaces).isEmpty ? "歌单暂无歌曲" : "没有找到相关歌曲"
                )
                .frame(minHeight: 220)
            } else {
                TrackListView(
                    tracks: filteredTracks,
                    queueTracks: tracks,
                    style: .playlist,
                    source: .none,
                    showsSummary: false,
                    showsBatchDownload: false,
                    progressiveBatchSize: 80
                )
                .padding(.horizontal, 6)
            }
        }
    }

    // MARK: - Actions

    private func playAll(shuffled: Bool) {
        guard !tracks.isEmpty else {
            FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
            return
        }
        player.play(tracks: tracks, source: .none,
                    startAtIndex: nil, shuffleOrder: shuffled)
    }

    private func batchDownload() {
        if filteredTracks.isEmpty {
            FeedbackCenter.shared.show(String(localized: "暂无可下载歌曲"), kind: .failure)
        } else {
            showBatchDownload = true
        }
    }

    private var menuItems: [ArtistMenuItem] {
        [
            ArtistMenuItem(id: "playAll", title: "播放全部", systemImage: "play.fill") {
                playAll(shuffled: false)
            },
            ArtistMenuItem(id: "shuffle", title: "随机播放", systemImage: "shuffle") {
                playAll(shuffled: true)
            },
            ArtistMenuItem(
                id: "batchDownload", title: "批量下载", systemImage: "arrow.down.circle",
                showsDividerBefore: true
            ) {
                batchDownload()
            },
            ArtistMenuItem(
                id: "refresh", title: "刷新", systemImage: "arrow.clockwise",
                showsDividerBefore: true
            ) {
                Task { await reload(force: true) }
            }
        ]
    }

    /// Stale-while-revalidate reload: cached tracks paint instantly,
    /// paginated loaders publish page by page, and the official
    /// result replaces the cache only when it actually changed.
    /// A failed revalidation keeps the cached list usable.
    @MainActor
    private func reload(force: Bool = false) async {
        loadGeneration &+= 1
        let generation = loadGeneration
        let started = Date()
        let cache = AccountPlaylistTracksCache.shared
        var paintedFromCache = false

        if !force, let cacheKey, let entry = cache.entry(key: cacheKey) {
            applyTracks(entry.tracks)
            paintedFromCache = true
            isLoading = false
            errorMessage = nil
            PlaylistLoadTiming.log(
                category: "歌单详情", message: "\(platformName ?? "账号")歌单缓存命中",
                detail: "歌单：\(title) · 歌曲：\(entry.tracks.count) · 缓存耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms · \(cache.isFresh(entry) ? "新鲜，跳过网络" : "已过期，后台刷新")")
            if cache.isFresh(entry) { return }
        } else {
            isLoading = tracks.isEmpty
        }

        var firstPaintLogged = paintedFromCache
        do {
            let networkStarted = Date()
            let loaded: [Track]
            if let progressiveLoad {
                loaded = try await progressiveLoad { batch in
                    guard generation == loadGeneration, !batch.isEmpty else { return }
                    // Batches only grow; ignore out-of-order delivery.
                    guard batch.count >= tracks.count else { return }
                    applyTracks(batch)
                    isLoading = false
                    if !firstPaintLogged {
                        firstPaintLogged = true
                        PlaylistLoadTiming.log(
                            category: "歌单详情", message: "\(platformName ?? "账号")歌单首屏就绪",
                            detail: "歌单：\(title) · 首屏歌曲：\(batch.count) · 首屏耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms")
                    }
                }
            } else {
                loaded = try await load()
            }
            guard generation == loadGeneration, !Task.isCancelled else { return }
            applyTracks(loaded)
            if let cacheKey {
                cache.save(loaded, key: cacheKey)
            }
            errorMessage = loaded.isEmpty ? "这个歌单暂时读取不到歌曲" : nil
            isLoading = false
            PlaylistLoadTiming.log(
                category: "歌单详情", message: "\(platformName ?? "账号")歌单加载完成",
                detail: "歌单：\(title) · 歌曲：\(loaded.count) · 网络耗时：\(PlaylistLoadTiming.milliseconds(since: networkStarted))ms · 总耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms")
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            isLoading = false
            if tracks.isEmpty {
                errorMessage = "读取失败：\(error.localizedDescription)"
            } else {
                PlaylistLoadTiming.warn(
                    category: "歌单详情", message: "\(platformName ?? "账号")歌单后台刷新失败，保留缓存",
                    detail: "歌单：\(title) · \(error.localizedDescription)")
            }
        }
    }

    /// Replaces the visible list only when the track sequence
    /// changed, so a no-op revalidation never flickers or jumps
    /// the scroll position.
    @MainActor
    private func applyTracks(_ newTracks: [Track]) {
        guard newTracks.map(\.playbackKey) != tracks.map(\.playbackKey) else { return }
        tracks = newTracks
    }
}

/// "我的歌单" shelf shown at the top of a platform's own home page (Kugou / QQ Music / Qishui).
struct PlatformAccountPlaylists: View {
    let platform: LXCatalogPlatform

    /// zoom 转场命名空间（栈根注入）：歌单详情目标承接形变。
    @Environment(\.libraryZoomNamespace) private var zoomNamespace
    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore
    @ObservedObject private var qishui = QishuiSessionStore.shared
    @State private var kugouLists: [KugouAPI.CloudPlaylist] = []
    @State private var qqLists: [QQMusicAPI.AccountPlaylist] = []
    @State private var qishuiLists: [QishuiCatalogService.PlaylistSummary] = []
    @State private var showAll = false

    private var isLoggedIn: Bool {
        switch platform {
        case .kg: return kugou.isLoggedIn
        case .tx: return qqMusic.isLoggedIn
        case .sd: return qishui.isLoggedIn
        default: return false
        }
    }

    private var platformTitle: String {
        switch platform {
        case .kg: return "酷狗音乐"
        case .tx: return "QQ 音乐"
        case .sd: return "汽水音乐"
        default: return platform.displayName
        }
    }

    private var cloudSource: (key: String, name: String) {
        switch platform {
        case .kg: return ("kugou", "酷狗音乐")
        case .tx: return ("qq", "QQ 音乐")
        case .sd: return ("qishui", "汽水音乐")
        default: return (platform.rawValue, platform.displayName)
        }
    }

    private var cloudItems: [CloudPlaylistItem] {
        if platform == .kg {
            let cookie = kugou.cookie ?? ""
            return kugouLists.map { list in
                CloudPlaylistItem(id: list.id, name: list.name, coverURL: list.coverURL, count: list.count) {
                    let rows = try await KugouAPI.shared.cloudPlaylistSongs(id: list.id, cookie: cookie)
                    return rows.compactMap { AccountPlaylistsView.kugouTrack($0) }
                }
            }
        }
        if platform == .sd {
            return qishuiLists.map { list in
                CloudPlaylistItem(id: list.id, name: list.name, coverURL: list.coverURL, count: list.trackCount) {
                    let credential = await MainActor.run { QishuiSessionStore.shared.credential }
                    return try await QishuiCatalogService.playlistDetail(
                        id: list.id, ownerId: list.ownerId, limit: 1000,
                        credential: credential
                    ).tracks
                }
            }
        }
        return qqLists.map { list in
            CloudPlaylistItem(id: list.id, name: list.name, coverURL: list.coverURL, count: list.count) {
                try await LXCatalogService.playlistDetail(source: .tx, id: list.id).tracks
            }
        }
    }

    private var hasContent: Bool {
        !kugouLists.isEmpty || !qqLists.isEmpty || !qishuiLists.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if isLoggedIn, hasContent {
                VStack(alignment: .leading, spacing: 6) {
                    SectionHeader(title: "我的歌单", action: { showAll = true })
                        .padding(.horizontal, 14)
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 16) {
                            if platform == .kg {
                                ForEach(kugouLists) { list in kugouCard(list) }
                            } else if platform == .sd {
                                ForEach(qishuiLists) { list in qishuiCard(list) }
                            } else {
                                ForEach(qqLists) { list in qqCard(list) }
                            }
                        }
                        .frame(height: Theme.Layout.coverShelfHeight)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    }
                }
                .padding(.vertical, 14)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
                .clipShape(RoundedRectangle(cornerRadius: 18))
            }
        }
        .navigationDestination(isPresented: $showAll) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    PlatformCloudPlaylistsCard(source: cloudSource.key, sourceName: cloudSource.name, items: cloudItems)
                        .padding(.top, 8)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 16, alignment: .top)], spacing: 18) {
                        if platform == .kg {
                            ForEach(kugouLists) { list in kugouCard(list) }
                        } else if platform == .sd {
                            ForEach(qishuiLists) { list in qishuiCard(list) }
                        } else {
                            ForEach(qqLists) { list in qqCard(list) }
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, 8)
                    PlayerClearanceSpacer()
                }
            }
            .navigationTitle("\(platformTitle)歌单")
            .navigationBarTitleDisplayMode(.inline)
        }
        .task(id: "\(platform.rawValue)-\(kugou.sessionRevision)-\(qqMusic.sessionRevision)-\(qishui.sessionRevision)") {
            await loadShelf()
            // Keep playlists the user already added up to date every time the page opens.
            if platform != .sd {
                await CloudPlaylistSync.refreshMirrored(source: cloudSource.key, sourceName: cloudSource.name, items: cloudItems)
            }
        }
    }

    /// Shelf load through the shared list cache: paint instantly
    /// from cache, revalidate behind it, and share the request with
    /// the 「我的」 sections and header counts.
    @MainActor
    private func loadShelf() async {
        let started = Date()
        let cache = PlatformPlaylistListCache.shared
        let account: String
        switch platform {
        case .kg: account = PlaylistAccountFingerprint.cookie(platform: .kg, cookie: kugou.cookie)
        case .tx: account = PlaylistAccountFingerprint.cookie(platform: .tx, cookie: qqMusic.cookie)
        case .sd: account = PlaylistAccountFingerprint.qishui(userId: qishui.credential?.userId)
        default: account = "\(platform.rawValue):anon"
        }
        guard isLoggedIn else {
            // 退出登录后不能留着旧账号的歌单：点进去只会提示「登录已失效」。
            kugouLists = []
            qqLists = []
            qishuiLists = []
            return
        }
        if let entry = cache.entry(platform: platform, account: account) {
            applySummaries(entry.summaries)
            PlaylistLoadTiming.log(
                category: "我的页分区", message: "\(platformTitle)歌单货架缓存命中",
                detail: "歌单数：\(entry.summaries.count) · 缓存耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms · \(cache.isFresh(entry) ? "新鲜，跳过网络" : "已过期，后台刷新")")
            if cache.isFresh(entry) { return }
        }
        do {
            let networkStarted = Date()
            let summaries = try await cache.load(platform: platform, account: account) {
                try await fetchShelfSummaries()
            }
            guard !Task.isCancelled else { return }
            applySummaries(summaries)
            PlaylistLoadTiming.log(
                category: "我的页分区", message: "\(platformTitle)歌单货架已加载",
                detail: "歌单数：\(summaries.count) · 网络耗时：\(PlaylistLoadTiming.milliseconds(since: networkStarted))ms · 总耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms")
        } catch {
            // Keep any cached shelf on screen; an empty shelf simply
            // stays hidden, as before.
            PlaylistLoadTiming.warn(
                category: "我的页分区", message: "\(platformTitle)歌单货架读取失败",
                detail: error.localizedDescription)
        }
    }

    @MainActor
    private func fetchShelfSummaries() async throws -> [CachedPlaylistSummary] {
        switch platform {
        case .kg:
            guard let cookie = await kugou.cookieWithDevice() else { return [] }
            let lists = try await KugouAPI.shared.userPlaylists(cookie: cookie)
            return Self.unique(lists, by: \.id).map {
                CachedPlaylistSummary(id: $0.id, name: $0.name,
                                      coverURL: $0.coverURL, trackCount: $0.count)
            }
        case .tx:
            guard let cookie = qqMusic.cookie else { return [] }
            let lists = try await QQMusicAPI.shared.userPlaylists(cookie: cookie)
            return Self.unique(lists, by: \.id).map {
                CachedPlaylistSummary(id: $0.id, name: $0.name,
                                      coverURL: $0.coverURL, trackCount: $0.count)
            }
        case .sd:
            guard let credential = qishui.credential else { return [] }
            let lists = try await QishuiCatalogService.myPlaylists(credential: credential)
            return Self.unique(lists, by: \.id).map {
                CachedPlaylistSummary(id: $0.id, name: $0.name,
                                      coverURL: $0.coverURL, trackCount: $0.trackCount,
                                      ownerId: $0.ownerId, isLiked: $0.isLiked)
            }
        default:
            return []
        }
    }

    @MainActor
    private func applySummaries(_ summaries: [CachedPlaylistSummary]) {
        switch platform {
        case .kg:
            kugouLists = summaries.map {
                KugouAPI.CloudPlaylist(id: $0.id, name: $0.name, count: $0.trackCount, coverURL: $0.coverURL)
            }
        case .tx:
            qqLists = summaries.map {
                QQMusicAPI.AccountPlaylist(id: $0.id, name: $0.name, count: $0.trackCount, coverURL: $0.coverURL)
            }
        case .sd:
            qishuiLists = summaries.map {
                QishuiCatalogService.PlaylistSummary(
                    id: $0.id, ownerId: $0.ownerId, name: $0.name,
                    coverURL: $0.coverURL, trackCount: $0.trackCount,
                    author: nil, description: nil, isOwned: false, isLiked: $0.isLiked)
            }
        default:
            break
        }
    }

    /// Duplicate ids make lazy SwiftUI containers misbehave; keep the first of each.
    private static func unique<T>(_ items: [T], by key: KeyPath<T, String>) -> [T] {
        var seen = Set<String>()
        return items.filter { seen.insert($0[keyPath: key]).inserted }
    }

    private func qishuiCard(_ list: QishuiCatalogService.PlaylistSummary) -> some View {
        NavigationLink {
            AccountPlaylistTracksView(
                title: list.name,
                coverURL: list.coverURL?.resizedImageURL(1024),
                platformName: "汽水音乐",
                shareContent: OfficialShareLinkBuilder.playlistContent(
                    platform: .sd, id: list.id,
                    title: list.name,
                    coverURL: list.coverURL?.resizedImageURL(512)
                ),
                isLikedList: list.isLiked,
                cacheKey: "sd|\(PlaylistAccountFingerprint.qishui(userId: qishui.credential?.userId))|\(list.id)",
                progressiveLoad: { publish in
                    let credential = await MainActor.run { QishuiSessionStore.shared.credential }
                    return try await QishuiCatalogService.playlistDetail(
                        id: list.id, ownerId: list.ownerId, limit: 1000,
                        credential: credential
                    ) { page in
                        let batch = page.tracks
                        Task { @MainActor in publish(batch) }
                    }.tracks
                }
            ) {
                let credential = await MainActor.run { QishuiSessionStore.shared.credential }
                return try await QishuiCatalogService.playlistDetail(
                    id: list.id, ownerId: list.ownerId, limit: 1000,
                    credential: credential
                ).tracks
            }
            .libraryZoomDestination("playlist|sd|\(list.id)", in: zoomNamespace)
        } label: {
            CoverCardBody(coverURL: list.coverURL?.resizedImageURL(384),
                          title: list.name,
                          subtitle: nil,
                          zoomSourceID: "playlist|sd|\(list.id)")
        }
        .buttonStyle(.plain)
        .collectionContextMenu(.qishuiAccountPlaylist(list))
    }

    private func kugouCard(_ list: KugouAPI.CloudPlaylist) -> some View {
        NavigationLink {
            AccountPlaylistTracksView(
                title: list.name,
                coverURL: list.coverURL?.resizedImageURL(1024),
                platformName: "酷狗音乐",
                shareContent: OfficialShareLinkBuilder.playlistContent(
                    platform: .kg, id: list.shareSpecialID,
                    title: list.name,
                    coverURL: list.coverURL?.resizedImageURL(512)
                ),
                isLikedList: list.name.contains("我喜欢"),
                cacheKey: "kg|\(PlaylistAccountFingerprint.cookie(platform: .kg, cookie: kugou.cookie))|\(list.id)",
                progressiveLoad: { publish in
                    let cookie = await KugouSessionStore.shared.cookieWithDevice() ?? ""
                    let rows = try await KugouAPI.shared.cloudPlaylistSongs(
                        id: list.id, cookie: cookie
                    ) { accumulated in
                        let batch = accumulated.compactMap { AccountPlaylistsView.kugouTrack($0) }
                        Task { @MainActor in publish(batch) }
                    }
                    return rows.compactMap { AccountPlaylistsView.kugouTrack($0) }
                }
            ) {
                let cookie = await KugouSessionStore.shared.cookieWithDevice() ?? ""
                let rows = try await KugouAPI.shared.cloudPlaylistSongs(
                    id: list.id, cookie: cookie)
                return rows.compactMap { AccountPlaylistsView.kugouTrack($0) }
            }
            .libraryZoomDestination("playlist|kg|\(list.id)", in: zoomNamespace)
        } label: {
            CoverCardBody(coverURL: list.coverURL?.resizedImageURL(384),
                          title: list.name, subtitle: "\(list.count) 首",
                          zoomSourceID: "playlist|kg|\(list.id)")
        }
        .buttonStyle(.plain)
        .collectionContextMenu(.kugouAccountPlaylist(list))
    }

    private func qqCard(_ list: QQMusicAPI.AccountPlaylist) -> some View {
        NavigationLink {
            AccountPlaylistTracksView(
                title: list.name,
                coverURL: list.coverURL?.resizedImageURL(1024),
                platformName: "QQ 音乐",
                shareContent: OfficialShareLinkBuilder.playlistContent(
                    platform: .tx, id: list.id,
                    title: list.name,
                    coverURL: list.coverURL?.resizedImageURL(512)
                ),
                isLikedList: list.name.contains("我喜欢"),
                cacheKey: "tx|\(PlaylistAccountFingerprint.cookie(platform: .tx, cookie: qqMusic.cookie))|\(list.id)"
            ) {
                try await LXCatalogService.playlistDetail(source: .tx, id: list.id).tracks
            }
            .libraryZoomDestination("playlist|tx|\(list.id)", in: zoomNamespace)
        } label: {
            CoverCardBody(coverURL: list.coverURL?.resizedImageURL(384),
                          title: list.name, subtitle: "\(list.count) 首",
                          zoomSourceID: "playlist|tx|\(list.id)")
        }
        .buttonStyle(.plain)
        .collectionContextMenu(.qqAccountPlaylist(list))
    }
}#endif