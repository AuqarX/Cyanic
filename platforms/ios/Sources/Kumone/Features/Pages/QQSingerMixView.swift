import SwiftUI
#if os(iOS)
import UIKit
#endif
import Observation

/// QQ 官方「歌手漫游」AI Mix 详情页（fix265）：推荐页
/// 第二页歌手漫游卡点卡身进入，卡上播放键直接起播
/// 不进本页。数据为账号名下官方 Mix 歌单（50 首每日
/// 更新，`LXCatalogService.qqSingerMix` 发现+取曲）；
/// 官方 Mix 未取到时落明示空态给重试，不拿猜你喜欢
/// 流冒充官方 Mix 列表（卡面起播回退口径见 HomeView）。
///
/// 形态对齐现有详情页（沉浸取色背景、Hero、玻璃操作
/// 行、.playlist 行），顶栏几何不变（系统返回键 +
/// 自研折叠标题）。点行以 Mix 全量为队列起播，播放
/// 全部同队列，歌单上下文不挂电台续拉。
@MainActor
@Observable
final class QQSingerMixViewModel {
    private(set) var mix: LXCatalogService.QQSingerMix?
    private(set) var isLoading = false
    private(set) var loadFailed = false

    @ObservationIgnored private var loadGeneration = 0

    func load() async {
        loadGeneration &+= 1
        let generation = loadGeneration
        isLoading = true
        loadFailed = false
        let loaded = await LXCatalogService.qqSingerMix()
        guard generation == loadGeneration, !Task.isCancelled else { return }
        isLoading = false
        if let loaded {
            mix = loaded
        } else if mix == nil {
            loadFailed = true
        } else {
            FeedbackCenter.shared.show("刷新失败，已保留当前列表", kind: .failure)
        }
    }
}

struct QQSingerMixView: View {
    @State private var model = QQSingerMixViewModel()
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

    private var tracks: [Track] {
        (model.mix?.tracks ?? []).map { $0.normalizedForLXPlayback() }
    }

    private var isLoggedIn: Bool {
        QQMusicSessionStore.shared.isLoggedIn
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                ArtistFusedBackground(
                    imageURL: model.mix?.coverURL
                        ?? tracks.first?.album.picUrl?.resizedImageURL(512),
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
                    await model.load()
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
        return "歌手漫游"
        #endif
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
        return Text("歌手漫游")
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
                coverURL: model.mix?.coverURL
                    ?? tracks.first?.album.picUrl?.resizedImageURL(1024),
                pageWidth: pageWidth,
                title: "歌手漫游",
                metadataLine: metadataLine
            )

            DailyActionRow(
                isShuffleMode: player.shuffleEnabled,
                downloadState: downloadState,
                onToggleMode: { togglePlayMode() },
                onPlay: { playAll() },
                onDownload: { handleDownloadTap() }
            )

            Text(verbatim: "QQ 官方 AI Mix 歌单，每日更新。")
                .font(AppFont.font(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Layout.contentInset)

            listContent
        }
    }

    private var metadataLine: String {
        if tracks.isEmpty { return "QQ 音乐 · 官方 AI Mix" }
        return "QQ 音乐 · 官方 AI Mix · \(tracks.count) 首"
    }

    @ViewBuilder
    private var listContent: some View {
        if model.isLoading && tracks.isEmpty {
            DetailLoadingState(text: "正在载入歌手漫游")
                .frame(minHeight: 320)
        } else if tracks.isEmpty {
            VStack(spacing: Theme.Spacing.xl) {
                EmptyStateView(
                    icon: "music.note.list",
                    title: "官方 Mix 暂时没有取到",
                    subtitle: "账号名下未发现歌手漫游 Mix 或取曲失败，下拉刷新重试"
                )
                Button("重试") {
                    Task { await model.load() }
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
            }
            .frame(minHeight: 320)
        } else {
            tracksSection
        }
    }

    private var tracksSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            DetailTracksHeader(count: tracks.count)

            LazyVStack(spacing: Theme.Spacing.micro) {
                let currentKey = player.currentTrack?.playbackKey
                let queue = tracks
                ForEach(Array(queue.enumerated()), id: \.element.playbackKey) { index, track in
                    let rowKey = track.playbackKey
                    let isCurrent = rowKey == currentKey
                    TrackRow(
                        track: track,
                        playbackKey: rowKey,
                        index: index + 1,
                        style: .playlist,
                        isCurrent: isCurrent,
                        isPlayingCurrent: isCurrent && player.isPlaying && !player.showNowPlaying,
                        servedQuality: isCurrent ? player.servedQuality : nil,
                        isLocallyFavorite: favorites.contains(key: rowKey),
                        isCloudFavorite: cloudFavorites.displayContains(playbackKey: rowKey, track: track),
                        onToggleFavorite: { toggleTrackFavoriteWithToast(track) }
                    ) {
                        play(startAt: index)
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
            Text("登录 QQ 音乐查看歌手漫游")
                .font(AppFont.font(.title3, weight: .semibold))
            Text("歌手漫游是账号名下的官方 AI Mix 歌单，需要 QQ 登录态。")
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

    private func play(startAt index: Int?) {
        guard let mix = model.mix, !tracks.isEmpty else {
            FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
            return
        }
        player.play(tracks: tracks, source: .none, startAtIndex: index,
                    context: .lxPlaylist(platform: .tx, id: mix.playlistID,
                                         name: mix.name))
    }

    private func playAll() {
        play(startAt: nil)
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
}
