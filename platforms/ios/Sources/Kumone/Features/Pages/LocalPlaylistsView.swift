import SwiftUI
import UniformTypeIdentifiers

/// Rotates an imported playlist through its own track covers and marks the source.
struct ImportedPlaylistCover: View {
    let playlist: LocalPlaylist
    var size: CGFloat = 68
    /// Shared 4 s phase (heat fix H05): all cells advance
    /// on the one CoverRotationClock timer instead of one
    /// sleep loop per cell.
    @State private var rotationClock = CoverRotationClock.shared
    @State private var rotationRetained = false

    private var covers: [URL] {
        var seen = Set<String>()
        var urls: [URL] = []
        for track in playlist.tracks {
            guard let raw = track.album.picUrl, seen.insert(raw).inserted,
                  let url = raw.resizedImageURL(160) else { continue }
            urls.append(url)
            if urls.count == 8 { break }
        }
        if urls.isEmpty, let fallback = playlist.coverURL?.resizedImageURL(160) {
            urls.append(fallback)
        }
        return urls
    }

    var body: some View {
        let index = covers.isEmpty ? 0 : rotationClock.phase % covers.count
        ZStack(alignment: .bottomTrailing) {
            CachedAsyncImage(url: covers.indices.contains(index) ? covers[index] : nil, animated: false)
                .frame(width: size, height: size)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
                .overlay {
                    if covers.isEmpty {
                        Image(systemName: "music.note.list")
                            .font(.title2)
                            .foregroundStyle(Theme.accent)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
            if let badge = Self.badge(for: playlist) {
                // 来源角标裸图标：不套圆底/描边圈，靠阴影在
                // 封面上保持可读。
                badgeView(badge)
                    .frame(width: 18, height: 18)
                    .padding(Theme.Spacing.xs)
            }
        }
        .frame(width: size, height: size)
        .onAppear {
            if covers.count > 1, !rotationRetained {
                rotationRetained = true
                rotationClock.retain()
            }
        }
        .onDisappear {
            if rotationRetained {
                rotationRetained = false
                rotationClock.release()
            }
        }
        .onChange(of: covers.count > 1) { _, rotates in
            // 封面数在屏上跨过 1 时同步 retain 配对。
            if rotates, !rotationRetained {
                rotationRetained = true
                rotationClock.retain()
            } else if !rotates, rotationRetained {
                rotationRetained = false
                rotationClock.release()
            }
        }
    }

    private enum Badge {
        case catalog(LXCatalogPlatform)
    }

    @ViewBuilder
    private func badgeView(_ badge: Badge) -> some View {
        switch badge {
        case .catalog(let platform):
            // 来源角标压在封面上：裸白色线条图标 + 阴影，
            // 不套圆形衬底，任意封面下靠阴影保持可读。
            PlatformGlyph(platform: platform, size: 13)
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.55), radius: 2, y: 0.5)
        }
    }

    private static func badge(for playlist: LocalPlaylist) -> Badge? {
        let raw = (playlist.remoteSource ?? playlist.sourceName ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let key = raw.lowercased()
        let aliases: [String: LXCatalogPlatform] = [
            "wy": .wy, "netease": .wy, "网易云": .wy, "网易云音乐": .wy,
            "tx": .tx, "qq": .tx, "qq音乐": .tx, "qq 音乐": .tx
        ]
        if let platform = aliases[key] ?? aliases[raw] { return .catalog(platform) }
        if let platform = LXCatalogPlatform.catalogueCases.first(where: {
            $0.displayName == raw || $0.rawValue == key
        }) {
            return .catalog(platform)
        }
        return nil
    }
}

/// 我喜欢的音乐: one tab per signed-in platform (网易云 / QQ 音乐) plus 本地. Every tab
/// re-fetches its platform's liked list when opened, so all platforms stay in sync automatically.
struct LikedSongsView: View {
    enum Source: String, CaseIterable, Identifiable {
        case netease = "网易云"
        case qq = "QQ 音乐"
        case qishui = "汽水音乐"
        case local = "本地"
        var id: String { rawValue }

        var lxPlatform: LXCatalogPlatform? {
            switch self {
            case .netease: return .wy
            case .qq: return .tx
            case .qishui: return .qs
            case .local: return nil
            }
        }
    }

    private enum FetchError: Error, Equatable {
        case notSignedIn
    }

    @Environment(AccountStore.self) private var account
    private var player: PlayerService { PlayerService.shared }
    @Environment(QQMusicSessionStore.self) private var qqMusic
    @Environment(\.openLogin) private var openLogin

    private var favorites = FavoritesStore.shared
    private var pendingSync = PendingFavoriteSyncStore.shared
    @State private var source: Source?
    @State private var tracksBySource: [Source: [Track]] = [:]
    /// 各平台官方「我喜欢」歌单的分享 ID（加载时捕获，
    /// 分享按钮拼官方链接用；网易云直接读账号歌单）。
    @State private var likedPlaylistIDs: [Source: String] = [:]
    @State private var query = ""
    @State private var isLoading = false
    /// 各平台官方拉取失败信息（按分区记）：失败时分区不消失，
    /// 列表呈现本地合并结果并给出失败提示与重试。
    @State private var failureMessages: [Source: String] = [:]
    @State private var searchExpanded = false
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @State private var showDownloadOptions = false
    #endif

    /// 分区由「持有登录会话」驱动：阶段4 门面
    /// isLoggedIn 即插件会话口径（凭证存储单一事实
    /// 源，桥恢复后即翻转）。会话已失效时分区仍
    /// 呈现，拉取走失败提示与重试，不静默消失。
    private var availableSources: [Source] {
        var result: [Source] = []
        if account.isLoggedIn { result.append(.netease) }
        if qqMusic.isLoggedIn || qqMusic.cookie != nil { result.append(.qq) }
        if OfficialCollectionsService.isLoggedIn(.qs) { result.append(.qishui) }
        result.append(.local)
        return result
    }

    private var currentFailureMessage: String? { failureMessages[current] }

    private var current: Source { source.flatMap { availableSources.contains($0) ? $0 : nil } ?? availableSources[0] }

    /// 分享内容：当前平台官方「我喜欢」歌单链接（ID 已捕获时），
    /// 否则文本回退；本地页无官方链接。
    private var likedShareContent: OfficialShareContent {
        let cover = tracksBySource[current]?.first?.album.picUrl?.resizedImageURL(512)
        guard let platform = current.lxPlatform else {
            return OfficialShareContent(url: nil, title: "我喜欢的音乐",
                                        coverURL: cover, fallbackText: "我喜欢的音乐 · 本地")
        }
        let playlistID: String
        if current == .netease {
            playlistID = account.userPlaylists.first(where: \.isLikedSongsList)
                .map { String($0.id) } ?? ""
        } else {
            playlistID = likedPlaylistIDs[current] ?? ""
        }
        return OfficialShareLinkBuilder.playlistContent(
            platform: platform, id: playlistID,
            title: "我喜欢的音乐", coverURL: cover
        )
    }

    /// 平台切换胶囊：线条图标 + 平台名，选中态图标随文字变白；
    /// 本地入口保持系统图标。沉浸背景已强制 colorScheme，
    /// 前景色随背景明暗自适应。
    private var platformChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Spacing.md) {
                ForEach(availableSources) { option in
                    let selected = current == option
                    Button {
                        source = option
                    } label: {
                        HStack(spacing: Theme.Spacing.sm) {
                            if let lx = option.lxPlatform {
                                PlatformGlyph(platform: lx, size: 16)
                            } else {
                                Image(systemName: "iphone")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            // 选中态不用对勾：胶囊变强调色 +
                            // 文字加粗区分（图标随前景色变白）。
                            Text(option.rawValue)
                                .font(AppFont.font(size: 13, weight: selected ? .bold : .medium))
                        }
                        .font(AppFont.font(size: 13, weight: .medium))
                        .foregroundStyle(selected ? .white : .primary)
                        .padding(.horizontal, Theme.Spacing.xxl)
                        .padding(.vertical, Theme.Spacing.lg)
                        .background(
                            selected ? Theme.accent : Color.primary.opacity(0.14),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
                    .accessibilityLabel("切换到\(option.rawValue)")
                }
            }
            .padding(.horizontal, Theme.Spacing.page)
        }
    }

    private var tracks: [Track] {
        guard current != .local, let platform = current.lxPlatform else { return favorites.tracks }
        return Self.mergedLikedTracks(official: tracksBySource[current] ?? [],
                                      platform: platform,
                                      local: favorites.tracks,
                                      pending: pendingSync.entries)
    }

    /// 本地优先合并：官方列表为序，本地已收藏但官方未含的
    /// （待同步新增）置顶补入，待删意图盖过官方镜像；
    /// 按 playbackKey 去重，不重复、不丢本地未同步项。
    static func mergedLikedTracks(official: [Track], platform: LXCatalogPlatform,
                                  local: [Track], pending: [PendingFavoriteSyncStore.Entry]) -> [Track] {
        let pendingDeletes = Set(pending
            .filter { $0.kind == "track" && $0.source == platform.rawValue && !$0.liked }
            .map(\.providerID))
        let officialKeys = Set(official.map(\.playbackKey))
        var additions: [Track] = []
        var additionKeys: Set<String> = []
        for track in local where OfficialCollectionsService.trackPlatform(track) == platform {
            let key = track.playbackKey
            guard !officialKeys.contains(key), !pendingDeletes.contains(key),
                  additionKeys.insert(key).inserted else { continue }
            additions.append(track)
        }
        for entry in pending where entry.kind == "track" && entry.source == platform.rawValue && entry.liked {
            guard let track = entry.track else { continue }
            let key = entry.providerID
            guard !officialKeys.contains(key), !pendingDeletes.contains(key),
                  additionKeys.insert(key).inserted else { continue }
            additions.append(track)
        }
        let officialKept = official.filter { !pendingDeletes.contains($0.playbackKey) }
        return additions + officialKept
    }

    private var visibleTracks: [Track] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return tracks }
        return tracks.filter { track in
            track.name.localizedCaseInsensitiveContains(query)
                || track.artistNames.localizedCaseInsensitiveContains(query)
                || track.album.name.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            // 顶栏分享内容与菜单项在页面层算一次（详情页
            // 滑动治理）：折叠进度逐帧变化时顶栏闭包
            // 不再重建 URL、菜单数组与导出文本。
            let topBarShareContent = likedShareContent
            let topBarMenuItems = menuItems
            // 与六个沉浸详情页同一骨架：融合背景真全屏，滚动区
            // 全出血，顶栏锚定状态栏+6，内容留在安全区内。
            ZStack(alignment: .top) {
                immersiveBackground

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.section) {
                        hero(pageWidth: geometry.size.width)

                        if !DetailPadLayout.isRegular(pageWidth: geometry.size.width) {
                        DetailActionRow(
                            isPlayEnabled: !tracks.isEmpty,
                            isFavorite: false,
                            favoriteSystemImage: thirdButtonIcon,
                            favoriteFilledSystemImage: thirdButtonIcon,
                            favoriteLabel: thirdButtonLabel,
                            onShuffle: { playAll(shuffled: true) },
                            onPlay: { playAll(shuffled: false) },
                            onToggleFavorite: { thirdButtonAction() }
                        )
                        }

                        if availableSources.count > 1 {
                            platformChips
                        }

                        tracksSection

                        PlayerClearanceSpacer()
                    }
                    .frame(width: geometry.size.width)
                    // 补偿滚动区顶部内容 inset，Hero 顶到屏幕最上沿。
                    .padding(.top, -scrollTopInset)
                }
                .detailFullBleedScroll(topInset: $scrollTopInset)
                .refreshable { await load(force: true) }
                .detailTopBarCollapseHost(pageWidth: geometry.size.width, safeAreaTop: geometry.safeAreaInsets.top) { progress in

                ArtistTopBar(
                    searchQuery: $query,
                    searchExpanded: $searchExpanded,
                    pageWidth: geometry.size.width,
                    title: "我喜欢的音乐",
                    collapseProgress: progress,
                    showsActions: true,
                    shareContent: topBarShareContent,
                    menuItems: topBarMenuItems,
                    onBack: { dismiss() },
                    searchPlaceholder: "搜索红心歌曲",
                    searchAccessibilityLabel: "搜索红心歌曲",
                    shareAccessibilityLabel: "分享我喜欢的音乐",
                    shareCopiedToast: "歌单信息已复制"
                )
                }
            }
        }
        .environment(\.colorScheme, effectiveIsLight ? .light : .dark)
        .environment(\.detailInk, effectiveIsLight ? .black : .white)
        .publishDetailBackdrop(isLight: effectiveIsLight)
        .artistNavigationChromeHidden()
        .task(id: "\(current.rawValue)-\(account.likedTrackIDs.count)-\(qqMusic.sessionRevision)") {
            await load(force: false)
        }
        .task {
            // 持有凭证但登录态尚未翻转的会话，进页主动刷新
            // （各 store 内单飞），让分区与数据尽快就位。
            if qqMusic.cookie != nil, !qqMusic.isLoggedIn { await qqMusic.refreshProfile() }
        }
        #if os(iOS)
        .sheet(isPresented: $showDownloadOptions) {
            DownloadOptionsSheet(tracks: visibleTracks)
        }
        #endif
    }

    // MARK: - Immersive hero & background

    /// 融合背景与 Hero 共用当前平台第一首歌的封面；
    /// 切平台时 tracks 变化，背景随之重新取色。
    private var heroCoverURL: URL? {
        tracks.first?.album.picUrl?.resizedImageURL(1024)
    }

    /// 无封面时背景走红心主题渐变（深底），前景恒为白色，
    /// 不等融合背景的取色回报。
    private var effectiveIsLight: Bool {
        heroCoverURL == nil ? false : immersiveIsLight
    }

    @ViewBuilder
    private var immersiveBackground: some View {
        if let heroCoverURL {
            ArtistFusedBackground(imageURL: heroCoverURL, isLight: $immersiveIsLight)
        } else {
            LinearGradient(
                stops: [
                    .init(color: Theme.accent.opacity(0.88), location: 0),
                    .init(color: Theme.accent.opacity(0.52), location: 0.45),
                    .init(color: Color.black.opacity(0.88), location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func hero(pageWidth: CGFloat) -> some View {
        ZStack(alignment: .top) {
            DetailCoverHero(
                coverURL: heroCoverURL,
                pageWidth: pageWidth,
                title: "我喜欢的音乐",
                metadataLine: current == .local
                    ? "\(tracks.count) 首 · 仅保存在本机"
                    : "\(tracks.count) 首 · \(current.rawValue)账号同步",
                padActionRow: DetailActionRow(
                    isPlayEnabled: !tracks.isEmpty,
                    isFavorite: false,
                    favoriteSystemImage: thirdButtonIcon,
                    favoriteFilledSystemImage: thirdButtonIcon,
                    favoriteLabel: thirdButtonLabel,
                    onShuffle: { playAll(shuffled: true) },
                    onPlay: { playAll(shuffled: false) },
                    onToggleFavorite: { thirdButtonAction() },
                    padInline: true
                )
            )
            if heroCoverURL == nil {
                Image(systemName: "heart.fill")
                    .font(.system(size: 84, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.top, min(pageWidth, 560) * 0.34)
                    .accessibilityHidden(true)
            }
        }
    }

    // MARK: - Tracks

    @ViewBuilder
    private var tracksSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            DetailTracksHeader(count: visibleTracks.count)

            if (isLoading || (current == .local && !favorites.isLoaded)) && tracks.isEmpty {
                DetailLoadingState(text: "正在读取\(current.rawValue)红心歌曲")
            } else if let currentFailureMessage, tracks.isEmpty {
                ErrorStateView(message: currentFailureMessage) { Task { await load(force: true) } }
                    .frame(minHeight: 280)
            } else if tracks.isEmpty {
                EmptyStateView(
                    icon: "heart",
                    title: "还没有红心歌曲",
                    subtitle: current == .local
                        ? "在歌曲播放页点红心，歌曲会保存在本机；登录任意平台后显示该平台的喜欢歌单"
                        : "\(current.rawValue)账号里还没有喜欢的歌曲"
                )
                .frame(minHeight: 260)
                if !account.isLoggedIn && current == .local {
                    Button("登录网易云") { openLogin() }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity)
                }
            } else if visibleTracks.isEmpty {
                if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && (isLoading || (current == .local && !favorites.isLoaded)) {
                    // 官方红心数据未到（build131）：当前
                    // 列表只是本地合并部分，搜索空结果
                    // 只呈现加载态，不呈现「没有匹配」。
                    DetailLoadingState(text: "正在读取\(current.rawValue)红心歌曲")
                } else if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          let currentFailureMessage {
                    // 官方拉取失败（复核 P3-3）：当前只
                    // 有本地合并部分，无匹配不下结论，
                    // 给失败提示与重试。
                    VStack(spacing: Theme.Spacing.lg) {
                        Text(currentFailureMessage)
                            .font(AppFont.font(.subheadline))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重试") { Task { await load(force: true) } }
                            .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, minHeight: 220)
                    .padding(.horizontal, Theme.Spacing.page)
                } else {
                    EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲", subtitle: "试试搜索歌曲名、歌手或专辑")
                        .frame(minHeight: 220)
                }
            } else {
                if let currentFailureMessage {
                    // 官方拉取失败但本地合并结果可呈现：分区不
                    // 消失，列表上方给失败提示与重试入口。
                    HStack(spacing: Theme.Spacing.md) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(currentFailureMessage)
                            .font(AppFont.font(.footnote))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: Theme.Spacing.none)
                        Button("重试") { Task { await load(force: true) } }
                            .font(AppFont.font(.footnote, weight: .semibold))
                    }
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.vertical, Theme.Spacing.xs)
                }
                TrackListView(
                    tracks: visibleTracks,
                    queueTracks: tracks,
                    style: .playlist,
                    source: .none,
                    showsSummary: false,
                    showsBatchDownload: false
                )
                .padding(.horizontal, Theme.Spacing.sm)
            }
        }
    }

    // MARK: - Actions

    private func playAll(shuffled: Bool) {
        guard !tracks.isEmpty else {
            FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
            return
        }
        player.play(tracks: tracks, source: .none,
                    startAtIndex: nil, shuffleOrder: shuffled)
    }

    /// 操作行第三钮：iOS 批量下载、macOS 刷新（下载面板仅 iOS）。
    private var thirdButtonIcon: String {
        #if os(iOS)
        return "arrow.down.circle"
        #else
        return "arrow.clockwise"
        #endif
    }

    private var thirdButtonLabel: String {
        #if os(iOS)
        return "批量下载"
        #else
        return "刷新"
        #endif
    }

    private func thirdButtonAction() {
        #if os(iOS)
        if visibleTracks.isEmpty {
            FeedbackCenter.shared.show(String(localized: "暂无可下载歌曲"), kind: .failure)
        } else {
            showDownloadOptions = true
        }
        #else
        Task { await load(force: true) }
        #endif
    }

    private var menuItems: [ArtistMenuItem] {
        var items: [ArtistMenuItem] = [
            ArtistMenuItem(id: "playAll", title: "播放全部", systemImage: "play.fill") {
                playAll(shuffled: false)
            },
            ArtistMenuItem(id: "shuffle", title: "随机播放", systemImage: "shuffle") {
                playAll(shuffled: true)
            }
        ]
        #if os(iOS)
        items.append(ArtistMenuItem(
            id: "batchDownload", title: "批量下载", systemImage: "arrow.down.circle",
            showsDividerBefore: true
        ) {
            thirdButtonAction()
        })
        #endif
        items.append(ArtistMenuItem(
            id: "refresh", title: "刷新", systemImage: "arrow.clockwise",
            showsDividerBefore: true
        ) {
            Task { await load(force: true) }
        })
        return items
    }

    @MainActor
    private func load(force: Bool) async {
        let target = current
        guard target != .local else { return }
        if !force, tracksBySource[target] != nil { return }
        isLoading = true
        failureMessages[target] = nil
        defer { isLoading = false }
        do {
            let fetched: [Track]
            switch target {
            case .netease:
                // refreshForOpen 在资料未加载时先 bootstrap，
                // 资料就绪后同样刷新歌单库；强制刷新不绕过它，
                // 免得冷启动下拉刷新误报登录失效。
                await account.refreshForOpen(force: force)
                fetched = try await neteaseTracks()
            case .qq:
                fetched = try await qqTracks()
            case .qishui:
                fetched = try await qishuiTracks()
            case .local:
                fetched = []
            }
            tracksBySource[target] = fetched
            failureMessages[target] = nil
        } catch {
            failureMessages[target] = (error as? FetchError) == .notSignedIn
                ? "\(target.rawValue)登录已失效，请重新登录后重试"
                : "\(target.rawValue)红心歌曲暂时无法读取，请稍后重试"
        }
    }

    private func neteaseTracks() async throws -> [Track] {
        // 刷新后仍无有效登录（cookie 失效/资料拉不到）走失败
        // 提示，不把空列表冒充「还没有红心歌曲」。
        guard account.isLoggedIn else { throw FetchError.notSignedIn }
        let started = Date()
        let ids = account.likedTrackIDs.sorted(by: >)
        let chunks = stride(from: 0, to: ids.count, by: 500)
            .map { Array(ids.dropFirst($0).prefix(500)) }
        // 500-id chunks fetch bounded-parallel; per-chunk order is
        // preserved, so the liked list order is unchanged.
        let fetchedChunks = await PlaylistLoadConcurrency.map(
            chunks, maxConcurrent: 4
        ) { chunk -> [Track] in
            guard let response = try? await LXCatalogService.songDetailsResponse(ids: chunk) else {
                return []
            }
            let lookup = Dictionary(response.songs.map { ($0.id, $0.normalizedForLXPlayback()) },
                                    uniquingKeysWith: { first, _ in first })
            return chunk.compactMap { lookup[$0] }
        }
        let fetched = fetchedChunks.flatMap { $0 }
        await MainActor.run {
            PlaylistLoadTiming.log(
                category: "歌单详情", message: "网易云红心歌曲已加载",
                detail: "歌曲：\(fetched.count) · 分片：\(chunks.count) · 网络耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms")
        }
        return fetched
    }

    /// 汽水红心：账号歌单里找「我喜欢/喜欢」列表，
    /// 找不到取第一张自建歌单；未登录抛 notSignedIn，
    /// 分区呈现失败提示不冒充空列表。
    @MainActor
    private func qishuiTracks() async throws -> [Track] {
        guard OfficialCollectionsService.isLoggedIn(.qs) else {
            throw FetchError.notSignedIn
        }
        let lists = try await OfficialCollectionsService.accountPlaylists(platform: .qs)
        let likedID = lists.first(where: { $0.name.contains("喜欢") })?.id
            ?? lists.first?.id
        guard let likedID else { return [] }
        likedPlaylistIDs[.qishui] = likedID
        return try await LXCatalogService.playlistDetail(source: .qs, id: likedID).tracks
    }

    /// QQ 音乐's liked songs are the account playlist called 我喜欢 (dirid 201).
    /// The liked playlist id resolves from the shared list cache when
    /// available, skipping the list round-trip before the detail fetch.
    private func qqTracks() async throws -> [Track] {
        #if os(iOS)
        // `freshCookie` waits for the launch restore, so a
        // still-restoring session is not mistaken for signed-out
        // (and cached as an empty list).
        guard let cookie = await qqMusic.freshCookie() else { throw FetchError.notSignedIn }
        let likedID: String?
        let account = PlaylistAccountFingerprint.cookie(platform: .tx, cookie: cookie)
        if let entry = await MainActor.run(body: {
            PlatformPlaylistListCache.shared.entry(platform: .tx, account: account)
        }) {
            likedID = entry.summaries.first(where: { $0.name.contains("我喜欢") })?.id
                ?? entry.summaries.first?.id
        } else {
            // 阶段4 插件单路：账号歌单经收藏门面取。
            let lists = try await OfficialCollectionsService.accountPlaylists(platform: .tx)
            likedID = lists.first(where: { $0.name.contains("我喜欢") })?.id ?? lists.first?.id
        }
        guard let likedID else { return [] }
        likedPlaylistIDs[.qq] = likedID
        return try await LXCatalogService.playlistDetail(source: .tx, id: likedID).tracks
        #else
        return []
        #endif
    }

}

struct ImportPlaylistSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store = LocalPlaylistStore.shared
    @State private var input = ""
    @State private var isImporting = false
    @State private var showFileImporter = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("粘贴歌单") {
                    TextEditor(text: $input)
                        .frame(minHeight: 180)
                        .font(AppFont.font(.body))
                        .overlay(alignment: .topLeading) {
                            if input.isEmpty {
                                Text("粘贴任意支持平台的歌单链接，或粘贴包含链接的整段文字。也支持其他音乐软件导出的歌单 JSON；网易云和 QQ 歌曲会保留原平台标识，并由已选 LX 音源负责播放。")
                                    .foregroundStyle(.tertiary)
                                    .padding(.top, Theme.Spacing.md)
                                    .padding(.trailing, Theme.Spacing.md)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .allowsHitTesting(false)
                            }
                        }
                }

                Section {
                    Button {
                        showFileImporter = true
                    } label: {
                        Label("选择 JSON / 文本文件", systemImage: "doc.badge.plus")
                    }
                    .frame(minHeight: 44)
                    Button {
                        importPlaylist()
                    } label: {
                        HStack {
                            Text(isImporting ? "正在导入…" : "开始导入")
                            Spacer()
                            if isImporting { ProgressView() }
                        }
                    }
                    .disabled(isImporting || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .frame(minHeight: 44)
                }

                Section("说明") {
                    Text("歌单只保存到本机，不会修改原音乐软件。支持网易云和 QQ 的公开歌单链接，也支持从分享文本中自动识别链接及导入 JSON。在线目录只读取公开信息，实际播放仍使用你自己添加的 LX 音源。")
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .navigationTitle("导入歌单")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: false
            ) { result in
                guard case .success(let urls) = result, let url = urls.first else { return }
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                do {
                    input = try readTextFile(at: url)
                } catch {
                    errorMessage = "读取文件失败：\(error.localizedDescription)"
                }
            }
            .alert("导入失败", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("确定", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #endif
    }

    private func importPlaylist() {
        isImporting = true
        Task {
            do {
                _ = try await store.importPlaylist(from: input)
                isImporting = false
                dismiss()
            } catch {
                isImporting = false
                errorMessage = error.localizedDescription
            }
        }
    }

    private func readTextFile(at url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        for encoding in [String.Encoding.utf8, .utf16, .utf16LittleEndian,
                         .utf16BigEndian, .utf32, .utf32LittleEndian,
                         .utf32BigEndian, .windowsCP1252] {
            if let text = String(data: data, encoding: encoding), !text.isEmpty {
                return text
            }
        }
        throw CocoaError(.fileReadInapplicableStringEncoding)
    }
}

struct LocalPlaylistDetailView: View {
    let playlistID: UUID

    @State private var store = LocalPlaylistStore.shared
    private var player: PlayerService { PlayerService.shared }
    @Environment(\.dismiss) private var dismiss
    @State private var showRename = false
    @State private var renameText = ""
    @State private var showAddTracks = false
    @State private var playlistQuery = ""
    @State private var isSelectingTracks = false
    @State private var selectedTrackKeys = Set<String>()
    @State private var searchExpanded = false
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    #if os(iOS)
    @State private var showSelectedDownload = false
    @State private var showBatchDownload = false
    #endif

    private var playlist: LocalPlaylist? {
        store.playlist(id: playlistID)
    }

    var body: some View {
        GeometryReader { geometry in
            // 顶栏分享内容与菜单项在页面层算一次（详情页
            // 滑动治理）：折叠进度逐帧变化时顶栏闭包
            // 不再重建 URL、菜单数组与导出文本。
            let topBarShareContent = OfficialShareContent(
                                        url: nil, title: playlist?.name ?? "歌单", coverURL: nil,
                                        fallbackText: playlist.map { store.exportText($0) } ?? ""
                                    )
            let topBarMenuItems = menuItems
            // 与六个沉浸详情页同一骨架：封面融合背景真全屏，
            // 滚动区全出血，顶栏锚定状态栏+6。官方同步镜像
            // 到本地的云端歌单（各平台）与自建本地歌单共用本页。
            ZStack(alignment: .top) {
                pageBackground

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.section) {
                        if let playlist {
                            content(playlist, pageWidth: geometry.size.width)
                        } else {
                            ErrorStateView(message: "歌单不存在") {}
                                .frame(minHeight: 360)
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
                    searchQuery: $playlistQuery,
                    searchExpanded: $searchExpanded,
                    pageWidth: geometry.size.width,
                    title: playlist?.name ?? "",
                    collapseProgress: progress,
                    showsActions: playlist != nil,
                    shareContent: topBarShareContent,
                    menuItems: topBarMenuItems,
                    onBack: { dismiss() },
                    searchPlaceholder: "搜索此歌单",
                    searchAccessibilityLabel: "搜索此歌单",
                    shareAccessibilityLabel: "导出歌单",
                    shareCopiedToast: "歌单信息已复制"
                )
                }
            }
        }
        .environment(\.colorScheme, effectiveIsLight ? .light : .dark)
        .environment(\.detailInk, effectiveIsLight ? .black : .white)
        .publishDetailBackdrop(isLight: effectiveIsLight)
        .artistNavigationChromeHidden()
        .alert("重命名歌单", isPresented: $showRename) {
            TextField("歌单名称", text: $renameText)
            Button("保存") {
                store.rename(id: playlistID, name: renameText)
                FeedbackCenter.shared.show("歌单已重命名", kind: .success)
            }
            Button("取消", role: .cancel) {}
        }
        .sheet(isPresented: $showAddTracks) {
            if let playlist {
                let tracks = selectedTracks(from: playlist)
                AddToPlaylistSheet(tracks: tracks.isEmpty ? playlist.tracks : tracks)
            }
        }
        #if os(iOS)
        .sheet(isPresented: $showSelectedDownload) {
            if let playlist {
                DownloadOptionsSheet(tracks: selectedTracks(from: playlist))
            }
        }
        .sheet(isPresented: $showBatchDownload) {
            if let playlist {
                DownloadOptionsSheet(tracks: playlist.tracks)
            }
        }
        #endif
    }

    // MARK: - Content

    @ViewBuilder
    private func content(_ playlist: LocalPlaylist, pageWidth: CGFloat) -> some View {
        ZStack(alignment: .top) {
            DetailCoverHero(
                coverURL: heroCoverURL(playlist),
                pageWidth: pageWidth,
                title: playlist.name,
                metadataLine: metadataLine(playlist),
                padActionRow: DetailActionRow(
                    isPlayEnabled: !playlist.tracks.isEmpty,
                    isFavorite: false,
                    favoriteSystemImage: "square.and.arrow.up",
                    favoriteFilledSystemImage: "square.and.arrow.up",
                    favoriteLabel: "导出歌单",
                    shareContent: OfficialShareContent(
                        url: nil, title: playlist.name, coverURL: nil,
                        fallbackText: store.exportText(playlist)
                    ),
                    shareLabel: "导出歌单",
                    onShuffle: { player.play(tracks: playlist.tracks, source: .none, startAtIndex: nil, shuffleOrder: true) },
                    onPlay: { player.play(tracks: playlist.tracks, source: .none) },
                    onToggleFavorite: {},
                    padInline: true
                )
            )
            if isMirroredLikedPlaylist && heroCoverURL(playlist) == nil {
                LikedHeartHeroMark(pageWidth: pageWidth)
            }
        }

        if !DetailPadLayout.isRegular(pageWidth: pageWidth) {
        DetailActionRow(
            isPlayEnabled: !playlist.tracks.isEmpty,
            isFavorite: false,
            favoriteSystemImage: "square.and.arrow.up",
            favoriteFilledSystemImage: "square.and.arrow.up",
            favoriteLabel: "导出歌单",
            shareContent: OfficialShareContent(
                url: nil, title: playlist.name, coverURL: nil,
                fallbackText: store.exportText(playlist)
            ),
            shareLabel: "导出歌单",
            onShuffle: { player.play(tracks: playlist.tracks, source: .none, startAtIndex: nil, shuffleOrder: true) },
            onPlay: { player.play(tracks: playlist.tracks, source: .none) },
            onToggleFavorite: {}
        )
        }

        tracksSection(playlist)
    }

    @ViewBuilder
    private func tracksSection(_ playlist: LocalPlaylist) -> some View {
        let filtered = filteredTracks(playlist.tracks)
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            if isSelectingTracks {
                selectionHeader
            } else {
                DetailTracksHeader(count: filtered.count)
            }

            if playlist.tracks.isEmpty {
                EmptyStateView(icon: "music.note.list", title: "歌单暂无歌曲")
                    .frame(minHeight: 260)
            } else if filtered.isEmpty {
                EmptyStateView(icon: "magnifyingglass", title: "没有找到相关歌曲")
                    .frame(minHeight: 220)
            } else {
                TrackListView(
                    tracks: filtered,
                    queueTracks: playlist.tracks,
                    style: .playlist,
                    source: .none,
                    onRemoved: { track in
                        store.remove(track, from: playlistID)
                        selectedTrackKeys.remove(track.playbackKey)
                    },
                    selectedTrackKeys: isSelectingTracks ? $selectedTrackKeys : nil,
                    showsSummary: false,
                    showsBatchDownload: false
                )
                .padding(.horizontal, Theme.Spacing.sm)
            }
        }
    }

    /// 多选态标题行：已选计数 + 完成（批量动作在顶栏 … 菜单里）。
    private var selectionHeader: some View {
        HStack(spacing: Theme.Spacing.md) {
            Text("选择歌曲")
                .font(AppFont.font(size: 20, weight: .bold))
                .foregroundStyle(.primary)
            Text("已选 \(selectedTrackKeys.count)")
                .font(AppFont.font(size: 13))
                .foregroundStyle(.secondary)
            Spacer()
            Button("完成") {
                isSelectingTracks = false
                selectedTrackKeys.removeAll()
            }
            .font(AppFont.font(size: 15, weight: .semibold))
            .foregroundStyle(Theme.accent)
        }
        .padding(.horizontal, Theme.Spacing.page)
    }

    // MARK: - Cover & metadata

    private var backgroundCoverURL: URL? {
        playlist.flatMap { heroCoverURL($0) }
    }

    /// 同步到本地的官方「我喜欢」歌单副本：按来源平台与
    /// 官方歌单名判定（自建本地歌单 remoteSource 为空，
    /// 不会误判）。
    private var isMirroredLikedPlaylist: Bool {
        guard let playlist, let source = playlist.remoteSource?.lowercased() else { return false }
        switch source {
        case "netease", "wy":
            return playlist.name.hasSuffix("喜欢的音乐")
        case "qq", "tx":
            return playlist.name == "我喜欢"
        default:
            return false
        }
    }

    /// 喜欢歌单无封面回退红心渐变（深底）时前景恒为白色，
    /// 不等融合背景的取色回报。
    private var effectiveIsLight: Bool {
        isMirroredLikedPlaylist && backgroundCoverURL == nil ? false : immersiveIsLight
    }

    @ViewBuilder
    private var pageBackground: some View {
        if isMirroredLikedPlaylist {
            LikedPlaylistBackground(coverURL: backgroundCoverURL, isLight: $immersiveIsLight)
        } else {
            ArtistFusedBackground(imageURL: backgroundCoverURL, isLight: $immersiveIsLight)
        }
    }

    private func heroCoverURL(_ playlist: LocalPlaylist) -> URL? {
        // 喜欢歌单副本只认第一首封面（与列表同源，首曲
        // 变化背景随之更新）；普通歌单优先歌单封面。
        if isMirroredLikedPlaylist {
            return playlist.tracks.first?.album.picUrl?.resizedImageURL(1024)
        }
        return playlist.coverURL?.resizedImageURL(1024)
            ?? playlist.tracks.first?.album.picUrl?.resizedImageURL(1024)
    }

    private func metadataLine(_ playlist: LocalPlaylist) -> String {
        var parts: [String] = []
        if let sourceName = playlist.sourceName, !sourceName.isEmpty {
            parts.append("来源：\(sourceName)")
        }
        parts.append("\(playlist.tracks.count) 首")
        return parts.joined(separator: " · ")
    }

    // MARK: - … menu

    private var menuItems: [ArtistMenuItem] {
        guard let playlist else { return [] }
        if isSelectingTracks {
            var items: [ArtistMenuItem] = [
                ArtistMenuItem(id: "doneSelecting", title: "完成选择", systemImage: "checkmark") {
                    isSelectingTracks = false
                    selectedTrackKeys.removeAll()
                }
            ]
            if !selectedTrackKeys.isEmpty {
                items.append(ArtistMenuItem(
                    id: "addSelected", title: "加入歌单", systemImage: "text.badge.plus",
                    showsDividerBefore: true
                ) {
                    showAddTracks = true
                })
                #if os(iOS)
                items.append(ArtistMenuItem(
                    id: "downloadSelected", title: "下载所选", systemImage: "arrow.down.circle"
                ) {
                    showSelectedDownload = true
                })
                #endif
                items.append(ArtistMenuItem(
                    id: "deleteSelected", title: "删除所选", systemImage: "trash",
                    isDestructive: true
                ) {
                    store.remove(selectedTracks(from: playlist), from: playlistID)
                    selectedTrackKeys.removeAll()
                    isSelectingTracks = false
                })
            }
            return items
        }

        var items: [ArtistMenuItem] = [
            ArtistMenuItem(id: "playAll", title: "播放全部", systemImage: "play.fill") {
                if playlist.tracks.isEmpty {
                    FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
                } else {
                    player.play(tracks: playlist.tracks, source: .none)
                }
            },
            ArtistMenuItem(id: "shuffle", title: "随机播放", systemImage: "shuffle") {
                if playlist.tracks.isEmpty {
                    FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
                } else {
                    player.play(tracks: playlist.tracks, source: .none, startAtIndex: nil, shuffleOrder: true)
                }
            },
            ArtistMenuItem(
                id: "select", title: "多选歌曲", systemImage: "checklist",
                showsDividerBefore: true
            ) {
                isSelectingTracks = true
            }
        ]
        if !playlist.tracks.isEmpty {
            items.append(ArtistMenuItem(
                id: "addToPlaylist", title: "添加到歌单", systemImage: "text.badge.plus"
            ) {
                showAddTracks = true
            })
            #if os(iOS)
            items.append(ArtistMenuItem(
                id: "batchDownload", title: "批量下载", systemImage: "arrow.down.circle"
            ) {
                showBatchDownload = true
            })
            #endif
        }
        items.append(ArtistMenuItem(
            id: "rename", title: "重命名", systemImage: "pencil",
            showsDividerBefore: true
        ) {
            renameText = playlist.name
            showRename = true
        })
        items.append(ArtistMenuItem(
            id: "deletePlaylist", title: "删除歌单", systemImage: "trash",
            isDestructive: true
        ) {
            store.delete(id: playlistID)
            FeedbackCenter.shared.show("已删除歌单", kind: .success)
        })
        return items
    }

    // MARK: - Filtering & selection (unchanged logic)

    private func filteredTracks(_ tracks: [Track]) -> [Track] {
        let query = playlistQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return tracks }
        return tracks.filter { track in
            track.name.localizedCaseInsensitiveContains(query)
                || track.artistNames.localizedCaseInsensitiveContains(query)
                || track.album.name.localizedCaseInsensitiveContains(query)
        }
    }

    private func selectedTracks(from playlist: LocalPlaylist) -> [Track] {
        playlist.tracks.filter { selectedTrackKeys.contains($0.playbackKey) }
    }
}
