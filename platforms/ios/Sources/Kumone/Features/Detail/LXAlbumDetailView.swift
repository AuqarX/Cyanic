import SwiftUI

@MainActor
private final class LXAlbumDetailViewModel: ObservableObject {
    @Published private(set) var tracks: [Track] = []
    @Published private(set) var isLoading = false
    @Published private(set) var hasLoaded = false
    @Published private(set) var errorMessage: String?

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
    }
}

/// Source-native album detail for KuGou, QQ and Qishui. The source ID is
/// kept separate from NetEase's album integer so clicking an aggregate result
/// never sends a provider-specific ID to the wrong API.
/// UI 与网易专辑页同一套 MeloX 式布局；LX 无发行日期等数据，不显示对应元数据。
struct LXAlbumDetailView: View {
    let source: LXCatalogPlatform
    let albumID: String?
    let albumName: String
    let artistName: String
    let coverURL: String?

    @StateObject private var model = LXAlbumDetailViewModel()
    @StateObject private var favorites = FavoritesStore.shared
    @EnvironmentObject private var player: PlayerService
    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""
    @State private var searchExpanded = false
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    /// 顶栏折叠进度（滚过封面区 0→1）：驱动渐隐顶栏背景与折叠标题。
    @State private var topBarCollapse: CGFloat = 0
    @State private var previewImage: PreviewImage?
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
        officialFavorite ?? favorites.contains(kind: .album, source: source.rawValue, providerID: providerID)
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
            // 内容层尊重安全区：只有背景（ArtistFusedBackground 内部
            // ignoresSafeArea）与滚动区帧（detailFullBleedScroll）
            // 延伸到屏幕边缘，顶栏与内容留在安全区内。
            ZStack(alignment: .top) {
                ArtistFusedBackground(imageURL: backgroundURL, isLight: $immersiveIsLight)

                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        content(pageWidth: geometry.size.width,
                                topInset: geometry.safeAreaInsets.top)
                        PlayerClearanceSpacer()
                    }
                    .frame(width: geometry.size.width)
                    // 补偿滚动区顶部内容 inset，Hero 顶到屏幕最上沿。
                    .padding(.top, -scrollTopInset)
                }
                .detailFullBleedScroll(topInset: $scrollTopInset)
                .detailTopBarCollapse(pageWidth: geometry.size.width, progress: $topBarCollapse)

                ArtistTopBar(
                    searchQuery: $filter,
                    searchExpanded: $searchExpanded,
                    pageWidth: geometry.size.width,
                    title: albumName,
                    collapseProgress: topBarCollapse,
                    showsActions: true,
                    shareContent: OfficialShareLinkBuilder.albumContent(
                        platform: source,
                        id: albumID ?? "",
                        title: albumName,
                        coverURL: backgroundURL,
                        artistName: artistName.isEmpty ? nil : artistName
                    ),
                    menuItems: menuItems,
                    onBack: { dismiss() },
                    searchPlaceholder: "在专辑中搜索",
                    searchAccessibilityLabel: "搜索专辑内歌曲",
                    shareAccessibilityLabel: "分享专辑",
                    shareCopiedToast: "专辑信息已复制"
                )
                // 顶栏锚定状态栏顶：先按安全区顶留 6pt，再由
                // detailTopBarAnchored 抵消安全区里多出的导航栏
                // 高度（系统 TabView 下隐藏导航栏后 inset 不塌），
                // 落在状态栏下方 6pt 的正常行位；背景仍全屏。
                .padding(.top, 6)
                .detailTopBarAnchored(safeAreaTop: geometry.safeAreaInsets.top)
                .padding(.horizontal, 16)
                .frame(width: geometry.size.width)
                .zIndex(20)
            }
        }
        .environment(\.colorScheme, immersiveIsLight ? .light : .dark)
        .environment(\.detailInk, immersiveIsLight ? .black : .white)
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
        .fullScreenCover(item: $previewImage) { image in
            ImagePreviewViewer(image: image)
        }
        .sheet(isPresented: $showBatchDownload) {
            DownloadOptionsSheet(tracks: filteredTracks)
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
            metadataLine: metadataLine,
            onTapCover: { openCover() }
        )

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
            VStack(alignment: .leading, spacing: 8) {
                DetailTracksHeader(count: filteredTracks.count)

                if filteredTracks.isEmpty {
                    EmptyStateView(
                        icon: filter.trimmingCharacters(in: .whitespaces).isEmpty ? "square.stack" : "magnifyingglass",
                        title: filter.trimmingCharacters(in: .whitespaces).isEmpty ? "此专辑暂时没有歌曲" : "没有找到相关歌曲"
                    )
                    .frame(minHeight: 220)
                } else {
                    TrackListView(
                        tracks: filteredTracks,
                        queueTracks: model.tracks,
                        style: .playlist,
                        showsSummary: false,
                        showsBatchDownload: false
                    )
                    .padding(.horizontal, 6)
                }
            }
        }
    }

    private var metadataLine: String {
        if model.hasLoaded, !model.tracks.isEmpty {
            return "\(source.displayName) · \(model.tracks.count) 首"
        }
        return source.displayName
    }

    // MARK: - … menu

    private var menuItems: [ArtistMenuItem] {
        var items: [ArtistMenuItem] = [
            ArtistMenuItem(id: "playAll", title: "播放全部", systemImage: "play.fill") {
                if model.tracks.isEmpty {
                    ToastCenter.shared.show(String(localized: "暂无可播放歌曲"))
                } else {
                    playAll(shuffled: false)
                }
            },
            ArtistMenuItem(id: "shuffle", title: "随机播放", systemImage: "shuffle") {
                if model.tracks.isEmpty {
                    ToastCenter.shared.show(String(localized: "暂无可播放歌曲"))
                } else {
                    playAll(shuffled: true)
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
        items.append(ArtistMenuItem(id: "batchDownload", title: "批量下载", systemImage: "arrow.down.circle") {
            if filteredTracks.isEmpty {
                ToastCenter.shared.show(String(localized: "暂无可下载歌曲"))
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
            }
        })

        return items
    }

    // MARK: - Actions (unchanged logic)

    private func playAll(shuffled: Bool) {
        guard !model.tracks.isEmpty else { return }
        player.play(tracks: model.tracks,
                    source: .none, startAtIndex: nil, context: .recents,
                    shuffleOrder: shuffled)
    }

    private func toggleFavorite() {
        // QQ albums sync through the official AlbumFavWrite endpoint
        // (write → IsAlbumFan read-back → local mirror). The local
        // toggle remains for platforms without an official album
        // collect route wired here, and when the album has no
        // provider id to write against.
        if source == .tx, let albumID, !albumID.isEmpty,
           OfficialCollectionsService.isLoggedIn(.tx) {
            let target = !isFavorite
            Task {
                do {
                    try await OfficialCollectionsService.setAlbumCollected(
                        platform: .tx, albumID: albumID, name: albumName,
                        coverURL: coverURL, artistName: artistName, collected: target)
                    officialFavorite = target
                    ToastCenter.shared.show(target ? "已收藏专辑" : "已取消收藏专辑")
                } catch {
                    ToastCenter.shared.show(error.localizedDescription)
                }
            }
            return
        }
        let added = favorites.toggle(
            kind: .album,
            source: source.rawValue,
            providerID: providerID,
            name: albumName,
            coverURL: coverURL,
            subtitle: artistName.isEmpty ? nil : artistName
        )
        ToastCenter.shared.show(added ? "已收藏专辑" : "已取消收藏专辑")
    }

    private func openCover() {
        guard let url = coverURL?.resizedImageURL(1024)
                ?? model.tracks.first?.album.picUrl?.resizedImageURL(1024) else { return }
        previewImage = PreviewImage(url: url, title: albumName)
    }
}
