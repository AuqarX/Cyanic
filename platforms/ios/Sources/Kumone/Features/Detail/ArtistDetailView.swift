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
    @State private var headerHeight: CGFloat = 480
    @State private var pageWidth: CGFloat = 0
    @State private var searchQuery = ""
    @State private var searchExpanded = false
    @State private var showInfo = false
    @State private var subpage: ArtistSubpage?

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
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
            ZStack(alignment: .topTrailing) {
                ScrollView {
                    Color.clear.frame(height: 0).bottomDockScrollProbe()
                    VStack(alignment: .leading, spacing: 28) {
                        if let artist {
                            content(artist)
                        } else if isLoading {
                            loadingHeader
                        } else if let errorMessage {
                            ErrorStateView(message: errorMessage) {
                                Task { await load() }
                            }
                            .frame(minHeight: 400)
                        }

                        PlayerClearanceSpacer()
                    }
                }
                .background {
                    DetailArtworkBackground(
                        url: artist?.picUrl?.resizedImageURL(512),
                        headerHeight: headerHeight,
                        viewportHeight: geometry.size.height,
                        topInset: geometry.safeAreaInsets.top
                    )
                }

                if artist != nil {
                    topControls(pageWidth: geometry.size.width)
                        .padding(.top, geometry.safeAreaInsets.top + 2)
                        .padding(.trailing, 16)
                }
            }
            .onAppear { pageWidth = geometry.size.width }
            .onChange(of: geometry.size.width) { pageWidth = $0 }
        }
        .onPreferenceChange(DetailHeaderHeightKey.self) { headerHeight = $0 }
        #if os(macOS)
        .navigationTitle(artist?.name ?? String(localized: "歌手"))
        #else
        .navigationBarTitleDisplayMode(.inline)
        #endif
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
                    title: "热门歌曲",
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

    // MARK: - Top-right controls (search ball / share / menu)

    @ViewBuilder
    private func topControls(pageWidth: CGFloat) -> some View {
        HStack(spacing: 10) {
            ArtistSearchControl(
                query: $searchQuery,
                isExpanded: $searchExpanded,
                expandedWidth: max(200, min(330, pageWidth - 150))
            )

            if !searchExpanded {
                shareButton
                moreMenu
            }
        }
        .animation(.spring(response: 0.45, dampingFraction: 0.85), value: searchExpanded)
    }

    @ViewBuilder
    private var shareButton: some View {
        if let artist {
            if #available(iOS 16.0, macOS 13.0, *) {
                ArtistGlassIconButton(systemImage: "square.and.arrow.up", accessibilityLabel: "分享歌手") {
                    ShareLink(item: "\(artist.name) - 网易云音乐") {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .buttonStyle(.plain)
                }
            } else {
                ArtistGlassIconButton(systemImage: "square.and.arrow.up", accessibilityLabel: "分享歌手") {
                    Button {
                        Platform.copyToPasteboard(string: "\(artist.name) - 网易云音乐")
                        ToastCenter.shared.show(String(localized: "歌手信息已复制"))
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var moreMenu: some View {
        ArtistGlassIconButton(systemImage: "ellipsis", accessibilityLabel: "更多操作") {
            Menu {
                Button {
                    showInfo = true
                } label: {
                    Label("歌手信息", systemImage: "info.circle")
                }
                if account.isLoggedIn {
                    Button {
                        toggleFollow()
                    } label: {
                        Label(isFollowed ? "取消关注" : "关注歌手",
                              systemImage: isFollowed ? "star.fill" : "star")
                    }
                    .disabled(isUpdatingFollow)
                }
                Divider()
                Button {
                    playHot(shuffled: false)
                } label: {
                    Label("播放热门", systemImage: "play.fill")
                }
                .disabled(hotSongs.isEmpty)
                Button {
                    playHot(shuffled: true)
                } label: {
                    Label("随机播放", systemImage: "shuffle")
                }
                .disabled(hotSongs.isEmpty)
                Divider()
                Button {
                    Task { await load() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Content

    @ViewBuilder
    private func content(_ artist: ArtistSummary) -> some View {
        hero(artist)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: DetailHeaderHeightKey.self, value: geometry.size.height)
                }
            }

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
                .environment(\.colorScheme, .dark)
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

    private func hero(_ artist: ArtistSummary) -> some View {
        ArtistHeroView(
            imageURL: artist.picUrl?.resizedImageURL(1024),
            name: artist.name,
            subtitle: artist.alias.isEmpty ? nil : artist.alias.joined(separator: " / "),
            detailLine: "\(artist.musicSize) 首歌曲 · \(artist.albumSize) 张专辑",
            buttons: [
                ArtistHeroButton(id: "info", systemImage: "info", accessibilityLabel: "歌手信息") {
                    showInfo = true
                },
                ArtistHeroButton(id: "play", systemImage: "play.fill", isProminent: true,
                                 isDisabled: hotSongs.isEmpty, accessibilityLabel: "播放热门") {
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
            ArtistSectionTitle(title: "热门歌曲", action: showsChevron ? { subpage = .allSongs } : nil)
                .padding(.horizontal, 16)

            LazyVStack(spacing: 0) {
                ForEach(Array(tracks.enumerated()), id: \.element.playbackKey) { index, track in
                    TrackRow(track: track, index: index + 1, style: .artist) {
                        player.play(tracks: isSearching ? tracks : hotSongs,
                                    source: .artist(artistID), startAt: track,
                                    context: .artist(id: artistID, name: artist.name))
                    }
                    if index < tracks.count - 1 {
                        Divider()
                            .padding(.leading, 78)
                            .padding(.trailing, 16)
                    }
                }
            }
            .padding(.horizontal, 6)
        }
        .environment(\.colorScheme, .dark)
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
        .environment(\.colorScheme, .dark)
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
                                    .overlay(Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8))
                                Text(sim.name)
                                    .font(.system(size: 13, weight: .medium))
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
        .environment(\.colorScheme, .dark)
    }

    private func playHot(shuffled: Bool) {
        guard let artist, !hotSongs.isEmpty else { return }
        player.play(tracks: shuffled ? hotSongs.shuffled() : hotSongs,
                    source: .artist(artistID),
                    context: .artist(id: artistID, name: artist.name))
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
            isFollowed = targetFollowed
            ToastCenter.shared.show(targetFollowed ? String(localized: "已关注歌手") : String(localized: "已取消关注"))
            await account.refreshSublists()
        }
    }

    private var loadingHeader: some View {
        HStack(spacing: 24) {
            Circle()
                .fill(.primary.opacity(0.05))
                .frame(width: isCompact ? 100 : 180, height: isCompact ? 100 : 180)
            VStack(alignment: .leading, spacing: 10) {
                RoundedRectangle(cornerRadius: 6).fill(.primary.opacity(0.1)).frame(width: 160, height: 26)
                RoundedRectangle(cornerRadius: 4).fill(.primary.opacity(0.06)).frame(width: 110, height: 14)
            }
            Spacer()
        }
        .padding(.horizontal, isCompact ? 16 : Theme.Layout.contentInset)
        .padding(.top, 16)
    }
}
