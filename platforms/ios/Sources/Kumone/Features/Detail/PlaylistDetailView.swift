import SwiftUI

@MainActor
final class PlaylistDetailViewModel: ObservableObject {
    let playlistID: Int
    @Published var detail: PlaylistDetail?
    @Published var tracks: [Track] = []
    @Published var privileges: [Int: TrackPrivilege] = [:]
    @Published var isLoading = true
    @Published var isLoadingMore = false
    @Published var errorMessage: String?
    @Published var filter = ""

    init(playlistID: Int) {
        self.playlistID = playlistID
    }

    var filteredTracks: [Track] {
        let query = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return tracks }
        return tracks.filter {
            $0.name.lowercased().contains(query)
                || $0.artistNames.lowercased().contains(query)
                || $0.album.name.lowercased().contains(query)
        }
    }

    func load() async {
        isLoading = tracks.isEmpty
        errorMessage = nil
        do {
            let response = try await NeteaseAPI.playlistDetail(id: playlistID)
            detail = response.playlist
            tracks = response.playlist.tracks
            merge(privileges: response.privileges)
            isLoading = false
            await loadRemainingTracks()
        } catch {
            isLoading = false
            if tracks.isEmpty { errorMessage = error.localizedDescription }
        }
    }

    private func loadRemainingTracks() async {
        guard let detail, tracks.count < detail.trackIds.count else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let remaining = detail.trackIds.map(\.id).dropFirst(tracks.count)
        for chunk in stride(from: 0, to: remaining.count, by: 500)
            .map({ Array(remaining.dropFirst($0).prefix(500)) }) {
            guard let response = try? await NeteaseAPI.songDetails(ids: chunk) else { break }
            tracks += response.songs
            merge(privileges: response.privileges)
        }
    }

    private func merge(privileges list: [TrackPrivilege]?) {
        for privilege in list ?? [] {
            privileges[privilege.id] = privilege
        }
    }

    func remove(_ track: Track) {
        tracks.removeAll { $0.id == track.id }
    }
}

struct PlaylistDetailView: View {
    let playlistID: Int
    var isLikedList = false

    @StateObject private var model: PlaylistDetailViewModel
    @StateObject private var favorites = FavoritesStore.shared
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var showFullDescription = false
    @State private var isUpdatingSubscription = false
    @State private var previewImage: PreviewImage?
    @State private var headerHeight: CGFloat = 480
    @State private var pageWidth: CGFloat = 0

    init(playlistID: Int, isLikedList: Bool = false) {
        self.playlistID = playlistID
        self.isLikedList = isLikedList
        _model = StateObject(wrappedValue: PlaylistDetailViewModel(playlistID: playlistID))
    }

    private var isOwnPlaylist: Bool {
        model.detail?.creator?.userId == account.profile?.userId
    }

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
            VStack(alignment: .leading, spacing: isCompact ? 16 : 20) {
                if let detail = model.detail {
                    Group {
                        if isCompact {
                            compactHeader(detail)
                        } else {
                            regularHeader(detail)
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

                    VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Image(systemName: "music.note.list")
                            .foregroundStyle(Theme.accent)
                        Text("歌曲")
                            .font(.headline)
                        Text("\(model.filteredTracks.count)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, isCompact ? 20 : Theme.Layout.contentInset)
                    .padding(.top, 8)

                    TrackListView(
                        tracks: model.filteredTracks,
                        privileges: model.privileges,
                        source: .playlist(playlistID),
                        context: model.detail.map { .playlist(id: playlistID, name: $0.name) },
                        removableFromPlaylistID: isOwnPlaylist ? playlistID : nil,
                        onRemoved: { model.remove($0) }
                    )
                    .padding(.horizontal, isCompact ? 6 : Theme.Layout.contentInset - 10)
                    }
                    .padding(.top, isCompact ? 14 : 0)
                    .padding(.bottom, 10)
                    .detailContentCard()
                    .padding(.horizontal, 12)

                    if model.isLoadingMore {
                        HStack {
                            Spacer()
                            ProgressView().controlSize(.small)
                            Spacer()
                        }
                        .padding(.vertical, 12)
                    }
                } else if model.isLoading {
                    loadingHeader
                } else if let message = model.errorMessage {
                    ErrorStateView(message: message) {
                        Task { await model.load() }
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
                    url: model.detail?.coverImgUrl?.resizedImageURL(512),
                    headerHeight: headerHeight,
                    viewportHeight: geometry.size.height,
                    topInset: geometry.safeAreaInsets.top
                )
                .onAppear { pageWidth = geometry.size.width }
                .onChange(of: geometry.size.width) { pageWidth = $0 }
            }
        }
        #if os(macOS)
        .navigationTitle(model.detail?.name ?? String(localized: "歌单"))
        #else
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: playlistID) {
            await model.load()
        }
        #if os(iOS)
        .fullScreenCover(item: $previewImage) { image in
            ImagePreviewViewer(image: image)
        }
        #endif
    }

    // MARK: - Compact (Mobile) Header

    private func compactHeader(_ detail: PlaylistDetail) -> some View {
        VStack(spacing: 14) {
            DetailRecordWall(
                coverURL: detail.coverImgUrl?.resizedImageURL(512),
                artworkURLs: DetailRecordWall.artworkURLs(model.tracks.map { $0.album.picUrl }),
                onOpenCover: { openCover(detail) }
            )
            .padding(.top, 4)

            VStack(spacing: 7) {
                Text(isLikedList ? String(localized: "我喜欢的音乐") : detail.name)
                    .font(.system(size: 23, weight: .bold))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)

                if let creator = detail.creator, !isLikedList {
                    HStack(spacing: 6) {
                        CachedAsyncImage(url: creator.avatarUrl?.resizedImageURL(48), animated: false)
                            .frame(width: 18, height: 18)
                            .clipShape(Circle())
                        Text(creator.nickname)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                    }
                }

                Text("\(detail.trackCount) 首 · \(Formatters.playCount(detail.playCount)) 次播放")
                    .font(.system(size: 11.5))
                    .foregroundColor(.white.opacity(0.72))
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)

            if let description = detail.description, !description.isEmpty {
                Button {
                    showFullDescription = true
                } label: {
                    HStack(spacing: 4) {
                        Text(description.replacingOccurrences(of: "\n", with: " "))
                            .font(.system(size: 11.5))
                            .foregroundColor(.white.opacity(0.68))
                            .lineLimit(2)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9))
                            .foregroundColor(.white.opacity(0.45))
                    }
                    .multilineTextAlignment(.center)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 28)
                .sheet(isPresented: $showFullDescription) {
                    NavigationView {
                        ScrollView {
                            Text(description)
                                .font(.system(size: 14))
                                .padding(20)
                        }
                        .navigationTitle("歌单简介")
                        #if os(iOS)
                        .navigationBarTitleDisplayMode(.inline)
                        #endif
                        .toolbar {
                            ToolbarItem(placement: .primaryAction) {
                                Button("完成") { showFullDescription = false }
                            }
                        }
                    }
                }
            }

            HStack(spacing: 16) {
                Button {
                    player.play(tracks: playable.shuffled(), source: .playlist(playlistID),
                                context: model.detail.map { .playlist(id: playlistID, name: $0.name) })
                } label: {
                    Image(systemName: "shuffle")
                        .detailCircleSurface()
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("随机播放")

                Button {
                    player.play(tracks: playable, source: .playlist(playlistID),
                                context: model.detail.map { .playlist(id: playlistID, name: $0.name) })
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "play.fill")
                        Text("播放")
                    }
                    .detailPlayPill()
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("播放全部 \(playable.count) 首")

                favoriteButton(detail, compact: true)
            }
            .frame(maxWidth: 430)
            .padding(.horizontal, 20)
            .padding(.top, 2)

            if isLikedList {
                Button {
                    startHeartbeat()
                } label: {
                    Label("心动模式", systemImage: "heart.circle")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 32)
                        .background(Color.white.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.pressable)
            } else if !isOwnPlaylist, account.isLoggedIn {
                Button {
                    toggleSubscribe(detail)
                } label: {
                    Label(detail.subscribed ? "已订阅" : "订阅歌单",
                          systemImage: detail.subscribed ? "checkmark" : "plus")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 32)
                        .background(Color.white.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.pressable)
                .disabled(isUpdatingSubscription)
                .accessibilityLabel(detail.subscribed ? "取消网易云订阅" : "订阅到网易云")
            }
        }
        .padding(.bottom, 24)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private func openCover(_ detail: PlaylistDetail) {
        guard let url = detail.coverImgUrl?.resizedImageURL(1024) else { return }
        previewImage = PreviewImage(url: url, title: detail.name)
    }

    private func regularHeader(_ detail: PlaylistDetail) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            DetailRecordWall(
                coverURL: detail.coverImgUrl?.resizedImageURL(512),
                artworkURLs: DetailRecordWall.artworkURLs(model.tracks.map { $0.album.picUrl }),
                onOpenCover: { openCover(detail) }
            )

            VStack(alignment: .leading, spacing: 8) {
                Text(isLikedList ? String(localized: "我喜欢的音乐") : String(localized: "歌单"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Text(detail.name)
                    .font(.title.weight(.bold))
                    .lineLimit(2)

                if let creator = detail.creator {
                    HStack(spacing: 6) {
                        CachedAsyncImage(url: creator.avatarUrl?.resizedImageURL(48), animated: false)
                            .frame(width: 18, height: 18)
                            .clipShape(Circle())
                        Text(creator.nickname)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }

                Text("\(detail.trackCount) 首 · \(Formatters.playCount(detail.playCount)) 次播放 · 更新于 \(Formatters.date(fromMS: detail.updateTime))")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)

                if let description = detail.description, !description.isEmpty {
                    Button {
                        showFullDescription = true
                    } label: {
                        Text(description.replacingOccurrences(of: "\n", with: " "))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showFullDescription, arrowEdge: .bottom) {
                        ScrollView {
                            Text(description)
                                .font(.system(size: 13))
                                .padding(16)
                                .frame(width: 380, alignment: .leading)
                        }
                        .frame(maxHeight: 400)
                    }
                }

                Spacer(minLength: 4)

                actionRow(detail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(24)
        .padding(.bottom, 24)
    }

    private func actionRow(_ detail: PlaylistDetail) -> some View {
        HStack(spacing: 10) {
            Button {
                player.play(tracks: playable.shuffled(), source: .playlist(playlistID),
                            context: .playlist(id: playlistID, name: detail.name))
            } label: {
                Image(systemName: "shuffle")
                    .detailCircleSurface(size: 40)
            }
            .buttonStyle(.pressable)
            .accessibilityLabel("随机播放")

            Button {
                player.play(tracks: playable, source: .playlist(playlistID),
                            context: .playlist(id: playlistID, name: detail.name))
            } label: {
                Label("播放", systemImage: "play.fill")
                    .detailPlayPill(expanded: false)
            }
            .buttonStyle(.pressable)
            .accessibilityLabel("播放全部 \(playable.count) 首")

            favoriteButton(detail)

            if isLikedList {
                Button {
                    startHeartbeat()
                } label: {
                    Label("心动模式", systemImage: "heart.circle")
                        .font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.primary.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.pressable)
            } else if !isOwnPlaylist, account.isLoggedIn {
                Button {
                    toggleSubscribe(detail)
                } label: {
                    Label(detail.subscribed ? String(localized: "已订阅网易云") : String(localized: "订阅到网易云"),
                          systemImage: detail.subscribed ? "checkmark" : "plus")
                        .font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.primary.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.pressable)
                .disabled(isUpdatingSubscription)
            }

            Spacer()

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField("搜索歌单内歌曲", text: $model.filter)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .frame(width: 130)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.primary.opacity(0.05), in: Capsule())
        }
    }

    private var playable: [Track] {
        if SettingsManager.shared.enableUnblock { return model.tracks }
        return model.tracks.filter {
            $0.playability(privilege: model.privileges[$0.id],
                           isLoggedIn: account.isLoggedIn,
                           vipType: account.vipType) == .playable
        }
    }

    private func favoriteButton(_ detail: PlaylistDetail, compact: Bool = false) -> some View {
        Button {
            let added = favorites.toggle(
                kind: .playlist,
                source: "wy",
                providerID: String(detail.id),
                name: detail.name,
                coverURL: detail.coverImgUrl,
                subtitle: detail.creator?.nickname
            )
            ToastCenter.shared.show(added ? "已收藏歌单到本地" : "已取消本地歌单收藏")
        } label: {
            if compact {
                Image(systemName: favorites.contains(kind: .playlist, source: "wy", providerID: String(detail.id))
                      ? "star.fill" : "star")
                    .detailCircleSurface()
            } else {
                Label(favorites.contains(kind: .playlist, source: "wy", providerID: String(detail.id))
                      ? "已收藏到本地" : "收藏到本地",
                      systemImage: favorites.contains(kind: .playlist, source: "wy", providerID: String(detail.id))
                      ? "star.fill" : "star")
                    .detailCapsuleSurface()
            }
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(favorites.contains(kind: .playlist, source: "wy", providerID: String(detail.id))
                            ? "取消本地歌单收藏" : "收藏歌单到本地")
    }

    private func startHeartbeat() {
        Task {
            guard let seed = playable.randomElement() else { return }
            do {
                let tracks = try await NeteaseAPI.intelligenceList(songID: seed.id, playlistID: playlistID)
                guard !tracks.isEmpty else {
                    ToastCenter.shared.show(String(localized: "心动模式暂时不可用"))
                    return
                }
                player.play(tracks: tracks, source: .playlist(playlistID), context: .heartbeat)
                ToastCenter.shared.show(String(localized: "已开启心动模式"))
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func toggleSubscribe(_ detail: PlaylistDetail) {
        guard account.isLoggedIn, !isUpdatingSubscription else { return }
        let targetSubscribed = !detail.subscribed
        isUpdatingSubscription = true
        Task { @MainActor in
            defer { isUpdatingSubscription = false }
            do {
                try await NeteaseAPI.subscribePlaylist(id: detail.id, subscribe: targetSubscribed)
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
                return
            }
            model.detail?.subscribed = targetSubscribed
            ToastCenter.shared.show(targetSubscribed ? "已订阅到网易云" : "已取消网易云订阅")
            await account.refreshLibrary()
        }
    }

    private var loadingHeader: some View {
        HStack(spacing: 24) {
            RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                .fill(.primary.opacity(0.05))
                .frame(width: isCompact ? 120 : 200, height: isCompact ? 120 : 200)
            VStack(alignment: .leading, spacing: 10) {
                RoundedRectangle(cornerRadius: 4).fill(.primary.opacity(0.08)).frame(width: 80, height: 14)
                RoundedRectangle(cornerRadius: 6).fill(.primary.opacity(0.1)).frame(width: 220, height: 24)
                RoundedRectangle(cornerRadius: 4).fill(.primary.opacity(0.06)).frame(width: 140, height: 12)
            }
            Spacer()
        }
        .padding(.horizontal, isCompact ? 16 : Theme.Layout.contentInset)
        .padding(.top, 16)
    }
}

struct DetailRecordWall: View {
    let coverURL: URL?
    let artworkURLs: [URL]
    var onOpenCover: (() -> Void)? = nil

    static func artworkURLs(_ values: [String?]) -> [URL] {
        var seen = Set<String>()
        return values.compactMap { value -> URL? in
            guard let value, !value.isEmpty, seen.insert(value).inserted else { return nil }
            return value.resizedImageURL(512)
        }.prefix(4).map { $0 }
    }

    private var sideURLs: [URL] {
        Array(artworkURLs.filter { $0 != coverURL }.prefix(2))
    }

    var body: some View {
        GeometryReader { geometry in
            let mainSize = min(208, max(186, min(geometry.size.width, 430) * 0.5))
            ZStack {
                ForEach(Array(sideURLs.enumerated()), id: \.offset) { index, url in
                    sideCover(url, index: index, size: mainSize)
                }
                mainCover(size: mainSize)
            }
            .frame(width: geometry.size.width, height: 262)
        }
        .frame(height: 262)
        .frame(maxWidth: 480)
    }

    private func sideCover(_ url: URL, index: Int, size: CGFloat) -> some View {
        let direction: CGFloat = index == 0 ? -1 : 1
        let sideSize = size * 0.74
        return CachedAsyncImage(url: url, animated: false)
            .frame(width: sideSize, height: sideSize)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.16), lineWidth: 0.8))
            .shadow(color: .black.opacity(0.32), radius: 12, y: 10)
            .rotationEffect(.degrees(index == 0 ? -10 : 12))
            .offset(x: direction * size * 0.43, y: 15)
            .zIndex(1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func mainCover(size: CGFloat) -> some View {
        Group {
            if let onOpenCover {
                Button(action: onOpenCover) {
                    cover(size: size)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看封面")
            } else {
                cover(size: size)
            }
        }
        .zIndex(2)
    }

    private func cover(size: CGFloat) -> some View {
        CachedAsyncImage(url: coverURL ?? artworkURLs.first)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(.white.opacity(0.28), lineWidth: 1))
            .shadow(color: .black.opacity(0.42), radius: 22, y: 16)
    }
}

struct DetailHeaderHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 480

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

struct DetailArtworkBackground: View {
    let url: URL?
    let headerHeight: CGFloat
    let viewportHeight: CGFloat
    let topInset: CGFloat

    @State private var colors: ArtworkColors = .fallback

    /// 与 Moumusic 播放页的封面背景同一套做法：封面取主色/辅色，
    /// 铺满整屏的对角渐变 + 左上柔光 + 底部压暗，不再用固定 430pt
    /// 的模糊图拼接页面背景（那会在下滑时露出明显接缝）。
    var body: some View {
        ZStack {
            LinearGradient(colors: [colors.primary, colors.secondary],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [.white.opacity(0.12), .clear],
                           center: .topLeading, startRadius: 0, endRadius: 700)
            LinearGradient(stops: [
                .init(color: .black.opacity(0.22), location: 0),
                .init(color: .clear, location: 0.45),
                .init(color: .black.opacity(0.28), location: 1)
            ], startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.5), value: colors)
        .task(id: url) {
            colors = .fallback
            guard let url, let image = await ImageCache.shared.image(for: url),
                  !Task.isCancelled else { return }
            let palette = ArtworkPalette.extract(from: image, cacheKey: url.absoluteString)
            withAnimation(.easeInOut(duration: 0.5)) { colors = palette }
        }
    }
}

extension View {
    func detailCircleSurface(size: CGFloat = 46) -> some View {
        self
            .font(.system(size: 19, weight: .semibold))
            .foregroundColor(.white)
            .frame(width: size, height: size)
            .background(Color.white.opacity(0.16), in: Circle())
            .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
            .contentShape(Circle())
    }

    func detailPlayPill(expanded: Bool = true) -> some View {
        self
            .font(.system(size: 15, weight: .bold))
            .foregroundColor(.black)
            .padding(.horizontal, 24)
            .frame(maxWidth: expanded ? .infinity : nil)
            .frame(minHeight: 48)
            .background(Color.white, in: Capsule())
            .shadow(color: .black.opacity(0.18), radius: 10, y: 5)
    }

    func detailCapsuleSurface() -> some View {
        self
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 20)
            .frame(minHeight: 44)
            .background(Color.white.opacity(0.15), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.13), lineWidth: 0.8))
    }

    func detailContentCard() -> some View {
        self
            .background(.ultraThinMaterial,
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8)
            }
    }
}
