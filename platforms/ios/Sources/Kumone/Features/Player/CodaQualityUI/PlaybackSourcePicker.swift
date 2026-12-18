#if os(iOS)
import SwiftUI

/// 音源优选 (Coda `PlaybackSourcePicker`), opened from the
/// outlined quality capsule under the scrubber: the current
/// playback, the source mode and desired quality, the song's
/// local copies, its own platform's tiers, every other
/// platform's tiers, and the custom sources' answers. Picking a
/// row moves playback there at the current position; the best
/// is marked. All data comes through `QualityPickerDataSource`.
struct PlaybackSourcePicker: View {
    let track: Track
    var dataSource: any QualityPickerDataSource = CodaChainQualityPickerDataSource.shared

    @Environment(SettingsManager.self) private var settings
    @Environment(\.dismiss) private var dismiss

    @State private var options: [QualityPickerOption] = []
    @State private var loadState = LoadState.loading
    @State private var seededBestOffer: BestOffer?
    @State private var isSwitching = false
    @State private var isQueryingCustom = false
    @State private var current = QualityPickerCurrentState()

    private enum LoadState: Equatable {
        case loading, loaded, failed(String)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.name)
                            .font(AppFont.font(.headline))
                            .lineLimit(2)
                        if !current.description.isEmpty {
                            Text(current.description)
                                .font(AppFont.font(.subheadline))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        if let warning = current.warning {
                            Text(warning)
                                .font(AppFont.font(.caption))
                                .foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 2)
                }
                // Without a custom source the mode has nothing to
                // choose between; it stays only to undo a
                // third-party-only setting.
                if dataSource.hasCustomSources || settings.playbackSourceMode == .thirdParty {
                    PlaybackSourceModeSection(hasCustomSources: dataSource.hasCustomSources)
                }
                DesiredQualitySection { tier in
                    Task { await dataSource.applyDesiredQuality(tier) }
                }
                Section {
                    Button { if let best { choose(best) } } label: {
                        SourceOptionLabel(title: "切换到最佳音源", detail: bestDescription,
                                          isLoading: isComparing && best == nil,
                                          isAvailable: best != nil && !(best?.isCurrent ?? false))
                    }
                    .buttonStyle(.plain)
                    .disabled(best == nil || (best?.isCurrent ?? false))
                } footer: {
                    Text(bestFooter)
                }
                localSection
                officialSection
                ForEach(platformSourceIDs, id: \.self) { id in platformSection(id) }
                if dataSource.hasCustomSources {
                    customSection
                }
            }
            .navigationTitle("音源优选")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
                if dataSource.hasCustomSources {
                    ToolbarItem(placement: .primaryAction) {
                        Button { queryCustom() } label: { Label("查询其余", systemImage: "magnifyingglass") }
                            .disabled(isQueryingCustom || loadState == .loading)
                            .help("查询自定义音源，每个平台查到可用音质即停")
                    }
                }
            }
            .disabled(isSwitching)
            .overlay {
                if isSwitching {
                    ProgressView("正在切换音源…")
                        .padding(16)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
        .task { await load() }
        .onChange(of: PlayerService.shared.currentTrack?.playbackKey) { _, key in
            if key != track.playbackKey { dismiss() }
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var localSection: some View {
        let locals = options.filter(\.isLocal)
        if !locals.isEmpty {
            Section {
                ForEach(locals) { option in row(option) }
            } header: {
                Text("本地")
            } footer: {
                Text("已下载和已缓存的文件，无需联网即可播放。")
            }
        }
    }

    @ViewBuilder
    private var officialSection: some View {
        Section {
            switch loadState {
            case .loading:
                HStack(spacing: Theme.Spacing.md) {
                    ProgressView().controlSize(.small)
                    Text("正在获取音质…").foregroundStyle(.secondary)
                }
            case .failed(let reason):
                Text(reason)
                    .font(AppFont.font(.callout))
                    .foregroundStyle(.secondary)
            case .loaded:
                let officials = options.filter { $0.sourceID == ownSourceID }
                if officials.isEmpty {
                    Text("官方音源暂无可播放音质")
                        .font(AppFont.font(.callout))
                        .foregroundStyle(.secondary)
                } else if !officials.contains(where: \.isAvailable) {
                    restrictionNotice(officials.first?.unavailableReason ?? "当前账号没有这首歌的播放权限")
                }
                ForEach(officials) { option in row(option) }
            }
        } header: {
            Text(ownSourceID.displayName)
        } footer: {
            Text("选择官方音质会同时设为当前网络的期望音质。")
        }
    }

    private func platformSection(_ id: AudioSourceID) -> some View {
        Section {
            let rows = options.filter { $0.sourceID == id }
            if loadState == .loading {
                HStack(spacing: Theme.Spacing.md) {
                    ProgressView().controlSize(.small)
                    Text("正在获取音质…").foregroundStyle(.secondary)
                }
            } else if rows.isEmpty {
                Text("没有找到这首歌或暂无可播放音质")
                    .font(AppFont.font(.callout))
                    .foregroundStyle(.secondary)
            } else {
                if !rows.contains(where: \.isAvailable) {
                    restrictionNotice(rows.first?.unavailableReason ?? "当前账号没有这首歌的播放权限")
                }
                ForEach(rows) { option in row(option) }
            }
        } header: {
            Text(id.displayName)
        }
    }

    @ViewBuilder
    private var customSection: some View {
        Section {
            let rows = options.filter { $0.sourceID == .custom }
            if isQueryingCustom {
                HStack(spacing: Theme.Spacing.md) {
                    ProgressView().controlSize(.small)
                    Text("正在查询自定义音源…").foregroundStyle(.secondary)
                }
            }
            if rows.isEmpty && loadState != .loading && !isQueryingCustom {
                Text("尚未查询，点按右上角「查询其余」")
                    .font(AppFont.font(.callout))
                    .foregroundStyle(.secondary)
            }
            ForEach(rows) { option in row(option) }
        } header: {
            Text("自定义音源")
        }
    }

    private func row(_ option: QualityPickerOption) -> some View {
        Button { if !option.isCurrent { choose(option) } } label: {
            SourceOptionLabel(title: option.title,
                              detail: rowDetail(option),
                              warning: option.warning,
                              isAvailable: option.isAvailable || option.isCurrent,
                              isBest: option.isBest,
                              isCurrent: option.isCurrent)
        }
        .buttonStyle(.plain)
        .disabled(!option.isAvailable)
    }

    private func rowDetail(_ option: QualityPickerOption) -> String {
        var parts: [String] = []
        if option.isCurrent { parts.append("正在播放") }
        if option.sourceID == ownSourceID, isDesired(option.quality) { parts.append("期望音质") }
        if let bitrateText = option.bitrateText { parts.append(bitrateText) }
        if !option.detail.isEmpty { parts.append(option.detail) }
        if let reason = option.unavailableReason, !option.isCurrent { parts.append(reason) }
        return parts.joined(separator: " · ")
    }

    private func restrictionNotice(_ reason: String) -> some View {
        Label(reason, systemImage: "lock.fill")
            .font(AppFont.font(.callout))
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Best

    /// The highest effective tier on offer; a local file wins a
    /// tie, then the song's own platform, the other platforms in
    /// order, then the custom sources. Unavailable tiers are
    /// left out.
    private var best: QualityPickerOption? {
        var result: QualityPickerOption?
        for option in options where option.isAvailable {
            guard let current = result else { result = option; continue }
            if preference(option) > preference(current) { result = option }
        }
        return result
    }

    private func preference(_ option: QualityPickerOption) -> Int {
        let sourceRank: Int
        if option.isLocal { sourceRank = 3 }
        else if option.sourceID == ownSourceID { sourceRank = 2 }
        else if option.sourceID == .custom { sourceRank = 0 }
        else { sourceRank = 1 }
        // Spatial mixes share the top band; 优先全景声 puts the
        // spatial mix ahead of the master stereo file.
        var tierRank = AudioSourceTiers.rank(option.effectiveQuality)
        if settings.preferSpatialAudio, QualityRaceSpatialTiers.contains(option.effectiveQuality) {
            tierRank += 1000
        }
        return tierRank * 10 + sourceRank
    }

    private var bestDescription: String {
        if let best {
            return "\(best.sourceID.displayName) · \(SourceQualityOption.unifiedTitle(quality: best.effectiveQuality))"
        }
        if let offer = seededBestOffer, let quality = offer.quality {
            return "\(SourceQualityOption.unifiedTitle(quality: quality))（上次比对）"
        }
        return isComparing ? "正在比对各平台…" : "没有可用的音源"
    }

    private var bestFooter: String {
        dataSource.hasCustomSources
            ? "比对本地文件、各已启用平台与已查到的自定义音源结果，切换到音质最高的一个，只影响当前歌曲；音质相同时优先本地文件。自定义音源不会自动发出请求，可点右上角「查询其余」补全。"
            : "比对本地文件与各已启用平台的结果，切换到音质最高的一个，只影响当前歌曲。音质相同时优先本地文件。"
    }

    private var isComparing: Bool {
        loadState == .loading || isQueryingCustom
    }

    // MARK: - Loading and actions

    private var ownSourceID: AudioSourceID {
        AudioSourceQuery(track: track).origin ?? .netease
    }

    private var platformSourceIDs: [AudioSourceID] {
        var seen = Set<AudioSourceID>()
        var ids: [AudioSourceID] = []
        for option in options where !option.isLocal && option.sourceID != ownSourceID && option.sourceID != .custom {
            if seen.insert(option.sourceID).inserted { ids.append(option.sourceID) }
        }
        return ids
    }

    private func isDesired(_ quality: AudioQuality) -> Bool {
        settings.desiredQualityTier.quality == quality
    }

    /// Marks the best row on the model itself, so the row's
    /// 最佳 badge and the 切换到最佳音源 row read the same fact.
    private func markingBest(_ loaded: [QualityPickerOption]) -> [QualityPickerOption] {
        var marked = loaded
        var bestIndex: Int?
        for (index, option) in marked.enumerated() where option.isAvailable {
            if let current = bestIndex {
                if preference(option) > preference(marked[current]) { bestIndex = index }
            } else {
                bestIndex = index
            }
        }
        if let bestIndex { marked[bestIndex].isBest = true }
        return marked
    }

    private func load() async {
        current = dataSource.currentState(track: track)
        seededBestOffer = await dataSource.bestOffer(track: track)
        let loaded = await dataSource.availableQualities(track: track)
        guard !Task.isCancelled else { return }
        options = markingBest(loaded)
        loadState = .loaded
        current = dataSource.currentState(track: track)
    }

    private func queryCustom() {
        isQueryingCustom = true
        Task {
            let loaded = await dataSource.queryCustomSources(track: track)
            guard !Task.isCancelled else { return }
            options = markingBest(loaded)
            loadState = .loaded
            isQueryingCustom = false
            current = dataSource.currentState(track: track)
        }
    }

    private func choose(_ option: QualityPickerOption) {
        isSwitching = true
        Task {
            let result = await dataSource.switchSource(option: option)
            isSwitching = false
            switch result {
            case .switched:
                FeedbackCenter.shared.show("已切换到\(option.sourceID.displayName) · \(option.title)", kind: .success)
                current = dataSource.currentState(track: track)
                options = markingBest(await dataSource.availableQualities(track: track))
                current = dataSource.currentState(track: track)
            case .pendingIntegration(let note):
                FeedbackCenter.shared.show(note, kind: .info)
            case .failed(let reason):
                FeedbackCenter.shared.show(reason, kind: .failure)
            }
        }
    }
}
#endif
