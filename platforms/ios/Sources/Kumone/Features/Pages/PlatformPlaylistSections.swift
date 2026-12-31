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
        case .qs: return OfficialCollectionsService.isLoggedIn(.qs)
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
        case .qs:
            let uid = PluginManager.shared.platform(for: .qishui)?.sessionProfile?.userId
            return "qs:\(uid.map(String.init) ?? "anon")"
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
        let summaries = try await PlatformPlaylistListCache.shared.load(
            platform: platform, account: accountFingerprint(platform)
        ) {
            try await fetchSummaries(platform: platform)
        }
        DiagnosticLogStore.shared.append(level: .info, category: "资料库",
            message: "\(platform.displayName)云端歌单已加载",
            detail: "count=\(summaries.count)", runCategory: .network)
        return summaries
    }

    /// Official playlist list for the platform, normalised to cache
    /// summaries. Ordering and de-duplication match the previous
    /// section behaviour exactly.
    private static func fetchSummaries(platform: LXCatalogPlatform) async throws -> [CachedPlaylistSummary] {
        switch platform {
        case .wy:
            // 阶段4 插件单路：插件 userPlaylists 回全量
            // （含订阅歌单与 subscribed 标记）；回写
            // AccountStore.userPlaylists 保持新鲜度
            // （「我的」歌单格计数与收藏判定依赖）。
            // One request for the list itself; AccountStore's full
            // refresh (liked ids, mirror sync) does not gate it.
            guard let plugin = PluginManager.shared.platform(for: .netease),
                  plugin.hasSession else {
                throw LoadError.missingCredential
            }
            let lists = try await plugin.userPlaylists()
            AccountStore.shared.userPlaylists = lists
            // Same id de-duplication as the tx leg: a plugin
            // repeating an id must not duplicate ForEach rows.
            return unique(lists.map(summary(from:)), by: \.id)
        case .tx, .qs:
            // 经收藏门面的插件账号歌单（自建歌单口径，
            // bridge id 已映射回原生 id）；无会话由
            // 门面抛错上抛，落调用方失败态。
            let lists = try await OfficialCollectionsService.accountPlaylists(platform: platform)
            return unique(lists, by: \.id).map {
                CachedPlaylistSummary(id: $0.id, name: $0.name,
                                      coverURL: $0.coverURL, trackCount: $0.trackCount)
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

        var errorDescription: String? { "账号插件未启用或登录已失效" }
    }

}

/// 账号歌单详情页（Destination.accountPlaylist 的目标）：
/// 按平台路由到与原视图型入口完全相同的页面构造——
/// 网易云走歌单详情、QQ 走账号歌单页（LX 取数）；macOS 无账号歌单页，
/// 回落 LX 歌单详情（与原视图型路由的 macOS 分支一致）。
/// 账号指纹在此解析，调用方只传路由。
struct AccountPlaylistDestinationView: View {
    let route: AccountPlaylistRoute

    var body: some View {
        switch route.platform {
        case .wy:
            PlaylistDetailView(playlistID: Int(route.id) ?? 0)
        case .qs:
            LXPlaylistDetailView(source: .qs, playlistID: route.id)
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

