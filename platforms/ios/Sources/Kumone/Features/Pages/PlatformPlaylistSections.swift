#if os(iOS)
import SwiftUI

/// 「我的」页平台分区歌单：每个已登录平台一区，纵向堆叠。
/// 区头 = 平台标（直接画、无玻璃容器，页面主墨色）+ 平台名 +
/// 红色箭头 + 歌单数，右侧「收起/展开」胶囊与「+」
/// （仅支持新建歌单的平台）。
/// 区内横向滑动大封面歌单卡，点卡进歌单详情页。
/// 未登录平台整区不出现；只要平台已登录就列出其分区，
/// 与当前平台是哪一个无关（平台切换入口在发现/推荐页）。
struct PlatformPlaylistSection: View {
    let platform: LXCatalogPlatform

    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore
    @ObservedObject private var qishui = QishuiSessionStore.shared

    @State private var items: [ProfilePlaylistItem] = []
    @State private var isLoading = true
    @State private var loadFailed = false
    @State private var reloadNonce = 0
    /// Last summaries applied to `items`; revalidations that return
    /// identical data skip the rebuild so the card row never flickers
    /// or loses its scroll position.
    @State private var appliedSummaries: [CachedPlaylistSummary] = []
    @State private var loadGeneration = 0
    @State private var seenReloadNonce = 0
    @State private var collapsed = false
    @State private var showAll = false
    @State private var showCreate = false
    @State private var newPlaylistName = ""

    private var isLoggedIn: Bool {
        switch platform {
        case .wy: return account.isLoggedIn
        case .tx: return qqMusic.isLoggedIn
        case .kg: return kugou.isLoggedIn
        case .sd: return qishui.isLoggedIn
        default: return false
        }
    }

    private var title: String {
        switch platform {
        case .wy: return "网易云音乐"
        case .tx: return "QQ音乐"
        case .kg: return "酷狗音乐"
        case .sd: return "汽水音乐"
        default: return platform.displayName
        }
    }

    /// 只有网易云有现成的新建歌单接口，其余平台不显示「+」。
    private var supportsCreate: Bool { platform == .wy }

    /// Reload trigger. The section's own login flag is part of the
    /// key: a store flipping `isLoggedIn` after its async profile
    /// refresh must restart the load even when it does not bump its
    /// session revision (Kugou's success path did not), otherwise the
    /// pre-login load (guarded out, `isLoading` already false) is the
    /// last one that ever runs.
    private var loadKey: String {
        // Only this section's own platform state restarts its load;
        // another platform's profile refresh used to restart all
        // four sections.
        let ownState: String
        switch platform {
        case .wy: ownState = "wy-\(account.isLoggedIn)-\(account.profile?.userId ?? 0)"
        case .tx: ownState = "tx-\(qqMusic.isLoggedIn)-\(qqMusic.sessionRevision)"
        case .kg: ownState = "kg-\(kugou.isLoggedIn)-\(kugou.sessionRevision)"
        case .sd: ownState = "sd-\(qishui.isLoggedIn)-\(qishui.sessionRevision)"
        default: ownState = platform.rawValue
        }
        return "\(ownState)-\(reloadNonce)"
    }

    var body: some View {
        Group {
            // A logged-in platform always gets its section. Load
            // failures and empty libraries render as in-section
            // states, never as a missing section: disappearance is
            // reserved for logged-out platforms.
            if isLoggedIn {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    if !collapsed {
                        if isLoading, items.isEmpty {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在读取歌单…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(height: 44)
                        } else if loadFailed, items.isEmpty {
                            Button { reloadNonce &+= 1 } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.caption.weight(.semibold))
                                    Text("歌单读取失败，点击重试")
                                        .font(.caption)
                                }
                                .foregroundStyle(.secondary)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .frame(height: 44)
                            .accessibilityLabel("\(title)歌单读取失败，点击重试")
                        } else if items.isEmpty {
                            Text("暂无歌单")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(height: 44)
                        } else {
                            cardRow
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(.spring(response: 0.4, dampingFraction: 0.88), value: collapsed)
            }
        }
        .task(id: loadKey) { await load() }
        .navigationDestination(isPresented: $showAll) {
            ProfilePlaylistAllView(title: "\(title)歌单", items: items)
        }
        .alert("新建歌单", isPresented: $showCreate) {
            TextField("歌单名称", text: $newPlaylistName)
            Button("取消", role: .cancel) { newPlaylistName = "" }
            Button("创建") { createPlaylist() }
        }
    }

    /// 卡片定宽 150pt（约屏宽 42%），所有尺寸钉死，
    /// 图片固有尺寸不参与布局（歌手页错位事故教训）。
    private var cardWidth: CGFloat { 150 }

    // MARK: - Header

    private var headerCountText: String {
        if isLoading, items.isEmpty { return "读取中" }
        if loadFailed, items.isEmpty { return "读取失败" }
        return "\(items.count) 个歌单"
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button { showAll = true } label: {
                HStack(spacing: 10) {
                    PlatformSectionGlyph(platform: platform)
                        .frame(width: 28, height: 28)
                    Text(title)
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Theme.accent)
                    Text(headerCountText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title)，\(items.count) 个歌单，查看全部")

            Spacer(minLength: 8)

            collapseButton
            if supportsCreate {
                createButton
            }
        }
        .frame(height: 44)
    }

    private var collapseButton: some View {
        Button {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.88)) {
                collapsed.toggle()
            }
        } label: {
            Text(collapsed ? "展开" : "收起")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .frame(height: 32)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .artistGlass(interactive: true, in: Capsule())
        .accessibilityLabel(collapsed ? "展开\(title)歌单" : "收起\(title)歌单")
    }

    private var createButton: some View {
        Button { showCreate = true } label: {
            Image(systemName: "plus")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 32, height: 32)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .artistGlass(interactive: true, in: Circle())
        .accessibilityLabel("新建\(title)歌单")
    }

    // MARK: - Cards

    private var cardRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 14) {
                ForEach(items) { item in
                    ProfilePlaylistCard(item: item, width: cardWidth)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
        // 横滑只在卡片行内，并向两侧出血到屏幕边，下一张卡露边。
        .padding(.horizontal, -16)
        .frame(height: cardWidth + 64)
    }

    // MARK: - Data

    /// Account scope for this section's cache entries. A login or
    /// account switch changes the fingerprint, so cached lists from
    /// another account can never paint here.
    private var accountFingerprint: String {
        switch platform {
        case .wy: return PlaylistAccountFingerprint.netease(uid: account.profile?.userId)
        case .tx: return PlaylistAccountFingerprint.cookie(platform: .tx, cookie: qqMusic.cookie)
        case .kg: return PlaylistAccountFingerprint.cookie(platform: .kg, cookie: kugou.cookie)
        case .sd: return PlaylistAccountFingerprint.qishui(userId: qishui.credential?.userId)
        default: return "\(platform.rawValue):anon"
        }
    }

    /// Stale-while-revalidate section load:
    /// 1. a cached list paints instantly (no spinner, no layout jump);
    /// 2. a fresh cache skips the network entirely;
    /// 3. otherwise the official list loads through the coalescing
    ///    cache (the header counts share the same request) and swaps
    ///    in only when it actually changed;
    /// 4. a failed revalidation keeps the cached list on screen —
    ///    the retry row is reserved for "nothing to show yet".
    /// Each platform section loads independently, so one platform's
    /// failure never blocks the others.
    @MainActor
    private func load() async {
        loadGeneration &+= 1
        let generation = loadGeneration
        let force = reloadNonce != seenReloadNonce
        seenReloadNonce = reloadNonce
        guard isLoggedIn else {
            items = []
            appliedSummaries = []
            loadFailed = false
            isLoading = false
            return
        }
        let started = Date()
        let accountKey = accountFingerprint
        let cache = PlatformPlaylistListCache.shared

        if let entry = cache.entry(platform: platform, account: accountKey) {
            applySummaries(entry.summaries)
            isLoading = false
            loadFailed = false
            PlaylistLoadTiming.log(
                category: "我的页分区", message: "\(title)分区缓存命中",
                detail: "歌单数：\(entry.summaries.count) · 缓存耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms · \(cache.isFresh(entry) ? "新鲜，跳过网络" : "已过期，后台刷新")")
            if cache.isFresh(entry), !force { return }
        } else if platform == .wy, !account.userPlaylists.isEmpty {
            // NetEase lists already live in AccountStore; paint from
            // there on the very first entry before the list cache warms.
            applySummaries(account.userPlaylists.map(Self.summary(from:)))
            isLoading = false
            PlaylistLoadTiming.log(
                category: "我的页分区", message: "\(title)分区缓存命中",
                detail: "歌单数：\(account.userPlaylists.count) · 缓存耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms · 来源：账号库，后台刷新")
        } else {
            isLoading = items.isEmpty
        }

        do {
            let networkStarted = Date()
            let summaries = try await cache.load(platform: platform, account: accountKey) {
                try await fetchSummaries()
            }
            guard generation == loadGeneration, !Task.isCancelled else { return }
            applySummaries(summaries)
            loadFailed = false
            isLoading = false
            PlaylistLoadTiming.log(
                category: "我的页分区", message: "\(title)分区已加载",
                detail: "歌单数：\(summaries.count) · 网络耗时：\(PlaylistLoadTiming.milliseconds(since: networkStarted))ms · 总耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms")
            PlaylistCoverPrefetcher.prefetch(
                summaries.compactMap { $0.coverURL?.resizedImageURL(384) })
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            isLoading = false
            if items.isEmpty {
                loadFailed = true
                PlaylistLoadTiming.warn(
                    category: "我的页分区", message: "\(title)分区读取失败",
                    detail: error.localizedDescription)
            } else {
                loadFailed = false
                PlaylistLoadTiming.warn(
                    category: "我的页分区", message: "\(title)分区后台刷新失败，保留缓存",
                    detail: error.localizedDescription)
            }
        }
    }

    /// Official playlist list for this platform, normalised to cache
    /// summaries. Ordering and de-duplication match the previous
    /// section behaviour exactly.
    @MainActor
    private func fetchSummaries() async throws -> [CachedPlaylistSummary] {
        switch platform {
        case .wy:
            guard let uid = account.profile?.userId else {
                throw SectionLoadError.missingCredential
            }
            // One request for the list itself; AccountStore's full
            // refresh (liked ids, mirror sync) no longer gates it.
            let lists = try await NeteaseAPI.userPlaylists(uid: uid)
            account.userPlaylists = lists
            return lists.map(Self.summary(from:))
        case .tx:
            guard let cookie = qqMusic.cookie else {
                throw SectionLoadError.missingCredential
            }
            let lists = try await QQMusicAPI.shared.userPlaylists(cookie: cookie)
            return Self.unique(lists, by: \.id).map {
                CachedPlaylistSummary(id: $0.id, name: $0.name,
                                      coverURL: $0.coverURL, trackCount: $0.count)
            }
        case .kg:
            guard let cookie = await kugou.cookieWithDevice() else {
                throw SectionLoadError.missingCredential
            }
            let lists = try await KugouAPI.shared.userPlaylists(cookie: cookie)
            return Self.unique(lists, by: \.id).map {
                CachedPlaylistSummary(id: $0.id, name: $0.name,
                                      coverURL: $0.coverURL, trackCount: $0.count)
            }
        case .sd:
            guard let credential = qishui.credential else {
                throw SectionLoadError.missingCredential
            }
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

    private static func summary(from playlist: PlaylistSummary) -> CachedPlaylistSummary {
        CachedPlaylistSummary(id: String(playlist.id), name: playlist.name,
                              coverURL: playlist.coverURL,
                              trackCount: playlist.trackCount)
    }

    /// Rebuilds card items only when the summaries actually changed,
    /// so a no-op revalidation leaves the row (and its scroll
    /// position) untouched.
    @MainActor
    private func applySummaries(_ summaries: [CachedPlaylistSummary]) {
        guard summaries != appliedSummaries else { return }
        appliedSummaries = summaries
        let sectionPlatform = platform
        let account = accountFingerprint
        items = summaries.map { summary in
            ProfilePlaylistItem(
                id: "\(sectionPlatform.rawValue)-\(summary.id)",
                name: summary.name,
                coverURL: summary.coverURL,
                trackCount: summary.trackCount
            ) {
                AnyView(Self.destination(
                    platform: sectionPlatform, summary: summary, account: account))
            }
        }
    }

    @MainActor
    private static func destination(platform: LXCatalogPlatform,
                                    summary: CachedPlaylistSummary,
                                    account: String) -> some View {
        Group {
            switch platform {
            case .wy:
                PlaylistDetailView(playlistID: Int(summary.id) ?? 0)
            case .tx:
                LXPlaylistDetailView(source: .tx, playlistID: summary.id)
            case .kg:
                AccountPlaylistTracksView(
                    title: summary.name,
                    coverURL: summary.coverURL?.resizedImageURL(1024),
                    platformName: "酷狗音乐",
                    isLikedList: summary.name.contains("我喜欢"),
                    cacheKey: "kg|\(account)|\(summary.id)",
                    progressiveLoad: { publish in
                        let cookie = await KugouSessionStore.shared.cookieWithDevice() ?? ""
                        let rows = try await KugouAPI.shared.cloudPlaylistSongs(
                            id: summary.id, cookie: cookie
                        ) { accumulated in
                            let batch = accumulated.compactMap { AccountPlaylistsView.kugouTrack($0) }
                            Task { @MainActor in publish(batch) }
                        }
                        return rows.compactMap { AccountPlaylistsView.kugouTrack($0) }
                    }
                ) {
                    let cookie = await KugouSessionStore.shared.cookieWithDevice() ?? ""
                    let rows = try await KugouAPI.shared.cloudPlaylistSongs(
                        id: summary.id, cookie: cookie)
                    return rows.compactMap { AccountPlaylistsView.kugouTrack($0) }
                }
            case .sd:
                AccountPlaylistTracksView(
                    title: summary.name,
                    coverURL: summary.coverURL?.resizedImageURL(1024),
                    platformName: "汽水音乐",
                    isLikedList: summary.isLiked,
                    cacheKey: "sd|\(account)|\(summary.id)",
                    progressiveLoad: { publish in
                        let credential = await MainActor.run { QishuiSessionStore.shared.credential }
                        return try await QishuiCatalogService.playlistDetail(
                            id: summary.id, ownerId: summary.ownerId, limit: 1000,
                            credential: credential
                        ) { page in
                            let batch = page.tracks
                            Task { @MainActor in publish(batch) }
                        }.tracks
                    }
                ) {
                    let credential = await MainActor.run { QishuiSessionStore.shared.credential }
                    return try await QishuiCatalogService.playlistDetail(
                        id: summary.id, ownerId: summary.ownerId, limit: 1000,
                        credential: credential
                    ).tracks
                }
            default:
                EmptyStateView(icon: "music.note.list", title: "暂无歌单")
            }
        }
    }

    private enum SectionLoadError: LocalizedError {
        case missingCredential

        var errorDescription: String? { "登录凭证缺失" }
    }

    private func createPlaylist() {
        let name = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
        newPlaylistName = ""
        guard !name.isEmpty else { return }
        Task {
            do {
                try await NeteaseAPI.createPlaylist(name: name, isPrivate: false)
                await account.refreshLibrary()
                // The refreshed account library is authoritative and
                // newer than the section cache; publish it directly
                // instead of letting a fresh cache entry hide the
                // just-created playlist until the TTL expires.
                let summaries = account.userPlaylists.map(Self.summary(from:))
                PlatformPlaylistListCache.shared.save(
                    summaries, platform: .wy, account: accountFingerprint)
                applySummaries(summaries)
                ToastCenter.shared.show("歌单已创建")
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private static func unique<T>(_ items: [T], by key: KeyPath<T, String>) -> [T] {
        var seen = Set<String>()
        return items.filter { seen.insert($0[keyPath: key]).inserted }
    }
}

// MARK: - Item & card

struct ProfilePlaylistItem: Identifiable {
    let id: String
    let name: String
    let coverURL: String?
    let trackCount: Int
    let destination: () -> AnyView
}

private struct ProfilePlaylistCard: View {
    let item: ProfilePlaylistItem
    let width: CGFloat

    var body: some View {
        NavigationLink {
            item.destination()
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                CachedAsyncImage(url: item.coverURL?.resizedImageURL(384)) {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(.secondary.opacity(0.18))
                        .overlay {
                            Image(systemName: "music.note.list")
                                .foregroundStyle(.secondary)
                        }
                }
                .frame(width: width, height: width)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                Text(item.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(width: width, height: 36, alignment: .topLeading)
                Text(item.trackCount > 0 ? "\(item.trackCount) 首歌曲" : "歌单")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: width, alignment: .leading)
            }
            .frame(width: width, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(item.name)，\(item.trackCount) 首歌曲")
    }
}

/// 区头箭头点开的全部歌单网格页。
private struct ProfilePlaylistAllView: View {
    let title: String
    let items: [ProfilePlaylistItem]

    var body: some View {
        ScrollView {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 150), spacing: 16, alignment: .top)],
                spacing: 20
            ) {
                ForEach(items) { item in
                    ProfilePlaylistCard(item: item, width: 150)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            PlayerClearanceSpacer()
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Platform section glyph

/// 区头平台标：直接画在页面背景上，不套玻璃容器，
/// 与平台切换按钮、菜单共用同一套线条图标，按页面主墨色
/// 渲染（浅色模式黑、深色模式白，Color.primary），
/// 所有平台一致、两种模式都看得清。
struct PlatformSectionGlyph: View {
    let platform: LXCatalogPlatform

    var body: some View {
        PlatformGlyph(platform: platform, size: 28)
            .foregroundStyle(.primary)
            .accessibilityHidden(true)
    }
}
#endif
