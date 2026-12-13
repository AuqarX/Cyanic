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
    /// Generation that already spent its single post-405 auto-retry.
    private var rateLimitRetriedGeneration = -1

    init(query: String) {
        self.query = query
    }

    func setQuery(_ newQuery: String) {
        let trimmedNew = newQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOld = query.trimmingCharacters(in: .whitespacesAndNewlines)
        query = newQuery
        guard trimmedNew != trimmedOld else { return }
        invalidatePendingResults()
    }

    func setPlatform(_ newPlatform: LXCatalogPlatform) {
        guard newPlatform != platform else { return }
        platform = newPlatform
        invalidatePendingResults()
    }

    /// Hot searches always come from NetEase, whichever platform the search itself targets
    /// (the default search platform is the aggregate one).
    func loadHotKeywords() async {
        // Fetched once per search session; clearing the text back to
        // empty must not re-issue the hot-keyword requests.
        guard !hotKeywordsLoaded else { return }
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
        if !hotKeywords.isEmpty { hotKeywordsLoaded = true }
    }

    private func invalidatePendingResults() {
        requestGeneration += 1
        loadedTabs.removeAll()
        loadedSongLimit = 0
        songs = []
        artists = []
        albums = []
        playlists = []
        isLoading = false
        hasAttemptedSearch = false
        errorMessage = nil
    }

    func load(tab: Tab, force: Bool = false) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, force || !loadedTabs.contains(tab) else { return }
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
            // loading state of the load that replaced it.
            if generation == requestGeneration, inFlightKeys.count <= 1 { isLoading = false }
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
        if didLoad { loadedTabs.insert(tab) }
        // Surface the server's code/message (e.g. 接口错误 (-460))
        // instead of a generic failure, so a rejected request is
        // never mistaken for a genuine "no results".
        guard let lastError, !hasResults(for: tab) else { return }
        if isRateLimitError(lastError) {
            // Keep the server's own wording (操作频繁，请稍候再试)
            // and retry exactly once after a backoff; a second 405
            // waits for the manual retry instead of looping requests
            // into the rate-limit window.
            var message = "搜索失败：" + lastError.localizedDescription
            if !message.contains("稍候") { message += "，稍候重试" }
            errorMessage = message
            scheduleRateLimitRetry(tab: tab, generation: generation)
        } else {
            errorMessage = "搜索失败：" + lastError.localizedDescription
        }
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

    private func scheduleRateLimitRetry(tab: Tab, generation: Int) {
        guard rateLimitRetriedGeneration != generation else { return }
        rateLimitRetriedGeneration = generation
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, generation == self.requestGeneration, self.tab == tab else { return }
            await self.load(tab: tab, force: true)
        }
    }

    private func hasResults(for tab: Tab) -> Bool {
        switch tab {
        case .all:
            return !songs.isEmpty || !artists.isEmpty || !albums.isEmpty || !playlists.isEmpty
        case .songs:
            return !songs.isEmpty
        case .artists:
            return !artists.isEmpty
        case .albums:
            return !albums.isEmpty
        case .playlists:
            return !playlists.isEmpty
        }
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
                        avatarURL: artist.picUrl
                    ))
                } else if let avatarURL = artist.picUrl,
                          let index = artistResults.firstIndex(where: { $0.id == key }),
                          artistResults[index].avatarURL == nil {
                    artistResults[index].avatarURL = avatarURL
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

/// 搜索框形态。tabBar：搜索 tab 根，系统搜索框由 TabView 层
/// searchable 接管做底栏液态玻璃形变，本页不挂自己的
/// searchable，文本与焦点走外部 binding（主窗口持有）。
/// drawer：导航栈内的系统搜索框（iPad 全屏盖层 / 分屏内嵌）。
/// inline：被 push 进已有栈，顶部自绘搜索条——同一栈内只能
/// 有一个系统 searchable，两个 UISearchController 争抢导航栏
/// 内联搜索框会触发 “already borrowed” 崩溃。
enum SearchFieldMode {
    case tabBar
    case drawer
    case inline
}

struct SearchView: View {
    @StateObject private var model: SearchViewModel
    @StateObject private var history = SearchHistoryStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dismissSearchAction) private var dismissSearchAction
    @Environment(\.isSearching) private var isSearching
    @State private var searchText: String = ""
    /// 内嵌在底栏里时（不是全屏盖层），左上角返回改走这条回调。
    private let onClose: (() -> Void)?
    private let fieldMode: SearchFieldMode
    /// tabBar 形态的外部文本/焦点（TabView 层 searchable 的
    /// binding）；其余形态为 nil，走本页自己的状态。
    private let externalText: Binding<String>?
    private let externalFocused: FocusState<Bool>.Binding?
    /// tabBar 形态下系统解除搜索呈现（点取消）时的收尾回调。
    private let onSearchPresentationEnded: (() -> Void)?
#if os(iOS)
    /// 底栏搜索框里的输入；底栏和搜索页共用这一份，谁改都能同步。
    @ObservedObject private var searchDock = SearchDockStore.shared
    @EnvironmentObject private var bilibili: BilibiliSessionStore
    @EnvironmentObject private var settings: SettingsManager
    @FocusState private var searchFieldFocused: Bool
    @State private var biliSelected = false
    @State private var didAutoFocusDrawer = false
    @EnvironmentObject private var player: PlayerService
#endif
    init(query: String, onClose: (() -> Void)? = nil, fieldMode: SearchFieldMode = .drawer,
         externalText: Binding<String>? = nil,
         externalFocused: FocusState<Bool>.Binding? = nil,
         onSearchPresentationEnded: (() -> Void)? = nil) {
        _model = StateObject(wrappedValue: SearchViewModel(query: query))
        _searchText = State(initialValue: externalText?.wrappedValue ?? query)
        self.onClose = onClose
        self.fieldMode = fieldMode
        self.externalText = externalText
        self.externalFocused = externalFocused
        self.onSearchPresentationEnded = onSearchPresentationEnded
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    platformPicker
                    #if os(iOS)
                    if biliSelected, settings.bilibiliMode != .disabled {
                        BilibiliSearchResults(keyword: searchText)
                    } else {
                        musicSearchContent
                    }
                    #else
                    musicSearchContent
                    #endif
                } else {
                    emptySearchPrompt
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, 8)
        }
        #if os(iOS)
        // 下滑内容时键盘跟手收起、搜索呈现保持，内容位移与
        // 键盘同一条曲线，过渡不跳变。
        .scrollDismissesKeyboard(.interactively)
        // 系统搜索框的归属按形态分：tabBar 形态归 TabView 层
        // （本页不挂 searchable，否则会被本栈接管成导航栏
        // 抽屉、与底栏条双实例重影）；drawer 形态挂本页的
        // 系统搜索框；inline 形态用顶部自绘搜索条。
        // onClose 只决定左上角返回走哪条路，与搜索框形态无关。
        .modifier(SearchDockFieldModifier(
            isEnabled: fieldMode == .drawer,
            text: $searchText,
            focused: $searchFieldFocused
        ))
        .safeAreaInset(edge: .top) {
            if fieldMode == .inline {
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
        // 查询文本只有一个真相源：drawer 形态走 SearchDockStore
        // （iPad 盖层与主窗口共享），tabBar 形态走主窗口的外部
        // binding（系统搜索框直接写它）。本页 searchText 只做
        // 镜像与结果驱动，不再双向往返写系统搜索框的 binding。
        .onChange(of: searchDock.query) { newValue in
            guard fieldMode == .drawer, newValue != searchText else { return }
            searchText = newValue
        }
        .onChange(of: externalText?.wrappedValue) { newValue in
            guard let newValue, newValue != searchText else { return }
            searchText = newValue
        }
        .onChange(of: isSearching) { searching in
            if !searching, fieldMode == .tabBar {
                onSearchPresentationEnded?()
            }
        }
        .onAppear {
            // drawer 形态（盖层/内嵌）打开即聚焦弹键盘；只在
            // 首次出现时做，从详情 pop 回来不重复弹。
            if fieldMode == .drawer, !didAutoFocusDrawer {
                didAutoFocusDrawer = true
                searchFieldFocused = true
            }
        }
        #endif
        .onChange(of: searchText) { newValue in
            model.setQuery(newValue)
            #if os(iOS)
            if fieldMode == .drawer, searchDock.query != newValue { searchDock.query = newValue }
            if let externalText, externalText.wrappedValue != newValue {
                externalText.wrappedValue = newValue
            }
            #endif
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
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
        // One cancellable trigger for query, tab and platform (MeloX's
        // `.task(id:)` shape): each change cancels the previous task,
        // the 350 ms sleep debounces typing and lets Chinese/third-party
        // IMEs finish composing, and a cancelled task sends nothing.
        .task(id: "\(model.tab.rawValue)-\(model.platform.rawValue)-\(searchText)") {
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                await model.loadHotKeywords()
            } else {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                await model.load(tab: model.tab)
            }
        }
        .onDisappear {
            resignSearchInput()
        }
    }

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
        Task { await model.load(tab: model.tab, force: true) }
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
                Text(biliSelected ? "哔哩哔哩" : model.platform.displayName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accent)
            }
            .padding(.horizontal, Theme.Layout.contentInset)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(LXCatalogPlatform.switcherCases) { platform in
                        Button {
                            #if os(iOS)
                            biliSelected = false
                            #endif
                            model.setPlatform(platform)
                            resignSearchInput()
                        } label: {
                            HStack(spacing: 5) {
                                if model.platform == platform, !biliSelected {
                                    Image(systemName: "checkmark")
                                        .font(.caption2.weight(.bold))
                                }
                                Text(platform.displayName)
                            }
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(model.platform == platform && !biliSelected ? .white : .primary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(
                                model.platform == platform && !biliSelected
                                    ? Theme.accent
                                    : Color.secondary.opacity(0.12),
                                in: Capsule()
                            )
                        }
                        .buttonStyle(.plain)
                        .frame(minHeight: 44)
                    }
#if os(iOS)
                    if settings.bilibiliMode != .disabled {
                    Button {
                        biliSelected = true
                        searchFieldFocused = false
                    } label: {
                        HStack(spacing: 5) {
                            if biliSelected {
                                Image(systemName: "checkmark")
                                    .font(.caption2.weight(.bold))
                            }
                            BrandIconView(name: "BrandBilibili")
                                .frame(width: 16, height: 16)
                            Text("哔哩哔哩")
                        }
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(biliSelected ? .white : .primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(biliSelected ? Theme.accent : Color.secondary.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
                    }
#endif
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
            TrackListView(tracks: model.songs)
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
                NavigationLink(value: Destination.artist(neteaseID)) {
                    artistCard(artist)
                }
                .buttonStyle(.plain)
            } else {
                NavigationLink(value: Destination.lxArtist(
                    source: artist.source,
                    name: artist.name,
                    avatarURL: artist.avatarURL
                )) {
                    artistCard(artist)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func artistCard(_ artist: SearchViewModel.ArtistResult) -> some View {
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
            Text(artist.name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(width: 140)
        .contentShape(Rectangle())
    }

    /// 收键盘只走 SwiftUI 焦点这一套真相：UIKit 的
    /// resignFirstResponder 收了键盘、FocusState 却仍是 true，
    /// 下一轮布局 SwiftUI 会重新断言第一响应者，搜索呈现被
    /// 反复拉起放下（过渡闪烁与退出跳变的推手）。
    private func resignSearchInput() {
        #if os(iOS)
        if let externalFocused {
            externalFocused.wrappedValue = false
        }
        searchFieldFocused = false
        #endif
    }

    private func albumCards(_ items: some Collection<SearchViewModel.AlbumResult>) -> some View {
        ForEach(Array(items)) { album in
            if let neteaseID = album.neteaseID {
                NavigationLink(value: Destination.album(neteaseID)) {
                    albumCard(album)
                }
                .buttonStyle(.plain)
            } else {
                NavigationLink(value: Destination.lxAlbum(
                    source: album.source,
                    id: album.sourceID,
                    name: album.name,
                    artistName: album.artistName,
                    coverURL: album.coverURL
                )) {
                    albumCard(album)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func albumCard(_ album: SearchViewModel.AlbumResult) -> some View {
        CoverCardBody(
            coverURL: album.coverURL?.resizedImageURL(384),
            title: album.name,
            subtitle: album.artistName
        )
    }

    private func playlistCards(_ items: some Collection<LXPlaylistSummary>) -> some View {
        ForEach(Array(items)) { playlist in
            NavigationLink(value: Destination.lxPlaylist(source: playlist.source, id: playlist.id)) {
                CoverCardBody(
                    coverURL: playlist.coverURL?.resizedImageURL(384),
                    title: playlist.name,
                    subtitle: [playlist.source.displayName, playlist.author].compactMap { $0 }.joined(separator: " · "),
                    playCount: playlist.playCount
                )
            }
            .buttonStyle(.plain)
        }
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
/// drawer 形态（iPad 全屏盖层 / 分屏内嵌）的系统搜索框：
/// 落回导航栏抽屉。tabBar 形态的搜索框归 TabView 层
/// searchable，这里整个跳过，免得同屏两个搜索框实例。
private struct SearchDockFieldModifier: ViewModifier {
    let isEnabled: Bool
    @Binding var text: String
    var focused: FocusState<Bool>.Binding

    func body(content: Content) -> some View {
        if isEnabled {
            content
                .searchable(
                    text: $text,
                    prompt: "搜索歌曲、歌手、专辑或歌单"
                )
                .searchFocused(focused)
        } else {
            content
        }
    }
}
#endif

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
