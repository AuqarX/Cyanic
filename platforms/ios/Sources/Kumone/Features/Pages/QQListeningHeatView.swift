import SwiftUI
#if os(iOS)
import UIKit
#endif
import Observation

/// QQ「在听热度榜」详情页（fix265）：宿主自组榜。
///
/// 官方榜单体系与 QQ 插件都没有在听热度榜（核查见
/// QQListeningHeatClient），用户拍板宿主自组：候选池
/// QQ 热歌榜 300 + 飙升榜 100 + 新歌榜 100 去重，逐首
/// 取官方实时在听人数排序取前 100。页面明示自组与
/// 非官方原榜；总榜为本机峰值记录、口径写在页内。
///
/// 形态对齐每日推荐详情页（沉浸取色背景、Hero、系统
/// 液态玻璃分段胶囊、玻璃操作行），顶栏几何不变
/// （系统返回键 + 自研折叠标题）；行走详情页
/// .playlist 行（排名、封面、歌名歌手、…菜单），尾随
/// 文本是在听人数。点行以当前榜全量为队列起播，
/// 播放全部/随机同队列，不带合成播放上下文（最近
/// 播放不落无从重载的条目，听歌排行同口径）。
@MainActor
@Observable
final class QQListeningHeatViewModel {
    private(set) var result: QQListeningHeatClient.ChartResult?
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    /// 统计进度（已取人数 / 候选池），加载态如实呈现。
    private(set) var counted = 0
    private(set) var poolCount = 0

    @ObservationIgnored private var loadGeneration = 0

    func load(force: Bool = false) async {
        loadGeneration &+= 1
        let generation = loadGeneration
        isLoading = true
        errorMessage = nil
        counted = 0
        poolCount = 0
        do {
            let loaded = try await QQListeningHeatClient.chart(force: force) {
                [weak self] done, total in
                guard let self, generation == self.loadGeneration else { return }
                self.counted = done
                self.poolCount = total
            }
            guard generation == loadGeneration, !Task.isCancelled else { return }
            result = loaded
            isLoading = false
        } catch is CancellationError {
            if generation == loadGeneration { isLoading = false }
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            isLoading = false
            // 有旧榜单时保留可用内容，失败只提示；
            // 无内容才落错误态给重试。
            if result == nil {
                errorMessage = error.localizedDescription
            } else {
                FeedbackCenter.shared.show("刷新失败，已保留当前榜单", kind: .failure)
            }
        }
    }
}

struct QQListeningHeatView: View {
    @State private var model = QQListeningHeatViewModel()
    @State private var segment: HeatSegment = .daily
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    #if os(iOS)
    @State private var showDownloadSheet = false
    @State private var downloads = DownloadManager.shared
    #endif

    private var player: PlayerService { PlayerService.shared }
    private var favorites = FavoritesStore.shared
    private var cloudFavorites = CloudFavoriteStore.shared
    @Environment(\.openLogin) private var openLogin
    @Environment(\.detailTopBarInset) private var statusBarInset

    private var entries: [QQListeningHeatClient.Entry] {
        guard let result = model.result else { return [] }
        return segment == .daily ? result.daily : result.total
    }

    private var tracks: [Track] {
        entries.map { $0.track.normalizedForLXPlayback() }
    }

    private var isLoggedIn: Bool {
        QQMusicSessionStore.shared.isLoggedIn
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                ArtistFusedBackground(
                    imageURL: entries.first?.track.album.picUrl?.resizedImageURL(512),
                    isLight: $immersiveIsLight
                )

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.section) {
                        content(pageWidth: geometry.size.width)
                        PlayerClearanceSpacer()
                    }
                    .frame(width: geometry.size.width)
                    .padding(.top, -scrollTopInset)
                }
                .detailFullBleedScroll(topInset: $scrollTopInset)
                .refreshable {
                    await model.load(force: true)
                }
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
                        collapsedTitle(progress: progress,
                                       safeAreaTop: geometry.safeAreaInsets.top)
                    }
                }
            }
        }
        .environment(\.colorScheme, immersiveIsLight ? .light : .dark)
        .environment(\.detailInk, immersiveIsLight ? .black : .white)
        .publishDetailBackdrop(isLight: immersiveIsLight)
        .navigationTitle(systemNavTitle)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .sheet(isPresented: $showDownloadSheet) {
            DownloadOptionsSheet(tracks: tracks)
        }
        #endif
        .task(id: isLoggedIn) {
            guard isLoggedIn else { return }
            await model.load()
        }
    }

    private var systemNavTitle: String {
        #if os(iOS)
        return ""
        #else
        return "在听热度榜"
        #endif
    }

    /// 系统液态玻璃横胶囊：分段选择器可点选也可滑动
    /// 切换，与资料库/每日推荐横条同款。
    private var segmentBar: some View {
        Picker("在听热度榜分类", selection: $segment) {
            ForEach(HeatSegment.allCases) { item in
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

    @ViewBuilder
    private func collapsedTitle(progress: CGFloat, safeAreaTop: CGFloat) -> some View {
        #if os(iOS)
        let t = min(max((progress - 0.3) / 0.7, 0), 1)
        let eased = t * t * (3 - 2 * t)
        let statusTop = statusBarInset ?? max(safeAreaTop - 44, 0)
        return Text("在听热度榜")
            .font(AppFont.font(size: 15, weight: .semibold))
            .foregroundStyle(immersiveIsLight ? Color.black : Color.white)
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.top, statusTop)
            .opacity(UIDevice.current.userInterfaceIdiom == .pad ? 0 : eased)
            .allowsHitTesting(false)
            .accessibilityHidden(progress < 0.5)
            .accessibilityAddTraits(.isHeader)
        #else
        EmptyView()
        #endif
    }

    @ViewBuilder
    private func content(pageWidth: CGFloat) -> some View {
        if !isLoggedIn {
            loginState
                .frame(minHeight: 520)
        } else {
            DetailCoverHero(
                coverURL: entries.first?.track.album.picUrl?.resizedImageURL(1024),
                pageWidth: pageWidth,
                title: "在听热度榜",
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

            Text(verbatim: calibreNote)
                .font(AppFont.font(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Layout.contentInset)

            segmentContent
        }
    }

    private var metadataLine: String {
        if entries.isEmpty { return "QQ 音乐" }
        return "QQ 音乐 · \(segment.title) · \(entries.count) 首"
    }

    /// 口径明示小字（用户拍板自组榜的前提）：自组、
    /// 非官方原榜、人数来源、候选池与总榜峰值口径
    /// 全部写在页内，失败降级也如实追加，不静默。
    private var calibreNote: String {
        var note = "自组榜·人数为官方实时在听人数，非官方原榜。"
        switch segment {
        case .daily:
            if let result = model.result {
                note += "候选池为 QQ 热歌榜 300 + 飙升榜 100 + 新歌榜 100 去重共 \(result.poolCount) 首，按实时在听人数排序取前 100，池外歌曲不入榜。更新于 \(Self.timeFormatter.string(from: result.fetchedAt))，下拉可刷新。"
                if !result.missingCharts.isEmpty {
                    note += "\(result.missingCharts.joined(separator: "、"))本次未取到，榜单由其余候选池生成。"
                }
                if result.failedCount > 0 {
                    note += "有 \(result.failedCount) 首人数获取失败，未计入排名。"
                }
            } else {
                note += "候选池为 QQ 热歌榜 300 + 飙升榜 100 + 新歌榜 100 去重，按实时在听人数排序取前 100，池外歌曲不入榜。"
            }
        case .total:
            note += "总榜为本机记录的历史峰值在听人数（自首次打开本页起累计，仅候选池内歌曲），非官方累计口径；行尾人数为峰值。"
        }
        return note
    }

    @ViewBuilder
    private var segmentContent: some View {
        if model.isLoading && entries.isEmpty {
            DetailLoadingState(text: loadingText)
                .frame(minHeight: 320)
        } else if let errorMessage = model.errorMessage, entries.isEmpty {
            ErrorStateView(message: errorMessage) {
                Task { await model.load(force: true) }
            }
            .frame(minHeight: 320)
        } else if entries.isEmpty {
            EmptyStateView(
                icon: "chart.bar",
                title: "暂无在听数据",
                subtitle: "下拉刷新重试"
            )
            .frame(minHeight: 320)
        } else {
            tracksSection
        }
    }

    private var loadingText: String {
        if model.poolCount > 0 {
            return "正在统计在听人数（\(model.counted)/\(model.poolCount)）"
        }
        return "正在载入在听热度榜"
    }

    private var tracksSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            DetailTracksHeader(count: entries.count)

            LazyVStack(spacing: Theme.Spacing.micro) {
                let currentKey = player.currentTrack?.playbackKey
                let queue = tracks
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    let track = queue[index]
                    let rowKey = track.playbackKey
                    let isCurrent = rowKey == currentKey
                    TrackRow(
                        track: track,
                        playbackKey: rowKey,
                        index: index + 1,
                        style: .playlist,
                        trailingText: "\(entry.count.formatted()) 人",
                        isCurrent: isCurrent,
                        isPlayingCurrent: isCurrent && player.isPlaying && !player.showNowPlaying,
                        servedQuality: isCurrent ? player.servedQuality : nil,
                        isLocallyFavorite: favorites.contains(key: rowKey),
                        isCloudFavorite: cloudFavorites.displayContains(playbackKey: rowKey, track: track),
                        onToggleFavorite: { toggleTrackFavoriteWithToast(track) }
                    ) {
                        // 队列=当前榜全量，位置落在被点行。
                        player.play(tracks: queue, source: .none, startAtIndex: index)
                    }
                    .equatable()
                }
            }
            .padding(.horizontal, Theme.Spacing.sm)
        }
    }

    private var loginState: some View {
        VStack(spacing: Theme.Spacing.xxl) {
            Image(systemName: "person.crop.circle.badge.plus")
                .font(.system(size: 42, weight: .medium))
                .foregroundStyle(Theme.accent)
            Text("登录 QQ 音乐查看在听热度榜")
                .font(AppFont.font(.title3, weight: .semibold))
            Text("在听人数走 QQ 官方实时数据，需要 QQ 登录态。")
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

    // MARK: - Actions

    private func playAll() {
        guard !tracks.isEmpty else {
            FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
            return
        }
        player.play(tracks: tracks, source: .none, startAtIndex: nil)
    }

    /// 左键模式切换口径同每日推荐页：随机 ⇄ 列表循环，
    /// 真实作用于播放器队列模式。
    private func togglePlayMode() {
        guard !player.isFMMode else {
            FeedbackCenter.shared.show(String(localized: "漫游模式下不可切换播放模式"), kind: .failure)
            return
        }
        if player.shuffleEnabled {
            player.toggleShuffle()
            setRepeatMode(.all)
            FeedbackCenter.shared.show(String(localized: "列表循环"), kind: .info)
        } else {
            player.toggleShuffle()
            setRepeatMode(.off)
            FeedbackCenter.shared.show(String(localized: "随机播放"), kind: .info)
        }
    }

    private func setRepeatMode(_ target: RepeatMode) {
        for _ in 0..<2 {
            if player.repeatMode == target { break }
            player.cycleRepeatMode()
        }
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
                showDownloadSheet = true
            }
        }
        #endif
    }

    private static let timeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = .current
        fmt.setLocalizedDateFormatFromTemplate("HHmm")
        return fmt
    }()
}

/// 在听热度榜分段：日榜（实时在听人数排序）与总榜
/// （本机峰值记录），口径见页内明示小字。
enum HeatSegment: String, CaseIterable, Identifiable {
    case daily
    case total

    var id: String { rawValue }

    var title: String {
        switch self {
        case .daily: return "日榜"
        case .total: return "总榜"
        }
    }
}
