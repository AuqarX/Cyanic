import SwiftUI
#if os(iOS)
import UIKit
#endif

/// 每日推荐详情页：与歌单详情页同一沉浸形态（全幅封面融合
/// 背景、Hero、玻璃操作行、歌曲列表），区别只有三处：
/// 操作行左键是随机/循环模式切换键（真实作用于播放队列
/// 模式）、右键是下载键（下载当前段全部曲目）、右上不挂
/// 液态玻璃胶囊（无搜索/分享/…，返回走系统导航栏）。
/// Hero 下方有系统液态玻璃分段胶囊（默认推荐 / 风格推荐），
/// 两段数据均为网易云插件供数（阶段4插件单路）：
/// 默认推荐走插件每日推荐；风格推荐走插件私人
/// 雷达列表（与推荐页雷达分区同源）逐张取曲合并
/// 去重，不新写平台请求。
/// 播放统一归一化到 LX 音源；队列与三功能键作用于当前段。
struct DailySongsView: View {
    var targetPlatform: LXCatalogPlatform? = nil
    @State private var segment: DailySegment = .default
    @State private var defaultTracks: [Track] = []
    @State private var styleTracks: [Track] = []
    @State private var isLoadingDefault = true
    @State private var isLoadingStyle = false
    @State private var styleLoaded = false
    @State private var errorDefault: String?
    @State private var errorStyle: String?
    /// 已加载曲目的归属平台（fix170 复核 S14）：
    /// 平台切换/登出时清旧平台残留，不串数据。
    @State private var loadedPlatform: LXCatalogPlatform?
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    #if os(iOS)
    @State private var showDownloadSheet = false
    @State private var downloads = DownloadManager.shared
    #endif

    private var player: PlayerService { PlayerService.shared }
    @Environment(AccountStore.self) private var account
    @Environment(\.openLogin) private var openLogin
    /// 状态栏高（主窗口注入，与详情页顶栏同源）：
    /// 自研折叠标题落在系统导航栏行位时用。
    @Environment(\.detailTopBarInset) private var statusBarInset

    /// 当前段曲目：队列、三功能键、下载作用域都以它为准。
    private var tracks: [Track] {
        segment == .default ? defaultTracks : styleTracks
    }

    private var isLoading: Bool {
        segment == .default ? isLoadingDefault : isLoadingStyle
    }

    private var errorMessage: String? {
        segment == .default ? errorDefault : errorStyle
    }

    var body: some View {
        GeometryReader { geometry in
            // 与歌单详情页同一布局口径：背景全屏、滚动区帧
            // 真全屏、内容留在安全区内；顶栏不自绘，系统
            // 导航栏的返回键与标题直接落在沉浸背景上。
            ZStack(alignment: .top) {
                ArtistFusedBackground(
                    imageURL: tracks.first?.album.picUrl?.resizedImageURL(512),
                    isLight: $immersiveIsLight
                )

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.section) {
                        content(pageWidth: geometry.size.width)
                        PlayerClearanceSpacer()
                    }
                    .frame(width: geometry.size.width)
                    // 补偿滚动区顶部内容 inset，Hero 顶到屏幕最上沿。
                    .padding(.top, -scrollTopInset)
                }
                .detailFullBleedScroll(topInset: $scrollTopInset)
                // 系统导航栏的渐隐背板：滚过封面区后渐入一层
                // 磨砂垫在返回键与标题下方（口径同歌单详情
                // ArtistTopBar 的 collapseBackdrop），内容滚到
                // 栏下时渐隐溶入，不与标题文字重叠打架；在
                // 页面顶部完全透明，封面照常顶到最上沿。背板
                // 由折叠宿主以 overlay 渲染（滚动区帧已全
                // 出血，背板顶即屏幕上沿），滚动帧只失效背板。
                .detailTopBarCollapseHost(
                    pageWidth: geometry.size.width,
                    safeAreaTop: geometry.safeAreaInsets.top,
                    positionsTopBar: false
                ) { progress in
                    ZStack(alignment: .top) {
                        collapseBackdrop(safeAreaTop: geometry.safeAreaInsets.top,
                                         pageWidth: geometry.size.width,
                                         progress: progress)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                        // 自研折叠标题（#138 C11）：英雄标
                        // 题滚出导航栏区后渐入接管，慢滑全
                        // 程单标题。
                        collapsedTitle(progress: progress,
                                       safeAreaTop: geometry.safeAreaInsets.top)
                    }
                }
            }
        }
        .environment(\.colorScheme, immersiveIsLight ? .light : .dark)
        .environment(\.detailInk, immersiveIsLight ? .black : .white)
        .publishDetailBackdrop(isLight: immersiveIsLight)
        // 系统 inline 标题去掉（#138 C11）：系统标题
        // 恒显于栏内、与英雄标题同框时双标题；
        // 标题改自研折叠标题（见 collapsedTitle），
        // 系统导航栏只保留返回键。空标题使下级页返回
        // 键文案回退系统默认「返回」。macOS 无此双
        // 标题问题，保留系统标题。
        .navigationTitle(systemNavTitle)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .sheet(isPresented: $showDownloadSheet) {
            DownloadOptionsSheet(tracks: tracks)
        }
        #endif
        .task(id: taskID) {
            await loadCurrentSegment()
        }
    }

    /// 每日推荐归属平台（fix170）：跟随推荐页当前
    /// 平台——网易模式恒网易云，LX 模式取首页平台；
    /// QQ 平台拉 QQ 每日 30 首，风格推荐（私人
    /// 雷达）为网易云专属段，QQ 下不出现。
    private var platform: LXCatalogPlatform {
        if let targetPlatform { return targetPlatform }
        return SettingsManager.shared.homeRecommendationMode == .netease
            ? .wy
            : SettingsManager.shared.homeRecommendationPlatform
    }

    private var platformLoggedIn: Bool {
        platform == .tx ? QQMusicSessionStore.shared.isLoggedIn : account.isLoggedIn
    }

    private var taskID: String {
        // 插件在场位并入任务键（阶段4）：装回
        // 插件后自动重拉，不停在无插件空态。平台
        // 与平台登录态一并入键（fix170）：切平台
        // 后每日数据按新平台重拉。
        "daily-\(segment.rawValue)-\(platform.rawValue)-\(platformLoggedIn)-\(platform.isPluginAvailable)"
    }

    /// 系统液态玻璃横胶囊：分段选择器可点选也可滑动切换，
    /// 与资料库横条同款（iOS 26 分段控件自带玻璃，不另加
    /// 背景）。切段即切曲目列表，队列与三功能键随当前段。
    private var segmentBar: some View {
        Picker("每日推荐分类", selection: $segment) {
            // 风格推荐（私人雷达）为网易云专属段；
            // QQ 每日页只有默认推荐（每日 30 首）。
            ForEach(platform == .wy ? DailySegment.allCases : [.default]) { item in
                Text(item.title).tag(item)
            }
        }
        .pickerStyle(.segmented)
        .onChange(of: segment) { _, _ in
            #if os(iOS)
            Haptics.selectionHaptic()
            #endif
        }
        .labelsHidden()
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private func collapseBackdrop(safeAreaTop: CGFloat, pageWidth: CGFloat, progress: CGFloat) -> some View {
        let fadeDepth: CGFloat = 52
        let totalHeight = safeAreaTop + fadeDepth
        return Rectangle()
            .fill(Theme.Glass.staticMaterial.opacity(0.55))
            .frame(width: pageWidth, height: totalHeight)
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: max(safeAreaTop - 22, 0) / totalHeight),
                        .init(color: .clear, location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .opacity(progress)
    }

    private var systemNavTitle: String {
        #if os(iOS)
        return ""
        #else
        return "每日推荐"
        #endif
    }

    /// 自研折叠标题（#138 C11）：落在系统导航栏行位
    /// （状态栏下方 44pt 行、与返回键同行居中），
    /// 字体/墨色/渐入曲线与详情页 ArtistTopBar 折叠
    /// 标题同口径（15pt semibold、进度 30% 后开始、
    /// 100% 完成）：英雄标题随内容滚出、进入导航栏
    /// 区后小标题渐入接管，任意滚动位置只见一个标
    /// 题。宿主 positionsTopBar 为 false 时 overlay
    /// 上沿归零到屏幕上沿，故顶部留白直接按状态栏
    /// 高计。
    @ViewBuilder
    private func collapsedTitle(progress: CGFloat, safeAreaTop: CGFloat) -> some View {
        #if os(iOS)
        let t = min(max((progress - 0.3) / 0.7, 0), 1)
        let eased = t * t * (3 - 2 * t)
        let statusTop = statusBarInset ?? max(safeAreaTop - 44, 0)
        return Text("每日推荐")
            .font(AppFont.font(size: 15, weight: .semibold))
            .foregroundStyle(immersiveIsLight ? Color.black : Color.white)
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.top, statusTop)
            .opacity(eased)
            .allowsHitTesting(false)
            .accessibilityHidden(progress < 0.5)
            .accessibilityAddTraits(.isHeader)
        #else
        EmptyView()
        #endif
    }

    @ViewBuilder
    private func content(pageWidth: CGFloat) -> some View {
        if !platform.isPluginAvailable {
            // 无插件与未登录分开（阶段4）：先判
            // 当前平台插件在场，再判平台登录。
            PlatformUnavailableView(platformName: platform.displayName)
                .frame(minHeight: 520)
        } else if !platformLoggedIn {
            // 每日数据为当前平台账号推荐，未登录先引导登录。
            loginState
                .frame(minHeight: 520)
        } else {
            DetailCoverHero(
                coverURL: tracks.first?.album.picUrl?.resizedImageURL(1024),
                pageWidth: pageWidth,
                title: "每日推荐",
                metadataLine: metadataLine
            )

            segmentBar

            DailyActionRow(
                isShuffleMode: player.shuffleEnabled,
                downloadState: downloadState,
                onToggleMode: { togglePlayMode() },
                onPlay: { playAll() },
                onDownload: { handleDownloadTap() }
            )

            DetailExpandableDescription(text: segmentDescription)
                .frame(maxWidth: .infinity)

            segmentContent
        }
    }

    private var metadataLine: String {
        switch segment {
        case .default:
            return "\(dateString) · \(platform.displayName) · \(tracks.count) 首"
        case .style:
            return "按你的听歌风格生成 · \(tracks.count) 首"
        }
    }

    private var segmentDescription: String {
        switch segment {
        case .default:
            // 平台文案随归属平台（fix170 复核 S7）：
            // QQ 每日页不再写死网易云。
            return platform == .wy
                ? "根据你的网易云音乐账号生成 · 每天 6:00 更新"
                : "根据你的\(platform.displayName)账号生成 · 每日 30 首"
        case .style:
            return "来自你的私人雷达歌单，按你的听歌风格生成"
        }
    }

    @ViewBuilder
    private var segmentContent: some View {
        if isLoading && tracks.isEmpty {
            DetailLoadingState(text: segment == .default ? "正在载入每日推荐" : "正在载入风格推荐")
        } else if let errorMessage, tracks.isEmpty {
            ErrorStateView(message: errorMessage) {
                Task { await loadCurrentSegment(force: true) }
            }
            .frame(minHeight: 320)
        } else if tracks.isEmpty {
            EmptyStateView(
                icon: "calendar.badge.clock",
                title: segment == .default ? "暂无每日推荐" : "暂无风格推荐",
                subtitle: segment == .default
                    ? "多听几首歌培养口味，每天 6:00 更新"
                    : "多听几首歌，官方会按你的听歌风格生成推荐"
            )
            .frame(minHeight: 320)
        } else {
            tracksSection
        }
    }

    private var tracksSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            DetailTracksHeader(count: tracks.count)

            TrackListView(
                tracks: tracks,
                style: .playlist,
                source: .daily,
                context: .daily(platform: platform),
                showsSummary: false,
                showsBatchDownload: false,
                progressiveBatchSize: 80
            )
            .padding(.horizontal, Theme.Spacing.sm)
        }
    }

    // MARK: - Actions

    /// 左键模式切换：随机播放 ⇄ 列表循环。切换真实作用于
    /// 播放器队列模式（随机开关 + 循环档位成对设置），当前
    /// 队列若正在播本页曲目，顺序随之重排；未播放时作为
    /// 下一次播放的模式预设。漫游模式下播放器拒绝切换，
    /// 如实提示而不是假装已切换。
    private func togglePlayMode() {
        guard !player.isFMMode else {
            FeedbackCenter.shared.show(String(localized: "漫游模式下不可切换播放模式"), kind: .failure)
            return
        }
        if player.shuffleEnabled {
            // 随机 → 列表循环：关随机、循环档位定到列表循环。
            player.toggleShuffle()
            setRepeatMode(.all)
            FeedbackCenter.shared.show(String(localized: "列表循环"), kind: .info)
        } else {
            // 列表循环 → 随机：开随机、循环档位清掉，
            // 随机顺序播完自然结束（自动续播口径不变）。
            player.toggleShuffle()
            setRepeatMode(.off)
            FeedbackCenter.shared.show(String(localized: "随机播放"), kind: .info)
        }
    }

    /// 经播放器既有循环档位循环定档（带待播顺序清理与
    /// 预解析刷新），有界步数防止档位未动时空转。
    private func setRepeatMode(_ target: RepeatMode) {
        for _ in 0..<2 {
            if player.repeatMode == target { break }
            player.cycleRepeatMode()
        }
    }

    private func playAll() {
        guard !tracks.isEmpty else {
            FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
            return
        }
        // 播放器按当前模式走：随机开则随机顺序、关则顺序
        // 播放，列表循环档位在队列播完时生效。
        player.play(tracks: tracks, source: .daily, context: .daily(platform: platform))
    }

    // MARK: - Download

    private var downloadState: DailyDownloadState {
        #if os(iOS)
        if tracks.isEmpty { return .idle }
        let active = tracks.reduce(0) {
            $0 + (downloads.activeDownloads[$1.normalizedForLXPlayback().playbackKey] != nil ? 1 : 0)
        }
        if active > 0 { return .downloading(active) }
        let downloaded = tracks.reduce(0) {
            $0 + (downloads.record(for: $1) != nil ? 1 : 0)
        }
        return downloaded == tracks.count ? .downloaded : .idle
        #else
        return .idle
        #endif
    }

    private func handleDownloadTap() {
        #if os(iOS)
        switch downloadState {
        case .downloading(let count):
            FeedbackCenter.shared.show(
                String(localized: "正在下载 \(count) 首歌曲"), kind: .info)
        case .downloaded:
            FeedbackCenter.shared.show(
                String(localized: "已全部下载"), kind: .info)
        case .idle:
            if tracks.isEmpty {
                FeedbackCenter.shared.show(
                    String(localized: "暂无可下载歌曲"), kind: .failure)
            } else {
                // 与歌单详情批量下载同一链路：选音质后经
                // LX 解析逐首下载，成败由下载管理器逐首反馈。
                showDownloadSheet = true
            }
        }
        #endif
    }

    // MARK: - Data

    private func loadCurrentSegment(force: Bool = false) async {
        if platform != .wy, segment == .style { segment = .default }
        if loadedPlatform != platform {
            loadedPlatform = platform
            defaultTracks = []
            styleTracks = []
            styleLoaded = false
            errorDefault = nil
            errorStyle = nil
        }
        guard platformLoggedIn else {
            defaultTracks = []
            styleTracks = []
            isLoadingDefault = false
            isLoadingStyle = false
            return
        }
        switch segment {
        case .default:
            if force || defaultTracks.isEmpty { await loadDefault() }
        case .style:
            if force || !styleLoaded { await loadStyle() }
        }
    }

    /// 默认推荐：经目录入口取每日推荐（阶段4
    /// 插件单路 dailySongs）。播放仍走已导入的
    /// LX 音源，曲目统一归一化（同一口径）。
    private func loadDefault() async {
        isLoadingDefault = true
        errorDefault = nil
        do {
            let dailyTracks = try await LXCatalogService.dailyRecommendSongs(platform: platform)
                .map { $0.normalizedForLXPlayback() }
            guard !Task.isCancelled else { return }
            defaultTracks = dailyTracks
            isLoadingDefault = false
        } catch {
            guard !Task.isCancelled else { return }
            isLoadingDefault = false
            if defaultTracks.isEmpty {
                errorDefault = error.localizedDescription
            }
        }
    }

    /// 风格推荐（阶段4）：走插件私人雷达列表
    /// （与推荐页雷达分区同源，列表构成以插件
    /// 返回为准，不再恒为官方五张风格雷达），
    /// 逐张经歌单预览取曲，合并去重后截 50 首。
    /// 单张失败不拖垮整段；全失败/全空如实报错，
    /// 不编数据。
    private func loadStyle() async {
        isLoadingStyle = true
        errorStyle = nil
        var merged: [Track] = []
        var seen = Set<String>()
        var lastError: Error?
        let radarPlaylists = await LXCatalogService.radarPlaylists(platform: .wy)
        for radar in radarPlaylists {
            let id = radar.id
            if Task.isCancelled { return }
            do {
                let preview = try await LXCatalogService.playlistPreview(platform: .wy, id: id, limit: 12)
                for track in preview {
                    let normalized = track.normalizedForLXPlayback()
                    if seen.insert(normalized.playbackKey).inserted {
                        merged.append(normalized)
                    }
                }
            } catch {
                lastError = error
            }
            if merged.count >= 50 { break }
        }
        guard !Task.isCancelled else { return }
        styleTracks = Array(merged.prefix(50))
        styleLoaded = true
        isLoadingStyle = false
        if styleTracks.isEmpty {
            errorStyle = lastError?.localizedDescription
                ?? String(localized: "风格推荐暂时没有数据，请稍后再试。")
        }
    }

    private var loginState: some View {
        VStack(spacing: Theme.Spacing.xxl) {
            Image(systemName: "calendar.badge.plus")
                .font(.system(size: 42, weight: .medium))
                .foregroundStyle(Theme.accent)
            Text("登录后查看每日推荐")
                .font(AppFont.font(.title3, weight: .semibold))
            Text("登录只用于同步推荐和听歌记录，播放仍然使用已导入的 LX 音源。")
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Theme.Spacing.wide)
            Button("去登录") { openLogin() }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .frame(minHeight: 44)
        }
        .frame(maxWidth: .infinity)
    }

    /// Static formatter (heat fix H42): body
    /// evaluation used to allocate and configure a
    /// DateFormatter on every pass.
    private static let dateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = .current
        fmt.setLocalizedDateFormatFromTemplate("MMMdEEEE")
        return fmt
    }()

    private var dateString: String {
        Self.dateFormatter.string(from: .now)
    }
}

/// 每日推荐分段：默认推荐（插件每日推荐）与风格推荐
/// （插件私人雷达按听歌风格生成）。
enum DailySegment: String, CaseIterable, Identifiable {
    case `default`
    case style

    var id: String { rawValue }

    var title: String {
        switch self {
        case .default: return "默认推荐"
        case .style: return "风格推荐"
        }
    }
}

/// 每日推荐下载键状态：空闲（可下载）、下载中（带进行中
/// 首数）、已全部下载。状态由下载管理器真实记录推导。
enum DailyDownloadState: Equatable {
    case idle
    case downloading(Int)
    case downloaded
}

/// 每日推荐玻璃操作行：模式切换圆钮（随机/循环）+ 播放
/// 胶囊（突出样式）+ 下载圆钮（朝下箭头）。形态与歌单
/// 详情 DetailActionRow 一致（iOS/macOS 26 原生 Liquid
/// Glass、旧系统回落自绘玻璃），只换左右两键的语义。
struct DailyActionRow: View {
    @Environment(\.detailInk) private var ink
    @Environment(\.colorScheme) private var colorScheme

    /// 突出播放钮的前景色：永远与胶囊色（ink）反着来，
    /// 口径同 DetailActionRow。
    private var onInk: Color { colorScheme == .light ? .white : .black }

    let isShuffleMode: Bool
    let downloadState: DailyDownloadState
    let onToggleMode: () -> Void
    let onPlay: () -> Void
    let onDownload: () -> Void

    var body: some View {
        if isPadRegular {
            // iPad regular 与详情播放行同尺寸（圆钮 46、
            // 胶囊 176×46、左对齐右栏），自绘定尺寸免
            // 原生玻璃按钮内边距撑大。
            padRow
                .padding(.leading, DetailPadLayout.estimatedRightColumnLeading)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Group {
                if #available(iOS 26.0, macOS 26.0, *) {
                    GlassEffectContainer(spacing: Theme.Spacing.page) {
                        nativeRow
                    }
                } else {
                    legacyRow
                }
            }
            .frame(maxWidth: 430)
            .padding(.horizontal, Theme.Spacing.section)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private var padRow: some View {
        HStack(spacing: 12) {
            Button(action: onToggleMode) {
                Image(systemName: isShuffleMode ? "shuffle" : "repeat")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(isShuffleMode ? onInk : ink)
                    .frame(width: 46, height: 46)
                    .background(isShuffleMode ? ink : Color.clear, in: Circle())
                    .artistGlass(interactive: true, in: Circle())
                    .overlay(Circle().strokeBorder(ink.opacity(0.16), lineWidth: 0.8))
                    .contentShape(Circle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(isShuffleMode ? "随机播放，点击切换为循环播放" : "循环播放，点击切换为随机播放")

            Button(action: onPlay) {
                HStack(spacing: Theme.Spacing.md) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 15, weight: .bold))
                    Text("播放")
                        .font(AppFont.font(size: 15, weight: .bold))
                }
                .foregroundColor(onInk)
                .frame(width: 176, height: 46)
                .background(ink, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel("播放全部")

            #if os(iOS)
            Button(action: onDownload) {
                downloadGlyph
                    .frame(width: 46, height: 46)
                    .artistGlass(interactive: true, in: Circle())
                    .overlay(Circle().strokeBorder(ink.opacity(0.16), lineWidth: 0.8))
                    .contentShape(Circle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(Text(verbatim: downloadAccessibilityLabel))
            #endif
        }
    }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var isPadRegular: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad && horizontalSizeClass == .regular
        #else
        return false
        #endif
    }

    @available(iOS 26.0, macOS 26.0, *)
    private var nativeRow: some View {
        HStack(spacing: Theme.Spacing.page) {
            modeButton
            playButton
            #if os(iOS)
            downloadButton
            #endif
        }
    }

    /// 随机模式用突出玻璃（开关开启态）、循环模式用普通
    /// 玻璃，图标随模式切换。两种按钮样式是不同类型，
    /// 分支各写一份，不用三目拼样式。
    @available(iOS 26.0, macOS 26.0, *)
    @ViewBuilder
    private var modeButton: some View {
        if isShuffleMode {
            Button(action: onToggleMode) {
                Image(systemName: "shuffle")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(onInk)
                    .frame(width: 48, height: 48)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .tint(ink)
            .accessibilityLabel("随机播放，点击切换为循环播放")
        } else {
            Button(action: onToggleMode) {
                Image(systemName: "repeat")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(ink)
                    .frame(width: 48, height: 48)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("循环播放，点击切换为随机播放")
        }
    }

    @available(iOS 26.0, macOS 26.0, *)
    private var playButton: some View {
        Button(action: onPlay) {
            HStack(spacing: Theme.Spacing.md) {
                Image(systemName: "play.fill")
                    .font(.system(size: 16, weight: .bold))
                Text("播放")
                    .font(AppFont.font(size: 15, weight: .bold))
            }
            .foregroundStyle(onInk)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
        }
        .buttonStyle(.glassProminent)
        .buttonBorderShape(.capsule)
        .tint(ink)
        .accessibilityLabel("播放全部")
    }

    #if os(iOS)
    @available(iOS 26.0, *)
    private var downloadButton: some View {
        Button(action: onDownload) {
            downloadGlyph
                .frame(width: 48, height: 48)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .accessibilityLabel(Text(verbatim: downloadAccessibilityLabel))
    }
    #endif

    private var legacyRow: some View {
        HStack(spacing: Theme.Spacing.page) {
            Button(action: onToggleMode) {
                Image(systemName: isShuffleMode ? "shuffle" : "repeat")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(isShuffleMode ? onInk : ink)
                    .frame(width: 48, height: 48)
                    .background(isShuffleMode ? ink : Color.clear, in: Circle())
                    .artistGlass(interactive: true, in: Circle())
                    .overlay(Circle().strokeBorder(ink.opacity(0.16), lineWidth: 0.8))
                    .contentShape(Circle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(isShuffleMode ? "随机播放，点击切换为循环播放" : "循环播放，点击切换为随机播放")

            Button(action: onPlay) {
                HStack(spacing: Theme.Spacing.md) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 16, weight: .bold))
                    Text("播放")
                        .font(AppFont.font(size: 15, weight: .bold))
                }
                .foregroundColor(onInk)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(ink, in: Capsule())
                .shadow(color: .black.opacity(0.22), radius: 12, y: 6)
                .contentShape(Capsule())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel("播放全部")

            #if os(iOS)
            Button(action: onDownload) {
                downloadGlyph
                    .frame(width: 48, height: 48)
                    .artistGlass(interactive: true, in: Circle())
                    .overlay(Circle().strokeBorder(ink.opacity(0.16), lineWidth: 0.8))
                    .contentShape(Circle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(Text(verbatim: downloadAccessibilityLabel))
            #endif
        }
    }

    /// 下载键字形：空闲朝下箭头、下载中转圈、已全部
    /// 下载对勾。状态如实呈现，不假装完成。
    @ViewBuilder
    private var downloadGlyph: some View {
        switch downloadState {
        case .idle:
            Image(systemName: "arrow.down")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(ink)
        case .downloading:
            ProgressView()
                .controlSize(.small)
                .tint(ink)
        case .downloaded:
            Image(systemName: "checkmark")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(ink)
        }
    }

    private var downloadAccessibilityLabel: String {
        switch downloadState {
        case .idle: return "下载全部歌曲"
        case .downloading(let count): return "正在下载 \(count) 首歌曲"
        case .downloaded: return "已全部下载"
        }
    }
}
