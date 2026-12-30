import SwiftUI

/// 汽水首页官方听歌模式板块（2026-12-31 定版）：
/// 首页汽水只保留 Hero + 本板块。模式入口全部来自
/// 插件接口有什么接什么：
/// - 听歌模式/场景：`coda.home@1.getListeningScenes`
///   （默认推荐/熟悉/新鲜 + 官方场景模式），点按经
///   `getSceneFeed` 取官方流首批起播；
/// - 电台：`coda.home@1.getHomeFeed` 的 radios 板块，
///   点按取电台曲目起播。
/// 接口取不到时明示缺口，不编入口、不假装可用。
struct QishuiHomeModesView: View {
    @State private var scenes: [PluginListeningScene] = []
    @State private var radios: [PlaylistSummary] = []
    @State private var loadState: LoadState = .loading
    @State private var busyKey: String?

    private enum LoadState: Equatable {
        case loading
        case loaded
        case unavailable(String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HomeSectionHeader(title: "汽水听歌模式", platforms: [.qs])
                .padding(.horizontal, Theme.Layout.contentInset)
            switch loadState {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 72)
            case .unavailable(let message):
                Text(message)
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Theme.Layout.contentInset)
            case .loaded:
                if scenes.isEmpty && radios.isEmpty {
                    Text("汽水插件未提供听歌模式入口（getListeningScenes / 电台均为空）。")
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, Theme.Layout.contentInset)
                }
                if !scenes.isEmpty {
                    sceneGrid
                }
                if !radios.isEmpty {
                    radioRail
                }
            }
        }
        .padding(.top, Theme.Spacing.xxl)
        .task { await load() }
    }

    /// 顶部三档（默认/熟悉/新鲜，插件 PREFERENCE_SCENES）
    /// 与下方场景模式宫格分开：三档为偏好模式，
    /// 宫格为官方场景（sceneId），均以接口返回为准。
    private var preferenceScenes: [PluginListeningScene] {
        scenes.filter { ["default", "familiar", "fresh"].contains($0.mode) }
    }

    private var sceneModes: [PluginListeningScene] {
        scenes.filter { !["default", "familiar", "fresh"].contains($0.mode) }
    }

    @ViewBuilder
    private var sceneGrid: some View {
        if !preferenceScenes.isEmpty {
            HStack(spacing: Theme.Spacing.md) {
                ForEach(preferenceScenes, id: \.mode) { scene in
                    Button {
                        Task { await playScene(scene) }
                    } label: {
                        HStack(spacing: Theme.Spacing.sm) {
                            Image(systemName: "play.circle.fill")
                                .foregroundStyle(Theme.accent)
                            Text(scene.title.replacingOccurrences(
                                of: "模式", with: "")
                                .replacingOccurrences(of: "推荐", with: ""))
                                .font(AppFont.font(.subheadline, weight: .semibold))
                                .lineLimit(1)
                            if busyKey == "scene-\(scene.mode)" {
                                ProgressView().controlSize(.small)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(
                            Color.primary.opacity(0.05),
                            in: RoundedRectangle(
                                cornerRadius: Theme.Radius.standard,
                                style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(busyKey != nil)
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
        if !sceneModes.isEmpty {
            // 场景宫格横滑分页（4 列 × 3 行一页），
            // 不是纵向长列表。
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHGrid(
                    rows: Array(
                        repeating: GridItem(.fixed(44), spacing: Theme.Spacing.md),
                        count: 3),
                    spacing: Theme.Spacing.md
                ) {
                    ForEach(sceneModes, id: \.mode) { scene in
                        Button {
                            Task { await playScene(scene) }
                        } label: {
                            HStack(spacing: Theme.Spacing.sm) {
                                Text(scene.title)
                                    .font(AppFont.font(.subheadline, weight: .medium))
                                    .lineLimit(1)
                                if busyKey == "scene-\(scene.mode)" {
                                    ProgressView().controlSize(.small)
                                }
                            }
                            .frame(width: 96, height: 44)
                            .background(
                                Color.primary.opacity(0.05),
                                in: RoundedRectangle(
                                    cornerRadius: Theme.Radius.standard,
                                    style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(busyKey != nil)
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, Theme.Layout.contentInset)
            }
            .scrollTargetBehavior(.viewAligned)
        }
    }

    private var radioRail: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Text("电台")
                .font(AppFont.font(.headline))
                .padding(.horizontal, Theme.Layout.contentInset)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Theme.Spacing.md) {
                    ForEach(radios) { radio in
                        Button {
                            Task { await playRadio(radio) }
                        } label: {
                            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                                CachedAsyncImage(
                                    url: radio.coverURL?.resizedImageURL(384),
                                    animated: false, maxPixelSize: 384,
                                    contentMode: .fill)
                                    .frame(width: 128, height: 128)
                                    .clipShape(RoundedRectangle(
                                        cornerRadius: Theme.Radius.card,
                                        style: .continuous))
                                Text(radio.name)
                                    .font(AppFont.font(.subheadline, weight: .medium))
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                if busyKey == "radio-\(radio.id)" {
                                    ProgressView().controlSize(.small)
                                }
                            }
                            .frame(width: 128, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .disabled(busyKey != nil)
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
    }

    @MainActor
    private func load() async {
        guard let plugin = PluginManager.shared.platform(for: .qishui) else {
            loadState = .unavailable("汽水音乐插件未启用，听歌模式不可用。")
            return
        }
        guard plugin.hasSession else {
            loadState = .unavailable("汽水音乐未登录，登录后显示官方听歌模式。")
            return
        }
        async let scenesTask = try? await plugin.listeningScenes()
        async let feedTask = try? await plugin.homeFeed(refresh: false)
        let loadedScenes = await scenesTask ?? []
        let feed = await feedTask
        var loadedRadios: [PlaylistSummary] = []
        if case .playlists(let playlists)? = feed?["radios"] {
            loadedRadios = playlists
        }
        scenes = loadedScenes
        radios = loadedRadios
        loadState = .loaded
    }

    @MainActor
    private func playScene(_ scene: PluginListeningScene) async {
        guard busyKey == nil,
              let plugin = PluginManager.shared.platform(for: .qishui)
        else { return }
        busyKey = "scene-\(scene.mode)"
        defer { busyKey = nil }
        let request = PluginSceneFeedRequest(
            kind: .scene(scene),
            state: PluginSceneFeedState(
                startedAt: Int64(Date().timeIntervalSince1970),
                requestCount: 0, cursor: "", hasMore: true),
            excluding: [], played: [])
        do {
            let page = try await plugin.sceneFeed(request)
            guard !page.songs.isEmpty else {
                FeedbackCenter.shared.show(
                    "「\(scene.title)」暂时没有可播放歌曲", kind: .warning)
                return
            }
            PlayerService.shared.play(
                tracks: page.songs, source: .none, context: nil)
        } catch {
            FeedbackCenter.shared.show(
                "「\(scene.title)」取流失败：\(error.localizedDescription)",
                kind: .warning)
        }
    }

    @MainActor
    private func playRadio(_ radio: PlaylistSummary) async {
        guard busyKey == nil else { return }
        busyKey = "radio-\(radio.id)"
        defer { busyKey = nil }
        do {
            let detail = try await LXCatalogService.playlistDetail(
                source: .qs, id: String(radio.id))
            guard !detail.tracks.isEmpty else {
                FeedbackCenter.shared.show(
                    "电台「\(radio.name)」暂时没有可播放歌曲", kind: .warning)
                return
            }
            PlayerService.shared.play(
                tracks: detail.tracks, source: .none, context: nil)
        } catch {
            FeedbackCenter.shared.show(
                "电台「\(radio.name)」取流失败：\(error.localizedDescription)",
                kind: .warning)
        }
    }
}
