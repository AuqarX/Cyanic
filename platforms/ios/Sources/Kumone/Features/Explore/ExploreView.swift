import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

@MainActor
final class ExploreViewModel: ObservableObject {
    static let shared = ExploreViewModel()

    static let categories = [
        "推荐", "最热", "最新", "华语", "流行", "摇滚", "民谣", "电子",
        "轻音乐", "说唱", "古典", "影视原声", "ACG", "古风", "怀旧", "治愈",
    ]

    @Published var platform: LXCatalogPlatform = .kw
    @Published var selectedCategory = "推荐"
    /// Platform-native recommendation playlists are rendered separately from
    /// category results so the first section can stay horizontal.
    @Published var officialPlaylists: [LXPlaylistSummary] = []
    @Published var playlists: [LXPlaylistSummary] = []
    @Published var tracks: [Track] = []
    @Published var toplists: [ToplistItem] = []
    @Published var isLoading = false
    @Published var hasMore = true
    @Published var errorMessage: String?

    private var page = 1
    private var loadTask: Task<Void, Never>?
    private var requestGeneration = 0

    private var lastHomeKey: String?

    /// Explore starts on the platform chosen on the home page and follows it when that choice changes. It must not
    /// follow on every appearance: coming back from a playlist re-ran this and threw away the platform picked here.
    func followHome(platform: LXCatalogPlatform, mode: String) {
        let key = "\(mode)-\(platform.rawValue)"
        guard key != lastHomeKey else { return }
        lastHomeKey = key
        prepare(platform: platform)
    }

    func prepare(platform: LXCatalogPlatform) {
        guard platform != self.platform else { return }
        self.platform = platform
        requestGeneration += 1
        loadTask?.cancel()
        isLoading = false
        officialPlaylists = []
        playlists = []
        tracks = []
        toplists = []
        page = 1
        hasMore = true
        errorMessage = nil
    }

    func selectPlatform(_ platform: LXCatalogPlatform) {
        guard platform != self.platform else { return }
        prepare(platform: platform)
        loadTask?.cancel()
        loadTask = Task { await loadMore() }
    }

    func select(_ category: String) {
        requestGeneration += 1
        loadTask?.cancel()
        isLoading = false
        selectedCategory = category
        officialPlaylists = []
        playlists = []
        tracks = []
        toplists = []
        page = 1
        hasMore = true
        errorMessage = nil
        loadTask = Task { await loadMore() }
    }

    /// Re-entering the Featured tab is an explicit refresh. Keep the source
    /// and category, but discard the previous page so the user sees a fresh
    /// recommendation request instead of the cached first page.
    func refreshCurrent() {
        requestGeneration += 1
        loadTask?.cancel()
        isLoading = false
        officialPlaylists = []
        playlists = []
        tracks = []
        toplists = []
        page = 1
        hasMore = true
        errorMessage = nil
        loadTask = Task { await loadMore() }
    }

    /// Set by `refresh()`: the request of that generation replaces the shown content when it arrives (the page is
    /// not emptied first, so there is no flash and an empty/failed answer leaves what the user is looking at).
    private var replaceGeneration: Int?

    /// Pull-to-refresh and the error screen's retry: reload the current platform and category.
    func refresh() async {
        requestGeneration += 1
        loadTask?.cancel()
        isLoading = false
        page = 1
        hasMore = true
        errorMessage = nil
        replaceGeneration = requestGeneration
        // The request runs in its own task. SwiftUI cancels the task that drives `.refreshable` whenever the page
        // content changes, and a cancelled request surfaced as "已取消" / "加载失败".
        let work = Task { [weak self] in
            guard let self else { return }
            await self.loadMore()
        }
        loadTask = work
        // The pull gesture only holds the page pulled down while this function runs: give it a moment of feedback
        // and let it spring back; the new content swaps in by itself when the request finishes.
        for _ in 0..<7 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if !isLoading { break }
        }
    }

    func loadMore() async {
        guard !isLoading, hasMore else { return }
        let generation = requestGeneration
        isLoading = true
        defer {
            if generation == requestGeneration { isLoading = false }
        }

        do {
            var result: [LXPlaylistSummary]
            if selectedCategory == "推荐" && page == 1 {
                // A request that comes back empty right after a platform switch is usually a transient miss:
                // try again a couple of times before showing an error.
                // A pull-to-refresh asks for variety: another batch of songs instead of the same top 30 again.
                let variety = replaceGeneration == generation
                var content = await LXCatalogService.recommendedContent(platform: platform, limit: 30, variety: variety)
                var attempt = 0
                while content.playlists.isEmpty, content.tracks.isEmpty, attempt < 2 {
                    attempt += 1
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    guard generation == requestGeneration else { return }
                    content = await LXCatalogService.recommendedContent(platform: platform, limit: 30, variety: variety)
                }
                guard generation == requestGeneration else { return }
                var newPlaylists = content.playlists
                var newTracks = content.tracks
                // 汽水没有歌单广场：场景歌曲缺失时直接用官方歌曲流兜底，避免推荐页缺一段。
                if platform == .sd, newTracks.isEmpty {
                    newTracks = (try? await QishuiCatalogService.feed(limit: 30)) ?? []
                }
                if platform == .wy {
                    if newPlaylists.isEmpty {
                        let personalized = (try? await NeteaseAPI.personalizedPlaylists(limit: 30)) ?? []
                        newPlaylists = personalized.map {
                            LXPlaylistSummary(id: String($0.id), name: $0.name, coverURL: $0.coverURL,
                                              playCount: $0.playCount, trackCount: $0.trackCount,
                                              description: $0.copywriter, author: $0.creator?.nickname, source: .wy)
                        }
                    }
                    // NetEase's official hot chart. On a refresh take a different 30 of its top 100.
                    var liveTracks = (try? await NeteaseAPI.hotSongs(limit: variety ? 100 : 30))?
                        .map { $0.normalizedForLXPlayback() } ?? []
                    if variety { liveTracks = Array(liveTracks.shuffled().prefix(30)) }
                    if !liveTracks.isEmpty { newTracks = liveTracks }
                    // Every await above can outlive this request: a stale answer must never overwrite a newer one.
                    guard generation == requestGeneration else { return }
                }
                // Only now is anything shown, once, so there is no flash of one list replaced by another.
                let emptyAnswer = newPlaylists.isEmpty && newTracks.isEmpty
                DiagnosticLogStore.shared.append(
                    level: .info, category: "发现页",
                    message: "\(platform.displayName) 推荐\(variety ? "（刷新，换一批）" : "")：歌单 \(newPlaylists.count)、歌曲 \(newTracks.count)",
                    detail: "前几首：" + newTracks.prefix(4).map(\.name).joined(separator: "、"))
                if !(replaceGeneration == generation && emptyAnswer) {
                    officialPlaylists = newPlaylists
                    tracks = newTracks
                }
                // The recommendation shelf owns these cards; keeping them out
                // of the grid avoids rendering the same playlists twice.
                result = []
            } else if platform == .sd {
                // Qishui's playable category surface is song search. Its
                // playlist search may be unavailable for the same keyword;
                // never make that secondary request gate the whole category.
                result = []
            } else if (selectedCategory == "最热" || selectedCategory == "最新") && platform != .wy {
                result = try await LXCatalogService.sortedSonglists(platform: platform,
                                                                     category: selectedCategory,
                                                                     page: page, limit: 30)
            } else {
                let keyword: String
                switch selectedCategory {
                case "最热": keyword = "热门"
                case "最新": keyword = "最新"
                default: keyword = selectedCategory
                }
                result = try await LXCatalogService.searchSonglists(keyword, platform: platform,
                                                                     page: page, limit: 30)
            }

            // Qishui's playlist index is much thinner than its song search.
            // For genre chips, show the matching songs directly instead of a
            // single synthetic search-result card or an empty error page.
            if platform == .sd, selectedCategory != "推荐", page == 1, tracks.isEmpty {
                let keyword = selectedCategory == "最热" ? "热门"
                    : selectedCategory == "最新" ? "最新" : selectedCategory
                let categoryTracks = (try? await QishuiCatalogService.search(keyword, limit: 30)) ?? []
                guard generation == requestGeneration else { return }
                if !categoryTracks.isEmpty {
                    tracks = categoryTracks
                    if result.count == 1, result.first?.id.hasPrefix("search:") == true {
                        result = []
                    }
                }
            }

            guard generation == requestGeneration else { return }
            if replaceGeneration == generation {
                playlists = []
                replaceGeneration = nil
            }
            var seen = Set(playlists.map { "\($0.source.rawValue)|\($0.id)" })
            playlists += result.filter { seen.insert("\($0.source.rawValue)|\($0.id)").inserted }
            page += 1
            hasMore = selectedCategory != "推荐" && result.count >= 30 && page <= 6
            errorMessage = officialPlaylists.isEmpty && playlists.isEmpty && tracks.isEmpty
                ? (platform == .sd && selectedCategory != "推荐"
                   ? "当前分类暂时没有歌曲，请切换分类或稍后重试"
                   : "当前平台暂时没有歌单，请切换平台或稍后重试")
                : nil
        } catch {
            guard generation == requestGeneration else { return }
            // A cancelled request is not a failure the user can act on: no error screen for it.
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            errorMessage = officialPlaylists.isEmpty && playlists.isEmpty && tracks.isEmpty
                ? error.localizedDescription
                : nil
            hasMore = false
        }
    }
}

extension Notification.Name {
    /// 底部搜索小球 → 唤起精选页顶栏的搜索条。
    static let exploreFocusSearch = Notification.Name("echo.exploreFocusSearch")
}

struct ExploreView: View {
    @StateObject private var model = ExploreViewModel.shared
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var bottomCollapse = BottomBarCollapseStore.shared
    @State private var playlistQuery = ""
    @State private var songResults: [Track] = []
    @State private var searchHistory = ExploreSearchHistory.load()
    @State private var songSearchTask: Task<Void, Never>?
    /// 底栏收起后，搜索小球打开的就是这套精选搜索，不再依赖被挡住的顶栏搜索条。
    @State private var ballSearchPresented = false
    @FocusState private var searchFocused: Bool
    @FocusState private var ballSearchFocused: Bool
    @State private var hotKeywords: [String] = []
    @State private var hotKeywordsLoading = false
    @State private var hotKeywordsLoaded = false
    @State private var hotKeywordsUnavailable = false
    @State private var hotKeywordsTask: Task<Void, Never>?
    @State private var searchError: String?
    @State private var remotePlaylists: [LXPlaylistSummary] = []
    @State private var searchedQuery = ""
    @State private var searchedPlatform: LXCatalogPlatform?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
#if !os(iOS)
                platformPicker
#endif
                categoryChips

                if playlistQueryTrimmed.isEmpty, searchFocused {
                    exploreSearchLanding(compact: true, focused: $searchFocused)
                } else if playlistQueryTrimmed.isEmpty {
                if model.isLoading && model.officialPlaylists.isEmpty && model.playlists.isEmpty && model.tracks.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else if let errorMessage = model.errorMessage,
                          model.officialPlaylists.isEmpty && model.playlists.isEmpty && model.tracks.isEmpty {
                    ErrorStateView(message: errorMessage) {
                        Task { await model.refresh() }
                    }
                    .frame(minHeight: 300)
                } else {
                    if model.platform == .sd || !filteredOfficial.isEmpty || !model.tracks.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                    if model.platform == .sd, model.selectedCategory == "推荐" {
                        // 场景电台只属于推荐首页，分类结果不混入无关内容。
                        QishuiSceneRadio(title: "汽水场景")
                    } else if !filteredOfficial.isEmpty {
                        Shelf(title: "官方推荐歌单", rowHeight: 208) {
                            ForEach(filteredOfficial.prefix(12)) { playlist in
                                NavigationLink(value: Destination.lxPlaylist(source: playlist.source, id: playlist.id)) {
                                    CoverCardBody(
                                        coverURL: playlist.coverURL?.resizedImageURL(384),
                                        title: playlist.name,
                                        subtitle: playlist.author ?? "",
                                        playCount: playlist.playCount
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if !model.tracks.isEmpty {
                        HStack(alignment: .center, spacing: 10) {
                            Text(model.platform == .sd
                                 ? (model.selectedCategory == "推荐" ? "汽水推荐歌曲" : "\(model.selectedCategory)歌曲")
                                 : "\(model.platform.displayName) 热门歌曲")
                                .font(.title2.weight(.semibold))
                            Spacer(minLength: 0)
                            #if os(iOS)
                            TrackBatchDownloadButton(tracks: model.tracks)
                            #endif
                        }
                        .padding(.horizontal, Theme.Layout.contentInset)
                        .padding(.top, 20)
                        TrackListView(tracks: model.tracks, showsSummary: false, showsBatchDownload: false)
                            .padding(.horizontal, Theme.Layout.contentInset - 10)
                    }

                    // 推荐页的补充栏目只属于推荐；分类页直接显示分类歌曲。
                    if model.platform == .sd, model.selectedCategory == "推荐" {
                        QishuiDiscoverySection(keyword: "华语", title: "华语精选")
                        QishuiDiscoverySection(keyword: "新歌", title: "新歌速递")
                    }
                        }
                    }

                    CardGrid {
                        ForEach(Array(filteredPlaylists.enumerated()), id: \.element.id) { index, playlist in
                            NavigationLink(value: Destination.lxPlaylist(source: playlist.source, id: playlist.id)) {
                                CoverCardBody(
                                    coverURL: playlist.coverURL?.resizedImageURL(384),
                                    title: playlist.name,
                                    subtitle: playlist.author ?? "",
                                    playCount: playlist.playCount
                                )
                            }
                            .buttonStyle(.plain)
                            .staggeredAppearance(index: index % 10, id: "explore-\(playlist.source.rawValue)-\(playlist.id)")
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)

                    if model.isLoading {
                        HStack {
                            Spacer()
                            ProgressView().controlSize(.small)
                            Spacer()
                        }
                        .padding(.vertical, 20)
                    } else if model.hasMore {
                        Color.clear
                            .frame(height: 1)
                            .onAppear { Task { await model.loadMore() } }
                    }
                }
                } else {
                    exploreSearchResults
                }

                PlayerClearanceSpacer()
            }
            .modifier(BeansScrollCollapseTracker())
        }
        .coordinateSpace(name: BeansScrollCollapse.coordinateSpace)
        .modifier(BeansScrollCollapseScrollModifier())
        .modifier(ExploreKeyboardDismissModifier(onDrag: dismissSearchKeyboard))
        .onReceive(NotificationCenter.default.publisher(for: .exploreFocusSearch)) { _ in
            // 精选页下滑后点搜索小球：打开和顶栏共用查询/结果的独立全屏搜索。
            searchFocused = false
            ballSearchPresented = true
        }
        .fullScreenCover(isPresented: $ballSearchPresented, onDismiss: {
            ballSearchFocused = false
            resignKeyboard()
        }) {
            exploreBallSearch
        }
        .refreshable { await model.refresh() }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
#if os(iOS)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Section("切换平台") {
                        ForEach(LXCatalogPlatform.catalogueCases.filter { $0 != .aggregate }) { platform in
                            Button {
                                settings.homeRecommendationMode = platform == .wy ? .netease : .lx
                                settings.homeRecommendationPlatform = platform
                            } label: {
                                HStack(spacing: 8) {
                                    PlatformGlyph(platform: platform, contentMode: .fill)
                                        .frame(width: 28, height: 28)
                                        .clipShape(Circle())
                                    Text(platform.displayName)
                                    if barPlatform == platform {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                        if settings.bilibiliMode != .disabled {
                            Button {
                                UserDefaults.standard.set(true, forKey: "moumusic.home.bilibiliActive")
                            } label: {
                                HStack(spacing: 8) {
                                    BrandIconView(name: "BrandBilibili", contentMode: .fill)
                                        .frame(width: 28, height: 28)
                                        .clipShape(Circle())
                                    Text("哔哩哔哩")
                                }
                            }
                        }
                    }
                } label: {
                    HomePlatformBadge(platform: barPlatform)
                }
                .accessibilityLabel("切换平台")
            }
            .echoCircleItem()
            ToolbarItem(placement: .principal) {
                exploreSearchBar
            }
            .echoCircleItem()
            ToolbarItem(placement: .topBarTrailing) {
                EchoAvatarButton()
            }
            .echoCircleItem()
        }
#endif
        .task(id: "\(settings.homeRecommendationMode.rawValue)-\(settings.homeRecommendationPlatform.rawValue)") {
            model.followHome(platform: settings.homeRecommendationPlatform,
                             mode: settings.homeRecommendationMode.rawValue)
            await model.loadMore()
        }
        .onAppear {
            guard model.officialPlaylists.isEmpty, model.playlists.isEmpty, model.tracks.isEmpty else { return }
            model.refreshCurrent()
        }
        .onDisappear {
            searchFocused = false
        }
        .onChange(of: playlistQuery) { _ in scheduleSongSearch() }
        .onChange(of: model.platform) { _ in scheduleSongSearch() }
    }

    /// 独立搜索页与顶栏共用 `playlistQuery`、歌曲结果和同一个延迟搜索任务。
    private var exploreBallSearch: some View {
        NavigationStack {
            ZStack {
                stableSearchBackground.ignoresSafeArea()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if playlistQueryTrimmed.isEmpty {
                            exploreSearchLanding(compact: false, focused: $ballSearchFocused)
                        } else {
                            exploreSearchResults
                        }
                        PlayerClearanceSpacer()
                    }
                    .padding(.top, 8)
                }
                .modifier(ExploreKeyboardDismissModifier(onDrag: dismissSearchKeyboard))
            }
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { closeBallSearch() }
                        .font(.system(size: 15, weight: .medium))
                }
                ToolbarItem(placement: .principal) {
                    exploreSearchField(interactive: true, showsClear: true, focused: $ballSearchFocused)
                        .frame(minWidth: 210, maxWidth: 360)
                }
            }
            .appDestinations()
            .background(FullScreenPopGestureInstaller())
        }
        .onAppear {
            // 打开搜索不自动弹键盘，用户点搜索框才聚焦。
            loadHotKeywordsIfNeeded()
        }
        .onDisappear {
            ballSearchFocused = false
            resignKeyboard()
        }
    }

    private var exploreSearchBar: some View {
        exploreSearchField(interactive: !bottomCollapse.isCollapsed, showsClear: true, focused: $searchFocused)
            .frame(minWidth: 210)
    }

    private func exploreSearchField(interactive: Bool, showsClear: Bool, focused: FocusState<Bool>.Binding) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
            TextField("搜索歌曲、歌单", text: $playlistQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .submitLabel(.search)
                .focused(focused)
                .onSubmit { rememberSearch() }
            if showsClear, !playlistQuery.isEmpty {
                Button {
                    playlistQuery = ""
                    songResults = []
                    remotePlaylists = []
                    searchError = nil
                    focused.wrappedValue = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .frame(maxWidth: .infinity)
        // 只用一层固定自适应底色：材质层会随键盘/滚动背景重新采样，
        // 表现为输入框和键盘明暗来回跳变。
        .background(searchFieldBackgroundColor, in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 0.8) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("搜索歌曲和歌单")
        .opacity(interactive ? 1 : 0)
        .allowsHitTesting(interactive)
    }

    private var stableSearchBackground: Color {
#if os(iOS)
        Color(uiColor: .systemBackground)
#else
        Color(nsColor: .windowBackgroundColor)
#endif
    }

    private var searchFieldBackgroundColor: Color {
#if os(iOS)
        Color(uiColor: .secondarySystemBackground).opacity(0.72)
#else
        Color(nsColor: .controlBackgroundColor).opacity(0.72)
#endif
    }

    private var barPlatform: LXCatalogPlatform {
        settings.homeRecommendationMode == .netease ? .wy : settings.homeRecommendationPlatform
    }

    private var playlistQueryTrimmed: String {
        playlistQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredOfficial: [LXPlaylistSummary] {
        model.officialPlaylists.filter { matchesPlaylist($0) }
    }

    private var filteredPlaylists: [LXPlaylistSummary] {
        model.playlists.filter { matchesPlaylist($0) }
    }

    private func matchesPlaylist(_ playlist: LXPlaylistSummary) -> Bool {
        guard !playlistQueryTrimmed.isEmpty else { return true }
        return playlist.name.localizedCaseInsensitiveContains(playlistQueryTrimmed)
            || (playlist.author?.localizedCaseInsensitiveContains(playlistQueryTrimmed) ?? false)
    }

    @ViewBuilder
    private func exploreSearchLanding(compact: Bool, focused: FocusState<Bool>.Binding) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            if !searchHistory.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("搜索历史", systemImage: "clock.arrow.circlepath")
                            .font(.headline)
                        Spacer()
                        Button("清空") {
                            searchHistory = ExploreSearchHistory.clear()
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    }
                    if compact {
                        searchHistoryRow(focused: focused)
                    } else {
                        ExploreChipFlow(items: searchHistory) { item in
                            HStack(spacing: 5) {
                                Button {
                                    applySearchKeyword(item, focused: focused)
                                } label: {
                                    Text(item)
                                        .lineLimit(1)
                                }
                                .buttonStyle(.plain)
                                Button {
                                    deleteSearchHistory(item)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption2.weight(.bold))
                                        .frame(width: 22, height: 22)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("删除 \(item)")
                            }
                            .font(.system(size: 13, weight: .medium))
                            .padding(.leading, 12)
                            .padding(.trailing, 6)
                            .frame(minHeight: 36)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                    }
                }
            }

            if !compact {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("分类快捷入口", systemImage: "square.grid.2x2")
                            .font(.headline)
                        Spacer()
                        HStack(spacing: 5) {
                            PlatformGlyph(platform: model.platform, contentMode: .fill)
                                .frame(width: 18, height: 18)
                                .clipShape(Circle())
                            Text(model.platform.displayName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    ExploreChipFlow(items: Array(ExploreViewModel.categories.prefix(8))) { category in
                        Button {
                            selectSearchCategory(category)
                        } label: {
                            Text(category)
                                .font(.system(size: 13, weight: .medium))
                                .padding(.horizontal, 13)
                                .frame(minHeight: 36)
                                .background(model.selectedCategory == category
                                            ? Theme.accent.opacity(0.16)
                                            : Color.primary.opacity(0.06), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("热门搜索", systemImage: "flame.fill")
                        .font(.headline)
                    Spacer()
                    if hotKeywordsLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("网易云热搜")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if !hotKeywords.isEmpty {
                    ExploreChipFlow(items: Array(hotKeywords.prefix(12))) { keyword in
                        Button {
                            applySearchKeyword(keyword, focused: focused)
                        } label: {
                            Text(keyword)
                                .font(.system(size: 13, weight: .medium))
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 36)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                } else if hotKeywordsUnavailable, !model.officialPlaylists.isEmpty {
                    Text("热搜暂不可用，试试官方推荐歌单")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    ExploreChipFlow(items: Array(model.officialPlaylists.prefix(6).map(\.name))) { keyword in
                        Button {
                            applySearchKeyword(keyword, focused: focused)
                        } label: {
                            Text(keyword)
                                .font(.system(size: 13, weight: .medium))
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 36)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                } else if !hotKeywordsLoading {
                    Text("暂时没有获取到热搜词")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.vertical, compact ? 2 : 6)
        .onAppear(perform: loadHotKeywordsIfNeeded)
    }

    private var exploreSearchResults: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 8) {
                Text("搜索结果")
                    .font(.title2.weight(.semibold))
                Text(searchedQuery.isEmpty ? playlistQueryTrimmed : searchedQuery)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(model.platform.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, Theme.Layout.contentInset)

            if songSearchTask != nil && songResults.isEmpty && displayedSearchPlaylists.isEmpty {
                searchLoadingState("正在搜索歌曲和歌单…")
            } else if let searchError, songResults.isEmpty && displayedSearchPlaylists.isEmpty {
                ErrorStateView(message: searchError) { scheduleSongSearch(force: true) }
                    .frame(minHeight: 240)
            } else if songResults.isEmpty && displayedSearchPlaylists.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 34))
                        .foregroundStyle(.tertiary)
                    Text("没有匹配的歌曲或歌单")
                        .font(.headline)
                    Text("换个关键词，或切换平台后再试")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 220)
                .padding(.horizontal, Theme.Layout.contentInset)
            }

            if songSearchTask == nil && songResults.isEmpty && !displayedSearchPlaylists.isEmpty {
                Text("没有找到相关歌曲")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Layout.contentInset)
            }

            if !songResults.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 10) {
                        Text("歌曲")
                            .font(.headline)
                        Text("\(songResults.count) 首")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        #if os(iOS)
                        TrackBatchDownloadButton(tracks: songResults)
                        #endif
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    TrackListView(tracks: songResults, showsSummary: false, showsBatchDownload: false)
                        .padding(.horizontal, Theme.Layout.contentInset - 10)
                }
            }

            if songSearchTask != nil && (!songResults.isEmpty || !displayedSearchPlaylists.isEmpty) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在更新搜索结果…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }

            if !displayedSearchPlaylists.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Text("歌单")
                            .font(.headline)
                        Text("\(displayedSearchPlaylists.count) 个")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)

                    CardGrid {
                        ForEach(displayedSearchPlaylists) { playlist in
                            NavigationLink(value: Destination.lxPlaylist(source: playlist.source, id: playlist.id)) {
                                CoverCardBody(
                                    coverURL: playlist.coverURL?.resizedImageURL(384),
                                    title: playlist.name,
                                    subtitle: playlist.author ?? "",
                                    playCount: playlist.playCount
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
            } else if songSearchTask == nil && !searchedQuery.isEmpty {
                HStack(spacing: 7) {
                    Image(systemName: "music.note.list")
                    Text("没有找到相关歌单")
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
    }

    private var displayedSearchPlaylists: [LXPlaylistSummary] {
        var seen = Set<String>()
        let local = (filteredOfficial + filteredPlaylists).filter {
            seen.insert("\($0.source.rawValue)|\($0.id)").inserted
        }
        return local + remotePlaylists.filter {
            seen.insert("\($0.source.rawValue)|\($0.id)").inserted
        }
    }

    private func searchLoadingState(_ text: String) -> some View {
        VStack(spacing: 14) {
            ProgressView()
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 200)
    }

    private func searchHistoryRow(focused: FocusState<Bool>.Binding) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(searchHistory, id: \.self) { item in
                    Button {
                        applySearchKeyword(item, focused: focused)
                    } label: {
                        Text(item)
                            .font(.system(size: 13, weight: .medium))
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 32)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func applySearchKeyword(_ keyword: String, focused: FocusState<Bool>.Binding) {
        let value = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        focused.wrappedValue = false
        playlistQuery = value
        rememberSearch()
        scheduleSongSearch(force: true)
    }

    private func deleteSearchHistory(_ item: String) {
        searchHistory = ExploreSearchHistory.remove(item)
    }

    private func selectSearchCategory(_ category: String) {
        closeBallSearch()
        playlistQuery = ""
        searchFocused = false
        model.select(category)
    }

    private func closeBallSearch() {
        ballSearchFocused = false
        searchFocused = false
        resignKeyboard()
        ballSearchPresented = false
    }

    private func dismissSearchKeyboard() {
        guard searchFocused || ballSearchFocused else { return }
        searchFocused = false
        ballSearchFocused = false
        resignKeyboard()
    }

    private func resignKeyboard() {
#if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                        to: nil, from: nil, for: nil)
#elseif os(macOS)
        NSApp.keyWindow?.makeFirstResponder(nil)
#endif
    }

    private func rememberSearch() {
        let query = playlistQueryTrimmed
        guard !query.isEmpty else { return }
        searchHistory = ExploreSearchHistory.remember(query)
    }

    private func scheduleSongSearch(force: Bool = false) {
        songSearchTask?.cancel()
        let query = playlistQueryTrimmed
        let platform = model.platform
        guard !query.isEmpty else {
            songResults = []
            remotePlaylists = []
            searchedQuery = ""
            searchedPlatform = nil
            searchError = nil
            songSearchTask = nil
            return
        }
        if !force, searchedQuery == query, searchedPlatform == platform,
           !songResults.isEmpty || !remotePlaylists.isEmpty {
            return
        }
        searchedQuery = query
        searchedPlatform = platform
        searchError = nil
        songResults = []
        remotePlaylists = []
        songSearchTask = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            async let songs = LXCatalogService.search(query, platform: platform, page: 1, limit: 20)
            async let playlists = LXCatalogService.searchSonglists(query, platform: platform, page: 1, limit: 30)
            let trackResult = try? await songs
            let playlistResult = try? await playlists
            guard !Task.isCancelled, playlistQueryTrimmed == query, model.platform == platform else { return }
            songResults = trackResult ?? []
            remotePlaylists = playlistResult ?? []
            if trackResult == nil && playlistResult == nil {
                searchError = "搜索请求失败，请检查网络后重试"
            }
            songSearchTask = nil
            if !(trackResult ?? []).isEmpty || !(playlistResult ?? []).isEmpty {
                rememberSearch()
            }
        }
    }

    private func loadHotKeywordsIfNeeded() {
        guard !hotKeywordsLoaded, !hotKeywordsLoading else { return }
        hotKeywordsLoading = true
        hotKeywordsTask = Task {
            let words = (try? await LXCatalogService.hotKeywords(platform: .wy)) ?? []
            guard !Task.isCancelled else { return }
            var seen = Set<String>()
            hotKeywords = words
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && seen.insert($0.localizedLowercase).inserted }
                .prefix(12)
                .map { $0 }
            hotKeywordsLoaded = true
            hotKeywordsUnavailable = hotKeywords.isEmpty
            hotKeywordsLoading = false
            hotKeywordsTask = nil
        }
    }

    private var platformPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("发现平台")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(LXCatalogPlatform.catalogueCases.filter { $0 != .aggregate }) { platform in
                        Button { model.selectPlatform(platform) } label: {
                            Text(platform.displayName)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(model.platform == platform ? .white : .primary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(model.platform == platform ? Theme.accent : Color.secondary.opacity(0.12))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .frame(minHeight: 44)
                    }
#if os(iOS)
                    // Bilibili sits in the same chip row instead of floating at the far right.
                    if settings.bilibiliMode != .disabled {
                        Button {
                            UserDefaults.standard.set(true, forKey: "moumusic.home.bilibiliActive")
                        } label: {
                            HStack(spacing: 5) {
                                BrandIconView(name: "BrandBilibili", contentMode: .fill)
                                    .frame(width: 16, height: 16)
                                    .clipShape(Circle())
                                Text("哔哩哔哩")
                            }
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color.secondary.opacity(0.12))
                            .clipShape(Capsule())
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

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Spacer().frame(width: Theme.Layout.contentInset - 8)
                ForEach(ExploreViewModel.categories, id: \.self) { category in
                    Button { model.select(category) } label: {
                        Text(category)
                    }
                    .buttonStyle(.chip(isSelected: model.selectedCategory == category))
                }
                Spacer().frame(width: Theme.Layout.contentInset - 8)
            }
            .padding(.vertical, 2)
        }
    }
}

private struct ExploreKeyboardDismissModifier: ViewModifier {
    let onDrag: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
#if os(iOS)
        if #available(iOS 16.0, *) {
            // 交互式收起会让键盘跟着手指重绘，和底栏/安全区动画叠加时
            // 键盘明暗会闪变；直接收起一次即可，避免双重动画竞争。
            content.scrollDismissesKeyboard(.immediately)
        } else {
            content.simultaneousGesture(keyboardDragGesture)
        }
#else
        content.simultaneousGesture(keyboardDragGesture)
#endif
    }

    private var keyboardDragGesture: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .local)
            .onChanged { _ in onDrag() }
    }
}

enum ExploreSearchHistory {
    private static let key = "echo.explore.searchHistory"

    static func load() -> [String] {
        UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    static func remember(_ query: String) -> [String] {
        var items = load().filter { $0.caseInsensitiveCompare(query) != .orderedSame }
        items.insert(query, at: 0)
        items = Array(items.prefix(8))
        UserDefaults.standard.set(items, forKey: key)
        return items
    }

    static func remove(_ query: String) -> [String] {
        let items = load().filter { $0 != query }
        UserDefaults.standard.set(items, forKey: key)
        return items
    }

    static func clear() -> [String] {
        UserDefaults.standard.removeObject(forKey: key)
        return []
    }
}

/// iOS 15-compatible wrapping chips using a self-sizing adaptive grid.
private struct ExploreChipFlow<Item: Hashable, Content: View>: View {
    let items: [Item]
    @ViewBuilder let content: (Item) -> Content

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 8, alignment: .leading)],
                  alignment: .leading, spacing: 10) {
            ForEach(items, id: \.self) { item in
                content(item)
            }
        }
    }
}

// MARK: - NetEase ranking page kept for the account/sidebar entry point.

/// 排行榜列表：分「官方榜 / 全球榜」两区，区头带数量，
/// 网格卡片 = 方封面 + 榜名 + 更新频率，保留前三名预览。
/// ToplistItem 没有分类字段，官方榜按网易云官方榜单 id/榜名白名单划分。
struct ToplistGrid: View {
    let toplists: [ToplistItem]

    private static let officialIDs: Set<Int> = [19723756, 3779629, 2884035, 3778678]
    private static let officialNameKeywords = ["飙升榜", "新歌榜", "原创榜", "热歌榜"]

    private var official: [ToplistItem] {
        toplists.filter { item in
            Self.officialIDs.contains(item.id)
                || Self.officialNameKeywords.contains { item.name.contains($0) }
        }
    }

    private var global: [ToplistItem] {
        let officialIDs = Set(official.map(\.id))
        return toplists.filter { !officialIDs.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            if !official.isEmpty {
                section(title: "官方榜", items: official)
            }
            if !global.isEmpty {
                section(title: "全球榜", items: global)
            }
        }
    }

    private func section(title: String, items: [ToplistItem]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.system(size: 20, weight: .bold))
                Text("\(items.count)")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                Spacer()
            }

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 160, maximum: 220), spacing: 16)],
                alignment: .leading, spacing: 20
            ) {
                ForEach(items) { toplist in
                    ToplistCard(toplist: toplist)
                }
            }
        }
    }
}

private struct ToplistCard: View {
    let toplist: ToplistItem

    var body: some View {
        NavigationLink(value: Destination.toplist(toplist.id)) {
            VStack(alignment: .leading, spacing: 8) {
                GeometryReader { geometry in
                    CachedAsyncImage(url: toplist.coverImgUrl?.resizedImageURL(384))
                        .frame(width: geometry.size.width, height: geometry.size.width)
                        .clipped()
                }
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8)
                )

                Text(toplist.name)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let frequency = toplist.updateFrequency, !frequency.isEmpty {
                    Text(frequency)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if !toplist.tracks.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(toplist.tracks.prefix(3).enumerated()), id: \.offset) { i, preview in
                            Text("\(i + 1). \(preview.first) - \(preview.second)")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct ToplistsView: View {
    @State private var toplists: [ToplistItem] = []

    var body: some View {
        ScrollView {
            Color.clear.frame(height: 0).bottomDockScrollProbe()
            VStack(spacing: 0) {
                ToplistGrid(toplists: toplists)
                    .padding(Theme.Layout.contentInset)
                PlayerClearanceSpacer()
            }
        }
        .navigationTitle("排行榜")
        .task {
            if toplists.isEmpty {
                toplists = (try? await NeteaseAPI.toplists()) ?? []
            }
        }
    }
}
