import SwiftUI
import Observation

/// 搜索耗时诊断（#97）：每平台记录「发出→单曲首屏→
/// 综合全部完成」毫秒数，进 App 日志供真机日志核对
/// 提速效果（定性验收，不编造数字）。
enum SearchTimingLog {
    static func log(platform: LXCatalogPlatform, keyword: String,
                    phase: String, startedAt: ContinuousClock.Instant) {
        let elapsed = startedAt.duration(to: ContinuousClock.now)
        let ms = SearchRequestLog.milliseconds(elapsed)
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: .info, category: "搜索", message: "搜索耗时",
                detail: "platform=\(platform.rawValue) keyword=\(keyword) phase=\(phase) elapsed=\(ms)ms", runCategory: .interface)
        }
    }
}
#if os(iOS)
import UIKit
#endif

// 搜索页（2026-12-15 整页重写）：查询只有 SearchView
// 的 searchText 一份状态，模型只做数据层（405 治理、
// 缓存、在途合并、热搜链保留）。iOS tab 根页自 fix220
// 起用页内搜索条头部区（标题下搜索条、激活形变、
// 平台分段条），系统 .searchable 只保留给 macOS tab
// 根页；push/盖层形态用顶部自绘条。旧补丁层（呈现
// 切换、焦点一次性消费、背景锚点挂载、双源查询同步、
// 侧滑返回快照+形变副本）已全部删除。

@MainActor
@Observable
final class SearchHistoryStore {
    static let shared = SearchHistoryStore()

    private(set) var entries: [String]

    @ObservationIgnored private let key = "moumusic.searchHistory.v1"
    @ObservationIgnored private let limit = 12

    private init() {
        entries = UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    func add(_ value: String) {
        let query = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        entries.removeAll { $0.localizedCaseInsensitiveCompare(query) == .orderedSame }
        entries.insert(query, at: 0)
        entries = Array(entries.prefix(limit))
        UserDefaults.standard.set(entries, forKey: key)
    }

    func remove(_ value: String) {
        entries.removeAll { $0 == value }
        UserDefaults.standard.set(entries, forKey: key)
    }

    func clear() {
        entries.removeAll()
        UserDefaults.standard.removeObject(forKey: key)
    }
}

/// 「最近搜索」小卡片的结构化条目：记录在搜索结果里
/// 点播的单曲、点开的歌手/歌单/专辑详情页（2026-12-28
/// 改版：原历史词条胶囊改为一排可横滑小卡片）。
struct RecentSearchItem: Codable, Hashable, Identifiable {
    enum Kind: String, Codable {
        case track, artist, playlist, album

        var label: String {
            switch self {
            case .track: return "歌曲"
            case .artist: return "歌手"
            case .playlist: return "歌单"
            case .album: return "专辑"
            }
        }
    }

    let id: String
    let kind: Kind
    var title: String
    /// 封面/头像原始 URL（卡片显示与重建 Destination 共用）。
    var artworkURL: String?
    /// 来源平台 rawValue（LXCatalogPlatform）。
    var platform: String
    /// 单曲快照（Track 已 Codable）。
    var track: Track?
    /// 网易云数字 ID（歌手/专辑）。
    var neteaseID: Int?
    /// 平台原生字符串 ID：歌单 id、LX 歌手 providerID、
    /// LX 专辑 sourceID。
    var providerID: String?
    /// 专辑的歌手名。
    var artistName: String?

    /// 重建详情页导航目标（单曲卡片直接播放，无 Destination）。
    var destination: Destination? {
        let source = LXCatalogPlatform(rawValue: platform) ?? .wy
        switch kind {
        case .track:
            return nil
        case .artist:
            if let neteaseID {
                return .artist(neteaseID, seedName: title,
                               seedAvatarURL: artworkURL?.resizedImageURL(512))
            }
            return .lxArtist(source: source, name: title,
                             avatarURL: artworkURL, artistID: providerID)
        case .playlist:
            guard let playlistID = providerID, !playlistID.isEmpty else { return nil }
            return .lxPlaylist(source: source, id: playlistID)
        case .album:
            if let neteaseID { return .album(neteaseID) }
            return .lxAlbum(source: source, id: providerID, name: title,
                            artistName: artistName ?? "", coverURL: artworkURL)
        }
    }
}

@MainActor
@Observable
final class RecentSearchStore {
    static let shared = RecentSearchStore()

    private(set) var items: [RecentSearchItem]

    private static let storeKey = "moumusic.recentSearchItems.v1"
    @ObservationIgnored private let limit = 12

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.storeKey),
           let decoded = try? JSONDecoder().decode([RecentSearchItem].self, from: data) {
            items = decoded
        } else {
            items = []
        }
    }

    /// 同类型同 ID 去重顶置，保留最近 12 条。
    func record(_ item: RecentSearchItem) {
        var next = items.filter { $0.id != item.id }
        next.insert(item, at: 0)
        items = Array(next.prefix(limit))
        persist()
    }

    func remove(_ item: RecentSearchItem) {
        items.removeAll { $0.id == item.id }
        persist()
    }

    func clear() {
        items.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.storeKey)
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        UserDefaults.standard.set(data, forKey: Self.storeKey)
    }
}

/// One combined-page section's failure, carried out of the
/// task group as a value so sibling sections can still land
/// (build126). The message is the original error's wording,
/// so rate-limit detection downstream keeps working.
/// File-scoped (not nested in the @MainActor model) so its
/// memberwise initializer stays nonisolated for the task
/// group's child tasks.
private struct SearchSectionError: LocalizedError, Sendable {
    let message: String
    let rateLimited: Bool
    let cancelled: Bool
    /// 阶段4：单平台无插件失败（与真失败分开，
    /// 整页落无插件空态、不进 405 重试）。
    let platformUnavailable: Bool
    var errorDescription: String? { message }
}

@MainActor
@Observable
final class SearchViewModel {
    enum Tab: String, CaseIterable, Identifiable {
        case all = "综合"
        case songs = "单曲"
        case artists = "歌手"
        case albums = "专辑"
        case playlists = "歌单"

        var id: String { rawValue }
    }

    struct ArtistResult: Hashable, Identifiable {
        let id: String
        let name: String
        let neteaseID: Int?
        let source: LXCatalogPlatform
        var avatarURL: String?
        /// 平台原生歌手 ID（QQ mid），
        /// 从搜索歌曲的歌手引用带出，点进歌手页时直接传入，
        /// 关注/简介不用再靠名字解析。
        var providerID: String? = nil

        /// 关注/收藏用的平台歌手 ID：网易云用数字 ID 的
        /// 字符串形态，其余平台用原生 ID。
        var followID: String? {
            if let neteaseID { return String(neteaseID) }
            return providerID
        }
    }

    struct AlbumResult: Hashable, Identifiable {
        let id: String
        let name: String
        let artistName: String
        let coverURL: String?
        let neteaseID: Int?
        let source: LXCatalogPlatform
        let sourceID: String?
        /// 网易云专辑的歌手数字 ID（长按菜单「去歌手」用），
        /// 从搜索歌曲的歌手引用带出。
        var artistNeteaseID: Int? = nil

        /// 收藏用的平台专辑 ID。
        var collectID: String? {
            if let neteaseID { return String(neteaseID) }
            return sourceID
        }
    }

    @ObservationIgnored var query: String
    // Switching tabs must not invalidate results: each tab loads lazily
    // on first visit and is then served from `loadedTabs` (MeloX's
    // per-keyword, per-kind result cache), so tab round-trips send no
    // new requests.
    var tab: Tab = .all
    var songs: [Track] = []
    var artists: [ArtistResult] = []
    var albums: [AlbumResult] = []
    var playlists: [LXPlaylistSummary] = []
    var isLoading = false
    private(set) var hasAttemptedSearch = false
    private(set) var errorMessage: String?
    /// 阶段4：当前单平台（wy/tx）无启用插件的
    /// 整页空态；聚合/kg/kw 恒为 false（聚合靠
    /// 其余腿供数，腿失败文案另行区分）。
    private(set) var platformUnavailable = false

    /// 落无插件空态（阶段4）：清结果与重试链，
    /// 不进骨架、不进 405 预算；插件装回后由
    /// 视图任务键的在场位触发重拉。
    private func enterPlatformUnavailable() {
        platformUnavailable = true
        hasAttemptedSearch = true
        isLoading = false
        errorMessage = nil
        playlistsError = nil
        retryNotice = nil
        rateLimitRetryTask?.cancel()
        rateLimitRetryTask = nil
        rateLimitBackoffPending = false
        songs = []
        artists = []
        albums = []
        playlists = []
        searchedArtists = []
        searchedAlbums = []
        loadedTabs = []
        loadedSongLimit = 0
        loadedPlaylistLimit = 0
        songTotal = nil
        albumTotal = nil
        playlistTotal = nil
        isLoadingMoreSongs = false
        isLoadingMorePlaylists = false
    }

    /// nonisolated：综合页任务组子任务（非隔离
    /// 上下文）也要判定，只读错误值本身。
    nonisolated private static func isPlatformUnavailableError(_ error: Error) -> Bool {
        if let catalogError = error as? LXCatalogError {
            return catalogError == .platformUnavailable
        }
        if let sectionError = error as? SearchSectionError {
            return sectionError.platformUnavailable
        }
        return false
    }
    /// 综合页歌单分区的独立失败信息：歌单拉取失败只在该
    /// 分区显示小重试条，不拖垮整页。
    private(set) var playlistsError: String?
    var loadedTabs: Set<Tab> = []
    /// 搜索平台：搜索页右上角平台胶囊切换。build131 起
    /// 默认聚合（用户定版：聚合为默认搜索源，防止
    /// 找不到原唱）；记住用户上次选择，未选择过时
    /// 默认聚合。综合页单曲在聚合下按原唱优先
    /// 排序取前列，单平台下保持官方顺序。
    var platform: LXCatalogPlatform = .aggregate
    /// 热搜词当前平台（根页「热搜词」前平台标识切换）。
    var hotPlatform: LXCatalogPlatform = .wy
    private(set) var hotKeywords: [String] = []
    /// 热搜区状态（#137 B5）：加载中给占位、失败给
    /// 重试入口，不再整区静默消失。初值 loading=true
    /// 使首帧即占位，首轮拉取落地后落定。
    private(set) var hotKeywordsLoading = true
    private(set) var hotKeywordsFailed = false
    @ObservationIgnored private var requestGeneration = 0
    /// Song-result depth already fetched for the current query+platform,
    /// so the artist/album tabs can reuse it instead of re-searching.
    @ObservationIgnored private var loadedSongLimit = 0
    /// Playlist-result depth, same reuse contract as songs (#97:
    /// 综合页 30 条后切歌单页只补拉，不再全量重拉；深度单调
    /// 守卫防浅结果覆盖深结果）。
    @ObservationIgnored private var loadedPlaylistLimit = 0
    /// 分页状态（#97）：分类页触底加载更多，页大小 50，
    /// 平台返回不足一页即耗尽。
    private(set) var isLoadingMoreSongs = false
    private(set) var songsExhausted = false
    private(set) var isLoadingMorePlaylists = false
    private(set) var playlistsExhausted = false
    /// 三分区官方搜索总量（build127）：平台接口给的
    /// total；nil 表示平台未给，计数行显示已加载数
    /// 不编总数。平台通用写法，取值在服务层。
    private(set) var songTotal: Int?
    private(set) var albumTotal: Int?
    private(set) var playlistTotal: Int?

    /// 计数文案（平台通用）：耗尽显示实际数；有官方
    /// total 且未加载完显示「已加载 X / 共 N」；无
    /// total 显示已加载数。
    func countText(loaded: Int, total: Int?, exhausted: Bool, unit: String) -> String {
        if exhausted { return "共 \(loaded) \(unit)" }
        if let total, total > loaded { return "已加载 \(loaded) / 共 \(total) \(unit)" }
        if let total { return "共 \(total) \(unit)" }
        return "已加载 \(loaded) \(unit)"
    }

    var songCountText: String {
        countText(loaded: songs.count, total: songTotal, exhausted: songsExhausted, unit: "首")
    }

    var playlistCountText: String {
        countText(loaded: playlists.count, total: playlistTotal,
                  exhausted: playlistsExhausted, unit: "个")
    }

    var albumCountText: String {
        // 专辑无独立分页：歌曲分页耗尽且专辑已落地
        // （或已达官方 total）视为耗尽，显示实际数。
        let exhausted = (songsExhausted && !albums.isEmpty)
            || (albumTotal.map { albums.count >= $0 } ?? false)
        return countText(loaded: albums.count, total: albumTotal, exhausted: exhausted, unit: "张")
    }
    @ObservationIgnored private var songPage = 1
    @ObservationIgnored private var playlistPage = 1
    /// 真专辑搜索分页（build131 review P1-9）：专辑
    /// 分类页触底随单曲续拉同步拉下一页真专辑，
    /// 聚合专辑不再恒停在第一页。
    @ObservationIgnored private var albumPage = 1
    @ObservationIgnored private var albumsExhausted = false
    /// 上次已防抖的关键词：切分类/切平台而词未变时跳过
    /// 防抖立即加载（#97 提速，405 治理只约束新关键词）。
    @ObservationIgnored private var lastDebouncedQuery: String?
    /// 平台歌手/专辑真搜索结果（#97）：rebuildMetadata
    /// 重建派生数据时排前保留，分页不冲掉。
    @ObservationIgnored private var searchedArtists: [ArtistResult] = []
    @ObservationIgnored private var searchedAlbums: [AlbumResult] = []

    func shouldDebounce(query: String) -> Bool {
        lastDebouncedQuery != query
    }

    func markDebounced(query: String) {
        lastDebouncedQuery = query
    }
    /// Loads currently in flight, keyed by platform|query|tab, so the
    /// debounced task and an explicit submit cannot double-send.
    /// The token lets a timed-out load's late exit avoid removing
    /// the marker of the retry that replaced it (build126).
    @ObservationIgnored private var inFlightKeys: [String: UUID] = [:]
    @ObservationIgnored private var hotKeywordsCache: [LXCatalogPlatform: [String]] = [:]
    @ObservationIgnored private var hotKeywordsLoadingPlatforms: Set<LXCatalogPlatform> = []
    /// When a platform's hot-keyword chain last produced nothing;
    /// the chain is not re-issued for 60 seconds after a failure.
    @ObservationIgnored private var hotKeywordsFailedAt: [LXCatalogPlatform: Date] = [:]
    /// 405 auto-retries already spent in the current context (max 2,
    /// after 6s then 14s). Reset on context switch, on success, and
    /// on a manual forced reload.
    @ObservationIgnored private var rateLimitRetryCount = 0
    @ObservationIgnored private var rateLimitRetryTab: Tab?
    @ObservationIgnored private var rateLimitRetryTask: Task<Void, Never>?
    /// True while a 405 backoff sleep is pending: the loading state
    /// stays up across the wait instead of flashing an empty page.
    @ObservationIgnored private var rateLimitBackoffPending = false
    /// 405 重试进行中的骨架提示文案（build132）：骨架期
    /// 显示「搜索繁忙，正在重试…」，用户能分辨在重试
    /// 还是卡死。nil 表示不在重试等待中。
    private(set) var retryNotice: String?

    /// Retry caption for the visible tab only: the
    /// notice belongs to the tab whose chain is in 405
    /// backoff and must not render on other tabs
    /// (build132 review P1-2).
    var retryNoticeForCurrentTab: String? {
        rateLimitRetryTab == tab ? retryNotice : nil
    }
    /// 全程预算（build132）：同一上下文（平台+词+tab）
    /// 首次 load 起算 30 秒，405 重试与死线共享同一
    /// 预算，不再每轮重置——骨架最坏约 30 秒必收尾
    /// （成功落地或如实报错可重试）。手动强制刷新
    /// 重置预算。
    @ObservationIgnored private var budgetContextKey: String?
    @ObservationIgnored private var budgetDeadline: Date = .distantPast

    /// One platform+query's full result state. `loadedTabs` inside
    /// gives per-tab granularity: switching back restores every tab
    /// already fetched for that combination with zero requests.
    private struct CachedSearchState {
        var songs: [Track]
        var artists: [ArtistResult]
        var albums: [AlbumResult]
        var playlists: [LXPlaylistSummary]
        var loadedTabs: Set<Tab>
        var loadedSongLimit: Int
        var loadedPlaylistLimit: Int
        var songPage: Int
        var playlistPage: Int
        var albumPage: Int
        var albumsExhausted: Bool
        var songsExhausted: Bool
        var playlistsExhausted: Bool
        var songTotal: Int?
        var albumTotal: Int?
        var playlistTotal: Int?
        var searchedArtists: [ArtistResult]
        var searchedAlbums: [AlbumResult]
        var storedAt: Date
    }

    @ObservationIgnored private var resultCache: [String: CachedSearchState] = [:]
    private static let resultCacheTTL: TimeInterval = 300
    /// 条数上限（fix223 item X9）：TTL 之外再封
    /// 20 条（平台×查询词），超限淘汰最旧快照；
    /// 每条含全量结果数组，长时搜索不无界驻留。
    private static let resultCacheCapacity = 20

    init(query: String) {
        self.query = query
        // Stored rawValues of removed sources (am/dz/ytm,
        // build132) no longer parse and fall back to the
        // aggregate default.
        if let stored = UserDefaults.standard.string(forKey: "search.platform.v1"),
           let restored = LXCatalogPlatform(rawValue: stored) {
            platform = restored
        }
    }

    private func cacheKey(platform: LXCatalogPlatform, query: String) -> String {
        "\(platform.rawValue)|\(query.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    func setQuery(_ newQuery: String) {
        let trimmedNew = newQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOld = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedNew != trimmedOld else {
            query = newQuery
            return
        }
        storeCurrentSnapshot()
        query = newQuery
        switchContext()
    }

    func setPlatform(_ newPlatform: LXCatalogPlatform) {
        guard newPlatform != platform else { return }
        storeCurrentSnapshot()
        platform = newPlatform
        UserDefaults.standard.set(newPlatform.rawValue, forKey: "search.platform.v1")
        switchContext()
    }

    /// 切换热搜平台并加载该平台热搜词（按平台缓存；
    /// 拉取失败呈现失败态给重试入口，自动重发仍受
    /// 60 秒冷却约束，手动重试不受冷却限制）。
    func setHotPlatform(_ newPlatform: LXCatalogPlatform) {
        hotPlatform = newPlatform
        // 无插件（阶段4）：不恢复旧热搜缓存，
        // 热搜区落不可用提示，不进冷却重试环。
        guard newPlatform.isPluginAvailable else {
            hotKeywords = []
            hotKeywordsLoading = false
            hotKeywordsFailed = true
            return
        }
        if let cached = hotKeywordsCache[newPlatform] {
            hotKeywords = cached
            hotKeywordsLoading = false
            hotKeywordsFailed = false
            return
        }
        hotKeywords = []
        if let failedAt = hotKeywordsFailedAt[newPlatform],
           Date().timeIntervalSince(failedAt) < 60 {
            hotKeywordsLoading = false
            hotKeywordsFailed = true
            return
        }
        hotKeywordsFailed = false
        hotKeywordsLoading = true
        Task { await loadHotKeywords(platform: newPlatform) }
    }

    /// 热搜失败态手动重试：清冷却立即重发（#137 B5）。
    func retryHotKeywords() {
        hotKeywordsFailedAt[hotPlatform] = nil
        hotKeywordsFailed = false
        hotKeywordsLoading = true
        Task { await loadHotKeywords(platform: hotPlatform, force: true) }
    }

    func loadHotKeywords(platform target: LXCatalogPlatform, force: Bool = false) async {
        guard target.isPluginAvailable else {
            if hotPlatform == target {
                hotKeywords = []
                hotKeywordsLoading = false
                hotKeywordsFailed = true
            }
            return
        }
        if let cached = hotKeywordsCache[target] {
            if hotPlatform == target {
                hotKeywords = cached
                hotKeywordsLoading = false
                hotKeywordsFailed = false
            }
            return
        }
        guard !hotKeywordsLoadingPlatforms.contains(target) else { return }
        if !force, let failedAt = hotKeywordsFailedAt[target],
           Date().timeIntervalSince(failedAt) < 60 {
            if hotPlatform == target {
                hotKeywordsLoading = false
                hotKeywordsFailed = true
            }
            return
        }
        hotKeywordsLoadingPlatforms.insert(target)
        if hotPlatform == target {
            hotKeywordsLoading = true
            hotKeywordsFailed = false
        }
        defer {
            hotKeywordsLoadingPlatforms.remove(target)
            if hotPlatform == target { hotKeywordsLoading = false }
        }
        var keywords = (try? await LXCatalogService.hotKeywords(platform: target)) ?? []
        if target == .wy, keywords.count < 6 {
            let hotSongs = (try? await LXCatalogService.hotSongs(platform: .wy, limit: 12)) ?? []
            keywords.append(contentsOf: hotSongs.map { $0.name })
        }

        var seen = Set<String>()
        // 不截断：热搜列表按官方返回全量展示（清洗只做
        // 去空白与去重，去重也保证词条可作列表唯一键）。
        let cleaned = keywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.localizedLowercase).inserted }
        if cleaned.isEmpty {
            hotKeywordsFailedAt[target] = Date()
            if hotPlatform == target { hotKeywordsFailed = true }
        } else {
            hotKeywordsCache[target] = cleaned
            hotKeywordsFailedAt[target] = nil
            if hotPlatform == target {
                hotKeywords = cleaned
                hotKeywordsFailed = false
            }
        }
    }

    /// Saves the visible state under the current platform+query so a
    /// later switch back restores it without requests. Contexts with
    /// nothing loaded are not cached.
    private func storeCurrentSnapshot() {
        guard !loadedTabs.isEmpty else { return }
        let key = cacheKey(platform: platform, query: query)
        resultCache[key] = CachedSearchState(
            songs: songs, artists: artists, albums: albums,
            playlists: playlists, loadedTabs: loadedTabs,
            loadedSongLimit: loadedSongLimit,
            loadedPlaylistLimit: loadedPlaylistLimit,
            songPage: songPage, playlistPage: playlistPage,
            albumPage: albumPage, albumsExhausted: albumsExhausted,
            songsExhausted: songsExhausted,
            playlistsExhausted: playlistsExhausted,
            songTotal: songTotal,
            albumTotal: albumTotal,
            playlistTotal: playlistTotal,
            searchedArtists: searchedArtists,
            searchedAlbums: searchedAlbums,
            storedAt: Date())
        pruneResultCache()
    }

    private func pruneResultCache() {
        let now = Date()
        resultCache = resultCache.filter {
            now.timeIntervalSince($0.value.storedAt) < Self.resultCacheTTL
        }
        if resultCache.count > Self.resultCacheCapacity {
            let oldest = resultCache.sorted { $0.value.storedAt < $1.value.storedAt }
            for entry in oldest.prefix(resultCache.count - Self.resultCacheCapacity) {
                resultCache[entry.key] = nil
            }
        }
    }

    /// Returns the cached state for a platform+query if it is still
    /// inside the TTL; expired entries are dropped.
    private func freshSnapshot(platform: LXCatalogPlatform, query: String) -> CachedSearchState? {
        let key = cacheKey(platform: platform, query: query)
        guard let snapshot = resultCache[key] else { return nil }
        guard Date().timeIntervalSince(snapshot.storedAt) < Self.resultCacheTTL else {
            resultCache[key] = nil
            return nil
        }
        return snapshot
    }

    private func applySnapshot(_ snapshot: CachedSearchState) {
        songs = snapshot.songs
        artists = snapshot.artists
        albums = snapshot.albums
        playlists = snapshot.playlists
        loadedTabs = snapshot.loadedTabs
        loadedSongLimit = snapshot.loadedSongLimit
        loadedPlaylistLimit = snapshot.loadedPlaylistLimit
        songPage = snapshot.songPage
        playlistPage = snapshot.playlistPage
        albumPage = snapshot.albumPage
        albumsExhausted = snapshot.albumsExhausted
        songsExhausted = snapshot.songsExhausted
        playlistsExhausted = snapshot.playlistsExhausted
        songTotal = snapshot.songTotal
        albumTotal = snapshot.albumTotal
        playlistTotal = snapshot.playlistTotal
        searchedArtists = snapshot.searchedArtists
        searchedAlbums = snapshot.searchedAlbums
        hasAttemptedSearch = true
    }

    /// Query/platform switch: in-flight work for the old context is
    /// invalidated, any pending 405 backoff is abandoned, and the new
    /// context restores its cached results when it has them.
    private func switchContext() {
        requestGeneration += 1
        rateLimitRetryTask?.cancel()
        rateLimitRetryTask = nil
        rateLimitRetryCount = 0
        rateLimitRetryTab = nil
        rateLimitBackoffPending = false
        retryNotice = nil
        // build132: drop in-flight markers of the old
        // context. Keeping them stranded the skeleton
        // forever on a platform round-trip (wy ->
        // aggregate -> wy while the first wy load was
        // still in flight): the new load hit the key
        // guard and returned, hasAttemptedSearch stayed
        // false, and no later load ever fired. Superseded
        // loads carry their own token, so clearing here
        // cannot remove a new load's marker.
        inFlightKeys.removeAll()
        budgetContextKey = nil
        isLoading = false
        errorMessage = nil
        playlistsError = nil
        // 无插件平台不恢复旧快照（阶段4）：快照
        // 是插件期结果，无插件时不得冒充可用。
        platformUnavailable = !platform.isPluginAvailable
        if !platformUnavailable,
           let snapshot = freshSnapshot(platform: platform, query: query) {
            applySnapshot(snapshot)
        } else {
            loadedTabs.removeAll()
            loadedSongLimit = 0
            loadedPlaylistLimit = 0
            songPage = 1
            playlistPage = 1
            albumPage = 1
            albumsExhausted = false
            songsExhausted = false
            playlistsExhausted = false
            songTotal = nil
            albumTotal = nil
            playlistTotal = nil
            isLoadingMoreSongs = false
            isLoadingMorePlaylists = false
            searchedArtists = []
            searchedAlbums = []
            songs = []
            artists = []
            albums = []
            playlists = []
            hasAttemptedSearch = false
        }
    }

    func load(tab: Tab, force: Bool = false, isRateLimitRetry: Bool = false) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // 可用性门（阶段4）：单平台无插件直接落
        // 空态，不进骨架/缓存/405 预算链。
        guard platform.isPluginAvailable else {
            enterPlatformUnavailable()
            return
        }
        platformUnavailable = false
        if force, !isRateLimitRetry {
            // A manual reload starts a fresh 405-retry budget
            // and cancels any pending backoff, so a phantom
            // retry cannot re-fire after this load succeeds
            // (build132 review P1-5).
            rateLimitRetryTask?.cancel()
            rateLimitRetryTask = nil
            rateLimitBackoffPending = false
            rateLimitRetryCount = 0
            rateLimitRetryTab = nil
            budgetContextKey = nil
            retryNotice = nil
        }
        if !force {
            // Cache fast path: this platform+query+tab was already
            // fetched inside the TTL — restore it, send nothing.
            if let snapshot = freshSnapshot(platform: platform, query: trimmed),
               snapshot.loadedTabs.contains(tab) {
                if !loadedTabs.contains(tab) { applySnapshot(snapshot) }
                errorMessage = nil
                SearchRequestLog.log(
                    platform: platform.rawValue, keyword: trimmed, type: tab.rawValue,
                    elapsedMS: 0, outcome: "200", cacheState: "hit",
                    gateWaitMS: 0, attempt: 0)
                return
            }
            guard !loadedTabs.contains(tab) else {
                // Already loaded: a stale error from another
                // tab's chain must not render here (build132
                // review P1-2).
                errorMessage = nil
                return
            }
        }
        let key = "\(platform.rawValue)|\(trimmed)|\(tab.rawValue)"
        if inFlightKeys[key] != nil {
            // build132: another load for this exact context
            // owns the key. Normally it lands or hits its
            // deadline; but if it was superseded without
            // clearing the key, returning here would strand
            // the skeleton (hasAttemptedSearch false, no
            // new load ever fires). Wait for the key to
            // free, then re-run if this context is still
            // current and still unloaded.
            scheduleLoadFollowUp(key: key, tab: tab, trimmed: trimmed)
            return
        }
        let flightToken = UUID()
        inFlightKeys[key] = flightToken
        defer {
            if inFlightKeys[key] == flightToken { inFlightKeys[key] = nil }
        }

        let generation = requestGeneration
        hasAttemptedSearch = true
        errorMessage = nil
        // A fresh (non-retry) load owns the skeleton now;
        // a stale retry caption from a superseded chain
        // must not bleed into this tab.
        if !isRateLimitRetry { retryNotice = nil }
        isLoading = true
        // Whole-context budget (build132): the first load
        // of a platform+query+tab context starts a 30s
        // budget that 405 retries and the deadline share,
        // instead of every attempt restarting its own
        // 30s clock (405 gate waits plus 6s/14s backoffs
        // used to stretch the skeleton to ~40-55s).
        // An expired budget restarts for a fresh load
        // (tab round-trip after 30s elsewhere, same-word
        // resubmit after a 405 terminal): without this
        // the load would inherit a dead budget and hit
        // the 1s deadline floor on a healthy network
        // (build132 review P1-1). Retry loads keep the
        // running budget.
        if budgetContextKey != key
            || (!isRateLimitRetry && budgetDeadline <= Date()) {
            budgetContextKey = key
            budgetDeadline = Date().addingTimeInterval(30)
        }
        let budgetRemainingMS = max(1_000, Int(budgetDeadline.timeIntervalSinceNow * 1_000))
        // Search deadline (build126): a request chain that never
        // lands (405 gate storm, a queued semaphore waiter, a
        // coalesced send nobody cancels) must not hold the
        // skeleton forever. Past the deadline the generation is
        // bumped so the stuck load can no longer land, the
        // loading state clears, and the user gets a retryable
        // error instead of an endless skeleton.
        let deadlineTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(budgetRemainingMS))
            guard let self, !Task.isCancelled,
                  generation == self.requestGeneration,
                  self.inFlightKeys[key] == flightToken else { return }
            self.requestGeneration += 1
            self.inFlightKeys[key] = nil
            // The generation bump orphans any pending 405
            // retry task in every branch (build132 review
            // round 3): it would wake, fail its generation
            // guard, and leave rateLimitBackoffPending set,
            // which then blocks the replacement load's
            // defer from ever clearing isLoading. Cancel
            // it here and remember the orphan so the
            // branches below can re-run the visible tab.
            let orphanedBackoff = self.rateLimitBackoffPending
            if orphanedBackoff {
                self.rateLimitRetryTask?.cancel()
                self.rateLimitRetryTask = nil
                self.rateLimitBackoffPending = false
            }
            // Clear this tab's whole retry chain, not just
            // the caption (build132 review round 2): a
            // stale count of 2 would make the next manual
            // resubmit's first 405 terminal with no backoff.
            if self.rateLimitRetryTab == tab {
                self.retryNotice = nil
                self.rateLimitRetryCount = 0
                self.rateLimitRetryTab = nil
            }
            DiagnosticLogStore.shared.append(
                level: .warning, category: "搜索", message: "搜索超时",
                detail: "platform=\(self.platform.rawValue) keyword=\(trimmed) type=\(tab.rawValue)", runCategory: .interface)
            // UI side effects belong to this deadline's tab
            // only (build132 review P1-2): the error view
            // renders on an empty current tab, so a tab
            // whose section never landed shows a retryable
            // error instead of a misleading empty state,
            // while other tabs never inherit this error.
            if self.tab == tab {
                self.errorMessage = "搜索超时，请重试"
                // Clear the loading state here instead of
                // deferring to the stuck load's own defer
                // (build132 review round 3): that load may
                // be parked in the very await this deadline
                // exists to escape, and the skeleton would
                // cover the error page until it returns.
                self.isLoading = false
                if self.hasAnyResults {
                    FeedbackCenter.shared.show("搜索超时，已保留当前结果", kind: .failure)
                }
            }
            if self.inFlightKeys.isEmpty {
                if orphanedBackoff {
                    // The visible tab was waiting out a 405
                    // backoff (its key is already free) and
                    // its retry task was just orphaned above;
                    // re-run its load through the follow-up
                    // path instead of stranding it on a
                    // misleading empty state (build132
                    // review rounds 2-3).
                    let currentTrimmed = self.query
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let currentKey = "\(self.platform.rawValue)|\(currentTrimmed)|\(self.tab.rawValue)"
                    self.scheduleLoadFollowUp(key: currentKey, tab: self.tab,
                                              trimmed: currentTrimmed)
                } else if self.tab != tab {
                    self.isLoading = false
                }
            } else {
                // The generation bump superseded another
                // tab's in-flight load; re-run the visible
                // tab's load instead of stranding it.
                let currentTrimmed = self.query
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let currentKey = "\(self.platform.rawValue)|\(currentTrimmed)|\(self.tab.rawValue)"
                if self.inFlightKeys[currentKey] != nil {
                    self.scheduleLoadFollowUp(key: currentKey, tab: self.tab,
                                              trimmed: currentTrimmed)
                } else if orphanedBackoff {
                    // The visible tab's key is free because
                    // it was in 405 backoff, not because it
                    // loaded; its retry was orphaned above,
                    // so re-run it here too (build132
                    // review round 3).
                    self.scheduleLoadFollowUp(key: currentKey, tab: self.tab,
                                              trimmed: currentTrimmed)
                } else if self.tab == tab {
                    self.isLoading = false
                }
            }
        }
        defer { deadlineTask.cancel() }
        defer {
            // A superseded load (tab switch cancels the view task
            // without bumping the generation) must not clear the
            // loading state of the load that replaced it; a pending
            // 405 backoff keeps the loading state up across its wait.
            // When no load remains in flight at all, the loading
            // state clears even for a superseded load, so a
            // deadline-bumped chain cannot leave it stuck on
            // (build132 review P1-2).
            // (This defer runs before the key-removal
            // defer above, so count <= 1 means only this
            // load's own key remains: no replacement load
            // owns the loading state, whether this load
            // was superseded by a tab switch, a context
            // switch, or a deadline generation bump.)
            // Token check (build132 review round 2): a bare
            // count <= 1 cannot tell "only my key remains"
            // from "my key was already removed by the
            // deadline/context switch and only the
            // replacement load's key remains" — the latter
            // must keep the replacement's loading state.
            if !rateLimitBackoffPending,
               inFlightKeys.isEmpty
                   || (inFlightKeys.count == 1 && inFlightKeys[key] == flightToken) {
                isLoading = false
            }
        }

        func isCurrentRequest() -> Bool {
            generation == requestGeneration
        }

        var didLoad = false
        var lastError: Error?
        // Combined-page songs failure with other sections on
        // screen: handled after the load lands (build126).
        var pendingSongsFailure: SearchSectionError?
        do {
            switch tab {
            case .all:
                // 综合页四分区：单曲（歌手/专辑由单曲元数据
                // 派生）+ 歌单，两路并行（#97 提速；网易云
                // 歌单路延迟 120ms 起跑，两路并发仍在信号量
                // ≤3 与退避门之内，405 治理不回归）。歌单
                // 独立容错：失败只记分区错误，不拖垮整页。
                let allStartedAt = ContinuousClock.now
                // Section outcomes are collected instead of thrown
                // (build126): a songs failure (e.g. a 405) used to
                // fail the whole combined page even when the
                // playlist/artist/album sections had already
                // landed, so the page sat on the skeleton through
                // the backoff retries. Now each section lands on
                // its own; only a total failure (nothing landed)
                // takes the error path below.
                var songsFailure: SearchSectionError?
                await withTaskGroup(of: SearchSectionError?.self) { group in
                    group.addTask { [weak self] in
                        guard let self else { return nil }
                        do {
                            try await self.loadSongs(trimmed: trimmed, limit: 20, force: force)
                            return nil
                        } catch is CancellationError {
                            return SearchSectionError(message: "", rateLimited: false, cancelled: true, platformUnavailable: false)
                        } catch let error as URLError where error.code == .cancelled {
                            return SearchSectionError(message: "", rateLimited: false, cancelled: true, platformUnavailable: false)
                        } catch {
                            return SearchSectionError(
                                message: error.localizedDescription,
                                rateLimited: await self.isRateLimitError(error),
                                cancelled: false,
                                platformUnavailable: Self.isPlatformUnavailableError(error))
                        }
                    }
                    group.addTask { [weak self] in
                        guard let self else { return nil }
                        if await self.platform == .wy {
                            try? await Task.sleep(for: .milliseconds(120))
                        }
                        await self.loadPlaylistsForAll(trimmed: trimmed, force: force)
                        return nil
                    }
                    // 综合页歌手/专辑区走真搜索接口（#98）：
                    // 与分类页同源，真结果排前、派生补齐；
                    // 失败静默（派生兜底），不拖垮整页。
                    group.addTask { [weak self] in
                        guard let self else { return nil }
                        await self.loadTrueArtistsAlbums(trimmed: trimmed)
                        return nil
                    }
                    for await outcome in group {
                        if let outcome { songsFailure = outcome }
                    }
                }
                if let songsFailure {
                    if songsFailure.cancelled { throw CancellationError() }
                    if hasAnyResults {
                        // Other sections landed: keep them on
                        // screen. A 405 still schedules the
                        // bounded backoff retry so the songs
                        // section fills in once the limit lifts;
                        // any other failure only hints.
                        pendingSongsFailure = songsFailure
                    } else {
                        throw songsFailure
                    }
                }
                SearchTimingLog.log(platform: platform, keyword: trimmed,
                                    phase: "综合全部完成", startedAt: allStartedAt)
                didLoad = true
            case .songs:
                try await loadSongs(trimmed: trimmed, limit: 50, force: force)
                didLoad = true
            case .artists:
                // 歌手真搜索（#97 全面性）：平台歌手搜索
                // 结果排前，单曲派生补齐覆盖面。网易云
                // 同走目录入口的歌手搜索腿（阶段4插件
                // 单路：插件搜索回原生数字 ID），单平台
                // 网易云结果带回数字 ID 走原生歌手页；
                // 聚合结果保持 LX 歌手页路由不变。
                try await loadSongs(trimmed: trimmed, limit: 50, force: force)
                guard isCurrentRequest() else { return }
                let searched = await LXCatalogService.searchArtists(trimmed, platform: platform, limit: 50)
                // The true-artist search never throws:
                // cancellation comes back as an empty
                // result. Without this check the tab is
                // marked loaded with only song-derived
                // artists and the true results never
                // refetch (build132 review round 2).
                if Task.isCancelled { throw CancellationError() }
                guard isCurrentRequest() else { return }
                if !searched.isEmpty {
                    searchedArtists = searched.map {
                        ArtistResult(id: "\($0.source.rawValue)-\($0.id)", name: $0.name,
                                     neteaseID: platform == .wy ? Int($0.id) : nil,
                                     source: $0.source,
                                     avatarURL: $0.avatarURL, providerID: $0.id)
                    }
                    rebuildMetadata(from: songs)
                }
                didLoad = true
            case .albums:
                // 专辑真搜索（#97 全面性）：平台专辑搜索
                // 结果排前，单曲派生补齐。网易云同走
                // 目录入口的专辑搜索腿（阶段4插件单路：
                // 插件搜索回原生数字 ID）；单平台网易云
                // 结果带回数字 ID 走原生专辑页，聚合
                // 结果保持 LX 专辑页路由。
                try await loadSongs(trimmed: trimmed, limit: 50, force: force)
                guard isCurrentRequest() else { return }
                let searchedPage = await LXCatalogService.searchAlbumsWithTotal(trimmed, platform: platform, limit: 50)
                // Same non-throwing contract as the
                // artist search: a cancelled true-album
                // search must not mark the tab loaded
                // (build132 review round 2).
                if Task.isCancelled { throw CancellationError() }
                guard isCurrentRequest() else { return }
                if let total = searchedPage.total { albumTotal = total }
                albumPage = 1
                albumsExhausted = searchedPage.albums.count < 50
                let searched = searchedPage.albums
                if !searched.isEmpty {
                    searchedAlbums = searched.map {
                        AlbumResult(id: "\($0.source.rawValue)-\($0.id)", name: $0.name,
                                    artistName: $0.artistName, coverURL: $0.coverURL,
                                    neteaseID: platform == .wy ? Int($0.id) : nil,
                                    source: $0.source,
                                    sourceID: $0.id)
                    }
                    rebuildMetadata(from: songs)
                }
                didLoad = true
            case .playlists:
                let page = try await LXCatalogService.searchSonglistsWithTotal(
                    trimmed, platform: platform, limit: 50)
                let result = page.playlists
                let fetchedTotal = page.total
                guard isCurrentRequest() else { return }
                if let fetchedTotal { playlistTotal = fetchedTotal }
                // 深度单调守卫：浅结果不覆盖已拉深结果。
                if 50 >= loadedPlaylistLimit || playlists.isEmpty {
                    playlists = result
                    loadedPlaylistLimit = 50
                    playlistPage = 1
                    playlistsExhausted = !page.hasMore
                }
                playlistsError = nil
                prefetchPlaylistCovers()
                didLoad = true
            }
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            // URLSession cancellation (tab switch) is not
            // a search failure and must not write an error
            // state (build132 review P1-3).
            return
        } catch {
            lastError = error
        }

        guard isCurrentRequest() else { return }
        if didLoad {
            if let pendingSongsFailure {
                if pendingSongsFailure.platformUnavailable {
                    enterPlatformUnavailable()
                    return
                }
                // The combined page landed without its songs
                // section: do not mark the tab loaded (the
                // snapshot would cache the gap), and let a 405
                // run its bounded backoff retry to fill the
                // section in. Other failures only hint over
                // the kept results.
                if pendingSongsFailure.rateLimited {
                    handleRateLimitFailure(tab: tab, generation: generation,
                                           error: pendingSongsFailure)
                } else {
                    // 不标记已加载、不存快照（build126 复核
                    // B2）：缺口缓存进快照后综合页回访命中
                    // 快速路径不再重试单曲；保持未加载，
                    // 回访/重提交即重试，与基线语义一致。
                    retryNotice = nil
                    FeedbackCenter.shared.show(
                        "单曲加载失败：" + pendingSongsFailure.message, kind: .failure)
                }
                return
            }
            loadedTabs.insert(tab)
            rateLimitRetryCount = 0
            rateLimitRetryTab = nil
            retryNotice = nil
            // A successful landing clears any stale error
            // another tab's chain wrote while this load was
            // in flight (build132 review round 2): without
            // this, a legitimately empty tab renders the
            // other tab's error page instead of its empty
            // state. Tab-scoped (round 3): a superseded
            // tab's late success (coalesced sends survive
            // tab switches) must not clear the visible
            // tab's own fresh error.
            if self.tab == tab {
                errorMessage = nil
            }
            storeCurrentSnapshot()
            return
        }
        guard let lastError else { return }
        if Self.isPlatformUnavailableError(lastError) {
            enterPlatformUnavailable()
            return
        }
        // Surface the server's code/message (e.g. 接口错误 (-460))
        // instead of a generic failure, so a rejected request is
        // never mistaken for a genuine "no results". When results
        // from other categories are already on screen, one failing
        // category only hints — it must not blank the page.
        if isRateLimitError(lastError) {
            handleRateLimitFailure(tab: tab, generation: generation, error: lastError)
        } else if hasAnyResults {
            retryNotice = nil
            FeedbackCenter.shared.show("搜索失败：" + lastError.localizedDescription, kind: .failure)
        } else {
            retryNotice = nil
            // Terminal errors belong to this load's tab
            // only (build132 review round 2): a superseded
            // chain landing late must not write its error
            // onto the tab the user is now viewing.
            if self.tab == tab {
                // 聚合腿失败与无插件空态区分（阶段4）：
                // 聚合全腿无结果且网易云/QQ 腿因无
                // 插件缺席时，明示插件缺席，不冒充
                // 已搜过两平台。
                if platform == .aggregate,
                   !LXCatalogPlatform.wy.isPluginAvailable
                    || !LXCatalogPlatform.tx.isPluginAvailable {
                    errorMessage = "搜索失败：暂时没有可用结果（网易云/QQ 插件未启用）"
                } else {
                    errorMessage = "搜索失败：" + lastError.localizedDescription
                }
            }
        }
    }

    /// build132: waits for an in-flight key to free, then
    /// re-runs the load when the context is still current,
    /// the tab never loaded, and no error is already on
    /// screen (an errored owner leaves its retryable error
    /// state instead of being silently retried). Bounded:
    /// the owning load lands, is cancelled, or hits its
    /// 30s budget deadline well inside the wait window.
    private func scheduleLoadFollowUp(key: String, tab: Tab, trimmed: String) {
        let scheduledPlatform = platform
        // Keep the skeleton up across the wait: the
        // superseded owner's exit may clear isLoading
        // before the follow-up load starts. Only when no
        // error is on screen (build132 review round 3):
        // a deadline that just wrote its error for the
        // visible tab schedules a follow-up whose guard
        // will reject it, and raising isLoading here
        // would strand the skeleton over that error page.
        if self.tab == tab, errorMessage == nil { isLoading = true }
        Task { @MainActor [weak self] in
            for _ in 0..<400 {
                guard let self, !Task.isCancelled else { return }
                if self.inFlightKeys[key] == nil { break }
                if self.tab == tab, self.errorMessage == nil { self.isLoading = true }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let self, !Task.isCancelled,
                  self.inFlightKeys[key] == nil,
                  self.platform == scheduledPlatform,
                  self.query.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed,
                  self.tab == tab,
                  !self.loadedTabs.contains(tab),
                  self.errorMessage == nil else { return }
            DiagnosticLogStore.shared.append(
                level: .warning, category: "搜索", message: "搜索跟进重跑",
                detail: "platform=\(self.platform.rawValue) keyword=\(trimmed) type=\(tab.rawValue)", runCategory: .interface)
            await self.load(tab: tab)
        }
    }

    /// 综合页歌单分区加载：与歌单分类共用同一份结果但不
    /// 标记分类已加载（分类页要 100 条深度）；失败只记
    /// 分区错误，单曲等其余分区照常显示。
    private func loadPlaylistsForAll(trimmed: String, force: Bool) async {
        if !force, !playlists.isEmpty, playlistsError == nil { return }
        let generation = requestGeneration
        do {
            let page = try await LXCatalogService.searchSonglistsWithTotal(
                trimmed, platform: platform, limit: 30)
            let result = page.playlists
            guard generation == requestGeneration else { return }
            if let total = page.total { playlistTotal = total }
            // 深度单调守卫：歌单页已拉 50 时综合页 30 不覆盖。
            if 30 >= loadedPlaylistLimit || playlists.isEmpty {
                playlists = result
                loadedPlaylistLimit = max(loadedPlaylistLimit, 30)
                playlistsExhausted = !page.hasMore
            }
            playlistsError = nil
            prefetchPlaylistCovers()
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch {
            guard generation == requestGeneration else { return }
            if Self.isPlatformUnavailableError(error) {
                playlistsError = platform == .aggregate
                    ? "歌单加载失败：聚合源暂时不可用"
                    : "歌单加载失败：\(platform.displayName)插件未启用"
            } else {
                playlistsError = "歌单加载失败：" + error.localizedDescription
            }
        }
    }

    /// 405 handling: back off and retry up to twice (6s, then 14s)
    /// with the loading state held and no error shown. Only when the
    /// retries are exhausted does the failure surface — as a hint
    /// over kept results, or as the error page on an empty screen.
    private func handleRateLimitFailure(tab: Tab, generation: Int, error: Error) {
        if rateLimitRetryTab != tab {
            rateLimitRetryTab = tab
            rateLimitRetryCount = 0
        }
        // build132: retries share the context's 30s budget.
        // With under ~4s left a retry cannot land inside
        // the budget, so surface the failure now instead
        // of holding the skeleton through another backoff
        // plus gate wait.
        let budgetRemaining = budgetDeadline.timeIntervalSinceNow
        if rateLimitRetryCount < 2, budgetRemaining > 4 {
            rateLimitRetryCount += 1
            let delaySeconds = min(rateLimitRetryCount == 1 ? 6 : 14,
                                   max(1, Int(budgetRemaining) - 3))
            rateLimitBackoffPending = true
            isLoading = true
            retryNotice = "搜索繁忙，正在重试…"
            SearchRequestLog.log(
                platform: platform.rawValue,
                keyword: query.trimmingCharacters(in: .whitespacesAndNewlines),
                type: tab.rawValue, elapsedMS: 0, outcome: "405",
                cacheState: "miss", gateWaitMS: 0, attempt: rateLimitRetryCount)
            rateLimitRetryTask?.cancel()
            rateLimitRetryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delaySeconds))
                guard let self, !Task.isCancelled else { return }
                self.rateLimitBackoffPending = false
                guard generation == self.requestGeneration, self.tab == tab else {
                    // The user moved on during the backoff; only clear
                    // the loading state when no replacement load owns it.
                    self.retryNotice = nil
                    if generation == self.requestGeneration, self.inFlightKeys.isEmpty {
                        self.isLoading = false
                    }
                    return
                }
                await self.load(tab: tab, force: true, isRateLimitRetry: true)
            }
            return
        }
        rateLimitRetryCount = 0
        rateLimitRetryTab = nil
        retryNotice = nil
        // Keep the server's own wording (操作频繁，请稍候再试).
        // Always record the error (build132): it renders
        // only on an empty current tab, so a songs tab that
        // never landed shows a retryable error instead of
        // a misleading empty state.
        var message = "搜索失败：" + error.localizedDescription
        if !message.contains("稍候") { message += "，稍候重试" }
        // Tab-scoped like the deadline path (build132
        // review round 2): a 405 chain for a tab the user
        // has left must not write its error onto the
        // visible tab.
        if self.tab == tab {
            errorMessage = message
        }
        if hasAnyResults {
            FeedbackCenter.shared.show("搜索繁忙，已保留当前结果，稍候重试", kind: .info)
        }
    }

    private var hasAnyResults: Bool {
        !songs.isEmpty || !artists.isEmpty || !albums.isEmpty || !playlists.isEmpty
    }

    /// Fetches songs once per depth: a deeper fetch already in hand
    /// (e.g. the 单曲 tab's 100) serves the shallower tabs, and the
    /// artist/album tabs reuse it rather than re-searching.
    private func loadSongs(trimmed: String, limit: Int, force: Bool) async throws {
        if !force, loadedSongLimit >= limit, !songs.isEmpty {
            rebuildMetadata(from: songs)
            return
        }
        // A forced refresh keeps the deepest depth already fetched, so
        // re-submitting on the combined tab cannot shrink the 单曲
        // tab's results back to the combined depth.
        let effectiveLimit = max(limit, loadedSongLimit)
        let generation = requestGeneration
        let startedAt = ContinuousClock.now
        let page = try await LXCatalogService.searchWithTotal(
            trimmed, platform: platform, limit: effectiveLimit)
        let result = page.tracks
        let fetchedTotal = page.total
        guard generation == requestGeneration else { return }
        // 深度单调守卫（#97）：并发的浅请求晚落地时不覆盖
        // 已拉深结果（综合 20 与单曲 50 同代际竞态）。
        guard effectiveLimit >= loadedSongLimit || songs.isEmpty else { return }
        songs = result
        if let fetchedTotal { songTotal = fetchedTotal }
        loadedSongLimit = effectiveLimit
        songPage = 1
        songsExhausted = !page.hasMore
        rebuildMetadata(from: result)
        if effectiveLimit >= 50 { loadedTabs.insert(.songs) }
        SearchTimingLog.log(platform: platform, keyword: trimmed,
                            phase: "单曲首屏", startedAt: startedAt)
        prefetchSongCovers()
    }

    /// 歌手/专辑真搜索（综合页与分类页同源，#98）：
    /// 全平台走 LXCatalogService 真搜索（网易云腿
    /// 插件接管时走插件搜索、无插件走官方
    /// type=100/10）；结果写入
    /// searchedArtists/searchedAlbums 后重建合并
    /// （真结果排前、单曲派生补齐）。任一路失败
    /// 静默保留派生结果，不报错、不清空已有真结果。
    private func loadTrueArtistsAlbums(trimmed: String) async {
        // 过期请求守卫：与 loadSongs/loadPlaylistsForAll
        // 同口径，入口捕获代际、落地时比对，旧请求
        // 结果不覆盖新查询（load 内的局部
        // isCurrentRequest 在此作用域不可见）。
        let generation = requestGeneration
        // build132: artists + albums run concurrently.
        // Serially, each could wait out the 405 gate
        // (up to 12s), holding the combined page's
        // TaskGroup open long after the songs section
        // had already failed.
        let artistsTask: Task<[LXCatalogService.LXArtistSummary], Never> = Task {
            await LXCatalogService.searchArtists(trimmed, platform: platform, limit: 50)
        }
        let albumsTask: Task<(albums: [LXCatalogService.LXArtistAlbum], total: Int?), Never> = Task {
            await LXCatalogService.searchAlbumsWithTotal(trimmed, platform: platform, limit: 50)
        }
        let artists = await artistsTask.value
        guard generation == requestGeneration else { return }
        if !artists.isEmpty {
            searchedArtists = artists.map {
                ArtistResult(id: "\($0.source.rawValue)-\($0.id)", name: $0.name,
                             neteaseID: platform == .wy ? Int($0.id) : nil,
                             source: $0.source,
                             avatarURL: $0.avatarURL, providerID: $0.id)
            }
        }
        let albumsPage = await albumsTask.value
        guard generation == requestGeneration else { return }
        if let total = albumsPage.total { albumTotal = total }
        albumPage = 1
        albumsExhausted = albumsPage.albums.count < 50
        let albums = albumsPage.albums
        if !albums.isEmpty {
            searchedAlbums = albums.map {
                AlbumResult(id: "\($0.source.rawValue)-\($0.id)", name: $0.name,
                            artistName: $0.artistName, coverURL: $0.coverURL,
                            neteaseID: platform == .wy ? Int($0.id) : nil,
                            source: $0.source,
                            sourceID: $0.id)
            }
        }
        guard generation == requestGeneration else { return }
        rebuildMetadata(from: songs)
    }

    /// 分类页分页（#97 全面性）：单曲/歌手/专辑页触底拉
    /// 下一页单曲（歌手/专辑由单曲派生，随之扩充），
    /// 页大小 50，平台返回不足一页即耗尽；失败保留
    /// 已加载结果并可重试（哨兵再次出现时重拉）。
    func loadMoreSongs() async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !songsExhausted, !isLoadingMoreSongs,
              !platformUnavailable, !songs.isEmpty else { return }
        isLoadingMoreSongs = true
        defer { isLoadingMoreSongs = false }
        let generation = requestGeneration
        let nextPage = songPage + 1
        do {
            let page = try await LXCatalogService.searchWithTotal(
                trimmed, platform: platform, page: nextPage, limit: 50)
            let result = page.tracks
            let fetchedTotal = page.total
            guard generation == requestGeneration else { return }
            if let fetchedTotal { songTotal = fetchedTotal }
            // Cross-page dedupe by recording identity
            // (build131 review P1-9): an aggregate page
            // may re-represent the same recording via a
            // different source (different playbackKey),
            // so aggregate rows also dedupe on the
            // normalized title|artist key with duration
            // compatibility.
            var seenKeys = Set(songs.map(\.playbackKey))
            var seenRecordings: [(key: String, track: Track)] =
                songs.map { (AggregateSearchService.dedupeKey(for: $0), $0) }
            let fresh = result.filter { candidate in
                guard seenKeys.insert(candidate.playbackKey).inserted else { return false }
                if platform == .aggregate {
                    let key = AggregateSearchService.dedupeKey(for: candidate)
                    let duplicate = seenRecordings.contains { entry in
                        entry.key == key
                            && AggregateSearchService.durationsCompatible(entry.track, candidate)
                    }
                    if duplicate { return false }
                    seenRecordings.append((key, candidate))
                }
                return true
            }
            songs += fresh
            songPage = nextPage
            loadedSongLimit = songs.count
            songsExhausted = !page.hasMore
            // 真专辑同步续拉下一页（聚合专辑分页透传，
            // 单平台同样受益）：新专辑按 id 去重并入
            // searchedAlbums，rebuildMetadata 保留排前。
            if !albumsExhausted {
                let nextAlbumPage = albumPage + 1
                let albumsPage = await LXCatalogService.searchAlbumsWithTotal(
                    trimmed, platform: platform, page: nextAlbumPage, limit: 50)
                guard generation == requestGeneration else { return }
                if let total = albumsPage.total { albumTotal = total }
                albumPage = nextAlbumPage
                albumsExhausted = albumsPage.albums.count < 50
                var albumIDs = Set(searchedAlbums.map { $0.id })
                let freshAlbums = albumsPage.albums.compactMap { album -> AlbumResult? in
                    let result = AlbumResult(
                        id: "\(album.source.rawValue)-\(album.id)", name: album.name,
                        artistName: album.artistName, coverURL: album.coverURL,
                        neteaseID: platform == .wy ? Int(album.id) : nil,
                        source: album.source,
                        sourceID: album.id)
                    return albumIDs.insert(result.id).inserted ? result : nil
                }
                searchedAlbums += freshAlbums
            }
            rebuildMetadata(from: songs)
            storeCurrentSnapshot()
            prefetchSongCovers()
        } catch is CancellationError {
            return
        } catch {
            guard generation == requestGeneration else { return }
            // 解析类失败（平台返回形状对不上/越界）按
            // 耗尽静默停（#98）：保留已加载结果、记
            // 诊断日志，不弹「加载更多失败」打扰用户；
            // 真·网络失败与 405 限流才提示。
            if Self.isParseExhaustion(error) {
                songsExhausted = true
                logLoadMoreExhausted(kind: "单曲", error: error)
                return
            }
            FeedbackCenter.shared.show("加载更多失败：" + error.localizedDescription, kind: .failure)
        }
    }

    /// 加载更多错误分类：平台响应无法识别（解析
    /// 失败/越界）视为已耗尽；网络错误、限流等
    /// 真失败返回 false 走提示。
    private static func isParseExhaustion(_ error: Error) -> Bool {
        if let catalogError = error as? LXCatalogError {
            return catalogError == .invalidResponse
        }
        return false
    }

    private func logLoadMoreExhausted(kind: String, error: Error) {
        DiagnosticLogStore.shared.append(
            level: .warning, category: "搜索",
            message: "加载更多按耗尽停止",
            detail: "kind=\(kind) platform=\(platform.rawValue) query=\(query) error=\(error.localizedDescription)", runCategory: .interface)
    }

    /// 歌单分类页分页：同单曲口径。
    func loadMorePlaylists() async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !playlistsExhausted, !isLoadingMorePlaylists,
              !platformUnavailable, !playlists.isEmpty else { return }
        isLoadingMorePlaylists = true
        defer { isLoadingMorePlaylists = false }
        let generation = requestGeneration
        let nextPage = playlistPage + 1
        do {
            let page = try await LXCatalogService.searchSonglistsWithTotal(
                trimmed, platform: platform, page: nextPage, limit: 50)
            let result = page.playlists
            let fetchedTotal = page.total
            guard generation == requestGeneration else { return }
            if let fetchedTotal { playlistTotal = fetchedTotal }
            var seen = Set(playlists.map { "\($0.source.rawValue)|\($0.id)" })
            let fresh = result.filter {
                seen.insert("\($0.source.rawValue)|\($0.id)").inserted
            }
            playlists += fresh
            playlistPage = nextPage
            loadedPlaylistLimit = playlists.count
            playlistsExhausted = !page.hasMore
            storeCurrentSnapshot()
            prefetchPlaylistCovers()
        } catch is CancellationError {
            return
        } catch {
            guard generation == requestGeneration else { return }
            if Self.isParseExhaustion(error) {
                playlistsExhausted = true
                logLoadMoreExhausted(kind: "歌单", error: error)
                return
            }
            FeedbackCenter.shared.show("加载更多失败：" + error.localizedDescription, kind: .failure)
        }
    }

    /// 首屏封面预取（#97 提速）：结果落地后低优先级预热
    /// 首屏封面，行视图出现时直接命中缓存。
    private func prefetchSongCovers() {
        let urls = songs.prefix(24).compactMap { $0.album.picUrl?.resizedImageURL(160) }
        ImageCache.prefetch(urls: urls, maxPixelSize: 160)
    }

    private func prefetchPlaylistCovers() {
        let urls = playlists.prefix(16).compactMap { $0.coverURL?.resizedImageURL(384) }
        ImageCache.prefetch(urls: urls, maxPixelSize: 384)
    }

    /// 歌手/专辑首屏封面预取（#137）：与单曲/歌单
    /// 同口径，综合页横滑卡与分类页首屏直接命中。
    private func prefetchArtistCovers() {
        let urls = artists.prefix(16).compactMap { $0.avatarURL?.resizedImageURL(384) }
        ImageCache.prefetch(urls: urls, maxPixelSize: 384)
    }

    private func prefetchAlbumCovers() {
        let urls = albums.prefix(16).compactMap { $0.coverURL?.resizedImageURL(384) }
        ImageCache.prefetch(urls: urls, maxPixelSize: 384)
    }

    private func isRateLimitError(_ error: Error) -> Bool {
        // 分区失败已在子任务内捕获限流标志（build126
        // 复核 B1）：HTTP 405 的文本「网络错误 (405)」
        // 不含「频繁/接口错误」，按文本重判会丢退避。
        if let sectionError = error as? SearchSectionError {
            return sectionError.rateLimited
        }
        if LXCatalogService.isRateLimited(error) { return true }
        // The LX layer may wrap the transport error; fall back to the
        // surfaced text so a wrapped 405 still backs off.
        let text = error.localizedDescription
        return text.contains("405") && (text.contains("频繁") || text.contains("接口错误"))
    }

    private func rebuildMetadata(from tracks: [Track]) {
        var artistResults: [ArtistResult] = []
        var albumResults: [AlbumResult] = []
        var seenArtists = Set<String>()
        var seenAlbums = Set<String>()

        for track in tracks {
            let trackSource = platform == .aggregate
                ? (track.source.flatMap { LXCatalogPlatform(rawValue: $0) } ?? .wy)
                : platform
            for artist in track.artists {
                let name = artist.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let key = "\(trackSource.rawValue)|\(name.localizedLowercase)"
                if seenArtists.insert(key).inserted {
                    artistResults.append(ArtistResult(
                        id: key,
                        name: name,
                        neteaseID: artist.id > 0 && trackSource == .wy ? artist.id : nil,
                        source: trackSource,
                        avatarURL: artist.picUrl,
                        providerID: artist.providerID
                            ?? (artist.id > 0 && trackSource != .wy ? String(artist.id) : nil)
                    ))
                } else if let index = artistResults.firstIndex(where: { $0.id == key }) {
                    if artistResults[index].avatarURL == nil, let avatarURL = artist.picUrl {
                        artistResults[index].avatarURL = avatarURL
                    }
                    if artistResults[index].providerID == nil {
                        artistResults[index].providerID = artist.providerID
                            ?? (artist.id > 0 && trackSource != .wy ? String(artist.id) : nil)
                    }
                }
            }

            let albumName = track.album.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !albumName.isEmpty else { continue }
            let albumKey = "\(trackSource.rawValue)|\(albumName.localizedLowercase)|\(track.artistNames.localizedLowercase)"
            guard seenAlbums.insert(albumKey).inserted else { continue }
            let sourceID = [track.sourceMetadata["albumMid"], track.sourceMetadata["albumId"]]
                .compactMap { value -> String? in
                    guard let value, !value.isEmpty else { return nil }
                    return value
                }
                .first ?? (track.album.id > 0 ? String(track.album.id) : nil)
            albumResults.append(AlbumResult(
                id: albumKey,
                name: albumName,
                artistName: track.artistNames,
                coverURL: track.album.picUrl,
                neteaseID: track.album.id > 0 && trackSource == .wy ? track.album.id : nil,
                source: trackSource,
                sourceID: sourceID,
                artistNeteaseID: trackSource == .wy
                    ? track.artists.first(where: { $0.id > 0 })?.id : nil
            ))
        }

        // 真搜索结果（#97）排前保留：分页重建派生数据时
        // 不冲掉平台歌手/专辑真搜索结果。全平台真搜索
        // 结果统一经 searchedArtists 合并（网易云直连
        // 写 artists 的旧路已并入目录入口，不再需要
        // loadedTabs 防覆盖守卫）。
        var seenNames = Set(searchedArtists.map { $0.name.localizedLowercase })
        artists = searchedArtists + artistResults.filter {
            seenNames.insert($0.name.localizedLowercase).inserted
        }
        // 网易云真搜索专辑（AlbumSummary）不带歌手数字 ID，
        // 从派生专辑按专辑 ID 补回「去歌手」所需的
        // artistNeteaseID；同一专辑的派生条目不再重复出现。
        var mergedSearchedAlbums = searchedAlbums
        for index in mergedSearchedAlbums.indices
        where mergedSearchedAlbums[index].artistNeteaseID == nil {
            guard let neteaseID = mergedSearchedAlbums[index].neteaseID,
                  let match = albumResults.first(where: { $0.neteaseID == neteaseID })
            else { continue }
            mergedSearchedAlbums[index].artistNeteaseID = match.artistNeteaseID
        }
        let searchedNeteaseIDs = Set(mergedSearchedAlbums.compactMap { $0.neteaseID })
        var seenAlbumIDs = Set(mergedSearchedAlbums.map { $0.id })
        albums = mergedSearchedAlbums + albumResults.filter { derived in
            if let neteaseID = derived.neteaseID, searchedNeteaseIDs.contains(neteaseID) {
                return false
            }
            return seenAlbumIDs.insert(derived.id).inserted
        }
        prefetchArtistCovers()
        prefetchAlbumCovers()
    }

    // Artist cards use the artwork carried by the search payload
    // itself (MeloX does the same). The earlier per-artist enrichment
    // fired up to eight extra NetEase requests behind every search —
    // the burst that pushed search into the 405 rate limit.
}

/// 搜索作为 TabView 的一个 tab 呈现时没有可 dismiss 的浮层，
/// 由主窗口注入「切回上一个标签页」的动作。
private struct DismissSearchActionKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    var dismissSearchAction: (() -> Void)? {
        get { self[DismissSearchActionKey.self] }
        set { self[DismissSearchActionKey.self] = newValue }
    }
}

struct SearchView: View {
    @State private var model: SearchViewModel
    @State private var history = SearchHistoryStore.shared
    @State private var recent = RecentSearchStore.shared
    private var favorites = FavoritesStore.shared
    private var player: PlayerService { PlayerService.shared }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dismissSearchAction) private var dismissSearchAction
    @Environment(\.openPluginManager) private var openPluginManager
    @Environment(\.colorScheme) private var colorScheme
    /// tab 过渡背板抵消位移（fix186）：进出搜索
    /// 过渡时壁纸背板反向抵消整栈微移、保持静止。
    @Environment(\.tabBackdropCounterOffsetX) private var backdropCounterOffsetX
    /// 查询的唯一事实源：系统搜索条直接绑它，模型只接收
    /// 同步后的值做数据层工作，不再有第二份查询状态。
    @State private var searchText: String = ""
    @FocusState private var searchFieldFocused: Bool
    /// fix220：页内搜索条激活态（条上移顶部行、平台
    /// 胶囊形变 × 球、分段条出现）。与键盘焦点分离：
    /// 滚动收键盘只失焦、激活态保留，点 × 才回落。
    @State private var searchBarActivated = false
    /// 头部区高度（fix220，头部区经 preference 上报）：
    /// 分类吸顶条据此让位，初值展开态 103。
    @State private var headerZoneHeight: CGFloat = 103
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 搜索条形变动画（量测 0.22s，Reduce Motion 时
    /// 降级近瞬时）。
    private var searchActivationAnimation: Animation {
        Theme.Animation.gated(
            .spring(response: 0.22, dampingFraction: 0.85),
            reduceMotion: reduceMotion)
    }

    /// iOS tab 根页走页内搜索条头部区（fix220）；macOS
    /// 与 push/盖层形态维持原路径。
    private var usesHeaderZone: Bool {
        #if os(iOS)
        return isTabRoot
        #else
        return false
        #endif
    }
    /// iPad 布局（与头部区修饰符同口径按 idiom 判）：
    /// iPad 头部无标题行、无平台分段条、无 × 回落球，
    /// 平台胶囊常驻、搜索条恒玻璃，激活态在 iPad 上
    /// 没有任何视觉形态与退出入口，空查询内容不随
    /// 激活态切换、恒显根页三板块（平台提示+搜索
    /// 历史+热搜词），否则搜索后清空查询会残留在
    /// 只剩「最近搜索」的激活空态且无处回落。
    private var isPadLayout: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad
        #else
        return false
        #endif
    }
    /// 长按菜单触发的批量下载（取到曲目后呈现下载页）。
    @State private var downloadSheetTracks: [Track] = []
    @State private var showDownloadSheet = false
    /// 歌手/专辑/歌单分类页格状/列表切换（#97，全局一份
    /// 持久化，三类共用；综合页横滑预览恒为卡片）。
    @AppStorage("cyanic.searchResultLayout") private var resultLayout = "grid"

    private var resultLayoutIsList: Bool { resultLayout == "list" }
    /// 长按菜单触发的歌手简介页。
    @State private var infoArtist: SearchViewModel.ArtistResult?
    /// 收藏/关注切换进行中标记（防连点重复写官方）。
    @State private var collectBusyKeys: Set<String> = []

    /// tab 根页/全屏盖层关闭回调（保留给盖层形态的关闭
    /// 按钮兜底；tab 根页返回走系统搜索取消与切 tab）。
    private let onClose: (() -> Void)?
    /// 被 push 进已有导航栈时为 false：同一栈内只能有一个
    /// 系统 searchable，两个 UISearchController 争抢导航栏
    /// 内联搜索框会触发 “already borrowed” 崩溃；false 时
    /// 改用顶部自绘搜索条。
    private let usesSystemSearchField: Bool
    /// 全屏盖层形态显示右上关闭按钮。
    private let showsCloseButton: Bool

    init(query: String, onClose: (() -> Void)? = nil,
         usesSystemSearchField: Bool = true,
         showsCloseButton: Bool = false) {
        _model = State(initialValue: SearchViewModel(query: query))
        _searchText = State(initialValue: query)
        self.onClose = onClose
        self.usesSystemSearchField = usesSystemSearchField
        self.showsCloseButton = showsCloseButton
    }

    /// 是否搜索 tab 根页形态（系统搜索条 + 大标题头）。
    private var isTabRoot: Bool { usesSystemSearchField && !showsCloseButton }

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        searchScrollView
            // 搜索页背景先行铺满（fix180）：tab 根页形态
            // 自带与其它 tab 同源的统一背板，进出搜索的
            // 过渡首帧即不透明同口径背景，不等系统搜索
            // 呈现与容器背景的时序、不露窗体底色。push
            // 形态不加（所在栈容器背景已同口径）。
            .background {
                if isTabRoot {
                    // 背板抵消位移（fix186）：壁纸静止、
                    // 内容微移；露边带由栈外同源静态
                    // 背板补齐（同图同框）。
                    AppWallpaperBackdropView(resolvedColorScheme: colorScheme)
                        .offset(x: backdropCounterOffsetX)
                }
            }
            .modifier(SearchSystemFieldModifier(
                isEnabled: usesSystemSearchField && !usesHeaderZone,
                text: $searchText,
                focused: $searchFieldFocused
            ))
            .onSubmit(of: .search) {
                submitSearchAfterInputMethodCommits()
            }
            .onChange(of: searchText) { oldValue, newValue in
                model.setQuery(newValue)
                // 搜索后返回根页：已提交查询被清空且键盘
                // 已收（performSearch 后失焦、点条内 × 清词
                // 不获焦）时回落激活态，恢复根页三板块与
                // 未激活头部；编辑中（获焦）删空词条是改
                // 词重搜，保留激活态与最近搜索，不回落。
                // 此前清词只清 searchText，searchBarActivated
                // 残留 true，空查询落进只剩「最近搜索」的
                // 激活空态（iPad 无 × 球更是无处回落）。
                let wasNonEmpty = !oldValue
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let isNowEmpty = newValue
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if wasNonEmpty, isNowEmpty, !searchFieldFocused,
                   usesHeaderZone, searchBarActivated {
                    deactivateSearchBar()
                }
            }
            .onChange(of: searchFieldFocused) { _, focused in
                // 页内条获焦即激活（点条/程序化聚焦同路）：
                // 形变与键盘同事务起升。系统搜索条形态
                // （macOS）不走激活态。
                guard focused, usesHeaderZone, !searchBarActivated else { return }
                withAnimation(searchActivationAnimation) {
                    searchBarActivated = true
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .echoOpenSearch)) { _ in
                // 程序化打开全站搜索（详情页搜索球等入口）：
                // 清空查询进干净根页；点底栏搜索球切 tab
                // 不走这条通知，查询与结果原样保留。
                searchText = ""
                searchFieldFocused = false
                withAnimation(searchActivationAnimation) {
                    searchBarActivated = false
                }
            }
            .task(id: "\(model.tab.rawValue)-\(model.platform.rawValue)-\(trimmedQuery)-\(model.platform.isPluginAvailable)-\(model.hotPlatform.isPluginAvailable)") {
                if trimmedQuery.isEmpty {
                    await model.loadHotKeywords(platform: model.hotPlatform)
                } else {
                    // 防抖只约束新关键词（#97 提速）：切分类/
                    // 切平台而词未变时立即加载，不再白等。
                    // 网易云保留 550ms（405 红线）；其余平台
                    // 300ms（有在途合并+取消兜底，无 405 风险）。
                    if model.shouldDebounce(query: trimmedQuery) {
                        try? await Task.sleep(for: .milliseconds(model.platform == .wy ? 550 : 300))
                        guard !Task.isCancelled else { return }
                        model.markDebounced(query: trimmedQuery)
                    }
                    await model.load(tab: model.tab)
                }
            }
            .onPreferenceChange(SearchHeaderZoneHeightKey.self) { height in
                if height > 0, abs(height - headerZoneHeight) > 0.5 {
                    headerZoneHeight = height
                }
            }
            .sheet(isPresented: $showDownloadSheet) {
                DownloadOptionsSheet(tracks: downloadSheetTracks)
            }
            .sheet(item: $infoArtist) { artist in
                SearchArtistInfoSheet(artist: artist)
            }
            .onAppear {
                // 从详情页返回搜索结果页（已有非空结果）或激活空
                // 查询态：确保键盘不会按旧焦点状态自动重新弹起。
                if searchBarActivated || !trimmedQuery.isEmpty {
                    dismissSearchKeyboard()
                }
            }
    }

    // MARK: - Scroll container

    /// 结果页顶部锚点（build130）：综合页点分区箭头（或
    /// 切分类）跳到分类界面时滚回顶部，不从中间看起。
    private static let resultsTopAnchor = "search-results-top"

    @ViewBuilder
    private var searchScrollView: some View {
        let scroll = ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.Spacing.section) {
                    Color.clear
                        .frame(height: 0)
                        // 抵消 LazyVStack spacing（section=20，
                        // #138 由 22 归一、抵消值同步）：零高
                        // 锚点不应把内容整体下移（build130
                        // 复核 P3-11）。
                        .padding(.bottom, -20)
                        .id(Self.resultsTopAnchor)
                    if trimmedQuery.isEmpty {
                        // 激活空态只剩「最近搜索」是 iPhone
                        // 页内条形变的一部分（配分段条与
                        // × 回落球）；iPad 无此形态，空查询
                        // 恒显根页三板块（见 isPadLayout）。
                        if usesHeaderZone && searchBarActivated && !isPadLayout {
                            recentSearchContent
                        } else {
                            rootContent
                        }
                    } else {
                        resultsContent
                    }
                    PlayerClearanceSpacer()
                }
                .padding(.top, Theme.Spacing.md)
                .padding(.bottom, Theme.Spacing.wide)
            }
            // 分类滑块吸顶（#138 B1）：悬浮玻璃条在
            // 折叠小标题栏下方钉住，判定状态在修饰符
            // 子树内、本页 body 不随滚动帧重算；挂在
            // tabRootHeader 内侧，与广场吸顶同序。
            .modifier(SearchCategoryStickyModifier(
                topBarHeight: usesHeaderZone ? headerZoneHeight : 44
            ) {
                categoryRowFloating
            })
            .onChange(of: model.tab) { _, _ in
                #if os(iOS)
                Haptics.selectionHaptic()
                #endif
                // build130：四分区箭头与分类滑块都只改
                // model.tab，统一在此回顶；分类数据已在
                // 模型内，回顶同帧换内容不闪白。瞬间跳
                // 转不用动画，避免懒加载高度变化中途
                // 落点漂移。
                guard !trimmedQuery.isEmpty else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    proxy.scrollTo(Self.resultsTopAnchor, anchor: .top)
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .top) {
            if !isTabRoot {
                inlineSearchBar
                    .padding(.bottom, Theme.Spacing.md)
                    .cyanStaticSurface(in: Rectangle())
            }
        }

        if isTabRoot {
            #if os(iOS)
            scroll.modifier(SearchHeaderZoneModifier(
                searchText: $searchText,
                focused: $searchFieldFocused,
                activated: $searchBarActivated,
                platform: platformBinding,
                queryIsEmpty: trimmedQuery.isEmpty,
                activationAnimation: searchActivationAnimation,
                onSubmit: { submitSearchAfterInputMethodCommits() },
                onActivate: { activateSearchBar() },
                onDeactivate: { deactivateSearchBar() }
            ))
            #else
            // 非 iOS 的 tabRootHeader 不渲染尾随控件，
            // 平台胶囊改挂工具栏，避免 macOS 失去切换入口。
            scroll.tabRootHeader(title: "搜索")
                .toolbar {
                    ToolbarItem(placement: .primaryAction) { platformBall }
                }
            #endif
        } else {
            scroll
                .navigationTitle("搜索")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    #if os(iOS)
                    ToolbarItem(placement: .topBarTrailing) { platformBall }
                    #else
                    ToolbarItem(placement: .primaryAction) { platformBall }
                    #endif
                    if showsCloseButton {
                        #if os(iOS)
                        ToolbarItem(placement: .topBarTrailing) {
                            closeButton
                        }
                        #else
                        ToolbarItem(placement: .primaryAction) {
                            closeButton
                        }
                        #endif
                    }
                }
        }
    }

    private var closeButton: some View {
        Button {
            close()
        } label: {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 22))
                .foregroundStyle(.secondary)
        }
        .accessibilityLabel("关闭搜索")
    }

    private func close() {
        if let onClose {
            onClose()
        } else if let dismissSearchAction {
            dismissSearchAction()
        } else {
            dismiss()
        }
    }

    /// 搜索平台切换胶囊：搜索页右上角原生液态玻璃
    /// 小胶囊，内左侧平台字形 + 平台文字（聚合无字形、
    /// 只放文字），最右小箭头作展开指示；点按展开系统
    /// 菜单切换（build131：入口从结果页平台横排改到
    /// 搜索页右上角，结果页不再有平台切换板块）。
    /// tab 根页经 tabRootHeader 尾随位渲染（折叠时
    /// 平滑落到小标题栏行位），push/盖层形态经工具栏
    /// 尾随位渲染，两形态共用同一实例定义。
    private var platformBall: some View {
        Menu {
            Picker("搜索平台", selection: platformBinding) {
                ForEach(LXCatalogPlatform.searchCases) { platform in
                    platformMenuLabel(platform)
                        .tag(platform)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: Theme.Spacing.sm) {
                if model.platform != .aggregate {
                    PlatformGlyph(platform: model.platform, size: 15)
                }
                Text(model.platform.displayName)
                    .font(AppFont.font(size: 13, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, Theme.Spacing.xl)
            .frame(height: 34)
            .contentShape(Capsule())
            .compatGlass(interactive: true, in: Capsule())
            .animation(Theme.Animation.springSnappy, value: model.platform)
        }
        .accessibilityLabel("切换搜索平台，当前\(model.platform.displayName)")
        .accessibilityHint("点按展开平台菜单")
    }

    /// 平台单选绑定：写入走 switchPlatform（守卫同值、
    /// 持久化、反馈条），系统 inline Picker 负责选中
    /// 项的单对号呈现。
    private var platformBinding: Binding<LXCatalogPlatform> {
        Binding(
            get: { model.platform },
            set: { switchPlatform(to: $0) }
        )
    }

    /// 菜单项：图标 + 文字（聚合无字形、纯文字带默认
    /// 标识）。
    @ViewBuilder
    private func platformMenuLabel(_ platform: LXCatalogPlatform) -> some View {
        if platform == .aggregate {
            Text("聚合 · 默认")
        } else {
            Label {
                Text(platform.displayName)
            } icon: {
                PlatformGlyph(platform: platform, size: 18)
            }
        }
    }

    private func switchPlatform(to platform: LXCatalogPlatform) {
        guard platform != model.platform else { return }
        model.setPlatform(platform)
        FeedbackCenter.shared.show("已切换到\(platform.displayName)", kind: .info)
    }

    /// 被 push 形态的顶部自绘搜索条（系统搜索条只在搜索
    /// tab 根页与盖层形态使用）。
    private var inlineSearchBar: some View {
        HStack(spacing: Theme.Spacing.lg) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(.secondary)
            TextField("搜索歌曲、歌手、专辑或歌单", text: $searchText)
                .focused($searchFieldFocused)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { submitSearchAfterInputMethodCommits() }
            if !trimmedQuery.isEmpty {
                Button {
                    performSearch()
                } label: {
                    Image(systemName: "arrow.right.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("开始搜索")
            }
        }
        .padding(.horizontal, Theme.Spacing.page)
        .frame(minHeight: 52)
        .compatGlass(interactive: true, in: RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.top, Theme.Spacing.xs)
    }

    // MARK: - Root page (history + hot words)

    @ViewBuilder
    private var rootContent: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.wide) {
            // 2026-12-28：去掉顶部「当前搜索源」提示行，下方
            // 内容自动上移补位（搜索源切换走右上角平台胶囊）。
            if !recent.items.isEmpty {
                historySection
            }
            // 热搜区三态（#137 B5）：有词显示词表，
            // 加载中占位防整区弹出挤动，失败给重试
            // 入口，不再静默消失。
            if !model.hotKeywords.isEmpty {
                hotSection
            } else if model.hotKeywordsLoading {
                hotLoadingSection
            } else if model.hotKeywordsFailed {
                hotFailedSection
            }
            if recent.items.isEmpty, model.hotKeywords.isEmpty,
               !model.hotKeywordsLoading, !model.hotKeywordsFailed {
                EmptyStateView(icon: "magnifyingglass", title: "搜索歌曲、歌手、专辑或歌单")
                    .frame(minHeight: 300)
            }
        }
        // tab 根页头部区已给出条下间距，根内容不再叠
        // 顶部留白；push 形态保持原间距。
        .padding(.top, isTabRoot ? Theme.Spacing.none : Theme.Spacing.xxl)
    }

    /// 激活空查询态的最近搜索（fix220）：结构化卡片行，
    /// 下方照常渲染热搜三态（2026-12-28 修复：此前有最近
    /// 搜索时只显示卡片，下方整片空白、不显示热搜）。
    @ViewBuilder
    private var recentSearchContent: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.wide) {
            if !recent.items.isEmpty {
                historySection
            }
            if !model.hotKeywords.isEmpty {
                hotSection
            } else if model.hotKeywordsLoading {
                hotLoadingSection
            } else if model.hotKeywordsFailed {
                hotFailedSection
            }
            if recent.items.isEmpty, model.hotKeywords.isEmpty,
               !model.hotKeywordsLoading, !model.hotKeywordsFailed {
                EmptyStateView(icon: "magnifyingglass", title: "搜索歌曲、歌手、专辑或歌单")
                    .frame(minHeight: 300)
            }
        }
        .padding(.top, isTabRoot ? Theme.Spacing.none : Theme.Spacing.xxl)
    }

    /// 最近搜索：横向可滑小卡片（图 2 样式），内容为搜索
    /// 结果里点过的单曲/歌手/歌单/专辑。
    private var historySection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
            HStack(alignment: .firstTextBaseline) {
                Text("最近搜索")
                    .font(AppFont.font(.title3, weight: .semibold))
                Spacer()
                Button("清空") { recent.clear() }
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, Theme.Layout.contentInset)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Spacing.md) {
                    ForEach(recent.items) { item in
                        RecentSearchCard(item: item, onOpen: { dismissSearchKeyboard() }) {
                            playRecentTrack(item)
                        }
                        .contextMenu {
                            Button("删除这条历史", role: .destructive) {
                                recent.remove(item)
                            }
                        }
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
    }

    private func playRecentTrack(_ item: RecentSearchItem) {
        guard let track = item.track else { return }
        player.play(tracks: [track], source: .none, startAt: track, context: nil)
    }

    /// 记录搜索里点播的单曲（TrackListView.onTrackPlayed 回调）。
    private func recordRecentTrack(_ track: Track) {
        let source = (track.source ?? track.sourceMetadata["source"] ?? "wy").lowercased()
        recent.record(RecentSearchItem(
            id: "track|\(track.playbackKey)",
            kind: .track,
            title: track.name,
            artworkURL: track.album.picUrl,
            platform: source,
            track: track,
            neteaseID: nil,
            providerID: nil,
            artistName: track.artistNames))
    }

    private func recordRecentArtist(_ artist: SearchViewModel.ArtistResult) {
        let source = artist.source.rawValue
        let identity = artist.neteaseID.map { String($0) } ?? artist.providerID ?? artist.name
        recent.record(RecentSearchItem(
            id: "artist|\(source)|\(identity)",
            kind: .artist,
            title: artist.name,
            artworkURL: artist.avatarURL,
            platform: source,
            track: nil,
            neteaseID: artist.neteaseID,
            providerID: artist.providerID,
            artistName: nil))
    }

    private func recordRecentPlaylist(_ playlist: LXPlaylistSummary) {
        recent.record(RecentSearchItem(
            id: "playlist|\(playlist.source.rawValue)|\(playlist.id)",
            kind: .playlist,
            title: playlist.name,
            artworkURL: playlist.coverURL,
            platform: playlist.source.rawValue,
            track: nil,
            neteaseID: nil,
            providerID: playlist.id,
            artistName: nil))
    }

    private func recordRecentAlbum(_ album: SearchViewModel.AlbumResult) {
        let source = album.source.rawValue
        let identity = album.collectID ?? album.name
        recent.record(RecentSearchItem(
            id: "album|\(source)|\(identity)",
            kind: .album,
            title: album.name,
            artworkURL: album.coverURL,
            platform: source,
            track: nil,
            neteaseID: album.neteaseID,
            providerID: album.sourceID,
            artistName: album.artistName))
    }

    /// 热搜区标题行（平台切换菜单 + 热搜词）：词表、
    /// 加载占位、失败态三态共用，状态切换时标题
    /// 位置不动（#137 B5）。
    private var hotSectionHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.md) {
                // 平台标识在「热搜词」字样前面，点击切换
                // 相应平台的热搜词。
                Menu {
                    ForEach(LXCatalogPlatform.switcherCases) { platform in
                        Button {
                            model.setHotPlatform(platform)
                        } label: {
                            if model.hotPlatform == platform {
                                Label {
                                    Text(platform.displayName).fontWeight(.semibold)
                                } icon: {
                                    PlatformGlyph(platform: platform, size: 18)
                                }
                            } else {
                                Label {
                                    Text(platform.displayName)
                                } icon: {
                                    PlatformGlyph(platform: platform, size: 18)
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: Theme.Spacing.sm) {
                        PlatformGlyph(platform: model.hotPlatform, size: 21)
                            .foregroundStyle(.primary)
                        Text("热搜")
                            .font(AppFont.font(.title3, weight: .semibold))
                            .foregroundStyle(.primary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("切换热搜平台，当前\(model.hotPlatform.displayName)")
                Spacer(minLength: Theme.Spacing.none)
        }
    }

    private var hotSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
            hotSectionHeader

            // 竖排列表：一行一个词条，按官方排名往下排；
            // 词条经模型清洗已去重，词条本身即稳定唯一键。
            VStack(spacing: Theme.Spacing.none) {
                ForEach(Array(model.hotKeywords.enumerated()), id: \.element) { index, keyword in
                    Button {
                        performSearch(keyword)
                    } label: {
                        HStack(spacing: Theme.Spacing.xl) {
                            Text("\(index + 1)")
                                .font(AppFont.font(size: 13, weight: .bold).monospacedDigit())
                                .foregroundStyle(index < 3 ? Theme.accent : .secondary)
                                .frame(width: 24, alignment: .leading)
                            Text(keyword)
                                .font(AppFont.font(size: 16))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: Theme.Spacing.none)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if index < model.hotKeywords.count - 1 {
                        Divider().padding(.leading, 36)
                    }
                }
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    /// 热搜加载占位（#137 B5）：标题行 + 六行词条
    /// 骨架预留高度，词表落地时原地替换、不整区
    /// 弹出挤动历史区与下方空态。
    private var hotLoadingSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
            hotSectionHeader
            VStack(spacing: Theme.Spacing.none) {
                ForEach(0..<6, id: \.self) { index in
                    HStack(spacing: Theme.Spacing.xl) {
                        RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous)
                            .fill(.quaternary)
                            .frame(width: 18, height: 13)
                        RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous)
                            .fill(.quaternary)
                            .frame(width: index.isMultiple(of: 2) ? 150 : 110, height: 16)
                        Spacer(minLength: Theme.Spacing.none)
                    }
                    .frame(minHeight: 44)
                    if index < 5 {
                        Divider().padding(.leading, 36)
                    }
                }
            }
            .accessibilityHidden(true)
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    /// 热搜失败态（#137 B5）：保留标题行与平台
    /// 切换，失败说明 + 重试入口，不静默消失。
    /// 无插件时改不可用提示（阶段4）：不报网络
    /// 错误，给去插件管理入口。
    private var hotFailedSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
            hotSectionHeader
                .padding(.horizontal, Theme.Layout.contentInset)
            if !model.hotPlatform.isPluginAvailable {
                HStack(spacing: Theme.Spacing.lg) {
                    Image(systemName: "puzzlepiece.extension")
                        .foregroundStyle(.secondary)
                    Text("\(model.hotPlatform.displayName)插件未启用，启用后显示热搜")
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: Theme.Spacing.md)
                    Button("去插件管理") { openPluginManager() }
                        .font(AppFont.font(.footnote, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                }
                .padding(.horizontal, Theme.Spacing.xxl)
                .padding(.vertical, Theme.Spacing.xl)
                .background(.quaternary.opacity(0.4),
                            in: RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
                .padding(.horizontal, Theme.Layout.contentInset)
            } else {
                sectionRetryBar(message: "热搜加载失败，请检查网络后重试") {
                    model.retryHotKeywords()
                }
            }
        }
    }

    // MARK: - Results page

    @ViewBuilder
    private var resultsContent: some View {
        categoryRow

        if model.platformUnavailable {
            PlatformUnavailableView(platformName: model.platform.displayName)
                .frame(minHeight: 300)
        } else if !model.hasAttemptedSearch || (model.isLoading && currentEmpty) {
            SearchSkeletonView(tab: model.tab, caption: model.retryNoticeForCurrentTab)
        } else if let errorMessage = model.errorMessage, currentEmpty {
            searchErrorState(errorMessage)
        } else {
            tabContent
        }
    }

    /// 横向分类：与资料库同款系统分段选择器（iOS 26
    /// 液态玻璃滑块，可点选也可拖动滑动选择，滑块跟手
    /// 拉伸、松手吸附到最近项）。切换只改 model.tab，
    /// 已加载分类数据保留不重发请求。内嵌条在滚动流
    /// 内并上报位置，滚过折叠小标题栏下沿后吸顶浮动
    /// 条接管（#138 B1，参照歌单广场吸顶做法）；搜索
    /// 根页（未搜索态）不渲染本行、浮动条随之隐藏。
    private var categoryRow: some View {
        categoryRowContent
            .padding(.horizontal, Theme.Layout.contentInset)
            // 内嵌条位置上报（吸顶判定）：坐标系与
            // SearchCategoryStickyModifier 的 ZStack
            // 同名，帧变化只驱动浮动条子树。
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: SearchCategoryBarFrameKey.self,
                        value: geometry.frame(in: .named("searchRoot")))
                }
            }
    }

    /// 吸顶浮动条：与内嵌条同一控件组（状态全在
    /// 模型/页面存储里、两处同步），外加玻璃容器
    /// 垫底，钉在折叠小标题栏下方时内容从其下滚过
    /// 仍可读；长列表中段可直接切分类与格状/列表。
    private var categoryRowFloating: some View {
        categoryRowContent
            .padding(.horizontal, Theme.Spacing.xl)
            .padding(.vertical, Theme.Spacing.sm)
            .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
            .padding(.horizontal, Theme.Spacing.page)
    }

    private var categoryRowContent: some View {
        HStack(spacing: Theme.Spacing.lg) {
            Picker("搜索分类", selection: $model.tab) {
                ForEach(SearchViewModel.Tab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            // 格状/列表切换钮：仅歌手/专辑/歌单分类页出现。
            if model.tab == .artists || model.tab == .albums || model.tab == .playlists {
                Button {
                    withAnimation(Theme.Animation.springSnappy) {
                        resultLayout = resultLayoutIsList ? "grid" : "list"
                    }
                } label: {
                    Image(systemName: resultLayoutIsList ? "square.grid.2x2" : "list.bullet")
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: 36, height: 36)
                        .background(.quaternary.opacity(0.4), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(resultLayoutIsList ? "切换为格状" : "切换为列表")
            }
        }
    }

    /// 分页哨兵：滚到列表底部触发下一页；加载中显示
    /// 转圈，耗尽后不占位。
    @ViewBuilder
    private func loadMoreSentinel(isLoading: Bool, exhausted: Bool,
                                  load: @escaping () async -> Void) -> some View {
        if isLoading {
            HStack(spacing: Theme.Spacing.md) {
                ProgressView()
                Text("加载更多…")
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Spacing.xl)
        } else if !exhausted {
            Color.clear
                .frame(height: 1)
                .onAppear {
                    Task { await load() }
                }
        }
    }

    private func searchErrorState(_ message: String) -> some View {
        VStack(spacing: Theme.Spacing.xl) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(Theme.accent)
            Text("搜索暂时不可用")
                .font(AppFont.font(.headline))
            Text(message)
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("重新搜索") {
                Task { await model.load(tab: model.tab, force: true) }
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, minHeight: 300)
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private var currentEmpty: Bool {
        switch model.tab {
        case .all: return model.songs.isEmpty && model.artists.isEmpty && model.albums.isEmpty && model.playlists.isEmpty
        case .songs: return model.songs.isEmpty
        case .artists: return model.artists.isEmpty
        case .albums: return model.albums.isEmpty
        case .playlists: return model.playlists.isEmpty
        }
    }

    /// 分类页左上角计数行（build127）：只在结果区
    /// 呈现（骨架期不显示假数），文案走模型通用
    /// countText 口径。
    private func countRow(_ text: String) -> some View {
        HStack {
            Text(verbatim: text)
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.bottom, Theme.Spacing.md)
    }

    @ViewBuilder
    private var tabContent: some View {
        switch model.tab {
        case .all:
            if !model.songs.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                    SectionHeader(title: "单曲", subtitle: model.songCountText) { model.tab = .songs }
                        .padding(.horizontal, Theme.Layout.contentInset)
                    // 综合页单曲最多露 8 首，按平台官方
                    // 返回顺序；点播队列接板块全部曲目
                    // 并定位被点那首（#138 B9，用户
                    // 2026-12-18 拍板），不再 8 首播完即止。
                    TrackListView(tracks: Array(model.songs.prefix(8)),
                                  queueTracks: model.songs,
                                  style: .search,
                                  showsSummary: false,
                                  showsBatchDownload: false,
                                  registersAlbumZoomSources: true,
                                  showsDestinationEntries: true,
                                  onTrackPlayed: {
                                      dismissSearchKeyboard()
                                      recordRecentTrack($0)
                                  })
                        .padding(.horizontal, Theme.Layout.contentInset - 10)
                }
            }
            if !model.artists.isEmpty {
                Shelf(title: "歌手", seeAll: { model.tab = .artists }) {
                    artistCards(model.artists.prefix(8))
                }
            }
            if !model.albums.isEmpty {
                Shelf(title: "专辑", subtitle: model.albumCountText, seeAll: { model.tab = .albums }) {
                    albumCards(model.albums.prefix(8))
                }
            }
            if !model.playlists.isEmpty {
                Shelf(title: "歌单", subtitle: model.playlistCountText, seeAll: { model.tab = .playlists }) {
                    playlistCards(model.playlists.prefix(8))
                }
            } else if model.isLoading, model.playlistsError == nil {
                // 歌单分区骨架（#97）：单曲先画、歌单在途时
                // 占位，不再整区弹出跳动。
                VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                    SectionHeader(title: "歌单") { model.tab = .playlists }
                        .padding(.horizontal, Theme.Layout.contentInset)
                    HStack(spacing: Theme.Spacing.xl) {
                        ForEach(0..<3, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                                .fill(.quaternary.opacity(0.35))
                                .frame(width: 140, height: 140)
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
            } else if let playlistsError = model.playlistsError {
                sectionRetryBar(message: playlistsError) {
                    Task { await model.load(tab: .all, force: true) }
                }
            }
            if currentEmpty, !model.isLoading {
                EmptyStateView(icon: "magnifyingglass",
                               title: "没有找到「\(trimmedQuery)」相关内容")
                    .frame(minHeight: 300)
            }
        case .songs:
            if model.songs.isEmpty, !model.isLoading {
                EmptyStateView(icon: "magnifyingglass",
                               title: "没有找到「\(trimmedQuery)」相关歌曲")
                    .frame(minHeight: 300)
            } else {
                if !model.songs.isEmpty {
                    countRow(model.songCountText)
                }
                TrackListView(tracks: model.songs,
                              style: .search,
                              showsSummary: false,
                              showsBatchDownload: false,
                              // Progressive rendering (perf fix
                              // 2.15): paged results paint in
                              // batches of 80 like playlist
                              // detail; the play queue still
                              // uses the full song list.
                              progressiveBatchSize: 80,
                              registersAlbumZoomSources: true,
                              showsDestinationEntries: true,
                              onTrackPlayed: {
                                  dismissSearchKeyboard()
                                  recordRecentTrack($0)
                              })
                    .padding(.horizontal, Theme.Layout.contentInset - 10)
                loadMoreSentinel(isLoading: model.isLoadingMoreSongs,
                                 exhausted: model.songsExhausted) {
                    await model.loadMoreSongs()
                }
            }
        case .artists:
            if model.artists.isEmpty, !model.isLoading {
                EmptyStateView(icon: "magnifyingglass",
                               title: "没有找到「\(trimmedQuery)」相关歌手")
                    .frame(minHeight: 300)
            } else {
                if resultLayoutIsList {
                    artistRows(model.artists)
                        .padding(.horizontal, Theme.Layout.contentInset)
                } else {
                    CardGrid(minWidth: 140) {
                        artistCards(model.artists)
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
                if model.platform != .wy {
                    loadMoreSentinel(isLoading: model.isLoadingMoreSongs,
                                     exhausted: model.songsExhausted) {
                        await model.loadMoreSongs()
                    }
                }
            }
        case .albums:
            if model.albums.isEmpty, !model.isLoading {
                EmptyStateView(icon: "magnifyingglass",
                               title: "没有找到「\(trimmedQuery)」相关专辑")
                    .frame(minHeight: 300)
            } else {
                if !model.albums.isEmpty {
                    countRow(model.albumCountText)
                }
                if resultLayoutIsList {
                    albumRows(model.albums)
                        .padding(.horizontal, Theme.Layout.contentInset)
                } else {
                    CardGrid {
                        albumCards(model.albums)
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
                loadMoreSentinel(isLoading: model.isLoadingMoreSongs,
                                 exhausted: model.songsExhausted) {
                    await model.loadMoreSongs()
                }
            }
        case .playlists:
            if model.playlists.isEmpty, !model.isLoading {
                EmptyStateView(icon: "magnifyingglass",
                               title: "没有找到「\(trimmedQuery)」相关歌单")
                    .frame(minHeight: 300)
            } else {
                if !model.playlists.isEmpty {
                    countRow(model.playlistCountText)
                }
                if resultLayoutIsList {
                    playlistRows(model.playlists)
                        .padding(.horizontal, Theme.Layout.contentInset)
                } else {
                    CardGrid {
                        playlistCards(model.playlists)
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
                loadMoreSentinel(isLoading: model.isLoadingMorePlaylists,
                                 exhausted: model.playlistsExhausted) {
                    await model.loadMorePlaylists()
                }
            }
        }
    }

    /// 分区失败小重试条：只占该分区位置，不整页报错。
    private func sectionRetryBar(message: String, retry: @escaping () -> Void) -> some View {
        HStack(spacing: Theme.Spacing.lg) {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(.secondary)
            Text(message)
                .font(AppFont.font(.footnote))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: Theme.Spacing.md)
            Button("重试", action: retry)
                .font(AppFont.font(.footnote, weight: .semibold))
                .foregroundStyle(Theme.accent)
        }
        .padding(.horizontal, Theme.Spacing.xxl)
        .padding(.vertical, Theme.Spacing.xl)
        .background(.quaternary.opacity(0.4),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    // MARK: - Cards

    private func artistCards(_ items: some Collection<SearchViewModel.ArtistResult>) -> some View {
        let allItems = Array(items)
        return ForEach(Array(allItems.enumerated()), id: \.element.id) { index, artist in
            SearchArtistCard(
                artist: artist,
                destination: artistDestination(artist),
                isFollowed: isArtistFollowed(artist),
                onOpen: {
                    dismissSearchKeyboard()
                    recordRecentArtist(artist)
                }
            ) {
                artistMenuItems(artist)
            }
            .equatable()
            .onAppear { prefetchArtistWindow(from: index, in: allItems, maxPixelSize: 384) }
        }
    }

    /// 滚动窗口预取（#137）：当前格之后 16 张封面
    /// 提前进缓存，快速滚动不闪块；内存已驻留的
    /// 封面在预取内直接跳过。
    private func prefetchArtistWindow(
        from index: Int, in items: [SearchViewModel.ArtistResult], maxPixelSize: Int
    ) {
        let window = items.dropFirst(index + 1).prefix(16)
        let urls = window.compactMap { $0.avatarURL?.resizedImageURL(maxPixelSize) }
        ImageCache.prefetch(urls: urls, maxPixelSize: maxPixelSize)
    }

    private func prefetchAlbumWindow(
        from index: Int, in items: [SearchViewModel.AlbumResult], maxPixelSize: Int
    ) {
        let window = items.dropFirst(index + 1).prefix(16)
        let urls = window.compactMap { $0.coverURL?.resizedImageURL(maxPixelSize) }
        ImageCache.prefetch(urls: urls, maxPixelSize: maxPixelSize)
    }

    private func prefetchPlaylistWindow(
        from index: Int, in items: [LXPlaylistSummary], maxPixelSize: Int
    ) {
        let window = items.dropFirst(index + 1).prefix(16)
        let urls = window.compactMap { $0.coverURL?.resizedImageURL(maxPixelSize) }
        ImageCache.prefetch(urls: urls, maxPixelSize: maxPixelSize)
    }

    private func artistDestination(_ artist: SearchViewModel.ArtistResult) -> Destination {
        if let neteaseID = artist.neteaseID {
            return .artist(neteaseID, seedName: artist.name, seedAvatarURL: artist.avatarURL?.resizedImageURL(512))
        }
        return .lxArtist(source: artist.source, name: artist.name,
                         avatarURL: artist.avatarURL, artistID: artist.providerID)
    }

    private func albumCards(_ items: some Collection<SearchViewModel.AlbumResult>) -> some View {
        let allItems = Array(items)
        return ForEach(Array(allItems.enumerated()), id: \.element.id) { index, album in
            SearchAlbumCard(
                album: album,
                destination: albumDestination(album),
                isCollected: isAlbumCollected(album),
                onOpen: {
                    dismissSearchKeyboard()
                    recordRecentAlbum(album)
                }
            ) {
                albumMenuItems(album)
            }
            .equatable()
            .onAppear { prefetchAlbumWindow(from: index, in: allItems, maxPixelSize: 384) }
        }
    }

    private func albumDestination(_ album: SearchViewModel.AlbumResult) -> Destination {
        if let neteaseID = album.neteaseID {
            return .album(neteaseID)
        }
        return .lxAlbum(source: album.source, id: album.sourceID,
                        name: album.name, artistName: album.artistName,
                        coverURL: album.coverURL)
    }

    private func playlistCards(_ items: some Collection<LXPlaylistSummary>) -> some View {
        let allItems = Array(items)
        return ForEach(Array(allItems.enumerated()), id: \.element.compositeKey) { index, playlist in
            SearchPlaylistCard(
                playlist: playlist,
                destination: .lxPlaylist(source: playlist.source, id: playlist.id),
                isCollected: isPlaylistCollected(playlist),
                onOpen: {
                    dismissSearchKeyboard()
                    recordRecentPlaylist(playlist)
                }
            ) {
                playlistMenuItems(playlist)
            }
            .equatable()
            .onAppear { prefetchPlaylistWindow(from: index, in: allItems, maxPixelSize: 384) }
        }
    }

    // MARK: - List rows (格状/列表切换的列表形态)

    private func artistRows(_ items: [SearchViewModel.ArtistResult]) -> some View {
        LazyVStack(spacing: Theme.Spacing.none) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, artist in
                SearchArtistRow(
                    artist: artist,
                    destination: artistDestination(artist),
                    isFollowed: isArtistFollowed(artist),
                    onOpen: {
                        dismissSearchKeyboard()
                        recordRecentArtist(artist)
                    }
                ) {
                    artistMenuItems(artist)
                }
                .equatable()
                .onAppear { prefetchArtistWindow(from: index, in: items, maxPixelSize: 160) }
                if artist.id != items.last?.id {
                    Divider().padding(.leading, 62)
                }
            }
        }
    }

    private func albumRows(_ items: [SearchViewModel.AlbumResult]) -> some View {
        LazyVStack(spacing: Theme.Spacing.none) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, album in
                SearchAlbumRow(
                    album: album,
                    destination: albumDestination(album),
                    isCollected: isAlbumCollected(album),
                    onOpen: {
                        dismissSearchKeyboard()
                        recordRecentAlbum(album)
                    }
                ) {
                    albumMenuItems(album)
                }
                .equatable()
                .onAppear { prefetchAlbumWindow(from: index, in: items, maxPixelSize: 160) }
                if album.id != items.last?.id {
                    Divider().padding(.leading, 62)
                }
            }
        }
    }

    private func playlistRows(_ items: [LXPlaylistSummary]) -> some View {
        LazyVStack(spacing: Theme.Spacing.none) {
            ForEach(Array(items.enumerated()), id: \.element.compositeKey) { index, playlist in
                SearchPlaylistRow(
                    playlist: playlist,
                    destination: .lxPlaylist(source: playlist.source, id: playlist.id),
                    isCollected: isPlaylistCollected(playlist),
                    onOpen: {
                        dismissSearchKeyboard()
                        recordRecentPlaylist(playlist)
                    }
                ) {
                    playlistMenuItems(playlist)
                }
                .equatable()
                .onAppear { prefetchPlaylistWindow(from: index, in: items, maxPixelSize: 160) }
                if playlist.compositeKey != items.last?.compositeKey {
                    Divider().padding(.leading, 62)
                }
            }
        }
    }

    // MARK: - Long-press menus (mirror detail-page ••• menus)

    /// 歌手长按菜单（#138 G10/B3 菜单三轨收一）：走
    /// EntityMenus 统一构建 ArtistMenuContent，与
    /// 资料库/详情长按同一歌手菜单项与顺序一致
    /// （艺人简介/关注/播放热门/随机播放/分享）；
    /// 此前自建菜单多出的「刷新」非定版项移除，
    /// 刷新功能本体保留在搜索重发与分区重试入口。
    /// 关注状态以 provider 在菜单呈现时现读。
    private func artistMenuItems(_ artist: SearchViewModel.ArtistResult) -> some View {
        ArtistMenuContent(model: artistMenuModel(artist)) {
            infoArtist = artist
        }
    }

    private func artistMenuModel(_ artist: SearchViewModel.ArtistResult) -> ArtistMenuModel {
        ArtistMenuModel(
            name: artist.name,
            avatarURL: artist.avatarURL?.resizedImageURL(256),
            destination: artistDestination(artist),
            platform: artist.source,
            artistID: artist.followID,
            isFollowed: { isArtistFollowed(artist) },
            toggleFollow: { toggleArtistFollow(artist) },
            fetchHotTracks: { await fetchArtistHotSongs(artist) },
            shareContent: OfficialShareLinkBuilder.artistContent(
                platform: artist.source, id: artist.followID ?? "",
                name: artist.name, coverURL: artist.avatarURL?.resizedImageURL(512)))
    }

    /// 专辑长按菜单（统一轮，参考图一）：规格项走
    /// EntityMenus 统一构建，批量下载保留为页面附加
    /// 项；「刷新」非定版项移除（#138 G10/B3），
    /// 刷新功能本体保留在搜索重发与分区重试入口。
    private func albumMenuItems(_ album: SearchViewModel.AlbumResult) -> some View {
        CollectionMenuContent(model: albumMenuModel(album)) {
            #if os(iOS)
            Divider()
            Button {
                downloadAlbum(album)
            } label: {
                Label("批量下载", systemImage: "arrow.down.circle")
            }
            #endif
        }
    }

    private func albumMenuModel(_ album: SearchViewModel.AlbumResult) -> CollectionMenuModel {
        CollectionMenuModel(
            title: album.name,
            subtitle: album.artistName,
            coverURL: album.coverURL?.resizedImageURL(256),
            destination: albumDestination(album),
            shareContent: OfficialShareLinkBuilder.albumContent(
                platform: album.source, id: album.collectID ?? "",
                title: album.name, coverURL: album.coverURL?.resizedImageURL(512),
                artistName: album.artistName),
            isCollected: { isAlbumCollected(album) },
            toggleCollect: { toggleAlbumCollect(album) },
            fetchTracks: { await fetchAlbumTracks(album) },
            playContext: .recents,
            artistDestination: album.artistNeteaseID.map { Destination.artist($0, seedName: album.artistName.isEmpty ? nil : album.artistName, seedAvatarURL: nil) }
                ?? (album.source != .wy && !album.artistName.isEmpty
                    ? .lxArtist(source: album.source, name: album.artistName,
                                avatarURL: nil, artistID: nil)
                    : nil),
            notInterested: {
                NotInterestedStore.shared.markAlbum(
                    platform: album.source, id: album.collectID ?? album.id,
                    artistName: album.artistName)
            },
            emptyTracksMessage: String(localized: "暂无可播放歌曲"))
    }

    /// 歌单长按菜单（统一轮，参考图一）：规格项走统一
    /// 构建，批量下载保留为页面附加项；「刷新」非
    /// 定版项移除（#138 G10/B3），刷新功能本体保留
    /// 在搜索重发与分区重试入口。
    private func playlistMenuItems(_ playlist: LXPlaylistSummary) -> some View {
        CollectionMenuContent(model: playlistMenuModel(playlist)) {
            #if os(iOS)
            Divider()
            Button {
                downloadPlaylist(playlist)
            } label: {
                Label("批量下载", systemImage: "arrow.down.circle")
            }
            #endif
        }
    }

    private func playlistMenuModel(_ playlist: LXPlaylistSummary) -> CollectionMenuModel {
        CollectionMenuModel(
            title: playlist.name,
            subtitle: playlist.author,
            detail: playlist.trackCount > 0 ? "\(playlist.trackCount) 首" : nil,
            coverURL: playlist.coverURL?.resizedImageURL(256),
            destination: .lxPlaylist(source: playlist.source, id: playlist.id),
            shareContent: OfficialShareLinkBuilder.playlistContent(
                platform: playlist.source, id: playlist.id,
                title: playlist.name, coverURL: playlist.coverURL?.resizedImageURL(512),
                author: playlist.author),
            isCollected: { isPlaylistCollected(playlist) },
            toggleCollect: { togglePlaylistCollect(playlist) },
            fetchTracks: { await fetchPlaylistTracks(playlist) },
            playContext: .recents,
            notInterested: {
                NotInterestedStore.shared.markPlaylist(
                    platform: playlist.source, id: playlist.id)
            },
            emptyTracksMessage: String(localized: "暂无可播放歌曲"))
    }

    // MARK: - Menu actions

    private func isArtistFollowed(_ artist: SearchViewModel.ArtistResult) -> Bool {
        OfficialCollectionsService.entityDisplayCollected(
            kind: .artist, platform: artist.source,
            providerID: artist.followID ?? "name:\(artist.name)",
            officialState: nil)
    }

    private func toggleArtistFollow(_ artist: SearchViewModel.ArtistResult) {
        let key = "artist|\(artist.id)"
        guard !collectBusyKeys.contains(key) else {
            FeedbackCenter.shared.show("正在更新关注状态", kind: .info)
            return
        }
        // 防连点守卫接线（#137 B4）：写入键并在短窗口后
        // 清除，窗口内连点只提示不重复 toggle。
        collectBusyKeys.insert(key)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            collectBusyKeys.remove(key)
        }
        let target = !isArtistFollowed(artist)
        // 本地优先：本地意图立即生效，官方同步失败进待同步
        // 队列（无平台歌手 ID 时只做本地 name 键关注）。
        OfficialCollectionsService.setEntityCollected(
            kind: .artist, platform: artist.source,
            providerID: artist.followID ?? "name:\(artist.name)",
            name: artist.name, coverURL: artist.avatarURL,
            subtitle: artist.source.displayName, collected: target)
    }

    private func fetchArtistHotSongs(_ artist: SearchViewModel.ArtistResult) async -> [Track] {
        if let neteaseID = artist.neteaseID {
            return (try? await LXCatalogService.artistHotSongs(platform: .wy, id: neteaseID)) ?? []
        }
        let results = (try? await LXCatalogService.search(artist.name, platform: artist.source, limit: 100)) ?? []
        let target = artist.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .filter { !$0.isWhitespace }
        let exact = results.filter { track in
            track.artists.contains { candidate in
                let value = candidate.name
                    .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                    .filter { !$0.isWhitespace }
                return !value.isEmpty && !target.isEmpty
                    && (value == target || value.contains(target) || target.contains(value))
            }
        }
        return exact.isEmpty ? results : exact
    }

    private func isAlbumCollected(_ album: SearchViewModel.AlbumResult) -> Bool {
        guard let collectID = album.collectID else { return false }
        return OfficialCollectionsService.entityDisplayCollected(
            kind: .album, platform: album.source, providerID: collectID,
            officialState: nil)
    }

    private func toggleAlbumCollect(_ album: SearchViewModel.AlbumResult) {
        guard let collectID = album.collectID else {
            FeedbackCenter.shared.show("未能识别该专辑，无法收藏", kind: .failure)
            return
        }
        let key = "album|\(album.id)"
        guard !collectBusyKeys.contains(key) else {
            FeedbackCenter.shared.show("正在更新收藏状态", kind: .info)
            return
        }
        collectBusyKeys.insert(key)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            collectBusyKeys.remove(key)
        }
        let target = !isAlbumCollected(album)
        // 本地优先：本地意图立即生效；官方专辑接口只有
        // 网易云/QQ，其余平台只做本地收藏。
        OfficialCollectionsService.setEntityCollected(
            kind: .album, platform: album.source, providerID: collectID,
            name: album.name, coverURL: album.coverURL,
            subtitle: album.artistName, collected: target)
    }

    private func fetchAlbumTracks(_ album: SearchViewModel.AlbumResult) async -> [Track] {
        if let neteaseID = album.neteaseID {
            return (try? await LXCatalogService.albumSongs(platform: .wy, id: neteaseID)) ?? []
        }
        return (try? await LXCatalogService.albumTracks(
            source: album.source, albumID: album.sourceID,
            name: album.name, artistName: album.artistName)) ?? []
    }

    private func downloadAlbum(_ album: SearchViewModel.AlbumResult) {
        Task {
            let tracks = await fetchAlbumTracks(album)
            guard !tracks.isEmpty else {
                FeedbackCenter.shared.show("暂无可下载歌曲", kind: .failure)
                return
            }
            downloadSheetTracks = tracks
            showDownloadSheet = true
        }
    }

    private func isPlaylistCollected(_ playlist: LXPlaylistSummary) -> Bool {
        OfficialCollectionsService.entityDisplayCollected(
            kind: .playlist, platform: playlist.source, providerID: playlist.id,
            officialState: nil)
    }

    private func togglePlaylistCollect(_ playlist: LXPlaylistSummary) {
        let key = "playlist|\(playlist.id)"
        guard !collectBusyKeys.contains(key) else {
            FeedbackCenter.shared.show("正在更新收藏状态", kind: .info)
            return
        }
        collectBusyKeys.insert(key)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            collectBusyKeys.remove(key)
        }
        let target = !isPlaylistCollected(playlist)
        // 本地优先：本地意图立即生效，官方同步失败进待同步队列。
        OfficialCollectionsService.setEntityCollected(
            kind: .playlist, platform: playlist.source, providerID: playlist.id,
            name: playlist.name, coverURL: playlist.coverURL,
            subtitle: playlist.author, collected: target)
    }

    private func fetchPlaylistTracks(_ playlist: LXPlaylistSummary) async -> [Track] {
        (try? await LXCatalogService.playlistDetail(source: playlist.source, id: playlist.id))?.tracks ?? []
    }

    private func downloadPlaylist(_ playlist: LXPlaylistSummary) {
        Task {
            let tracks = await fetchPlaylistTracks(playlist)
            guard !tracks.isEmpty else {
                FeedbackCenter.shared.show("暂无可下载歌曲", kind: .failure)
                return
            }
            downloadSheetTracks = tracks
            showDownloadSheet = true
        }
    }

    // MARK: - Submit

    /// 点按页内搜索条激活：形变与键盘同事务起升
    /// （fix220）。页内 TextField 默认不自动获焦，
    /// 进页不弹键盘由构造保证，fix214/216 的抑制
    /// 窗整删。
    private func activateSearchBar() {
        withAnimation(searchActivationAnimation) {
            searchBarActivated = true
            searchFieldFocused = true
        }
    }

    /// × 球回落（iPad 无 × 球，条内清词钮清词后
    /// 同走此路）：失焦 + 反向形变回平台胶囊；
    /// 本函数不清词，× 球点按查询词保留（结果页
    /// 保持），清词走条内小钮。
    private func deactivateSearchBar() {
        searchFieldFocused = false
        withAnimation(searchActivationAnimation) {
            searchBarActivated = false
        }
    }

    /// 收起搜索键盘（点结果进详情/点播单曲前调用）：清
    /// FocusState 并让 UIKit 当前第一响应者 resign，防止
    /// 从详情页返回时 TextField 按旧焦点状态自动重新弹起
    /// 键盘（滚动收键盘未回写焦点状态时也兜得住）。
    private func dismissSearchKeyboard() {
        searchFieldFocused = false
        #if os(iOS)
        _ = UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil, from: nil, for: nil)
        #endif
    }

    private func performSearch(_ submittedText: String? = nil) {
        let query = (submittedText ?? searchText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        searchText = query
        searchFieldFocused = false
        // 热搜/历史点按即搜：搜索条同步上移顶部行，
        // 结果页条常驻（fix220）。
        if usesHeaderZone && !searchBarActivated {
            withAnimation(searchActivationAnimation) {
                searchBarActivated = true
            }
        }
        history.add(query)
        model.setQuery(query)
        model.markDebounced(query: query)
        // Submitting the query+tab already on screen must not resend
        // it: the non-forced load serves the loaded/cached results.
        Task { await model.load(tab: model.tab) }
    }

    /// Some third-party IMEs submit before SwiftUI has copied marked text into
    /// the binding. Waiting one main-loop turn lets Chinese composition commit.
    private func submitSearchAfterInputMethodCommits() {
        Task { @MainActor in
            await Task.yield()
            performSearch()
        }
    }
}

/// 内嵌分类条在页面坐标系中的位置上报（吸顶判定
/// 用）：只报 minY 变化，浮动条子树单独重算，
/// 页面 body 不随滚动帧重跑（与歌单广场
/// PlazaBarFrameKey 同模式）。
private struct SearchCategoryBarFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = nextValue()
    }
}

/// 搜索分类滑块吸顶（#138 B1，悬浮玻璃条路线，
/// 参照歌单广场 PlazaStickyBarModifier）：内嵌条
/// 滚到折叠标题栏下沿时，同款玻璃条在栏下方浮现
/// 钉住；滚回顶部（内嵌条重新露出）时浮动条
/// 消失。不用系统吸顶 Section，避免与自绘折叠
/// 标题栏叠放打架；钉住位置按 TabRootHeader 同款
/// statusTop/phantom 推导，折叠栏位于状态栏下方
/// 一行、天然避开灵动岛。push 形态无自绘折叠栏，
/// 同式推导落点为系统导航栏下沿 + 间距。
private struct SearchCategoryStickyModifier<Bar: View>: ViewModifier {
    @ViewBuilder var bar: () -> Bar
    @State private var inlineBarFrame: CGRect = .zero
    @Environment(\.detailTopBarInset) private var statusBarInset

    /// 顶部栏高（fix220）：页内搜索条头部区高随激活
    /// 变化由页面传入；其余形态为折叠标题栏行高
    /// 44（与 TabRootHeader 同值）。浮动条钉在其
    /// 下沿 + 间距。
    let topBarHeight: CGFloat

    private var collapsedBarHeight: CGFloat { topBarHeight }

    init(topBarHeight: CGFloat = 44, @ViewBuilder bar: @escaping () -> Bar) {
        self.topBarHeight = topBarHeight
        self.bar = bar
    }

    func body(content: Content) -> some View {
        GeometryReader { proxy in
            let statusTop = statusBarInset ?? proxy.safeAreaInsets.top
            let phantom = max(0, proxy.safeAreaInsets.top - statusTop)
            let pinTop = collapsedBarHeight - phantom + Theme.Spacing.md
            let pinned = inlineBarFrame != .zero && inlineBarFrame.minY < pinTop
            ZStack(alignment: .top) {
                content
                bar()
                    .offset(y: pinTop + (pinned ? 0 : -10))
                    .gatedAnimation(Theme.Animation.standard, value: pinTop)
                    .opacity(pinned ? 1 : 0)
                    .allowsHitTesting(pinned)
                    .accessibilityHidden(!pinned)
                    .gatedAnimation(Theme.Animation.standard, value: pinned)
            }
            .coordinateSpace(name: "searchRoot")
            .onPreferenceChange(SearchCategoryBarFrameKey.self) { frame in
                if abs(frame.minY - inlineBarFrame.minY) > 0.5
                    || (frame == .zero) != (inlineBarFrame == .zero) {
                    inlineBarFrame = frame
                }
            }
        }
    }
}

/// 头部区高度上报（fix220）：分类吸顶条据此把钉住
/// 位置让到搜索条区下沿，区高随激活/分段条变化。
private struct SearchHeaderZoneHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

#if os(iOS)
/// 搜索 tab 根页头部区（fix220）：大标题行 + 页内搜索
/// 条 + 激活态平台分段条。未激活时搜索条在标题下
/// （实色胶囊）；点按激活后标题行收起、搜索条上移
/// 53pt 至顶部行并转玻璃，右上平台胶囊同事务形变
/// 成 × 玻璃球（同 glassEffectID，GlassEffectContainer
/// 插值形状与材质）；× 回落反向形变、查询词保留。
/// 滚动时大标题折叠为居中小标题（与 TabRootHeader
/// 同口径），搜索条钉在区内不随滚动。区高经
/// preference 上报给分类吸顶条。
private struct SearchHeaderZoneModifier: ViewModifier {
    @Binding var searchText: String
    var focused: FocusState<Bool>.Binding
    @Binding var activated: Bool
    @Binding var platform: LXCatalogPlatform
    let queryIsEmpty: Bool
    let activationAnimation: Animation
    let onSubmit: () -> Void
    let onActivate: () -> Void
    let onDeactivate: () -> Void

    @State private var scrollOffset: CGFloat = 0
    @Namespace private var glassNamespace
    @Environment(\.detailTopBarInset) private var statusBarInset

    private let expandedTitleHeight: CGFloat = 54
    private let collapsedTitleHeight: CGFloat = 44
    private let barHeight: CGFloat = 41
    private let fadeDepth: CGFloat = 46

    private var isPad: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    private var collapseProgress: CGFloat {
        isPad ? 0 : min(1, max(0, (scrollOffset - 2) / 26))
    }

    private var titleRowHeight: CGFloat {
        (isPad || activated) ? 0
            : expandedTitleHeight
                - (expandedTitleHeight - collapsedTitleHeight) * collapseProgress
    }

    private var segmentVisible: Bool { !isPad && activated && queryIsEmpty }

    /// 区高（状态栏下沿起算）：标题行 + 条上间距 +
    /// 搜索条 + 分段条 + 底距。展开 103、激活 50、
    /// 激活空查询 94。
    private var zoneHeight: CGFloat {
        titleRowHeight + (activated ? 5 : 4) + barHeight
            + (segmentVisible ? 44 : 0) + 4
    }

    private func smoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ x: CGFloat) -> Double {
        let t = min(1, max(0, (x - edge0) / (edge1 - edge0)))
        return Double(t * t * (3 - 2 * t))
    }

    private var largeTitleOpacity: Double {
        activated ? 0 : 1 - smoothstep(0, 0.55, collapseProgress)
    }

    private var smallTitleOpacity: Double {
        activated ? 0 : smoothstep(0.4, 1, collapseProgress)
    }

    func body(content: Content) -> some View {
        GeometryReader { proxy in
            let statusTop = statusBarInset ?? proxy.safeAreaInsets.top
            let phantom = max(0, proxy.safeAreaInsets.top - statusTop)
            ZStack(alignment: .top) {
                content
                    .safeAreaInset(edge: .top, spacing: Theme.Spacing.none) {
                        Color.clear.frame(height: max(0, zoneHeight - phantom))
                    }
                    .onScrollGeometryChange(
                        for: CGFloat.self,
                        of: { $0.contentOffset.y + $0.contentInsets.top }
                    ) { _, newValue in
                        if abs(scrollOffset - newValue) > 0.5 {
                            scrollOffset = newValue
                        }
                    }
                headerZone(statusTop: statusTop)
                    .offset(y: -phantom)
            }
            .preference(key: SearchHeaderZoneHeightKey.self, value: zoneHeight)
        }
        .navigationTitle("搜索")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
    }

    private func headerZone(statusTop: CGFloat) -> some View {
        VStack(spacing: Theme.Spacing.none) {
            zoneRows
            if segmentVisible {
                platformSegmentBar
            }
        }
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity)
        .background(alignment: .top) { backdrop(statusTop: statusTop) }
        .animation(activationAnimation, value: activated)
        .animation(activationAnimation, value: segmentVisible)
    }

    /// 标题行 + 搜索条行：iOS 26 放进同一
    /// GlassEffectContainer，平台胶囊与 × 球同
    /// glassEffectID 在容器内插值形变（与详情页
    /// ArtistTopBar 同一官方路径）；旧系统直排，
    /// 形变走 matchedGeometry。
    @ViewBuilder
    private var zoneRows: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 8) {
                rowsStack
            }
        } else {
            rowsStack
        }
    }

    private var rowsStack: some View {
        VStack(spacing: Theme.Spacing.none) {
            if !isPad {
                titleRow
            }
            barRow
        }
    }

    /// 折叠/激活后区下毛玻璃渐隐底（与 TabRootHeader
    /// 折叠栏同口径）：内容滚到区下时溶进毛玻璃。
    private func backdrop(statusTop: CGFloat) -> some View {
        let total = statusTop + zoneHeight + fadeDepth
        let opacity = min(collapseProgress * 1.4, 1) * 0.55
        return Rectangle()
            .fill(Theme.Glass.staticMaterial)
            .opacity(opacity)
            .frame(height: total)
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: (statusTop + zoneHeight * 0.5) / total),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .offset(y: -statusTop)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var titleRow: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.xl) {
            Text("搜索")
                .font(AppFont.systemFont(.largeTitle, weight: .bold))
                .accessibilityAddTraits(.isHeader)
                .opacity(largeTitleOpacity)
            Spacer(minLength: Theme.Spacing.xl)
            if !activated {
                platformCapsule
            }
        }
        .padding(.horizontal, 20)
        .frame(height: titleRowHeight)
        .clipped()
        .overlay {
            Text("搜索")
                .font(AppFont.systemFont(.headline, weight: .semibold))
                .opacity(smallTitleOpacity)
                .allowsHitTesting(false)
        }
        .allowsHitTesting(!activated)
        .accessibilityHidden(activated)
    }

    private var barRow: some View {
        HStack(spacing: 10) {
            searchBar
            if isPad {
                platformCapsule
            } else if activated {
                closeBall
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, activated ? 5 : 4)
    }

    private var searchBar: some View {
        HStack(spacing: Theme.Spacing.md) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.secondary)
            TextField("搜索歌曲、歌手、专辑或歌单", text: $searchText)
                .focused(focused)
                .font(AppFont.font(size: 15))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { onSubmit() }
            if !queryIsEmpty {
                Button {
                    searchText = ""
                    // iPad 无 × 回落球（barRow 恒平台胶囊），
                    // 条内清词钮即总清除/返回键：清词后同
                    // 时失焦 + 回落激活态，空查询恒显根页
                    // 三板块（见 isPadLayout）。未获焦清词
                    // 本已由 onChange 回落，此处补获焦编辑
                    // 中清词（键盘不收、激活态残留）一格；
                    // 手动删空不经此钮、仍保留编辑态改词。
                    // iPhone 有 × 球可回落，清词钮保持只
                    // 清词（编辑中删空看最近搜索）不变。
                    if isPad { onDeactivate() }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索词")
            }
        }
        .padding(.horizontal, Theme.Spacing.xl)
        .frame(maxWidth: .infinity)
        .frame(height: barHeight)
        .modifier(SearchBarSurfaceModifier(activated: isPad || activated))
        .contentShape(Capsule())
        .simultaneousGesture(
            TapGesture().onEnded {
                // iPad 未激活且有词时点条内清词钮：本手势
                // 与按钮同时识别，若在此激活会把清词的
                // 回落顶回去（获焦 + 激活态复活）；该态
                // 点输入框本体仍经获焦 onChange 激活。
                // iPhone 同态点条激活行为不变。
                if !activated && (!isPad || queryIsEmpty) { onActivate() }
            }
        )
    }

    /// 平台胶囊（未激活态）：与工具栏形态同内容同
    /// 菜单，玻璃走形变路径（iOS 26 原生 glassEffect
    /// + glassEffectID；旧系统 compatGlass +
    /// matchedGeometry）。
    @ViewBuilder
    private var platformCapsule: some View {
        let menu = Menu {
            Picker("搜索平台", selection: $platform) {
                ForEach(LXCatalogPlatform.searchCases) { item in
                    capsuleMenuLabel(item)
                        .tag(item)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: Theme.Spacing.sm) {
                if platform != .aggregate {
                    PlatformGlyph(platform: platform, size: 15)
                }
                Text(platform.displayName)
                    .font(AppFont.font(size: 13, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, Theme.Spacing.xl)
            // iPad 搜索源胶囊与搜索条等高（barHeight），
            // iPhone 标题行形态保持 34。
            .frame(height: isPad ? barHeight : 34)
            .contentShape(Capsule())
        }
        .accessibilityLabel("切换搜索平台，当前\(platform.displayName)")
        .accessibilityHint("点按展开平台菜单")

        if #available(iOS 26.0, *) {
            menu
                .glassEffect(.regular.interactive(), in: Capsule())
                .glassEffectID("searchPlatformMorph", in: glassNamespace)
        } else {
            menu
                .compatGlass(interactive: true, in: Capsule())
                .matchedGeometryEffect(id: "searchPlatformMorph", in: glassNamespace)
        }
    }

    @ViewBuilder
    private func capsuleMenuLabel(_ item: LXCatalogPlatform) -> some View {
        if item == .aggregate {
            Text("聚合 · 默认")
        } else {
            Label {
                Text(item.displayName)
            } icon: {
                PlatformGlyph(platform: item, size: 18)
            }
        }
    }

    /// × 玻璃球（激活态）：胶囊形变落点，右缘与
    /// 胶囊同锚（右距 20），点按回落。
    @ViewBuilder
    private var closeBall: some View {
        let button = Button {
            onDeactivate()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 40, height: 40)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("关闭搜索")

        if #available(iOS 26.0, *) {
            button
                .glassEffect(.regular.interactive(), in: Circle())
                .glassEffectID("searchPlatformMorph", in: glassNamespace)
        } else {
            button
                .compatGlass(interactive: true, in: Circle())
                .matchedGeometryEffect(id: "searchPlatformMorph", in: glassNamespace)
        }
    }

    /// 平台五段分段条（资料库同款系统液态玻璃横条：
    /// 系统 segmented Picker 自带玻璃滑块，可点选
    /// 也可滑动切换，参数与资料库 segmentBar 一致）。
    private var platformSegmentBar: some View {
        Picker("搜索平台", selection: $platform) {
            ForEach(LXCatalogPlatform.searchCases) { item in
                Text(segmentTitle(item)).tag(item)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.top, Theme.Spacing.xl)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private func segmentTitle(_ item: LXCatalogPlatform) -> String {
        switch item {
        case .aggregate: return "聚合"
        case .wy: return "网易云"
        case .tx: return "QQ"
        case .kg: return "酷狗"
        case .kw: return "酷我"
        }
    }
}

/// 页内搜索条表面（fix220）：未激活实色胶囊（浅
/// RGB238,236,240 / 深 RGB27,24,31，量测值），激活
/// 转液态玻璃。结构恒定只切参数（与 compatGlass
/// 同口径）：背景实色层与 glassEffect 常驻，激活时
/// 实色淡出、玻璃切 regular；旧系统实色与静态
/// 材质交叉淡化。关闭液态/过渡期降级静态材质。
private struct SearchBarSurfaceModifier: ViewModifier {
    let activated: Bool
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(AppAppearanceKeys.disableLiquid) private var disableLiquid = false
    @Environment(\.tabTransitionActive) private var tabTransitionActive

    private var solidFill: Color {
        colorScheme == .dark
            ? Color(red: 27 / 255, green: 24 / 255, blue: 31 / 255)
            : Color(red: 238 / 255, green: 236 / 255, blue: 240 / 255)
    }

    func body(content: Content) -> some View {
        let downgraded = disableLiquid || tabTransitionActive
        if #available(iOS 26.0, *) {
            content
                .background {
                    ZStack {
                        Capsule().fill(solidFill)
                            .opacity(activated ? 0 : 1)
                        // 降级期（关液态/过渡中）激活态以
                        // 静态材质垫底，玻璃切 identity
                        // 时条面不透明消失。
                        Capsule().fill(Theme.Glass.staticMaterial)
                            .opacity(activated && downgraded ? 1 : 0)
                    }
                }
                .glassEffect(
                    activated && !downgraded
                        ? Glass.regular.interactive()
                        : Glass.identity,
                    in: Capsule())
        } else {
            content.background {
                ZStack {
                    Capsule().fill(solidFill)
                        .opacity(activated ? 0 : 1)
                    Capsule().fill(Theme.Glass.staticMaterial)
                        .opacity(activated ? 1 : 0)
                }
            }
        }
    }
}
#else
/// 非 iOS 不走页内搜索条头部区（macOS 维持系统
/// searchable 路径），此桩只满足类型存在。
private struct SearchHeaderZoneModifier: ViewModifier {
    @Binding var searchText: String
    var focused: FocusState<Bool>.Binding
    @Binding var activated: Bool
    @Binding var platform: LXCatalogPlatform
    let queryIsEmpty: Bool
    let activationAnimation: Animation
    let onSubmit: () -> Void
    let onActivate: () -> Void
    let onDeactivate: () -> Void

    func body(content: Content) -> some View { content }
}
#endif

/// 系统搜索条挂载（独立 modifier，升 SDK 只动这一处）：
/// fix220 后仅 macOS tab 根页使用；iOS tab 根页走页内
/// 搜索条头部区，push/盖层形态走顶部自绘条。
private struct SearchSystemFieldModifier: ViewModifier {
    let isEnabled: Bool
    @Binding var text: String
    var focused: FocusState<Bool>.Binding

    func body(content: Content) -> some View {
        if isEnabled {
            content
                .searchable(text: $text, prompt: "搜索歌曲、歌手、专辑或歌单")
                .searchFocused(focused)
        } else {
            content
        }
    }
}

/// 流式布局：胶囊左→右排布、超宽换行；超过 maxRows
/// 排的子视图不占位不绘制（历史最多两排、更早的自动
/// 过滤掉）。
private struct SearchFlowLayout: Layout {
    var maxRows: Int
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 0
        let rows = layoutRows(width: width, subviews: subviews)
        let height = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = layoutRows(width: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(
                    at: CGPoint(x: x, y: y),
                    proposal: ProposedViewSize(width: size.width, height: size.height))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
        // 超出 maxRows 的子视图移出可视区且零尺寸：放在
        // 原点零尺寸时，带最小高度的胶囊背景仍会渲染出
        // 一小块残影压在首个胶囊左端（#93 真机灰块），
        // 移出可视区后不绘制、不占位、不抢命中。
        let placed = Set(rows.flatMap(\.indices))
        for index in subviews.indices where !placed.contains(index) {
            subviews[index].place(
                at: CGPoint(x: bounds.minX - 10000, y: bounds.minY - 10000),
                proposal: ProposedViewSize(width: 0, height: 0))
        }
    }

    private struct Row {
        var indices: [Int] = []
        var height: CGFloat = 0
    }

    private func layoutRows(width: CGFloat, subviews: Subviews) -> [Row] {
        guard width > 0 else { return [] }
        var rows: [Row] = []
        var current = Row()
        var x: CGFloat = 0
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                rows.append(current)
                if rows.count >= maxRows { return rows }
                current = Row()
                x = 0
            }
            current.indices.append(index)
            current.height = max(current.height, size.height)
            x += size.width + spacing
        }
        if !current.indices.isEmpty, rows.count < maxRows {
            rows.append(current)
        }
        return rows
    }
}


// MARK: - Search result rows & cards (Equatable value views)

/// 「最近搜索」横滑小卡片（图 2 样式）：左侧 44×44 封面
/// （歌手圆形头像，其余圆角方形），右侧主标题 + 类型副标题。
/// 单曲卡点按直接播放；歌手/歌单/专辑卡为 NavigationLink
/// 直达对应详情页。
private struct RecentSearchCard: View {
    let item: RecentSearchItem
    /// 点开歌手/专辑/歌单卡片（NavigationLink 跳转）时
    /// 回调：搜索页借此收起键盘焦点。
    var onOpen: () -> Void = {}
    let onPlayTrack: () -> Void

    private var coverShape: AnyShape {
        item.kind == .artist
            ? AnyShape(Circle())
            : AnyShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    var body: some View {
        Group {
            if item.kind == .track {
                Button(action: onPlayTrack) {
                    cardBody
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: "播放 \(item.title)"))
            } else if let destination = item.destination {
                NavigationLink(value: destination) {
                    cardBody
                }
                .buttonStyle(.plain)
                .simultaneousGesture(TapGesture().onEnded { onOpen() })
                .accessibilityLabel(Text(verbatim: "打开\(item.kind.label) \(item.title)"))
            } else {
                cardBody
            }
        }
    }

    private var cardBody: some View {
        HStack(spacing: 10) {
            CachedAsyncImage(url: item.artworkURL?.resizedImageURL(160), maxPixelSize: 160) {
                Rectangle()
                    .fill(.quaternary.opacity(0.35))
            }
            .frame(width: 44, height: 44)
            .clipShape(coverShape)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(AppFont.font(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(item.kind.label)
                    .font(AppFont.font(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Theme.Spacing.none)
        }
        .padding(.horizontal, 10)
        .frame(width: 168, height: 60, alignment: .leading)
        .background(
            Color.primary.opacity(0.08),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// 搜索结果行/卡抽成 Equatable 值视图（性能治理，审计
/// #7）：父级重算时未变化的行跳过重绘。== 只比展示与
/// 菜单状态字段；菜单闭包不参与比较（菜单内容在呈现时
/// 按当前存储状态构建，与 TrackRow 同口径）。
private struct SearchArtistCard<Menu: View>: View, Equatable {
    var fontVersion: Int = AppFont.version
    let artist: SearchViewModel.ArtistResult
    let destination: Destination
    let isFollowed: Bool
    /// 点开详情页时回调（搜索页记入「最近搜索」）。
    var onOpen: () -> Void = {}
    @ViewBuilder var menu: () -> Menu

    static func == (lhs: SearchArtistCard, rhs: SearchArtistCard) -> Bool {
        lhs.fontVersion == rhs.fontVersion
            && lhs.artist == rhs.artist
            && lhs.destination == rhs.destination
            && lhs.isFollowed == rhs.isFollowed
    }

    var body: some View {
        NavigationLink(value: destination) {
            VStack(spacing: Theme.Spacing.lg) {
                ZStack {
                    Circle()
                        .fill(.quaternary.opacity(0.35))
                    if let url = artist.avatarURL?.resizedImageURL(384) {
                        CachedAsyncImage(url: url, maxPixelSize: 384) {
                            Image(systemName: "person.crop.circle")
                                .font(.system(size: 52, weight: .light))
                                .foregroundStyle(.secondary)
                        }
                        .clipShape(Circle())
                    } else {
                        Image(systemName: "person.crop.circle")
                            .font(.system(size: 52, weight: .light))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 128, height: 128)
                .overlay(Circle().stroke(.white.opacity(0.16), lineWidth: 1))
                // 来源平台字形（#137 B2）：聚合结果同名歌手
                // 跨平台可辨，角标口径同资料库专辑格。
                .overlay(alignment: .bottomTrailing) {
                    PlatformGlyph(platform: artist.source, size: 14)
                        .foregroundStyle(.primary)
                        .padding(Theme.Spacing.sm)
                        .cyanStaticSurface(in: Circle())
                        .padding(Theme.Spacing.xs)
                        .accessibilityLabel(Text(verbatim: artist.source.displayName))
                }
                .libraryZoomSource(destination.zoomSourceID)
                Text(artist.name)
                    .font(AppFont.font(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(width: 140)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture().onEnded { onOpen() })
        .contextMenu { menu() } preview: {
            EntityPreviewHeader(
                coverURL: artist.avatarURL?.resizedImageURL(256),
                title: artist.name,
                subtitle: artist.source.displayName,
                destination: destination,
                isCircular: true)
        }
    }
}

private struct SearchAlbumCard<Menu: View>: View, Equatable {
    var fontVersion: Int = AppFont.version
    let album: SearchViewModel.AlbumResult
    let destination: Destination
    let isCollected: Bool
    var onOpen: () -> Void = {}
    @ViewBuilder var menu: () -> Menu

    static func == (lhs: SearchAlbumCard, rhs: SearchAlbumCard) -> Bool {
        lhs.fontVersion == rhs.fontVersion
            && lhs.album == rhs.album
            && lhs.destination == rhs.destination
            && lhs.isCollected == rhs.isCollected
    }

    var body: some View {
        NavigationLink(value: destination) {
            CoverCardBody(
                coverURL: album.coverURL?.resizedImageURL(384),
                title: album.name,
                subtitle: album.artistName,
                zoomSourceID: destination.zoomSourceID
            )
            // 来源平台字形（#137 B2）：与资料库专辑格同
            // 口径的封面角标，聚合结果跨平台可辨。
            .overlay(alignment: .topTrailing) {
                PlatformGlyph(platform: album.source, size: 16)
                    .foregroundStyle(.primary)
                    .padding(Theme.Spacing.sm)
                    .cyanStaticSurface(in: Circle())
                    .padding(Theme.Spacing.sm)
                    .accessibilityLabel(Text(verbatim: album.source.displayName))
            }
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture().onEnded { onOpen() })
        .contextMenu { menu() } preview: {
            EntityPreviewHeader(
                coverURL: album.coverURL?.resizedImageURL(256),
                title: album.name,
                subtitle: album.artistName,
                destination: destination)
        }
    }
}

private struct SearchPlaylistCard<Menu: View>: View, Equatable {
    var fontVersion: Int = AppFont.version
    let playlist: LXPlaylistSummary
    let destination: Destination
    let isCollected: Bool
    var onOpen: () -> Void = {}
    @ViewBuilder var menu: () -> Menu

    static func == (lhs: SearchPlaylistCard, rhs: SearchPlaylistCard) -> Bool {
        lhs.fontVersion == rhs.fontVersion
            && lhs.playlist == rhs.playlist
            && lhs.destination == rhs.destination
            && lhs.isCollected == rhs.isCollected
    }

    var body: some View {
        NavigationLink(value: destination) {
            CoverCardBody(
                coverURL: playlist.coverURL?.resizedImageURL(384),
                title: playlist.name,
                subtitle: [playlist.source.displayName, playlist.author]
                    .compactMap { $0 }.joined(separator: " · "),
                playCount: playlist.playCount,
                zoomSourceID: destination.zoomSourceID
            )
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture().onEnded { onOpen() })
        .contextMenu { menu() } preview: {
            EntityPreviewHeader(
                coverURL: playlist.coverURL?.resizedImageURL(256),
                title: playlist.name,
                subtitle: playlist.author,
                destination: destination)
        }
    }
}

private struct SearchArtistRow<Menu: View>: View, Equatable {
    var fontVersion: Int = AppFont.version
    let artist: SearchViewModel.ArtistResult
    let destination: Destination
    let isFollowed: Bool
    var onOpen: () -> Void = {}
    @ViewBuilder var menu: () -> Menu

    static func == (lhs: SearchArtistRow, rhs: SearchArtistRow) -> Bool {
        lhs.fontVersion == rhs.fontVersion
            && lhs.artist == rhs.artist
            && lhs.destination == rhs.destination
            && lhs.isFollowed == rhs.isFollowed
    }

    var body: some View {
        NavigationLink(value: destination) {
            HStack(spacing: Theme.Spacing.xl) {
                ZStack {
                    Circle().fill(.quaternary.opacity(0.35))
                    if let url = artist.avatarURL?.resizedImageURL(160) {
                        CachedAsyncImage(url: url, maxPixelSize: 160) {
                            Image(systemName: "person.crop.circle")
                                .foregroundStyle(.secondary)
                        }
                        .clipShape(Circle())
                    } else {
                        Image(systemName: "person.crop.circle")
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 50, height: 50)
                .libraryZoomSource(destination.zoomSourceID)
                Text(artist.name)
                    .font(AppFont.font(size: 16))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: Theme.Spacing.none)
                // 来源平台字形（#137 B2）：与资料库歌手行
                // 同口径的行尾标识。
                PlatformGlyph(platform: artist.source, size: 18)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Text(verbatim: artist.source.displayName))
            }
            .padding(.vertical, Theme.Spacing.md)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture().onEnded { onOpen() })
        .contextMenu { menu() } preview: {
            EntityPreviewHeader(
                coverURL: artist.avatarURL?.resizedImageURL(256),
                title: artist.name,
                subtitle: artist.source.displayName,
                destination: destination,
                isCircular: true)
        }
    }
}

private struct SearchAlbumRow<Menu: View>: View, Equatable {
    var fontVersion: Int = AppFont.version
    let album: SearchViewModel.AlbumResult
    let destination: Destination
    let isCollected: Bool
    var onOpen: () -> Void = {}
    @ViewBuilder var menu: () -> Menu

    static func == (lhs: SearchAlbumRow, rhs: SearchAlbumRow) -> Bool {
        lhs.fontVersion == rhs.fontVersion
            && lhs.album == rhs.album
            && lhs.destination == rhs.destination
            && lhs.isCollected == rhs.isCollected
    }

    var body: some View {
        NavigationLink(value: destination) {
            HStack(spacing: Theme.Spacing.xl) {
                CachedAsyncImage(url: album.coverURL?.resizedImageURL(160), maxPixelSize: 160) {
                    RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                        .fill(.quaternary.opacity(0.35))
                }
                .frame(width: 50, height: 50)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                .libraryZoomSource(destination.zoomSourceID)
                VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    Text(album.name)
                        .font(AppFont.font(size: 16))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(album.artistName)
                        .font(AppFont.font(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: Theme.Spacing.none)
                PlatformGlyph(platform: album.source, size: 18)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Text(verbatim: album.source.displayName))
            }
            .padding(.vertical, Theme.Spacing.md)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture().onEnded { onOpen() })
        .contextMenu { menu() } preview: {
            EntityPreviewHeader(
                coverURL: album.coverURL?.resizedImageURL(256),
                title: album.name,
                subtitle: album.artistName,
                destination: destination)
        }
    }
}

private struct SearchPlaylistRow<Menu: View>: View, Equatable {
    var fontVersion: Int = AppFont.version
    let playlist: LXPlaylistSummary
    let destination: Destination
    let isCollected: Bool
    var onOpen: () -> Void = {}
    @ViewBuilder var menu: () -> Menu

    static func == (lhs: SearchPlaylistRow, rhs: SearchPlaylistRow) -> Bool {
        lhs.fontVersion == rhs.fontVersion
            && lhs.playlist == rhs.playlist
            && lhs.destination == rhs.destination
            && lhs.isCollected == rhs.isCollected
    }

    var body: some View {
        NavigationLink(value: destination) {
            HStack(spacing: Theme.Spacing.xl) {
                CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(160), maxPixelSize: 160) {
                    RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                        .fill(.quaternary.opacity(0.35))
                }
                .frame(width: 50, height: 50)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                .libraryZoomSource(destination.zoomSourceID)
                VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    Text(playlist.name)
                        .font(AppFont.font(size: 16))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text([playlist.author,
                          playlist.playCount > 0 ? "\(playlist.playCount) 次播放" : nil]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(AppFont.font(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: Theme.Spacing.none)
                // 歌单行同补来源字形（#137 B2 同类补齐）：
                // 歌单卡已有平台名副标题，行形态此前无标识。
                PlatformGlyph(platform: playlist.source, size: 18)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Text(verbatim: playlist.source.displayName))
            }
            .padding(.vertical, Theme.Spacing.md)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture().onEnded { onOpen() })
        .contextMenu { menu() } preview: {
            EntityPreviewHeader(
                coverURL: playlist.coverURL?.resizedImageURL(256),
                title: playlist.name,
                subtitle: playlist.author,
                destination: destination)
        }
    }
}

/// 加载骨架屏：行与卡的灰色占位，不用转圈。405 重试
/// 等待中在骨架上方显示重试文案（build132），文案
/// 不参与 redacted 占位渲染。
private struct SearchSkeletonView: View {
    let tab: SearchViewModel.Tab
    var caption: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
            if let caption {
                Text(caption)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
            }
            placeholderRows
                .redacted(reason: .placeholder)
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityHidden(true)
    }

    private var placeholderRows: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
            switch tab {
            case .all, .songs:
                ForEach(0..<6, id: \.self) { _ in SearchSkeletonRow() }
            case .artists:
                // 与真实歌手卡同几何（#137 B8）：
                // SearchArtistCard 圆 128、名 13pt、
                // 卡宽 140、间距 10，网格同走
                // CardGrid(minWidth: 140)，落地不跳。
                CardGrid(minWidth: 140) {
                    ForEach(0..<4, id: \.self) { _ in
                        VStack(spacing: Theme.Spacing.lg) {
                            Circle().fill(.quaternary).frame(width: 128, height: 128)
                            RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous).fill(.quaternary)
                                .frame(width: 80, height: 16)
                        }
                        .frame(width: 140)
                    }
                }
            case .albums, .playlists:
                // 与真实封面卡同几何（#137 B8）：
                // CoverCardBody 在 CardGrid 两列下封面
                // 随列宽（440pt 机型约 188pt）、标题
                // 块 34、副标题 14、间距 8，骨架逐项
                // 镜像，落地不跳。
                CardGrid {
                    ForEach(0..<4, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                            RoundedRectangle(cornerRadius: Theme.Radius.standard,
                                             style: .continuous)
                                .fill(.quaternary)
                                .aspectRatio(1, contentMode: .fit)
                            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                                RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous).fill(.quaternary)
                                    .frame(height: 13)
                                RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous).fill(.quaternary)
                                    .frame(width: 90, height: 13)
                            }
                            .frame(height: 34, alignment: .top)
                            RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous).fill(.quaternary)
                                .frame(width: 70, height: 11)
                                .frame(height: 14, alignment: .top)
                        }
                    }
                }
            }
        }
    }
}

private struct SearchSkeletonRow: View {
    var body: some View {
        HStack(spacing: Theme.Spacing.xl) {
            RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                .fill(.quaternary)
                .frame(width: 50, height: 50)
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous).fill(.quaternary)
                    .frame(width: 150, height: 14)
                RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous).fill(.quaternary)
                    .frame(width: 90, height: 11)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, minHeight: 64)
    }
}

/// 长按菜单「艺人简介」页：官方简介接口读取，读不到时
/// 显示诚实空态，不编造内容。
private struct SearchArtistInfoSheet: View {
    let artist: SearchViewModel.ArtistResult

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
                            if let url = artist.avatarURL?.resizedImageURL(256) {
                                CachedAsyncImage(url: url) {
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
                            Text(artist.name)
                                .font(AppFont.font(.title3, weight: .semibold))
                            Text(artist.source.displayName)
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
        if let neteaseID = artist.neteaseID {
            return await LXCatalogService.artistBriefDesc(platform: .wy, id: neteaseID)
        }
        return await LXCatalogService.artistBrief(
            source: artist.source, name: artist.name,
            artistID: artist.providerID, tracks: [])
    }
}

