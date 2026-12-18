#if os(iOS)
import SwiftUI

/// 音源优选 (Coda `PlaybackSourcePicker`), opened from the
/// liquid-glass quality capsule: the current playback, the
/// source mode and desired quality, the best source, the
/// song's local copies, its own platform's official tiers,
/// the other account platform's tiers, and one section per
/// custom script. 酷狗/酷我 have no panel sections (user,
/// 2026-12-18) — they stay search-aggregate and playback-race
/// sources, just not panel rows. Picking a row moves playback
/// there at the current position. All data comes through
/// `QualityPickerDataSource`.
struct PlaybackSourcePicker: View {
    let track: Track
    let dataSource: any QualityPickerDataSource

    @Environment(SettingsManager.self) private var settings
    @Environment(\.dismiss) private var dismiss

    @State private var current = QualityPickerCurrentState()
    @State private var officialState = SectionState.loading
    @State private var platformStates: [AudioSourceID: SectionState] = [:]
    @State private var localOptions: [SourceQualityOption] = []
    @State private var measuredBitrate: Int?
    @State private var isSwitching = false
    @State private var switchingID: String?
    @State private var failedRows: [String: String] = [:]
    @State private var search: CodaChainCustomSourceSearch?

    private enum SectionState: Equatable {
        case loading
        case restricted(String)
        case loaded(PlaybackSourceResolver.SectionResult)
        case failed(String)

        static func == (lhs: SectionState, rhs: SectionState) -> Bool {
            switch (lhs, rhs) {
            case (.loading, .loading): true
            case (.restricted(let a), .restricted(let b)): a == b
            case (.failed(let a), .failed(let b)): a == b
            case (.loaded(let a), .loaded(let b)):
                a.options == b.options && a.failure == b.failure
            default: false
            }
        }
    }

    private var hasCustomSources: Bool {
        CodaChainCustomSourceStore.shared.hasEnabledSources
    }

    private var platformIDs: [AudioSourceID] {
        let own = AudioSourceQuery(track: track).origin
        return [AudioSourceID.netease, .qq].filter { $0 != own }
    }

    var body: some View {
        NavigationStack {
            Form {
                headerSection
                if hasCustomSources || settings.playbackSourceMode == .thirdParty {
                    PlaybackSourceModeSection(hasCustomSources: hasCustomSources)
                }
                DesiredQualitySection { tier in
                    Task {
                        await dataSource.applyDesiredQuality(
                            track: track, quality: tier.requestedQuality,
                            alwaysHighest: tier == .highest)
                        refreshCurrent()
                    }
                }
                bestSection
                localSection
                officialSection
                ForEach(platformIDs, id: \.self) { id in platformSection(id) }
                if hasCustomSources, let search {
                    CustomSourceSections(
                        search: search, current: current,
                        switchingID: switchingID, failedRows: failedRows,
                        choose: { pin in chooseCustom(pin) })
                }
            }
            .navigationTitle("音源优选")
            .navigationBarTitleDisplayMode(.inline)
            .disabled(isSwitching)
            .overlay {
                if isSwitching {
                    ProgressView("正在切换音源…")
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
                if hasCustomSources, let search {
                    ToolbarItem(placement: .primaryAction) {
                        Button { search.start() } label: {
                            Label("查询其余", systemImage: "magnifyingglass")
                        }
                        .disabled(search.isSearching || !search.hasUnasked)
                        .help("查询自定义音源，每个平台查到可用音质即停")
                    }
                }
            }
            .task {
                search = dataSource.customSearch(track: track)
                refreshCurrent()
                await loadLocal()
                await loadOfficial()
            }
            .task(id: bitrateKey) {
                measuredBitrate = await dataSource.measuredBitrate(track: track)
                refreshCurrent()
            }
            .task {
                for id in platformIDs { await loadPlatform(id) }
            }
            .onDisappear { search?.cancel() }
            .onChange(of: PlayerService.shared.currentTrack?.playbackKey) { _, _ in
                dismiss()
            }
        }
    }

    private var bitrateKey: String {
        "\(track.playbackKey)|\(current.servingSourceID?.rawValue ?? "")|\(current.quality?.rawValue ?? "")"
    }

    private func refreshCurrent() {
        current = dataSource.currentState(track: track)
        if let measuredBitrate, current.servedBitrate == nil {
            current.servedBitrate = measuredBitrate
        }
    }

    private var headerSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 3) {
                Text(track.name)
                    .font(AppFont.font(.headline))
                    .lineLimit(2)
                if let description = current.description {
                    Text(description)
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if let warning = checkedWarning {
                    Text(warning)
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if current.isTrial {
                    Label("当前为试听片段", systemImage: "exclamationmark.triangle")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.orange)
                }
                if bestChoice?.isCurrent == true {
                    Label("当前已是最佳音质", systemImage: "checkmark.seal.fill")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.green)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var checkedWarning: String? {
        guard let quality = current.quality else { return current.warning }
        let option = SourceQualityOption(
            quality: quality, token: quality.lxType, title: "",
            sourceID: current.servingSourceID ?? .custom)
            .served(quality)
        return option.checked(bitrate: measuredBitrate ?? current.servedBitrate).warning
            ?? current.warning
    }

    private struct BestCandidate {
        var choice: PlaybackSourceChoice
        var quality: AudioQuality
        var label: String
        var isCurrent: Bool
        var preference: Int
    }

    /// bestChoice memo (perf fix 2.17): the candidate scan
    /// ran on every access — header, best section and
    /// every option row, per body pass, while search
    /// answers stream in. The memo keys on a cheap hash
    /// of everything the scan reads; unchanged inputs
    /// return the cached candidate.
    private final class BestChoiceMemo {
        var key: Int?
        var value: BestCandidate?
    }

    @State private var bestChoiceMemo = BestChoiceMemo()

    private var bestChoiceCacheKey: Int {
        var hasher = Hasher()
        func combineOptions(_ options: [SourceQualityOption]) {
            hasher.combine(options.count)
            for option in options {
                hasher.combine(option.id)
                hasher.combine(option.effectiveQuality.rawValue)
                hasher.combine(option.available)
                hasher.combine(option.sourceID.rawValue)
            }
        }
        combineOptions(localOptions)
        switch officialState {
        case .loaded(let result): combineOptions(result.options)
        case .loading: hasher.combine(1)
        case .restricted: hasher.combine(2)
        case .failed: hasher.combine(3)
        }
        for id in platformIDs {
            hasher.combine(id.rawValue)
            switch platformStates[id] ?? .loading {
            case .loaded(let result): combineOptions(result.options)
            case .loading: hasher.combine(1)
            case .restricted: hasher.combine(2)
            case .failed: hasher.combine(3)
            }
        }
        hasher.combine(search?.bestPin)
        hasher.combine(current.servingSourceID?.rawValue)
        hasher.combine(current.quality?.rawValue)
        hasher.combine(current.servingPin)
        return hasher.finalize()
    }

    private var isComparing: Bool {
        if case .loading = officialState { return true }
        return platformStates.values.contains { $0 == .loading }
    }

    private var bestChoice: BestCandidate? {
        let key = bestChoiceCacheKey
        if bestChoiceMemo.key == key { return bestChoiceMemo.value }
        let value = computeBestChoice()
        bestChoiceMemo.key = key
        bestChoiceMemo.value = value
        return value
    }

    private func computeBestChoice() -> BestCandidate? {
        var candidates: [BestCandidate] = []
        for option in localOptions {
            candidates.append(BestCandidate(
                choice: option.sourceID == .local ? .downloaded : .cached,
                quality: option.effectiveQuality,
                label: option.title,
                isCurrent: current.servingSourceID == option.sourceID,
                preference: Self.preference(option.effectiveQuality)))
        }
        if case .loaded(let result) = officialState {
            // The origin query is built once, not per option.
            let origin = AudioSourceQuery(track: track).origin
            for option in result.options where option.available {
                candidates.append(BestCandidate(
                    choice: .official(option.quality),
                    quality: option.effectiveQuality,
                    label: "\(origin?.displayName ?? "官方") · \(option.title)",
                    isCurrent: current.servingSourceID == origin
                        && current.quality == option.effectiveQuality,
                    preference: Self.preference(option.effectiveQuality)))
            }
        }
        for id in platformIDs {
            if case .loaded(let result) = platformStates[id] {
                for option in result.options where option.available {
                    candidates.append(BestCandidate(
                        choice: .platform(id, option.quality),
                        quality: option.effectiveQuality,
                        label: "\(id.displayName) · \(option.title)",
                        isCurrent: current.servingSourceID == id
                            && current.quality == option.effectiveQuality,
                        preference: Self.preference(option.effectiveQuality)))
                }
            }
        }
        if let pin = search?.bestPin,
           let found = search?.sources.flatMap(\.platforms).flatMap(\.rows)
               .first(where: { $0.pin == pin })?.result?.found,
           let quality = found.quality {
            candidates.append(BestCandidate(
                choice: .custom(pin), quality: quality,
                label: "\(pin.sourceName) · \(pin.platformName) · \(quality.unifiedName)",
                isCurrent: current.servingPin == pin,
                preference: Self.preference(quality)))
        }
        return candidates.reduce(nil) { best, candidate in
            guard let best else { return candidate }
            return candidate.preference > best.preference ? candidate : best
        }
    }

    private static func preference(_ quality: AudioQuality) -> Int {
        var value = AudioSourceTiers.rank(quality) * 10
        switch quality {
        case .surround: value += 3
        case .master: value += 2
        case .atmos, .dolby: value += 1
        default: break
        }
        return value
    }

    private var bestDescription: String {
        if let best = bestChoice { return best.label }
        return isComparing ? "正在比对各平台…" : "没有可用的音源"
    }

    private var bestFooter: String {
        hasCustomSources
            ? "按音质高低从官方接口与自定义音源中选最好的，音质相同时优先本地文件。"
            : "按音质高低从官方接口中选最好的，音质相同时优先本地文件。"
    }

    private var bestSection: some View {
        Section {
            Button {
                if let best = bestChoice {
                    choose(best.choice, quality: best.quality, id: "best")
                }
            } label: {
                SourceOptionLabel(
                    title: "切换到最佳音源", detail: bestDescription,
                    isLoading: (isComparing && bestChoice == nil) || switchingID == "best",
                    isAvailable: bestChoice != nil && !(bestChoice?.isCurrent ?? false))
            }
            .buttonStyle(.plain)
            .disabled(bestChoice == nil || (bestChoice?.isCurrent ?? false) || isSwitching)
        } footer: {
            Text(bestFooter)
        }
    }

    @ViewBuilder
    private var localSection: some View {
        if !localOptions.isEmpty {
            Section("本地") {
                ForEach(localOptions, id: \.id) { option in
                    optionRow(option, choice: option.sourceID == .local ? .downloaded : .cached)
                }
            }
        }
    }

    private func loadLocal() async {
        localOptions = await dataSource.localQualities(track: track)
    }

    @ViewBuilder
    private var officialSection: some View {
        Section {
            switch officialState {
            case .loading:
                HStack {
                    ProgressView()
                    Text("正在查询官方音质…").foregroundStyle(.secondary)
                }
            case .restricted(let reason), .failed(let reason):
                Text(reason).foregroundStyle(.red)
            case .loaded(let result):
                if result.isRestricted, let failure = result.failure {
                    Text(failure).foregroundStyle(.red)
                }
                ForEach(result.options, id: \.id) { option in
                    optionRow(option, choice: .official(option.quality))
                }
                if current.isTrial {
                    Label("当前歌曲仅可试听，完整播放需要会员或购买",
                          systemImage: "exclamationmark.triangle")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.orange)
                }
            }
        } header: {
            if let account = dataSource.accountHeader(track: track) {
                PlaybackSourceAccountHeader(account: account)
            } else {
                Text("官方")
            }
        } footer: {
            Text("选择官方音质会同时设为当前网络的期望音质")
        }
    }

    private func loadOfficial() async {
        let result = await dataSource.officialQualities(track: track)
        if result.options.isEmpty, let failure = result.failure {
            officialState = result.isRestricted ? .restricted(failure) : .failed(failure)
        } else {
            officialState = .loaded(result)
        }
    }

    @ViewBuilder
    private func platformSection(_ id: AudioSourceID) -> some View {
        Section(id.displayName) {
            switch platformStates[id] ?? .loading {
            case .loading:
                HStack {
                    ProgressView()
                    Text("正在查询…").foregroundStyle(.secondary)
                }
            case .restricted(let reason), .failed(let reason):
                Text(reason).foregroundStyle(.red)
            case .loaded(let result):
                if result.isRestricted, let failure = result.failure {
                    Text(failure).foregroundStyle(.red)
                }
                ForEach(result.options, id: \.id) { option in
                    optionRow(option, choice: .platform(id, option.quality))
                }
            }
        }
    }

    private func loadPlatform(_ id: AudioSourceID) async {
        platformStates[id] = .loading
        let result = await dataSource.platformQualities(track: track, source: id)
        if result.options.isEmpty, let failure = result.failure {
            platformStates[id] = result.isRestricted ? .restricted(failure) : .failed(failure)
        } else {
            platformStates[id] = .loaded(result)
        }
    }

    @ViewBuilder
    private func optionRow(_ option: SourceQualityOption,
                           choice: PlaybackSourceChoice) -> some View {
        let isCurrent = isCurrentRow(option, choice: choice)
        let checked = isCurrent
            ? option.checked(bitrate: measuredBitrate ?? current.servedBitrate)
            : option
        Button {
            guard option.available, !isCurrent else { return }
            choose(choice, quality: option.quality, id: option.id)
        } label: {
            SourceOptionLabel(
                title: option.title,
                detail: rowDetail(option),
                warning: checked.warning,
                isCurrent: isCurrent,
                isBest: bestChoice?.choice == choice && bestChoice?.quality == option.effectiveQuality,
                isLoading: switchingID == option.id,
                isAvailable: option.available,
                isFailed: failedRows[option.id] != nil)
        }
        .buttonStyle(.plain)
        .disabled(!option.available || isSwitching)
    }

    private func rowDetail(_ option: SourceQualityOption) -> String {
        var parts: [String] = []
        if !option.detail.isEmpty { parts.append(option.detail) }
        if option.cachedFrom != nil { parts.append("已缓存") }
        if let failed = failedRows[option.id] { parts.append(failed) }
        return parts.joined(separator: " · ")
    }

    private func isCurrentRow(_ option: SourceQualityOption,
                              choice: PlaybackSourceChoice) -> Bool {
        switch choice {
        case .downloaded:
            return current.servingSourceID == .local
        case .cached:
            return current.servingSourceID == .cache
        case .official:
            return current.servingSourceID == AudioSourceQuery(track: track).origin
                && current.quality == option.effectiveQuality
        case .platform(let id, _):
            return current.servingSourceID == id
                && current.quality == option.effectiveQuality
        case .custom(let pin):
            return current.servingPin == pin
        }
    }

    private func choose(_ choice: PlaybackSourceChoice, quality: AudioQuality, id: String) {
        guard !isSwitching else { return }
        isSwitching = true
        switchingID = id
        failedRows[id] = nil
        Task {
            await dataSource.switchSource(track: track, choice: choice, quality: quality)
            refreshCurrent()
            let landed = isCurrentRow(
                SourceQualityOption(quality: quality, token: quality.lxType,
                                    title: "", sourceID: .custom),
                choice: choice)
            if !landed, current.quality != quality {
                failedRows[id] = "切换未生效，已继续原音质播放"
            }
            isSwitching = false
            switchingID = nil
        }
    }

    private func chooseCustom(_ pin: CustomSourcePin) {
        choose(.custom(pin), quality: pin.quality, id: "custom|\(pin.sourceID)|\(pin.platform)|\(pin.token)")
    }
}

/// The account line over the official tiers (Coda
/// `PlaybackSourceAccountHeader`): platform, avatar, nickname,
/// member badge or 未登录.
struct PlaybackSourceAccountHeader: View {
    let account: QualityPickerAccount

    var body: some View {
        HStack(spacing: 6) {
            Text(account.platformName)
            if let avatarURL = account.avatarURL {
                AsyncImage(url: avatarURL) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.secondary.opacity(0.2)
                }
                .frame(width: 18, height: 18)
                .clipShape(Circle())
            }
            if let nickname = account.nickname {
                Text(nickname)
            }
            if let badge = account.memberBadge {
                Text(badge)
                    .font(AppFont.font(.caption2))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.secondary.opacity(0.2), in: Capsule())
            } else if !account.isLoggedIn {
                Text("未登录").foregroundStyle(.tertiary)
            }
        }
        .textCase(nil)
    }
}

/// One section per custom script (Coda `CustomSourceSections`):
/// the script's name, then its platform rows. A found row
/// picks; an unasked row asks.
struct CustomSourceSections: View {
    @Bindable var search: CodaChainCustomSourceSearch
    let current: QualityPickerCurrentState
    let switchingID: String?
    let failedRows: [String: String]
    let choose: (CustomSourcePin) -> Void

    var body: some View {
        ForEach(search.sources) { source in
            Section {
                if let failure = source.failure {
                    Text(failure)
                        .font(AppFont.font(.callout))
                        .foregroundStyle(.red)
                } else if source.platforms.isEmpty {
                    Text(source.isLoading ? "正在加载音源" : "尚未加载，查询时载入")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(source.platforms) { platform in
                        ForEach(platform.rows) { row in
                            rowView(row)
                        }
                    }
                }
            } header: {
                HStack(spacing: 6) {
                    Text(source.sourceName)
                    if source.isLoading { ProgressView() }
                }
                .textCase(nil)
            }
        }
    }

    @ViewBuilder
    private func rowView(_ row: CodaChainCustomSourceSearch.Row) -> some View {
        let isCurrent = current.servingPin == row.pin
        let rowID = "custom|\(row.pin.sourceID)|\(row.pin.platform)|\(row.pin.token)"
        Button {
            if row.result?.found != nil {
                choose(row.pin)
            } else if row.result == nil {
                search.query(row.pin)
            }
        } label: {
            SourceOptionLabel(
                title: "\(row.pin.platformName) · \(row.pin.tokenTitle)",
                detail: detail(for: row, isCurrent: isCurrent),
                warning: search.warning(for: row),
                isCurrent: isCurrent,
                isBest: search.bestPin == row.pin,
                isLoading: row.isQuerying || switchingID == rowID,
                isAvailable: row.result?.found != nil || row.result == nil,
                isFailed: failedRows[rowID] != nil)
        }
        .buttonStyle(.plain)
        .disabled(switchingID != nil)
    }

    private func detail(for row: CodaChainCustomSourceSearch.Row, isCurrent: Bool) -> String {
        var text = search.detail(for: row)
        if let failed = failedRows["custom|\(row.pin.sourceID)|\(row.pin.platform)|\(row.pin.token)"] {
            text = failed
        }
        if isCurrent, case .failed = row.result {
            return "正在播放 · 本次查询：\(text)"
        }
        if search.warning(for: row) != nil, row.result?.found != nil {
            let parts = text.components(separatedBy: " · ")
            if parts.count > 1 { return parts.dropFirst().joined(separator: " · ") }
        }
        return text
    }
}
#endif
