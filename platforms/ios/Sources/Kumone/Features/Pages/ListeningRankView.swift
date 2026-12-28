#if os(iOS)
import SwiftUI

/// 听歌排行（独立页）：按播放次数排名的歌曲列表。
///
/// 数据来源逐平台核实（2026-12-15，阶段4插件单路）：
/// - 网易云：经目录入口取播放排行（插件
///   playRanking，最近一周 / 全部），真实账号
///   播放次数；无插件落无插件空态。
/// - QQ：插件声明排行周期时经目录入口取
///   listeningRank 填列表，否则显示诚实空态，
///   不用本地记录冒充官方排行。
///
/// 2026-12-28 重构：改为与歌单详情页同款视觉架构——
/// ArtistFusedBackground + 沉浸式封面 Hero（首曲高清
/// 封面）+ 顶栏（返回/搜索/•••，不显分享键）+ 三功能
/// 一排（随机播放/播放/切换音乐平台；••• 菜单不含收藏）
/// + 紧凑分隔线单曲行（行尾保留播放次数）；周期选择器
/// 放在列表上方。
struct ListeningRankView: View {
    @Environment(AccountStore.self) private var account
    @Environment(\.openLogin) private var openLogin
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private var player = PlayerService.shared
    private var favorites = FavoritesStore.shared
    private var cloudFavorites = CloudFavoriteStore.shared

    @State private var platform: LXCatalogPlatform
    @State private var week = true
    @State private var weekRecords: [PlayRecordItem] = []
    @State private var allRecords: [PlayRecordItem] = []
    @State private var allLoaded = false
    /// QQ 插件排行周期（descriptor.rankingPeriods
    /// 经目录入口透传）；空 = 该平台无排行能力，
    /// 保持诚实空态。周期标题/数值以插件声明为准。
    @State private var txPeriods: [LXCatalogService.RankingPeriod] = []
    @State private var txPeriod: Int?
    @State private var txRecordsByPeriod: [Int: [PlayRecordItem]] = [:]
    @State private var loadedUID = 0
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var loadGeneration = 0

    // 2026-12-28 详情页同架构状态
    @State private var filter = ""
    @State private var searchExpanded = false
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0

    init(platform: LXCatalogPlatform = .wy) {
        _platform = State(initialValue: platform == .aggregate ? .wy : platform)
    }

    private var records: [PlayRecordItem] {
        if platform == .wy {
            return week ? weekRecords : allRecords
        }
        if platform == .tx, let txPeriod {
            return txRecordsByPeriod[txPeriod] ?? []
        }
        return []
    }

    /// QQ 排行是否已有插件周期可用（入口返回非空
    /// 周期即有能力；加载完成前为假，加载中由
    /// isLoading 分支呈现，不闪空态）。
    private var txRankAvailable: Bool { !txPeriods.isEmpty }

    private var txPeriodBinding: Binding<Int> {
        Binding(
            get: { txPeriod ?? txPeriods.first?.value ?? 0 },
            set: { txPeriod = $0 }
        )
    }

    private struct RankEntry: Identifiable {
        let id: Int
        let track: Track
        let playCount: Int
    }

    private var allEntries: [RankEntry] {
        records.enumerated().map { index, item in
            RankEntry(id: index,
                      track: item.song.normalizedForLXPlayback(),
                      playCount: item.playCount)
        }
    }

    private var allTracks: [Track] {
        allEntries.map(\.track)
    }

    private var trimmedFilter: String {
        filter.trimmingCharacters(in: .whitespaces)
    }

    private var displayedEntries: [RankEntry] {
        let query = trimmedFilter.lowercased()
        guard !query.isEmpty else { return allEntries }
        return allEntries.filter {
            $0.track.name.lowercased().contains(query)
                || $0.track.artistNames.lowercased().contains(query)
                || $0.track.album.name.lowercased().contains(query)
        }
    }

    private var heroCoverURL: URL? {
        allTracks.first?.album.picUrl?.resizedImageURL(1024)
    }

    private var metadataLine: String {
        var parts = [platform.displayName]
        if platform == .wy {
            parts.append(week ? "最近一周" : "全部")
        } else if platform == .tx, let txPeriod,
                  let period = txPeriods.first(where: { $0.value == txPeriod }) {
            parts.append(period.title)
        }
        if !records.isEmpty {
            parts.append("\(records.count) 首")
        }
        return parts.joined(separator: " · ")
    }

    private var isPadRegularLayout: Bool {
        UIDevice.current.userInterfaceIdiom == .pad && horizontalSizeClass == .regular
    }

    var body: some View {
        GeometryReader { geometry in
            let topBarMenuItems = menuItems
            ZStack(alignment: .top) {
                ArtistFusedBackground(imageURL: heroCoverURL, isLight: $immersiveIsLight)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.section) {
                        ImmersiveCoverHero(
                            coverURL: heroCoverURL,
                            pageWidth: geometry.size.width,
                            title: "听歌排行",
                            metadataLine: metadataLine,
                            padActionRow: DetailActionRow(
                                isPlayEnabled: !allTracks.isEmpty,
                                isFavorite: false,
                                onShuffle: { playAll(shuffled: true) },
                                onPlay: { playAll(shuffled: false) },
                                onToggleFavorite: {},
                                switchPlatformCurrent: platform,
                                onSwitchPlatform: { switchPlatform(to: $0) },
                                padInline: true
                            )
                        )
                        // iPad regular：播放行已收进 Hero 右栏，
                        // 此处不再重复渲染。
                        if !DetailPadLayout.isRegular(pageWidth: geometry.size.width) {
                            DetailActionRow(
                                isPlayEnabled: !allTracks.isEmpty,
                                isFavorite: false,
                                onShuffle: { playAll(shuffled: true) },
                                onPlay: { playAll(shuffled: false) },
                                onToggleFavorite: {},
                                switchPlatformCurrent: platform,
                                onSwitchPlatform: { switchPlatform(to: $0) }
                            )
                        }
                        content
                        PlayerClearanceSpacer()
                    }
                    .frame(width: geometry.size.width)
                    .padding(.top, -scrollTopInset)
                }
                .detailFullBleedScroll(topInset: $scrollTopInset)
                .refreshable {
                    allLoaded = false
                    txRecordsByPeriod = [:]
                    loadGeneration += 1
                }
                .detailTopBarCollapseHost(pageWidth: geometry.size.width, safeAreaTop: geometry.safeAreaInsets.top) { progress in
                    ArtistTopBar(
                        searchQuery: $filter,
                        searchExpanded: $searchExpanded,
                        pageWidth: geometry.size.width,
                        title: "听歌排行",
                        collapseProgress: progress,
                        showsActions: true,
                        shareContent: nil,
                        menuItems: topBarMenuItems,
                        onBack: { dismiss() },
                        searchPlaceholder: "在听歌排行中搜索",
                        searchAccessibilityLabel: "搜索排行歌曲"
                    )
                }
            }
        }
        .environment(\.colorScheme, immersiveIsLight ? .light : .dark)
        .environment(\.detailInk, immersiveIsLight ? .black : .white)
        .publishDetailBackdrop(isLight: immersiveIsLight)
        .detailScrollAuraHost()
        .artistNavigationChromeHidden()
        .task(id: "\(platform.rawValue)-\(week)-\(txPeriod ?? -1)-\(account.profile?.userId ?? 0)-\(loadGeneration)-\(LXCatalogPlatform.wy.isPluginAvailable)-\(LXCatalogPlatform.tx.isPluginAvailable)") {
            await loadCurrentRank()
        }
    }

    // MARK: - ••• menu（去掉收藏/分享，仅保留播放与刷新类操作）

    private var menuItems: [ArtistMenuItem] {
        [
            ArtistMenuItem(id: "playAll", title: "播放全部", systemImage: "play.fill") {
                playAll(shuffled: false)
            },
            ArtistMenuItem(id: "shuffle", title: "随机播放", systemImage: "shuffle") {
                playAll(shuffled: true)
            },
            ArtistMenuItem(id: "playNext", title: "下一首播放",
                           systemImage: "text.line.first.and.arrowtriangle.forward") {
                guard !allTracks.isEmpty else {
                    FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
                    return
                }
                player.playNext(allTracks, source: .none, context: nil,
                                collectionTitle: "听歌排行")
            },
            ArtistMenuItem(id: "refresh", title: "刷新",
                           systemImage: "arrow.clockwise",
                           showsDividerBefore: true) {
                allLoaded = false
                txRecordsByPeriod = [:]
                loadGeneration += 1
            }
        ]
    }

    private func playAll(shuffled: Bool) {
        guard !allTracks.isEmpty else {
            FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
            return
        }
        player.play(tracks: allTracks, source: .none, startAtIndex: nil,
                    context: nil, shuffleOrder: shuffled)
    }

    private func switchPlatform(to newPlatform: LXCatalogPlatform) {
        guard newPlatform != platform else { return }
        FeedbackCenter.shared.show("已切换到\(newPlatform.displayName)", kind: .info)
        platform = newPlatform
        filter = ""
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if (platform == .wy || platform == .tx), !platform.isPluginAvailable {
            // 无插件与未登录分开（阶段4）：先判
            // 插件在场，再判登录。
            PlatformUnavailableView(platformName: platform.displayName)
                .frame(maxWidth: .infinity, minHeight: 260)
                .padding(.horizontal, Theme.Layout.contentInset)
        } else if platform != .wy, platform != .tx {
            EmptyStateView(icon: "chart.bar",
                           title: "该平台暂无听歌排行数据",
                           subtitle: "\(platform.displayName)没有账号听歌排行数据，网易云/QQ 插件登录后可查看")
                .frame(maxWidth: .infinity, minHeight: 220)
                .padding(.horizontal, Theme.Layout.contentInset)
        } else if !OfficialCollectionsService.isLoggedIn(platform) {
            VStack(spacing: Theme.Spacing.page) {
                EmptyStateView(icon: "chart.bar",
                               title: "登录\(platform.displayName)查看听歌排行",
                               subtitle: "排行来自\(platform.displayName)账号的真实播放记录")
                    .frame(maxWidth: .infinity, minHeight: 220)
                Button("登录\(platform.displayName)") { openLogin() }
                    .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        } else {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                periodPicker
                rankContent
            }
        }
    }

    /// 排行周期选择器：放在列表上方（网易云最近一周/全部，
    /// QQ 插件声明的周期）。
    @ViewBuilder
    private var periodPicker: some View {
        if platform == .wy {
            Picker("排行范围", selection: $week) {
                Text("最近一周").tag(true)
                Text("全部").tag(false)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, Theme.Spacing.page)
        } else if platform == .tx, txPeriods.count > 1 {
            Picker("排行范围", selection: txPeriodBinding) {
                ForEach(txPeriods, id: \.value) { period in
                    Text(period.title).tag(period.value)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, Theme.Spacing.page)
        }
    }

    @ViewBuilder
    private var rankContent: some View {
        if platform == .tx, !txRankAvailable, !isLoading {
            VStack(spacing: Theme.Spacing.page) {
                EmptyStateView(icon: "chart.bar",
                               title: "该平台暂无听歌排行数据",
                               subtitle: "当前插件未提供听歌排行，有数据后这里会直接展示")
                    .frame(maxWidth: .infinity, minHeight: 220)
                Button("重试") { loadGeneration += 1 }
                    .buttonStyle(.bordered)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        } else if isLoading && records.isEmpty {
            ProgressView().frame(maxWidth: .infinity, minHeight: 260)
        } else if let errorMessage, records.isEmpty {
            ErrorStateView(message: errorMessage) { loadGeneration += 1 }
                .frame(minHeight: 260)
                .padding(.horizontal, Theme.Layout.contentInset)
        } else if records.isEmpty {
            EmptyStateView(icon: "chart.bar", title: "暂无排行", subtitle: "多听几首歌再来看看")
                .frame(maxWidth: .infinity, minHeight: 260)
                .padding(.horizontal, Theme.Layout.contentInset)
        } else {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                DetailTracksHeader(count: displayedEntries.count)
                if displayedEntries.isEmpty {
                    EmptyStateView(icon: "magnifyingglass", title: "没有找到相关歌曲")
                        .frame(maxWidth: .infinity, minHeight: 200)
                } else {
                    rankList
                        .padding(.horizontal, Theme.Spacing.sm)
                }
            }
        }
    }

    /// 紧凑单曲行（与歌单详情页同款 .playlist 行：50pt 封面、
    /// 行尾 ••• 菜单键、行尾保留播放次数），行间细分割线
    /// 对齐文字左缘（封面 50 + 行内距 + 间距）。
    private var rankList: some View {
        LazyVStack(spacing: Theme.Spacing.none) {
            let currentKey = player.currentTrack?.playbackKey
            let lastEntryID = displayedEntries.last?.id
            ForEach(displayedEntries) { entry in
                let track = entry.track
                let rowKey = track.playbackKey
                let isCurrent = rowKey == currentKey
                TrackRow(
                    track: track,
                    playbackKey: rowKey,
                    index: entry.id + 1,
                    style: .playlist,
                    trailingText: entry.playCount > 0 ? "\(entry.playCount) 次" : nil,
                    isCurrent: isCurrent,
                    isPlayingCurrent: isCurrent && player.isPlaying && !player.showNowPlaying,
                    servedQuality: isCurrent ? player.servedQuality : nil,
                    isLocallyFavorite: favorites.contains(key: rowKey),
                    isCloudFavorite: cloudFavorites.displayContains(playbackKey: rowKey, track: track),
                    onToggleFavorite: { toggleTrackFavoriteWithToast(track) }
                ) {
                    // 队列=排行完整曲目，位置落在被点行（重复歌
                    // 按行号落位，与详情内搜索点播同口径）。
                    player.play(tracks: allTracks, source: .none, startAtIndex: entry.id)
                }
                .equatable()
                if entry.id != lastEntryID {
                    Divider()
                        .padding(.leading, isPadRegularLayout ? 96 : 84)
                        .padding(.trailing, isPadRegularLayout ? 32 : 12)
                }
            }
        }
    }

    // MARK: - Load

    /// 按当前口径加载：账号切换（uid 变化）先清
    /// 各榜缓存再拉，避免上一账号数据残留；重试
    /// 只需 bump loadGeneration，task 按当前口径重拉。
    /// 网易云走周/总两榜；QQ 经目录入口问插件周期，
    /// 无周期（无插件/插件未声明）不发排行请求，
    /// 空态由 content 呈现（与改造前同一文案）。
    @MainActor private func loadCurrentRank() async {
        // 无插件（阶段4）：清该平台旧排行与周期，
        // 空态由 content 呈现，不发请求。
        if !platform.isPluginAvailable {
            if platform == .wy {
                weekRecords = []
                allRecords = []
                allLoaded = false
            } else if platform == .tx {
                txPeriods = []
                txPeriod = nil
                txRecordsByPeriod = [:]
            }
            errorMessage = nil
            isLoading = false
            return
        }
        let uid = account.profile?.userId ?? 0
        if uid != loadedUID {
            loadedUID = uid
            weekRecords = []
            allRecords = []
            allLoaded = false
            txRecordsByPeriod = [:]
            errorMessage = nil
        }
        if platform == .wy {
            // 插件在场已登录但 profile 未落地时
            // uid 可为 0（阶段4）：只判登录，门面
            // 以插件账号为准取排行。
            guard account.isLoggedIn else { return }
            if week {
                await loadRank(uid: uid, week: true)
            } else if !allLoaded {
                await loadRank(uid: uid, week: false)
            }
            return
        }
        guard platform == .tx, OfficialCollectionsService.isLoggedIn(.tx) else { return }
        // 先置加载态：周期判定完成前不闪「暂无排行
        // 数据」空态（插件有周期时随后直接进列表）。
        isLoading = true
        let periods = LXCatalogService.rankingPeriods(platform: .tx)
        txPeriods = periods
        guard let period = periods.first(where: { $0.value == txPeriod })?.value
            ?? periods.first?.value else {
            isLoading = false
            return
        }
        txPeriod = period
        guard txRecordsByPeriod[period] == nil else {
            isLoading = false
            return
        }
        await loadTXRank(period: period)
    }

    @MainActor private func loadTXRank(period: Int) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            txRecordsByPeriod[period] = try await LXCatalogService.listeningRank(
                platform: .tx, period: period)
        } catch {
            if error is CancellationError { return }
            // 插件中途停用（阶段4）：清周期落无
            // 插件空态，不报「暂时无法读取」。
            if let catalogError = error as? LXCatalogError,
               catalogError == .platformUnavailable {
                txPeriods = []
                txPeriod = nil
                txRecordsByPeriod = [:]
                errorMessage = nil
                return
            }
            errorMessage = "排行暂时无法读取，请稍后重试"
        }
    }

    @MainActor private func loadRank(uid: Int, week: Bool) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let loaded = try await LXCatalogService.playRanking(platform: .wy, uid: uid, week: week)
            if week {
                weekRecords = loaded
            } else {
                allRecords = loaded
                allLoaded = true
            }
        } catch {
            if error is CancellationError { return }
            if let catalogError = error as? LXCatalogError,
               catalogError == .platformUnavailable {
                weekRecords = []
                allRecords = []
                allLoaded = false
                errorMessage = nil
                return
            }
            errorMessage = "排行暂时无法读取，请稍后重试"
        }
    }
}
#endif
