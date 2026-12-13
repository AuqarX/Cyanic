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
                        VStack(alignment: .leading, spacing: 4) {
                            Text(playlist.name).font(.body.weight(.semibold)).lineLimit(1)
                            Text("\(playlist.trackCount) 首").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("网易云歌单")
        .navigationBarTitleDisplayMode(.inline)
        .task { if account.isLoggedIn { await account.refreshLibrary() } }
        .refreshable { if account.isLoggedIn { await account.refreshLibrary() } }
    }
}

/// Playlists of the signed-in Kugou and QQ Music accounts.
struct AccountPlaylistsView: View {
    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore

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
                                isLikedList: list.name.contains("我喜欢")
                            ) {
                                let rows = try await KugouAPI.shared.cloudPlaylistSongs(
                                    id: list.id, cookie: kugou.cookie ?? "")
                                return rows.compactMap { Self.kugouTrack($0) }
                            }
                        } label: {
                            row(name: list.name, count: list.count, cover: list.coverURL)
                        }
                    }
                } header: {
                    HStack(spacing: 8) {
                        BrandIconView(name: "BrandKugou").frame(width: 20, height: 20)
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
                                isLikedList: list.name.contains("我喜欢")
                            ) {
                                try await LXCatalogService.playlistDetail(source: .tx, id: list.id).tracks
                            }
                        } label: {
                            row(name: list.name, count: list.count, cover: list.coverURL)
                        }
                    }
                } header: {
                    HStack(spacing: 8) {
                        BrandIconView(name: "BrandQQ").frame(width: 20, height: 20)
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

    private func row(name: String, count: Int, cover: String?) -> some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: cover?.resizedImageURL(160), animated: false) {
                Color.secondary.opacity(0.15)
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.body.weight(.semibold)).lineLimit(1)
                if count > 0 {
                    Text("\(count) 首").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    @MainActor
    private func load() async {
        isLoading = true
        defer { isLoading = false }
        if kugou.isLoggedIn, let cookie = await kugou.cookieWithDevice() {
            do {
                kugouLists = try await KugouAPI.shared.userPlaylists(cookie: cookie)
                kugouError = kugouLists.isEmpty ? "没有读取到歌单，详情见 设置 → 诊断日志" : nil
            } catch {
                kugouError = "酷狗歌单读取失败：\(error.localizedDescription)"
                DiagnosticLogStore.shared.append(level: .error, category: "Kugou", message: "云歌单读取失败", detail: "\(error)")
            }
        }
        if qqMusic.isLoggedIn, let cookie = qqMusic.cookie {
            do {
                qqLists = try await QQMusicAPI.shared.userPlaylists(cookie: cookie)
                qqError = qqLists.isEmpty ? "没有读取到歌单，详情见 设置 → 诊断日志" : nil
            } catch {
                qqError = "QQ 音乐歌单读取失败：\(error.localizedDescription)"
                DiagnosticLogStore.shared.append(level: .error, category: "QQ 音乐", message: "账号歌单读取失败", detail: "\(error)")
            }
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
    /// 官方「我喜欢」歌单：背景与 Hero 改用第一首歌曲封面
    /// （无封面回退红心渐变），不使用歌单自带封面。
    var isLikedList = false
    let load: () async throws -> [Track]

    @EnvironmentObject private var player: PlayerService
    @Environment(\.dismiss) private var dismiss

    @State private var tracks: [Track] = []
    @State private var filter = ""
    @State private var isLoading = true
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
                    VStack(alignment: .leading, spacing: 22) {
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
                            isPlayEnabled: !filteredTracks.isEmpty,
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

                ArtistTopBar(
                    searchQuery: $filter,
                    searchExpanded: $searchExpanded,
                    pageWidth: geometry.size.width,
                    showsActions: true,
                    shareText: platformName.map { "\(title) - \($0)" } ?? title,
                    menuItems: menuItems,
                    onBack: { dismiss() },
                    searchPlaceholder: "在歌单中搜索",
                    searchAccessibilityLabel: "搜索歌单内歌曲",
                    shareAccessibilityLabel: "分享歌单",
                    shareCopiedToast: "歌单信息已复制"
                )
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
        .playlistChainEntry()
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
                    Task { await reload() }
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
                    style: .playlist,
                    source: .none,
                    showsSummary: false,
                    showsBatchDownload: false
                )
                .padding(.horizontal, 6)
            }
        }
    }

    // MARK: - Actions

    private func playAll(shuffled: Bool) {
        guard !filteredTracks.isEmpty else {
            ToastCenter.shared.show(String(localized: "暂无可播放歌曲"))
            return
        }
        player.play(tracks: shuffled ? filteredTracks.shuffled() : filteredTracks, source: .none)
    }

    private func batchDownload() {
        if filteredTracks.isEmpty {
            ToastCenter.shared.show(String(localized: "暂无可下载歌曲"))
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
                Task { await reload() }
            }
        ]
    }

    @MainActor
    private func reload() async {
        isLoading = true
        do {
            tracks = try await load()
            errorMessage = tracks.isEmpty ? "这个歌单暂时读取不到歌曲" : nil
        } catch {
            errorMessage = "读取失败：\(error.localizedDescription)"
        }
        isLoading = false
    }
}

/// "我的歌单" shelf shown at the top of a platform's own home page (Kugou / QQ Music / Qishui).
struct PlatformAccountPlaylists: View {
    let platform: LXCatalogPlatform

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
            .navigationTitle("\(platformTitle)歌单")
            .navigationBarTitleDisplayMode(.inline)
        }
        .task(id: "\(platform.rawValue)-\(kugou.sessionRevision)-\(qqMusic.sessionRevision)-\(qishui.sessionRevision)") {
            if platform == .kg, kugou.isLoggedIn, let cookie = await kugou.cookieWithDevice() {
                kugouLists = Self.unique((try? await KugouAPI.shared.userPlaylists(cookie: cookie)) ?? [], by: \.id)
            } else if platform == .tx, qqMusic.isLoggedIn, let cookie = qqMusic.cookie {
                qqLists = Self.unique((try? await QQMusicAPI.shared.userPlaylists(cookie: cookie)) ?? [], by: \.id)
            } else if platform == .sd {
                if qishui.isLoggedIn, let credential = qishui.credential {
                    qishuiLists = Self.unique(
                        (try? await QishuiCatalogService.myPlaylists(credential: credential)) ?? [],
                        by: \.id)
                } else {
                    // 退出登录后不能留着旧账号的歌单：点进去只会提示「登录已失效」。
                    qishuiLists = []
                }
            }
            // Keep playlists the user already added up to date every time the page opens.
            if platform != .sd {
                await CloudPlaylistSync.refreshMirrored(source: cloudSource.key, sourceName: cloudSource.name, items: cloudItems)
            }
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
                isLikedList: list.isLiked
            ) {
                let credential = await MainActor.run { QishuiSessionStore.shared.credential }
                return try await QishuiCatalogService.playlistDetail(
                    id: list.id, ownerId: list.ownerId, limit: 1000,
                    credential: credential
                ).tracks
            }
        } label: {
            CoverCardBody(coverURL: list.coverURL?.resizedImageURL(384),
                          title: list.name,
                          subtitle: nil)
        }
        .buttonStyle(.plain)
    }

    private func kugouCard(_ list: KugouAPI.CloudPlaylist) -> some View {
        NavigationLink {
            AccountPlaylistTracksView(
                title: list.name,
                coverURL: list.coverURL?.resizedImageURL(1024),
                platformName: "酷狗音乐",
                isLikedList: list.name.contains("我喜欢")
            ) {
                let rows = try await KugouAPI.shared.cloudPlaylistSongs(
                    id: list.id, cookie: kugou.cookie ?? "")
                return rows.compactMap { AccountPlaylistsView.kugouTrack($0) }
            }
        } label: {
            CoverCardBody(coverURL: list.coverURL?.resizedImageURL(384),
                          title: list.name, subtitle: "\(list.count) 首")
        }
        .buttonStyle(.plain)
    }

    private func qqCard(_ list: QQMusicAPI.AccountPlaylist) -> some View {
        NavigationLink {
            AccountPlaylistTracksView(
                title: list.name,
                coverURL: list.coverURL?.resizedImageURL(1024),
                platformName: "QQ 音乐",
                isLikedList: list.name.contains("我喜欢")
            ) {
                try await LXCatalogService.playlistDetail(source: .tx, id: list.id).tracks
            }
        } label: {
            CoverCardBody(coverURL: list.coverURL?.resizedImageURL(384),
                          title: list.name, subtitle: "\(list.count) 首")
        }
        .buttonStyle(.plain)
    }
}#endif