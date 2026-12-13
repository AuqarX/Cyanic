import SwiftUI
import UniformTypeIdentifiers

struct LocalPlaylistsView: View {
    @StateObject private var store = LocalPlaylistStore.shared
    @ObservedObject private var favorites = FavoritesStore.shared
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var settings: SettingsManager
    @State private var showImport = false
    @State private var showCreate = false
    @State private var newName = ""

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                NavigationLink(value: Destination.recents) {
                    recentPlaysRow
                }
                .buttonStyle(.plain)
                NavigationLink(value: Destination.likedSongs) {
                    likedSongsRow
                }
                .buttonStyle(.plain)

                if !favoritePlaylists.isEmpty {
                    favoritePlaylistsSection
                }

                if store.playlists.isEmpty {
                    VStack(spacing: 14) {
                        EmptyStateView(
                            icon: "music.note.list",
                            title: "还没有本地歌单",
                            subtitle: "可以导入其他音乐软件的歌单，或在歌曲页面点“加入歌单”"
                        )
                        Button {
                            showImport = true
                        } label: {
                            Label("导入歌单", systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(.borderedProminent)
                        .frame(minHeight: 44)
                    }
                    .frame(maxWidth: .infinity, minHeight: 460)
                    .padding(.horizontal, Theme.Layout.contentInset)
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(store.playlists) { playlist in
                            NavigationLink(value: Destination.localPlaylist(playlist.id)) {
                                playlistRow(playlist)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button {
                                    Task {
                                        await account.syncLocalPlaylistToOfficialPlaylist(
                                            localPlaylistID: playlist.id
                                        )
                                    }
                                } label: {
                                    Label("同步到官方歌单", systemImage: "arrow.triangle.2.circlepath")
                                }
                                ShareLink(item: store.exportText(playlist)) {
                                    Label("导出歌单", systemImage: "square.and.arrow.up")
                                }
                                Button("删除歌单", role: .destructive) {
                                    store.delete(id: playlist.id)
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    store.delete(id: playlist.id)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, 2)
                }
            }
            .padding(.top, 14)
            PlayerClearanceSpacer()
            // 悬浮小球占右下 72pt：底部多留一段，最后一行
            // 能完整滚出小球下方，不被遮挡。
            Color.clear.frame(height: 72)
        }
        .overlay(alignment: .bottomTrailing) {
            playlistActionBall
                .padding(.trailing, 16)
                .padding(.bottom, 16)
        }
        // 系统原生大标题：顶部左上大字，滚动折叠成导航栏里
        // 居中的小标题（灵动岛下方那一行），滚回顶部恢复。
        .navigationTitle("本地歌单")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Section("切换平台") {
                        ForEach(LXCatalogPlatform.switcherCases) { platform in
                            // 菜单行：图标在前、文字在后（Label 形态），
                            // 不加对勾；选中态以文字加粗 + 图标强调色区分。
                            let selected = platform == (settings.homeRecommendationMode == .netease ? .wy : settings.homeRecommendationPlatform)
                            Button {
                                settings.homeRecommendationMode = platform == .wy ? .netease : .lx
                                settings.homeRecommendationPlatform = platform
                            } label: {
                                Label {
                                    Text(platform.displayName)
                                        .font(.body.weight(selected ? .bold : .regular))
                                } icon: {
                                    PlatformGlyph(platform: platform, size: 20)
                                        .foregroundStyle(selected ? Theme.accent : .primary)
                                }
                            }
                        }
                    }
                } label: {
                    HomePlatformBadge(
                        platform: settings.homeRecommendationMode == .netease ? .wy : settings.homeRecommendationPlatform
                    )
                }
                .accessibilityLabel("切换平台")
            }
#if os(iOS)
            .echoCircleItem()
#endif
            ToolbarItem(placement: .topBarTrailing) {
                EchoAvatarButton()
            }
#if os(iOS)
            .echoCircleItem()
#endif
        }
        .sheet(isPresented: $showImport) {
            ImportPlaylistSheet()
        }
        .alert("新建本地歌单", isPresented: $showCreate) {
            TextField("歌单名称", text: $newName)
            Button("创建") {
                _ = store.create(name: newName)
                newName = ""
            }
            Button("取消", role: .cancel) { newName = "" }
        }
    }

    /// 导入/新建入口：右下悬浮液态玻璃小球（+ 号），走系统
    /// 原生 Menu 呈现——菜单由系统从小球处胀开形变、液态
    /// 玻璃材质连续过渡，收起缩回小球，与详情页 ••• 系统
    /// 菜单的展开效果一致（iOS 26 起 menus 从液态玻璃控件
    /// 流出形变，WWDC25「Build a SwiftUI app with the new
    /// design」）。选中后走原有 sheet/alert 流程。位置锚定
    /// 安全区右下：系统底栏与迷你播放器 accessory 的高度已
    /// 计入安全区，小球恒在其上方 16pt，底栏收缩/展开、
    /// 迷你播放器出现/消失时随安全区平滑移动、不重叠；只
    /// 挂在本页上，push 进详情页后随本页一同被盖住、不出现。
    private var playlistActionBall: some View {
        Menu {
            Button {
                showImport = true
            } label: {
                Label("导入歌单", systemImage: "square.and.arrow.down")
            }
            Button {
                showCreate = true
            } label: {
                Label("新建本地歌单", systemImage: "plus")
            }
        } label: {
            ballLabel
        }
        .accessibilityLabel("导入或新建歌单")
        .accessibilityHint("展开导入与新建选项")
    }

    @ViewBuilder
    private var ballLabel: some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            Image(systemName: "plus")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 56, height: 56)
                .contentShape(Circle())
                .glassEffect(.regular.interactive(), in: Circle())
        } else {
            // 旧系统无原生玻璃：自绘玻璃小球，菜单仍走系统 Menu。
            Image(systemName: "plus")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 56, height: 56)
                .artistGlass(interactive: true, in: Circle())
                .overlay(Circle().strokeBorder(.primary.opacity(0.16), lineWidth: 0.8))
                .contentShape(Circle())
        }
    }

    /// 本机收藏的歌单：来自「收藏到本地」的在线歌单，离线也能直接进入。
    private var favoritePlaylists: [FavoriteCollection] {
        favorites.items.filter { $0.kind == .playlist }
    }

    private var favoritePlaylistsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("收藏的歌单")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(favoritePlaylists.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, Theme.Layout.contentInset)

            LazyVStack(spacing: 10) {
                ForEach(favoritePlaylists) { item in
                    if let destination = favoriteDestination(item) {
                        NavigationLink(value: destination) {
                            favoritePlaylistRow(item)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("取消收藏", role: .destructive) {
                                favorites.remove(item)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
        .padding(.top, 4)
    }

    private func favoritePlaylistRow(_ item: FavoriteCollection) -> some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: item.coverURL?.resizedImageURL(160)) {
                Color.primary.opacity(0.08)
                    .overlay {
                        Image(systemName: "music.note.list")
                            .foregroundStyle(.secondary)
                    }
            }
            .frame(width: 58, height: 58)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text([item.subtitle, favoritePlatformName(item.source)]
                        .compactMap { $0 }
                        .joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(10)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(Rectangle())
    }

    private func favoritePlatformName(_ source: String) -> String {
        LXCatalogPlatform.displayName(for: source)
    }

    private func favoriteDestination(_ item: FavoriteCollection) -> Destination? {
        let source = item.source.lowercased()
        let netease = ["wy", "163", "netease", "neteasecloudmusic", "cloudmusic"]
        if netease.contains(source), let id = Int(item.providerID) {
            return .playlist(id)
        }
        switch source {
        case "kg", "kugou":
            return .lxPlaylist(source: .kg, id: item.providerID)
        case "tx", "qq", "qqmusic", "qq-music":
            return .lxPlaylist(source: .tx, id: item.providerID)
        case "sd", "soda", "qishui":
            return .lxPlaylist(source: .sd, id: item.providerID)
        default:
            return nil
        }
    }

    private var recentPlaysRow: some View {
        HStack(spacing: 14) {
            Image(systemName: "clock.fill")
                .font(.system(size: 25, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 68, height: 68)
                .background(
                    LinearGradient(
                        colors: [Color.blue.opacity(0.85), Color.cyan.opacity(0.7)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
            VStack(alignment: .leading, spacing: 5) {
                Text("最近播放")
                    .font(.headline)
                    .foregroundStyle(.primary)
                Text("播放过的歌曲")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, Theme.Layout.contentInset)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("最近播放")
    }

    private var likedSongsRow: some View {
        HStack(spacing: 14) {
            Image(systemName: "heart.fill")
                .font(.system(size: 25, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 68, height: 68)
                .background(
                    LinearGradient(
                        colors: [Theme.accent, Theme.accent.opacity(0.62)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )

            VStack(alignment: .leading, spacing: 5) {
                Text("我喜欢的音乐")
                    .font(.headline)
                    .foregroundStyle(.primary)
                Text(likedSongsSubtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, Theme.Layout.contentInset)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("我喜欢的音乐，\(likedSongsSubtitle)")
    }

    private var likedSongsSubtitle: String {
        guard account.isLoggedIn else {
            let local = FavoritesStore.shared.tracks.count
            return local == 0 ? "红心歌曲保存在本机，登录网易云可同步" : "\(local) 首 · 本地收藏"
        }
        let count = account.likedTrackIDs.count
        return count == 0 ? "暂无红心歌曲" : "\(count) 首红心歌曲 · 云端同步"
    }

    private func playlistRow(_ playlist: LocalPlaylist) -> some View {
        HStack(spacing: 12) {
            if playlist.sourceName != nil || playlist.remoteSource != nil {
                ImportedPlaylistCover(playlist: playlist)
            } else {
                CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(160), animated: false)
                    .frame(width: 68, height: 68)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        if playlist.coverURL == nil {
                            Image(systemName: "music.note.list")
                                .font(.title2)
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(playlist.name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(["\(playlist.tracks.count) 首", playlist.sourceName]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(Rectangle())
    }
}

/// Rotates an imported playlist through its own track covers and marks the source.
private struct ImportedPlaylistCover: View {
    let playlist: LocalPlaylist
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
                .frame(width: 68, height: 68)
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
        .frame(width: 68, height: 68)
        .task(id: covers.map(\.absoluteString).joined(separator: "|")) {
            guard covers.count > 1 else { return }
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

/// 我喜欢的音乐: one tab per signed-in platform (网易云 / QQ 音乐 / 酷狗) plus 本地. Every tab
/// re-fetches its platform's liked list when opened, so all platforms stay in sync automatically.
struct LikedSongsView: View {
    enum Source: String, CaseIterable, Identifiable {
        case netease = "网易云"
        case qq = "QQ 音乐"
        case kugou = "酷狗"
        case local = "本地"
        var id: String { rawValue }

        var lxPlatform: LXCatalogPlatform? {
            switch self {
            case .netease: return .wy
            case .qq: return .tx
            case .kugou: return .kg
            case .local: return nil
            }
        }
    }

    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore
    @Environment(\.openLogin) private var openLogin

    @ObservedObject private var favorites = FavoritesStore.shared
    @State private var source: Source?
    @State private var tracksBySource: [Source: [Track]] = [:]
    @State private var query = ""
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var searchExpanded = false
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    @State private var previewImage: PreviewImage?
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @State private var showDownloadOptions = false
    #endif

    private var availableSources: [Source] {
        var result: [Source] = []
        if account.isLoggedIn { result.append(.netease) }
        if qqMusic.isLoggedIn { result.append(.qq) }
        if kugou.isLoggedIn { result.append(.kugou) }
        result.append(.local)
        return result
    }

    private var current: Source { source.flatMap { availableSources.contains($0) ? $0 : nil } ?? availableSources[0] }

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
        current == .local ? favorites.tracks : (tracksBySource[current] ?? [])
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
                            isPlayEnabled: !visibleTracks.isEmpty,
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
                .refreshable { await load(force: true) }

                ArtistTopBar(
                    searchQuery: $query,
                    searchExpanded: $searchExpanded,
                    pageWidth: geometry.size.width,
                    showsActions: true,
                    shareText: "我喜欢的音乐 · \(current.rawValue)",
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
        .task(id: "\(current.rawValue)-\(account.likedTrackIDs.count)-\(qqMusic.sessionRevision)-\(kugou.sessionRevision)") {
            await load(force: false)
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

            if isLoading && tracks.isEmpty {
                DetailLoadingState(text: "正在读取\(current.rawValue)红心歌曲")
            } else if let errorMessage, tracks.isEmpty {
                ErrorStateView(message: errorMessage) { Task { await load(force: true) } }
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
                TrackListView(
                    tracks: visibleTracks,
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
        guard !visibleTracks.isEmpty else {
            ToastCenter.shared.show(String(localized: "暂无可播放歌曲"))
            return
        }
        player.play(tracks: shuffled ? visibleTracks.shuffled() : visibleTracks, source: .none)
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
            ToastCenter.shared.show(String(localized: "暂无可下载歌曲"))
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
        guard target != .local else { errorMessage = nil; return }
        if !force, tracksBySource[target] != nil { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let fetched: [Track]
            switch target {
            case .netease:
                if force { await account.refreshLibrary() } else { await account.refreshForOpen() }
                fetched = try await neteaseTracks()
            case .qq:
                fetched = try await qqTracks()
            case .kugou:
                fetched = try await kugouTracks()
            case .local:
                fetched = []
            }
            tracksBySource[target] = fetched
        } catch {
            errorMessage = "\(target.rawValue)红心歌曲暂时无法读取，请稍后重试"
        }
    }

    private func neteaseTracks() async throws -> [Track] {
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
        guard let cookie = qqMusic.cookie else { return [] }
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
        return try await LXCatalogService.playlistDetail(source: .tx, id: likedID).tracks
        #else
        return []
        #endif
    }

    /// 酷狗's liked songs are the cloud list named 我喜欢.
    private func kugouTracks() async throws -> [Track] {
        #if os(iOS)
        guard let cookie = await kugou.cookieWithDevice() else { return [] }
        let likedID: String?
        let account = PlaylistAccountFingerprint.cookie(platform: .kg, cookie: cookie)
        if let entry = await MainActor.run(body: {
            PlatformPlaylistListCache.shared.entry(platform: .kg, account: account)
        }) {
            likedID = entry.summaries.first(where: { $0.name.contains("我喜欢") })?.id
                ?? entry.summaries.first?.id
        } else {
            let lists = try await KugouAPI.shared.userPlaylists(cookie: cookie)
            likedID = lists.first(where: { $0.name.contains("我喜欢") })?.id ?? lists.first?.id
        }
        guard let likedID else { return [] }
        let rows = try await KugouAPI.shared.cloudPlaylistSongs(id: likedID, cookie: cookie)
        return rows.compactMap { AccountPlaylistsView.kugouTrack($0) }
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
    @State private var showRename = false
    @State private var renameText = ""
    @State private var showAddTracks = false
    @State private var playlistQuery = ""
    @State private var isSelectingTracks = false
    @State private var selectedTrackKeys = Set<String>()
    @State private var searchExpanded = false
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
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

                ArtistTopBar(
                    searchQuery: $playlistQuery,
                    searchExpanded: $searchExpanded,
                    pageWidth: geometry.size.width,
                    showsActions: playlist != nil,
                    shareText: playlist.map { store.exportText($0) } ?? "",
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
        .alert("重命名歌单", isPresented: $showRename) {
            TextField("歌单名称", text: $renameText)
            Button("保存") { store.rename(id: playlistID, name: renameText) }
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
            shareText: store.exportText(playlist),
            shareLabel: "导出歌单",
            onShuffle: { player.play(tracks: playlist.tracks.shuffled(), source: .none) },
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
                    ToastCenter.shared.show(String(localized: "暂无可播放歌曲"))
                } else {
                    player.play(tracks: playlist.tracks, source: .none)
                }
            },
            ArtistMenuItem(id: "shuffle", title: "随机播放", systemImage: "shuffle") {
                if playlist.tracks.isEmpty {
                    ToastCenter.shared.show(String(localized: "暂无可播放歌曲"))
                } else {
                    player.play(tracks: playlist.tracks.shuffled(), source: .none)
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
