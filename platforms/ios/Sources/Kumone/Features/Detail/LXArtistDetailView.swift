import SwiftUI

@MainActor
private final class LXArtistDetailViewModel: ObservableObject {
    @Published private(set) var tracks: [Track] = []
    @Published private(set) var isLoading = false
    @Published private(set) var hasLoaded = false
    @Published private(set) var errorMessage: String?

    func load(source: LXCatalogPlatform, artistName: String, artistID: String? = nil) async {
        guard !isLoading else { return }
        isLoading = true
        hasLoaded = false
        errorMessage = nil
        defer {
            isLoading = false
            hasLoaded = true
        }

        // 汽水收藏的歌手带 ID：直接读原生歌手歌曲，比按名字搜索更准。
        if source == .sd, let artistID, !artistID.isEmpty,
           let native = try? await QishuiCatalogService.artistTracks(id: artistID, limit: 100),
           !native.isEmpty {
            tracks = native
            return
        }
        do {
            let results = try await LXCatalogService.search(artistName, platform: source, limit: 100)
            let target = Self.normalized(artistName)
            let exactMatches = results.filter { track in
                track.artists.contains { artist in
                    let value = Self.normalized(artist.name)
                    return value == target || value.contains(target) || target.contains(value)
                }
            }
            if !exactMatches.isEmpty {
                tracks = exactMatches
            } else {
                // QQ/KuGou/Kuwo sometimes return artist aliases or omit the
                // artist field on part of a valid result. Keeping the
                // provider-ranked response is preferable to a blank artist
                // page, and it still stays inside the selected source.
                let relevantMatches = results.filter { track in
                    let searchable = Self.normalized("\(track.name) \(track.artistNames)")
                    return !target.isEmpty && searchable.contains(target)
                }
                tracks = relevantMatches.isEmpty ? results : relevantMatches
            }
        } catch {
            tracks = []
            errorMessage = "暂时无法读取该音源的歌手歌曲"
        }
    }

    private static func normalized(_ value: String) -> String {
        value
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .filter { !$0.isWhitespace }
    }
}

/// Source-native artist results. Unlike the NetEase artist page, this view
/// keeps the selected LX catalogue attached to both search and playback.
/// Layout mirrors the NetEase artist page (full-bleed hero, glass buttons,
/// preview list); controls without LX data behind them are dropped rather
/// than faked — no follow/latest-release/albums/similar sections here.
struct LXArtistDetailView: View {
    let source: LXCatalogPlatform
    let artistName: String
    let avatarURL: String?
    /// 汽水收藏歌手带平台 ID；为空时退回按名字搜索。
    var artistID: String? = nil

    @StateObject private var model = LXArtistDetailViewModel()
    @EnvironmentObject private var player: PlayerService
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var headerHeight: CGFloat = 0
    @State private var pageWidth: CGFloat = 0
    @State private var searchQuery = ""
    @State private var searchExpanded = false
    @State private var showInfo = false
    @State private var showAllSongs = false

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

    private var filteredTracks: [Track] {
        guard isSearching else { return model.tracks }
        return model.tracks.filter {
            $0.name.localizedCaseInsensitiveContains(trimmedQuery)
                || $0.album.name.localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topTrailing) {
                ScrollView {
                    Color.clear.frame(height: 0).bottomDockScrollProbe()
                    LazyVStack(alignment: .leading, spacing: 28) {
                        hero
                            .background {
                                GeometryReader { header in
                                    Color.clear.preference(key: DetailHeaderHeightKey.self, value: header.size.height)
                                }
                            }

                        if model.isLoading && !model.hasLoaded {
                            ProgressView()
                                .frame(maxWidth: .infinity, minHeight: 280)
                        } else if let errorMessage = model.errorMessage, model.tracks.isEmpty {
                            ErrorStateView(message: errorMessage) {
                                Task { await model.load(source: source, artistName: artistName, artistID: artistID) }
                            }
                            .frame(minHeight: 280)
                        } else if model.tracks.isEmpty {
                            EmptyStateView(icon: "person.crop.circle", title: "该音源没有返回此歌手的歌曲")
                                .frame(minHeight: 280)
                                .environment(\.colorScheme, .dark)
                        } else if isSearching && filteredTracks.isEmpty {
                            EmptyStateView(icon: "magnifyingglass", title: "没有找到相关内容")
                                .frame(minHeight: 260)
                                .environment(\.colorScheme, .dark)
                        } else {
                            songsSection
                        }

                        PlayerClearanceSpacer()
                    }
                    .padding(.bottom, Theme.Layout.contentInset)
                }
                .background(alignment: .top) {
                    DetailArtworkBackground(
                        url: avatarURL.flatMap { URL(string: $0) },
                        headerHeight: headerHeight,
                        viewportHeight: geometry.size.height,
                        topInset: geometry.safeAreaInsets.top
                    )
                }

                topControls(pageWidth: geometry.size.width)
                    .padding(.top, geometry.safeAreaInsets.top + 2)
                    .padding(.trailing, 16)
            }
            .onAppear { pageWidth = geometry.size.width }
            .onChange(of: geometry.size.width) { pageWidth = $0 }
        }
        .onPreferenceChange(DetailHeaderHeightKey.self) { headerHeight = $0 }
        .navigationTitle(artistName)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(source.rawValue)-\(artistID ?? artistName)") {
            await model.load(source: source, artistName: artistName, artistID: artistID)
        }
        .sheet(isPresented: $showInfo) {
            ArtistInfoSheet(
                name: artistName,
                imageURL: avatarURL?.resizedImageURL(512),
                alias: source.displayName,
                detailLine: model.tracks.isEmpty ? nil : "\(model.tracks.count) 首歌曲",
                brief: nil
            )
        }
        .navigationDestination(isPresented: $showAllSongs) {
            ArtistAllSongsView(
                title: "热门歌曲",
                tracks: model.tracks,
                source: .none,
                backgroundURL: avatarURL.flatMap { URL(string: $0) }
            )
        }
    }

    // MARK: - Top-right controls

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
        if #available(iOS 16.0, macOS 13.0, *) {
            ArtistGlassIconButton(systemImage: "square.and.arrow.up", accessibilityLabel: "分享歌手") {
                ShareLink(item: "\(artistName) - \(source.displayName)") {
                    Image(systemName: "square.and.arrow.up")
                }
                .buttonStyle(.plain)
            }
        } else {
            ArtistGlassIconButton(systemImage: "square.and.arrow.up", accessibilityLabel: "分享歌手") {
                Button {
                    Platform.copyToPasteboard(string: "\(artistName) - \(source.displayName)")
                    ToastCenter.shared.show(String(localized: "歌手信息已复制"))
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .buttonStyle(.plain)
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
                Divider()
                Button {
                    player.play(tracks: model.tracks, source: .none)
                } label: {
                    Label("播放全部", systemImage: "play.fill")
                }
                .disabled(model.tracks.isEmpty)
                Button {
                    player.play(tracks: model.tracks.shuffled(), source: .none)
                } label: {
                    Label("随机播放", systemImage: "shuffle")
                }
                .disabled(model.tracks.isEmpty)
                Divider()
                Button {
                    Task { await model.load(source: source, artistName: artistName, artistID: artistID) }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Hero / songs

    private var hero: some View {
        ArtistHeroView(
            imageURL: avatarURL?.resizedImageURL(1024),
            name: artistName,
            subtitle: source.displayName,
            detailLine: model.tracks.isEmpty ? nil : "\(model.tracks.count) 首歌曲",
            buttons: [
                ArtistHeroButton(id: "info", systemImage: "info", accessibilityLabel: "歌手信息") {
                    showInfo = true
                },
                ArtistHeroButton(id: "play", systemImage: "play.fill", isProminent: true,
                                 isDisabled: model.tracks.isEmpty, accessibilityLabel: "播放全部") {
                    player.play(tracks: model.tracks, source: .none)
                },
                ArtistHeroButton(id: "shuffle", systemImage: "shuffle",
                                 isDisabled: model.tracks.isEmpty, accessibilityLabel: "随机播放") {
                    player.play(tracks: model.tracks.shuffled(), source: .none)
                }
            ],
            isCompact: isCompact
        )
        .padding(.horizontal, isCompact ? 0 : Theme.Layout.contentInset)
        .padding(.top, isCompact ? 0 : 16)
        .frame(maxWidth: .infinity)
    }

    private var songsSection: some View {
        let tracks = isSearching ? filteredTracks : Array(model.tracks.prefix(8))
        return VStack(alignment: .leading, spacing: 6) {
            ArtistSectionTitle(
                title: "热门歌曲",
                action: (!isSearching && model.tracks.count > 8) ? { showAllSongs = true } : nil
            )
            .padding(.horizontal, 16)

            LazyVStack(spacing: 0) {
                ForEach(Array(tracks.enumerated()), id: \.element.playbackKey) { index, track in
                    TrackRow(track: track, index: index + 1, style: .artist) {
                        player.play(tracks: isSearching ? tracks : model.tracks,
                                    source: .none, startAt: track)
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
}
