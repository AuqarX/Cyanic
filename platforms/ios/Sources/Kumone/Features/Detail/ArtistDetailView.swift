import SwiftUI

struct ArtistDetailView: View {
    let artistID: Int
    /// 种子名/头像（#137 C9）：入口卡片携带，进页
    /// 首帧即有 Hero（照片走已驻留种子图），官方
    /// 数据到达后无缝替换；无种子时保持原转圈态。
    var seedName: String? = nil
    var seedAvatarURL: URL? = nil

    @State private var artist: ArtistSummary?
    @State private var hotSongs: [Track] = []
    @State private var albums: [AlbumSummary] = []
    @State private var epsAndSingles: [AlbumSummary] = []
    /// 专辑分页已请求的原始条数（build128）：完整专辑页
    /// 以此为续拉偏移，不重复请求已拉页。
    @State private var albumsRawLoaded = 0
    /// 插件简介（阶段4）：插件只回 briefDesc，
    /// 无全文简介能力；简介 sheet 以此为准、
    /// 缺失时回退 artist.briefDesc，不编造全文。
    @State private var fullBrief: String?
    @State private var similar: [ArtistSummary] = []
    @State private var isFollowed = false
    @State private var isUpdatingFollow = false
    @State private var isLoading = true
    /// 阶段4：网易云插件未启用空态（种子 Hero
    /// 不呈现、不发请求），与加载失败分开。
    @State private var isPluginUnavailable = false
    @State private var errorMessage: String?
    @State private var previewImage: PreviewImage?
    @State private var pageWidth: CGFloat = 0
    @State private var searchQuery = ""
    @State private var searchExpanded = false
    /// 页内搜索全量曲目（build131）：搜索过滤只认
    /// hotSongs（官方热门预览子集）时，全部歌曲里
    /// 有、热门子集里没有的歌（如周杰伦《发如雪》）
    /// 会误报「没有找到」。搜索展开时按官方
    /// /artist/songs 分页补齐全部歌曲，过滤与点播
    /// 队列都以全量为准；补齐完成前不下「没有
    /// 找到」结论。
    @State private var allSongs: [Track] = []
    @State private var allSongsExhausted = false
    @State private var isLoadingAllSongs = false
    @State private var allSongsLoadFailed = false
    @State private var allSongsNextOffset = 0
    /// 全量补齐代次：load() 重置时递增，旧补齐
    /// 循环在代次变化后立即退出不写状态，防刷新
    /// 与补齐并发时旧页串入新语料。
    @State private var allSongsLoadGeneration = 0
    /// 专辑分页是否已拉完（搜索空态判定用）：专辑
    /// 在 load() 后段逐页拉取，未拉完时专辑匹配
    /// 结果不完整，同样不下「没有找到」结论。
    @State private var albumsLoaded = false
    /// 全量曲目搜索索引（小写 name/album，与
    /// allSongs 等长、随分页追加增量补齐，输入时
    /// 只做 contains 扫描，不逐键重建）。
    @State private var allSongsSearchIndex: [(name: String, album: String)] = []
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    @Environment(\.detailInk) private var ink
    @State private var showInfo = false

    private var player: PlayerService { PlayerService.shared }
    @Environment(AccountStore.self) private var account
    private var favorites = FavoritesStore.shared
    private var cloudFavorites = CloudFavoriteStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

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

    /// 搜索过滤数据源（build131）：全量曲目 allSongs
    /// （分页补齐中随到随过滤），不再只过滤热门
    /// 子集 hotSongs。索引已预小写化，逐键只做
    /// contains 扫描，不逐键重建索引。
    private var filteredSongs: [Track] {
        guard isSearching else { return hotSongs }
        let query = trimmedQuery.lowercased()
        return zip(allSongs, allSongsSearchIndex).compactMap { track, index in
            index.name.contains(query) || index.album.contains(query) ? track : nil
        }
    }

    /// 搜索全量是否已可下结论：全部歌曲分页耗尽
    /// 且专辑分页拉完。任一未完时空结果只呈现
    /// 加载态，不呈现「没有找到」。
    private var searchCorpusComplete: Bool {
        allSongsExhausted && albumsLoaded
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

    init(
        artistID: Int,
        seedName: String? = nil,
        seedAvatarURL: URL? = nil
    ) {
        self.artistID = artistID
        self.seedName = seedName
        self.seedAvatarURL = seedAvatarURL
    }

    var body: some View {
        GeometryReader { geometry in
            // 顶栏分享内容与菜单项在页面层算一次（详情页
            // 滑动治理）：折叠进度逐帧变化时顶栏闭包
            // 不再重建 URL、菜单数组与导出文本。
            let topBarShareContent = OfficialShareLinkBuilder.artistContent(
                                        platform: .wy,
                                        id: String(artistID),
                                        name: artist?.name ?? seedName ?? "网易云音乐",
                                        coverURL: artist?.picUrl?.resizedImageURL(512) ?? seedAvatarURL
                                    )
            let topBarMenuItems = menuItems
            // 内容层尊重安全区：只有背景（ArtistFusedBackground 内部
            // ignoresSafeArea）与滚动区帧（detailFullBleedScroll）
            // 延伸到屏幕边缘，顶栏与内容留在安全区内。
            ZStack(alignment: .top) {
                // #137 C9：官方头像未到时背景先用种子
                // 头像取色，zoom 首帧背景即歌手色调。
                ArtistFusedBackground(imageURL: artist?.picUrl?.resizedImageURL(512) ?? seedAvatarURL, isLight: $immersiveIsLight)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.wide) {
                        if let artist {
                            content(artist, pageWidth: geometry.size.width)
                        } else if isPluginUnavailable {
                            PlatformUnavailableView(platformName: "网易云音乐")
                                .frame(minHeight: 520)
                        } else if isLoading, let seedName, !seedName.isEmpty {
                            seedContent(name: seedName, pageWidth: geometry.size.width)
                        } else if isLoading {
                            loadingState
                        } else if let errorMessage {
                            ErrorStateView(message: errorMessage) {
                                Task { await load() }
                            }
                            .frame(minHeight: 520)
                        }

                        PlayerClearanceSpacer()
                    }
                    // 内容宽度钉死为页面宽，任何子视图的固有尺寸
                    // 都不能把画布撑出屏幕。
                    .frame(width: geometry.size.width)
                    // 补偿滚动区顶部内容 inset，Hero 顶到屏幕最上沿。
                    .padding(.top, -scrollTopInset)
                }
                .detailFullBleedScroll(topInset: $scrollTopInset)
                // 折叠锚点：大名静止顶边按照片高估算
                // （照片高 - 180），小标题在其进入顶
                // 栏区后渐入。
                .detailTopBarCollapseHost(pageWidth: geometry.size.width, safeAreaTop: geometry.safeAreaInsets.top, heroTitleTop: (isCompact ? 580 : 560) - 180) { progress in

                ArtistTopBar(
                    searchQuery: $searchQuery,
                    searchExpanded: $searchExpanded,
                    pageWidth: geometry.size.width,
                    title: artist?.name ?? seedName ?? "",
                    collapseProgress: progress,
                    showsActions: artist != nil,
                    shareContent: topBarShareContent,
                    menuItems: topBarMenuItems,
                    onBack: { dismiss() }
                )
                }
            }
            .onAppear { pageWidth = geometry.size.width }
            .onChange(of: geometry.size.width) { pageWidth = $0 }
        }
        .environment(\.colorScheme, immersiveIsLight ? .light : .dark)
        .environment(\.detailInk, immersiveIsLight ? .black : .white)
        .publishDetailBackdrop(isLight: immersiveIsLight)
        .artistNavigationChromeHidden()
        .task(id: "\(artistID)-\(LXCatalogPlatform.wy.isPluginAvailable)") {
            await load()
        }
        .onChange(of: searchExpanded) { _, expanded in
            // 搜索展开即补齐全部歌曲（build131）：
            // 过滤与队列都以全量为准，不等用户输完
            // 才开始拉。
            if expanded {
                Task { await loadAllSongsForSearch() }
            }
        }
        .sheet(isPresented: $showInfo) {
            if let artist {
                ArtistInfoSheet(
                    name: artist.name,
                    imageURL: artist.picUrl?.resizedImageURL(512),
                    alias: artist.alias.isEmpty ? nil : artist.alias.joined(separator: " / "),
                    detailLine: "\(artist.musicSize) 首歌曲 · \(artist.albumSize) 张专辑",
                    brief: fullBrief ?? artist.briefDesc
                )
            }
        }
        #if os(iOS)
        .fullScreenCover(item: $previewImage) { image in
            ImagePreviewViewer(image: image)
        }
        #endif
    }

    // MARK: - … menu (glass card items, all wired to real actions)

    private var menuItems: [ArtistMenuItem] {
        [
            ArtistMenuItem(id: "info", title: "艺人简介", systemImage: "info.circle") {
                showInfo = true
            },
            ArtistMenuItem(
                id: "follow",
                title: isFollowed ? "取消关注" : "关注歌手",
                systemImage: isFollowed ? "star.fill" : "star"
            ) {
                if isUpdatingFollow {
                    FeedbackCenter.shared.show(String(localized: "正在更新关注状态"), kind: .info)
                } else if account.isLoggedIn {
                    toggleFollow()
                } else {
                    FeedbackCenter.shared.show(String(localized: "登录后可关注歌手"), kind: .failure)
                }
            },
            ArtistMenuItem(
                id: "playHot",
                title: "播放热门歌曲",
                systemImage: "play.fill",
                showsDividerBefore: true
            ) {
                if hotSongs.isEmpty {
                    FeedbackCenter.shared.show(String(localized: "暂无热门歌曲"), kind: .failure)
                } else {
                    playHot(shuffled: false)
                }
            },
            ArtistMenuItem(
                id: "shuffle",
                title: "随机播放",
                systemImage: "shuffle"
            ) {
                if hotSongs.isEmpty {
                    FeedbackCenter.shared.show(String(localized: "暂无热门歌曲"), kind: .failure)
                } else {
                    playHot(shuffled: true)
                }
            },
            ArtistMenuItem(
                id: "refresh",
                title: "刷新",
                systemImage: "arrow.clockwise",
                showsDividerBefore: true
            ) {
                Task {
                    await load()
                    if errorMessage != nil {
                        FeedbackCenter.shared.show("刷新失败，已保留当前内容", kind: .failure)
                    } else {
                        FeedbackCenter.shared.show("已刷新", kind: .success)
                    }
                }
            }
        ]
    }

    // MARK: - Content

    @ViewBuilder
    private func content(_ artist: ArtistSummary, pageWidth: CGFloat) -> some View {
        hero(artist, pageWidth: pageWidth)

        if isSearching {
            searchResults
        } else {
            if let latestRelease {
                ArtistLatestReleaseCard(album: latestRelease,
                                        artistDestination: .artist(artistID, seedName: artist.name, seedAvatarURL: artist.picUrl?.resizedImageURL(512)))
                    .padding(.horizontal, Theme.Spacing.page)
            }

            if !hotSongs.isEmpty {
                hotSongsSection(artist, tracks: Array(hotSongs.prefix(8)),
                                showsChevron: artist.musicSize > 8 || hotSongs.count > 8)
            }

            if !albums.isEmpty {
                albumSection(title: "专辑", albums: albums,
                             allAlbums: albums, epOnly: false,
                             showsAllBar: true)
            }

            if !epsAndSingles.isEmpty {
                albumSection(title: "EP 与单曲", albums: epsAndSingles,
                             allAlbums: epsAndSingles, epOnly: true,
                             showsAllBar: true)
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
            if allSongsLoadFailed {
                // 全量补齐中途失败：不下「没有找到」
                // 结论，给重试入口（已加载部分无匹配
                // 不代表全量无匹配）。
                VStack(spacing: Theme.Spacing.lg) {
                    Text("全部歌曲加载失败")
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.secondary)
                    Button("重新加载") {
                        Task { await loadAllSongsForSearch() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, minHeight: 260)
            } else if !searchCorpusComplete {
                // 全量未补齐：呈现加载态，补齐完成前
                // 不呈现「没有找到」（build131）。
                VStack(spacing: Theme.Spacing.xl) {
                    ProgressView()
                        .tint(ink)
                    Text("正在载入全部歌曲…")
                        .font(AppFont.font(size: 14, weight: .medium))
                        .foregroundColor(ink.opacity(0.72))
                }
                .frame(maxWidth: .infinity, minHeight: 260)
            } else {
                EmptyStateView(icon: "magnifyingglass", title: "没有找到相关内容")
                    .frame(minHeight: 260)
            }
        } else {
            if !songs.isEmpty, let artist {
                hotSongsSection(artist, tracks: songs, showsChevron: false,
                                queueTracks: allSongs)
            }
            if !matchedAlbums.isEmpty {
                albumSection(title: "专辑", albums: matchedAlbums,
                             allAlbums: albums, epOnly: false,
                             showsAllBar: false)
            }
            if !matchedEPs.isEmpty {
                albumSection(title: "EP 与单曲", albums: matchedEPs,
                             allAlbums: epsAndSingles, epOnly: true,
                             showsAllBar: false)
            }
            if isLoadingAllSongs {
                HStack(spacing: Theme.Spacing.md) {
                    ProgressView()
                    Text("正在载入全部歌曲…")
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.Spacing.xl)
            }
        }
    }

    /// 种子 Hero（#137 C9）：官方数据未到时以入口
    /// 携带的名/头像先行呈现与正式 Hero 同几何的
    /// 头图（照片走种子图同帧上屏），下方给载入
    /// 指示；数据到达后整体换正式内容，Hero 几何
    /// 一致不跳版。按钮行保持正式形态但禁用，
    /// 不给假数据（副信息/计数一律不编）。
    @ViewBuilder
    private func seedContent(name: String, pageWidth: CGFloat) -> some View {
        ArtistHeroView(
            imageURL: seedAvatarURL,
            width: isCompact ? pageWidth : min(920, max(0, pageWidth - Theme.Layout.contentInset * 2)),
            name: name,
            buttons: [
                ArtistHeroButton(id: "info", systemImage: "info", isDisabled: true, accessibilityLabel: "艺人简介") {},
                ArtistHeroButton(id: "play", systemImage: "play.fill", isProminent: true,
                                 isDisabled: true, accessibilityLabel: "播放热门歌曲") {},
                ArtistHeroButton(id: "follow", systemImage: "star",
                                 isDisabled: true, accessibilityLabel: "关注歌手") {}
            ],
            isCompact: isCompact,
            onTapPhoto: nil
        )
        .padding(.horizontal, isCompact ? 0 : Theme.Layout.contentInset)
        .padding(.top, isCompact ? 0 : 16)
        .frame(maxWidth: .infinity)

        HStack(spacing: Theme.Spacing.md) {
            ProgressView()
                .tint(ink)
            Text("正在载入歌手")
                .font(AppFont.font(size: 14, weight: .medium))
                .foregroundColor(ink.opacity(0.72))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Spacing.xl)
    }

    private func hero(_ artist: ArtistSummary, pageWidth: CGFloat) -> some View {
        ArtistHeroView(
            imageURL: artist.picUrl?.resizedImageURL(1024),
            width: isCompact ? pageWidth : min(920, max(0, pageWidth - Theme.Layout.contentInset * 2)),
            name: artist.name,
            subtitle: artist.alias.isEmpty ? nil : artist.alias.joined(separator: " / "),
            detailLine: "\(artist.musicSize) 首歌曲 · \(artist.albumSize) 张专辑",
            buttons: [
                ArtistHeroButton(id: "info", systemImage: "info", accessibilityLabel: "艺人简介") {
                    showInfo = true
                },
                ArtistHeroButton(id: "play", systemImage: "play.fill", isProminent: true,
                                 isDisabled: hotSongs.isEmpty, accessibilityLabel: "播放热门歌曲") {
                    playHot(shuffled: false)
                },
                ArtistHeroButton(id: "follow", systemImage: isFollowed ? "star.fill" : "star",
                                 isDisabled: isUpdatingFollow,
                                 accessibilityLabel: isFollowed ? "取消关注" : "关注歌手") {
                    if account.isLoggedIn {
                        toggleFollow()
                    } else {
                        FeedbackCenter.shared.show(String(localized: "登录后可关注歌手"), kind: .failure)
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

    private func hotSongsSection(_ artist: ArtistSummary, tracks: [Track], showsChevron: Bool,
                                 queueTracks: [Track]? = nil) -> some View {
        // 点播队列（build131）：非搜索态为热门列表；
        // 搜索态为全部歌曲全量（详情完整曲目），
        // 点中过滤行按出现次序映射回队列位置。
        let queue = queueTracks ?? hotSongs
        return VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            ArtistSectionTitle(title: "歌曲排行", destination: showsChevron
                ? .artistAllSongs(artistID: artistID, artistName: artist.name,
                                  tracks: [],
                                  totalCount: artist.musicSize > 0 ? artist.musicSize : nil,
                                  backgroundURL: artist.picUrl?.resizedImageURL(512))
                : nil)
                .padding(.horizontal, Theme.Spacing.page)

            LazyVStack(spacing: Theme.Spacing.none) {
                // #137 C4：行身份与高亮按出现序——同曲
                // 重复出现时身份不碰撞、高亮只落在正
                // 在播的那一处（队列同源时按出现序，
                // 跨列表回退首个出现）。
                let rowIDs = occurrenceRowIDs(for: tracks)
                let rowOrdinals = occurrenceOrdinals(for: tracks)
                let currentKey = player.currentTrack?.playbackKey
                let currentOrdinal = currentOccurrenceOrdinal(queue: queue)
                ForEach(Array(rowIDs.enumerated()), id: \.element) { pair in
                    let index = pair.offset
                    let track = tracks[index]
                    let rowKey = track.playbackKey
                    let rowOrdinal = rowOrdinals[index]
                    let isCurrent = rowKey == currentKey
                        && rowOrdinal == currentOrdinal
                    TrackRow(
                        track: track, playbackKey: rowKey, index: index + 1, style: .artist,
                        isCurrent: isCurrent,
                        isPlayingCurrent: isCurrent && player.isPlaying && !player.showNowPlaying,
                        servedQuality: isCurrent ? player.servedQuality : nil,
                        isLocallyFavorite: favorites.contains(key: rowKey),
                        isCloudFavorite: cloudFavorites.displayContains(playbackKey: rowKey, track: track),
                        onToggleFavorite: { toggleTrackFavoriteWithToast(track) }
                    ) {
                        // 队列恒为分区完整列表（搜索态为全部
                        // 歌曲全量）：页内搜索只是视图过滤，
                        // 点中过滤行按出现次序映射回队列的
                        // 对应位置（#137 C4 与行身份同序）。
                        player.play(tracks: queue,
                                    source: .artist(artistID),
                                    startAtIndex: queueOccurrenceIndex(
                                        queue: queue, key: track.playbackKey,
                                        ordinal: rowOrdinal),
                                    context: .artist(id: artistID, name: artist.name))
                    }
                    .equatable()
                    if index < tracks.count - 1 {
                        Divider()
                            .padding(.leading, 86)
                            .padding(.trailing, Theme.Spacing.page)
                    }
                }
            }
            .padding(.horizontal, Theme.Spacing.sm)

            if showsChevron {
                // 预览下方「全部 N 首歌曲」入口（build126）：
                // N 为官方总量 musicSize，点按进全量分页列表。
                NavigationLink(value: Destination.artistAllSongs(
                    artistID: artistID, artistName: artist.name,
                    tracks: [],
                    totalCount: artist.musicSize > 0 ? artist.musicSize : nil,
                    backgroundURL: artist.picUrl?.resizedImageURL(512))) {
                    // build128：居中磨砂条，点按行为不变。
                    DetailAllCountBar(text: artist.musicSize > 0
                        ? "全部 \(artist.musicSize) 首歌曲"
                        : "全部歌曲")
                        .padding(.horizontal, Theme.Spacing.page)
                        .padding(.vertical, Theme.Spacing.md)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func albumSection(title: String, albums list: [AlbumSummary],
                              allAlbums: [AlbumSummary], epOnly: Bool,
                              showsAllBar: Bool) -> some View {
        // 完整专辑页目的地（build128）：种子为本分类全量
        // 已加载列表，续拉偏移为专辑分页原始条数；标题
        // 箭头与下方「全部 N 张」条共用同一目的地。
        let destination = Destination.artistAlbums(
            artistID: artistID, title: title, albums: allAlbums,
            totalCount: allAlbums.count, seedRawOffset: albumsRawLoaded,
            epOnly: epOnly,
            backgroundURL: artist?.picUrl?.resizedImageURL(512))
        return VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
            ArtistSectionTitle(title: title, destination: destination)
            .padding(.horizontal, Theme.Spacing.page)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: Theme.Spacing.page) {
                    ForEach(list) { album in
                        ArtistAlbumShelfCard(album: album,
                                             artistDestination: .artist(artistID, seedName: artist?.name, seedAvatarURL: artist?.picUrl?.resizedImageURL(512)))
                    }
                }
                .padding(.horizontal, Theme.Spacing.page)
            }

            if showsAllBar {
                NavigationLink(value: destination) {
                    DetailAllCountBar(text: epOnly
                        ? "全部 \(allAlbums.count) 张 EP 与单曲"
                        : "全部 \(allAlbums.count) 张专辑")
                        .padding(.horizontal, Theme.Spacing.page)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var similarSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
            ArtistSectionTitle(title: "相似歌手")
                .padding(.horizontal, Theme.Spacing.page)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: Theme.Spacing.page) {
                    ForEach(similar) { sim in
                        NavigationLink(value: Destination.artist(sim.id, seedName: sim.name, seedAvatarURL: sim.picUrl?.resizedImageURL(512))) {
                            VStack(spacing: Theme.Spacing.md) {
                                CachedAsyncImage(url: sim.picUrl?.resizedImageURL(256))
                                    .frame(width: 88, height: 88)
                                    .clipShape(Circle())
                                    .overlay(Circle().strokeBorder(ink.opacity(0.12), lineWidth: 0.8))
                                    .libraryZoomSource(Destination.artist(sim.id, seedName: nil, seedAvatarURL: nil).zoomSourceID)
                                Text(sim.name)
                                    .font(AppFont.font(size: 13, weight: .medium))
                                    .foregroundColor(ink)
                                    .lineLimit(1)
                            }
                            .frame(width: 88)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.interactiveCard)
                        .artistContextMenu(ArtistMenuModel(
                            name: sim.name,
                            avatarURL: sim.picUrl?.resizedImageURL(256),
                            destination: .artist(sim.id, seedName: sim.name, seedAvatarURL: sim.picUrl?.resizedImageURL(512)),
                            platform: .wy,
                            artistID: String(sim.id),
                            isFollowed: {
                                OfficialCollectionsService.entityDisplayCollected(
                                    kind: .artist, platform: .wy,
                                    providerID: String(sim.id),
                                    officialState: sim.followed)
                            },
                            toggleFollow: {
                                let target = !OfficialCollectionsService.entityDisplayCollected(
                                    kind: .artist, platform: .wy,
                                    providerID: String(sim.id),
                                    officialState: sim.followed)
                                OfficialCollectionsService.setEntityCollected(
                                    kind: .artist, platform: .wy,
                                    providerID: String(sim.id),
                                    name: sim.name, coverURL: sim.picUrl,
                                    subtitle: LXCatalogPlatform.wy.displayName,
                                    collected: target)
                            },
                            fetchHotTracks: {
                                await ArtistHotTracks.fetch(
                                    platform: .wy, name: sim.name,
                                    artistID: String(sim.id))
                            },
                            shareContent: OfficialShareLinkBuilder.artistContent(
                                platform: .wy, id: String(sim.id), name: sim.name,
                                coverURL: sim.picUrl?.resizedImageURL(512)),
                            playSource: .artist(sim.id),
                            playContext: .artist(id: sim.id, name: sim.name)))
                    }
                }
                .padding(.horizontal, Theme.Spacing.page)
            }
        }
    }

    private func playHot(shuffled: Bool) {
        guard let artist, !hotSongs.isEmpty else { return }
        player.play(tracks: hotSongs,
                    source: .artist(artistID),
                    startAtIndex: nil,
                    context: .artist(id: artistID, name: artist.name),
                    shuffleOrder: shuffled)
    }

    // MARK: - Loading / actions (unchanged logic)

    /// 页内搜索全量补齐（build131）：按官方
    /// /artist/songs 分页（与全部歌曲页同一加载
    /// 口径：偏移按服务端原始行数推进、more=false
    /// 或空页判耗尽、playbackKey 去重）拉到耗尽，
    /// 逐页发布、索引增量补齐，搜索结果随到随
    /// 更新。失败保留已加载部分并标记失败（空态
    /// 给重试，不误报「没有找到」）；已耗尽时
    /// 直接返回。搜索收起不取消补齐（下次展开
    /// 直接可用），页面销毁时任务随视图取消。
    private func loadAllSongsForSearch() async {
        guard !isLoadingAllSongs, !allSongsExhausted else { return }
        let generation = allSongsLoadGeneration
        isLoadingAllSongs = true
        allSongsLoadFailed = false
        defer {
            if generation == allSongsLoadGeneration { isLoadingAllSongs = false }
        }
        var seen = Set(allSongs.map(\.playbackKey))
        // 页数上限防失控（50 首/页 × 200 页 = 10000
        // 首，正常歌手远在上限内以官方耗尽停）。
        for _ in 0..<200 {
            if Task.isCancelled || generation != allSongsLoadGeneration { return }
            let page: ArtistSongsResponse
            do {
                page = try await LXCatalogService.artistSongs(
                    artistID: artistID, limit: 50, offset: allSongsNextOffset)
            } catch {
                if generation == allSongsLoadGeneration {
                    allSongsLoadFailed = true
                }
                return
            }
            guard generation == allSongsLoadGeneration else { return }
            allSongsNextOffset += page.rawCount > 0 ? page.rawCount : page.tracks.count
            let fresh = page.tracks.filter { seen.insert($0.playbackKey).inserted }
            if !fresh.isEmpty {
                allSongs.append(contentsOf: fresh)
                allSongsSearchIndex += fresh.map {
                    ($0.name.lowercased(), $0.album.name.lowercased())
                }
            }
            if !(page.more ?? false) || page.tracks.isEmpty {
                allSongsExhausted = true
                return
            }
        }
        if generation == allSongsLoadGeneration {
            PlaylistLoadTiming.log(
                category: "歌手详情", message: "网易云歌手搜索全量触及页数上限",
                detail: "歌手：\(artistID) · 已加载：\(allSongs.count)")
            allSongsExhausted = true
        }
    }

    private func load() async {
        // 可用性门（阶段4）：无插件落空态，种子
        // Hero 不呈现「正在载入歌手」永驻；已上屏
        // 旧歌手数据一并清除，不冒充可用。
        guard LXCatalogPlatform.wy.isPluginAvailable else {
            isPluginUnavailable = true
            isLoading = false
            artist = nil
            hotSongs = []
            albums = []
            epsAndSingles = []
            similar = []
            fullBrief = nil
            albumsLoaded = true
            errorMessage = nil
            return
        }
        isPluginUnavailable = false
        isLoading = true
        errorMessage = nil
        // 全量搜索状态随歌手重置（build131）：同一
        // 视图实例切换歌手时旧全量不得串入新搜索；
        // 代次递增使在飞的旧补齐循环退出。
        allSongsLoadGeneration &+= 1
        allSongs = []
        allSongsSearchIndex = []
        allSongsExhausted = false
        allSongsLoadFailed = false
        isLoadingAllSongs = false
        allSongsNextOffset = 0
        albumsLoaded = false
        do {
            let response = try await LXCatalogService.artistDetail(artistID: artistID)
            artist = response.artist
            hotSongs = response.hotSongs
            if account.isLoggedIn {
                await account.refreshSublists()
            }
            isFollowed = OfficialCollectionsService.entityDisplayCollected(
                kind: .artist, platform: .wy, providerID: String(artistID),
                officialState: response.artist.followed || account.likedArtists.contains { $0.id == artistID })
            if account.isLoggedIn {
                // 官方状态对齐本地镜像（有未同步意图时不覆盖）。
                OfficialCollectionsService.mirrorArtist(
                    platform: .wy, artistID: String(artistID), name: response.artist.name,
                    avatarURL: response.artist.picUrl,
                    followed: response.artist.followed || account.likedArtists.contains { $0.id == artistID })
            }
            isLoading = false

            // 专辑分页拉全（build127）：原实现只拉一页
            // 60 张，专辑/EP 合计 >60 的歌手被截断；
            // 按 more 逐页拉取、专辑 id 去重，拉到
            // more=false 或空页为止（上限 20 页）。
            // #137 C8：逐页增量落地——每页到达即按
            // 官方 subType 分类赋值（C7），多产歌手
            // 不再等 20 页拉完才整块弹出专辑区；
            // albumsRawLoaded 同步推进，完整专辑页
            // 续拉偏移恒与已落地原始条数一致。
            var allAlbums: [AlbumSummary] = []
            var seenAlbumIDs = Set<Int>()
            var albumOffset = 0
            for _ in 0..<20 {
                guard let result = try? await LXCatalogService.artistAlbums(
                    artistID: artistID, limit: 100, offset: albumOffset) else { break }
                var freshCount = 0
                for album in result.hotAlbums where seenAlbumIDs.insert(album.id).inserted {
                    allAlbums.append(album)
                    freshCount += 1
                }
                albumOffset += result.hotAlbums.count
                albumsRawLoaded = albumOffset
                albums = allAlbums.filter { !$0.isEPOrSingle }
                epsAndSingles = allAlbums.filter { $0.isEPOrSingle }
                // fix170: more 已按官方总量推导；整页
                // 重复（插件忽略 offset）时停拉，不空转。
                if result.hotAlbums.isEmpty || freshCount == 0 || !(result.more ?? false) { break }
            }
            albumsLoaded = true
            // 插件简介（阶段4）：入口只回插件
            // briefDesc（无全文能力，不编造；缺失
            // 为 nil，sheet 回退 artist.briefDesc）。
            fullBrief = await LXCatalogService.artistIntroduction(artistID: artistID)
            if account.isLoggedIn {
                similar = (try? await LXCatalogService.similarArtists(artistID: artistID)) ?? []
            }
            // 刷新时搜索仍展开：重置后重启全量补齐
            // （onChange 不会因重置重触发）。
            if searchExpanded {
                Task { await loadAllSongsForSearch() }
            }
        } catch {
            isLoading = false
            // 插件中途停用（阶段4）：落无插件空态，
            // 旧歌手数据不保留冒充可用，也不重启
            // 搜索补齐。
            if let catalogError = error as? LXCatalogError,
               catalogError == .platformUnavailable {
                isPluginUnavailable = true
                artist = nil
                hotSongs = []
                albums = []
                epsAndSingles = []
                similar = []
                fullBrief = nil
                albumsLoaded = true
                errorMessage = nil
                return
            }
            // 加载失败时专辑全量无从补齐：搜索空态
            // 按已加载部分下结论，不无限转圈。
            albumsLoaded = true
            errorMessage = error.localizedDescription
            // 刷新失败保留旧歌手且搜索仍展开时重启
            // 全量补齐（复核 P2-7）：全量已被重置，
            // 不重启则搜索空态常驻加载态。
            if searchExpanded, artist != nil {
                Task { await loadAllSongsForSearch() }
            }
        }
    }

    private func openAvatar(_ artist: ArtistSummary) {
        guard let url = artist.picUrl?.resizedImageURL(1024) else { return }
        previewImage = PreviewImage(url: url, title: artist.name)
    }

    private func toggleFollow() {
        guard !isLoading, !isUpdatingFollow else { return }
        let targetFollowed = !isFollowed
        isUpdatingFollow = true
        // 本地优先：本地意图立即生效，官方同步失败进待同步队列。
        isFollowed = targetFollowed
        OfficialCollectionsService.setEntityCollected(
            kind: .artist, platform: .wy, providerID: String(artistID),
            name: artist?.name ?? "网易云歌手", coverURL: artist?.picUrl,
            subtitle: "网易云音乐", collected: targetFollowed)
        isUpdatingFollow = false
    }

    private var loadingState: some View {
        VStack(spacing: Theme.Spacing.xxl) {
            ProgressView()
                .tint(ink)
            Text("正在载入歌手")
                .font(AppFont.font(size: 14, weight: .medium))
                .foregroundColor(ink.opacity(0.72))
        }
        .frame(maxWidth: .infinity, minHeight: 580)
    }
}
