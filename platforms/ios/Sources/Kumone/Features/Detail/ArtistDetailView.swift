import SwiftUI

struct ArtistDetailView: View {
    let artistID: Int

    @State private var artist: ArtistSummary?
    @State private var hotSongs: [Track] = []
    @State private var albums: [AlbumSummary] = []
    @State private var epsAndSingles: [AlbumSummary] = []
    @State private var similar: [ArtistSummary] = []
    @State private var isFollowed = false
    @State private var isUpdatingFollow = false
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var previewImage: PreviewImage?
    @State private var pageWidth: CGFloat = 0
    @State private var searchQuery = ""
    @State private var searchExpanded = false
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    /// 顶栏折叠进度（滚过封面区 0→1）：驱动渐隐顶栏背景与折叠标题。
    @State private var topBarCollapse: CGFloat = 0
    @Environment(\.detailInk) private var ink
    @State private var showInfo = false
    @State private var subpage: ArtistSubpage?

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var favorites = FavoritesStore.shared
    @ObservedObject private var cloudFavorites = CloudFavoriteStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private enum ArtistSubpage: Identifiable, Hashable {
        case allSongs
        case albums(title: String, albums: [AlbumSummary])

        var id: String {
            switch self {
            case .allSongs: return "songs"
            case .albums(let title, _): return "albums-\(title)"
            }
        }
    }

    private var isCompact: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone || horizontalSizeClass == .compact || (pageWidth > 0 && pageWidth < 760)
        #else
        return false
        #endif
    }

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool {
        searchExpanded && !trimmedQuery.isEmpty
    }

    private var filteredSongs: [Track] {
        guard isSearching else { return hotSongs }
        return hotSongs.filter {
            $0.name.localizedCaseInsensitiveContains(trimmedQuery)
                || $0.album.name.localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    private func filteredAlbums(_ list: [AlbumSummary]) -> [AlbumSummary] {
        guard isSearching else { return list }
        return list.filter { $0.name.localizedCaseInsensitiveContains(trimmedQuery) }
    }

    private var latestRelease: AlbumSummary? {
        (albums + epsAndSingles)
            .filter { $0.publishTime > 0 }
            .max { $0.publishTime < $1.publishTime }
    }

    var body: some View {
        GeometryReader { geometry in
            // 内容层尊重安全区：只有背景（ArtistFusedBackground 内部
            // ignoresSafeArea）与滚动区帧（detailFullBleedScroll）
            // 延伸到屏幕边缘，顶栏与内容留在安全区内。
            ZStack(alignment: .top) {
                ArtistFusedBackground(imageURL: artist?.picUrl?.resizedImageURL(512), isLight: $immersiveIsLight)

                ScrollView {
                    VStack(alignment: .leading, spacing: 26) {
                        if let artist {
                            content(artist, pageWidth: geometry.size.width)
                        } else if isLoading {
                            loadingState
                        } else if let errorMessage {
                            ErrorStateView(message: errorMessage) {
                                Task { await load() }
                            }
                            .frame(minHeight: 520)
                        }

                        PlayerClearanceSpacer()
                    }
                    // 内容宽度钉死为页面宽，任何子视图的固有尺寸
                    // 都不能把画布撑出屏幕。
                    .frame(width: geometry.size.width)
                    // 补偿滚动区顶部内容 inset，Hero 顶到屏幕最上沿。
                    .padding(.top, -scrollTopInset)
                }
                .detailFullBleedScroll(topInset: $scrollTopInset)
                .detailTopBarCollapse(pageWidth: geometry.size.width, progress: $topBarCollapse)

                ArtistTopBar(
                    searchQuery: $searchQuery,
                    searchExpanded: $searchExpanded,
                    pageWidth: geometry.size.width,
                    title: artist?.name ?? "",
                    collapseProgress: topBarCollapse,
                    showsActions: artist != nil,
                    shareContent: OfficialShareLinkBuilder.artistContent(
                        platform: .wy,
                        id: String(artistID),
                        name: artist?.name ?? "网易云音乐",
                        coverURL: artist?.picUrl?.resizedImageURL(512)
                    ),
                    menuItems: menuItems,
                    onBack: { dismiss() }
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
            .onAppear { pageWidth = geometry.size.width }
            .onChange(of: geometry.size.width) { pageWidth = $0 }
        }
        .environment(\.colorScheme, immersiveIsLight ? .light : .dark)
        .environment(\.detailInk, immersiveIsLight ? .black : .white)
        .artistNavigationChromeHidden()
        .task(id: artistID) {
            await load()
        }
        .sheet(isPresented: $showInfo) {
            if let artist {
                ArtistInfoSheet(
                    name: artist.name,
                    imageURL: artist.picUrl?.resizedImageURL(512),
                    alias: artist.alias.isEmpty ? nil : artist.alias.joined(separator: " / "),
                    detailLine: "\(artist.musicSize) 首歌曲 · \(artist.albumSize) 张专辑",
                    brief: artist.briefDesc
                )
            }
        }
        .navigationDestination(item: $subpage) { page in
            switch page {
            case .allSongs:
                ArtistAllSongsView(
                    title: "歌曲排行",
                    tracks: hotSongs,
                    source: .artist(artistID),
                    context: artist.map { .artist(id: artistID, name: $0.name) },
                    backgroundURL: artist?.picUrl?.resizedImageURL(512)
                )
            case .albums(let title, let list):
                ArtistAlbumGridView(
                    title: title,
                    albums: list,
                    backgroundURL: artist?.picUrl?.resizedImageURL(512)
                )
            }
        }
        #if os(iOS)
        .fullScreenCover(item: $previewImage) { image in
            ImagePreviewViewer(image: image)
        }
        #endif
    }

    // MARK: - … menu (glass card items, all wired to real actions)

    private var menuItems: [ArtistMenuItem] {
        [
            ArtistMenuItem(id: "info", title: "艺人简介", systemImage: "info.circle") {
                showInfo = true
            },
            ArtistMenuItem(
                id: "follow",
                title: isFollowed ? "取消关注" : "关注歌手",
                systemImage: isFollowed ? "star.fill" : "star"
            ) {
                if isUpdatingFollow {
                    ToastCenter.shared.show(String(localized: "正在更新关注状态"))
                } else if account.isLoggedIn {
                    toggleFollow()
                } else {
                    ToastCenter.shared.show(String(localized: "登录后可关注歌手"))
                }
            },
            ArtistMenuItem(
                id: "playHot",
                title: "播放热门歌曲",
                systemImage: "play.fill",
                showsDividerBefore: true
            ) {
                if hotSongs.isEmpty {
                    ToastCenter.shared.show(String(localized: "暂无热门歌曲"))
                } else {
                    playHot(shuffled: false)
                }
            },
            ArtistMenuItem(
                id: "shuffle",
                title: "随机播放",
                systemImage: "shuffle"
            ) {
                if hotSongs.isEmpty {
                    ToastCenter.shared.show(String(localized: "暂无热门歌曲"))
                } else {
                    playHot(shuffled: true)
                }
            },
            ArtistMenuItem(
                id: "refresh",
                title: "刷新",
                systemImage: "arrow.clockwise",
                showsDividerBefore: true
            ) {
                Task { await load() }
            }
        ]
    }

    // MARK: - Content

    @ViewBuilder
    private func content(_ artist: ArtistSummary, pageWidth: CGFloat) -> some View {
        hero(artist, pageWidth: pageWidth)

        if isSearching {
            searchResults
        } else {
            if let latestRelease {
                ArtistLatestReleaseCard(album: latestRelease)
                    .padding(.horizontal, 16)
            }

            if !hotSongs.isEmpty {
                hotSongsSection(artist, tracks: Array(hotSongs.prefix(8)), showsChevron: hotSongs.count > 8)
            }

            if !albums.isEmpty {
                albumSection(title: "专辑", albums: albums)
            }

            if !epsAndSingles.isEmpty {
                albumSection(title: "EP 与单曲", albums: epsAndSingles)
            }

            if !similar.isEmpty {
                similarSection
            }
        }
    }

    @ViewBuilder
    private var searchResults: some View {
        let songs = filteredSongs
        let matchedAlbums = filteredAlbums(albums)
        let matchedEPs = filteredAlbums(epsAndSingles)

        if songs.isEmpty && matchedAlbums.isEmpty && matchedEPs.isEmpty {
            EmptyStateView(icon: "magnifyingglass", title: "没有找到相关内容")
                .frame(minHeight: 260)
        } else {
            if !songs.isEmpty, let artist {
                hotSongsSection(artist, tracks: songs, showsChevron: false)
            }
            if !matchedAlbums.isEmpty {
                albumSection(title: "专辑", albums: matchedAlbums)
            }
            if !matchedEPs.isEmpty {
                albumSection(title: "EP 与单曲", albums: matchedEPs)
            }
        }
    }

    private func hero(_ artist: ArtistSummary, pageWidth: CGFloat) -> some View {
        ArtistHeroView(
            imageURL: artist.picUrl?.resizedImageURL(1024),
            width: isCompact ? pageWidth : min(920, max(0, pageWidth - Theme.Layout.contentInset * 2)),
            name: artist.name,
            subtitle: artist.alias.isEmpty ? nil : artist.alias.joined(separator: " / "),
            detailLine: "\(artist.musicSize) 首歌曲 · \(artist.albumSize) 张专辑",
            buttons: [
                ArtistHeroButton(id: "info", systemImage: "info", accessibilityLabel: "艺人简介") {
                    showInfo = true
                },
                ArtistHeroButton(id: "play", systemImage: "play.fill", isProminent: true,
                                 isDisabled: hotSongs.isEmpty, accessibilityLabel: "播放热门歌曲") {
                    playHot(shuffled: false)
                },
                ArtistHeroButton(id: "follow", systemImage: isFollowed ? "star.fill" : "star",
                                 isDisabled: isUpdatingFollow,
                                 accessibilityLabel: isFollowed ? "取消关注" : "关注歌手") {
                    if account.isLoggedIn {
                        toggleFollow()
                    } else {
                        ToastCenter.shared.show(String(localized: "登录后可关注歌手"))
                    }
                }
            ],
            isCompact: isCompact,
            onTapPhoto: { openAvatar(artist) }
        )
        .padding(.horizontal, isCompact ? 0 : Theme.Layout.contentInset)
        .padding(.top, isCompact ? 0 : 16)
        .frame(maxWidth: .infinity)
    }

    private func hotSongsSection(_ artist: ArtistSummary, tracks: [Track], showsChevron: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ArtistSectionTitle(title: "歌曲排行", action: showsChevron ? { subpage = .allSongs } : nil)
                .padding(.horizontal, 16)

            LazyVStack(spacing: 0) {
                ForEach(Array(tracks.enumerated()), id: \.element.playbackKey) { index, track in
                    let isCurrent = track.playbackKey == player.currentTrack?.playbackKey
                    TrackRow(
                        track: track, index: index + 1, style: .artist,
                        isCurrent: isCurrent,
                        isPlayingCurrent: isCurrent && player.isPlaying && !player.showNowPlaying,
                        servedQuality: isCurrent ? player.servedQuality : nil,
                        isLocallyFavorite: favorites.contains(track),
                        isCloudFavorite: cloudFavorites.contains(track),
                        onPlayNext: { player.addToPlayNext(track) },
                        onToggleFavorite: { toggleTrackFavoriteWithToast(track) }
                    ) {
                        // 队列恒为「歌曲排行」分区完整列表：页内搜索
                        // 只是视图过滤，点中过滤行按出现次序映射回
                        // 完整列表的对应位置。
                        let ordinal = tracks[0...index].filter {
                            $0.playbackKey == track.playbackKey
                        }.count
                        player.play(tracks: hotSongs,
                                    source: .artist(artistID),
                                    startAtIndex: queueOccurrenceIndex(
                                        queue: hotSongs, key: track.playbackKey,
                                        ordinal: ordinal),
                                    context: .artist(id: artistID, name: artist.name))
                    }
                    .equatable()
                    if index < tracks.count - 1 {
                        Divider()
                            .padding(.leading, 78)
                            .padding(.trailing, 16)
                    }
                }
            }
            .padding(.horizontal, 6)
        }
    }

    private func albumSection(title: String, albums list: [AlbumSummary]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ArtistSectionTitle(title: title) {
                subpage = .albums(title: title, albums: list)
            }
            .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 16) {
                    ForEach(list) { album in
                        ArtistAlbumShelfCard(album: album)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private var similarSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            ArtistSectionTitle(title: "相似歌手")
                .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 16) {
                    ForEach(similar) { sim in
                        NavigationLink(value: Destination.artist(sim.id)) {
                            VStack(spacing: 8) {
                                CachedAsyncImage(url: sim.picUrl?.resizedImageURL(256))
                                    .frame(width: 88, height: 88)
                                    .clipShape(Circle())
                                    .overlay(Circle().strokeBorder(ink.opacity(0.12), lineWidth: 0.8))
                                    .libraryZoomSource(Destination.artist(sim.id).zoomSourceID)
                                Text(sim.name)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundColor(ink)
                                    .lineLimit(1)
                            }
                            .frame(width: 88)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.interactiveCard)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func playHot(shuffled: Bool) {
        guard let artist, !hotSongs.isEmpty else { return }
        player.play(tracks: hotSongs,
                    source: .artist(artistID),
                    startAtIndex: nil,
                    context: .artist(id: artistID, name: artist.name),
                    shuffleOrder: shuffled)
    }

    // MARK: - Loading / actions (unchanged logic)

    private func load() async {
        isLoading = true
        errorMessage = nil
        do {
            let response = try await NeteaseAPI.artist(id: artistID)
            artist = response.artist
            hotSongs = response.hotSongs
            if account.isLoggedIn {
                await account.refreshSublists()
            }
            isFollowed = response.artist.followed || account.likedArtists.contains { $0.id == artistID }
            if account.isLoggedIn {
                // 官方状态为准，同步本地收藏歌手镜像。
                OfficialCollectionsService.mirrorArtist(
                    platform: .wy, artistID: String(artistID), name: response.artist.name,
                    avatarURL: response.artist.picUrl, followed: isFollowed)
            }
            isLoading = false

            if let result = try? await NeteaseAPI.artistAlbums(id: artistID, limit: 60) {
                albums = result.hotAlbums.filter { $0.size > 1 }
                epsAndSingles = result.hotAlbums.filter { $0.size <= 1 }
            }
            if account.isLoggedIn {
                similar = (try? await NeteaseAPI.similarArtists(id: artistID)) ?? []
            }
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    private func openAvatar(_ artist: ArtistSummary) {
        guard let url = artist.picUrl?.resizedImageURL(1024) else { return }
        previewImage = PreviewImage(url: url, title: artist.name)
    }

    private func toggleFollow() {
        guard account.isLoggedIn, !isLoading, !isUpdatingFollow else { return }
        let targetFollowed = !isFollowed
        isUpdatingFollow = true
        Task { @MainActor in
            defer { isUpdatingFollow = false }
            do {
                try await NeteaseAPI.subscribeArtist(id: artistID, subscribe: targetFollowed)
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
                return
            }
            await account.refreshSublists()
            // 回读官方关注列表确认真的生效，未生效不改本地镜像。
            guard account.likedArtists.contains(where: { $0.id == artistID }) == targetFollowed else {
                ToastCenter.shared.show(targetFollowed ? "网易云关注歌手未生效，请稍后重试" : "网易云取消关注未生效，请稍后重试")
                return
            }
            isFollowed = targetFollowed
            OfficialCollectionsService.mirrorArtist(
                platform: .wy, artistID: String(artistID), name: artist?.name ?? "网易云歌手",
                avatarURL: artist?.picUrl, followed: targetFollowed)
            ToastCenter.shared.show(targetFollowed ? String(localized: "已关注歌手") : String(localized: "已取消关注"))
        }
    }

    private var loadingState: some View {
        VStack(spacing: 14) {
            ProgressView()
                .tint(ink)
            Text("正在载入歌手")
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(ink.opacity(0.72))
        }
        .frame(maxWidth: .infinity, minHeight: 580)
    }
}
