import SwiftUI

// MARK: - 最近播放

struct RecentsView: View {
    private var player: PlayerService { PlayerService.shared }
    private var favorites = FavoritesStore.shared
    private var cloudFavorites = CloudFavoriteStore.shared

    private var tracks: [Track] { player.recentTracks }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.page) {
                HStack {
                    Text("按本机最近播放排序")
                        .font(AppFont.font(.subheadline, weight: .semibold))
                        .foregroundStyle(.secondary)

                    Spacer()

                    Button {
                        player.play(tracks: tracks, source: .none, context: .recents)
                    } label: {
                        Label("播放全部", systemImage: "play.fill")
                            .font(AppFont.font(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, Theme.Spacing.xxl)
                            .padding(.vertical, Theme.Spacing.md)
                            .background(Theme.accentGradient, in: Capsule())
                    }
                    .buttonStyle(.pressable)
                    .disabled(tracks.isEmpty)
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.top, Theme.Spacing.xl)

                if tracks.isEmpty {
                    EmptyStateView(icon: "clock", title: "暂无播放记录", subtitle: "在这里听过的歌会按时间出现")
                        .frame(minHeight: 300)
                } else {
                    recordList
                        .padding(.horizontal, Theme.Layout.contentInset - 10)
                }
                PlayerClearanceSpacer()
            }
        }
        .detailSoftTopScrollEdge()
        .navigationTitle("最近播放")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// 出现序行身份（build-165 崩溃修复）：最近播放
    /// 天然含同曲多次出现，playbackKey 裸 id 会撞；
    /// 与详情页 TrackList 同口径用「键#出现序」。
    private static func occurrenceKeys(_ tracks: [Track]) -> [String] {
        var counts: [String: Int] = [:]
        return tracks.map { track in
            let key = track.playbackKey
            let ordinal = counts[key, default: 0]
            counts[key] = ordinal + 1
            return "\(key)#\(ordinal)"
        }
    }

    private var recordList: some View {
        LazyVStack(spacing: Theme.Spacing.micro) {
            let currentKey = player.currentTrack?.playbackKey
            ForEach(Array(zip(Self.occurrenceKeys(tracks), tracks).enumerated()),
                    id: \.element.0) { index, pair in
                let track = pair.1
                let rowKey = track.playbackKey
                let isCurrent = rowKey == currentKey
                TrackRow(
                    track: track,
                    playbackKey: rowKey,
                    index: index + 1,
                    style: .compact,
                    isCurrent: isCurrent,
                    isPlayingCurrent: isCurrent && player.isPlaying && !player.showNowPlaying,
                    servedQuality: isCurrent ? player.servedQuality : nil,
                    isLocallyFavorite: favorites.contains(key: rowKey),
                    isCloudFavorite: cloudFavorites.displayContains(playbackKey: rowKey, track: track),
                    onToggleFavorite: { toggleTrackFavoriteWithToast(track) }
                ) {
                    player.play(tracks: tracks, source: .none, startAt: track, context: .recents)
                }
                .equatable()
            }
        }
    }
}

// MARK: - 音乐云盘

struct CloudView: View {
    @State private var items: [CloudSongItem] = []
    @State private var sizeInfo: String?
    @State private var isLoading = true
    /// 加载失败文案（阶段4）：失败与真空分开呈现，
    /// 无插件时 LX 入口抛 platformUnavailable，
    /// 不再误报「云盘还没有歌曲」。
    @State private var loadError: String?

    private var player: PlayerService { PlayerService.shared }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.page) {
                HStack {
                    if let sizeInfo {
                        Text(sizeInfo)
                            .font(AppFont.font(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        player.play(tracks: tracks, source: .cloud, context: .cloud)
                    } label: {
                        Label("播放全部", systemImage: "play.fill")
                            .font(AppFont.font(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, Theme.Spacing.xxl)
                            .padding(.vertical, Theme.Spacing.md)
                            .background(Theme.accentGradient, in: Capsule())
                    }
                    .buttonStyle(.pressable)
                    .disabled(items.isEmpty)
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.top, Theme.Spacing.xl)

                if isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else if let loadError {
                    VStack(spacing: Theme.Spacing.xxl) {
                        EmptyStateView(icon: "icloud.slash", title: "云盘暂时不可用",
                                       subtitle: LocalizedStringKey(loadError))
                        Button("重新加载") { Task { await load() } }
                            .buttonStyle(.borderedProminent)
                    }
                    .frame(minHeight: 300)
                } else if items.isEmpty {
                    EmptyStateView(icon: "icloud", title: "云盘还没有歌曲",
                                   subtitle: "在网易云音乐客户端上传的歌曲会出现在这里")
                        .frame(minHeight: 300)
                } else {
                    TrackListView(tracks: tracks, style: .compact, source: .cloud, context: .cloud)
                        .padding(.horizontal, Theme.Layout.contentInset - 10)
                }
                PlayerClearanceSpacer()
            }
        }
        .navigationTitle("音乐云盘")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if items.isEmpty {
                await load()
            }
        }
    }

    private var tracks: [Track] {
        items.compactMap(\.simpleSong)
    }

    private func load() async {
        isLoading = items.isEmpty
        loadError = nil
        do {
            // 阶段4 插件单路：经 LX 入口走插件云盘能力，
            // 无插件抛 platformUnavailable 落失败态。
            let response = try await LXCatalogService.cloudSongs(limit: 1000, offset: 0)
            items = response.data ?? []
            if let size = response.size, let max = response.maxSize, max > 0 {
                let used = String(format: "%.1f", Double(size) / 1_073_741_824)
                let total = String(format: "%.0f", Double(max) / 1_073_741_824)
                sizeInfo = String(localized: "已使用 \(used) GB / \(total) GB")
            }
        } catch is CancellationError {
            // 取消不落失败态，保留现行呈现。
        } catch {
            if items.isEmpty {
                loadError = ErrorStateView.friendlyPresentation(
                    for: error.localizedDescription).text
            }
        }
        isLoading = false
    }
}
