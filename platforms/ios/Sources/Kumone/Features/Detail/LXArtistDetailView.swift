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
                    guard !value.isEmpty, !target.isEmpty else { return value == target }
                    return value == target || value.contains(target) || target.contains(value)
                }
            }
            if !exactMatches.isEmpty {
                tracks = exactMatches
            } else {
                // QQ/KuGou sometimes return artist aliases or omit the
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
/// preview list). Follow syncs through the platform's official endpoint
/// where one exists （网易云/QQ/酷狗/汽水） and mirrors into the local
///收藏歌手 list; sources without an official follow endpoint stay
/// local-only with honest copy. Sections without LX data behind them
/// (latest-release/albums/similar) are dropped rather than faked.
struct LXArtistDetailView: View {
    let source: LXCatalogPlatform
    let artistName: String
    let avatarURL: String?
    /// 汽水收藏歌手带平台 ID；为空时退回按名字搜索。
    var artistID: String? = nil

    @StateObject private var model = LXArtistDetailViewModel()
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var favorites = FavoritesStore.shared
    @ObservedObject private var cloudFavorites = CloudFavoriteStore.shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dismiss) private var dismiss

    @State private var pageWidth: CGFloat = 0
    @State private var searchQuery = ""
    @State private var searchExpanded = false
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    /// 顶栏折叠进度（滚过封面区 0→1）：驱动渐隐顶栏背景与折叠标题。
    @State private var topBarCollapse: CGFloat = 0
    @State private var showInfo = false
    @State private var showAllSongs = false
    /// Official artist id resolved from tracks / catalogue search when the
    /// entry did not carry one.
    @State private var resolvedArtistID: String?
    /// Follow state shown by menu + hero; nil while the official state is
    /// still being read back.
    @State private var followState: Bool?
    @State private var followBusy = false
    /// Official biography (or honest basic-info fallback) for the
    /// info sheet; nil until the brief load finishes, during which
    /// the sheet shows the same basic-info fallback.
    @State private var artistBrief: String?

    private var effectiveArtistID: String? {
        if let artistID, !artistID.isEmpty { return artistID }
        return resolvedArtistID
    }

    private var hasOfficialFollow: Bool {
        OfficialCollectionsService.hasOfficialAccount(source)
    }

    private var localFollowKey: String {
        effectiveArtistID ?? "name:\(artistName)"
    }

    private var isFollowed: Bool {
        followState ?? favorites.contains(kind: .artist, source: source.rawValue,
                                          providerID: localFollowKey)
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

    /// 背景与 Hero 共用的歌手照片：入口头像优先，
    /// 没有时从歌曲的歌手图、再退到专辑封面里取，
    /// 保证所有平台入口的背景都跟着照片走。
    private var resolvedImageURL: URL? {
        if let avatarURL, !avatarURL.isEmpty {
            return avatarURL.resizedImageURL(1024)
        }
        let target = artistName.lowercased()
        for track in model.tracks {
            for artist in track.artists {
                let name = artist.name.lowercased()
                if name == target || name.contains(target) || target.contains(name),
                   let pic = artist.picUrl, !pic.isEmpty {
                    return pic.resizedImageURL(1024)
                }
            }
        }
        return model.tracks.first?.album.picUrl?.resizedImageURL(1024)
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
            // 内容层尊重安全区：只有背景（ArtistFusedBackground 内部
            // ignoresSafeArea）与滚动区帧（detailFullBleedScroll）
            // 延伸到屏幕边缘，顶栏与内容留在安全区内。
            ZStack(alignment: .top) {
                ArtistFusedBackground(imageURL: resolvedImageURL, isLight: $immersiveIsLight)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 26) {
                        hero(pageWidth: geometry.size.width)

                        if model.isLoading && !model.hasLoaded {
                            ProgressView()
                                .tint(.primary)
                                .frame(maxWidth: .infinity, minHeight: 280)
                        } else if let errorMessage = model.errorMessage, model.tracks.isEmpty {
                            ErrorStateView(message: errorMessage) {
                                Task { await model.load(source: source, artistName: artistName, artistID: artistID) }
                            }
                            .frame(minHeight: 280)
                        } else if model.tracks.isEmpty {
                            EmptyStateView(icon: "person.crop.circle", title: "该音源没有返回此歌手的歌曲")
                                .frame(minHeight: 280)
                        } else if isSearching && filteredTracks.isEmpty {
                            EmptyStateView(icon: "magnifyingglass", title: "没有找到相关内容")
                                .frame(minHeight: 260)
                        } else {
                            songsSection
                        }

                        PlayerClearanceSpacer()
                    }
                    // 内容宽度钉死为页面宽，任何子视图的固有尺寸
                    // 都不能把画布撑出屏幕。
                    .frame(width: geometry.size.width)
                    // 补偿滚动区顶部内容 inset，Hero 顶到屏幕最上沿。
                    .padding(.top, -scrollTopInset)
                    .padding(.bottom, Theme.Layout.contentInset)
                }
                .detailFullBleedScroll(topInset: $scrollTopInset)
                .detailTopBarCollapse(pageWidth: geometry.size.width, progress: $topBarCollapse)

                ArtistTopBar(
                    searchQuery: $searchQuery,
                    searchExpanded: $searchExpanded,
                    pageWidth: geometry.size.width,
                    title: artistName,
                    collapseProgress: topBarCollapse,
                    shareContent: OfficialShareLinkBuilder.artistContent(
                        platform: source,
                        id: effectiveArtistID ?? "",
                        name: artistName,
                        coverURL: avatarURL?.resizedImageURL(512)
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
        .task(id: "\(source.rawValue)-\(artistID ?? artistName)") {
            await model.load(source: source, artistName: artistName, artistID: artistID)
            await refreshFollowState()
            await loadBrief()
        }
        .sheet(isPresented: $showInfo) {
            ArtistInfoSheet(
                name: artistName,
                imageURL: resolvedImageURL,
                alias: source.displayName,
                detailLine: model.tracks.isEmpty ? nil : "\(model.tracks.count) 首歌曲",
                // 官方简介未到之前先给官方目录基本信息，
                // 不再显示「暂无艺人简介」。
                brief: artistBrief ?? LXCatalogService.basicArtistInfo(
                    source: source, name: artistName, tracks: model.tracks)
            )
        }
        .navigationDestination(isPresented: $showAllSongs) {
            ArtistAllSongsView(
                title: "歌曲排行",
                tracks: model.tracks,
                source: .none,
                backgroundURL: resolvedImageURL
            )
        }
    }

    // MARK: - Follow (official sync + local mirror)

    /// Resolves the official artist id when the entry did not carry
    /// one. Order: (1) the loaded tracks' artist refs — QQ mid /
    /// Kugou singerid / Qishui & NetEase ids now ride on the songs
    /// themselves; (2) the platform's official singer/song search
    /// (LXCatalogService.resolveArtistID, exact-name verified);
    /// (3) Qishui's collected-artist list as a last resort. Follow
    /// only proceeds when one route identifies the singer.
    private func resolveArtistIDIfNeeded() async {
        guard effectiveArtistID == nil else { return }
        if let id = LXCatalogService.artistID(fromTracks: model.tracks, name: artistName) {
            resolvedArtistID = id
            return
        }
        resolvedArtistID = await LXCatalogService.resolveArtistID(source: source, name: artistName)
        if resolvedArtistID == nil, source == .sd,
           let credential = QishuiSessionStore.shared.credential,
           let artists = try? await QishuiCatalogService.collectedArtists(credential: credential),
           let match = artists.first(where: { $0.name == artistName }) {
            resolvedArtistID = match.id
        }
    }

    /// Loads the official biography for the info sheet. Resolves
    /// the singer id first (same routes as follow), then asks the
    /// platform's official detail endpoint; the service falls back
    /// to official catalogue basic info when no biography exists.
    private func loadBrief() async {
        await resolveArtistIDIfNeeded()
        artistBrief = await LXCatalogService.artistBrief(
            source: source, name: artistName,
            artistID: effectiveArtistID, tracks: model.tracks)
    }

    /// Reads the official follow state back (official wins) and mirrors it
    /// into the local收藏歌手 list.
    private func refreshFollowState() async {
        await resolveArtistIDIfNeeded()
        guard hasOfficialFollow, OfficialCollectionsService.isLoggedIn(source),
              let id = effectiveArtistID else {
            followState = favorites.contains(kind: .artist, source: source.rawValue,
                                             providerID: localFollowKey)
            return
        }
        guard let state = await OfficialCollectionsService.artistFollowState(
            platform: source, artistID: id, name: artistName) else { return }
        followState = state
        OfficialCollectionsService.mirrorArtist(
            platform: source, artistID: id, name: artistName,
            avatarURL: resolvedImageURL?.absoluteString, followed: state)
        // Drop any stale name-keyed local entry from a logged-out session.
        favorites.setCollected(kind: .artist, source: source.rawValue,
                               providerID: "name:\(artistName)", name: artistName,
                               collected: false)
    }

    private func toggleFollow() {
        guard !followBusy else { return }
        if hasOfficialFollow && !OfficialCollectionsService.isLoggedIn(source) {
            ToastCenter.shared.show(String(localized: "登录后可关注歌手"))
            return
        }
        let target = !isFollowed
        followBusy = true
        Task {
            defer { followBusy = false }
            if hasOfficialFollow {
                await resolveArtistIDIfNeeded()
                guard let id = effectiveArtistID else {
                    ToastCenter.shared.show("未能识别该歌手在\(source.displayName)的账号")
                    return
                }
                do {
                    try await OfficialCollectionsService.setArtistFollowed(
                        platform: source, artistID: id, name: artistName,
                        avatarURL: resolvedImageURL?.absoluteString, followed: target)
                    followState = target
                    ToastCenter.shared.show(target ? "已关注歌手" : "已取消关注")
                } catch {
                    ToastCenter.shared.show(error.localizedDescription)
                }
            } else {
                favorites.setCollected(
                    kind: .artist, source: source.rawValue, providerID: localFollowKey,
                    name: artistName, coverURL: resolvedImageURL?.absoluteString,
                    subtitle: source.displayName, collected: target)
                followState = target
                let note = "\(source.displayName)暂无官方同步"
                ToastCenter.shared.show(target ? "已关注歌手到本地 · \(note)" : "已取消关注")
            }
        }
    }

    // MARK: - … menu (glass card items, all wired to real actions)

    private var menuItems: [ArtistMenuItem] {
        [
            ArtistMenuItem(
                id: "follow",
                title: isFollowed ? "取消关注" : "关注歌手",
                systemImage: isFollowed ? "star.fill" : "star",
                isEnabled: !followBusy
            ) {
                toggleFollow()
            },
            ArtistMenuItem(id: "info", title: "艺人简介", systemImage: "info.circle",
                           showsDividerBefore: true) {
                showInfo = true
            },
            ArtistMenuItem(
                id: "playHot",
                title: "播放热门歌曲",
                systemImage: "play.fill",
                showsDividerBefore: true
            ) {
                if model.tracks.isEmpty {
                    ToastCenter.shared.show(String(localized: "暂无热门歌曲"))
                } else {
                    player.play(tracks: model.tracks, source: .none)
                }
            },
            ArtistMenuItem(
                id: "shuffle",
                title: "随机播放",
                systemImage: "shuffle"
            ) {
                if model.tracks.isEmpty {
                    ToastCenter.shared.show(String(localized: "暂无热门歌曲"))
                } else {
                    player.play(tracks: model.tracks, source: .none,
                                startAtIndex: nil, shuffleOrder: true)
                }
            },
            ArtistMenuItem(
                id: "refresh",
                title: "刷新",
                systemImage: "arrow.clockwise",
                showsDividerBefore: true
            ) {
                if model.isLoading {
                    ToastCenter.shared.show(String(localized: "正在刷新"))
                } else {
                    Task {
                        artistBrief = nil
                        await model.load(source: source, artistName: artistName, artistID: artistID)
                        await refreshFollowState()
                        await loadBrief()
                    }
                }
            }
        ]
    }

    // MARK: - Hero / songs

    private func hero(pageWidth: CGFloat) -> some View {
        ArtistHeroView(
            imageURL: resolvedImageURL,
            width: isCompact ? pageWidth : min(920, max(0, pageWidth - Theme.Layout.contentInset * 2)),
            name: artistName,
            subtitle: source.displayName,
            detailLine: model.tracks.isEmpty ? nil : "\(model.tracks.count) 首歌曲",
            // 三圆钮居中：简介（i）、播放、收藏（星）。
            // 随机播放圆钮已删，随机播放保留在右上「…」菜单。
            buttons: [
                ArtistHeroButton(id: "info", systemImage: "info", accessibilityLabel: "艺人简介") {
                    showInfo = true
                },
                ArtistHeroButton(id: "play", systemImage: "play.fill", isProminent: true,
                                 isDisabled: model.tracks.isEmpty, accessibilityLabel: "播放热门歌曲") {
                    player.play(tracks: model.tracks, source: .none)
                },
                ArtistHeroButton(id: "follow", systemImage: isFollowed ? "star.fill" : "star",
                                 isDisabled: followBusy,
                                 accessibilityLabel: isFollowed ? "取消关注" : "关注歌手") {
                    toggleFollow()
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
                title: "歌曲排行",
                action: (!isSearching && model.tracks.count > 8) ? { showAllSongs = true } : nil
            )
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
                        // 队列恒为歌手完整曲目列表：页内搜索只是
                        // 视图过滤，点中过滤行按出现次序映射回
                        // 完整列表的对应位置。
                        let ordinal = tracks[0...index].filter {
                            $0.playbackKey == track.playbackKey
                        }.count
                        player.play(tracks: model.tracks,
                                    source: .none,
                                    startAtIndex: queueOccurrenceIndex(
                                        queue: model.tracks, key: track.playbackKey,
                                        ordinal: ordinal))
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
}
