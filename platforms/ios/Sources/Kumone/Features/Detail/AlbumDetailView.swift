import SwiftUI

/// 专辑详情页（MeloX 式，与歌单页同一套）：封面融合背景、居中大封面、
/// 玻璃操作行、无卡片边框的歌曲列表。EP 与单曲走同一页。
struct AlbumDetailView: View {
    let albumID: Int

    @State private var album: AlbumDetail?
    @State private var tracks: [Track] = []
    @State private var otherAlbums: [AlbumSummary] = []
    @State private var isSubscribed = false
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var filter = ""
    @State private var searchExpanded = false
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    /// 顶栏折叠进度（滚过封面区 0→1）：驱动渐隐顶栏背景与折叠标题。
    @State private var topBarCollapse: CGFloat = 0
    /// zoom 转场命名空间（栈根注入）：歌手页目标承接形变。
    @Environment(\.libraryZoomNamespace) private var zoomNamespace
    @State private var previewImage: PreviewImage?
    @State private var artistRoute: ArtistRoute?

    private struct ArtistRoute: Identifiable, Hashable {
        let id: Int
    }
    #if os(iOS)
    @State private var showBatchDownload = false
    #endif
    @StateObject private var favorites = FavoritesStore.shared

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @Environment(\.dismiss) private var dismiss

    private var filteredTracks: [Track] {
        let query = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return tracks }
        return tracks.filter {
            $0.name.lowercased().contains(query)
                || $0.artistNames.lowercased().contains(query)
        }
    }

    private var isFavorite: Bool {
        favorites.contains(kind: .album, source: "wy", providerID: String(albumID))
    }

    var body: some View {
        GeometryReader { geometry in
            // 内容层尊重安全区：只有背景（ArtistFusedBackground 内部
            // ignoresSafeArea）与滚动区帧（detailFullBleedScroll）
            // 延伸到屏幕边缘，顶栏与内容留在安全区内。
            ZStack(alignment: .top) {
                ArtistFusedBackground(imageURL: album?.picUrl?.resizedImageURL(512), isLight: $immersiveIsLight)

                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        if let album {
                            content(album, pageWidth: geometry.size.width,
                                    topInset: geometry.safeAreaInsets.top)
                        } else if isLoading {
                            DetailLoadingState(text: "正在载入专辑")
                        } else if let errorMessage {
                            ErrorStateView(message: errorMessage) {
                                Task { await load() }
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
                .detailTopBarCollapse(pageWidth: geometry.size.width, progress: $topBarCollapse)

                ArtistTopBar(
                    searchQuery: $filter,
                    searchExpanded: $searchExpanded,
                    pageWidth: geometry.size.width,
                    title: album?.name ?? "",
                    collapseProgress: topBarCollapse,
                    showsActions: album != nil,
                    shareContent: OfficialShareLinkBuilder.albumContent(
                        platform: .wy,
                        id: String(albumID),
                        title: album?.name ?? "网易云音乐",
                        coverURL: album?.picUrl?.resizedImageURL(512),
                        artistName: album?.artist?.name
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
        .navigationDestination(item: $artistRoute) { route in
            ArtistDetailView(artistID: route.id)
                .libraryZoomDestination(Destination.artist(route.id).zoomSourceID, in: zoomNamespace)
        }
        .task(id: albumID) {
            await load()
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
    private func content(_ album: AlbumDetail, pageWidth: CGFloat, topInset: CGFloat) -> some View {
        DetailCoverHero(
            coverURL: album.picUrl?.resizedImageURL(1024),
            pageWidth: pageWidth,
            title: album.name,
            creatorName: album.artist?.name,
            onTapCreator: album.artist.map { artist in { artistRoute = ArtistRoute(id: artist.id) } },
            creatorZoomID: album.artist.map { Destination.artist($0.id).zoomSourceID } ?? nil,
            metadataLine: metadataLine(album),
            onTapCover: { openCover(album) }
        )

        DetailActionRow(
            isPlayEnabled: !tracks.isEmpty,
            isFavorite: isFavorite,
            favoriteSystemImage: "bookmark",
            favoriteFilledSystemImage: "bookmark.fill",
            favoriteLabel: "收藏专辑",
            onShuffle: { playAll(album, shuffled: true) },
            onPlay: { playAll(album, shuffled: false) },
            onToggleFavorite: { toggleFavorite(album) }
        )

        if let description = album.description, !description.isEmpty {
            DetailExpandableDescription(text: description)
                .frame(maxWidth: .infinity)
        }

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
                    queueTracks: tracks,
                    style: .playlist,
                    source: .album(albumID),
                    context: .album(id: albumID, name: album.name),
                    showsSummary: false,
                    showsBatchDownload: false
                )
                .padding(.horizontal, 6)
            }
        }

        if !otherAlbums.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                ArtistSectionTitle(title: "该歌手的其他专辑")
                    .padding(.horizontal, 16)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 16) {
                        ForEach(otherAlbums) { item in
                            ArtistAlbumShelfCard(album: item)
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
    }

    private func metadataLine(_ album: AlbumDetail) -> String {
        var parts: [String] = []
        if let subType = album.subType, !subType.isEmpty {
            parts.append(subType)
        }
        if album.publishTime > 0 {
            parts.append(Formatters.date(fromMS: album.publishTime))
        }
        parts.append("\(tracks.count) 首")
        if !tracks.isEmpty {
            parts.append(totalDuration)
        }
        return parts.joined(separator: " · ")
    }

    private var totalDuration: String {
        let totalMS = tracks.reduce(into: 0) { $0 += $1.durationMS }
        return Formatters.longDuration(TimeInterval(totalMS) / 1000)
    }

    // MARK: - … menu

    private var menuItems: [ArtistMenuItem] {
        var items: [ArtistMenuItem] = [
            ArtistMenuItem(id: "playAll", title: "播放全部", systemImage: "play.fill") {
                guard let album, !tracks.isEmpty else {
                    ToastCenter.shared.show(String(localized: "暂无可播放歌曲"))
                    return
                }
                playAll(album, shuffled: false)
            },
            ArtistMenuItem(id: "shuffle", title: "随机播放", systemImage: "shuffle") {
                guard let album, !tracks.isEmpty else {
                    ToastCenter.shared.show(String(localized: "暂无可播放歌曲"))
                    return
                }
                playAll(album, shuffled: true)
            },
            ArtistMenuItem(
                id: "favorite",
                title: isFavorite ? "取消收藏" : "收藏专辑",
                systemImage: isFavorite ? "bookmark.fill" : "bookmark",
                showsDividerBefore: true
            ) {
                if let album { toggleFavorite(album) }
            }
        ]

        items.append(ArtistMenuItem(
            id: "subscribe",
            title: isSubscribed ? "取消网易云收藏" : "收藏到网易云",
            systemImage: isSubscribed ? "checkmark" : "plus"
        ) {
            if account.isLoggedIn {
                toggleSubscribe()
            } else {
                ToastCenter.shared.show(String(localized: "登录后可收藏专辑"))
            }
        })

        if let artist = album?.artist {
            items.append(ArtistMenuItem(id: "artist", title: "去歌手", systemImage: "music.mic") {
                artistRoute = ArtistRoute(id: artist.id)
            })
        }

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
            Task { await load() }
        })

        return items
    }

    // MARK: - Actions (unchanged logic)

    private func load() async {
        isLoading = true
        errorMessage = nil
        do {
            let response = try await NeteaseAPI.album(id: albumID)
            album = response.album
            tracks = response.songs
            isLoading = false
            if let dynamic = try? await NeteaseAPI.albumDynamic(id: albumID) {
                isSubscribed = dynamic.isSub ?? false
            }
            if let artistID = response.album.artist?.id,
               let albums = try? await NeteaseAPI.artistAlbums(id: artistID, limit: 12) {
                otherAlbums = albums.hotAlbums.filter { $0.id != albumID }
            }
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    private func playAll(_ album: AlbumDetail, shuffled: Bool) {
        guard !tracks.isEmpty else { return }
        player.play(tracks: tracks,
                    source: .album(albumID),
                    startAtIndex: nil,
                    context: .album(id: albumID, name: album.name),
                    shuffleOrder: shuffled)
    }

    private func toggleFavorite(_ album: AlbumDetail) {
        let added = favorites.toggle(
            kind: .album,
            source: "wy",
            providerID: String(album.id),
            name: album.name,
            coverURL: album.picUrl,
            subtitle: album.artist?.name
        )
        ToastCenter.shared.show(added ? "已收藏专辑" : "已取消收藏专辑")
    }

    private func toggleSubscribe() {
        Task {
            do {
                try await NeteaseAPI.subscribeAlbum(id: albumID, subscribe: !isSubscribed)
                isSubscribed.toggle()
                ToastCenter.shared.show(isSubscribed ? String(localized: "已收藏专辑") : String(localized: "已取消收藏"))
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func openCover(_ album: AlbumDetail) {
        guard let url = album.picUrl?.resizedImageURL(1024) else { return }
        previewImage = PreviewImage(url: url, title: album.name)
    }
}
