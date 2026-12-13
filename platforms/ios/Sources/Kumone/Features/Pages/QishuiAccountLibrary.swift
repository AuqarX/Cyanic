#if os(iOS)
import SwiftUI

/// 汽水账号在「我的」页的收藏内容：最近播放、收藏专辑与收藏歌手。
/// 账号歌单改由平台分区（PlatformPlaylistSection）呈现，这里不再重复列歌单。
/// 车机协议里账号歌单来自 `/me/playlist/`（自建）与 `/me/collection/mixed/`（收藏）。
struct QishuiAccountLibrary: View {
    @ObservedObject private var session = QishuiSessionStore.shared
    @State private var playlists: [QishuiCatalogService.PlaylistSummary] = []
    @State private var recentTracks: [Track] = []
    @State private var albums: [QishuiCatalogService.AlbumSummary] = []
    @State private var artists: [QishuiCatalogService.ArtistSummary] = []
    @State private var isLoading = false
    @State private var errorMessage: String?

    private var owned: [QishuiCatalogService.PlaylistSummary] {
        playlists.filter { $0.isOwned && !$0.isLiked }
    }

    private var collected: [QishuiCatalogService.PlaylistSummary] {
        playlists.filter { !$0.isOwned }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Text("汽水收藏")
                    .font(.headline.weight(.semibold))
                Spacer(minLength: 0)
                if isLoading { ProgressView().controlSize(.small) }
            }

            if !session.isLoggedIn {
                Text("登录汽水音乐后，这里会显示最近播放、收藏专辑和收藏歌手。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if isLoading && playlists.isEmpty && recentTracks.isEmpty && albums.isEmpty && artists.isEmpty {
                Text("正在读取汽水账号…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if playlists.isEmpty && recentTracks.isEmpty && albums.isEmpty && artists.isEmpty {
                Text(errorMessage ?? "汽水账号暂时没有可显示的内容")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 12) {
                    if !recentTracks.isEmpty {
                        shortcutRow(title: "最近播放",
                                    subtitle: "\(recentTracks.count) 首",
                                    cover: recentTracks.first?.album.picUrl,
                                    systemImage: "clock.fill",
                                    tint: .orange) {
                            AccountPlaylistTracksView(title: "最近播放", platformName: "汽水音乐") {
                                () async throws -> [Track] in recentTracks
                            }
                        }
                    }
                }

                if !albums.isEmpty {
                    albumGroup(Array(albums.prefix(10)))
                }
                if !artists.isEmpty {
                    artistGroup(Array(artists.prefix(20)))
                }
            }

            if let errorMessage, !(playlists.isEmpty && recentTracks.isEmpty) {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: session.sessionRevision) { await load() }
    }

    private func albumGroup(_ items: [QishuiCatalogService.AlbumSummary]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("收藏的专辑")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(items) { album in
                NavigationLink {
                    LXAlbumDetailView(source: .sd, albumID: album.id, albumName: album.name,
                                      artistName: album.artistName, coverURL: album.coverURL)
                } label: {
                    HStack(spacing: 12) {
                        CachedAsyncImage(url: album.coverURL?.resizedImageURL(160)) {
                            RoundedRectangle(cornerRadius: 8).fill(.secondary.opacity(0.18))
                        }
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(album.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                            Text(album.trackCount > 0 ? "\(album.trackCount) 首"
                                                      : (album.artistName.isEmpty ? "专辑" : album.artistName))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// 收藏歌手用头像格，比一行一行的列表更容易翻。
    private func artistGroup(_ items: [QishuiCatalogService.ArtistSummary]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("收藏的歌手")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 16) {
                    ForEach(items) { artist in
                        NavigationLink {
                            LXArtistDetailView(source: .sd, artistName: artist.name,
                                               avatarURL: artist.avatarURL, artistID: artist.id)
                        } label: {
                            VStack(spacing: 6) {
                                CachedAsyncImage(url: artist.avatarURL?.resizedImageURL(240)) {
                                    Circle().fill(.secondary.opacity(0.18))
                                        .overlay {
                                            Image(systemName: "person.fill")
                                                .foregroundStyle(.secondary)
                                        }
                                }
                                .frame(width: 64, height: 64)
                                .clipShape(Circle())
                                Text(artist.name)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .frame(width: 72)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func shortcutRow<Destination: View>(
        title: String, subtitle: String, cover: String?, systemImage: String, tint: Color,
        @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        NavigationLink {
            destination()
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    if let cover {
                        CachedAsyncImage(url: cover.resizedImageURL(160)) {
                            tint.opacity(0.18)
                        }
                    } else {
                        LinearGradient(colors: [tint.opacity(0.85), tint.opacity(0.5)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    }
                    Image(systemName: systemImage)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.22), radius: 3, y: 1)
                }
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func load() async {
        guard session.isLoggedIn, let credential = session.credential else {
            playlists = []
            recentTracks = []
            albums = []
            artists = []
            errorMessage = nil
            return
        }
        let started = Date()
        errorMessage = nil
        // 歌单列表与平台分区共用同一份缓存：先秒显，后台刷新，
        // 不再与分区各拉一遍 myPlaylists。
        let cache = PlatformPlaylistListCache.shared
        let account = PlaylistAccountFingerprint.qishui(userId: credential.userId)
        var playlistsFresh = false
        if let entry = cache.entry(platform: .sd, account: account) {
            playlists = entry.summaries.map {
                QishuiCatalogService.PlaylistSummary(
                    id: $0.id, ownerId: $0.ownerId, name: $0.name,
                    coverURL: $0.coverURL, trackCount: $0.trackCount,
                    author: nil, description: nil, isOwned: false, isLiked: $0.isLiked)
            }
            playlistsFresh = cache.isFresh(entry)
            PlaylistLoadTiming.log(
                category: "汽水", message: "账号歌单缓存命中",
                detail: "歌单数：\(entry.summaries.count) · 缓存耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms")
        }
        isLoading = playlists.isEmpty && recentTracks.isEmpty && albums.isEmpty && artists.isEmpty
        defer { isLoading = false }

        // 四组数据互不依赖：并行拉取并按完成顺序发布，先到先显，
        // 一组失败不拖住其他组。
        enum GroupResult: Sendable {
            case playlists([QishuiCatalogService.PlaylistSummary])
            case albums([QishuiCatalogService.AlbumSummary])
            case artists([QishuiCatalogService.ArtistSummary])
            case recent([Track])
            case playlistFailed(String)
        }
        await withTaskGroup(of: GroupResult.self) { group in
            if !playlistsFresh {
                group.addTask {
                    do {
                        let summaries = try await cache.load(platform: .sd, account: account) {
                            let lists = try await QishuiCatalogService.myPlaylists(credential: credential)
                            var seen = Set<String>()
                            return lists.filter { seen.insert($0.id).inserted }.map {
                                CachedPlaylistSummary(id: $0.id, name: $0.name,
                                                      coverURL: $0.coverURL, trackCount: $0.trackCount,
                                                      ownerId: $0.ownerId, isLiked: $0.isLiked)
                            }
                        }
                        return .playlists(summaries.map {
                            QishuiCatalogService.PlaylistSummary(
                                id: $0.id, ownerId: $0.ownerId, name: $0.name,
                                coverURL: $0.coverURL, trackCount: $0.trackCount,
                                author: nil, description: nil, isOwned: false, isLiked: $0.isLiked)
                        })
                    } catch {
                        return .playlistFailed(error.localizedDescription)
                    }
                }
            }
            group.addTask { .albums((try? await QishuiCatalogService.collectedAlbums(credential: credential)) ?? []) }
            group.addTask { .artists((try? await QishuiCatalogService.collectedArtists(credential: credential)) ?? []) }
            group.addTask { .recent((try? await QishuiCatalogService.recentPlayed(limit: 60, credential: credential)) ?? []) }

            for await result in group {
                switch result {
                case .playlists(let loaded):
                    playlists = loaded
                    PlaylistLoadTiming.log(
                        category: "汽水", message: "账号歌单已加载",
                        detail: "歌单数：\(loaded.count) · 网络耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms")
                case .albums(let loaded):
                    albums = loaded
                case .artists(let loaded):
                    artists = loaded
                case .recent(let loaded):
                    recentTracks = loaded
                case .playlistFailed(let message):
                    if playlists.isEmpty {
                        errorMessage = "歌单读取失败：\(message)"
                    }
                    DiagnosticLogStore.shared.append(level: .error, category: "汽水",
                                                     message: "账号歌单读取失败", detail: message)
                }
            }
        }
    }
}
#endif
