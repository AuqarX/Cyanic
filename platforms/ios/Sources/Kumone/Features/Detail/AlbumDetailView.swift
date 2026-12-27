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
    /// 阶段4：网易云插件未启用空态，与加载
    /// 失败分开呈现。
    @State private var isPluginUnavailable = false
    @State private var errorMessage: String?
    @State private var filter = ""
    @State private var searchExpanded = false
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    #if os(iOS)
    @State private var showBatchDownload = false
    #endif
    @State private var favorites = FavoritesStore.shared

    private var player: PlayerService { PlayerService.shared }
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
        // 本地意图优先，其次本地镜像与官方订阅任一为真。
        OfficialCollectionsService.entityDisplayCollected(
            kind: .album, platform: .wy, providerID: String(albumID),
            officialState: isSubscribed)
    }

    var body: some View {
        GeometryReader { geometry in
            // 顶栏分享内容与菜单项在页面层算一次（详情页
            // 滑动治理）：折叠进度逐帧变化时顶栏闭包
            // 不再重建 URL、菜单数组与导出文本。
            let topBarShareContent = OfficialShareLinkBuilder.albumContent(
                                        platform: .wy,
                                        id: String(albumID),
                                        title: album?.name ?? "网易云音乐",
                                        coverURL: album?.picUrl?.resizedImageURL(512),
                                        artistName: album?.artist?.name
                                    )
            let topBarMenuItems = menuItems
            // 内容层尊重安全区：只有背景（ArtistFusedBackground 内部
            // ignoresSafeArea）与滚动区帧（detailFullBleedScroll）
            // 延伸到屏幕边缘，顶栏与内容留在安全区内。
            ZStack(alignment: .top) {
                ArtistFusedBackground(imageURL: album?.picUrl?.resizedImageURL(512), isLight: $immersiveIsLight)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.section) {
                        if let album {
                            content(album, pageWidth: geometry.size.width,
                                    topInset: geometry.safeAreaInsets.top)
                        } else if isPluginUnavailable {
                            PlatformUnavailableView(platformName: "网易云音乐")
                                .frame(minHeight: 520)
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
                .detailTopBarCollapseHost(pageWidth: geometry.size.width, safeAreaTop: geometry.safeAreaInsets.top) { progress in

                ArtistTopBar(
                    searchQuery: $filter,
                    searchExpanded: $searchExpanded,
                    pageWidth: geometry.size.width,
                    title: album?.name ?? "",
                    collapseProgress: progress,
                    showsActions: album != nil,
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
        .task(id: "\(albumID)-\(LXCatalogPlatform.wy.isPluginAvailable)") {
            await load()
        }
        #if os(iOS)
        .sheet(isPresented: $showBatchDownload) {
            DownloadOptionsSheet(
                tracks: filteredTracks,
                scopeNote: filter.trimmingCharacters(in: .whitespaces).isEmpty
                    ? nil
                    : "已按页内搜索筛选，仅下载当前 \(filteredTracks.count) 首（专辑共 \(tracks.count) 首）")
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
            creatorDestination: album.artist.map { Destination.artist($0.id, seedName: $0.name, seedAvatarURL: $0.picUrl?.resizedImageURL(512)) },
            creatorZoomID: album.artist.map { Destination.artist($0.id, seedName: nil, seedAvatarURL: nil).zoomSourceID } ?? nil,
            metadataLine: metadataLine(album),
            padDescription: album.description,
            padActionRow: DetailActionRow(
                isPlayEnabled: !tracks.isEmpty,
                isFavorite: isFavorite,
                favoriteSystemImage: "bookmark",
                favoriteFilledSystemImage: "bookmark.fill",
                favoriteLabel: "收藏专辑",
                onShuffle: { playAll(album, shuffled: true) },
                onPlay: { playAll(album, shuffled: false) },
                onToggleFavorite: { toggleFavorite(album) },
                padInline: true
            )
        )

        if !DetailPadLayout.isRegular(pageWidth: pageWidth) {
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
        }

        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            DetailTracksHeader(count: filteredTracks.count)

            if filteredTracks.isEmpty {
                EmptyStateView(
                    icon: filter.trimmingCharacters(in: .whitespaces).isEmpty ? "square.stack" : "magnifyingglass",
                    title: filter.trimmingCharacters(in: .whitespaces).isEmpty ? "此专辑暂时没有歌曲" : "没有找到相关歌曲"
                )
                .frame(minHeight: 220)
            } else {
                // 专辑行（#138 C5，照 Apple 图10）：
                // 无封面、行首序号为碟内曲序（trackNo，
                // OPPO Sans 4.0 Bold 15pt），收藏星
                // 在序号前（星位恒定预留、序号对齐
                // 不随收藏态漂移），不显示当前歌手名
                // 副标题；多碟按碟分组插「碟 N」标题，
                // 碟号来自模型 disc 字段（网易云 cd），
                // 无碟号时按曲序回绕推断。
                TrackListView(
                    tracks: filteredTracks,
                    queueTracks: tracks,
                    style: .albumTrack,
                    source: .album(albumID),
                    context: .album(id: albumID, name: album.name),
                    groupsByDisc: true,
                    showsSummary: false,
                    showsBatchDownload: false,
                    showsLeadingIndex: true,
                    hidesRowSubtitle: true
                )
                .padding(.horizontal, Theme.Spacing.sm)
            }
        }

        if !otherAlbums.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
                ArtistSectionTitle(title: "该歌手的其他专辑")
                    .padding(.horizontal, Theme.Spacing.page)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: Theme.Spacing.page) {
                        ForEach(otherAlbums) { item in
                            ArtistAlbumShelfCard(
                                album: item,
                                artistDestination: album.artist.map { Destination.artist($0.id, seedName: $0.name, seedAvatarURL: $0.picUrl?.resizedImageURL(512)) })
                        }
                    }
                    .padding(.horizontal, Theme.Spacing.page)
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
        // 官方真实总数（build128）：详情曲目表与官方
        // size 正常一致，取大者防任一侧截断冒充总数。
        let songTotal = album.size > 0 ? max(album.size, tracks.count) : tracks.count
        parts.append("\(songTotal) 首")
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
                    FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
                    return
                }
                playAll(album, shuffled: false)
            },
            ArtistMenuItem(id: "shuffle", title: "随机播放", systemImage: "shuffle") {
                guard let album, !tracks.isEmpty else {
                    FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
                    return
                }
                playAll(album, shuffled: true)
            },
            ArtistMenuItem(id: "playNext", title: "下一首播放",
                           systemImage: "text.line.first.and.arrowtriangle.forward") {
                guard let album, !tracks.isEmpty else {
                    FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
                    return
                }
                player.playNext(tracks, source: .album(albumID),
                                context: .album(id: albumID, name: album.name),
                                collectionTitle: album.name)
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

        if let artist = album?.artist {
            items.append(ArtistMenuItem(id: "artist", title: "去歌手", systemImage: "music.mic",
                                        destination: .artist(artist.id, seedName: artist.name, seedAvatarURL: artist.picUrl?.resizedImageURL(512))) {})
        }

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
                await load()
                if errorMessage != nil {
                    FeedbackCenter.shared.show("刷新失败，已保留当前内容", kind: .failure)
                } else {
                    FeedbackCenter.shared.show("已刷新", kind: .success)
                }
            }
        })

        return items
    }

    // MARK: - Actions (unchanged logic)

    private func load() async {
        // 可用性门（阶段4）：无插件落空态，不发
        // 请求；已上屏旧专辑一并清除。
        guard LXCatalogPlatform.wy.isPluginAvailable else {
            isPluginUnavailable = true
            isLoading = false
            album = nil
            tracks = []
            otherAlbums = []
            errorMessage = nil
            return
        }
        isPluginUnavailable = false
        isLoading = true
        errorMessage = nil
        do {
            let response = try await LXCatalogService.albumDetail(albumID: albumID)
            album = response.album
            tracks = response.songs
            isLoading = false
            // 订阅态恒走收藏门面回读（阶段4）：
            // albumDynamic 入口已删，门面内部判插件
            // 会话回读订阅态。
            isSubscribed = await OfficialCollectionsService.albumCollectedState(
                platform: .wy, albumID: String(albumID)) ?? false
            if let artistID = response.album.artist?.id,
               let albums = try? await LXCatalogService.artistAlbums(artistID: artistID, limit: 12) {
                otherAlbums = albums.hotAlbums.filter { $0.id != albumID }
            }
        } catch {
            isLoading = false
            if let catalogError = error as? LXCatalogError,
               catalogError == .platformUnavailable {
                isPluginUnavailable = true
                album = nil
                tracks = []
                otherAlbums = []
                errorMessage = nil
            } else {
                errorMessage = error.localizedDescription
            }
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
        // 本地优先：本地意图立即生效，官方同步失败进待同步队列。
        let target = !isFavorite
        isSubscribed = target
        OfficialCollectionsService.setEntityCollected(
            kind: .album, platform: .wy, providerID: String(album.id),
            name: album.name, coverURL: album.picUrl,
            subtitle: album.artist?.name, collected: target)
    }

}
