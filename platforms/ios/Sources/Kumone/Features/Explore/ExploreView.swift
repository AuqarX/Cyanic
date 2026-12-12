import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 发现页（照 MeloX「发现」的形态重写）：顶部横滑分类
/// （推荐歌单 / 排行榜 / 精品歌单 / 全部 / 各曲风），下面
/// 是精选横滑大卡，再下面是同分类的歌单网格。网易云分类
/// 与 MeloX `playlists(category:limit:)` 一致：推荐走
/// personalized、排行榜走 toplist、精品走 highquality/list、
/// 其余走 playlist/list 的 cat 分类；其他平台走 Echo 现有
/// 接口层（各平台推荐、官方榜、歌单搜索）；汽水没有歌单
/// 广场，曲风分类直接出歌曲列表。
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

    /// MeloX ExploreView 的 LoadingPhase：空状态只在 `.loaded`
    /// 且结果确为空时出现，失败只在重试耗尽后以 `.failed` 出现，
    /// 加载中绝不闪「暂无歌单」或失败文案。
    enum Phase: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    @Published var platform: LXCatalogPlatform = .kw
    @Published var category = "推荐歌单"
    @Published var items: [Item] = []
    /// 汽水曲风分类的歌曲结果（没有歌单广场时出歌曲）。
    @Published var tracks: [Track] = []
    @Published var phase: Phase = .loading

    private var cache: [String: [Item]] = [:]
    private var trackCache: [String: [Track]] = [:]
    private var loadTask: Task<Void, Never>?
    private var requestGeneration = 0
    /// 正在执行的 load 的 generation：.task 与 loadTask 两条入口
    /// 同代只放行一个，避免先完成者清掉加载态、后完成者覆盖，
    /// 造成「失败→成功」的闪烁。
    private var inFlightGeneration: Int?
    /// 当前展示内容对应的 cacheKey（MeloX 的 loadedCategory）。
    private var loadedKey: String?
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
        // 同步进入加载态（MeloX selectCategory 的做法）：先置
        // isLoading=false 再等 Task 置 true 会闪一帧「暂无歌单」。
        if let cached = cache[cacheKey(category)] {
            items = cached
            tracks = trackCache[cacheKey(category)] ?? []
            loadedKey = cacheKey(category)
            phase = .loaded
            return
        }
        items = []
        tracks = []
        loadedKey = nil
        phase = .loading
        loadTask = Task { await load(category: category) }
    }

    func select(_ newCategory: String) {
        guard newCategory != category else { return }
        category = newCategory
        requestGeneration += 1
        loadTask?.cancel()
        if let cached = cache[cacheKey(newCategory)] {
            items = cached
            tracks = trackCache[cacheKey(newCategory)] ?? []
            loadedKey = cacheKey(newCategory)
            phase = .loaded
            return
        }
        items = []
        tracks = []
        loadedKey = nil
        phase = .loading
        loadTask = Task { await load(category: newCategory) }
    }

    func refresh() async {
        cache[cacheKey(category)] = nil
        trackCache[cacheKey(category)] = nil
        requestGeneration += 1
        loadTask?.cancel()
        phase = .loading
        await load(category: category, force: true)
    }

    /// 失败页的重试：真正重发请求（绕过缓存与已加载短路）。
    func retry() {
        requestGeneration += 1
        loadTask?.cancel()
        phase = .loading
        loadTask = Task { await load(category: category, force: true) }
    }

    func load(category requested: String, force: Bool = false) async {
        let key = cacheKey(requested)
        if !force {
            // 已在展示这一分类的结果时直接返回（MeloX 的
            // loadedCategory 短路），避免 .task 重入重复请求。
            if loadedKey == key, phase != .loading { return }
            if let cached = cache[key] {
                items = cached
                tracks = trackCache[key] ?? []
                loadedKey = key
                phase = .loaded
                return
            }
        }
        let generation = requestGeneration
        guard inFlightGeneration != generation else { return }
        inFlightGeneration = generation
        defer {
            if inFlightGeneration == generation { inFlightGeneration = nil }
        }
        phase = .loading

        // 服务端间歇回空包有两种形态：零字节空体（传输层抛
        // emptyResponse，eapi 无重试）与 code=200 但列表为空。
        // 两者都在这里统一重试，重试耗尽才落到空/失败状态。
        var lastError: Error?
        for attempt in 0..<3 {
            if attempt > 0 {
                do {
                    try await Task.sleep(nanoseconds: 600_000_000 * UInt64(attempt))
                } catch {
                    return
                }
                guard generation == requestGeneration, category == requested else { return }
            }
            do {
                let result = try await fetch(category: requested)
                guard generation == requestGeneration, category == requested else { return }
                if result.items.isEmpty, result.tracks.isEmpty, attempt < 2 {
                    continue
                }
                // 空结果不进缓存：偶发空包不该在切回来时继续
                // 冒充「暂无歌单」，下次进入会重新请求。
                if !result.items.isEmpty || !result.tracks.isEmpty {
                    cache[key] = result.items
                    trackCache[key] = result.tracks
                }
                items = result.items
                tracks = result.tracks
                loadedKey = key
                phase = .loaded
                return
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
                guard generation == requestGeneration, category == requested else { return }
                lastError = error
            }
        }

        guard generation == requestGeneration, category == requested else { return }
        // 已有内容时刷新失败不打断展示（与 MeloX 一致：phase
        // 虽失败但列表非空仍显示列表）；无内容才显示失败+重试。
        phase = items.isEmpty && tracks.isEmpty
            ? .failed(Self.failureMessage(for: lastError))
            : .loaded
    }

    /// 失败文案带服务端 code/message，不再只报笼统描述。
    private static func failureMessage(for error: Error?) -> String {
        guard let error else { return "加载失败，请稍后重试" }
        if let apiError = error as? NeteaseAPIError {
            switch apiError {
            case .business(let code, let message):
                if let message, !message.isEmpty {
                    return "加载失败（\(code)）：\(message)"
                }
                return "加载失败（接口错误 \(code)）"
            case .http(let status):
                return "加载失败（网络错误 \(status)）"
            case .needLogin:
                return "需要登录后查看"
            case .emptyResponse(let status):
                return "加载失败（服务器返回空数据 \(status)），请重试"
            case .decoding:
                return "加载失败（数据解析失败），请重试"
            }
        }
        if let urlError = error as? URLError {
            return "加载失败（\(urlError.code.rawValue)）：\(urlError.localizedDescription)"
        }
        return "加载失败：\(error.localizedDescription)"
    }

    private func fetch(category: String) async throws -> (items: [Item], tracks: [Track]) {
        if platform == .wy {
            return try await fetchNetease(category: category)
        }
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

    /// 网易云分类与 MeloX `playlists(category:limit:)` 逐项一致
    /// （Explore 固定 limit 50）：推荐走 personalized、排行榜走
    /// toplist、精品走 highquality/list、其余（含「全部」）走
    /// playlist/list 的 cat + order=hot。错误直接上抛，不再用
    /// try? 吞成空数组冒充「没有内容」。
    private func fetchNetease(category: String) async throws -> (items: [Item], tracks: [Track]) {
        switch category {
        case "推荐歌单":
            let playlists = try await NeteaseAPI.personalizedPlaylists(limit: 50)
            return (playlists.map { Item.playlist(Self.summary(from: $0)) }, [])
        case "排行榜":
            let toplists = try await NeteaseAPI.toplists()
            return (toplists.map(Item.toplist), [])
        case "精品歌单":
            let response = try await NeteaseAPI.highQualityPlaylists(
                category: "全部", limit: 50, before: 0)
            return (response.playlists.map { Item.playlist(Self.summary(from: $0)) }, [])
        default:
            let response = try await NeteaseAPI.topPlaylists(
                category: category, order: "hot", limit: 50, offset: 0)
            return (response.playlists.map { Item.playlist(Self.summary(from: $0)) }, [])
        }
    }

    private static func summary(from playlist: PlaylistSummary) -> LXPlaylistSummary {
        LXPlaylistSummary(id: String(playlist.id), name: playlist.name, coverURL: playlist.coverURL,
                          playCount: playlist.playCount, trackCount: playlist.trackCount,
                          description: playlist.copywriter, author: playlist.creator?.nickname,
                          source: .wy)
    }

    private func fetchRecommended() async throws -> (items: [Item], tracks: [Track]) {
        // 空结果的重试统一在 load() 里做，这里只取一次。
        let content = await LXCatalogService.recommendedContent(platform: platform, limit: 30, variety: false)
        if content.playlists.isEmpty, platform == .sd {
            let feed = (try? await QishuiCatalogService.feed(limit: 30)) ?? []
            return ([], feed.isEmpty ? content.tracks : feed)
        }
        return (content.playlists.map(Item.playlist), [])
    }

    private func fetchToplists() async throws -> (items: [Item], tracks: [Track]) {
        let charts = await LXCatalogService.officialToplists(platform: platform)
        return (charts.map(Item.playlist), [])
    }

    private func fetchFeatured() async throws -> (items: [Item], tracks: [Track]) {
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

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    categoryChips
                    categoryContent(width: geo.size.width)
                    PlayerClearanceSpacer()
                }
                .padding(.horizontal, horizontalPadding(width: geo.size.width))
                .padding(.bottom, 28)
                .modifier(BeansScrollCollapseTracker())
            }
            .coordinateSpace(name: BeansScrollCollapse.coordinateSpace)
            .modifier(BeansScrollCollapseScrollModifier())
        }
        .refreshable { await model.refresh() }
        // 系统原生大标题：顶部左上大字，滚动折叠成导航栏里
        // 居中的小标题（灵动岛下方那一行），滚回顶部恢复。
        .navigationTitle("发现")
        .navigationBarTitleDisplayMode(.large)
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
            switch model.phase {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 320)
            case .failed(let message):
                ErrorStateView(message: message) {
                    model.retry()
                }
                .frame(minHeight: 320)
            case .loaded:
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

            if model.phase == .loading {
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
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if toplists.isEmpty {
                toplists = (try? await NeteaseAPI.toplists()) ?? []
            }
        }
    }
}
