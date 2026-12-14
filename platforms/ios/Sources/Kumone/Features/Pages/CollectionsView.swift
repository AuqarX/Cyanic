import SwiftUI

/// 「我的收藏」：右上角切换平台，查看各平台官方收藏
/// （收藏专辑 / 关注歌手 / 收藏歌单，数据走官方接口）。
/// 「本地」平台保留原有本地收藏口径。
struct CollectionsView: View {
    private enum Tab: String, CaseIterable, Identifiable {
        case albums = "专辑"
        case artists = "歌手"
        case saved = "收藏"

        var id: String { rawValue }
    }

    private enum CollectionPlatform: String, CaseIterable, Identifiable {
        case wy, tx, kg, sd, local

        var id: String { rawValue }

        var lxPlatform: LXCatalogPlatform? {
            LXCatalogPlatform(rawValue: rawValue)
        }

        var displayName: String {
            lxPlatform?.displayName ?? "本地"
        }
    }

    private enum LoadState: Equatable {
        case idle
        case loading
        case loaded
        case notLoggedIn
        case failed(String)
    }

    @State private var tab: Tab = .saved
    @State private var platform: CollectionPlatform = .wy
    @State private var loadState: LoadState = .idle
    @State private var collections = OfficialCollectionsService.Collections()
    /// Monotonic load generation: overlapping loads (.task, onAppear,
    /// retry, pull-to-refresh) must not let a stale or cancelled load
    /// overwrite a newer result with a failure state.
    @State private var loadGeneration = 0

    @EnvironmentObject private var account: AccountStore
    @StateObject private var favorites = FavoritesStore.shared
    @ObservedObject private var qqMusic = QQMusicSessionStore.shared
    @ObservedObject private var kugou = KugouSessionStore.shared
    @ObservedObject private var qishui = QishuiSessionStore.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Picker("收藏内容", selection: $tab) {
                    ForEach(Tab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 340)
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.top, 12)

                if loadState == .loaded, collections.hasAnySectionError {
                    sectionErrorBanner
                }

                content
                PlayerClearanceSpacer()
            }
        }
        .navigationTitle("我的收藏")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                platformMenu
            }
        }
        .task(id: platform) {
            await load()
        }
        .onAppear {
            // 从登录页返回时官方数据要重新拉（task id 只随平台变）。
            if loadState == .notLoggedIn {
                Task { await load() }
            }
        }
        .refreshable {
            await load()
        }
    }

    // MARK: - Platform switcher

    private var platformMenu: some View {
        Menu {
            ForEach(CollectionPlatform.allCases) { option in
                // 菜单行：图标在前、文字在后（Label 形态），
                // 不加对勾；选中态以文字加粗 + 图标强调色区分。
                let selected = option == platform
                Button {
                    platform = option
                } label: {
                    Label {
                        Text(option.displayName)
                            .font(.body.weight(selected ? .bold : .regular))
                    } icon: {
                        if let lx = option.lxPlatform {
                            PlatformGlyph(platform: lx, size: 20)
                                .foregroundStyle(.primary)
                        } else {
                            Image(systemName: "iphone")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(selected ? Theme.accent : .primary)
                                .frame(width: 20, height: 20)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                if let lx = platform.lxPlatform {
                    PlatformGlyph(platform: lx, size: 20)
                } else {
                    Image(systemName: "iphone")
                        .font(.system(size: 15, weight: .semibold))
                }
                Text(platform.displayName)
                    .font(.system(size: 14, weight: .semibold))
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .bold))
            }
            .foregroundStyle(.primary)
        }
        .accessibilityLabel("切换收藏平台，当前\(platform.displayName)")
    }

    /// One or more official sections failed while the rest loaded: say so
    /// up front (the affected tab shows the detailed error) and offer retry.
    private var sectionErrorBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
            Text("\(collections.failedSectionNames.joined(separator: "、"))读取失败，其他收藏已正常显示")
                .font(.footnote)
            Spacer(minLength: 0)
            Button("重试") {
                Task { await load() }
            }
            .font(.footnote.weight(.semibold))
        }
        .foregroundStyle(.secondary)
        .padding(12)
        .mouMaterialBackground(.thinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private func sectionErrorView(_ message: String) -> some View {
        ErrorStateView(message: message) {
            Task { await load() }
        }
        .frame(minHeight: 300)
    }

    // MARK: - Loading

    private func load() async {
        loadGeneration &+= 1
        let generation = loadGeneration
        guard let lx = platform.lxPlatform,
              OfficialCollectionsService.hasOfficialAccount(lx) else {
            loadState = .loaded
            return
        }
        guard OfficialCollectionsService.isLoggedIn(lx) else {
            collections = OfficialCollectionsService.Collections()
            loadState = .notLoggedIn
            return
        }
        loadState = .loading
        do {
            let loaded = try await OfficialCollectionsService.loadCollections(platform: lx)
            guard generation == loadGeneration, !Task.isCancelled else { return }
            collections = loaded
            loadState = .loaded
        } catch is CancellationError {
            // Page exit / platform switch cancelled this load; the
            // newer load (or the next appearance) owns the state.
            return
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            loadState = .failed(error.localizedDescription)
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch loadState {
        case .loading where collections.albums.isEmpty && collections.artists.isEmpty && collections.playlists.isEmpty:
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 300)
        case .notLoggedIn:
            notLoggedInState
        case .failed(let message):
            ErrorStateView(message: message) {
                Task { await load() }
            }
            .frame(minHeight: 300)
        case .idle, .loading, .loaded:
            switch tab {
            case .albums: albumsContent
            case .artists: artistsContent
            case .saved: savedContent
            }
        }
    }

    private var notLoggedInState: some View {
        VStack(spacing: 14) {
            EmptyStateView(icon: "person.crop.circle.badge.xmark",
                           title: "还没有登录\(platform.displayName)")
            NavigationLink(value: Destination.accountSync) {
                Text("去登录")
                    .font(.system(size: 15, weight: .semibold))
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
                    .background(Theme.accent, in: Capsule())
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, minHeight: 300)
    }

    // MARK: Albums

    @ViewBuilder
    private var albumsContent: some View {
        if platform == .kg {
            EmptyStateView(icon: "square.stack", title: "酷狗官方未提供收藏专辑列表")
                .frame(minHeight: 300)
        } else if let lx = platform.lxPlatform, OfficialCollectionsService.hasOfficialAccount(lx) {
            if let albumError = collections.albumError, collections.albums.isEmpty {
                sectionErrorView(albumError)
            } else if collections.albums.isEmpty {
                EmptyStateView(icon: "square.stack", title: "还没有收藏专辑")
                    .frame(minHeight: 300)
            } else {
                CardGrid {
                    ForEach(collections.albums) { album in
                        NavigationLink(value: albumDestination(album)) {
                            CoverCardBody(
                                coverURL: album.coverURL?.resizedImageURL(384),
                                title: album.name,
                                subtitle: album.artistName
                            )
                        }
                        .buttonStyle(.interactiveCard)
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        } else {
            localAlbumsContent
        }
    }

    private func albumDestination(_ album: OfficialCollectionsService.AlbumItem) -> Destination {
        if album.source == .wy, let id = Int(album.id) {
            return .album(id)
        }
        return .lxAlbum(source: album.source, id: album.id, name: album.name,
                        artistName: album.artistName, coverURL: album.coverURL)
    }

    @ViewBuilder
    private var localAlbumsContent: some View {
        let albums = localItems(kind: .album)
        if albums.isEmpty {
            EmptyStateView(icon: "square.stack", title: "还没有收藏专辑")
                .frame(minHeight: 300)
        } else {
            CardGrid {
                ForEach(albums) { item in
                    if let destination = destination(for: item) {
                        NavigationLink(value: destination) {
                            CoverCardBody(
                                coverURL: item.coverURL?.resizedImageURL(384),
                                title: item.name,
                                subtitle: item.subtitle ?? ""
                            )
                        }
                        .buttonStyle(.interactiveCard)
                    }
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    // MARK: Artists

    @ViewBuilder
    private var artistsContent: some View {
        if let lx = platform.lxPlatform, OfficialCollectionsService.hasOfficialAccount(lx) {
            if let artistError = collections.artistError, collections.artists.isEmpty {
                sectionErrorView(artistError)
            } else if collections.artists.isEmpty {
                EmptyStateView(icon: "music.microphone", title: "还没有关注歌手")
                    .frame(minHeight: 300)
            } else {
                CardGrid(minWidth: 140) {
                    ForEach(collections.artists) { artist in
                        NavigationLink(value: artistDestination(artist)) {
                            artistCell(name: artist.name, avatarURL: artist.avatarURL)
                        }
                        .buttonStyle(.interactiveCard)
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        } else {
            let artists = localItems(kind: .artist)
            if artists.isEmpty {
                EmptyStateView(icon: "music.microphone", title: "还没有关注歌手")
                    .frame(minHeight: 300)
            } else {
                CardGrid(minWidth: 140) {
                    ForEach(artists) { item in
                        if let destination = destination(for: item) {
                            NavigationLink(value: destination) {
                                artistCell(name: item.name, avatarURL: item.coverURL)
                            }
                            .buttonStyle(.interactiveCard)
                        }
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
    }

    private func artistDestination(_ artist: OfficialCollectionsService.ArtistItem) -> Destination {
        if artist.source == .wy, let id = Int(artist.id) {
            return .artist(id)
        }
        return .lxArtist(source: artist.source, name: artist.name,
                         avatarURL: artist.avatarURL, artistID: artist.id)
    }

    private func artistCell(name: String, avatarURL: String?) -> some View {
        VStack(spacing: 10) {
            CachedAsyncImage(url: avatarURL?.resizedImageURL(256))
                .frame(width: 128, height: 128)
                .clipShape(Circle())
            Text(name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(width: 140)
        .contentShape(Rectangle())
    }

    // MARK: Saved playlists

    @ViewBuilder
    private var savedContent: some View {
        if let lx = platform.lxPlatform, OfficialCollectionsService.hasOfficialAccount(lx) {
            if let playlistError = collections.playlistError, collections.playlists.isEmpty {
                sectionErrorView(playlistError)
            } else if collections.playlists.isEmpty {
                EmptyStateView(icon: "heart", title: "还没有收藏歌单")
                    .frame(minHeight: 300)
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(collections.playlists) { playlist in
                        playlistLink(playlist)
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        } else {
            localSavedContent
        }
    }

    @ViewBuilder
    private func playlistLink(_ playlist: OfficialCollectionsService.PlaylistItem) -> some View {
        if let gid = playlist.cloudGID {
            NavigationLink {
                AccountPlaylistTracksView(
                    title: playlist.name,
                    coverURL: playlist.coverURL?.resizedImageURL(512),
                    platformName: "酷狗音乐",
                    cacheKey: "kg|\(PlaylistAccountFingerprint.cookie(platform: .kg, cookie: KugouSessionStore.shared.cookie))|\(gid)",
                    progressiveLoad: { publish in
                        guard let cookie = await KugouSessionStore.shared.cookieWithDevice()
                                ?? KugouSessionStore.shared.cookie else {
                            throw OfficialCollectionsService.ServiceError.message("请先登录酷狗音乐")
                        }
                        let rows = try await KugouAPI.shared.cloudPlaylistSongs(
                            id: gid, cookie: cookie
                        ) { accumulated in
                            let batch = accumulated.compactMap { AccountPlaylistsView.kugouTrack($0) }
                            Task { @MainActor in publish(batch) }
                        }
                        return rows.compactMap { AccountPlaylistsView.kugouTrack($0) }
                    }
                ) {
                    guard let cookie = await KugouSessionStore.shared.cookieWithDevice()
                            ?? KugouSessionStore.shared.cookie else {
                        throw OfficialCollectionsService.ServiceError.message("请先登录酷狗音乐")
                    }
                    let rows = try await KugouAPI.shared.cloudPlaylistSongs(id: gid, cookie: cookie)
                    return rows.compactMap { AccountPlaylistsView.kugouTrack($0) }
                }
            } label: {
                playlistRow(playlist)
            }
            .buttonStyle(.plain)
        } else {
            NavigationLink(value: playlistDestination(playlist)) {
                playlistRow(playlist)
            }
            .buttonStyle(.plain)
        }
    }

    private func playlistDestination(_ playlist: OfficialCollectionsService.PlaylistItem) -> Destination {
        if playlist.source == .wy, let id = Int(playlist.id) {
            return .playlist(id)
        }
        return .lxPlaylist(source: playlist.source, id: playlist.id)
    }

    private func playlistRow(_ playlist: OfficialCollectionsService.PlaylistItem) -> some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(160))
                .frame(width: 62, height: 62)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text(playlist.name)
                    .font(.body.weight(.semibold))
                    .lineLimit(2)
                Text(playlist.trackCount > 0 ? "\(playlist.trackCount) 首 · \(playlist.source.displayName)" : playlist.source.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.bold))
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .mouMaterialBackground(.thinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .contentShape(Rectangle())
    }

    // MARK: Local platform content

    /// Local bookmarks for the selected platform (all sources on 本地）.
    private func localItems(kind: FavoriteCollectionKind) -> [FavoriteCollection] {
        let items = favorites.collections(kind: kind)
        guard let lx = platform.lxPlatform else { return items }
        return items.filter { $0.source == lx.rawValue }
    }

    private var localTracks: [Track] {
        guard let lx = platform.lxPlatform else { return favorites.tracks }
        return favorites.tracks.filter { ($0.source ?? "") == lx.rawValue }
    }

    @ViewBuilder
    private var localSavedContent: some View {
        let playlists = localItems(kind: .playlist)
        let albums = localItems(kind: .album)
        if localTracks.isEmpty && playlists.isEmpty && albums.isEmpty {
            EmptyStateView(icon: "heart", title: "还没有收藏内容")
                .frame(minHeight: 300)
        } else {
            VStack(alignment: .leading, spacing: 20) {
                if !localTracks.isEmpty {
                    Text("红心歌曲")
                        .font(.title3.weight(.bold))
                        .padding(.horizontal, Theme.Layout.contentInset)

                    TrackListView(
                        tracks: localTracks,
                        source: .none,
                        context: .recents
                    )
                    .padding(.horizontal, Theme.Layout.contentInset - 10)
                }

                let saved = playlists + albums
                if !saved.isEmpty {
                    Text("收藏的歌单与专辑")
                        .font(.title3.weight(.bold))
                        .padding(.horizontal, Theme.Layout.contentInset)

                    LazyVStack(spacing: 10) {
                        ForEach(saved) { item in
                            if let destination = destination(for: item) {
                                NavigationLink(value: destination) {
                                    savedCollectionRow(item)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
            }
        }
    }

    private func savedCollectionRow(_ item: FavoriteCollection) -> some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: item.coverURL?.resizedImageURL(160))
                .frame(width: 62, height: 62)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text(item.name)
                    .font(.body.weight(.semibold))
                    .lineLimit(2)
                Text([item.kind.displayName, item.subtitle, sourceName(item.source)]
                    .compactMap { $0 }
                    .joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.bold))
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .mouMaterialBackground(.thinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .contentShape(Rectangle())
    }

    private func sourceName(_ source: String) -> String? {
        guard let platform = LXCatalogPlatform(rawValue: source) else {
            return source == "wy" ? "网易云" : nil
        }
        return platform.displayName
    }

    private func destination(for item: FavoriteCollection) -> Destination? {
        switch item.kind {
        case .playlist:
            if item.source == "wy", let id = Int(item.providerID) {
                return .playlist(id)
            }
            guard let source = LXCatalogPlatform(rawValue: item.source) else { return nil }
            return .lxPlaylist(source: source, id: item.providerID)
        case .album:
            if item.source == "wy", let id = Int(item.providerID) {
                return .album(id)
            }
            guard let source = LXCatalogPlatform(rawValue: item.source) else { return nil }
            let parts = item.subtitle?.split(separator: "|", maxSplits: 1).map(String.init) ?? []
            let artist = parts.first ?? item.subtitle ?? ""
            let id = item.providerID.hasPrefix("name:") ? nil : item.providerID
            return .lxAlbum(source: source, id: id, name: item.name,
                            artistName: artist, coverURL: item.coverURL)
        case .artist:
            if item.source == "wy", let id = Int(item.providerID) {
                return .artist(id)
            }
            guard let source = LXCatalogPlatform(rawValue: item.source) else { return nil }
            let artistID = item.providerID.hasPrefix("name:") ? nil : item.providerID
            return .lxArtist(source: source, name: item.name,
                             avatarURL: item.coverURL, artistID: artistID)
        }
    }
}
