import SwiftUI
import Observation

@MainActor
@Observable
private final class LXAlbumDetailViewModel {
    private(set) var tracks: [Track] = []
    /// 官方真实曲目总数（build128）：与曲目表并行
    /// 解析（同源缓存），页内计数优先用它；取不到
    /// 时回退已加载曲目数。
    private(set) var officialTotal: Int?
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    private(set) var errorMessage: String?

    func load(source: LXCatalogPlatform, albumID: String?, albumName: String,
              artistName: String, force: Bool = false) async {
        guard !isLoading, force || !hasLoaded else { return }
        if force { hasLoaded = false }
        isLoading = true
        errorMessage = nil
        defer {
            isLoading = false
            hasLoaded = true
        }

        do {
            tracks = try await LXCatalogService.albumTracks(
                source: source,
                albumID: albumID,
                name: albumName,
                artistName: artistName
            )
        } catch {
            tracks = []
            errorMessage = "暂时无法读取此平台的专辑歌曲"
        }

        // 曲目走官方路时总数已写入缓存，此处命中即回；
        // 走搜索兜底路时再单独解析官方总数。
        if let albumID, !albumID.isEmpty {
            officialTotal = await LXCatalogService.albumSongCount(
                source: source, albumID: albumID)
        }
    }
}

/// Source-native album detail for QQ. The source ID is
/// kept separate from NetEase's album integer so clicking an aggregate result
/// never sends a provider-specific ID to the wrong API.
/// UI 与网易专辑页同一套 MeloX 式布局；LX 无发行日期等数据，不显示对应元数据。
struct LXAlbumDetailView: View {
    let source: LXCatalogPlatform
    let albumID: String?
    let albumName: String
    let artistName: String
    let coverURL: String?

    @State private var model = LXAlbumDetailViewModel()
    @State private var favorites = FavoritesStore.shared
    private var player: PlayerService { PlayerService.shared }
    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""
    @State private var searchExpanded = false
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    #if os(iOS)
    @State private var showBatchDownload = false
    #endif

    private var providerID: String {
        albumID ?? "name:\(albumName)|artist:\(artistName)"
    }

    /// Official QQ collect state once read back; nil until known, in
    /// which case the local mirror drives the button.
    @State private var officialFavorite: Bool?

    private var isFavorite: Bool {
        OfficialCollectionsService.entityDisplayCollected(
            kind: .album, platform: source, providerID: providerID,
            officialState: officialFavorite)
    }

    private var filteredTracks: [Track] {
        let query = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return model.tracks }
        return model.tracks.filter {
            $0.name.lowercased().contains(query)
                || $0.artistNames.lowercased().contains(query)
        }
    }

    private var backgroundURL: URL? {
        coverURL?.resizedImageURL(512) ?? model.tracks.first?.album.picUrl?.resizedImageURL(512)
    }

    var body: some View {
        GeometryReader { geometry in
            // 顶栏分享内容与菜单项在页面层算一次（详情页
            // 滑动治理）：折叠进度逐帧变化时顶栏闭包
            // 不再重建 URL、菜单数组与导出文本。
            let topBarShareContent = OfficialShareLinkBuilder.albumContent(
                                        platform: source,
                                        id: albumID ?? "",
                                        title: albumName,
                                        coverURL: backgroundURL,
                                        artistName: artistName.isEmpty ? nil : artistName
                                    )
            let topBarMenuItems = menuItems
            // 内容层尊重安全区：只有背景（ArtistFusedBackground 内部
            // ignoresSafeArea）与滚动区帧（detailFullBleedScroll）
            // 延伸到屏幕边缘，顶栏与内容留在安全区内。
            ZStack(alignment: .top) {
                ArtistFusedBackground(imageURL: backgroundURL, isLight: $immersiveIsLight)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.section) {
                        content(pageWidth: geometry.size.width,
                                topInset: geometry.safeAreaInsets.top)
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
                    title: albumName,
                    collapseProgress: progress,
                    showsActions: true,
                    shareContent: topBarShareContent,
                    menuItems: topBarMenuItems,
                    onBack: { dismiss() },
                    searchPlaceholder: "在专辑中搜索",
                    searchAccessibilityLabel: "搜索专辑内歌曲",
                    shareAccessibilityLabel: "分享专辑",
                    shareCopiedToast: "专辑信息已复制"
                )
                }
            }
        }
        .environment(\.colorScheme, immersiveIsLight ? .light : .dark)
        .environment(\.detailInk, immersiveIsLight ? .black : .white)
        .publishDetailBackdrop(isLight: immersiveIsLight)
        .detailScrollAuraHost()
        .artistNavigationChromeHidden()
        .task(id: "\(source.rawValue)-\(albumID ?? "")-\(albumName)-\(artistName)") {
            await model.load(source: source, albumID: albumID,
                             albumName: albumName, artistName: artistName)
            if source == .tx, let albumID, !albumID.isEmpty,
               let state = await OfficialCollectionsService.albumCollectedState(platform: .tx, albumID: albumID) {
                officialFavorite = state
            }
        }
        #if os(iOS)
        .sheet(isPresented: $showBatchDownload) {
            DownloadOptionsSheet(
                tracks: filteredTracks,
                scopeNote: filter.trimmingCharacters(in: .whitespaces).isEmpty
                    ? nil
                    : "已按页内搜索筛选，仅下载当前 \(filteredTracks.count) 首（专辑共 \(model.tracks.count) 首）")
        }
        #endif
    }

    // MARK: - Content

    @ViewBuilder
    private func content(pageWidth: CGFloat, topInset: CGFloat) -> some View {
        DetailCoverHero(
            coverURL: coverURL?.resizedImageURL(1024) ?? model.tracks.first?.album.picUrl?.resizedImageURL(1024),
            pageWidth: pageWidth,
            title: albumName,
            creatorName: artistName.isEmpty ? nil : artistName,
            creatorDestination: artistName.isEmpty ? nil
                : .lxArtist(source: source, name: artistName, avatarURL: nil, artistID: nil),
            creatorZoomID: artistName.isEmpty ? nil
                : Destination.lxArtist(source: source, name: artistName,
                                       avatarURL: nil, artistID: nil).zoomSourceID,
            metadataLine: metadataLine,
            padActionRow: DetailActionRow(
                isPlayEnabled: !model.tracks.isEmpty,
                isFavorite: isFavorite,
                favoriteSystemImage: "bookmark",
                favoriteFilledSystemImage: "bookmark.fill",
                favoriteLabel: "收藏专辑",
                onShuffle: { playAll(shuffled: true) },
                onPlay: { playAll(shuffled: false) },
                onToggleFavorite: { toggleFavorite() },
                padInline: true
            )
        )

        if !DetailPadLayout.isRegular(pageWidth: pageWidth) {
        DetailActionRow(
            isPlayEnabled: !model.tracks.isEmpty,
            isFavorite: isFavorite,
            favoriteSystemImage: "bookmark",
            favoriteFilledSystemImage: "bookmark.fill",
            favoriteLabel: "收藏专辑",
            onShuffle: { playAll(shuffled: true) },
            onPlay: { playAll(shuffled: false) },
            onToggleFavorite: { toggleFavorite() }
        )
        }

        if model.isLoading && !model.hasLoaded {
            DetailLoadingState(text: "正在载入专辑")
        } else if let errorMessage = model.errorMessage, model.tracks.isEmpty {
            ErrorStateView(message: errorMessage) {
                Task {
                    await model.load(source: source, albumID: albumID,
                                     albumName: albumName, artistName: artistName,
                                     force: true)
                }
            }
            .frame(minHeight: 300)
        } else {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                DetailTracksHeader(count: filteredTracks.count)

                if filteredTracks.isEmpty {
                    EmptyStateView(
                        icon: filter.trimmingCharacters(in: .whitespaces).isEmpty ? "square.stack" : "magnifyingglass",
                        title: filter.trimmingCharacters(in: .whitespaces).isEmpty ? "此专辑暂时没有歌曲" : "没有找到相关歌曲"
                    )
                    .frame(minHeight: 220)
                } else {
                    // 专辑行（#138 C5）：与网易版同口径
                    // （无封面、序号为曲序、多碟分组）；
                    // LX 曲目模型未带 trackNo/disc 时
                    // 序号回退列表序、单碟呈现，不编造
                    // 碟信息。
                    TrackListView(
                        tracks: filteredTracks,
                        queueTracks: model.tracks,
                        style: .albumTrack,
                        // #137 C10：点播上下文对齐网易版
                        // （.album 归属），不再落 .recents。
                        context: .lxAlbum(platform: source, id: albumID, name: albumName, artistName: artistName),
                        groupsByDisc: true,
                        showsSummary: false,
                        showsBatchDownload: false,
                        showsLeadingIndex: true,
                        hidesRowSubtitle: true
                    )
                    .padding(.horizontal, Theme.Spacing.sm)
                }
            }
        }
    }

    private var metadataLine: String {
        if model.hasLoaded, !model.tracks.isEmpty {
            // 官方总数优先（build128）：曲目表走官方路
            // 时两者一致；搜索兜底路曲目可能不全，
            // 计数仍报官方真实总数。
            let count = model.officialTotal ?? model.tracks.count
            return "\(source.displayName) · \(count) 首"
        }
        return source.displayName
    }

    // MARK: - … menu

    private var menuItems: [ArtistMenuItem] {
        var items: [ArtistMenuItem] = [
            ArtistMenuItem(id: "playAll", title: "播放全部", systemImage: "play.fill") {
                if model.tracks.isEmpty {
                    FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
                } else {
                    playAll(shuffled: false)
                }
            },
            ArtistMenuItem(id: "shuffle", title: "随机播放", systemImage: "shuffle") {
                if model.tracks.isEmpty {
                    FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
                } else {
                    playAll(shuffled: true)
                }
            },
            ArtistMenuItem(id: "playNext", title: "下一首播放",
                           systemImage: "text.line.first.and.arrowtriangle.forward") {
                if model.tracks.isEmpty {
                    FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
                } else {
                    player.playNext(model.tracks, source: .none,
                                    context: .lxAlbum(platform: source, id: albumID, name: albumName, artistName: artistName),
                                    collectionTitle: albumName)
                }
            },
            ArtistMenuItem(
                id: "favorite",
                title: isFavorite ? "取消收藏" : "收藏专辑",
                systemImage: isFavorite ? "bookmark.fill" : "bookmark",
                showsDividerBefore: true
            ) {
                toggleFavorite()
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
                await model.load(source: source, albumID: albumID,
                                 albumName: albumName, artistName: artistName,
                                 force: true)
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

    private func playAll(shuffled: Bool) {
        guard !model.tracks.isEmpty else { return }
        player.play(tracks: model.tracks,
                    source: .none, startAtIndex: nil,
                    context: .lxAlbum(platform: source, id: albumID, name: albumName, artistName: artistName),
                    shuffleOrder: shuffled)
    }

    private func toggleFavorite() {
        // 本地优先：本地意图立即生效，官方同步（QQ
        // AlbumFavWrite 等）失败进待同步队列；无官方
        // 专辑接口的平台只做本地收藏。
        let target = !isFavorite
        officialFavorite = target
        OfficialCollectionsService.setEntityCollected(
            kind: .album, platform: source, providerID: providerID,
            name: albumName, coverURL: coverURL,
            subtitle: artistName.isEmpty ? nil : artistName, collected: target)
    }

}
