import SwiftUI
#if os(iOS)
import UIKit
#endif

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
    }

    struct AlbumResult: Hashable, Identifiable {
        let id: String
        let name: String
        let artistName: String
        let coverURL: String?
        let neteaseID: Int?
        let source: LXCatalogPlatform
        let sourceID: String?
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
    @Published var loadedTabs: Set<Tab> = []
    @Published var platform: LXCatalogPlatform = .aggregate
    @Published private(set) var hotKeywords: [String] = []
    private var requestGeneration = 0
    /// Song-result depth already fetched for the current query+platform,
    /// so the artist/album tabs can reuse it instead of re-searching.
    private var loadedSongLimit = 0
    /// Loads currently in flight, keyed by platform|query|tab, so the
    /// debounced task and an explicit submit cannot double-send.
    private var inFlightKeys: Set<String> = []
    private var hotKeywordsLoaded = false
    private var hotKeywordsLoading = false
    /// When the hot-keyword chain last produced nothing; the chain is
    /// not re-issued for 60 seconds after a failure.
    private var hotKeywordsFailedAt: Date?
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

    /// Hot searches always come from NetEase, whichever platform the search itself targets
    /// (the default search platform is the aggregate one).
    func loadHotKeywords() async {
        // Fetched once per search session; clearing the text back to
        // empty must not re-issue the hot-keyword requests. A chain
        // that produced nothing (both sources failed) is not retried
        // for 60 seconds, so toggling the text cannot re-fire it.
        guard !hotKeywordsLoaded, !hotKeywordsLoading else { return }
        if let failedAt = hotKeywordsFailedAt,
           Date().timeIntervalSince(failedAt) < 60 {
            return
        }
        hotKeywordsLoading = true
        defer { hotKeywordsLoading = false }
        var keywords = (try? await LXCatalogService.hotKeywords(platform: .wy)) ?? []
        if keywords.count < 6 {
            keywords.append(contentsOf: (try? await NeteaseAPI.hotSongs(limit: 12))?.map(\.name) ?? [])
        }

        var seen = Set<String>()
        hotKeywords = keywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.localizedLowercase).inserted }
            .prefix(12)
            .map { $0 }
        if hotKeywords.isEmpty {
            hotKeywordsFailedAt = Date()
        } else {
            hotKeywordsLoaded = true
            hotKeywordsFailedAt = nil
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
                // MeloX shape: the combined tab searches songs only.
                // Artists/albums derive locally from song metadata and
                // playlists load lazily on their own tab, instead of
                // firing every type concurrently for one keyword.
                try await loadSongs(trimmed: trimmed, limit: 12, force: force)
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
                sourceID: sourceID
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

/// 搜索查询的共享状态：主窗口程序化打开搜索时清空它，
/// SearchView 与它双向同步（系统搜索条的输入最终落到
/// SearchView.searchText，这里是跨视图的同一份查询）。
final class SearchDockStore: ObservableObject {
    static let shared = SearchDockStore()

    @Published var query: String = ""

    private init() {}
}

#if os(iOS)
/// 搜索页侧滑返回的下层快照：主窗口切到搜索 tab 之前抓取
/// 当前窗口的真实画面（打开搜索前那个 tab 的页面），侧滑时
/// 铺在搜索页下层并带视差滑入，效果与系统 interactive pop
/// 露出上一页一致。系统 TabView 只渲染选中 tab，无法把上
/// 一个 tab 的活视图层叠到搜索页下面（再实例化一份根页会
/// 与 TabView 里那份共享导航栈、重复触发页面任务），故用
/// 进入搜索前一刻的窗口快照——像素与用户离开时完全一致，
/// 完成切换时下层快照与切回的真实 tab 页面重合，无跳变。
/// 快照裁掉底部系统底栏条：侧滑期间底栏位置由系统搜索条
/// 占据，留着快照里的底栏会与搜索条玻璃叠玻璃；裁掉后
/// 该条带露出壁纸层，与搜索静止时一致。
@MainActor
final class SearchReturnSnapshotStore: ObservableObject {
    static let shared = SearchReturnSnapshotStore()

    @Published private(set) var image: UIImage?
    /// 快照内容高度（pt，已裁掉底栏条）；与 windowSize 同比
    /// 还原到任意容器尺寸时保持纵横比。
    @Published private(set) var contentHeight: CGFloat = 0
    @Published private(set) var windowSize: CGSize = .zero
    /// 抓取时主窗口解析出的外观：搜索 tab 内的环境 colorScheme
    /// 可能被系统搜索态改写（见 IOSMainWindow #31 注释），
    /// 壁纸深浅图按抓取时这份选，与下层快照像素一致。
    @Published private(set) var colorScheme: ColorScheme = .light

    private init() {}

    /// 非隔离入口：TabView selection 绑定等回调恒在主线程，
    /// 但不依赖这一假设——主线程直接抓取，非主线程同步跳回
    /// 主线程抓取，避免 assumeIsolated 在意外线程上断言崩溃。
    nonisolated static func captureFromCurrentContext(colorScheme: ColorScheme,
                                                      returnTab: IOSTab) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                shared.captureCurrentWindow(colorScheme: colorScheme,
                                            returnTab: returnTab)
            }
        } else {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    shared.captureCurrentWindow(colorScheme: colorScheme,
                                                returnTab: returnTab)
                }
            }
        }
    }

    /// 切到搜索 tab 前调用：此时窗口仍显示上一个 tab，
    /// afterScreenUpdates: false 抓到的正是切换前的画面。
    /// 抓取失败时清空快照，衬底回退壁纸层（不回退黑底）。
    /// 同刻测量真实底栏几何（胶囊/搜索球窗口框），作侧滑
    /// 返回 chrome 形变的终态（见 SearchChromeMorphStore）。
    func captureCurrentWindow(colorScheme: ColorScheme, returnTab: IOSTab) {
        self.colorScheme = colorScheme
        guard let window = Self.keyWindow() else {
            image = nil
            return
        }
        SearchChromeMorphStore.shared.recordTabGeometry(in: window,
                                                        returnTab: returnTab)
        let bounds = window.bounds
        guard bounds.width > 0, bounds.height > 0 else {
            image = nil
            return
        }
        let renderer = UIGraphicsImageRenderer(size: bounds.size)
        let fullImage = renderer.image { _ in
            window.drawHierarchy(in: bounds, afterScreenUpdates: false)
        }
        let cropHeight = Self.tabBarTop(in: window) ?? bounds.height
        windowSize = bounds.size
        contentHeight = cropHeight
        if cropHeight < bounds.height,
           let cgImage = fullImage.cgImage?.cropping(
               to: CGRect(x: 0, y: 0,
                          width: bounds.width * fullImage.scale,
                          height: cropHeight * fullImage.scale)) {
            image = UIImage(cgImage: cgImage, scale: fullImage.scale,
                            orientation: fullImage.imageOrientation)
        } else {
            image = fullImage
        }
    }

    static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first
        return scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
    }

    static func findTabBar(in window: UIWindow) -> UITabBar? {
        func search(_ view: UIView) -> UITabBar? {
            if let tabBar = view as? UITabBar { return tabBar }
            for subview in view.subviews {
                if let found = search(subview) { return found }
            }
            return nil
        }
        return search(window)
    }

    /// 系统底栏在窗口坐标中的上沿：快照裁到此处为止，
    /// 迷你播放器 accessory 在底栏上方、保留在快照内。
    private static func tabBarTop(in window: UIWindow) -> CGFloat? {
        guard let tabBar = findTabBar(in: window), !tabBar.isHidden, tabBar.alpha > 0.01 else {
            return nil
        }
        let frame = tabBar.convert(tabBar.bounds, to: window)
        guard frame.minY > 0, frame.minY < window.bounds.height else { return nil }
        return frame.minY
    }
}

/// 搜索侧滑返回的 chrome 形变副本（#90 第 3 项）。
///
/// 根因：侧滑是自绘位移 + 快照下层，系统底栏 chrome 不随
/// 手势进度形变；松手完成切 tab 时系统才一次性把搜索条
/// 形变为底栏+搜索球，表现为底栏闪现。修法：侧滑期间
/// 隐藏真实 chrome，叠一层与手势进度同步的形变副本——
/// 右侧搜索条胶囊 frame 插值收缩为搜索球、左侧圆钮插值
/// 展开为底栏胶囊且 tab 图标淡入；进度 1 时副本终态与
/// 真实底栏重合，无动画切 tab 后副本淡出，无闪现无二次
/// 形变；取消时副本随回弹逆形变回搜索形态。
/// 几何全部实测：tab 形态在切入搜索前抓快照时测（胶囊/
/// 搜索球窗口框），搜索形态在侧滑接管后测（左圆钮框，
/// 搜索条框由圆钮右缘与搜索球右缘推导）。
@MainActor
final class SearchChromeMorphStore: ObservableObject {
    static let shared = SearchChromeMorphStore()

    @Published private(set) var isActive = false
    @Published var progress: Double = 0
    @Published private(set) var opacity: Double = 1

    private(set) var searchFieldFrame: CGRect = .zero
    private(set) var circleFrame: CGRect = .zero
    private(set) var tabPillFrame: CGRect = .zero
    private(set) var ballFrame: CGRect = .zero
    private(set) var query: String = ""
    private(set) var returnTab: IOSTab = .home

    private var measuredTabPillFrame: CGRect?
    private var measuredBallFrame: CGRect?
    private var fadeTask: Task<Void, Never>?

    private init() {}

    /// 切入搜索前（窗口仍是 tab 形态）测量真实底栏几何，
    /// 作形变终态；控件遍历不到时按条带标准度量兜底。
    func recordTabGeometry(in window: UIWindow, returnTab: IOSTab) {
        self.returnTab = returnTab
        guard let tabBar = SearchReturnSnapshotStore.findTabBar(in: window) else { return }
        let strip = tabBar.convert(tabBar.bounds, to: window)
        // 详情页等底栏隐藏的页面进搜索时条带几何不可信：
        // 保留上一次在 tab 根页测得的终态，不覆盖。
        guard !tabBar.isHidden, tabBar.alpha > 0.01, strip.height >= 20 else { return }
        let controls = Self.chromeControls(in: tabBar, window: window)
        let ball = controls
            .filter { $0.width <= $0.height * 1.4 && $0.midX > strip.midX }
            .max(by: { $0.midX < $1.midX })
        if let ball,
           let pillUnion = controls.filter { $0 != ball }.reduce(nil as CGRect?, {
               acc, frame in acc.map { $0.union(frame) } ?? frame
           }) {
            measuredBallFrame = ball
            measuredTabPillFrame = CGRect(
                x: pillUnion.minX - 6,
                y: pillUnion.midY - ball.height / 2,
                width: pillUnion.width + 12,
                height: ball.height
            )
        } else {
            let height = min(56, strip.height)
            let y = strip.midY - height / 2
            let fallbackBall = CGRect(x: strip.maxX - height - 16, y: y,
                                      width: height, height: height)
            measuredBallFrame = fallbackBall
            measuredTabPillFrame = CGRect(
                x: strip.minX + 16, y: y,
                width: fallbackBall.minX - 8 - (strip.minX + 16),
                height: height
            )
        }
    }

    /// 侧滑接管后启动形变：测搜索形态左圆钮框，搜索条框
    /// 由圆钮右缘到搜索球右缘推导（同条带、同高度）。
    /// 任一几何缺失则不启动（回退旧行为，不闪退不卡死）。
    @discardableResult
    func begin(query: String) -> Bool {
        guard let pill = measuredTabPillFrame, let ball = measuredBallFrame,
              let window = SearchReturnSnapshotStore.keyWindow(),
              let tabBar = SearchReturnSnapshotStore.findTabBar(in: window)
        else { return false }
        let controls = Self.chromeControls(in: tabBar, window: window)
        let circle = controls
            .filter { $0.width <= $0.height * 1.4 }
            .min(by: { $0.midX < $1.midX })
        let circleFrame = circle ?? CGRect(
            x: pill.minX, y: pill.minY, width: pill.height, height: pill.height)
        let searchFrame = CGRect(
            x: circleFrame.maxX + 8, y: pill.minY,
            width: ball.maxX - circleFrame.maxX - 8, height: pill.height)
        guard searchFrame.width > pill.height,
              Self.findSearchField(in: window) != nil || !controls.isEmpty
        else { return false }
        fadeTask?.cancel()
        self.query = query
        searchFieldFrame = searchFrame
        self.circleFrame = circleFrame
        tabPillFrame = pill
        ballFrame = ball
        progress = 0
        opacity = 1
        isActive = true
        return true
    }

    /// 切 tab 落定后淡出副本：终态与真实底栏重合，淡出
    /// 不可见；淡出毕复位，供下一次侧滑复用。
    func fadeOut() {
        fadeTask?.cancel()
        fadeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            withAnimation(.easeOut(duration: 0.18)) { opacity = 0 }
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            isActive = false
            opacity = 1
            progress = 0
        }
    }

    /// 取消侧滑/页面消失时立即收尾：副本已逆形变回搜索
    /// 形态，与真实 chrome 重合，撤下无跳变。
    func end() {
        fadeTask?.cancel()
        isActive = false
        opacity = 1
        progress = 0
    }

    /// 条带内控件的窗口框（去重：被其他控件框完全包含
    /// 的内层框丢弃，只留最外层控件框）。
    private static func chromeControls(in tabBar: UITabBar, window: UIWindow) -> [CGRect] {
        var frames: [CGRect] = []
        func walk(_ view: UIView) {
            for subview in view.subviews {
                let isControl = subview is UIControl
                    || String(describing: type(of: subview)).contains("Button")
                if isControl, !subview.isHidden, subview.alpha > 0.01 {
                    let frame = subview.convert(subview.bounds, to: window)
                    if frame.width >= 24, frame.height >= 24 {
                        frames.append(frame)
                    }
                }
                walk(subview)
            }
        }
        walk(tabBar)
        let sorted = frames.sorted { $0.width * $0.height > $1.width * $1.height }
        var kept: [CGRect] = []
        for frame in sorted where !kept.contains(where: { $0.contains(frame) }) {
            kept.append(frame)
        }
        return kept
    }

    private static func findSearchField(in window: UIWindow) -> UISearchTextField? {
        func search(_ view: UIView) -> UISearchTextField? {
            if let field = view as? UISearchTextField { return field }
            for subview in view.subviews {
                if let found = search(subview) { return found }
            }
            return nil
        }
        return search(window)
    }
}

/// chrome 形变副本视图：两颗液态玻璃胶囊按进度插值
/// frame 与内容透明度。坐标为窗口坐标（根覆盖层全屏
/// 忽略安全区，position 直接落窗口框）。
struct SearchChromeMorphOverlay: View {
    @ObservedObject private var store = SearchChromeMorphStore.shared

    var body: some View {
        if store.isActive {
            ZStack(alignment: .topLeading) {
                leftPill
                rightPill
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .opacity(store.opacity)
            .accessibilityHidden(true)
        }
    }

    private var progress: Double { store.progress }

    /// 左胶囊：圆钮（返回 tab 图标）→ 底栏胶囊（四 tab
    /// 图标+标签，选中蓝）。
    private var leftPill: some View {
        let frame = Self.lerp(store.circleFrame, store.tabPillFrame, progress)
        return ZStack {
            Image(systemName: Self.icon(for: store.returnTab))
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(.primary)
                .opacity(1 - Self.smoothstep(progress, 0.15, 0.45))
            HStack(spacing: 0) {
                ForEach(IOSMainWindow.tabItems, id: \.tab) { item in
                    VStack(spacing: 2) {
                        Image(systemName: item.icon)
                            .font(.system(size: 19, weight: .medium))
                        Text(item.title)
                            .font(.system(size: 10, weight: .medium))
                            .opacity(Self.smoothstep(progress, 0.6, 0.9))
                    }
                    .foregroundStyle(item.tab == store.returnTab ? Color.blue : Color.secondary)
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 10)
            .opacity(Self.smoothstep(progress, 0.35, 0.7))
        }
        .frame(width: frame.width, height: frame.height)
        .glassEffect(.regular.tint(Color(uiColor: .systemBackground).opacity(0.35)),
                     in: Capsule())
        .position(x: frame.midX, y: frame.midY)
    }

    /// 右胶囊：搜索条（放大镜+查询词+清除钮）→ 搜索球
    /// （放大镜居中）。
    private var rightPill: some View {
        let frame = Self.lerp(store.searchFieldFrame, store.ballFrame, progress)
        let textOpacity = 1 - Self.smoothstep(progress, 0.1, 0.4)
        let iconCenterX = 20 + (frame.width / 2 - 20) * Self.smoothstep(progress, 0.25, 0.85)
        return ZStack(alignment: .leading) {
            HStack(spacing: 6) {
                Text(store.query.isEmpty ? "搜索歌曲、歌手、专辑或歌单" : store.query)
                    .font(.system(size: 16))
                    .foregroundStyle(store.query.isEmpty ? Color.secondary : Color.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 38)
            .padding(.trailing, 12)
            .opacity(textOpacity)
            Image(systemName: "magnifyingglass")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
                .position(x: iconCenterX, y: frame.height / 2)
        }
        .frame(width: frame.width, height: frame.height)
        .glassEffect(.regular.tint(Color(uiColor: .systemBackground).opacity(0.35)),
                     in: Capsule())
        .position(x: frame.midX, y: frame.midY)
    }

    private static func icon(for tab: IOSTab) -> String {
        IOSMainWindow.tabItems.first { $0.tab == tab }?.icon ?? "house"
    }

    private static func lerp(_ a: CGRect, _ b: CGRect, _ t: Double) -> CGRect {
        let t = CGFloat(min(1, max(0, t)))
        return CGRect(
            x: a.minX + (b.minX - a.minX) * t,
            y: a.minY + (b.minY - a.minY) * t,
            width: a.width + (b.width - a.width) * t,
            height: a.height + (b.height - a.height) * t
        )
    }

    private static func smoothstep(_ x: Double, _ edge0: Double, _ edge1: Double) -> Double {
        let t = min(1, max(0, (x - edge0) / (edge1 - edge0)))
        return t * t * (3 - 2 * t)
    }
}
#endif

struct SearchView: View {
    @StateObject private var model: SearchViewModel
    @StateObject private var history = SearchHistoryStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dismissSearchAction) private var dismissSearchAction
    @State private var searchText: String = ""
    /// 内嵌在底栏里时（不是全屏盖层），左上角返回改走这条回调。
    private let onClose: (() -> Void)?
    /// 侧滑返回已由 chrome 形变副本完成形变时的收尾回调
    /// （无动画切 tab + 副本淡出）；nil 时侧滑完成走 onClose。
    private let onCloseChromeMorphed: (() -> Void)?
    /// 搜索根页的详情 push 入口（主窗口注入 searchPath
    /// 追加）：非空时结果卡与单曲菜单改走「停用搜索呈现
    /// 后 push」的 zoom 安全路径；nil（被 push 的搜索页）
    /// 走普通 NavigationLink。
    private let onPushDestination: ((Destination) -> Void)?
    /// 被 push 进已有导航栈时为 false：同一栈内只能有一个系统
    /// searchable，两个 UISearchController 争抢导航栏内联搜索框会
    /// 触发 “already borrowed” 崩溃；false 时改用顶部自绘搜索条。
    private let usesSystemSearchField: Bool
#if os(iOS)
    /// 底栏搜索框里的输入；底栏和搜索页共用这一份，谁改都能同步。
    @ObservedObject private var searchDock = SearchDockStore.shared
    @FocusState private var searchFieldFocused: Bool
    /// 搜索根页跟手侧滑返回：页面跟随手指的水平位移（pt）。
    @State private var swipeBackOffset: CGFloat = 0
    /// 本次手势已锁定为侧滑返回（横向主导），页面开始跟手。
    @State private var swipeBackEngaged = false
    /// 本次手势已判定为纵向滚动/横向货架，侧滑返回不再接管。
    @State private var swipeBackRejected = false
    /// 松手过阈值后的滑出动画进行中，防止重复触发。
    @State private var swipeBackCompleting = false
    /// 侧滑已接管：结果行点按抑制开关。自接管起覆盖跟
    /// 手、滑出、回弹全程，动画落定后才恢复——手指划过
    /// 结果行时行不得被误触发点按，手势结束也不补发
    /// （#85 第 3 项：误触结果行后回搜索页自动搜索）。
    @State private var swipeBackSuppressesTaps = false
    /// 容器宽度（背景测量），用于阈值、进度与滑出目标。
    @State private var swipeContainerWidth: CGFloat = 0
    /// 侧滑下层快照（打开搜索前 tab 的真实画面）。
    @ObservedObject private var returnSnapshot = SearchReturnSnapshotStore.shared
    /// 滑动页背景与衬底底带共用的壁纸层数据源，与主窗口
    /// containerBackground 的壁纸同一套，保证滑动前后连续。
    @ObservedObject private var backgroundStore = BackgroundImageStore.shared
    @ObservedObject private var dynamicWallpaper = DynamicWallpaperStore.shared
    /// 系统搜索呈现开关（searchable isPresented）：详情
    /// push 前置 false 停用搜索呈现（保留查询与结果），
    /// 内容回到正常托管后 zoom 源才找得到；回到搜索根
    /// 时置 true 重新展开搜索条。
    @State private var searchPresented = true
    /// 焦点抑制截止时刻（#91）：searchable 呈现（初次进入/
    /// pop 回来重开）会让系统自动聚焦搜索框弹键盘。呈现
    /// 后 0.6 秒内系统置起的焦点一律压回，只有用户点按
    /// 搜索条（窗口外）才放行弹键盘。
    @State private var focusSuppressionDeadline: Date?
    /// 待执行的详情 push 代次：侧滑接管/页面消失即递增
    /// 作废，防止延迟 push 在错误时机落栈。
    @State private var pendingPushGeneration = 0
    /// chrome 形变副本的启动代次与启动时侧滑进度：
    /// 键盘收起延迟启动期间手势已结束则作废启动。
    @State private var chromeMorphGeneration = 0
    @State private var chromeMorphStartProgress: Double = 0
    @ObservedObject private var chromeMorph = SearchChromeMorphStore.shared
#endif
    init(query: String, onClose: (() -> Void)? = nil,
         onCloseChromeMorphed: (() -> Void)? = nil,
         onPushDestination: ((Destination) -> Void)? = nil,
         usesSystemSearchField: Bool = true) {
        _model = StateObject(wrappedValue: SearchViewModel(query: query))
        _searchText = State(initialValue: query)
        self.onClose = onClose
        self.onCloseChromeMorphed = onCloseChromeMorphed
        self.onPushDestination = onPushDestination
        self.usesSystemSearchField = usesSystemSearchField
    }

    /// 侧滑返回进行中（页面已离开原位）：工具栏返回按钮
    /// 随页面一起「滑走」——系统导航栏不跟随内容位移，
    /// 不隐藏的话按钮会悬在露出的下层页面上。
    private var swipeBackInFlight: Bool {
        #if os(iOS)
        swipeBackOffset > 0
        #else
        false
        #endif
    }

    var body: some View {
        ZStack {
            #if os(iOS)
            if swipeBackOffset > 0 {
                swipeBackBackdrop
            }
            #endif
            searchScrollView
        }
        #if os(iOS)
        .background { swipeWidthMeasurer }
        // 搜索根页左边缘跟手侧滑：回到打开搜索前的 tab（与左上角
        // 返回、系统取消搜索同一条 closeSearch 路径）。只在搜索
        // tab 根页启用（onClose 非空）；被 push 的搜索页与 push
        // 进详情后都走系统侧滑返回，不与之冲突。
        .simultaneousGesture(searchRootSwipeBackGesture)
        #endif
    }

    private var searchScrollView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    platformPicker
                    musicSearchContent
                } else {
                    emptySearchPrompt
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, 8)
            #if os(iOS)
            // 侧滑接管后关掉内容点按：进行中的行 press 被
            // 取消、松手不补发点按；外层手势挂在 ZStack
            // 上不受影响（ScrollView 本身仍接收触摸）。
            .allowsHitTesting(!swipeBackSuppressesTaps)
            #endif
        }
        #if os(iOS)
        // 系统搜索框只在栈根形态用（搜索 tab 根 / 全屏盖层根）：
        // 搜索 tab 里它形变进底栏。被 push 进已有栈时
        // （usesSystemSearchField == false）不用系统搜索框，改用顶部
        // 自绘搜索条，避免与栈内其他 searchable 冲突崩溃。
        // onClose 只决定左上角返回走哪条路，与搜索框形态无关。
        .modifier(SearchDockFieldModifier(
            isEnabled: usesSystemSearchField,
            text: $searchText,
            presented: $searchPresented,
            focused: $searchFieldFocused
        ))
        .safeAreaInset(edge: .top) {
            if !usesSystemSearchField {
                searchBar
                    .padding(.bottom, 8)
                    .background(.ultraThinMaterial)
            }
        }
        .onSubmit(of: .search) {
            submitSearchAfterInputMethodCommits()
        }
        #else
        .searchable(text: $searchText, prompt: "Search songs, artists, albums, or playlists")
        .onSubmit(of: .search) {
            submitSearchAfterInputMethodCommits()
        }
        #endif
        #if os(iOS)
        .onChange(of: searchDock.query) { _, newValue in
            guard newValue != searchText else { return }
            searchText = newValue
        }
        #endif
        .onChange(of: searchText) { _, newValue in
            model.setQuery(newValue)
            #if os(iOS)
            if searchDock.query != newValue { searchDock.query = newValue }
            #endif
        }
        .navigationTitle("")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                // 侧滑进行中隐藏返回按钮：导航栏是系统 chrome、
                // 不随内容位移，按钮留在原地会悬在下层页面上；
                // 只摘按钮不摘整条导航栏，安全区不变、页面不跳。
                if !swipeBackInFlight {
                    Button {
                        if let onClose {
                            onClose()
                        } else if let dismissSearchAction {
                            dismissSearchAction()
                        } else {
                            dismiss()
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 16, weight: .semibold))
                    }
                    .accessibilityLabel("返回")
                }
            }
        }
        // One cancellable trigger for query, tab and platform (MeloX's
        // `.task(id:)` shape): each change cancels the previous task,
        // the 550 ms sleep debounces typing (a pause mid-word no
        // longer fires a full search per intermediate fragment) and
        // lets Chinese/third-party IMEs finish composing, and a
        // cancelled task sends nothing. The id carries the trimmed
        // query so trailing-space edits do not retrigger a search.
        .task(id: "\(model.tab.rawValue)-\(model.platform.rawValue)-\(searchText.trimmingCharacters(in: .whitespacesAndNewlines))") {
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                await model.loadHotKeywords()
            } else {
                try? await Task.sleep(for: .milliseconds(550))
                guard !Task.isCancelled else { return }
                await model.load(tab: model.tab)
            }
        }
        .onAppear {
            #if os(iOS)
            // 回到搜索根（详情 pop 回来/切回搜索 tab）时
            // 重新展开搜索呈现：push 前停用过呈现，查询与
            // 结果都在，搜索条形变回来与系统行为一致。
            // 同时清除底栏抑制并武装焦点抑制：重开呈现
            // 不许自动弹键盘，只有用户点按搜索条才弹。
            if onPushDestination != nil {
                BottomDockVisibilityStore.shared.setSearchChromeSuppressed(false)
                armFocusSuppression()
                searchPresented = true
            } else if usesSystemSearchField {
                armFocusSuppression()
            }
            #endif
        }
        #if os(iOS)
        .onChange(of: searchPresented) { _, presented in
            // 呈现重开即武装抑制（覆盖非 onAppear 的重开
            // 路径，如系统取消搜索后再次呈现）。
            if presented { armFocusSuppression() }
        }
        .onChange(of: searchFieldFocused) { _, focused in
            guard focused else { return }
            if let deadline = focusSuppressionDeadline, Date() < deadline {
                // 呈现后短窗内系统自动聚焦：压回，不弹键盘；
                // 压回后解除武装，紧接着的用户点按不再误伤。
                searchFieldFocused = false
                focusSuppressionDeadline = nil
            } else {
                // 窗口外聚焦来自用户点按搜索条：放行并解除武装。
                focusSuppressionDeadline = nil
            }
        }
        #endif
        .onDisappear {
            resignSearchInput()
            #if os(iOS)
            resetSwipeBackState()
            pendingPushGeneration += 1
            chromeMorphGeneration += 1
            chromeMorph.end()
            #endif
        }
        #if os(iOS)
        // 单曲菜单的详情入口走同一条停用后 push 路径。
        .environment(\.destinationPushOverride,
                     onPushDestination == nil ? nil : { destination in
                         pushDestination(destination)
                     })
        #endif
        #if os(iOS)
        // 跟手侧滑返回的视觉层：页面（内容 + 背景）跟随手指
        // 右移，前缘带阴影，与系统 interactive pop 一致；
        // 背景用与静止时 containerBackground 相同的壁纸层，
        // 随位移渐变为不透明——滑出的整页带着自己的壁纸走，
        // 不会在滑动中途从壁纸变成纯色底。
        .background {
            swipeWallpaperLayer
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(swipeSheetBackgroundOpacity)
                .ignoresSafeArea()
        }
        .offset(x: swipeBackOffset)
        // 前缘分离感用渐变条代替整页 shadow：整页阴影每
        // 帧离屏渲染是跟手卡顿来源之一；渐变条只画 16pt
        // 窄带，跟手帧率更稳（系统 pop 的前缘暗带同理）。
        .overlay(alignment: .leading) {
            if swipeBackOffset > 0 {
                LinearGradient(
                    colors: [.black.opacity(0.16), .clear],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: 16)
                .allowsHitTesting(false)
            }
        }
        // 锁定侧滑后停掉滚动，避免跟手时页面漂移或货架抢滑。
        .scrollDisabled(swipeBackEngaged)
        .allowsHitTesting(!swipeBackCompleting)
        #endif
    }

#if os(iOS)
    /// 跟手侧滑返回（系统 interactive pop 手感）：左边缘起手、
    /// 横向主导时接管，页面 1:1 跟随手指右移，下层露出打开
    /// 搜索前 tab 的真实页面并带视差滑入；
    /// 松手过阈值（或快速右甩）滑出并切回打开搜索前的 tab，
    /// 未过阈值弹簧回弹。方向锁定仲裁：纵向先占主导即放弃
    /// 本次手势（滚动照常），非边缘起手永不接管（横向货架
    /// 照常）；锁定后 scrollDisabled 停掉滚动防漂移。
    private var searchRootSwipeBackGesture: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .local)
            .onChanged { value in
                guard onClose != nil, !swipeBackCompleting, !swipeBackRejected else { return }
                guard value.startLocation.x < 28 else {
                    swipeBackRejected = true
                    return
                }
                let dx = value.translation.width
                let dy = value.translation.height
                if !swipeBackEngaged {
                    // 接管阈值提前（6pt）：越早锁定侧滑，行
                    // press 被取消得越早，误触窗口越小。
                    if dx > 6, dx > abs(dy) * 1.3 {
                        swipeBackEngaged = true
                        swipeBackSuppressesTaps = true
                        resignSearchInput()
                        // 侧滑接管作废待执行的详情 push，并
                        // 启动 chrome 形变副本（#90 第 3 项）。
                        pendingPushGeneration += 1
                        armChromeMorph()
                    } else if abs(dy) > 10, abs(dy) > abs(dx) * 1.2 {
                        swipeBackRejected = true
                        return
                    } else {
                        return
                    }
                }
                swipeBackOffset = min(max(dx, 0), swipeEffectiveWidth)
                updateChromeMorphProgress()
            }
            .onEnded { value in
                guard onClose != nil else { return }
                let wasEngaged = swipeBackEngaged
                swipeBackEngaged = false
                swipeBackRejected = false
                guard wasEngaged, !swipeBackCompleting else { return }
                let width = swipeEffectiveWidth
                let threshold = max(88, width * 0.26)
                let shouldComplete = value.translation.width >= threshold
                    || (value.translation.width > 40
                        && value.predictedEndTranslation.width >= width * 0.5)
                if shouldComplete {
                    swipeBackCompleting = true
                    // 速度感知 spring：初速取手势预测速度
                    // （预测终点差 / 0.25s），滑出衔接手指
                    // 速度不顿挫；抑制点按保持到页面关闭。
                    let velocity = (value.predictedEndTranslation.width
                        - value.translation.width) / 0.25
                    let remaining = max(width - swipeBackOffset, 1)
                    let initialVelocity = Double(min(max(velocity / remaining, 0), 12))
                    withAnimation(.interpolatingSpring(duration: 0.32, bounce: 0.08,
                                          initialVelocity: initialVelocity),
                                  completionCriteria: .logicallyComplete) {
                        swipeBackOffset = width
                        // chrome 副本与页面同弹簧形变到终态。
                        if chromeMorph.isActive { chromeMorph.progress = 1 }
                    } completion: {
                        chromeMorphGeneration += 1
                        if chromeMorph.isActive {
                            // 副本已形变到终态：无动画切 tab，
                            // 副本淡出收尾，无闪现无二次形变。
                            if let onCloseChromeMorphed {
                                onCloseChromeMorphed()
                            } else {
                                chromeMorph.end()
                                onClose?()
                            }
                        } else {
                            onClose?()
                        }
                    }
                } else {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.9),
                                  completionCriteria: .logicallyComplete) {
                        swipeBackOffset = 0
                        // 取消时副本随回弹逆形变回搜索形态。
                        if chromeMorph.isActive { chromeMorph.progress = 0 }
                    } completion: {
                        // 回弹落定后才恢复行点按，防松手补发。
                        swipeBackSuppressesTaps = false
                        chromeMorph.end()
                    }
                }
            }
    }

    private var swipeEffectiveWidth: CGFloat {
        swipeContainerWidth > 0 ? swipeContainerWidth : 390
    }

    private var swipeBackProgress: CGFloat {
        min(1, max(0, swipeBackOffset / swipeEffectiveWidth))
    }

    /// 页面背景不透明度：静止时透明（透出壁纸），跟手后在
    /// 前 56pt 内渐变为不透明，形成可滑出的整页。
    private var swipeSheetBackgroundOpacity: Double {
        min(1, Double(swipeBackOffset) / 56)
    }

    /// 滑出时露出的下层：打开搜索前 tab 的真实页面快照
    /// （进入搜索前一刻抓取，见 SearchReturnSnapshotStore），
    /// 带系统 interactive pop 式视差——下层从偏左 30% 屏宽
    /// 处随进度滑回原位，完成时与切回的真实 tab 页面重合。
    /// 不叠任何黑色压暗：用户要的是真实页面本身，前缘分离
    /// 感由搜索页自己的阴影承担。快照底部裁掉了系统底栏
    /// 条，该条带露出壁纸层，系统搜索条悬在其上不叠玻璃；
    /// 快照缺失（抓取失败）时整层回退壁纸，仍不回退黑底。
    private var swipeBackBackdrop: some View {
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                swipeWallpaperLayer
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let image = returnSnapshot.image {
                    Image(uiImage: image)
                        .resizable()
                        .frame(width: proxy.size.width,
                               height: swipeBackdropImageHeight(
                                   containerHeight: proxy.size.height))
                        .offset(x: swipeBackdropParallaxOffset(
                            containerWidth: proxy.size.width))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height,
                   alignment: .top)
            .clipped()
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    /// 快照在容器中的高度：按抓取时窗口尺寸同比还原，
    /// 保持纵横比与顶部对齐（导航栏位置与真实页面一致）。
    private func swipeBackdropImageHeight(containerHeight: CGFloat) -> CGFloat {
        let windowHeight = returnSnapshot.windowSize.height
        guard windowHeight > 0, returnSnapshot.contentHeight > 0 else {
            return containerHeight
        }
        return containerHeight * returnSnapshot.contentHeight / windowHeight
    }

    /// 下层视差位移：进度 0 时偏左 30% 屏宽，进度 1 时归零。
    private func swipeBackdropParallaxOffset(containerWidth: CGFloat) -> CGFloat {
        -(1 - swipeBackProgress) * containerWidth * 0.30
    }

    /// 与主窗口 containerBackground 相同的壁纸层（动态壁纸 /
    /// 用户壁纸 / 系统底色三选一，参数与 IOSMainWindow 的
    /// wallpaperLayer 逐项一致）：滑动页背景与衬底底带共用，
    /// 保证页面静止、滑动、露出下层三种状态底色连续。
    /// 深浅图按快照抓取时主窗口解析的外观选（搜索 tab 内
    /// 环境 colorScheme 可能被系统搜索态改写）。
    @ViewBuilder
    private var swipeWallpaperLayer: some View {
        if dynamicWallpaper.isEnabled, dynamicWallpaper.syncToApp {
            MoumusicDynamicWallpaperView(
                kind: dynamicWallpaper.kind,
                speed: dynamicWallpaper.speed,
                intensity: dynamicWallpaper.intensity
            )
            .overlay(Color.black.opacity(0.08).ignoresSafeArea())
        } else if backgroundStore.syncToApp,
                  let image = backgroundStore.image(for: returnSnapshot.colorScheme) {
            MoumusicWallpaperView(
                image: image,
                blurRadius: backgroundStore.blurRadius,
                dimAmount: 0.16
            )
        } else {
            Color(uiColor: .systemBackground)
        }
    }

    private var swipeWidthMeasurer: some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear { swipeContainerWidth = proxy.size.width }
                .onChange(of: proxy.size.width) { _, newValue in
                    swipeContainerWidth = newValue
                }
        }
    }

    private func resetSwipeBackState() {
        swipeBackOffset = 0
        swipeBackEngaged = false
        swipeBackRejected = false
        swipeBackCompleting = false
        swipeBackSuppressesTaps = false
    }

    /// 启动 chrome 形变副本：键盘在场时等收起落定（搜索
    /// 条回到条带）再接管，避免副本与下移中的真实 chrome
    /// 脱节；键盘不在场立即接管。延迟期间手势结束/页面
    /// 消失则代次作废、不启动。
    private func armChromeMorph() {
        chromeMorphGeneration += 1
        let generation = chromeMorphGeneration
        if searchFieldFocused {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                guard generation == chromeMorphGeneration,
                      swipeBackEngaged || swipeBackCompleting else { return }
                activateChromeMorph()
            }
        } else {
            activateChromeMorph()
        }
    }

    private func activateChromeMorph() {
        if chromeMorph.isActive {
            // 回弹未落定时再次接管：按当前副本进度重锚
            // 启动点，形变不跳变。
            let current = chromeMorph.progress
            let p = Double(swipeBackProgress)
            chromeMorphStartProgress = current >= 1 ? p : (p - current) / (1 - current)
            return
        }
        // 无动画启动：真实 chrome 同帧隐藏、副本同帧出现
        // 且框重合，无闪烁。
        withTransaction(Transaction(animation: nil)) {
            guard chromeMorph.begin(query: searchText) else { return }
            chromeMorphStartProgress = Double(swipeBackProgress)
            updateChromeMorphProgress()
        }
    }

    /// 副本进度 = 侧滑进度在启动点之后的归一化映射：
    /// 启动时页面已滑出一部分，副本从当前进度续形变到
    /// 1，与页面同步落定。
    private func updateChromeMorphProgress() {
        guard chromeMorph.isActive else { return }
        let start = chromeMorphStartProgress
        chromeMorph.progress = start >= 1
            ? 1
            : min(1, max(0, (Double(swipeBackProgress) - start) / (1 - start)))
    }

#endif

#if os(iOS)
    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(.secondary)
            TextField("搜索歌曲、歌手、专辑或歌单", text: $searchText)
                .focused($searchFieldFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { submitSearchAfterInputMethodCommits() }
            if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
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
#else
    private var searchBar: some View { EmptyView() }
#endif

    @ViewBuilder
    private var musicSearchContent: some View {
        tabPicker

        if !model.hasAttemptedSearch || (model.isLoading && currentEmpty) {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 300)
        } else if let errorMessage = model.errorMessage, currentEmpty {
            searchErrorState(errorMessage)
        } else {
            tabContent
        }
    }

    private func performSearch(_ submittedText: String? = nil) {
        let query = (submittedText ?? searchText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        searchText = query
        resignSearchInput()
        history.add(query)
        model.setQuery(query)
        // Submitting the query+tab already on screen must not resend
        // it: the non-forced load serves the loaded/cached results.
        // (The error page's explicit retry still forces a reload.)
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

    private var tabPicker: some View {
        Picker("搜索类型", selection: $model.tab) {
            ForEach(SearchViewModel.Tab.allCases) { tab in
                Text(tab.rawValue).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private var platformPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("搜索平台")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(model.platform.displayName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accent)
            }
            .padding(.horizontal, Theme.Layout.contentInset)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(LXCatalogPlatform.switcherCases) { platform in
                        Button {
                            model.setPlatform(platform)
                            resignSearchInput()
                        } label: {
                            HStack(spacing: 5) {
                                PlatformGlyph(platform: platform, size: 16)
                                // 选中态不用对勾：胶囊变强调色 +
                                // 文字加粗区分（图标随前景色变白）。
                                Text(platform.displayName)
                                    .font(.system(size: 13, weight: model.platform == platform ? .bold : .medium))
                            }
                            .font(.system(size: 13, weight: .medium))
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
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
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

    private var emptySearchPrompt: some View {
        VStack(alignment: .leading, spacing: 18) {
            if !history.entries.isEmpty {
                HStack {
                    Label("搜索历史", systemImage: "clock.arrow.circlepath")
                        .font(.headline)
                    Spacer()
                    Button("清空") { history.clear() }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 8)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 10)], spacing: 10) {
                    ForEach(history.entries, id: \.self) { item in
                        HStack(spacing: 6) {
                            Button {
                                searchText = item
                                performSearch(item)
                            } label: {
                                Text(item)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)

                            Button {
                                history.remove(item)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("删除 \(item)")
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 40)
                        .background(.quaternary.opacity(0.45), in: Capsule())
                    }
                }
            }

            if !model.hotKeywords.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("热门搜索", systemImage: "flame.fill")
                            .font(.headline)
                        Spacer()
                        Text(model.platform.displayName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 10)], spacing: 10) {
                        ForEach(model.hotKeywords, id: \.self) { keyword in
                            Button {
                                performSearch(keyword)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "magnifyingglass")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Theme.accent)
                                    Text(keyword)
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(.horizontal, 12)
                                .frame(minHeight: 44)
                                .background(.quaternary.opacity(0.45), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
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
                    TrackListView(tracks: Array(model.songs.prefix(6)))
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
            }
            if currentEmpty, !model.isLoading {
                EmptyStateView(icon: "magnifyingglass", title: "没有找到相关结果")
                    .frame(minHeight: 300)
            }
        case .songs:
            TrackListView(tracks: model.songs, registersAlbumZoomSources: true)
                .padding(.horizontal, Theme.Layout.contentInset - 10)
        case .artists:
            CardGrid(minWidth: 140) {
                artistCards(model.artists)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        case .albums:
            CardGrid {
                albumCards(model.albums)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        case .playlists:
            CardGrid {
                playlistCards(model.playlists)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private func artistCards(_ items: some Collection<SearchViewModel.ArtistResult>) -> some View {
        ForEach(Array(items)) { artist in
            if let neteaseID = artist.neteaseID {
                let destination = Destination.artist(neteaseID)
                cardLink(destination: destination) {
                    artistCard(artist, zoomSourceID: destination.zoomSourceID)
                }
            } else {
                let destination = Destination.lxArtist(
                    source: artist.source,
                    name: artist.name,
                    avatarURL: artist.avatarURL,
                    artistID: artist.providerID
                )
                cardLink(destination: destination) {
                    artistCard(artist, zoomSourceID: destination.zoomSourceID)
                }
            }
        }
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

    /// 搜索根页的详情 push（#90 第 5 项）：先停用搜索呈现
    /// （isPresented=false，保留查询与结果），等 chrome
    /// 形变落定、内容回到正常托管后再 push——searchable
    /// 托管下 zoom 源查找失效是详情闪现的根因，停用后
    /// 封面 zoom 与资料库/推荐/发现同一套。延迟期间侧滑
    /// 接管或页面消失即作废（代次守卫）。
    /// 武装焦点抑制：记录呈现时刻并立即压一次焦点；
    /// 0.6 秒窗口内系统自动聚焦会被 onChange 压回。
    private func armFocusSuppression() {
        #if os(iOS)
        focusSuppressionDeadline = Date().addingTimeInterval(0.6)
        DispatchQueue.main.async { searchFieldFocused = false }
        #endif
    }

    private func pushDestination(_ destination: Destination) {
        #if os(iOS)
        guard let onPushDestination else { return }
        pendingPushGeneration += 1
        let generation = pendingPushGeneration
        // 先置底栏抑制再停用搜索呈现：停用后的 0.32 秒与
        // zoom 期间系统底栏不闪现，搜索栈内底部恒定，
        // 不与搜索条来回横跳（#91）。
        BottomDockVisibilityStore.shared.setSearchChromeSuppressed(true)
        searchPresented = false
        resignSearchInput()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(320))
            guard generation == pendingPushGeneration else { return }
            onPushDestination(destination)
        }
        #endif
    }

    /// 结果卡链接：搜索根页走停用后 push（带按压反馈
    /// 弥补延迟），被 push 的搜索页走普通 NavigationLink
    /// （无系统 searchable 托管，zoom 本就正常）。
    @ViewBuilder
    private func cardLink<Label: View>(
        destination: Destination,
        @ViewBuilder label: () -> Label
    ) -> some View {
        if onPushDestination != nil {
            Button {
                pushDestination(destination)
            } label: {
                label()
            }
            .buttonStyle(PressableCardStyle())
        } else {
            NavigationLink(value: destination) {
                label()
            }
            .buttonStyle(.plain)
        }
    }

    private func resignSearchInput() {
        #if os(iOS)
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
        DispatchQueue.main.async {
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder),
                to: nil,
                from: nil,
                for: nil
            )
        }
        #endif
    }

    private func albumCards(_ items: some Collection<SearchViewModel.AlbumResult>) -> some View {
        ForEach(Array(items)) { album in
            if let neteaseID = album.neteaseID {
                let destination = Destination.album(neteaseID)
                cardLink(destination: destination) {
                    albumCard(album, zoomSourceID: destination.zoomSourceID)
                }
            } else {
                let destination = Destination.lxAlbum(
                    source: album.source,
                    id: album.sourceID,
                    name: album.name,
                    artistName: album.artistName,
                    coverURL: album.coverURL
                )
                cardLink(destination: destination) {
                    albumCard(album, zoomSourceID: destination.zoomSourceID)
                }
            }
        }
    }

    private func albumCard(_ album: SearchViewModel.AlbumResult, zoomSourceID: String?) -> some View {
        CoverCardBody(
            coverURL: album.coverURL?.resizedImageURL(384),
            title: album.name,
            subtitle: album.artistName,
            zoomSourceID: zoomSourceID
        )
    }

    private func playlistCards(_ items: some Collection<LXPlaylistSummary>) -> some View {
        ForEach(Array(items)) { playlist in
            let destination = Destination.lxPlaylist(source: playlist.source, id: playlist.id)
            cardLink(destination: destination) {
                CoverCardBody(
                    coverURL: playlist.coverURL?.resizedImageURL(384),
                    title: playlist.name,
                    subtitle: [playlist.source.displayName, playlist.author].compactMap { $0 }.joined(separator: " · "),
                    playCount: playlist.playCount,
                    zoomSourceID: destination.zoomSourceID
                )
            }
        }
    }
}

/// 结果卡按压反馈：停用后 push 有约 0.3 秒形变等待，
/// 按压缩放让点按即时有回应、不显得卡死。
private struct PressableCardStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

private struct SearchSkeletonRow: View {
    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(.quaternary)
                .frame(width: 44, height: 44)
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(.quaternary)
                .frame(height: 14)
            Spacer()
        }
        .redacted(reason: .placeholder)
        .frame(maxWidth: .infinity, minHeight: 50)
    }
}

#if os(iOS)
/// 全屏盖层才用系统搜索框；内嵌在底栏里时输入框就在底栏上，
/// 这里整个跳过，免得屏幕上下各挂一个搜索框。
private struct SearchDockFieldModifier: ViewModifier {
    let isEnabled: Bool
    @Binding var text: String
    @Binding var presented: Bool
    var focused: FocusState<Bool>.Binding

    func body(content: Content) -> some View {
        if isEnabled {
            content
                // placement 用系统默认：在搜索角色 tab 里搜索条
                // 形变进底栏（贴键盘上方），在全屏盖层里落回
                // 导航栏抽屉。写死 navigationBarDrawer 会把搜索
                // tab 的搜索条钉在顶部、形变不出来。
                // isPresented 绑定控制搜索呈现的启停：置 false
                // 停用呈现但保留查询（dismissSearch 会清空
                // 查询、结果随之消失，zoom 源无从登记），
                // 详情 push 前先停用、落定后 push（#90 第 5 项）。
                .searchable(
                    text: $text,
                    isPresented: $presented,
                    prompt: "搜索歌曲、歌手、专辑或歌单"
                )
                .searchFocused(focused)
        } else {
            content
        }
    }
}
#endif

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
