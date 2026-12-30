import SwiftUI
import Observation

@MainActor
@Observable
final class LXPlaylistDetailViewModel {
    private(set) var detail: LXPlaylistDetail?
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    /// 网易云路线曲目补齐状态（build131）：LX 歌单
    /// 接口只回首屏曲目，补齐完成前页内搜索的空
    /// 结果只呈现加载态；补齐失败给重试。QQ 路线
    /// 接口一次回全量 songlist，无补齐阶段
    /// （didFinishTrackCompletion 恒真）。
    private(set) var isCompletingTracks = false
    private(set) var didFinishTrackCompletion = false
    private(set) var trackCompletionFailed = false

    /// Monotonic load generation: a superseded load must never
    /// publish over a newer one (re-entry, manual refresh, account
    /// switch while a fetch is in flight).
    @ObservationIgnored private var loadGeneration = 0

    /// Stale-while-revalidate with an account-scoped cache.
    func load(source: LXCatalogPlatform, playlistID: String,
              account: String, force: Bool = false) async {
        loadGeneration &+= 1
        let generation = loadGeneration
        didFinishTrackCompletion = source != .wy
        trackCompletionFailed = false
        isCompletingTracks = false
        let started = Date()
        let cache = LXPlaylistDetailCache.shared
        if !force, let cached = cache.cached(source: source, id: playlistID, account: account) {
            detail = cached.detail
            errorMessage = nil
            PlaylistLoadTiming.log(
                category: "歌单详情", message: "\(source.displayName)歌单缓存命中",
                detail: "歌单：\(playlistID) · 歌曲：\(cached.detail.tracks.count) · 缓存耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms · \(cache.isFresh(cached) ? "新鲜，跳过网络" : "已过期，后台刷新")")
            if cache.isFresh(cached) {
                // 新鲜缓存也可能存的是补齐前的首屏
                // 曲目（旧缓存）：后台跑一轮补齐核对，
                // 已全量时一次详情请求即确认收尾。
                Task {
                    await completeWyTracks(generation: generation, source: source,
                                           playlistID: playlistID, account: account)
                }
                return
            }
        }

        isLoading = detail == nil
        errorMessage = nil
        defer {
            if generation == loadGeneration { isLoading = false }
        }
        do {
            let networkStarted = Date()
            let loaded = try await LXCatalogService.playlistDetail(source: source, id: playlistID)
            guard generation == loadGeneration, !Task.isCancelled else { return }
            detail = loaded
            cache.save(loaded, account: account)
            await completeWyTracks(generation: generation, source: source,
                                   playlistID: playlistID, account: account)
            PlaylistLoadTiming.log(
                category: "歌单详情", message: "\(source.displayName)歌单加载完成",
                detail: "歌单：\(playlistID) · 歌曲：\(loaded.tracks.count) · 网络耗时：\(PlaylistLoadTiming.milliseconds(since: networkStarted))ms · 总耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms")
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            // Keep a stale but valid detail page usable if the provider has a
            // temporary outage or changes its response envelope.
            if detail == nil {
                errorMessage = error.localizedDescription
            } else {
                // 缓存兜底呈现时仍跑一轮补齐核对
                // （build131）：补齐失败会置失败标志
                // 给搜索空态重试入口，不无限转圈。
                Task {
                    await completeWyTracks(generation: generation, source: source,
                                           playlistID: playlistID, account: account)
                }
                PlaylistLoadTiming.warn(
                    category: "歌单详情", message: "\(source.displayName)歌单后台刷新失败，保留缓存",
                    detail: "歌单：\(playlistID) · \(error.localizedDescription)")
            }
        }
    }

    /// 页内搜索补齐保障（build131）：搜索展开时
    /// 网易云路线曲目未补齐/补齐失败则再跑一轮。
    func ensureCompleteForSearch(source: LXCatalogPlatform,
                                 playlistID: String, account: String) {
        guard source == .wy, !isCompletingTracks,
              !didFinishTrackCompletion || trackCompletionFailed else { return }
        let generation = loadGeneration
        Task {
            await completeWyTracks(generation: generation, source: source,
                                   playlistID: playlistID, account: account)
        }
    }

    /// 网易云路线曲目补齐（build131）：LX 歌单接口
    /// 只回首屏曲目，按官方 trackIds 以 songDetails
    /// 分片补齐缺失曲目并按官方顺序重排，逐片
    /// 发布；与网易云原生歌单页同一补齐口径，
    /// 只用现有接口、不动接口层。补齐完成回写
    /// 缓存，后续打开即全量。
    private func completeWyTracks(generation: Int, source: LXCatalogPlatform,
                                  playlistID: String, account: String) async {
        // 代次入口校验（复核 P1-2）：旧代次的后台
        // 补齐 Task 在刷新 bump 代次后启动时直接
        // 退出，不置 isCompletingTracks 挡住新代次。
        guard generation == loadGeneration else { return }
        guard source == .wy, let numericID = Int(playlistID),
              let current = detail, !isCompletingTracks else {
            if generation == loadGeneration,
               source != .wy || Int(playlistID) == nil {
                didFinishTrackCompletion = true
            }
            return
        }
        isCompletingTracks = true
        trackCompletionFailed = false
        defer {
            if generation == loadGeneration { isCompletingTracks = false }
        }
        let response: PlaylistDetailResponse
        do {
            // 阶段4 插件单路：经 LX 入口取插件歌单详情
            // （回送 trackIds 供补齐对齐）。
            response = try await LXCatalogService.playlistDetail(playlistID: numericID)
        } catch {
            guard generation == loadGeneration else { return }
            trackCompletionFailed = true
            return
        }
        guard generation == loadGeneration, !Task.isCancelled else { return }
        let order = response.playlist.trackIds
        var loadedOccurrences: [Int: Int] = [:]
        for track in current.tracks { loadedOccurrences[track.id, default: 0] += 1 }
        var missing: [Int] = []
        for ref in order {
            if let count = loadedOccurrences[ref.id], count > 0 {
                loadedOccurrences[ref.id] = count - 1
            } else {
                missing.append(ref.id)
            }
        }
        guard !missing.isEmpty else {
            didFinishTrackCompletion = true
            return
        }
        let chunks = stride(from: 0, to: missing.count, by: 100)
            .map { Array(missing.dropFirst($0).prefix(100)) }
        let baseTracks = current.tracks
        var fetched: [Track] = []
        var anyChunkFailed = false
        _ = await PlaylistLoadConcurrency.mapProgressive(
            chunks, maxConcurrent: 4
        ) { chunk in
            await Self.fetchWyChunk(chunk)
        } onResult: { [weak self] _, chunkSongs in
            guard let self, generation == self.loadGeneration,
                  let latest = self.detail else { return }
            // nil=接口抛错（失败）；空数组=成功但
            // 该分片 id 全部不可解析（不算失败，
            // 复核 P2-2）。
            guard let chunkSongs else {
                anyChunkFailed = true
                return
            }
            fetched += chunkSongs
            let merged = Self.orderedWyTracks(base: baseTracks + fetched, order: order)
            self.detail = LXPlaylistDetail(
                id: latest.id, name: latest.name, coverURL: latest.coverURL,
                description: latest.description, author: latest.author,
                playCount: latest.playCount, tracks: merged, source: latest.source)
        }
        guard generation == loadGeneration, !Task.isCancelled else { return }
        if anyChunkFailed {
            trackCompletionFailed = true
        } else {
            didFinishTrackCompletion = true
            if let latest = detail {
                LXPlaylistDetailCache.shared.save(latest, account: account)
            }
        }
    }

    /// 分片拉取：抛错回 nil（失败），成功回曲目
    /// （可为空数组，分片 id 全部不可解析时）。
    private static func fetchWyChunk(_ chunk: [Int]) async -> [Track]? {
        guard let response = try? await LXCatalogService.songDetailsResponse(ids: chunk) else {
            return nil
        }
        return response.songs.map { $0.withSource("wy") }
    }

    /// 按官方 trackIds 顺序重排（同 id 多次出现
    /// 按出现次序逐个消费，与网易云原生歌单页
    /// orderedTracks 同口径）。
    private static func orderedWyTracks(base: [Track], order: [TrackIDRef]) -> [Track] {
        var pool: [Int: [Track]] = [:]
        for track in base { pool[track.id, default: []].append(track) }
        return order.compactMap { ref in
            guard var bucket = pool[ref.id], !bucket.isEmpty else { return nil }
            let track = bucket.removeFirst()
            pool[ref.id] = bucket
            return track
        }
    }

}

/// Detail page for an LX catalogue songlist. It never converts the ID to a
/// NetEase integer; the source and source-owned ID stay attached all the way
/// to the tracks and their User API resolver.
/// UI 与网易歌单页同一套 MeloX 式布局，数据不足处降级不造假。
struct LXPlaylistDetailView: View {
    let source: LXCatalogPlatform
    let playlistID: String

    @State private var model = LXPlaylistDetailViewModel()
    @State private var favorites = FavoritesStore.shared
    private var player: PlayerService { PlayerService.shared }
    @Environment(QQMusicSessionStore.self) private var qqMusic
    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""
    @State private var searchExpanded = false
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    /// 本页歌单是否为当前账号的官方「我喜欢」歌单
    /// （resolveLikedPlaylist 按平台账号歌单 id 核对）。
    @State private var isLikedPlaylist = false
    /// 官方收藏状态回读结果；nil 表示尚未确定（未登录/无官方接口/读取失败）。
    @State private var officialCollected: Bool?
    /// 本页歌单是否为当前账号自建（官方收藏对自建歌单无意义，走本地）。
    @State private var isOwnPlaylist = false
    @State private var collectBusy = false

    /// Cache scope for this page: platform + signed-in account, so
    /// an account switch never paints the previous account's detail.
    private var accountFingerprint: String {
        switch source {
        case .tx: return PlaylistAccountFingerprint.cookie(platform: .tx, cookie: qqMusic.cookie)
        case .wy: return PlaylistAccountFingerprint.netease(uid: AccountStore.shared.profile?.userId)
        case .qs: return "qs:\(OfficialCollectionsService.isLoggedIn(.qs))"
        case .kg, .kw, .aggregate: return "\(source.rawValue):anon"
        }
    }

    /// 榜单/场景/搜索合成页不是可官方收藏的歌单。
    private var isCollectablePlaylist: Bool {
        !playlistID.hasPrefix("top:") && !playlistID.hasPrefix("feed:")
            && !playlistID.hasPrefix("search:")
    }

    private var usesOfficialCollect: Bool {
        OfficialCollectionsService.hasOfficialAccount(source)
            && OfficialCollectionsService.isLoggedIn(source)
            && isCollectablePlaylist && !isOwnPlaylist && !isLikedPlaylist
    }
    #if os(iOS)
    @State private var showBatchDownload = false
    #endif

    private var filteredTracks: [Track] {
        let query = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty, let detail = model.detail else { return model.detail?.tracks ?? [] }
        return detail.tracks.filter {
            $0.name.lowercased().contains(query)
                || $0.artistNames.lowercased().contains(query)
                || $0.album.name.lowercased().contains(query)
        }
    }

    private var isFavorite: Bool {
        OfficialCollectionsService.entityDisplayCollected(
            kind: .playlist, platform: source, providerID: playlistID,
            officialState: officialCollected)
    }

    /// 喜欢歌单的沉浸封面：第一首歌曲封面（与列表同源，
    /// 首曲变化后背景随之更新）。
    private var likedCoverURL: URL? {
        model.detail?.tracks.first?.album.picUrl?.resizedImageURL(1024)
    }

    /// 喜欢歌单无封面回退红心渐变（深底）时前景恒为白色，
    /// 不等融合背景的取色回报。
    private var effectiveIsLight: Bool {
        isLikedPlaylist && likedCoverURL == nil ? false : immersiveIsLight
    }

    @ViewBuilder
    private var pageBackground: some View {
        if isLikedPlaylist {
            LikedPlaylistBackground(coverURL: likedCoverURL, isLight: $immersiveIsLight)
        } else {
            ArtistFusedBackground(imageURL: model.detail?.coverURL?.resizedImageURL(512), isLight: $immersiveIsLight)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            // 顶栏分享内容与菜单项在页面层算一次（详情页
            // 滑动治理）：折叠进度逐帧变化时顶栏闭包
            // 不再重建 URL、菜单数组与导出文本。
            let topBarShareContent = OfficialShareLinkBuilder.playlistContent(
                                        platform: source,
                                        id: model.detail?.id ?? "",
                                        title: model.detail?.name ?? source.displayName,
                                        coverURL: model.detail?.coverURL?.resizedImageURL(512),
                                        author: model.detail?.author
                                    )
            let topBarMenuItems = menuItems
            // 内容层尊重安全区：只有背景（ArtistFusedBackground 内部
            // ignoresSafeArea）与滚动区帧（detailFullBleedScroll）
            // 延伸到屏幕边缘，顶栏与内容留在安全区内。
            ZStack(alignment: .top) {
                pageBackground

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.section) {
                        if let detail = model.detail {
                            content(detail, pageWidth: geometry.size.width,
                                    topInset: geometry.safeAreaInsets.top)
                        } else if model.isLoading {
                            DetailLoadingState(text: "正在载入歌单")
                        } else if let errorMessage = model.errorMessage {
                            ErrorStateView(message: errorMessage) {
                                Task {
                await model.load(source: source, playlistID: playlistID, account: accountFingerprint, force: true)
                if model.errorMessage != nil {
                    FeedbackCenter.shared.show("刷新失败，已保留当前内容", kind: .failure)
                } else {
                    FeedbackCenter.shared.show("已刷新", kind: .success)
                }
            }
                            }
                            .frame(minHeight: 520)
                        }
                        PlayerClearanceSpacer()
                    }
                    .frame(width: geometry.size.width)
                    // 补偿滚动区顶部内容 inset，Hero 顶到屏幕最上沿。
                    .padding(.top, -scrollTopInset)
                }
                .detailFullBleedScroll(topInset: $scrollTopInset)
                .detailTopBarCollapseHost(pageWidth: geometry.size.width, safeAreaTop: geometry.safeAreaInsets.top) { progress in

                ArtistTopBar(
                    searchQuery: $filter,
                    searchExpanded: $searchExpanded,
                    pageWidth: geometry.size.width,
                    title: model.detail?.name ?? "",
                    collapseProgress: progress,
                    showsActions: model.detail != nil,
                    shareContent: topBarShareContent,
                    menuItems: topBarMenuItems,
                    onBack: { dismiss() },
                    searchPlaceholder: "在歌单中搜索",
                    searchAccessibilityLabel: "搜索歌单内歌曲",
                    shareAccessibilityLabel: "分享歌单",
                    shareCopiedToast: "歌单信息已复制"
                )
                }
            }
        }
        .environment(\.colorScheme, effectiveIsLight ? .light : .dark)
        .environment(\.detailInk, effectiveIsLight ? .black : .white)
        .publishDetailBackdrop(isLight: effectiveIsLight)
        .detailScrollAuraHost()
        .artistNavigationChromeHidden()
        .onChange(of: searchExpanded) { _, expanded in
            // 搜索展开即保障曲目补齐（build131）。
            if expanded {
                model.ensureCompleteForSearch(
                    source: source, playlistID: playlistID,
                    account: accountFingerprint)
            }
        }
        .task {
            // Detail, liked-playlist resolution and the official
            // collect read-back are independent requests; run them
            // concurrently instead of chaining three round-trips.
            // The collect mirror inside refreshCollectState reads
            // model.detail, so it runs once more after the detail
            // lands (the concurrent pass may have raced ahead of it).
            async let detailLoad: Void = model.load(
                source: source, playlistID: playlistID, account: accountFingerprint)
            async let likedResolve: Void = resolveLikedPlaylist()
            async let collectRead: Void = refreshCollectState()
            _ = await (detailLoad, likedResolve, collectRead)
            await refreshCollectState()
        }
        #if os(iOS)
        .sheet(isPresented: $showBatchDownload) {
            DownloadOptionsSheet(
                tracks: filteredTracks,
                scopeNote: filter.trimmingCharacters(in: .whitespaces).isEmpty
                    ? nil
                    : "已按页内搜索筛选，仅下载当前 \(filteredTracks.count) 首（歌单共 \(model.detail?.tracks.count ?? filteredTracks.count) 首）")
        }
        #endif
    }

    // MARK: - Content

    @ViewBuilder
    private func content(_ detail: LXPlaylistDetail, pageWidth: CGFloat, topInset: CGFloat) -> some View {
        ZStack(alignment: .top) {
            DetailCoverHero(
                coverURL: isLikedPlaylist ? likedCoverURL : detail.coverURL?.resizedImageURL(1024),
                pageWidth: pageWidth,
                title: detail.name,
                creatorName: detail.author,
                metadataLine: metadataLine(detail),
                padDescription: detail.description,
                padActionRow: DetailActionRow(
                    isPlayEnabled: !detail.tracks.isEmpty,
                    isFavorite: isFavorite,
                    favoriteLabel: "收藏歌单",
                    onShuffle: { playAll(detail, shuffled: true) },
                    onPlay: { playAll(detail, shuffled: false) },
                    onToggleFavorite: { toggleFavorite(detail) },
                    padInline: true
                )
            )
            if isLikedPlaylist && likedCoverURL == nil {
                LikedHeartHeroMark(pageWidth: pageWidth)
            }
        }

        if !DetailPadLayout.isRegular(pageWidth: pageWidth) {
            DetailActionRow(
                isPlayEnabled: !detail.tracks.isEmpty,
                isFavorite: isFavorite,
                favoriteLabel: "收藏歌单",
                onShuffle: { playAll(detail, shuffled: true) },
                onPlay: { playAll(detail, shuffled: false) },
                onToggleFavorite: { toggleFavorite(detail) }
            )

            if let description = detail.description, !description.isEmpty {
                DetailExpandableDescription(text: description)
                    .frame(maxWidth: .infinity)
            }
        }

        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            DetailTracksHeader(count: filteredTracks.count)

            if filteredTracks.isEmpty {
                if !filter.trimmingCharacters(in: .whitespaces).isEmpty
                    && model.trackCompletionFailed {
                    // 曲目补齐失败（build131）：不下
                    // 「没有找到」结论，给重试入口。
                    VStack(spacing: Theme.Spacing.lg) {
                        Text("全部歌曲加载失败")
                            .font(AppFont.font(.subheadline))
                            .foregroundStyle(.secondary)
                        Button("重新加载") {
                            model.ensureCompleteForSearch(
                                source: source, playlistID: playlistID,
                                account: accountFingerprint)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, minHeight: 220)
                } else if !filter.trimmingCharacters(in: .whitespaces).isEmpty
                    && (model.isCompletingTracks || !model.didFinishTrackCompletion) {
                    // 曲目补齐未完成（build131）：搜索
                    // 空结果只呈现加载态。
                    VStack(spacing: Theme.Spacing.xl) {
                        ProgressView()
                        Text("正在载入全部歌曲…")
                            .font(AppFont.font(size: 14, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 220)
                } else {
                    EmptyStateView(
                        icon: filter.trimmingCharacters(in: .whitespaces).isEmpty ? "music.note.list" : "magnifyingglass",
                        title: filter.trimmingCharacters(in: .whitespaces).isEmpty ? "歌单暂无歌曲" : "没有找到相关歌曲"
                    )
                    .frame(minHeight: 220)
                }
            } else {
                TrackListView(
                    tracks: filteredTracks,
                    queueTracks: detail.tracks,
                    style: .playlist,
                    // #137 C10：点播上下文对齐网易版
                    // （.playlist 归属），不再落 .recents。
                    context: .lxPlaylist(platform: source, id: playlistID, name: detail.name),
                    showsSummary: false,
                    showsBatchDownload: false,
                    progressiveBatchSize: 80
                )
                .padding(.horizontal, Theme.Spacing.sm)
            }
        }
    }

    private func metadataLine(_ detail: LXPlaylistDetail) -> String {
        let count = detail.trackCount > 0 ? detail.trackCount : detail.tracks.count
        return "\(detail.source.displayName) · \(count) 首"
    }

    // MARK: - … menu

    private var menuItems: [ArtistMenuItem] {
        var items: [ArtistMenuItem] = [
            ArtistMenuItem(id: "playAll", title: "播放全部", systemImage: "play.fill") {
                guard let detail = model.detail, !detail.tracks.isEmpty else {
                    FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
                    return
                }
                playAll(detail, shuffled: false)
            },
            ArtistMenuItem(id: "shuffle", title: "随机播放", systemImage: "shuffle") {
                guard let detail = model.detail, !detail.tracks.isEmpty else {
                    FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
                    return
                }
                playAll(detail, shuffled: true)
            },
            ArtistMenuItem(id: "playNext", title: "下一首播放",
                           systemImage: "text.line.first.and.arrowtriangle.forward") {
                guard let detail = model.detail, !detail.tracks.isEmpty else {
                    FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
                    return
                }
                player.playNext(detail.tracks, source: .none,
                                context: .lxPlaylist(platform: source, id: playlistID, name: detail.name),
                                collectionTitle: detail.name)
            },
            ArtistMenuItem(
                id: "favorite",
                title: isFavorite ? "取消收藏" : "收藏歌单",
                systemImage: isFavorite ? "star.fill" : "star",
                isEnabled: !collectBusy,
                showsDividerBefore: true
            ) {
                if let detail = model.detail { toggleFavorite(detail) }
            }
        ]

        #if os(iOS)
        // #137 C16 同类：过滤生效时明示下载范围。
        items.append(ArtistMenuItem(
            id: "batchDownload",
            title: filter.trimmingCharacters(in: .whitespaces).isEmpty
                ? "批量下载"
                : "批量下载（已筛选 \(filteredTracks.count) 首）",
            systemImage: "arrow.down.circle") {
            if filteredTracks.isEmpty {
                FeedbackCenter.shared.show(String(localized: "暂无可下载歌曲"), kind: .failure)
            } else {
                showBatchDownload = true
            }
        })
        #endif

        items.append(ArtistMenuItem(
            id: "refresh",
            title: "刷新",
            systemImage: "arrow.clockwise",
            showsDividerBefore: true
        ) {
            Task {
                await model.load(source: source, playlistID: playlistID, account: accountFingerprint, force: true)
                if model.errorMessage != nil {
                    FeedbackCenter.shared.show("刷新失败，已保留当前内容", kind: .failure)
                } else {
                    FeedbackCenter.shared.show("已刷新", kind: .success)
                }
            }
        })

        return items
    }

    // MARK: - Actions (unchanged logic)

    private func playAll(_ detail: LXPlaylistDetail, shuffled: Bool) {
        guard !detail.tracks.isEmpty else { return }
        player.play(tracks: detail.tracks,
                    source: .none, startAtIndex: nil,
                    context: .lxPlaylist(platform: source, id: playlistID, name: detail.name),
                    shuffleOrder: shuffled)
    }

    /// 进页回读官方收藏状态（官方为准）并镜像到本地收藏。
    private func refreshCollectState() async {
        guard OfficialCollectionsService.hasOfficialAccount(source),
              OfficialCollectionsService.isLoggedIn(source),
              isCollectablePlaylist else { return }
        if let own = await OfficialCollectionsService.playlistOwnership(
            platform: source, playlistID: playlistID) {
            isOwnPlaylist = own
        }
        guard !isOwnPlaylist, !isLikedPlaylist else { return }
        guard let state = await OfficialCollectionsService.playlistCollectedState(
            platform: source, playlistID: playlistID) else { return }
        officialCollected = state
        if let detail = model.detail {
            OfficialCollectionsService.mirrorPlaylist(
                platform: source, playlistID: detail.id, name: detail.name,
                coverURL: detail.coverURL, collected: state)
        }
    }

    /// 收藏歌单（本地优先）：本地意图立即生效，官方同步
    /// 失败进待同步队列。自建/我喜欢/榜单合成页只做
    /// 本地收藏（官方订阅无意义）。
    private func toggleFavorite(_ detail: LXPlaylistDetail) {
        guard !collectBusy else {
            FeedbackCenter.shared.show(String(localized: "正在更新收藏状态"), kind: .info)
            return
        }
        // 防连点守卫接线（#137 B4）：置忙并在短窗口后
        // 清除，菜单收藏项 isEnabled 已随 collectBusy
        // 禁用，窗口内连点不重复 toggle。
        collectBusy = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            collectBusy = false
        }
        let target = !isFavorite
        officialCollected = target
        if isOwnPlaylist || isLikedPlaylist || !isCollectablePlaylist {
            favorites.setCollected(
                kind: .playlist, source: source.rawValue, providerID: detail.id,
                name: detail.name, coverURL: detail.coverURL,
                subtitle: detail.author, collected: target)
            FeedbackCenter.shared.show(target ? "已收藏歌单" : "已取消收藏", kind: .success)
            return
        }
        OfficialCollectionsService.setEntityCollected(
            kind: .playlist, platform: source, providerID: detail.id,
            name: detail.name, coverURL: detail.coverURL,
            subtitle: detail.author, collected: target)
    }


    /// 核对本页歌单是否为当前账号的官方「我喜欢」歌单：
    /// 拉该平台账号歌单列表，按与 LikedSongsView 相同的
    /// 识别口径找到喜欢歌单，再比对 id——只认账号自己的
    /// 官方喜欢歌单，目录里的公开歌单不会误判。
    /// 无账号喜欢歌单入口的来源不参与判定。
    @MainActor
    private func resolveLikedPlaylist() async {
        #if os(iOS)
        switch source {
        case .tx:
            // 阶段4 插件单路：账号歌单经收藏门面取
            // （与 LikedSongsView 同口径识别喜欢歌单）。
            guard let lists = try? await OfficialCollectionsService.accountPlaylists(platform: .tx) else { return }
            isLikedPlaylist = lists.first(where: { $0.name.contains("我喜欢") })?.id == playlistID
        default:
            break
        }
        #endif
    }
}
