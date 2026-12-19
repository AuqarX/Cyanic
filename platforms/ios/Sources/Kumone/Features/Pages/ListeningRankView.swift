#if os(iOS)
import SwiftUI

/// 听歌排行（独立页）：按播放次数排名的歌曲列表。
///
/// 数据来源逐平台核实（2026-12-15）：
/// - 网易云：官方 `/api/v1/play/record`（type=1 最近一周 /
///   type=0 全部），真实账号播放次数。
/// - QQ：现有代码与公开接口证据中没有可核实的
///   逐曲播放次数排行接口，显示诚实空态，不用本地记录冒充
///   官方排行。
///
/// 平台跟随「我的」页平台球（进入时传入），页内也可切换。
/// 2026-12-19 自听歌报告页迁回独立页：周/总两榜缓存、
/// 账号切换清缓存与重试代次守卫沿用迁入报告页时的实现，
/// 接口调用与行口径原样。
struct ListeningRankView: View {
    @Environment(AccountStore.self) private var account
    @Environment(\.openLogin) private var openLogin
    private var player = PlayerService.shared
    private var favorites = FavoritesStore.shared
    private var cloudFavorites = CloudFavoriteStore.shared

    @State private var platform: LXCatalogPlatform
    @State private var week = true
    @State private var weekRecords: [PlayRecordItem] = []
    @State private var allRecords: [PlayRecordItem] = []
    @State private var allLoaded = false
    @State private var loadedUID = 0
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var loadGeneration = 0

    init(platform: LXCatalogPlatform = .wy) {
        _platform = State(initialValue: platform == .aggregate ? .wy : platform)
    }

    private var records: [PlayRecordItem] {
        week ? weekRecords : allRecords
    }

    private var tracks: [Track] {
        records.map { $0.song.normalizedForLXPlayback() }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.page) {
                header
                content
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Spacing.xl)
        }
        .detailSoftTopScrollEdge()
        .navigationTitle("听歌排行")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(platform.rawValue)-\(week)-\(account.profile?.userId ?? 0)-\(loadGeneration)") {
            await loadCurrentRank()
        }
        .refreshable {
            allLoaded = false
            loadGeneration += 1
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
            HStack(spacing: Theme.Spacing.lg) {
                Menu {
                    ForEach(LXCatalogPlatform.switcherCases) { candidate in
                        Button {
                            platform = candidate
                        } label: {
                            if platform == candidate {
                                Label {
                                    Text(candidate.displayName).fontWeight(.semibold)
                                } icon: {
                                    PlatformGlyph(platform: candidate, size: 18)
                                }
                            } else {
                                Label {
                                    Text(candidate.displayName)
                                } icon: {
                                    PlatformGlyph(platform: candidate, size: 18)
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: Theme.Spacing.sm) {
                        PlatformGlyph(platform: platform, size: 20)
                            .foregroundStyle(.primary)
                        Text(platform.displayName)
                            .font(AppFont.font(size: 17, weight: .bold))
                            .foregroundStyle(.primary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(Text(verbatim: "切换排行平台，当前\(platform.displayName)"))

                Spacer(minLength: Theme.Spacing.md)

                if platform == .wy, !records.isEmpty {
                    Button {
                        player.play(tracks: tracks, source: .none, startAtIndex: nil)
                    } label: {
                        Label("播放全部", systemImage: "play.fill")
                            .font(AppFont.font(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, Theme.Spacing.xxl)
                            .padding(.vertical, Theme.Spacing.md)
                            .background(Theme.accentGradient, in: Capsule())
                    }
                    .buttonStyle(.pressable)

                    Button {
                        player.play(tracks: tracks, source: .none, startAtIndex: nil, shuffleOrder: true)
                    } label: {
                        Label("随机播放", systemImage: "shuffle")
                            .font(AppFont.font(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, Theme.Spacing.xxl)
                            .padding(.vertical, Theme.Spacing.md)
                            .background(Color.primary.opacity(0.08), in: Capsule())
                    }
                    .buttonStyle(.pressable)
                }
            }

            if platform == .wy {
                Picker("排行范围", selection: $week) {
                    Text("最近一周").tag(true)
                    Text("全部").tag(false)
                }
                .pickerStyle(.segmented)
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if !OfficialCollectionsService.isLoggedIn(platform) {
            VStack(spacing: Theme.Spacing.page) {
                EmptyStateView(icon: "chart.bar",
                               title: "登录\(platform.displayName)查看听歌排行",
                               subtitle: "排行来自\(platform.displayName)账号的真实播放记录")
                    .frame(maxWidth: .infinity, minHeight: 220)
                Button("登录\(platform.displayName)") { openLogin() }
                    .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        } else if platform != .wy {
            VStack(spacing: Theme.Spacing.page) {
                EmptyStateView(icon: "chart.bar",
                               title: "该平台暂无听歌排行数据",
                               subtitle: "\(platform.displayName)暂未开放逐曲播放次数的排行接口，有数据后这里会直接展示")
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
            rankList
                .padding(.horizontal, Theme.Layout.contentInset - 10)
        }
    }

    private var rankList: some View {
        LazyVStack(spacing: Theme.Spacing.micro) {
            let currentKey = player.currentTrack?.playbackKey
            ForEach(Array(records.enumerated()), id: \.offset) { index, item in
                let track = item.song.normalizedForLXPlayback()
                let rowKey = track.playbackKey
                let isCurrent = rowKey == currentKey
                TrackRow(
                    track: track,
                    playbackKey: rowKey,
                    index: index + 1,
                    style: .compact,
                    trailingText: item.playCount > 0 ? "\(item.playCount) 次" : nil,
                    isCurrent: isCurrent,
                    isPlayingCurrent: isCurrent && player.isPlaying && !player.showNowPlaying,
                    servedQuality: isCurrent ? player.servedQuality : nil,
                    isLocallyFavorite: favorites.contains(key: rowKey),
                    isCloudFavorite: cloudFavorites.displayContains(playbackKey: rowKey, track: track),
                    onToggleFavorite: { toggleTrackFavoriteWithToast(track) }
                ) {
                    // 队列=排行完整曲目，位置落在被点行（重复歌
                    // 按行号落位，与详情内搜索点播同口径）。
                    player.play(tracks: tracks, source: .none, startAtIndex: index)
                }
                .equatable()
            }
        }
    }

    // MARK: - Load

    /// 按当前周/总口径加载：账号切换（uid 变化）先
    /// 清两榜缓存再拉，避免上一账号数据残留；重试
    /// 只需 bump loadGeneration，task 按当前口径重拉。
    /// 非网易云平台不发请求（空态由 content 呈现）。
    @MainActor private func loadCurrentRank() async {
        let uid = account.profile?.userId ?? 0
        if uid != loadedUID {
            loadedUID = uid
            weekRecords = []
            allRecords = []
            allLoaded = false
            errorMessage = nil
        }
        guard platform == .wy, account.isLoggedIn, uid != 0 else { return }
        if week {
            await loadRank(uid: uid, week: true)
        } else if !allLoaded {
            await loadRank(uid: uid, week: false)
        }
    }

    @MainActor private func loadRank(uid: Int, week: Bool) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let loaded = try await NeteaseAPI.playRecords(uid: uid, week: week)
            if week {
                weekRecords = loaded
            } else {
                allRecords = loaded
                allLoaded = true
            }
        } catch {
            if error is CancellationError { return }
            errorMessage = "排行暂时无法读取，请稍后重试"
        }
    }
}
#endif
