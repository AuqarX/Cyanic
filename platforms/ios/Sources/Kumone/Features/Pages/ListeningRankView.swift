#if os(iOS)
import SwiftUI

/// 听歌排行：按播放次数排名的歌曲列表。
///
/// 数据来源逐平台核实（2026-12-15）：
/// - 网易云：官方 `/api/v1/play/record`（type=1 最近一周 /
///   type=0 全部），真实账号播放次数。
/// - QQ：现有代码与公开接口证据中没有可核实的
///   逐曲播放次数排行接口，显示诚实空态，不用本地记录冒充
///   官方排行。
///
/// 平台跟随「我的」页平台球（进入时传入），页内也可切换。
struct ListeningRankView: View {
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var playback = PlaybackSnapshot.shared
    private var player: PlayerService { PlayerService.shared }
    @Environment(\.openLogin) private var openLogin
    @ObservedObject private var favorites = FavoritesStore.shared
    @ObservedObject private var cloudFavorites = CloudFavoriteStore.shared

    @State private var platform: LXCatalogPlatform
    @State private var week = true
    @State private var records: [PlayRecordItem] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var loadGeneration = 0

    init(platform: LXCatalogPlatform = .wy) {
        _platform = State(initialValue: platform == .aggregate ? .wy : platform)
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
        .task(id: "\(platform.rawValue)-\(week)-\(account.isLoggedIn)-\(loadGeneration)") {
            await load()
        }
        .refreshable { await load() }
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
                .accessibilityLabel("切换排行平台，当前\(platform.displayName)")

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
            ErrorStateView(message: errorMessage) { Task { await load() } }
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
            ForEach(Array(records.enumerated()), id: \.offset) { index, item in
                let track = item.song.normalizedForLXPlayback()
                let rowKey = track.playbackKey
                let isCurrent = rowKey == playback.currentKey
                TrackRow(
                    track: track,
                    playbackKey: rowKey,
                    index: index + 1,
                    style: .compact,
                    trailingText: item.playCount > 0 ? "\(item.playCount) 次" : nil,
                    isCurrent: isCurrent,
                    isPlayingCurrent: isCurrent && playback.isPlaying && !playback.showNowPlaying,
                    servedQuality: isCurrent ? playback.servedQuality : nil,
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

    @MainActor private func load() async {
        guard platform == .wy else { records = []; errorMessage = nil; return }
        guard account.isLoggedIn, let uid = account.profile?.userId else { records = []; return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            records = try await NeteaseAPI.playRecords(uid: uid, week: week)
        } catch {
            if error is CancellationError { return }
            errorMessage = "排行暂时无法读取，请稍后重试"
        }
    }
}
#endif
