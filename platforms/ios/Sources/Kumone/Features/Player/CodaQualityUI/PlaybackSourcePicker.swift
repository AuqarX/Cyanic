#if os(iOS)
import SwiftUI

/// 音源优选 (Coda `PlaybackSourcePicker`), opened from the
/// liquid-glass quality capsule under the scrubber: the current
/// playback, the source mode and desired quality, the song's
/// local copies, its own platform's tiers, the other account
/// platform's tiers, and the custom sources' answers. 酷狗/酷我
/// have no panel sections (user, 2026-12-18) — they stay
/// search-aggregate and playback-race sources, just not panel
/// rows. Picking a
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
    /// The row whose switch is landing (it spins; the rest
    /// are disabled).
    @State private var switchingOptionID: String?
    /// Rows whose switch failed, with the reason shown.
    @State private var failedRows: [String: String] = [:]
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
                        if best?.isCurrent == true {
                            Label("当前已是最佳音质", systemImage: "checkmark.seal.fill")
                                .font(AppFont.font(.caption))
                                .foregroundStyle(.green)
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
                                          isLoading: (isComparing && best == nil)
                                              || (switchingOptionID != nil && switchingOptionID == best?.id),
                                          isAvailable: best != nil && !(best?.isCurrent ?? false))
                    }
                    .buttonStyle(.plain)
                    .disabled(best == nil || (best?.isCurrent ?? false) || isSwitching)
                } footer: {
                    Text(bestFooter)
                }
                if loadState == .loaded, options.isEmpty {
                    Section {
                        Label("暂无可用音质", systemImage: "music.note.slash")
                            .font(AppFont.font(.callout))
                            .foregroundStyle(.secondary)
                    } footer: {
                        Text("所有音源都没有返回这首歌可播放的音质，可稍后重试或检查账号与网络。")
                    }
                }
                localSection
                if showsOfficialSection {
                    officialSection
                }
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
                            .disabled(isQueryingCustom || loadState == .loading || isSwitching)
                            .help("查询自定义音源，每个平台查到可用音质即停")
                    }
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
                if current.isTrial {
                    restrictionNotice("当前为试听片段，官方音质切换后仍为试听；其他平台与自定义音源可能提供完整版")
                }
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
                              isLoading: switchingOptionID == option.id,
                              isAvailable: option.isAvailable || option.isCurrent,
                              isBest: option.isBest,
                              isCurrent: option.isCurrent,
                              isFailed: failedRows[option.id] != nil)
        }
        .buttonStyle(.plain)
        .disabled(!option.isAvailable || isSwitching)
    }

    private func rowDetail(_ option: QualityPickerOption) -> String {
        var parts: [String] = []
        if option.isCurrent { parts.append("正在播放") }
        if option.sourceID == ownSourceID, isDesired(option.quality) { parts.append("期望音质") }
        if !option.detail.isEmpty { parts.append(option.detail) }
        if let facts = option.factsText { parts.append(facts) }
        if let failure = failedRows[option.id] { parts.append(failure) }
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

    /// The highest effective tier on offer. Ties break by the
    /// faster measured response, then by source order (a local
    /// file first, then the song's own platform, the other
    /// platforms, then the custom sources). Unavailable tiers
    /// are left out.
    private var best: QualityPickerOption? {
        var result: QualityPickerOption?
        for option in options where option.isAvailable {
            guard let current = result else { result = option; continue }
            if isPreferred(option, over: current) { result = option }
        }
        return result
    }

    private func isPreferred(_ candidate: QualityPickerOption, over current: QualityPickerOption) -> Bool {
        let candidateTier = tierRank(candidate)
        let currentTier = tierRank(current)
        if candidateTier != currentTier { return candidateTier > currentTier }
        // Same effective tier: the faster answer wins; an
        // unmeasured row loses to a measured one.
        switch (candidate.responseTimeMS, current.responseTimeMS) {
        case let (candidateMS?, currentMS?) where candidateMS != currentMS:
            return candidateMS < currentMS
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            break
        }
        return sourceRank(candidate) > sourceRank(current)
    }

    private func tierRank(_ option: QualityPickerOption) -> Int {
        // Spatial mixes share the top band; 优先全景声 puts the
        // spatial mix ahead of the master stereo file.
        var rank = AudioSourceTiers.rank(option.effectiveQuality)
        if settings.preferSpatialAudio, QualityRaceSpatialTiers.contains(option.effectiveQuality) {
            rank += 1000
        }
        return rank
    }

    private func sourceRank(_ option: QualityPickerOption) -> Int {
        if option.isLocal { return 3 }
        if option.sourceID == ownSourceID { return 2 }
        if option.sourceID == .custom { return 0 }
        return 1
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
        if loadState == .loaded, best == nil {
            return "没有可切换的音源：所有音源都没有返回可播放的音质（账号权限、版权或网络原因见各分区说明）。"
        }
        if best?.isCurrent == true {
            return "当前播放的已经是比对出的最佳音质，无需切换。"
        }
        return dataSource.hasCustomSources
            ? "比对本地文件、网易云与 QQ 音乐及已查到的自定义音源结果，切换到实际音质最高的一个，只影响当前歌曲；音质相同时响应更快的优先，其次本地文件。自定义音源不会自动发出请求，可点右上角「查询其余」补全。"
            : "比对本地文件与网易云、QQ 音乐的结果，切换到实际音质最高的一个，只影响当前歌曲。音质相同时响应更快的优先，其次本地文件。"
    }

    private var isComparing: Bool {
        loadState == .loading || isQueryingCustom
    }

    // MARK: - Loading and actions

    private var ownSourceID: AudioSourceID {
        AudioSourceQuery(track: track).origin ?? .netease
    }

    /// The own-platform section shows while loading (it hosts
    /// the progress and failure states) and for the two account
    /// platforms. A 酷狗/酷我-origin song lists 网易云/QQ as
    /// platform sections instead — no 酷狗/酷我 section exists.
    private var showsOfficialSection: Bool {
        loadState != .loaded || ownSourceID == .netease || ownSourceID == .qq
    }

    private var platformSourceIDs: [AudioSourceID] {
        var seen = Set<AudioSourceID>()
        var ids: [AudioSourceID] = []
        for option in options where !option.isLocal && option.sourceID != ownSourceID && option.sourceID != .custom
            && option.sourceID != .kugou && option.sourceID != .kuwo {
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
                if isPreferred(option, over: marked[current]) { bestIndex = index }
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
        switchingOptionID = option.id
        failedRows[option.id] = nil
        Task {
            let result = await dataSource.switchSource(option: option)
            isSwitching = false
            switchingOptionID = nil
            switch result {
            case .switched:
                FeedbackCenter.shared.show("已切换到\(option.sourceID.displayName) · \(option.title)", kind: .success)
                current = dataSource.currentState(track: track)
                options = markingBest(await dataSource.availableQualities(track: track))
                current = dataSource.currentState(track: track)
            case .savedPreferenceOnly(let note):
                FeedbackCenter.shared.show(note, kind: .info)
            case .failed(let reason):
                failedRows[option.id] = reason
                FeedbackCenter.shared.show(reason, kind: .failure)
                current = dataSource.currentState(track: track)
            }
        }
    }
}
#endif
