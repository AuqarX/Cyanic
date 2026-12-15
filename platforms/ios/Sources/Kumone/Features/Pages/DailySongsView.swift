import SwiftUI

/// 每日推荐详情页：与歌单详情页同一沉浸形态（全幅封面融合
/// 背景、Hero、玻璃操作行、歌曲列表），区别只有三处：
/// 操作行左键是随机/循环模式切换键（真实作用于播放队列
/// 模式）、右键是下载键（下载本页全部曲目）、右上不挂
/// 液态玻璃胶囊（无搜索/分享/…，返回走系统导航栏）。
/// 数据口径不变：网易模式走账号每日推荐接口、LX 模式走
/// 已选平台官方推荐，播放统一归一化到 LX 音源。
struct DailySongsView: View {
    @State private var tracks: [Track] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    /// 顶栏折叠进度（滚过封面区 0→1）：驱动系统导航栏
    /// 下方渐隐背板，与歌单详情页顶栏同一口径。
    @State private var topBarCollapse: CGFloat = 0
    #if os(iOS)
    @State private var showDownloadSheet = false
    @StateObject private var downloads = DownloadManager.shared
    #endif

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.openLogin) private var openLogin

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
                    VStack(alignment: .leading, spacing: 22) {
                        content(pageWidth: geometry.size.width)
                        PlayerClearanceSpacer()
                    }
                    .frame(width: geometry.size.width)
                    // 补偿滚动区顶部内容 inset，Hero 顶到屏幕最上沿。
                    .padding(.top, -scrollTopInset)
                }
                .detailFullBleedScroll(topInset: $scrollTopInset)
                .detailTopBarCollapse(pageWidth: geometry.size.width, progress: $topBarCollapse)

                // 系统导航栏的渐隐背板：滚过封面区后渐入一层
                // 磨砂垫在返回键与标题下方（口径同歌单详情
                // ArtistTopBar 的 collapseBackdrop），内容滚到
                // 栏下时渐隐溶入，不与标题文字重叠打架；在
                // 页面顶部完全透明，封面照常顶到最上沿。
                collapseBackdrop(safeAreaTop: geometry.safeAreaInsets.top,
                                 pageWidth: geometry.size.width)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .ignoresSafeArea(.all, edges: .top)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .environment(\.colorScheme, immersiveIsLight ? .light : .dark)
        .environment(\.detailInk, immersiveIsLight ? .black : .white)
        .navigationTitle("每日推荐")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .sheet(isPresented: $showDownloadSheet) {
            DownloadOptionsSheet(tracks: tracks)
        }
        #endif
        .task(id: taskID) {
            await load()
        }
    }

    private func collapseBackdrop(safeAreaTop: CGFloat, pageWidth: CGFloat) -> some View {
        let fadeDepth: CGFloat = 52
        let totalHeight = safeAreaTop + fadeDepth
        return Rectangle()
            .fill(.ultraThinMaterial.opacity(0.55))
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
            .opacity(topBarCollapse)
    }

    @ViewBuilder
    private func content(pageWidth: CGFloat) -> some View {
        if usesAccountDaily && !account.isLoggedIn {
            loginState
                .frame(minHeight: 520)
        } else if isLoading && tracks.isEmpty {
            DetailLoadingState(text: "正在载入每日推荐")
        } else if let errorMessage, tracks.isEmpty {
            ErrorStateView(message: errorMessage) {
                Task { await load() }
            }
            .frame(minHeight: 520)
        } else if tracks.isEmpty {
            EmptyStateView(icon: "calendar.badge.clock", title: "暂无每日推荐",
                           subtitle: "多听几首歌培养口味，每天 6:00 更新")
                .frame(minHeight: 520)
        } else {
            DetailCoverHero(
                coverURL: tracks.first?.album.picUrl?.resizedImageURL(1024),
                pageWidth: pageWidth,
                title: "每日推荐",
                metadataLine: "\(dateString) · \(dailyPlatformName) · \(tracks.count) 首"
            )

            DailyActionRow(
                isShuffleMode: player.shuffleEnabled,
                downloadState: downloadState,
                onToggleMode: { togglePlayMode() },
                onPlay: { playAll() },
                onDownload: { handleDownloadTap() }
            )

            DetailExpandableDescription(
                text: usesAccountDaily
                    ? "根据你的网易云音乐账号生成 · 每天 6:00 更新"
                    : "来自已选音源平台 · 每次打开时刷新"
            )
            .frame(maxWidth: .infinity)

            tracksSection
        }
    }

    private var tracksSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DetailTracksHeader(count: tracks.count)

            TrackListView(
                tracks: tracks,
                style: .playlist,
                source: .daily,
                context: .daily,
                showsSummary: false,
                showsBatchDownload: false,
                progressiveBatchSize: 80
            )
            .padding(.horizontal, 6)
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
        player.play(tracks: tracks, source: .daily, context: .daily)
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

    // MARK: - Data (unchanged)

    private var usesAccountDaily: Bool {
        settings.homeRecommendationMode == .netease
    }

    private var taskID: String {
        "daily-\(account.isLoggedIn)-\(settings.homeRecommendationMode.rawValue)-\(settings.homeRecommendationPlatform.rawValue)"
    }

    private var dailyPlatformName: String {
        usesAccountDaily ? "网易云音乐" : settings.homeRecommendationPlatform.displayName
    }

    private var loginState: some View {
        VStack(spacing: 14) {
            Image(systemName: "calendar.badge.plus")
                .font(.system(size: 42, weight: .medium))
                .foregroundStyle(Theme.accent)
            Text("登录后查看每日推荐")
                .font(.title3.weight(.semibold))
            Text("登录只用于同步推荐和听歌记录，播放仍然使用已导入的 LX 音源。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Button("去登录") { openLogin() }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .frame(minHeight: 44)
        }
        .frame(maxWidth: .infinity)
    }

    private var dateString: String {
        let fmt = DateFormatter()
        fmt.locale = .current
        fmt.setLocalizedDateFormatFromTemplate("MMMdEEEE")
        return fmt.string(from: .now)
    }

    private func load() async {
        if !usesAccountDaily {
            isLoading = true
            errorMessage = nil
            let content = await LXCatalogService.recommendedContent(
                platform: settings.homeRecommendationPlatform,
                limit: 50
            )
            guard !Task.isCancelled else { return }
            tracks = content.tracks.map { $0.normalizedForLXPlayback() }
            isLoading = false
            if tracks.isEmpty {
                errorMessage = "当前平台暂时没有可用的每日推荐，请刷新或切换平台。"
            }
            return
        }

        guard account.isLoggedIn else {
            isLoading = false
            errorMessage = String(localized: "登录后才能查看每日推荐")
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            // Daily recommendations come from NetEase's account API, but
            // playback must still use the selected LX source. Mark every
            // track with the same normalized source metadata as the home
            // NetEase feed so the row, quality picker, lyrics fallback and
            // player all see one consistent Track shape.
            let dailyTracks = try await NeteaseAPI.dailyRecommendSongs()
                .map { $0.normalizedForLXPlayback() }
            guard !Task.isCancelled else { return }
            tracks = dailyTracks
            isLoading = false
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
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
        Group {
            if #available(iOS 26.0, macOS 26.0, *) {
                GlassEffectContainer(spacing: 16) {
                    nativeRow
                }
            } else {
                legacyRow
            }
        }
        .frame(maxWidth: 430)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
    }

    @available(iOS 26.0, macOS 26.0, *)
    private var nativeRow: some View {
        HStack(spacing: 16) {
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
            HStack(spacing: 8) {
                Image(systemName: "play.fill")
                    .font(.system(size: 16, weight: .bold))
                Text("播放")
                    .font(.system(size: 15, weight: .bold))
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
        HStack(spacing: 16) {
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
                HStack(spacing: 8) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 16, weight: .bold))
                    Text("播放")
                        .font(.system(size: 15, weight: .bold))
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
