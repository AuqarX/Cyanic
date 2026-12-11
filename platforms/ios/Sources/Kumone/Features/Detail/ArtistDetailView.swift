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

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var isCompact: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone || horizontalSizeClass == .compact || (pageWidth > 0 && pageWidth < 760)
        #else
        return false
        #endif
    }

    var body: some View {
        ScrollView {
            Color.clear.frame(height: 0).bottomDockScrollProbe()
            VStack(alignment: .leading, spacing: isCompact ? 16 : 26) {
                if let artist {
                    Group {
                        if isCompact {
                            compactHeader(artist)
                        } else {
                            regularHeader(artist)
                                .padding(.horizontal, Theme.Layout.contentInset)
                                .padding(.top, 16)
                        }
                    }
                    .foregroundStyle(.white)
                    .environment(\.colorScheme, .dark)
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(key: DetailHeaderHeightKey.self, value: geometry.size.height)
                        }
                    }

                    if !hotSongs.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            SectionHeader(title: "热门单曲")
                                .padding(.horizontal, 16)
                                .padding(.top, 16)

                            TrackListView(
                                tracks: hotSongs,
                                style: .compact,
                                source: .artist(artistID),
                                context: .artist(id: artistID, name: artist.name)
                            )
                            .padding(.horizontal, 6)
                            .padding(.bottom, 10)
                        }
                        .detailContentCard()
                        .padding(.horizontal, 12)
                    }

                    if !albums.isEmpty {
                        albumSection(title: "专辑", albums: albums)
                    }

                    if !epsAndSingles.isEmpty {
                        albumSection(title: "EP 与单曲", albums: epsAndSingles)
                    }

                    if !similar.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            SectionHeader(title: "相似歌手")
                                .padding(.horizontal, 16)
                                .padding(.top, 16)

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 16) {
                                    ForEach(similar) { sim in
                                        NavigationLink(value: Destination.artist(sim.id)) {
                                            VStack(spacing: 8) {
                                                CachedAsyncImage(url: sim.picUrl?.resizedImageURL(256))
                                                    .frame(width: isCompact ? 80 : 100, height: isCompact ? 80 : 100)
                                                    .clipShape(Circle())
                                                Text(sim.name)
                                                    .font(.system(size: 12, weight: .medium))
                                                    .lineLimit(1)
                                            }
                                            .frame(width: isCompact ? 80 : 100)
                                        }
                                        .buttonStyle(.interactiveCard)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.bottom, 18)
                            }
                        }
                        .detailContentCard()
                        .padding(.horizontal, 12)
                    }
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
        .onPreferenceChange(DetailHeaderHeightKey.self) { headerHeight = $0 }
        .background {
            GeometryReader { geometry in
                DetailArtworkBackground(
                    url: artist?.picUrl?.resizedImageURL(512),
                    headerHeight: headerHeight,
                    viewportHeight: geometry.size.height,
                    topInset: geometry.safeAreaInsets.top
                )
                .onAppear { pageWidth = geometry.size.width }
                .onChange(of: geometry.size.width) { pageWidth = $0 }
            }
        }
        #if os(macOS)
        .navigationTitle(artist?.name ?? String(localized: "歌手"))
        #else
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: artistID) {
            await load()
        }
        #if os(iOS)
        .fullScreenCover(item: $previewImage) { image in
            ImagePreviewViewer(image: image)
        }
        #endif
    }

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

    // MARK: - Compact Header

    private func compactHeader(_ artist: ArtistSummary) -> some View {
        artistHero(artist, regular: false)
    }

    private func artistHero(_ artist: ArtistSummary, regular: Bool) -> some View {
        VStack(spacing: 0) {
            Button {
                openAvatar(artist)
            } label: {
                ZStack {
                    LinearGradient(colors: [colorsForArtist, Color.black.opacity(0.28)],
                                   startPoint: .top, endPoint: .bottom)
                    Image(systemName: "music.note")
                        .font(.system(size: 64, weight: .light))
                        .foregroundColor(.white.opacity(0.65))
                    CachedAsyncImage(url: artist.picUrl?.resizedImageURL(1024), animated: false) {
                        Color.clear
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .overlay(Color.black.opacity(0.12))
                    .mask {
                        LinearGradient(stops: [
                            .init(color: .white, location: 0),
                            .init(color: .white, location: 0.62),
                            .init(color: .clear, location: 1)
                        ], startPoint: .top, endPoint: .bottom)
                    }
                }
                .frame(height: regular ? 440 : 400)
                .frame(maxWidth: 820)
                .clipShape(RoundedRectangle(cornerRadius: regular ? 24 : 0, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("查看艺人封面")

            VStack(spacing: 8) {
                Text(artist.name)
                    .font(.system(size: regular ? 34 : 28, weight: .bold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                if !artist.alias.isEmpty {
                    Text(artist.alias.joined(separator: " / "))
                        .font(.system(size: 13))
                        .foregroundColor(.white.opacity(0.72))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
                Text("\(artist.musicSize) 首歌曲 · \(artist.albumSize) 张专辑")
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.64))

                HStack(spacing: 12) {
                    Button {
                        player.play(tracks: hotSongs, source: .artist(artistID),
                                    context: .artist(id: artistID, name: artist.name))
                    } label: {
                        Label("播放热门", systemImage: "play.fill")
                            .detailPlayPill(expanded: false)
                    }
                    .buttonStyle(.pressable)
                    .disabled(hotSongs.isEmpty)

                    if account.isLoggedIn {
                        Button {
                            toggleFollow()
                        } label: {
                            followLabel
                        }
                        .buttonStyle(.pressable)
                        .disabled(isLoading || isUpdatingFollow)
                    }
                }
                .padding(.top, 8)
            }
            .padding(.horizontal, 24)
            .padding(.top, 18)
            .padding(.bottom, 24)
            .frame(maxWidth: 620)
        }
        .frame(maxWidth: .infinity)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private var colorsForArtist: Color {
        Color(red: 0.20, green: 0.25, blue: 0.29)
    }

    private func albumSection(title: LocalizedStringKey, albums: [AlbumSummary]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: title)
                .padding(.horizontal, 16)
                .padding(.top, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 16) {
                    ForEach(albums) { album in
                        albumCard(album)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 18)
            }
        }
        .detailContentCard()
        .padding(.horizontal, 12)
    }

    private func openAvatar(_ artist: ArtistSummary) {
        guard let url = artist.picUrl?.resizedImageURL(1024) else { return }
        previewImage = PreviewImage(url: url, title: artist.name)
    }

    // MARK: - Regular Header

    private func regularHeader(_ artist: ArtistSummary) -> some View {
        artistHero(artist, regular: true)
            .padding(.top, 16)
    }

    private func albumCard(_ album: AlbumSummary) -> some View {
        NavigationLink(value: Destination.album(album.id)) {
            CoverCardBody(
                coverURL: album.picUrl?.resizedImageURL(384),
                title: album.name,
                subtitle: album.publishYear
            )
        }
        .buttonStyle(.interactiveCard)
    }

    private var followLabel: some View {
        Label(isFollowed ? String(localized: "已关注") : String(localized: "关注"),
              systemImage: isFollowed ? "checkmark" : "plus")
            .detailCapsuleSurface()
            .opacity(isUpdatingFollow ? 0.6 : 1)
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
