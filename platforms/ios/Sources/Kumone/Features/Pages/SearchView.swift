import SwiftUI
#if os(iOS)
import UIKit
#endif

// 搜索页（2026-12-15 整页重写）：底层按系统代码走——
// Tab(role:.search) + 系统 .searchable 挂搜索栈根、无
// isPresented 绑定、呈现全程不切换；查询只有 SearchView
// 的 searchText 一份状态，模型只做数据层（405 治理、
// 缓存、在途合并、热搜链保留）。旧补丁层（呈现切换、
// 焦点一次性消费、背景锚点挂载、双源查询同步、侧滑
// 返回快照+形变副本）已全部删除。

@MainActor
final class SearchHistoryStore: ObservableObject {
    static let shared = SearchHistoryStore()

    @Published private(set) var entries: [String]

    private let key = "moumusic.searchHistory.v1"
    private let limit = 12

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

@MainActor
final class SearchViewModel: ObservableObject {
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
        /// 平台原生歌手 ID（QQ mid / 酷狗 singerid / 汽水 id），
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

    var query: String
    // Switching tabs must not invalidate results: each tab loads lazily
    // on first visit and is then served from `loadedTabs` (MeloX's
    // per-keyword, per-kind result cache), so tab round-trips send no
    // new requests.
    @Published var tab: Tab = .all
    @Published var songs: [Track] = []
    @Published var artists: [ArtistResult] = []
    @Published var albums: [AlbumResult] = []
    @Published var playlists: [LXPlaylistSummary] = []
    @Published var isLoading = false
    @Published private(set) var hasAttemptedSearch = false
    @Published private(set) var errorMessage: String?
    /// 综合页歌单分区的独立失败信息：歌单拉取失败只在该
    /// 分区显示小重试条，不拖垮整页。
    @Published private(set) var playlistsError: String?
    @Published var loadedTabs: Set<Tab> = []
    /// 搜索平台：结果页顶部平台行切换（网易云/QQ/酷狗/
    /// 汽水），默认网易云——综合页单曲按该平台官方顺序取
    /// 前 8，聚合口径无法满足，故不再默认聚合。
    @Published var platform: LXCatalogPlatform = .wy
    /// 热搜词当前平台（根页「热搜词」前平台标识切换）。
    @Published var hotPlatform: LXCatalogPlatform = .wy
    @Published private(set) var hotKeywords: [String] = []
    private var requestGeneration = 0
    /// Song-result depth already fetched for the current query+platform,
    /// so the artist/album tabs can reuse it instead of re-searching.
    private var loadedSongLimit = 0
    /// Loads currently in flight, keyed by platform|query|tab, so the
    /// debounced task and an explicit submit cannot double-send.
    private var inFlightKeys: Set<String> = []
    private var hotKeywordsCache: [LXCatalogPlatform: [String]] = [:]
    private var hotKeywordsLoadingPlatforms: Set<LXCatalogPlatform> = []
    /// When a platform's hot-keyword chain last produced nothing;
    /// the chain is not re-issued for 60 seconds after a failure.
    private var hotKeywordsFailedAt: [LXCatalogPlatform: Date] = [:]
    /// 405 auto-retries already spent in the current context (max 2,
    /// after 6s then 14s). Reset on context switch, on success, and
    /// on a manual forced reload.
    private var rateLimitRetryCount = 0
    private var rateLimitRetryTab: Tab?
    private var rateLimitRetryTask: Task<Void, Never>?
    /// True while a 405 backoff sleep is pending: the loading state
    /// stays up across the wait instead of flashing an empty page.
    private var rateLimitBackoffPending = false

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
        var storedAt: Date
    }

    private var resultCache: [String: CachedSearchState] = [:]
    private static let resultCacheTTL: TimeInterval = 300

    init(query: String) {
        self.query = query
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
        switchContext()
    }

    /// 切换热搜平台并加载该平台热搜词（按平台缓存，
    /// 拉不到时整区隐藏、60 秒内不重发）。
    func setHotPlatform(_ newPlatform: LXCatalogPlatform) {
        hotPlatform = newPlatform
        if let cached = hotKeywordsCache[newPlatform] {
            hotKeywords = cached
            return
        }
        hotKeywords = []
        Task { await loadHotKeywords(platform: newPlatform) }
    }

    func loadHotKeywords(platform target: LXCatalogPlatform) async {
        if let cached = hotKeywordsCache[target] {
            if hotPlatform == target { hotKeywords = cached }
            return
        }
        guard !hotKeywordsLoadingPlatforms.contains(target) else { return }
        if let failedAt = hotKeywordsFailedAt[target],
           Date().timeIntervalSince(failedAt) < 60 {
            return
        }
        hotKeywordsLoadingPlatforms.insert(target)
        defer { hotKeywordsLoadingPlatforms.remove(target) }
        var keywords = (try? await LXCatalogService.hotKeywords(platform: target)) ?? []
        if target == .wy, keywords.count < 6 {
            keywords.append(contentsOf: (try? await NeteaseAPI.hotSongs(limit: 12))?.map(\.name) ?? [])
        }

        var seen = Set<String>()
        let cleaned = keywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.localizedLowercase).inserted }
            .prefix(10)
            .map { $0 }
        if cleaned.isEmpty {
            hotKeywordsFailedAt[target] = Date()
        } else {
            hotKeywordsCache[target] = cleaned
            hotKeywordsFailedAt[target] = nil
            if hotPlatform == target { hotKeywords = cleaned }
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
            loadedSongLimit: loadedSongLimit, storedAt: Date())
        pruneResultCache()
    }

    private func pruneResultCache() {
        let now = Date()
        resultCache = resultCache.filter {
            now.timeIntervalSince($0.value.storedAt) < Self.resultCacheTTL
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
        isLoading = false
        errorMessage = nil
        playlistsError = nil
        if let snapshot = freshSnapshot(platform: platform, query: query) {
            applySnapshot(snapshot)
        } else {
            loadedTabs.removeAll()
            loadedSongLimit = 0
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
        if force, !isRateLimitRetry {
            // A manual reload starts a fresh 405-retry budget.
            rateLimitRetryCount = 0
            rateLimitRetryTab = nil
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
            guard !loadedTabs.contains(tab) else { return }
        }
        let key = "\(platform.rawValue)|\(trimmed)|\(tab.rawValue)"
        guard !inFlightKeys.contains(key) else { return }
        inFlightKeys.insert(key)
        defer { inFlightKeys.remove(key) }

        let generation = requestGeneration
        hasAttemptedSearch = true
        errorMessage = nil
        isLoading = true
        defer {
            // A superseded load (tab switch cancels the view task
            // without bumping the generation) must not clear the
            // loading state of the load that replaced it; a pending
            // 405 backoff keeps the loading state up across its wait.
            if generation == requestGeneration, inFlightKeys.count <= 1,
               !rateLimitBackoffPending { isLoading = false }
        }

        func isCurrentRequest() -> Bool {
            generation == requestGeneration
        }

        var didLoad = false
        var lastError: Error?
        do {
            switch tab {
            case .all:
                // 综合页四分区：单曲（歌手/专辑由单曲元数据
                // 派生）+ 歌单。歌单独立容错：失败只记分区
                // 错误，不拖垮整页（见 playlistsError）。
                try await loadSongs(trimmed: trimmed, limit: 12, force: force)
                await loadPlaylistsForAll(trimmed: trimmed, force: force)
                didLoad = true
            case .songs:
                try await loadSongs(trimmed: trimmed, limit: 100, force: force)
                didLoad = true
            case .artists:
                if platform == .wy {
                    let result = try await NeteaseAPI.search(trimmed, type: .artists, limit: 100)
                    guard isCurrentRequest() else { return }
                    artists = (result.artists ?? []).map {
                        ArtistResult(id: "wy-\($0.id)", name: $0.name,
                                     neteaseID: $0.id, source: .wy, avatarURL: $0.picUrl)
                    }
                } else {
                    try await loadSongs(trimmed: trimmed, limit: 100, force: force)
                }
                didLoad = true
            case .albums:
                try await loadSongs(trimmed: trimmed, limit: 100, force: force)
                didLoad = true
            case .playlists:
                let result = try await LXCatalogService.searchSonglists(trimmed, platform: platform, limit: 100)
                guard isCurrentRequest() else { return }
                playlists = result
                playlistsError = nil
                didLoad = true
            }
        } catch is CancellationError {
            return
        } catch {
            lastError = error
        }

        guard isCurrentRequest() else { return }
        if didLoad {
            loadedTabs.insert(tab)
            rateLimitRetryCount = 0
            rateLimitRetryTab = nil
            storeCurrentSnapshot()
            return
        }
        guard let lastError else { return }
        // Surface the server's code/message (e.g. 接口错误 (-460))
        // instead of a generic failure, so a rejected request is
        // never mistaken for a genuine "no results". When results
        // from other categories are already on screen, one failing
        // category only hints — it must not blank the page.
        if isRateLimitError(lastError) {
            handleRateLimitFailure(tab: tab, generation: generation, error: lastError)
        } else if hasAnyResults {
            ToastCenter.shared.show("搜索失败：" + lastError.localizedDescription)
        } else {
            errorMessage = "搜索失败：" + lastError.localizedDescription
        }
    }

    /// 综合页歌单分区加载：与歌单分类共用同一份结果但不
    /// 标记分类已加载（分类页要 100 条深度）；失败只记
    /// 分区错误，单曲等其余分区照常显示。
    private func loadPlaylistsForAll(trimmed: String, force: Bool) async {
        if !force, !playlists.isEmpty, playlistsError == nil { return }
        let generation = requestGeneration
        do {
            let result = try await LXCatalogService.searchSonglists(trimmed, platform: platform, limit: 30)
            guard generation == requestGeneration else { return }
            playlists = result
            playlistsError = nil
        } catch is CancellationError {
            return
        } catch {
            guard generation == requestGeneration else { return }
            playlistsError = "歌单加载失败：" + error.localizedDescription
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
        if rateLimitRetryCount < 2 {
            rateLimitRetryCount += 1
            let delaySeconds = rateLimitRetryCount == 1 ? 6 : 14
            rateLimitBackoffPending = true
            isLoading = true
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
        if hasAnyResults {
            ToastCenter.shared.show("搜索繁忙，已保留当前结果，稍候重试")
        } else {
            // Keep the server's own wording (操作频繁，请稍候再试).
            var message = "搜索失败：" + error.localizedDescription
            if !message.contains("稍候") { message += "，稍候重试" }
            errorMessage = message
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
        // tab's 100 results back to 12.
        let effectiveLimit = max(limit, loadedSongLimit)
        let generation = requestGeneration
        let result = try await LXCatalogService.search(trimmed, platform: platform, limit: effectiveLimit)
        guard generation == requestGeneration else { return }
        songs = result
        loadedSongLimit = effectiveLimit
        rebuildMetadata(from: result)
        if effectiveLimit >= 100 { loadedTabs.insert(.songs) }
    }

    private func isRateLimitError(_ error: Error) -> Bool {
        if NeteaseAPI.isRateLimited(error) { return true }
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

        // On NetEase the artists tab holds real artist-search results;
        // song-derived cards must not overwrite them.
        if !(platform == .wy && loadedTabs.contains(.artists)) {
            artists = artistResults
        }
        albums = albumResults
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
    @StateObject private var model: SearchViewModel
    @StateObject private var history = SearchHistoryStore.shared
    @ObservedObject private var favorites = FavoritesStore.shared
    @EnvironmentObject private var player: PlayerService
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dismissSearchAction) private var dismissSearchAction
    /// 查询的唯一事实源：系统搜索条直接绑它，模型只接收
    /// 同步后的值做数据层工作，不再有第二份查询状态。
    @State private var searchText: String = ""
    @FocusState private var searchFieldFocused: Bool
    /// 长按菜单触发的批量下载（取到曲目后呈现下载页）。
    @State private var downloadSheetTracks: [Track] = []
    @State private var showDownloadSheet = false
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
        _model = StateObject(wrappedValue: SearchViewModel(query: query))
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
            .modifier(SearchSystemFieldModifier(
                isEnabled: usesSystemSearchField,
                text: $searchText,
                focused: $searchFieldFocused
            ))
            .onSubmit(of: .search) {
                submitSearchAfterInputMethodCommits()
            }
            .onChange(of: searchText) { _, newValue in
                model.setQuery(newValue)
            }
            .onReceive(NotificationCenter.default.publisher(for: .echoOpenSearch)) { _ in
                // 程序化打开全站搜索（详情页搜索球等入口）：
                // 清空查询进干净根页；点底栏搜索球切 tab
                // 不走这条通知，查询与结果原样保留。
                searchText = ""
            }
            .task(id: "\(model.tab.rawValue)-\(model.platform.rawValue)-\(trimmedQuery)") {
                if trimmedQuery.isEmpty {
                    await model.loadHotKeywords(platform: model.hotPlatform)
                } else {
                    try? await Task.sleep(for: .milliseconds(550))
                    guard !Task.isCancelled else { return }
                    await model.load(tab: model.tab)
                }
            }
            .sheet(isPresented: $showDownloadSheet) {
                DownloadOptionsSheet(tracks: downloadSheetTracks)
            }
            .sheet(item: $infoArtist) { artist in
                SearchArtistInfoSheet(artist: artist)
            }
    }

    // MARK: - Scroll container

    @ViewBuilder
    private var searchScrollView: some View {
        let scroll = ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if trimmedQuery.isEmpty {
                    rootContent
                } else {
                    resultsContent
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .top) {
            if !usesSystemSearchField {
                inlineSearchBar
                    .padding(.bottom, 8)
                    .background(.ultraThinMaterial)
            }
        }

        if isTabRoot {
            scroll.tabRootHeader(title: "搜索")
        } else {
            scroll
                .navigationTitle("搜索")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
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

    /// 被 push 形态的顶部自绘搜索条（系统搜索条只在搜索
    /// tab 根页与盖层形态使用）。
    private var inlineSearchBar: some View {
        HStack(spacing: 10) {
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
        .padding(.horizontal, 16)
        .frame(minHeight: 52)
        .compatGlass(interactive: true, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.top, 4)
    }

    // MARK: - Root page (history + hot words)

    @ViewBuilder
    private var rootContent: some View {
        if !history.entries.isEmpty {
            historySection
        }
        if !model.hotKeywords.isEmpty {
            hotSection
        }
        if history.entries.isEmpty, model.hotKeywords.isEmpty {
            EmptyStateView(icon: "magnifyingglass", title: "搜索歌曲、歌手、专辑或歌单")
                .frame(minHeight: 300)
        }
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("搜索历史")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("清空") { history.clear() }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            // 最多两排：流式胶囊排满两排后更早的历史不再
            // 显示（存储仍保留最近 12 条）。
            SearchFlowLayout(maxRows: 2, spacing: 8) {
                ForEach(history.entries, id: \.self) { item in
                    Button {
                        performSearch(item)
                    } label: {
                        Text(item)
                            .font(.system(size: 14))
                            .lineLimit(1)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 36)
                            .background(.quaternary.opacity(0.45), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("删除这条历史", role: .destructive) {
                            history.remove(item)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private var hotSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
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
                    HStack(spacing: 6) {
                        PlatformGlyph(platform: model.hotPlatform, size: 20)
                            .foregroundStyle(.primary)
                        Text("热搜词")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.primary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("切换热搜平台，当前\(model.hotPlatform.displayName)")
                Spacer()
                Text(model.hotPlatform.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            SearchFlowLayout(maxRows: 4, spacing: 8) {
                ForEach(Array(model.hotKeywords.enumerated()), id: \.offset) { index, keyword in
                    Button {
                        performSearch(keyword)
                    } label: {
                        HStack(spacing: 6) {
                            Text("\(index + 1)")
                                .font(.system(size: 12, weight: .bold).monospacedDigit())
                                .foregroundStyle(index < 3 ? Theme.accent : .secondary)
                            Text(keyword)
                                .font(.system(size: 14))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 36)
                        .background(.quaternary.opacity(0.45), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    // MARK: - Results page

    @ViewBuilder
    private var resultsContent: some View {
        platformRow
        categoryRow

        if !model.hasAttemptedSearch || (model.isLoading && currentEmpty) {
            SearchSkeletonView(tab: model.tab)
        } else if let errorMessage = model.errorMessage, currentEmpty {
            searchErrorState(errorMessage)
        } else {
            tabContent
        }
    }

    private var platformRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("音乐平台")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, Theme.Layout.contentInset)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(LXCatalogPlatform.switcherCases) { platform in
                        Button {
                            model.setPlatform(platform)
                        } label: {
                            HStack(spacing: 6) {
                                PlatformGlyph(platform: platform, size: 16)
                                Text(platform.displayName)
                                    .font(.system(size: 13,
                                                  weight: model.platform == platform ? .bold : .medium))
                            }
                            .foregroundStyle(model.platform == platform ? .white : .primary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(
                                model.platform == platform
                                    ? Theme.accent
                                    : Color.secondary.opacity(0.12),
                                in: Capsule()
                            )
                        }
                        .buttonStyle(.plain)
                        .frame(minHeight: 44)
                        .accessibilityLabel(platform.displayName)
                        .accessibilityAddTraits(model.platform == platform ? .isSelected : [])
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
    }

    private var categoryRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(SearchViewModel.Tab.allCases) { tab in
                    Button {
                        model.tab = tab
                    } label: {
                        Text(tab.rawValue)
                            .font(.system(size: 15,
                                          weight: model.tab == tab ? .semibold : .regular))
                            .foregroundStyle(model.tab == tab ? .white : .primary)
                            .padding(.horizontal, 16)
                            .frame(minHeight: 38)
                            .modifier(SearchCategoryCapsuleModifier(selected: model.tab == tab))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(model.tab == tab ? .isSelected : [])
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .animation(.spring(response: 0.3, dampingFraction: 0.85), value: model.tab)
        }
    }

    private func searchErrorState(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(Theme.accent)
            Text("搜索暂时不可用")
                .font(.headline)
            Text(message)
                .font(.subheadline)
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

    @ViewBuilder
    private var tabContent: some View {
        switch model.tab {
        case .all:
            if !model.songs.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeader(title: "单曲") { model.tab = .songs }
                        .padding(.horizontal, Theme.Layout.contentInset)
                    // 综合页单曲最多 8 首，按平台官方返回顺序。
                    TrackListView(tracks: Array(model.songs.prefix(8)),
                                  style: .search,
                                  showsSummary: false,
                                  showsBatchDownload: false,
                                  registersAlbumZoomSources: true,
                                  showsDestinationEntries: true)
                        .padding(.horizontal, Theme.Layout.contentInset - 10)
                }
            }
            if !model.artists.isEmpty {
                Shelf(title: "歌手", seeAll: { model.tab = .artists }) {
                    artistCards(model.artists.prefix(8))
                }
            }
            if !model.albums.isEmpty {
                Shelf(title: "专辑", seeAll: { model.tab = .albums }) {
                    albumCards(model.albums.prefix(8))
                }
            }
            if !model.playlists.isEmpty {
                Shelf(title: "歌单", seeAll: { model.tab = .playlists }) {
                    playlistCards(model.playlists.prefix(8))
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
                TrackListView(tracks: model.songs,
                              style: .search,
                              showsSummary: false,
                              showsBatchDownload: false,
                              registersAlbumZoomSources: true,
                              showsDestinationEntries: true)
                    .padding(.horizontal, Theme.Layout.contentInset - 10)
            }
        case .artists:
            if model.artists.isEmpty, !model.isLoading {
                EmptyStateView(icon: "magnifyingglass",
                               title: "没有找到「\(trimmedQuery)」相关歌手")
                    .frame(minHeight: 300)
            } else {
                CardGrid(minWidth: 140) {
                    artistCards(model.artists)
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        case .albums:
            if model.albums.isEmpty, !model.isLoading {
                EmptyStateView(icon: "magnifyingglass",
                               title: "没有找到「\(trimmedQuery)」相关专辑")
                    .frame(minHeight: 300)
            } else {
                CardGrid {
                    albumCards(model.albums)
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        case .playlists:
            if model.playlists.isEmpty, !model.isLoading {
                EmptyStateView(icon: "magnifyingglass",
                               title: "没有找到「\(trimmedQuery)」相关歌单")
                    .frame(minHeight: 300)
            } else {
                CardGrid {
                    playlistCards(model.playlists)
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
    }

    /// 分区失败小重试条：只占该分区位置，不整页报错。
    private func sectionRetryBar(message: String, retry: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(.secondary)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button("重试", action: retry)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.accent)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(.quaternary.opacity(0.4),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    // MARK: - Cards

    private func artistCards(_ items: some Collection<SearchViewModel.ArtistResult>) -> some View {
        ForEach(Array(items)) { artist in
            NavigationLink(value: artistDestination(artist)) {
                artistCard(artist, zoomSourceID: artistDestination(artist).zoomSourceID)
            }
            .buttonStyle(.plain)
            .contextMenu {
                artistMenuItems(artist)
            }
        }
    }

    private func artistDestination(_ artist: SearchViewModel.ArtistResult) -> Destination {
        if let neteaseID = artist.neteaseID {
            return .artist(neteaseID)
        }
        return .lxArtist(source: artist.source, name: artist.name,
                         avatarURL: artist.avatarURL, artistID: artist.providerID)
    }

    private func artistCard(_ artist: SearchViewModel.ArtistResult, zoomSourceID: String?) -> some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(.quaternary.opacity(0.35))
                if let url = artist.avatarURL?.resizedImageURL(384) {
                    CachedAsyncImage(url: url) {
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
            .libraryZoomSource(zoomSourceID)
            Text(artist.name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(width: 140)
        .contentShape(Rectangle())
    }

    private func albumCards(_ items: some Collection<SearchViewModel.AlbumResult>) -> some View {
        ForEach(Array(items)) { album in
            NavigationLink(value: albumDestination(album)) {
                CoverCardBody(
                    coverURL: album.coverURL?.resizedImageURL(384),
                    title: album.name,
                    subtitle: album.artistName,
                    zoomSourceID: albumDestination(album).zoomSourceID
                )
            }
            .buttonStyle(.plain)
            .contextMenu {
                albumMenuItems(album)
            }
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
        ForEach(Array(items)) { playlist in
            let destination = Destination.lxPlaylist(source: playlist.source, id: playlist.id)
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
            .contextMenu {
                playlistMenuItems(playlist)
            }
        }
    }

    // MARK: - Long-press menus (mirror detail-page ••• menus)

    @ViewBuilder
    private func artistMenuItems(_ artist: SearchViewModel.ArtistResult) -> some View {
        Button {
            infoArtist = artist
        } label: {
            Label("艺人简介", systemImage: "info.circle")
        }
        Button {
            toggleArtistFollow(artist)
        } label: {
            Label(isArtistFollowed(artist) ? "取消关注" : "关注歌手",
                  systemImage: isArtistFollowed(artist) ? "star.fill" : "star")
        }
        Divider()
        Button {
            playArtistHotSongs(artist, shuffled: false)
        } label: {
            Label("播放热门歌曲", systemImage: "play.fill")
        }
        Button {
            playArtistHotSongs(artist, shuffled: true)
        } label: {
            Label("随机播放", systemImage: "shuffle")
        }
        Divider()
        ShareLink(item: artist.name) {
            Label("分享", systemImage: "square.and.arrow.up")
        }
        Button {
            Task { await model.load(tab: model.tab, force: true) }
        } label: {
            Label("刷新", systemImage: "arrow.clockwise")
        }
    }

    @ViewBuilder
    private func albumMenuItems(_ album: SearchViewModel.AlbumResult) -> some View {
        Button {
            playAlbum(album, shuffled: false)
        } label: {
            Label("播放全部", systemImage: "play.fill")
        }
        Button {
            playAlbum(album, shuffled: true)
        } label: {
            Label("随机播放", systemImage: "shuffle")
        }
        Divider()
        Button {
            toggleAlbumCollect(album)
        } label: {
            Label(isAlbumCollected(album) ? "取消收藏" : "收藏专辑",
                  systemImage: isAlbumCollected(album) ? "bookmark.fill" : "bookmark")
        }
        if let artistID = album.artistNeteaseID {
            NavigationLink(value: Destination.artist(artistID)) {
                Label("去歌手", systemImage: "music.mic")
            }
        }
        #if os(iOS)
        Button {
            downloadAlbum(album)
        } label: {
            Label("批量下载", systemImage: "arrow.down.circle")
        }
        #endif
        Divider()
        ShareLink(item: "\(album.name) - \(album.artistName)") {
            Label("分享", systemImage: "square.and.arrow.up")
        }
        Button {
            Task { await model.load(tab: model.tab, force: true) }
        } label: {
            Label("刷新", systemImage: "arrow.clockwise")
        }
    }

    @ViewBuilder
    private func playlistMenuItems(_ playlist: LXPlaylistSummary) -> some View {
        Button {
            playPlaylist(playlist, shuffled: false)
        } label: {
            Label("播放全部", systemImage: "play.fill")
        }
        Button {
            playPlaylist(playlist, shuffled: true)
        } label: {
            Label("随机播放", systemImage: "shuffle")
        }
        Divider()
        Button {
            togglePlaylistCollect(playlist)
        } label: {
            Label(isPlaylistCollected(playlist) ? "取消收藏" : "收藏歌单",
                  systemImage: isPlaylistCollected(playlist) ? "star.fill" : "star")
        }
        #if os(iOS)
        Button {
            downloadPlaylist(playlist)
        } label: {
            Label("批量下载", systemImage: "arrow.down.circle")
        }
        #endif
        Divider()
        ShareLink(item: playlist.name) {
            Label("分享", systemImage: "square.and.arrow.up")
        }
        Button {
            Task { await model.load(tab: model.tab, force: true) }
        } label: {
            Label("刷新", systemImage: "arrow.clockwise")
        }
    }

    // MARK: - Menu actions

    private func isArtistFollowed(_ artist: SearchViewModel.ArtistResult) -> Bool {
        guard let followID = artist.followID else {
            return favorites.contains(kind: .artist, source: artist.source.rawValue,
                                      providerID: "name:\(artist.name)")
        }
        return favorites.contains(kind: .artist, source: artist.source.rawValue,
                                  providerID: followID)
    }

    private func toggleArtistFollow(_ artist: SearchViewModel.ArtistResult) {
        let key = "artist|\(artist.id)"
        guard !collectBusyKeys.contains(key) else {
            ToastCenter.shared.show("正在更新关注状态")
            return
        }
        let target = !isArtistFollowed(artist)
        guard let followID = artist.followID,
              OfficialCollectionsService.hasOfficialAccount(artist.source) else {
            // 无平台歌手 ID：本地关注并明说。
            favorites.setCollected(kind: .artist, source: artist.source.rawValue,
                                   providerID: "name:\(artist.name)", name: artist.name,
                                   coverURL: artist.avatarURL,
                                   subtitle: artist.source.displayName,
                                   collected: target)
            ToastCenter.shared.show(target ? "已本地关注歌手" : "已取消本地关注")
            return
        }
        guard OfficialCollectionsService.isLoggedIn(artist.source) else {
            ToastCenter.shared.show("登录后可关注歌手")
            return
        }
        collectBusyKeys.insert(key)
        Task {
            defer { collectBusyKeys.remove(key) }
            do {
                try await OfficialCollectionsService.setArtistFollowed(
                    platform: artist.source, artistID: followID, name: artist.name,
                    avatarURL: artist.avatarURL, followed: target)
                ToastCenter.shared.show(target ? "已关注歌手" : "已取消关注")
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func playArtistHotSongs(_ artist: SearchViewModel.ArtistResult, shuffled: Bool) {
        Task {
            let tracks = await fetchArtistHotSongs(artist)
            guard !tracks.isEmpty else {
                ToastCenter.shared.show("暂无热门歌曲")
                return
            }
            player.play(tracks: shuffled ? tracks.shuffled() : tracks, source: .none)
        }
    }

    private func fetchArtistHotSongs(_ artist: SearchViewModel.ArtistResult) async -> [Track] {
        if let neteaseID = artist.neteaseID {
            return (try? await NeteaseAPI.artist(id: neteaseID))?.hotSongs ?? []
        }
        if artist.source == .sd, let providerID = artist.providerID, !providerID.isEmpty,
           let native = try? await QishuiCatalogService.artistTracks(id: providerID, limit: 100),
           !native.isEmpty {
            return native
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
        return favorites.contains(kind: .album, source: album.source.rawValue,
                                  providerID: collectID)
    }

    private func toggleAlbumCollect(_ album: SearchViewModel.AlbumResult) {
        guard let collectID = album.collectID else {
            ToastCenter.shared.show("未能识别该专辑，无法收藏")
            return
        }
        let key = "album|\(album.id)"
        guard !collectBusyKeys.contains(key) else {
            ToastCenter.shared.show("正在更新收藏状态")
            return
        }
        let target = !isAlbumCollected(album)
        // 官方收藏专辑接口只有网易云/QQ（与详情页同口径）；
        // 其余平台与未登录走本地收藏并明说。
        guard album.source == .wy || album.source == .tx,
              OfficialCollectionsService.isLoggedIn(album.source) else {
            let added = favorites.toggle(kind: .album, source: album.source.rawValue,
                                         providerID: collectID, name: album.name,
                                         coverURL: album.coverURL,
                                         subtitle: album.artistName)
            ToastCenter.shared.show(added ? "已本地收藏专辑" : "已取消本地收藏")
            return
        }
        collectBusyKeys.insert(key)
        Task {
            defer { collectBusyKeys.remove(key) }
            do {
                try await OfficialCollectionsService.setAlbumCollected(
                    platform: album.source, albumID: collectID, name: album.name,
                    coverURL: album.coverURL, artistName: album.artistName,
                    collected: target)
                ToastCenter.shared.show(target ? "已收藏专辑" : "已取消收藏")
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func fetchAlbumTracks(_ album: SearchViewModel.AlbumResult) async -> [Track] {
        if let neteaseID = album.neteaseID {
            return (try? await NeteaseAPI.album(id: neteaseID))?.songs ?? []
        }
        return (try? await LXCatalogService.albumTracks(
            source: album.source, albumID: album.sourceID,
            name: album.name, artistName: album.artistName)) ?? []
    }

    private func playAlbum(_ album: SearchViewModel.AlbumResult, shuffled: Bool) {
        Task {
            let tracks = await fetchAlbumTracks(album)
            guard !tracks.isEmpty else {
                ToastCenter.shared.show("暂无可播放歌曲")
                return
            }
            player.play(tracks: shuffled ? tracks.shuffled() : tracks,
                        source: .none, context: .recents)
        }
    }

    private func downloadAlbum(_ album: SearchViewModel.AlbumResult) {
        Task {
            let tracks = await fetchAlbumTracks(album)
            guard !tracks.isEmpty else {
                ToastCenter.shared.show("暂无可下载歌曲")
                return
            }
            downloadSheetTracks = tracks
            showDownloadSheet = true
        }
    }

    private func isPlaylistCollected(_ playlist: LXPlaylistSummary) -> Bool {
        favorites.contains(kind: .playlist, source: playlist.source.rawValue,
                           providerID: playlist.id)
    }

    private func togglePlaylistCollect(_ playlist: LXPlaylistSummary) {
        let key = "playlist|\(playlist.id)"
        guard !collectBusyKeys.contains(key) else {
            ToastCenter.shared.show("正在更新收藏状态")
            return
        }
        let target = !isPlaylistCollected(playlist)
        guard OfficialCollectionsService.hasOfficialAccount(playlist.source),
              OfficialCollectionsService.isLoggedIn(playlist.source) else {
            let added = favorites.toggle(kind: .playlist, source: playlist.source.rawValue,
                                         providerID: playlist.id, name: playlist.name,
                                         coverURL: playlist.coverURL,
                                         subtitle: playlist.author)
            ToastCenter.shared.show(added ? "已本地收藏歌单" : "已取消本地收藏")
            return
        }
        collectBusyKeys.insert(key)
        Task {
            defer { collectBusyKeys.remove(key) }
            do {
                try await OfficialCollectionsService.setPlaylistCollected(
                    platform: playlist.source, playlistID: playlist.id,
                    name: playlist.name, coverURL: playlist.coverURL,
                    collected: target)
                ToastCenter.shared.show(target ? "已收藏歌单" : "已取消收藏")
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func fetchPlaylistTracks(_ playlist: LXPlaylistSummary) async -> [Track] {
        (try? await LXCatalogService.playlistDetail(source: playlist.source, id: playlist.id))?.tracks ?? []
    }

    private func playPlaylist(_ playlist: LXPlaylistSummary, shuffled: Bool) {
        Task {
            let tracks = await fetchPlaylistTracks(playlist)
            guard !tracks.isEmpty else {
                ToastCenter.shared.show("暂无可播放歌曲")
                return
            }
            player.play(tracks: shuffled ? tracks.shuffled() : tracks,
                        source: .none, context: .recents)
        }
    }

    private func downloadPlaylist(_ playlist: LXPlaylistSummary) {
        Task {
            let tracks = await fetchPlaylistTracks(playlist)
            guard !tracks.isEmpty else {
                ToastCenter.shared.show("暂无可下载歌曲")
                return
            }
            downloadSheetTracks = tracks
            showDownloadSheet = true
        }
    }

    // MARK: - Submit

    private func performSearch(_ submittedText: String? = nil) {
        let query = (submittedText ?? searchText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        searchText = query
        searchFieldFocused = false
        history.add(query)
        model.setQuery(query)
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

/// 系统搜索条挂载（独立 modifier，升 SDK 只动这一处）：
/// .searchable 挂搜索栈根内容、无 isPresented 绑定、默认
/// placement——在搜索角色 tab 里搜索条由系统形变进底栏，
/// 呈现全程不切换，键盘随系统行为（点搜索球进页弹键盘、
/// 详情返回不重新激活）。被 push 形态不挂系统搜索条。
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

/// 分类胶囊底：选中态强调色实心，未选中走液态玻璃
/// （iOS 26 原生玻璃，旧系统回落材质）。
private struct SearchCategoryCapsuleModifier: ViewModifier {
    let selected: Bool

    func body(content: Content) -> some View {
        if selected {
            content.background(Theme.accent, in: Capsule())
        } else {
            #if os(iOS)
            content.liquidGlass(interactive: true, in: Capsule())
            #else
            content.background(.regularMaterial, in: Capsule())
            #endif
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
        // 超出 maxRows 的子视图收进零尺寸，不绘制不占位。
        let placed = Set(rows.flatMap(\.indices))
        for index in subviews.indices where !placed.contains(index) {
            subviews[index].place(at: bounds.origin,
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

/// 加载骨架屏：行与卡的灰色占位，不用转圈。
private struct SearchSkeletonView: View {
    let tab: SearchViewModel.Tab

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch tab {
            case .all, .songs:
                ForEach(0..<6, id: \.self) { _ in SearchSkeletonRow() }
            case .artists:
                HStack(spacing: 14) {
                    ForEach(0..<4, id: \.self) { _ in
                        VStack(spacing: 8) {
                            Circle().fill(.quaternary).frame(width: 96, height: 96)
                            RoundedRectangle(cornerRadius: 4).fill(.quaternary)
                                .frame(width: 64, height: 12)
                        }
                    }
                }
            case .albums, .playlists:
                HStack(spacing: 14) {
                    ForEach(0..<3, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: 8) {
                            RoundedRectangle(cornerRadius: 10).fill(.quaternary)
                                .frame(width: 140, height: 140)
                            RoundedRectangle(cornerRadius: 4).fill(.quaternary)
                                .frame(width: 100, height: 12)
                        }
                    }
                }
            }
        }
        .redacted(reason: .placeholder)
        .padding(.horizontal, Theme.Layout.contentInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityHidden(true)
    }
}

private struct SearchSkeletonRow: View {
    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.quaternary)
                .frame(width: 50, height: 50)
            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: 4).fill(.quaternary)
                    .frame(width: 150, height: 14)
                RoundedRectangle(cornerRadius: 4).fill(.quaternary)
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
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 14) {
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
                        VStack(alignment: .leading, spacing: 4) {
                            Text(artist.name)
                                .font(.title3.weight(.semibold))
                            Text(artist.source.displayName)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }

                    if isLoading {
                        ProgressView()
                            .frame(maxWidth: .infinity, minHeight: 120)
                    } else if let brief, !brief.isEmpty {
                        Text(brief)
                            .font(.body)
                            .lineSpacing(4)
                    } else {
                        Text("暂无该歌手的简介")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(20)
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
            return (try? await NeteaseAPI.artist(id: neteaseID))?.artist.briefDesc
        }
        return await LXCatalogService.artistBrief(
            source: artist.source, name: artist.name,
            artistID: artist.providerID, tracks: [])
    }
}

/// 播放音质选择：系统原生 Menu（iOS 26 液态玻璃胀开效果，
/// 与歌单页 + 号小球同款）。选项按当前播放来源判定：账号
/// 官方音源列官方档位名，LX 音源列 LX 档位名，均低→高，
/// 最后一项固定「总是最高」。选中写入音质偏好（当前网络的
/// 档位），对后续播放生效；在播放页使用时同时按新档位
/// 重新解析当前歌曲。
struct QualityPreferenceMenu<LabelContent: View>: View {
    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var player: PlayerService

    /// 播放页传 true：选档后当前歌曲立即按新档位重新取流。
    var appliesToCurrentTrack = false
    @ViewBuilder var label: () -> LabelContent

    var body: some View {
        Menu {
            // Persistent explanation when the playing tier differs
            // from the selection (source downgrade, processing
            // protection cap, or a selection changed after this
            // stream resolved). The badge shows what is playing,
            // the checkmark what was selected; this line says why
            // they differ instead of leaving a transient toast as
            // the only explanation.
            if appliesToCurrentTrack, let notice = player.qualityPlaybackNotice {
                Section {
                    Label(notice, systemImage: "waveform")
                }
            }
            ForEach(QualitySupport.menuTiers(for: settings.playbackSourceMode)) { tier in
                Button {
                    pick(tier)
                } label: {
                    if isSelected(tier) {
                        Label(tierLabel(tier), systemImage: "checkmark")
                    } else {
                        Text(tierLabel(tier))
                    }
                }
            }
            Divider()
            Button {
                pickAlwaysHighest()
            } label: {
                if isAlwaysHighestSelected {
                    Label("总是最高", systemImage: "checkmark")
                } else {
                    Text("总是最高")
                }
            }
        } label: {
            label()
        }
        .accessibilityLabel("选择播放音质")
    }

    /// The checkmark follows the selection actually in force, never
    /// the served tier: badge = what is playing, checkmark = what
    /// was selected. On the player page a per-track pick pins this
    /// track's selection; picking 总是最高 stores a `.master`
    /// override, so that pair reads as 总是最高, while a concrete
    /// override under a later 总是最高 settings toggle still shows
    /// the concrete tier this track is actually playing under.
    /// Comparing by LX type keeps the legacy 320k alias (.higher)
    /// on the same stop as .exhigh.
    private func isSelected(_ tier: AudioQuality) -> Bool {
        if appliesToCurrentTrack, let override = player.trackQualityOverride {
            if settings.alwaysHighestQuality, override == .master { return false }
            return override.lxType == tier.lxType
        }
        guard !settings.alwaysHighestQuality else { return false }
        let actual = appliesToCurrentTrack ? player.currentQuality : settings.effectiveAudioQuality
        return actual.lxType == tier.lxType
    }

    private var isAlwaysHighestSelected: Bool {
        if appliesToCurrentTrack, let override = player.trackQualityOverride,
           override != .master {
            return false
        }
        return settings.alwaysHighestQuality
    }

    private func tierLabel(_ tier: AudioQuality) -> String {
        switch settings.playbackSourceMode {
        case .thirdParty:
            return "\(tier.displayName) · LX \(lxTierName(tier))"
        case .automatic, .official:
            return "\(tier.displayName) · \(tier.sourceDisplayName)"
        }
    }

    private func lxTierName(_ tier: AudioQuality) -> String {
        switch tier {
        case .standard: return "128k"
        case .exhigh, .higher: return "320k"
        case .lossless: return "FLAC"
        case .hires: return "FLAC 24-bit"
        case .master: return "JYMaster"
        case .atmos: return "Atmos"
        case .dolby: return "Dolby"
        case .surround: return "Surround"
        }
    }

    private func pick(_ tier: AudioQuality) {
        settings.applyQualityChoice(tier)
        if appliesToCurrentTrack {
            // selectQuality pins the tier to this track and
            // re-resolves it immediately: the badge drops to 检测中,
            // then republishes the new served tier (provider label
            // first, file measurement after).
            player.selectQuality(tier)
        }
    }

    private func pickAlwaysHighest() {
        settings.alwaysHighestQuality = true
        if appliesToCurrentTrack {
            player.selectQuality(.master)
        }
    }
}

/// 自绘搜索条：替代系统 .searchable 用在歌单类页面上。同一导航栈内
/// 只能有一个系统 searchable（两个 UISearchController 争抢导航栏内联
/// 搜索框会触发 “already borrowed” 崩溃），这类页面改用自绘条后，
/// 栈内任何位置再 push 搜索页都不会冲突。样式与设置页的常驻搜索条
/// 一致（液态玻璃胶囊 + 聚焦时出现取消按钮）。
struct InlineSearchField: View {
    @Binding var text: String
    var prompt: String
    var onSubmit: (() -> Void)? = nil
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField(prompt, text: $text)
                    .focused($isFocused)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { onSubmit?() }
                if !text.isEmpty {
                    Button {
                        text = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空搜索")
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            #if os(iOS)
            .liquidGlass(interactive: true, in: Capsule())
            #else
            .background(.regularMaterial, in: Capsule())
            #endif

            if isFocused || !text.isEmpty {
                Button("取消") {
                    text = ""
                    isFocused = false
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Theme.accent)
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .animation(.easeInOut(duration: 0.2), value: isFocused)
        .animation(.easeInOut(duration: 0.2), value: text.isEmpty)
    }
}
