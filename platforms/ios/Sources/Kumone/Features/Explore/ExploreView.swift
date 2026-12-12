import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 发现页（照 MeloX「发现」的形态重写）：顶部横滑分类
/// （推荐歌单 / 排行榜 / 精品歌单 / 全部 / 各曲风），下面
/// 是精选横滑大卡，再下面是同分类的歌单网格。数据走 Echo
/// 现有接口层：推荐歌单走各平台推荐、排行榜走官方榜、
/// 精品歌单网易走每日推荐资源、曲风走歌单搜索；汽水没有
/// 歌单广场，曲风分类直接出歌曲列表。
@MainActor
final class DiscoverViewModel: ObservableObject {
    static let shared = DiscoverViewModel()

    static let categories = [
        "推荐歌单", "排行榜", "精品歌单", "全部", "华语", "欧美", "流行",
        "摇滚", "民谣", "电子", "轻音乐", "影视原声", "ACG",
    ]

    enum Item: Identifiable {
        case playlist(LXPlaylistSummary)
        case toplist(ToplistItem)

        var id: String {
            switch self {
            case .playlist(let playlist): "playlist-\(playlist.source.rawValue)-\(playlist.id)"
            case .toplist(let toplist): "toplist-\(toplist.id)"
            }
        }

        var name: String {
            switch self {
            case .playlist(let playlist): playlist.name
            case .toplist(let toplist): toplist.name
            }
        }

        var coverURL: URL? {
            switch self {
            case .playlist(let playlist): playlist.coverURL?.resizedImageURL(512)
            case .toplist(let toplist): toplist.coverImgUrl?.resizedImageURL(512)
            }
        }

        var subtitle: String {
            switch self {
            case .playlist(let playlist): playlist.author ?? ""
            case .toplist(let toplist): toplist.updateFrequency ?? ""
            }
        }

        var playCount: Int {
            switch self {
            case .playlist(let playlist): playlist.playCount
            case .toplist: 0
            }
        }

        var destination: Destination {
            switch self {
            case .playlist(let playlist):
                .lxPlaylist(source: playlist.source, id: playlist.id)
            case .toplist(let toplist):
                .toplist(toplist.id)
            }
        }
    }

    @Published var platform: LXCatalogPlatform = .kw
    @Published var category = "推荐歌单"
    @Published var items: [Item] = []
    /// 汽水曲风分类的歌曲结果（没有歌单广场时出歌曲）。
    @Published var tracks: [Track] = []
    @Published var isLoading = false
    @Published var errorMessage: String?

    private var cache: [String: [Item]] = [:]
    private var trackCache: [String: [Track]] = [:]
    private var loadTask: Task<Void, Never>?
    private var requestGeneration = 0
    private var lastHomeKey: String?

    private func cacheKey(_ category: String) -> String {
        "\(platform.rawValue)|\(category)"
    }

    /// 发现页跟随首页选的平台（与原精选页一致）：首页平台
    /// 变了才同步，不在每次出现时冲掉本页选的分类。
    func followHome(platform: LXCatalogPlatform, mode: String) {
        let key = "\(mode)-\(platform.rawValue)"
        guard key != lastHomeKey else { return }
        lastHomeKey = key
        guard platform != self.platform else { return }
        self.platform = platform
        requestGeneration += 1
        loadTask?.cancel()
        isLoading = false
        items = []
        tracks = []
        errorMessage = nil
        loadTask = Task { await load(category: category) }
    }

    func select(_ newCategory: String) {
        guard newCategory != category else { return }
        category = newCategory
        requestGeneration += 1
        loadTask?.cancel()
        isLoading = false
        errorMessage = nil
        if let cached = cache[cacheKey(newCategory)] {
            items = cached
            tracks = trackCache[cacheKey(newCategory)] ?? []
            return
        }
        items = []
        tracks = []
        loadTask = Task { await load(category: newCategory) }
    }

    func refresh() async {
        cache[cacheKey(category)] = nil
        trackCache[cacheKey(category)] = nil
        requestGeneration += 1
        loadTask?.cancel()
        isLoading = false
        errorMessage = nil
        await load(category: category, force: true)
    }

    func load(category requested: String, force: Bool = false) async {
        let key = cacheKey(requested)
        if !force, let cached = cache[key] {
            items = cached
            tracks = trackCache[key] ?? []
            return
        }
        let generation = requestGeneration
        isLoading = true
        defer {
            if generation == requestGeneration { isLoading = false }
        }

        do {
            let result = try await fetch(category: requested)
            guard generation == requestGeneration, category == requested else { return }
            cache[key] = result.items
            trackCache[key] = result.tracks
            items = result.items
            tracks = result.tracks
            errorMessage = result.items.isEmpty && result.tracks.isEmpty
                ? "当前分类暂时没有内容，请切换分类或稍后重试"
                : nil
        } catch {
            guard generation == requestGeneration, category == requested else { return }
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            errorMessage = items.isEmpty && tracks.isEmpty ? error.localizedDescription : nil
        }
    }

    private func fetch(category: String) async throws -> (items: [Item], tracks: [Track]) {
        switch category {
        case "推荐歌单":
            return try await fetchRecommended()
        case "排行榜":
            return try await fetchToplists()
        case "精品歌单":
            return try await fetchFeatured()
        case "全部":
            return try await fetchGenre(keyword: "热门")
        default:
            return try await fetchGenre(keyword: category)
        }
    }

    private func fetchRecommended() async throws -> (items: [Item], tracks: [Track]) {
        var content = await LXCatalogService.recommendedContent(platform: platform, limit: 30, variety: false)
        var attempt = 0
        while content.playlists.isEmpty, content.tracks.isEmpty, attempt < 2 {
            attempt += 1
            try? await Task.sleep(nanoseconds: 600_000_000)
            content = await LXCatalogService.recommendedContent(platform: platform, limit: 30, variety: false)
        }
        var playlists = content.playlists
        if platform == .wy, playlists.isEmpty {
            let personalized = (try? await NeteaseAPI.personalizedPlaylists(limit: 30)) ?? []
            playlists = personalized.map {
                LXPlaylistSummary(id: String($0.id), name: $0.name, coverURL: $0.coverURL,
                                  playCount: $0.playCount, trackCount: $0.trackCount,
                                  description: $0.copywriter, author: $0.creator?.nickname, source: .wy)
            }
        }
        if playlists.isEmpty, platform == .sd {
            let feed = (try? await QishuiCatalogService.feed(limit: 30)) ?? []
            return ([], feed.isEmpty ? content.tracks : feed)
        }
        return (playlists.map(Item.playlist), [])
    }

    private func fetchToplists() async throws -> (items: [Item], tracks: [Track]) {
        if platform == .wy {
            let toplists = (try? await NeteaseAPI.toplists()) ?? []
            if !toplists.isEmpty { return (toplists.map(Item.toplist), []) }
        }
        let charts = await LXCatalogService.officialToplists(platform: platform)
        return (charts.map(Item.playlist), [])
    }

    private func fetchFeatured() async throws -> (items: [Item], tracks: [Track]) {
        if platform == .wy {
            let resources = (try? await NeteaseAPI.recommendResource()) ?? []
            if !resources.isEmpty {
                return (resources.map {
                    Item.playlist(LXPlaylistSummary(
                        id: String($0.id), name: $0.name, coverURL: $0.coverURL,
                        playCount: $0.playCount, trackCount: $0.trackCount,
                        description: $0.copywriter, author: $0.creator?.nickname, source: .wy))
                }, [])
            }
            return try await fetchRecommended()
        }
        if platform == .sd {
            return try await fetchGenre(keyword: "精品")
        }
        let sorted = try await LXCatalogService.sortedSonglists(
            platform: platform, category: "最热", page: 1, limit: 30)
        return (sorted.map(Item.playlist), [])
    }

    private func fetchGenre(keyword: String) async throws -> (items: [Item], tracks: [Track]) {
        if platform == .sd {
            let songs = (try? await QishuiCatalogService.search(keyword, limit: 30)) ?? []
            return ([], songs)
        }
        var merged: [LXPlaylistSummary] = []
        var seen = Set<String>()
        for page in 1...2 {
            let batch = try await LXCatalogService.searchSonglists(
                keyword, platform: platform, page: page, limit: 30)
            for playlist in batch where seen.insert("\(playlist.source.rawValue)|\(playlist.id)").inserted {
                merged.append(playlist)
            }
            if batch.count < 30 { break }
        }
        return (merged.map(Item.playlist), [])
    }
}

struct DiscoverView: View {
    @StateObject private var model = DiscoverViewModel.shared
    @EnvironmentObject private var settings: SettingsManager
    /// 大标题折叠的滚动 offset（0 = 顶部），只驱动标题与顶栏
    /// 毛玻璃，底栏收缩仍走 BottomBarCollapseStore。
    @State private var titleCollapseOffset: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    // 平台切换按钮下方的大标题，规格与推荐页一致；
                    // 负底距抵掉一部分分区间距，标题不飘。
                    EchoLargeTitleHeader(title: "发现", offset: titleCollapseOffset)
                        .padding(.bottom, -10)
                    categoryChips
                    categoryContent(width: geo.size.width)
                    PlayerClearanceSpacer()
                }
                .padding(.horizontal, horizontalPadding(width: geo.size.width))
                .padding(.bottom, 28)
                .modifier(BeansScrollCollapseTracker())
                .echoTitleCollapseContent(offset: $titleCollapseOffset)
            }
            .coordinateSpace(name: BeansScrollCollapse.coordinateSpace)
            .modifier(BeansScrollCollapseScrollModifier())
            .echoTitleCollapseScroll(offset: $titleCollapseOffset)
            .echoTitleCollapseBar(title: "发现", offset: titleCollapseOffset)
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
            // 居中小标题改由 echoTitleCollapseBar 随滚动淡入，
            // 顶部时只显示内容区的大标题。
            ToolbarItem(placement: .topBarTrailing) {
                EchoAvatarButton()
            }
            .echoCircleItem()
        }
#endif
        .task(id: "\(settings.homeRecommendationMode.rawValue)-\(settings.homeRecommendationPlatform.rawValue)") {
            model.followHome(platform: settings.homeRecommendationPlatform,
                             mode: settings.homeRecommendationMode.rawValue)
            await model.load(category: model.category)
        }
    }

    private var barPlatform: LXCatalogPlatform {
        settings.homeRecommendationMode == .netease ? .wy : settings.homeRecommendationPlatform
    }

    // MARK: - 分类条

    private var categoryChips: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(DiscoverViewModel.categories, id: \.self) { category in
                        let selected = category == model.category
                        Button {
                            Haptics.tap()
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
                                model.select(category)
                            }
                        } label: {
                            Text(category)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(selected ? Color.white : Color.primary.opacity(0.8))
                                .padding(.horizontal, 14)
                                .frame(height: 34)
                                .background(
                                    selected ? Theme.accent : Color.secondary.opacity(0.12),
                                    in: Capsule()
                                )
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .id(category)
                        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : [.isButton])
                    }
                }
                .padding(.vertical, 2)
            }
            .onChange(of: model.category) { category in
                withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) {
                    proxy.scrollTo(category, anchor: .center)
                }
            }
        }
    }

    // MARK: - 内容

    @ViewBuilder
    private func categoryContent(width: CGFloat) -> some View {
        if model.items.isEmpty && model.tracks.isEmpty {
            if model.isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 320)
            } else if let errorMessage = model.errorMessage {
                ErrorStateView(message: errorMessage) {
                    Task { await model.refresh() }
                }
                .frame(minHeight: 320)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 34))
                        .foregroundStyle(.secondary)
                    Text("暂无歌单")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 320)
            }
        } else if !model.tracks.isEmpty {
            // 汽水曲风：没有歌单广场，直接出歌曲列表。
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline) {
                    Text(collectionTitle)
                        .font(.title2.bold())
                    Spacer()
                    Text("\(model.tracks.count) 首")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                TrackListView(tracks: model.tracks, showsSummary: false, showsBatchDownload: false)
            }
        } else {
            featuredShelf(width: width)

            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline) {
                    Text(collectionTitle)
                        .font(.title2.bold())
                    Spacer()
                    Text("\(model.items.count) 个歌单")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                CardGrid {
                    ForEach(Array(model.items.dropFirst(featuredCount(width: width)))) { item in
                        NavigationLink(value: item.destination) {
                            CoverCardBody(
                                coverURL: item.coverURL,
                                title: item.name,
                                subtitle: item.subtitle,
                                playCount: item.playCount
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if model.isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
        }
    }

    // MARK: - 精选大卡（MeloX featured shelf）

    private func usesPortraitCards(width: CGFloat) -> Bool {
        width >= 600
    }

    private func horizontalPadding(width: CGFloat) -> CGFloat {
        usesPortraitCards(width: width) ? 24 : 16
    }

    private func featuredCount(width: CGFloat) -> Int {
        guard usesPortraitCards(width: width) else { return 1 }
        return max(4, visibleCardCount(width: width))
    }

    private func visibleCardCount(width: CGFloat) -> Int {
        let contentWidth = max(width - horizontalPadding(width: width) * 2, 1)
        let maxCardWidth = min(280, 360 * 0.75)
        return max(Int(((contentWidth + 20) / (maxCardWidth + 20)).rounded(.up)), 1)
    }

    private func featuredCardSize(width: CGFloat) -> CGSize {
        let contentWidth = max(width - horizontalPadding(width: width) * 2, 1)
        guard usesPortraitCards(width: width) else {
            return CGSize(width: contentWidth, height: contentWidth / 1.55)
        }
        let count = visibleCardCount(width: width)
        let fitted = (contentWidth - 20 * CGFloat(count - 1)) / CGFloat(count)
        let cardWidth = max(min(fitted, 270), 1)
        return CGSize(width: cardWidth, height: cardWidth / 0.75)
    }

    private var featuredBadge: String {
        switch model.category {
        case "推荐歌单": "今日推荐"
        case "排行榜": "热门榜单"
        case "精品歌单": "编辑精选"
        default: model.category
        }
    }

    private var collectionTitle: String {
        switch model.category {
        case "推荐歌单": "更多推荐"
        case "排行榜": "全部榜单"
        case "精品歌单": "更多精品"
        case "全部": "热门歌单"
        default: "「\(model.category)」歌单"
        }
    }

    @ViewBuilder
    private func featuredShelf(width: CGFloat) -> some View {
        let size = featuredCardSize(width: width)
        VStack(alignment: .leading, spacing: 14) {
            if usesPortraitCards(width: width) {
                Text(model.category == "推荐歌单" ? "精选推荐" : featuredBadge)
                    .font(.title2.weight(.bold))
            }
            if #available(iOS 17.0, macOS 14.0, *) {
                ScrollView(.horizontal, showsIndicators: false) {
                    featuredRow(width: width, size: size)
                        .scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    featuredRow(width: width, size: size)
                }
            }
        }
    }

    private func featuredRow(width: CGFloat, size: CGSize) -> some View {
        LazyHStack(alignment: .top, spacing: usesPortraitCards(width: width) ? 20 : 16) {
            ForEach(Array(model.items.prefix(featuredCount(width: width)))) { item in
                NavigationLink(value: item.destination) {
                    featuredCard(item, size: size)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func featuredCard(_ item: DiscoverViewModel.Item, size: CGSize) -> some View {
        ZStack(alignment: .bottomLeading) {
            CachedAsyncImage(url: item.coverURL)
                .frame(width: size.width, height: size.height)
                .clipped()

            LinearGradient(
                colors: [.clear, .black.opacity(0.62)],
                startPoint: .center, endPoint: .bottom
            )

            VStack(alignment: .leading, spacing: 6) {
                Text(featuredBadge)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(.white.opacity(0.22), in: Capsule())

                Text(item.name)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)

            if item.playCount > 0 {
                PlayCountBadge(count: item.playCount)
                    .padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
    }
}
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
