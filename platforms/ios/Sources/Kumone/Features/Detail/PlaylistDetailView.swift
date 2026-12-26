import SwiftUI
import Observation

@MainActor
@Observable
final class PlaylistDetailViewModel {
    @ObservationIgnored let playlistID: Int
    var detail: PlaylistDetail?
    var tracks: [Track] = [] {
        didSet { rebuildSearchIndex() }
    }
    var isLoading = true
    /// 阶段4：网易云插件未启用空态（不读缓存、
    /// 不发请求），与加载失败分开呈现。
    var isPluginUnavailable = false
    var isLoadingMore = false
    /// 剩余曲目补齐是否已跑完一轮（build131）：
    /// 补齐完成前页内搜索的空结果只呈现加载态，
    /// 不呈现「没有找到」；补齐跑完后 tracks 即
    /// 全部可解析曲目，空结果结论才成立。
    private(set) var didFinishRemainingLoad = false
    /// 补齐分片是否失败过（复核 P2-1）：任一分片
    /// 接口失败时补齐不算完成，搜索空态给重试，
    /// 不把失败分片的歌曲误报「没有找到」。
    private(set) var remainingLoadFailed = false
    var errorMessage: String?
    /// 最近一次加载/刷新的失败原因（有缓存兜底时 errorMessage 不置位，
    /// 刷新反馈靠这个判定成败）。
    private(set) var lastLoadError: String?
    var filter = ""

    /// Lowercased (name, artists, album) per track, rebuilt only when the
    /// track list changes. `filteredTracks` is read several times per view
    /// render; lowercasing three fields per track per read made filtering
    /// large playlists hitch. Matching semantics are unchanged.
    @ObservationIgnored private var searchIndex: [(name: String, artists: String, album: String)] = []
    @ObservationIgnored private var cachedFilterQuery: String?
    @ObservationIgnored private var cachedFilteredTracks: [Track] = []

    init(playlistID: Int) {
        self.playlistID = playlistID
    }

    /// 已索引条数与末条 key（build130 增量索引）：
    /// 分片补齐时 tracks 只追加，索引只补新片，
    /// 不再每片全量重建（千首歌单加载期多次 O(n)
    /// lowercased 重建）；前缀对不上（换歌单/刷新
    /// 替换）时才全量重建。
    @ObservationIgnored private var indexedCount = 0
    @ObservationIgnored private var firstIndexedKey: String?
    @ObservationIgnored private var midIndexedKey: String?
    @ObservationIgnored private var lastIndexedKey: String?

    private func rebuildSearchIndex() {
        let canAppend = tracks.count >= indexedCount
            && (indexedCount == 0
                || (tracks.first?.playbackKey == firstIndexedKey
                    && tracks[indexedCount / 2].playbackKey == midIndexedKey
                    && tracks[indexedCount - 1].playbackKey == lastIndexedKey))
        if canAppend {
            if tracks.count > indexedCount {
                searchIndex += tracks[indexedCount...].map {
                    ($0.name.lowercased(), $0.artistNames.lowercased(), $0.album.name.lowercased())
                }
            }
        } else {
            searchIndex = tracks.map {
                ($0.name.lowercased(), $0.artistNames.lowercased(), $0.album.name.lowercased())
            }
        }
        indexedCount = tracks.count
        firstIndexedKey = tracks.first?.playbackKey
        midIndexedKey = tracks.isEmpty ? nil : tracks[tracks.count / 2].playbackKey
        lastIndexedKey = tracks.last?.playbackKey
        cachedFilterQuery = nil
    }

    var filteredTracks: [Track] {
        let query = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return tracks }
        if cachedFilterQuery == query { return cachedFilteredTracks }
        let result = zip(tracks, searchIndex).compactMap { track, index in
            index.name.contains(query) || index.artists.contains(query)
                || index.album.contains(query) ? track : nil
        }
        cachedFilterQuery = query
        cachedFilteredTracks = result
        return result
    }

    /// Monotonic load generation: a superseded load (re-entry, manual
    /// refresh, account switch) must never publish over a newer one.
    @ObservationIgnored private var loadGeneration = 0

    /// Stale-while-revalidate: a cached detail paints instantly, then
    /// the official response replaces it behind the scenes. The cache
    /// is keyed by account uid because subscription state is
    /// account-specific. `force` (manual refresh / error retry)
    /// always hits the network.
    func load(force: Bool = false) async {
        loadGeneration &+= 1
        let generation = loadGeneration
        didFinishRemainingLoad = false
        remainingLoadFailed = false
        let started = Date()
        // 可用性门（阶段4）：无插件不读缓存、
        // 不发请求，落无插件空态；已上屏旧内容
        // 一并清除，不冒充可用。
        guard LXCatalogPlatform.wy.isPluginAvailable else {
            isPluginUnavailable = true
            isLoading = false
            detail = nil
            tracks = []
            errorMessage = nil
            lastLoadError = nil
            return
        }
        isPluginUnavailable = false
        // 缓存键只剩插件形态（阶段4）：指纹由插件
        // 会话派生（profile 为插件资料），阶段3 的
        // "|plugin" 后缀随内置删除一并去掉。
        let account = PlaylistAccountFingerprint.netease(
            uid: AccountStore.shared.profile?.userId)
        let cache = NeteasePlaylistDetailCache.shared

        if !force, let entry = cache.entry(playlistID: playlistID, account: account) {
            detail = entry.detail
            tracks = entry.tracks
            errorMessage = nil
            isLoading = false
            PlaylistLoadTiming.log(
                category: "歌单详情", message: "网易云歌单缓存命中",
                detail: "歌单：\(playlistID) · 歌曲：\(entry.tracks.count) · 缓存耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms · \(cache.isFresh(entry) ? "新鲜，跳过网络" : "已过期，后台刷新")")
            if cache.isFresh(entry) {
                // 缓存条目保存于补齐完成之后，曲目即
                // 全量，搜索空态可直接下结论。
                didFinishRemainingLoad = true
                return
            }
        } else {
            isLoading = tracks.isEmpty
        }
        errorMessage = nil
        lastLoadError = nil
        do {
            let networkStarted = Date()
            let response = try await LXCatalogService.playlistDetail(playlistID: playlistID)
            guard generation == loadGeneration, !Task.isCancelled else { return }
            detail = response.playlist
            tracks = response.playlist.tracks
            isLoading = false
            PlaylistLoadTiming.log(
                category: "歌单详情", message: "网易云歌单首屏就绪",
                detail: "歌单：\(playlistID) · 首屏歌曲：\(tracks.count)/\(response.playlist.trackIds.count) · 网络耗时：\(PlaylistLoadTiming.milliseconds(since: networkStarted))ms · 总耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms")
            await loadRemainingTracks(generation: generation)
            guard generation == loadGeneration, !Task.isCancelled,
                  let detail else { return }
            cache.save(detail: detail, tracks: tracks,
                       account: account)
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            isLoading = false
            // 插件中途停用（阶段4）：落无插件空态，
            // 缓存旧内容不保留冒充可用。
            if let catalogError = error as? LXCatalogError,
               catalogError == .platformUnavailable {
                isPluginUnavailable = true
                detail = nil
                tracks = []
                errorMessage = nil
                lastLoadError = nil
                return
            }
            lastLoadError = error.localizedDescription
            if !tracks.isEmpty {
                // 缓存兜底呈现：缓存曲目保存于补齐
                // 完成之后即全量，搜索空态可下结论
                // （build131，防搜索空态无限转圈）。
                didFinishRemainingLoad = true
            }
            if tracks.isEmpty {
                errorMessage = error.localizedDescription
            } else {
                // A stale-but-valid page stays usable through a
                // transient official outage.
                PlaylistLoadTiming.warn(
                    category: "歌单详情", message: "网易云歌单后台刷新失败，保留缓存",
                    detail: "歌单：\(playlistID) · \(error.localizedDescription)")
            }
        }
    }

    /// 页内搜索补齐保障（build131）：搜索展开时
    /// 若曲目仍未补齐（首轮补齐未跑完或分片失败
    /// 留下缺口），再跑一轮补齐；补齐进行中直接
    /// 返回。分片失败的缺口靠此重试收敛。
    func ensureCompleteForSearch() {
        guard let detail, tracks.count < detail.trackIds.count,
              !isLoadingMore else { return }
        let generation = loadGeneration
        Task { await loadRemainingTracks(generation: generation) }
    }

    private func loadRemainingTracks(generation: Int) async {
        // 单飞守卫（复核 P3-4）：load() 内补齐与
        // 搜索保障补齐同代次不双跑。
        guard !isLoadingMore else { return }
        guard let detail, tracks.count < detail.trackIds.count else {
            if generation == loadGeneration {
                didFinishRemainingLoad = true
                remainingLoadFailed = false
            }
            return
        }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let started = Date()
        // `playlistDetail` already resolves every track it can, so the
        // remaining work is exactly the ids still missing — never assume
        // the loaded tracks are a prefix of `trackIds` (an unresolvable
        // id in the middle would shift a positional slice).
        var loadedOccurrences: [Int: Int] = [:]
        for track in tracks { loadedOccurrences[track.id, default: 0] += 1 }
        var missing: [Int] = []
        for ref in detail.trackIds {
            if let count = loadedOccurrences[ref.id], count > 0 {
                loadedOccurrences[ref.id] = count - 1
            } else {
                missing.append(ref.id)
            }
        }
        guard !missing.isEmpty else {
            if generation == loadGeneration {
                didFinishRemainingLoad = true
                remainingLoadFailed = false
            }
            return
        }
        let chunks = stride(from: 0, to: missing.count, by: 100)
            .map { Array(missing.dropFirst($0).prefix(100)) }
        let baseTracks = tracks
        var fetched: [Track] = []
        var anyChunkFailed = false
        // Chunks fetch bounded-parallel and publish as they land, so
        // a large playlist fills in progressively instead of waiting
        // for the slowest sequential round-trip.
        _ = await PlaylistLoadConcurrency.mapProgressive(
            chunks, maxConcurrent: 4
        ) { chunk in
            await Self.fetchChunk(chunk)
        } onResult: { [weak self] _, chunkResult in
            guard let self, generation == self.loadGeneration else { return }
            if chunkResult.failed { anyChunkFailed = true }
            fetched += chunkResult.songs
            self.tracks = Self.orderedTracks(
                base: baseTracks + fetched, order: detail.trackIds)
        }
        guard generation == loadGeneration, !Task.isCancelled else { return }
        // 任一分片失败则补齐不算完成（复核 P2-1）：
        // 搜索空态走失败重试，不误报「没有找到」。
        remainingLoadFailed = anyChunkFailed
        didFinishRemainingLoad = !anyChunkFailed
        PlaylistLoadTiming.log(
            category: "歌单详情", message: "网易云歌单补齐完成",
            detail: "歌单：\(playlistID) · 分片：\(chunks.count) · 歌曲：\(tracks.count)/\(detail.trackIds.count) · 补齐耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms")
    }

    private struct ChunkResult: Sendable {
        let songs: [Track]
        /// 接口抛错为 true（复核 P2-1）：与「成功但
        /// 分片 id 全部不可解析」的空结果区分。
        let failed: Bool
    }

    private static func fetchChunk(_ chunk: [Int]) async -> ChunkResult {
        guard let response = try? await LXCatalogService.songDetailsResponse(ids: chunk) else {
            return ChunkResult(songs: [], failed: true)
        }
        return ChunkResult(songs: response.songs, failed: false)
    }

    /// Reassembles tracks in official `trackIds` order, honouring
    /// duplicate occurrences of the same id.
    private static func orderedTracks(base: [Track], order: [TrackIDRef]) -> [Track] {
        var pool: [Int: [Track]] = [:]
        for track in base { pool[track.id, default: []].append(track) }
        return order.compactMap { ref in
            guard var bucket = pool[ref.id], !bucket.isEmpty else { return nil }
            let track = bucket.removeFirst()
            pool[ref.id] = bucket
            return track
        }
    }

    func remove(_ track: Track) {
        tracks.removeAll { $0.id == track.id }
    }
}

/// 歌单详情页（MeloX 式）：封面融合背景、居中大封面、玻璃操作行、
/// 无卡片边框的歌曲列表；排行榜入口走全宽方形封面的 Hero 变体。
struct PlaylistDetailView: View {
    let playlistID: Int
    var isLikedList = false
    var isToplist = false

    @State private var model: PlaylistDetailViewModel
    @State private var favorites = FavoritesStore.shared
    private var player: PlayerService { PlayerService.shared }
    @Environment(AccountStore.self) private var account
    @Environment(\.dismiss) private var dismiss
    @State private var isUpdatingSubscription = false
    @State private var searchExpanded = false
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    #if os(iOS)
    @State private var showBatchDownload = false
    #endif

    init(playlistID: Int, isLikedList: Bool = false, isToplist: Bool = false) {
        self.playlistID = playlistID
        self.isLikedList = isLikedList
        self.isToplist = isToplist
        _model = State(initialValue: PlaylistDetailViewModel(playlistID: playlistID))
    }

    private var isOwnPlaylist: Bool {
        // #137 C16：creator 与 profile 任一缺失时
        // 不判自有——旧写法 nil == nil 为真，未登录
        // 打开 creator 缺失的歌单会误给删歌入口。
        guard let creatorID = model.detail?.creator?.userId,
              let profileID = account.profile?.userId else { return false }
        return creatorID == profileID
    }

    /// 创建者行不可点（阶段4社交整删）：社交用户页
    /// 已随 Destination.neteaseUser 删除，创建者行
    /// 只展示名/头像，不再导航。

    /// 官方「我喜欢的音乐」：入口显式标记，或详情 specialType==5
    /// 自识别（我的页分区、账号歌单等入口不带标记，必须靠
    /// specialType 兜底，否则喜欢歌单会按普通歌单渲染）。
    private var isLikedPlaylist: Bool {
        isLikedList || model.detail?.specialType == 5
    }

    /// 喜欢歌单的沉浸封面：第一首歌曲封面（与列表同源，
    /// 首曲变化后背景随之更新）。
    private var likedCoverURL: URL? {
        model.tracks.first?.album.picUrl?.resizedImageURL(1024)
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
            ArtistFusedBackground(imageURL: model.detail?.coverImgUrl?.resizedImageURL(512), isLight: $immersiveIsLight)
        }
    }

    /// 已登录且非自己/我喜欢歌单时以官方订阅状态为准，其余看本地收藏。
    private var usesOfficialCollect: Bool {
        account.isLoggedIn && !isOwnPlaylist && !isLikedPlaylist
    }

    private var isFavorite: Bool {
        guard let detail = model.detail else { return false }
        return OfficialCollectionsService.entityDisplayCollected(
            kind: .playlist, platform: .wy, providerID: String(detail.id),
            officialState: usesOfficialCollect ? detail.subscribed : nil)
    }

    private var trimmedFilter: String {
        model.filter.trimmingCharacters(in: .whitespaces)
    }

    var body: some View {
        GeometryReader { geometry in
            // 顶栏分享内容与菜单项在页面层算一次（详情页
            // 滑动治理）：折叠进度逐帧变化时顶栏闭包
            // 不再重建 URL、菜单数组与导出文本。
            let topBarShareContent = OfficialShareLinkBuilder.playlistContent(
                                        platform: .wy,
                                        id: model.detail.map { String($0.id) } ?? "",
                                        title: model.detail?.name ?? "网易云音乐",
                                        coverURL: model.detail?.coverImgUrl?.resizedImageURL(512)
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
                        } else if model.isPluginUnavailable {
                            PlatformUnavailableView(platformName: "网易云音乐")
                                .frame(minHeight: 520)
                        } else if model.isLoading {
                            DetailLoadingState(text: "正在载入歌单")
                        } else if let message = model.errorMessage {
                            ErrorStateView(message: message) {
                                Task { await model.load(force: true) }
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
                    searchQuery: $model.filter,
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
        .task(id: "\(playlistID)-\(LXCatalogPlatform.wy.isPluginAvailable)") {
            await model.load()
            syncCollectMirror()
        }
        .onChange(of: searchExpanded) { _, expanded in
            // 搜索展开即保障曲目补齐（build131）。
            if expanded { model.ensureCompleteForSearch() }
        }
        #if os(iOS)
        .sheet(isPresented: $showBatchDownload) {
            DownloadOptionsSheet(
                tracks: model.filteredTracks,
                scopeNote: trimmedFilter.isEmpty
                    ? nil
                    : "已按页内搜索筛选，仅下载当前 \(model.filteredTracks.count) 首（歌单共 \(model.tracks.count) 首）")
        }
        #endif
    }

    // MARK: - Content

    @ViewBuilder
    private func content(_ detail: PlaylistDetail, pageWidth: CGFloat, topInset: CGFloat) -> some View {
        if isToplist {
            ToplistHeroView(
                coverURL: detail.coverImgUrl?.resizedImageURL(1024),
                pageWidth: pageWidth,
                title: detail.name,
                metadataLine: metadataLine(detail),
                padDescription: detail.description,
                padActionRow: DetailActionRow(
                    isPlayEnabled: !playable.isEmpty,
                    isFavorite: isFavorite,
                    favoriteLabel: "收藏歌单",
                    onShuffle: { playAll(shuffled: true) },
                    onPlay: { playAll(shuffled: false) },
                    onToggleFavorite: { toggleFavorite(detail) },
                    padInline: true
                )
            )
        } else {
            ZStack(alignment: .top) {
                DetailCoverHero(
                    coverURL: isLikedPlaylist ? likedCoverURL : detail.coverImgUrl?.resizedImageURL(1024),
                    pageWidth: pageWidth,
                    title: isLikedPlaylist ? String(localized: "我喜欢的音乐") : detail.name,
                    creatorName: isLikedPlaylist ? nil : detail.creator?.nickname,
                    creatorAvatarURL: isLikedPlaylist ? nil : detail.creator?.avatarUrl?.resizedImageURL(96),
                    creatorDestination: nil,
                    metadataLine: metadataLine(detail),
                    padDescription: detail.description,
                    padActionRow: DetailActionRow(
                        isPlayEnabled: !playable.isEmpty,
                        isFavorite: isFavorite,
                        favoriteLabel: "收藏歌单",
                        onShuffle: { playAll(shuffled: true) },
                        onPlay: { playAll(shuffled: false) },
                        onToggleFavorite: { toggleFavorite(detail) },
                        padInline: true
                    )
                )
                if isLikedPlaylist && likedCoverURL == nil {
                    LikedHeartHeroMark(pageWidth: pageWidth)
                }
            }
        }

        // iPad regular：简介与播放行已收进 Hero 右栏
        // （Apple Music 同构），此处不再重复渲染。
        if !DetailPadLayout.isRegular(pageWidth: pageWidth) {
            DetailActionRow(
                isPlayEnabled: !playable.isEmpty,
                isFavorite: isFavorite,
                favoriteLabel: "收藏歌单",
                onShuffle: { playAll(shuffled: true) },
                onPlay: { playAll(shuffled: false) },
                onToggleFavorite: { toggleFavorite(detail) }
            )

            if let description = detail.description, !description.isEmpty {
                DetailExpandableDescription(text: description)
                    .frame(maxWidth: .infinity)
            }
        }

        tracksSection(detail)
    }

    private func metadataLine(_ detail: PlaylistDetail) -> String {
        "\(detail.trackCount) 首 · \(Formatters.playCount(detail.playCount)) 次播放"
    }

    @ViewBuilder
    private func tracksSection(_ detail: PlaylistDetail) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            DetailTracksHeader(count: model.filteredTracks.count)

            if model.filteredTracks.isEmpty {
                if !trimmedFilter.isEmpty && model.remainingLoadFailed {
                    // 补齐分片失败（复核 P2-1）：不下
                    // 「没有找到」结论，给重试入口。
                    VStack(spacing: Theme.Spacing.lg) {
                        Text("全部歌曲加载失败")
                            .font(AppFont.font(.subheadline))
                            .foregroundStyle(.secondary)
                        Button("重新加载") {
                            model.ensureCompleteForSearch()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, minHeight: 220)
                } else if !trimmedFilter.isEmpty
                    && (model.isLoadingMore || !model.didFinishRemainingLoad) {
                    // 曲目补齐未完成（build131）：搜索
                    // 空结果只呈现加载态，补齐完成前
                    // 不呈现「没有找到」。
                    VStack(spacing: Theme.Spacing.xl) {
                        ProgressView()
                        Text("正在载入全部歌曲…")
                            .font(AppFont.font(size: 14, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 220)
                } else {
                    EmptyStateView(
                        icon: trimmedFilter.isEmpty ? "music.note.list" : "magnifyingglass",
                        title: trimmedFilter.isEmpty ? "歌单暂无歌曲" : "没有找到相关歌曲"
                    )
                    .frame(minHeight: 220)
                }
            } else {
                TrackListView(
                    tracks: model.filteredTracks,
                    queueTracks: model.tracks,
                    style: .playlist,
                    source: .playlist(playlistID),
                    context: .playlist(id: playlistID, name: detail.name),
                    removableFromPlaylistID: isOwnPlaylist ? playlistID : nil,
                    onRemoved: { model.remove($0) },
                    showsSummary: false,
                    showsBatchDownload: false,
                    progressiveBatchSize: 80
                )
                .padding(.horizontal, Theme.Spacing.sm)
            }

            if model.isLoadingMore {
                HStack {
                    Spacer()
                    ProgressView().controlSize(.small).tint(.primary)
                    Spacer()
                }
                .padding(.vertical, Theme.Spacing.xl)
            }
        }
    }

    // MARK: - … menu (glass card items, all wired to real actions)

    private var menuItems: [ArtistMenuItem] {
        var items: [ArtistMenuItem] = [
            ArtistMenuItem(id: "playAll", title: "播放全部", systemImage: "play.fill") {
                if playable.isEmpty {
                    FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
                } else {
                    playAll(shuffled: false)
                }
            },
            ArtistMenuItem(id: "shuffle", title: "随机播放", systemImage: "shuffle") {
                if playable.isEmpty {
                    FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
                } else {
                    playAll(shuffled: true)
                }
            },
            ArtistMenuItem(id: "playNext", title: "下一首播放",
                           systemImage: "text.line.first.and.arrowtriangle.forward") {
                if playable.isEmpty {
                    FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
                } else if let detail = model.detail {
                    player.playNext(playable, source: .playlist(playlistID),
                                    context: .playlist(id: playlistID, name: detail.name),
                                    collectionTitle: detail.name)
                }
            },
            ArtistMenuItem(
                id: "favorite",
                title: isFavorite ? "取消收藏" : "收藏歌单",
                systemImage: isFavorite ? "star.fill" : "star",
                isEnabled: !isUpdatingSubscription,
                showsDividerBefore: true
            ) {
                if let detail = model.detail { toggleFavorite(detail) }
            }
        ]

        if isLikedPlaylist {
            items.append(ArtistMenuItem(id: "heartbeat", title: "心动模式", systemImage: "heart.circle") {
                startHeartbeat()
            })
        }

        #if os(iOS)
        // #137 C16：批量下载作用于过滤后曲目，页内
        // 搜索生效时菜单标题明示筛选计数，不再静默
        // 只下子集。
        items.append(ArtistMenuItem(
            id: "batchDownload",
            title: trimmedFilter.isEmpty
                ? "批量下载"
                : "批量下载（已筛选 \(model.filteredTracks.count) 首）",
            systemImage: "arrow.down.circle") {
            if model.filteredTracks.isEmpty {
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
                await model.load(force: true)
                syncCollectMirror()
                if model.lastLoadError != nil {
                    FeedbackCenter.shared.show("刷新失败，已保留当前内容", kind: .failure)
                } else {
                    FeedbackCenter.shared.show("已刷新", kind: .success)
                }
            }
        })

        return items
    }

    // MARK: - Actions (unchanged logic)

    private var playable: [Track] {
        // With a custom source enabled and a mode that asks
        // it, catalogue-gray tracks still resolve (Coda's
        // mode-aware playability).
        #if os(iOS)
        if CodaChainCustomSourceStore.shared.hasEnabledSources,
           SettingsManager.shared.playbackSourceMode.usesCustom {
            return model.tracks
        }
        #endif
        let qq = QQMusicSessionStore.shared
        return model.tracks.filter { track in
            if track.isQQMusicTrack {
                return track.playability(
                    isLoggedIn: qq.isLoggedIn,
                    vipType: qq.isVIP == true ? 1 : 0
                ) == .playable
            }
            return track.playability(isLoggedIn: account.isLoggedIn,
                                     vipType: account.vipType) == .playable
        }
    }

    private func playAll(shuffled: Bool) {
        guard let detail = model.detail, !playable.isEmpty else { return }
        player.play(tracks: playable,
                    source: .playlist(playlistID),
                    startAtIndex: nil,
                    context: .playlist(id: playlistID, name: detail.name),
                    shuffleOrder: shuffled)
    }

    /// 收藏歌单（本地优先）：本地意图立即生效，官方同步
    /// 失败进待同步队列。自己/我喜欢歌单只做本地收藏。
    private func toggleFavorite(_ detail: PlaylistDetail) {
        guard !isUpdatingSubscription else {
            FeedbackCenter.shared.show(String(localized: "正在更新收藏状态"), kind: .info)
            return
        }
        // 防连点守卫接线（#137 B4）：置忙并在短窗口后
        // 清除，菜单收藏项 isEnabled 已随之禁用，窗口内
        // 连点不重复 toggle。
        isUpdatingSubscription = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            isUpdatingSubscription = false
        }
        let target = !isFavorite
        model.detail?.subscribed = target
        if usesOfficialCollect || !account.isLoggedIn {
            OfficialCollectionsService.setEntityCollected(
                kind: .playlist, platform: .wy, providerID: String(detail.id),
                name: detail.name, coverURL: detail.coverImgUrl,
                subtitle: detail.creator?.nickname, collected: target)
        } else {
            favorites.setCollected(
                kind: .playlist, source: "wy", providerID: String(detail.id),
                name: detail.name, coverURL: detail.coverImgUrl,
                subtitle: detail.creator?.nickname, collected: target)
            FeedbackCenter.shared.show(target ? "已收藏歌单" : "已取消收藏", kind: .success)
        }
    }

    /// 进页后把本地镜像对齐官方订阅状态；有未同步意图
    /// 时显示以意图为准、镜像不覆盖。
    private func syncCollectMirror() {
        guard usesOfficialCollect, let detail = model.detail else { return }
        if let intent = PendingFavoriteSyncStore.shared.intent(
            kind: .playlist, source: "wy", providerID: String(detail.id)) {
            model.detail?.subscribed = intent
        }
        OfficialCollectionsService.mirrorPlaylist(
            platform: .wy, playlistID: String(detail.id), name: detail.name,
            coverURL: detail.coverImgUrl, collected: detail.subscribed)
    }

    private func startHeartbeat() {
        Task {
            guard let seed = playable.randomElement() else {
                FeedbackCenter.shared.show(String(localized: "心动模式暂时不可用"), kind: .failure)
                return
            }
            do {
                let tracks = try await LXCatalogService.intelligenceList(track: seed, playlistID: playlistID)
                guard !tracks.isEmpty else {
                    FeedbackCenter.shared.show(String(localized: "心动模式暂时不可用"), kind: .failure)
                    return
                }
                player.play(tracks: tracks, source: .playlist(playlistID), context: .heartbeat)
                FeedbackCenter.shared.show(String(localized: "已开启心动模式"), kind: .success)
            } catch {
                FeedbackCenter.shared.show(error.localizedDescription, kind: .failure)
            }
        }
    }

}
