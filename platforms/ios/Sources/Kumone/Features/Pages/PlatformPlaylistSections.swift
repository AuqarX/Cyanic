import SwiftUI

/// 平台歌单共享加载器（数据层）。
///
/// 原「我的」页的平台分区视图已并入资料库页：分区卡片行、全部歌单
/// 网格与新建歌单入口不再单独成视图，资料库直接消费这里的加载
/// 结果。本文件只保留与具体界面无关的共享逻辑——登录判定、账号
/// 缓存指纹、经 `PlatformPlaylistListCache` 合并的歌单列表加载、
/// 缓存直读与歌单详情页路由——以及各账号页面共用的平台标视图。
@MainActor
enum PlatformPlaylistLoader {

    // MARK: - Login & account scope

    static func isLoggedIn(_ platform: LXCatalogPlatform) -> Bool {
        switch platform {
        case .wy: return AccountStore.shared.isLoggedIn
        case .tx: return QQMusicSessionStore.shared.isLoggedIn
        case .kg: return KugouSessionStore.shared.isLoggedIn
        case .sd: return QishuiSessionStore.shared.isLoggedIn
        default: return false
        }
    }

    /// Account scope for playlist cache entries. A login or account
    /// switch changes the fingerprint, so cached lists from another
    /// account can never paint for the current one.
    static func accountFingerprint(_ platform: LXCatalogPlatform) -> String {
        switch platform {
        case .wy:
            return PlaylistAccountFingerprint.netease(
                uid: AccountStore.shared.profile?.userId)
        case .tx:
            return PlaylistAccountFingerprint.cookie(
                platform: .tx, cookie: QQMusicSessionStore.shared.cookie)
        case .kg:
            return PlaylistAccountFingerprint.cookie(
                platform: .kg, cookie: KugouSessionStore.shared.cookie)
        case .sd:
            return PlaylistAccountFingerprint.qishui(
                userId: QishuiSessionStore.shared.credential?.userId)
        default:
            return "\(platform.rawValue):anon"
        }
    }

    // MARK: - Loading

    /// Synchronous cache read for first paint: the cached summaries
    /// for the signed-in account, or nil when logged out or when no
    /// list has been cached yet.
    static func cachedSummaries(platform: LXCatalogPlatform) -> [CachedPlaylistSummary]? {
        guard isLoggedIn(platform) else { return nil }
        return PlatformPlaylistListCache.shared
            .entry(platform: platform, account: accountFingerprint(platform))?
            .summaries
    }

    /// Loads the platform's official playlist list through the
    /// coalescing cache: concurrent callers for the same platform +
    /// account share one network request, and the result is written
    /// back to the cache. Returns an empty list when logged out;
    /// throws when signed in but the credential needed for the
    /// request is missing, or when the official request fails.
    static func loadSummaries(platform: LXCatalogPlatform) async throws -> [CachedPlaylistSummary] {
        guard isLoggedIn(platform) else { return [] }
        return try await PlatformPlaylistListCache.shared.load(
            platform: platform, account: accountFingerprint(platform)
        ) {
            try await fetchSummaries(platform: platform)
        }
    }

    /// Official playlist list for the platform, normalised to cache
    /// summaries. Ordering and de-duplication match the previous
    /// section behaviour exactly.
    private static func fetchSummaries(platform: LXCatalogPlatform) async throws -> [CachedPlaylistSummary] {
        switch platform {
        case .wy:
            let account = AccountStore.shared
            guard let uid = account.profile?.userId else {
                throw LoadError.missingCredential
            }
            // One request for the list itself; AccountStore's full
            // refresh (liked ids, mirror sync) does not gate it.
            let lists = try await NeteaseAPI.userPlaylists(uid: uid)
            account.userPlaylists = lists
            return lists.map(summary(from:))
        case .tx:
            guard let cookie = QQMusicSessionStore.shared.cookie else {
                throw LoadError.missingCredential
            }
            let lists = try await QQMusicAPI.shared.userPlaylists(cookie: cookie)
            return unique(lists, by: \.id).map {
                CachedPlaylistSummary(id: $0.id, name: $0.name,
                                      coverURL: $0.coverURL, trackCount: $0.count)
            }
        case .kg:
            guard let cookie = await KugouSessionStore.shared.cookieWithDevice() else {
                throw LoadError.missingCredential
            }
            let lists = try await KugouAPI.shared.userPlaylists(cookie: cookie)
            return unique(lists, by: \.id).map {
                CachedPlaylistSummary(id: $0.id, name: $0.name,
                                      coverURL: $0.coverURL, trackCount: $0.count)
            }
        case .sd:
            guard let credential = QishuiSessionStore.shared.credential else {
                throw LoadError.missingCredential
            }
            let lists = try await QishuiCatalogService.myPlaylists(credential: credential)
            return unique(lists, by: \.id).map {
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

    private static func unique<T>(_ items: [T], by key: KeyPath<T, String>) -> [T] {
        var seen = Set<String>()
        return items.filter { seen.insert($0[keyPath: key]).inserted }
    }

    private enum LoadError: LocalizedError {
        case missingCredential

        var errorDescription: String? { "登录凭证缺失" }
    }

}

/// 账号歌单详情页（Destination.accountPlaylist 的目标）：
/// 按平台路由到与原视图型入口完全相同的页面构造——
/// 网易云走歌单详情、QQ 走账号歌单页（LX 取数）、酷狗/
/// 汽水走账号云歌单页（渐进加载）；macOS 无账号歌单页，
/// 回落 LX 歌单详情（与原视图型路由的 macOS 分支一致）。
/// 账号指纹在此解析，调用方只传路由。
struct AccountPlaylistDestinationView: View {
    let route: AccountPlaylistRoute

    var body: some View {
        switch route.platform {
        case .wy:
            PlaylistDetailView(playlistID: Int(route.id) ?? 0)
        case .tx:
            #if os(iOS)
            AccountPlaylistTracksView(
                title: route.name,
                coverURL: route.coverURL?.resizedImageURL(1024),
                platformName: "QQ 音乐",
                shareContent: OfficialShareLinkBuilder.playlistContent(
                    platform: .tx, id: route.id,
                    title: route.name,
                    coverURL: route.coverURL?.resizedImageURL(512)
                ),
                isLikedList: route.name.contains("我喜欢"),
                cacheKey: "tx|\(PlatformPlaylistLoader.accountFingerprint(.tx))|\(route.id)"
            ) {
                try await LXCatalogService.playlistDetail(source: .tx, id: route.id).tracks
            }
            #else
            LXPlaylistDetailView(source: .tx, playlistID: route.id)
            #endif
        case .kg:
            #if os(iOS)
            AccountPlaylistTracksView(
                title: route.name,
                coverURL: route.coverURL?.resizedImageURL(1024),
                platformName: "酷狗音乐",
                shareContent: route.shareID.isEmpty ? nil : OfficialShareLinkBuilder.playlistContent(
                    platform: .kg, id: route.shareID,
                    title: route.name,
                    coverURL: route.coverURL?.resizedImageURL(512)
                ),
                isLikedList: route.name.contains("我喜欢"),
                cacheKey: "kg|\(PlatformPlaylistLoader.accountFingerprint(.kg))|\(route.id)",
                progressiveLoad: { publish in
                    guard let cookie = await KugouSessionStore.shared.cookieWithDevice() else {
                        throw OfficialCollectionsService.ServiceError.message("请先登录酷狗音乐")
                    }
                    let rows = try await KugouAPI.shared.cloudPlaylistSongs(
                        id: route.id, cookie: cookie
                    ) { accumulated in
                        let batch = accumulated.compactMap { AccountPlaylistsView.kugouTrack($0) }
                        Task { @MainActor in publish(batch) }
                    }
                    return rows.compactMap { AccountPlaylistsView.kugouTrack($0) }
                }
            ) {
                guard let cookie = await KugouSessionStore.shared.cookieWithDevice() else {
                    throw OfficialCollectionsService.ServiceError.message("请先登录酷狗音乐")
                }
                let rows = try await KugouAPI.shared.cloudPlaylistSongs(
                    id: route.id, cookie: cookie)
                return rows.compactMap { AccountPlaylistsView.kugouTrack($0) }
            }
            #else
            LXPlaylistDetailView(source: .kg, playlistID: route.id)
            #endif
        case .sd:
            #if os(iOS)
            AccountPlaylistTracksView(
                title: route.name,
                coverURL: route.coverURL?.resizedImageURL(1024),
                platformName: "汽水音乐",
                shareContent: OfficialShareLinkBuilder.playlistContent(
                    platform: .sd, id: route.id,
                    title: route.name,
                    coverURL: route.coverURL?.resizedImageURL(512)
                ),
                isLikedList: route.isLiked,
                cacheKey: "sd|\(PlatformPlaylistLoader.accountFingerprint(.sd))|\(route.id)",
                progressiveLoad: { publish in
                    let credential = await MainActor.run { QishuiSessionStore.shared.credential }
                    return try await QishuiCatalogService.playlistDetail(
                        id: route.id, ownerId: route.ownerId, limit: 1000,
                        credential: credential
                    ) { page in
                        let batch = page.tracks
                        Task { @MainActor in publish(batch) }
                    }.tracks
                }
            ) {
                let credential = await MainActor.run { QishuiSessionStore.shared.credential }
                return try await QishuiCatalogService.playlistDetail(
                    id: route.id, ownerId: route.ownerId, limit: 1000,
                    credential: credential
                ).tracks
            }
            #else
            LXPlaylistDetailView(source: .sd, playlistID: route.id)
            #endif
        default:
            EmptyStateView(icon: "music.note.list", title: "暂无歌单")
        }
    }
}

// MARK: - Platform section glyph

/// 平台标：直接画在页面背景上，不套玻璃容器，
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

