import SwiftUI
import UniformTypeIdentifiers

/// Rotates an imported playlist through its own track covers and marks the source.
struct ImportedPlaylistCover: View {
    let playlist: LocalPlaylist
    var size: CGFloat = 68
    @Environment(\.scenePhase) private var scenePhase
    @State private var index = 0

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
        ZStack(alignment: .bottomTrailing) {
            CachedAsyncImage(url: covers.indices.contains(index) ? covers[index] : nil, animated: false)
                .frame(width: size, height: size)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    if covers.isEmpty {
                        Image(systemName: "music.note.list")
                            .font(.title2)
                            .foregroundStyle(Theme.accent)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            if let badge = Self.badge(for: playlist) {
                // 来源角标裸图标：不套圆底/描边圈，靠阴影在
                // 封面上保持可读。
                badgeView(badge)
                    .frame(width: 18, height: 18)
                    .padding(4)
            }
        }
        .frame(width: size, height: size)
        // scenePhase 进 task id：进后台直接取消轮换任务
        // （多格实例叠加时每格都在切图），回前台重启。
        .task(id: covers.map(\.absoluteString).joined(separator: "|") + "|\(scenePhase == .active)") {
            guard covers.count > 1, scenePhase == .active else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { return }
                index = (index + 1) % max(covers.count, 1)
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
            "kg": .kg, "kugou": .kg, "酷狗": .kg, "酷狗音乐": .kg,
            "tx": .tx, "qq": .tx, "qq音乐": .tx, "qq 音乐": .tx,
            "sd": .sd, "qishui": .sd, "汽水": .sd, "汽水音乐": .sd
        ]
        if let platform = aliases[key] ?? aliases[raw] { return .catalog(platform) }
        if raw == LXCatalogPlatform.sd.displayName || key == LXCatalogPlatform.sd.rawValue {
            return .catalog(.sd)
        }
        if let platform = LXCatalogPlatform.catalogueCases.first(where: {
            $0.displayName == raw || $0.rawValue == key
        }) {
            return .catalog(platform)
        }
        return nil
    }
}

/// 我喜欢的音乐: one tab per signed-in platform (网易云 / QQ 音乐 / 酷狗 / 汽水) plus 本地. Every tab
/// re-fetches its platform's liked list when opened, so all platforms stay in sync automatically.
struct LikedSongsView: View {
    enum Source: String, CaseIterable, Identifiable {
        case netease = "网易云"
        case qq = "QQ 音乐"
        case kugou = "酷狗"
        case qishui = "汽水"
        case local = "本地"
        var id: String { rawValue }

        var lxPlatform: LXCatalogPlatform? {
            switch self {
            case .netease: return .wy
            case .qq: return .tx
            case .kugou: return .kg
            case .qishui: return .sd
            case .local: return nil
            }
        }
    }

    private enum FetchError: Error, Equatable {
        case notSignedIn
    }

    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore
    @Environment(\.openLogin) private var openLogin

    @ObservedObject private var favorites = FavoritesStore.shared
    @ObservedObject private var qishui = QishuiSessionStore.shared
    @ObservedObject private var pendingSync = PendingFavoriteSyncStore.shared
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
    /// 顶栏折叠进度（滚过封面区 0→1）：驱动渐隐顶栏背景与折叠标题。
    @State private var topBarCollapse: CGFloat = 0
    @State private var previewImage: PreviewImage?
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @State private var showDownloadOptions = false
    #endif

    /// 分区由「持有登录凭证」驱动，而不是等各 store 的资料
    /// 校验把 `isLoggedIn` 翻转：启动恢复后资料请求慢/挂起
    /// 时，已登录平台的分区不能缺席。凭证已失效时分区仍
    /// 呈现，拉取走失败提示与重试，不静默消失。
    private var availableSources: [Source] {
        var result: [Source] = []
        if account.isLoggedIn || MeloXNeteaseDirectClient.shared.isLoggedIn { result.append(.netease) }
        if qqMusic.isLoggedIn || qqMusic.cookie != nil { result.append(.qq) }
        if kugou.isLoggedIn || kugou.cookie != nil { result.append(.kugou) }
        if qishui.isLoggedIn || qishui.credential != nil { result.append(.qishui) }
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
            HStack(spacing: 8) {
                ForEach(availableSources) { option in
                    let selected = current == option
                    Button {
                        source = option
                    } label: {
                        HStack(spacing: 5) {
                            if let lx = option.lxPlatform {
                                PlatformGlyph(platform: lx, size: 16)
                            } else {
                                Image(systemName: "iphone")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            // 选中态不用对勾：胶囊变强调色 +
                            // 文字加粗区分（图标随前景色变白）。
                            Text(option.rawValue)
                                .font(.system(size: 13, weight: selected ? .bold : .medium))
                        }
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(selected ? .white : .primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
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
            .padding(.horizontal, 16)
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
            // 与六个沉浸详情页同一骨架：融合背景真全屏，滚动区
            // 全出血，顶栏锚定状态栏+6，内容留在安全区内。
            ZStack(alignment: .top) {
                immersiveBackground

                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        hero(pageWidth: geometry.size.width)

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
                .detailTopBarCollapse(pageWidth: geometry.size.width, progress: $topBarCollapse)
                .refreshable { await load(force: true) }

                ArtistTopBar(
                    searchQuery: $query,
                    searchExpanded: $searchExpanded,
                    pageWidth: geometry.size.width,
                    title: "我喜欢的音乐",
                    collapseProgress: topBarCollapse,
                    showsActions: true,
                    shareContent: likedShareContent,
                    menuItems: menuItems,
                    onBack: { dismiss() },
                    searchPlaceholder: "搜索红心歌曲",
                    searchAccessibilityLabel: "搜索红心歌曲",
                    shareAccessibilityLabel: "分享我喜欢的音乐",
                    shareCopiedToast: "歌单信息已复制"
                )
                .padding(.top, 6)
                .detailTopBarAnchored(safeAreaTop: geometry.safeAreaInsets.top)
                .padding(.horizontal, 16)
                .frame(width: geometry.size.width)
                .zIndex(20)
            }
        }
        .environment(\.colorScheme, effectiveIsLight ? .light : .dark)
        .environment(\.detailInk, effectiveIsLight ? .black : .white)
        .artistNavigationChromeHidden()
        .task(id: "\(current.rawValue)-\(account.likedTrackIDs.count)-\(qqMusic.sessionRevision)-\(kugou.sessionRevision)-\(qishui.sessionRevision)") {
            await load(force: false)
        }
        .task {
            // 持有凭证但登录态尚未翻转的会话，进页主动刷新
            // （各 store 内单飞），让分区与数据尽快就位。
            if qqMusic.cookie != nil, !qqMusic.isLoggedIn { await qqMusic.refreshProfile() }
            if kugou.cookie != nil, !kugou.isLoggedIn { await kugou.refreshProfile() }
            if qishui.credential != nil, !qishui.isLoggedIn { await qishui.refreshProfile() }
        }
        // 歌单详情链入口（红心歌曲）：进页隐藏底栏 +
        // 迷你播放器，下级页面靠栈深维持，返回列表恢复。
        .playlistChainEntry()
        #if os(iOS)
        .fullScreenCover(item: $previewImage) { image in
            ImagePreviewViewer(image: image)
        }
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
                onTapCover: heroCoverURL.map { url in
                    { previewImage = PreviewImage(url: url, title: "我喜欢的音乐") }
                }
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
        VStack(alignment: .leading, spacing: 8) {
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
                EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲", subtitle: "试试搜索歌曲名、歌手或专辑")
                    .frame(minHeight: 220)
            } else {
                if let currentFailureMessage {
                    // 官方拉取失败但本地合并结果可呈现：分区不
                    // 消失，列表上方给失败提示与重试入口。
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(currentFailureMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Button("重试") { Task { await load(force: true) } }
                            .font(.footnote.weight(.semibold))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                }
                TrackListView(
                    tracks: visibleTracks,
                    queueTracks: tracks,
                    style: .playlist,
                    source: .none,
                    showsSummary: false,
                    showsBatchDownload: false
                )
                .padding(.horizontal, 6)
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
            case .kugou:
                fetched = try await kugouTracks()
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
            guard let response = try? await NeteaseAPI.songDetails(ids: chunk) else {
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
            let lists = try await QQMusicAPI.shared.userPlaylists(cookie: cookie)
            likedID = lists.first(where: { $0.name.contains("我喜欢") })?.id ?? lists.first?.id
        }
        guard let likedID else { return [] }
        likedPlaylistIDs[.qq] = likedID
        return try await LXCatalogService.playlistDetail(source: .tx, id: likedID).tracks
        #else
        return []
        #endif
    }

    /// 酷狗's liked songs are the cloud list named 我喜欢.
    private func kugouTracks() async throws -> [Track] {
        #if os(iOS)
        guard let cookie = await kugou.cookieWithDevice() else { throw FetchError.notSignedIn }
        let likedID: String?
        var shareID = ""
        let account = PlaylistAccountFingerprint.cookie(platform: .kg, cookie: cookie)
        if let entry = await MainActor.run(body: {
            PlatformPlaylistListCache.shared.entry(platform: .kg, account: account)
        }) {
            likedID = entry.summaries.first(where: { $0.name.contains("我喜欢") })?.id
                ?? entry.summaries.first?.id
            // LX 摘要 ID 是 `id_<specialid>` 形态，剥前缀即分享 ID。
            if let likedID {
                shareID = likedID.hasPrefix("id_") ? String(likedID.dropFirst(3)) : likedID
            }
        } else {
            let lists = try await KugouAPI.shared.userPlaylists(cookie: cookie)
            let liked = lists.first(where: { $0.name.contains("我喜欢") }) ?? lists.first
            likedID = liked?.id
            shareID = liked?.shareSpecialID ?? ""
        }
        guard let likedID else { return [] }
        likedPlaylistIDs[.kugou] = shareID
        let rows = try await KugouAPI.shared.cloudPlaylistSongs(id: likedID, cookie: cookie)
        return rows.compactMap { AccountPlaylistsView.kugouTrack($0) }
        #else
        return []
        #endif
    }

    /// 汽水's liked songs are the account list flagged `isLiked`
    /// （我喜欢的音乐）; the liked playlist id resolves from the
    /// shared list cache when available, mirroring QQ/酷狗.
    private func qishuiTracks() async throws -> [Track] {
        #if os(iOS)
        guard let credential = await qishui.restoredCredential() else { throw FetchError.notSignedIn }
        let account = PlaylistAccountFingerprint.qishui(userId: credential.userId)
        let liked: (id: String, ownerId: String)?
        if let entry = await MainActor.run(body: {
            PlatformPlaylistListCache.shared.entry(platform: .sd, account: account)
        }), let summary = entry.summaries.first(where: \.isLiked) {
            liked = (summary.id, summary.ownerId)
        } else {
            let lists = try await QishuiCatalogService.myPlaylists(credential: credential)
            liked = lists.first(where: \.isLiked).map { ($0.id, $0.ownerId) }
        }
        guard let liked else { return [] }
        likedPlaylistIDs[.qishui] = liked.id
        return try await QishuiCatalogService.playlistDetail(
            id: liked.id, ownerId: liked.ownerId, limit: 1000,
            credential: credential, playlistType: 1
        ).tracks
        #else
        return []
        #endif
    }
}

struct ImportPlaylistSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = LocalPlaylistStore.shared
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
                        .font(.body)
                        .overlay(alignment: .topLeading) {
                            if input.isEmpty {
                                Text("粘贴任意支持平台的歌单链接，或粘贴包含链接的整段文字。也支持其他音乐软件导出的歌单 JSON；网易云、QQ 和酷狗歌曲会保留原平台标识，并由已选 LX 音源负责播放。")
                                    .foregroundStyle(.tertiary)
                                    .padding(.top, 8)
                                    .padding(.trailing, 8)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .allowsHitTesting(false)
                            }
                        }
                }

                Section("汽水音乐") {
                    Text("仅支持导入汽水音乐公开歌单。导入会读取完整曲目列表；播放、歌词和音质统一交给你已启用的 LX 音源，不再调用内置汽水播放接口。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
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
                    Text("歌单只保存到本机，不会修改原音乐软件。支持网易云、QQ 和酷狗的公开歌单链接，也支持从分享文本中自动识别链接及导入 JSON。在线目录只读取公开信息，实际播放仍使用你自己添加的 LX 音源。")
                        .font(.footnote)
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

    @StateObject private var store = LocalPlaylistStore.shared
    @EnvironmentObject private var player: PlayerService
    @Environment(\.dismiss) private var dismiss
    @Environment(\.setTabViewBottomAccessorySuppressed)
    private var setTabViewBottomAccessorySuppressed
    @State private var showRename = false
    @State private var renameText = ""
    @State private var showAddTracks = false
    @State private var playlistQuery = ""
    @State private var isSelectingTracks = false
    @State private var selectedTrackKeys = Set<String>()
    @State private var searchExpanded = false
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    /// 顶栏折叠进度（滚过封面区 0→1）：驱动渐隐顶栏背景与折叠标题。
    @State private var topBarCollapse: CGFloat = 0
    @State private var previewImage: PreviewImage?
    #if os(iOS)
    @State private var showSelectedDownload = false
    @State private var showBatchDownload = false
    #endif

    private var playlist: LocalPlaylist? {
        store.playlist(id: playlistID)
    }

    var body: some View {
        GeometryReader { geometry in
            // 与六个沉浸详情页同一骨架：封面融合背景真全屏，
            // 滚动区全出血，顶栏锚定状态栏+6。官方同步镜像
            // 到本地的云端歌单（各平台）与自建本地歌单共用本页。
            ZStack(alignment: .top) {
                pageBackground

                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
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
                .detailTopBarCollapse(pageWidth: geometry.size.width, progress: $topBarCollapse)

                ArtistTopBar(
                    searchQuery: $playlistQuery,
                    searchExpanded: $searchExpanded,
                    pageWidth: geometry.size.width,
                    title: playlist?.name ?? "",
                    collapseProgress: topBarCollapse,
                    showsActions: playlist != nil,
                    shareContent: OfficialShareContent(
                        url: nil, title: playlist?.name ?? "歌单", coverURL: nil,
                        fallbackText: playlist.map { store.exportText($0) } ?? ""
                    ),
                    menuItems: menuItems,
                    onBack: { dismiss() },
                    searchPlaceholder: "搜索此歌单",
                    searchAccessibilityLabel: "搜索此歌单",
                    shareAccessibilityLabel: "导出歌单",
                    shareCopiedToast: "歌单信息已复制"
                )
                .padding(.top, 6)
                .detailTopBarAnchored(safeAreaTop: geometry.safeAreaInsets.top)
                .padding(.horizontal, 16)
                .frame(width: geometry.size.width)
                .zIndex(20)
            }
        }
        .environment(\.colorScheme, effectiveIsLight ? .light : .dark)
        .environment(\.detailInk, effectiveIsLight ? .black : .white)
        .artistNavigationChromeHidden()
        // MeloX 同款：多选态期间抑制迷你栏 accessory，
        // 退出多选或页面消失时恢复（#114）。
        .onChange(of: isSelectingTracks) { _, isSelecting in
            setTabViewBottomAccessorySuppressed(isSelecting)
        }
        .onDisappear {
            setTabViewBottomAccessorySuppressed(false)
        }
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
        .fullScreenCover(item: $previewImage) { image in
            ImagePreviewViewer(image: image)
        }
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
        // 歌单详情链入口（本地歌单）：进页隐藏底栏 +
        // 迷你播放器，下级页面靠栈深维持，返回列表恢复。
        .playlistChainEntry()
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
                onTapCover: heroCoverURL(playlist).map { url in
                    { previewImage = PreviewImage(url: url, title: playlist.name) }
                }
            )
            if isMirroredLikedPlaylist && heroCoverURL(playlist) == nil {
                LikedHeartHeroMark(pageWidth: pageWidth)
            }
        }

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

        tracksSection(playlist)
    }

    @ViewBuilder
    private func tracksSection(_ playlist: LocalPlaylist) -> some View {
        let filtered = filteredTracks(playlist.tracks)
        VStack(alignment: .leading, spacing: 8) {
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
                .padding(.horizontal, 6)
            }
        }
    }

    /// 多选态标题行：已选计数 + 完成（批量动作在顶栏 … 菜单里）。
    private var selectionHeader: some View {
        HStack(spacing: 8) {
            Text("选择歌曲")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.primary)
            Text("已选 \(selectedTrackKeys.count)")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            Spacer()
            Button("完成") {
                isSelectingTracks = false
                selectedTrackKeys.removeAll()
            }
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Theme.accent)
        }
        .padding(.horizontal, 16)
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
        case "qq", "tx", "kugou", "kg":
            return playlist.name == "我喜欢"
        case "qishui", "sd":
            return playlist.name == "我喜欢" || playlist.name.hasSuffix("喜欢的音乐")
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
