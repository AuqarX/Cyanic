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
    @State private var localLoaded = false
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
                        search: search, current: current, bestPin: bestPin,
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
            .task { await loadPlatforms() }
            .onDisappear { search?.cancel() }
            .onChange(of: PlayerService.shared.currentTrack?.playbackKey) { _, _ in
                dismiss()
            }
        }
    }

    /// Changes when playback moves to another file (Coda
    /// `bitrateKey`): track, tier, source, pin, local copy,
    /// switching.
    private var bitrateKey: String {
        [track.playbackKey, current.quality?.rawValue ?? "",
         current.servingSourceID?.rawValue ?? "",
         current.servingPin.map { "\($0.sourceID)/\($0.platform)/\($0.token)" } ?? "",
         current.isSwitching ? "switching" : ""].joined(separator: "|")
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
                if let description = currentDescription {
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

    /// The current line with the measured bitrate appended
    /// (Coda `currentDescription`).
    private var currentDescription: String? {
        guard let description = current.description else { return nil }
        guard let measuredBitrate,
              let title = CodaChainPlaybackBitrate.title(bitrate: measuredBitrate)
        else { return description }
        return description + " · " + title
    }

    /// The red line under the header: the file playing holds
    /// less than the tier it is named, by its measured bitrate
    /// (Coda `currentWarning`).
    private var checkedWarning: String? {
        guard let quality = current.quality else { return nil }
        let option = SourceQualityOption(
            quality: quality, token: quality.lxType, title: "",
            sourceID: current.servingSourceID ?? .custom)
        return option.checked(bitrate: measuredBitrate).warning
    }

    private struct BestCandidate {
        var choice: PlaybackSourceChoice
        /// The tier the row actually holds (checked against
        /// playback for the playing row): orders the best pick.
        var quality: AudioQuality
        /// The tier the row is named: what choosing it asks
        /// for (Coda passes the named tier, not the held one).
        var namedQuality: AudioQuality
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
        hasher.combine(measuredBitrate)
        hasher.combine(settings.preferSpatialAudio)
        return hasher.finalize()
    }

    /// Still asking: the platforms, or the custom sources the
    /// user asked for (Coda `isComparing`).
    private var isComparing: Bool {
        (hasCustomSources && search?.isSearching == true)
            || officialState == .loading
            || platformStates.values.contains { $0 == .loading }
            || !localLoaded
    }

    /// The custom pin that is the best overall, when the best
    /// is a custom source (Coda `bestPin`).
    private var bestPin: CustomSourcePin? {
        if case .custom(let pin)? = bestChoice?.choice { return pin }
        return nil
    }

    private var bestChoice: BestCandidate? {
        let key = bestChoiceCacheKey
        if bestChoiceMemo.key == key { return bestChoiceMemo.value }
        let value = computeBestChoice()
        bestChoiceMemo.key = key
        bestChoiceMemo.value = value
        return value
    }

    /// The tier a row holds for the best comparison: the
    /// playing row is checked against the measured bitrate
    /// first (Coda `checkedAgainstPlayback`).
    private func heldQuality(_ option: SourceQualityOption, choice: PlaybackSourceChoice) -> AudioQuality {
        isCurrentRow(option, choice: choice)
            ? option.checked(bitrate: measuredBitrate).effectiveQuality
            : option.effectiveQuality
    }

    private func computeBestChoice() -> BestCandidate? {
        var candidates: [BestCandidate] = []
        for option in localOptions {
            let choice: PlaybackSourceChoice = option.sourceID == .local ? .downloaded : .cached
            let held = heldQuality(option, choice: choice)
            candidates.append(BestCandidate(
                choice: choice,
                quality: held,
                namedQuality: option.quality,
                label: option.title,
                isCurrent: current.servingSourceID == option.sourceID,
                preference: preference(held)))
        }
        if case .loaded(let result) = officialState {
            // The origin query is built once, not per option.
            let origin = AudioSourceQuery(track: track).origin
            for option in result.options where option.available {
                let held = heldQuality(option, choice: .official(option.quality))
                candidates.append(BestCandidate(
                    choice: .official(option.quality),
                    quality: held,
                    namedQuality: option.quality,
                    label: "\(origin?.displayName ?? "官方") · \(option.title)",
                    isCurrent: current.servingSourceID == origin
                        && current.quality == option.quality,
                    preference: preference(held)))
            }
        }
        for id in platformIDs {
            if case .loaded(let result) = platformStates[id] {
                for option in result.options where option.available {
                    let held = heldQuality(option, choice: .platform(id, option.quality))
                    candidates.append(BestCandidate(
                        choice: .platform(id, option.quality),
                        quality: held,
                        namedQuality: option.quality,
                        label: "\(id.displayName) · \(option.title)",
                        isCurrent: current.servingSourceID == id
                            && current.quality == option.quality,
                        preference: preference(held)))
                }
            }
        }
        if let pin = search?.bestPin,
           let found = search?.sources.flatMap(\.platforms).flatMap(\.rows)
               .first(where: { $0.pin == pin })?.result?.found {
            candidates.append(BestCandidate(
                choice: .custom(pin), quality: found.quality,
                namedQuality: pin.quality,
                label: "\(pin.sourceName) · \(pin.platformName) · \(CodaChainAudioQualityCheck.unifiedTitle(quality: found.quality, byteCount: nil, durationSeconds: nil))",
                isCurrent: current.servingPin == pin,
                preference: preference(found.quality)))
        }
        return candidates.reduce(nil) { best, candidate in
            guard let best else { return candidate }
            return candidate.preference > best.preference ? candidate : best
        }
    }

    /// Orders the tiers for "best" (Coda `preference`): master,
    /// effect and surround share the top rank; among them the
    /// master stereo file wins, or the surround mix when
    /// spatial audio is preferred.
    private func preference(_ quality: AudioQuality) -> Int {
        let top: Int
        switch quality {
        case .surround, .dolby: top = settings.preferSpatialAudio ? 3 : 0
        case .master: top = 2
        case .atmos: top = 1
        default: top = 0
        }
        return AudioSourceTiers.rank(quality) * 10 + top
    }

    private var bestDescription: String {
        if let best = bestChoice { return best.label }
        return isComparing ? "正在比对各平台…" : "没有可用的音源"
    }

    private var bestFooter: String {
        hasCustomSources
            ? "比对本地文件、各已启用平台与已查到的自定义音源结果，切换到音质最高的一个，只影响当前歌曲；音质相同时优先本地文件。自定义音源不会自动发出请求，可点右上角「查询其余」补全。"
            : "比对本地文件与各已启用平台的结果，切换到音质最高的一个，只影响当前歌曲。音质相同时优先本地文件。"
    }

    private var bestSection: some View {
        Section {
            Button {
                if let best = bestChoice {
                    choose(best.choice, quality: best.namedQuality, id: "best")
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
            Section {
                ForEach(localOptions, id: \.id) { option in
                    optionRow(option, choice: option.sourceID == .local ? .downloaded : .cached)
                }
            } header: {
                Text("本地")
            } footer: {
                Text("已下载和已缓存的文件，无需联网即可播放。")
            }
        }
    }

    private func loadLocal() async {
        localOptions = await dataSource.localQualities(track: track)
        localLoaded = true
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
            case .restricted(let reason):
                Self.restrictionNotice(reason)
            case .failed(let reason):
                Text(reason).font(AppFont.font(.callout)).foregroundStyle(.secondary)
            case .loaded(let result):
                if result.options.isEmpty {
                    Text("官方音源暂无可播放音质").font(AppFont.font(.callout)).foregroundStyle(.secondary)
                } else if !result.options.contains(where: \.available) {
                    Self.restrictionNotice("当前账号没有这首歌的播放权限")
                }
                if result.isRestricted, let failure = result.failure {
                    Self.restrictionNotice(failure)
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
        Section {
            switch platformStates[id] ?? .loading {
            case .loading:
                HStack {
                    ProgressView()
                    Text("正在查询…").foregroundStyle(.secondary)
                }
            case .restricted(let reason):
                Self.restrictionNotice(reason)
            case .failed(let reason):
                Text(reason).font(AppFont.font(.callout)).foregroundStyle(.secondary)
            case .loaded(let result):
                if result.options.isEmpty {
                    Text("没有找到这首歌或暂无可播放音质").font(AppFont.font(.callout)).foregroundStyle(.secondary)
                } else if !result.options.contains(where: \.available) {
                    Self.restrictionNotice("当前账号没有这首歌的播放权限")
                }
                if result.isRestricted, let failure = result.failure {
                    Self.restrictionNotice(failure)
                }
                ForEach(result.options, id: \.id) { option in
                    optionRow(option, choice: .platform(id, option.quality))
                }
            }
        } header: {
            if let account = dataSource.platformAccountHeader(track: track, source: id) {
                PlaybackSourceAccountHeader(account: account)
            } else {
                Text(id.displayName)
            }
        }
    }

    /// A refusal, stated plainly in red (Coda `restrictionNotice`).
    private static func restrictionNotice(_ reason: String) -> some View {
        Label(reason, systemImage: "lock.fill")
            .font(AppFont.font(.callout))
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The platforms are asked at once (Coda `loadPlatforms`).
    private func loadPlatforms() async {
        let ids = platformIDs
        let dataSource = dataSource
        let track = track
        for id in ids { platformStates[id] = .loading }
        await withTaskGroup(of: (AudioSourceID, SectionState).self) { group in
            for id in ids {
                group.addTask {
                    let result = await dataSource.platformQualities(track: track, source: id)
                    if result.options.isEmpty, let failure = result.failure {
                        return (id, result.isRestricted ? .restricted(failure) : .failed(failure))
                    }
                    return (id, .loaded(result))
                }
            }
            for await (id, state) in group {
                guard !Task.isCancelled else { return }
                platformStates[id] = state
            }
        }
    }

    /// Whether an official tier is the current network's
    /// expected quality (Coda `isPreferred`).
    private func isPreferred(_ quality: AudioQuality) -> Bool {
        settings.desiredQualityTier != .highest
            && settings.desiredQualityTier.requestedQuality == quality
    }

    @ViewBuilder
    private func optionRow(_ option: SourceQualityOption,
                           choice: PlaybackSourceChoice) -> some View {
        let isCurrent = isCurrentRow(option, choice: choice)
        let checked = isCurrent
            ? option.checked(bitrate: measuredBitrate)
            : option
        Button {
            if case .official = choice {
                chooseOfficial(option.quality, isCurrent: isCurrent, id: option.id)
            } else {
                guard option.available, !isCurrent else { return }
                choose(choice, quality: option.quality, id: option.id)
            }
        } label: {
            SourceOptionLabel(
                title: option.title,
                detail: rowDetail(option, choice: choice, isCurrent: isCurrent),
                warning: checked.warning,
                isCurrent: isCurrent,
                isBest: bestChoice?.choice == choice,
                isLoading: switchingID == option.id,
                isAvailable: option.available || isCurrent,
                isFailed: failedRows[option.id] != nil)
        }
        .buttonStyle(.plain)
        .disabled(!option.available || isSwitching)
    }

    /// An official tier becomes the playback preference (Coda
    /// `chooseOfficial`): the preference is written first; on
    /// the platform's own stream the switch also moves
    /// playback, from another source playback moves to the
    /// platform. Tapping the tier already playing re-sets the
    /// preference.
    private func chooseOfficial(_ quality: AudioQuality, isCurrent: Bool, id: String) {
        // A spatial row also turns 优先全景声 on, so the next
        // song keeps preferring the surround mix (Coda).
        if quality == .surround || quality == .dolby {
            settings.preferSpatialAudio = true
        }
        settings.setDesiredQualityTier(
            DesiredQualityTier(legacyQuality: quality, alwaysHighest: false),
            metered: settings.isCellularConnection)
        if isCurrent {
            Task {
                await dataSource.applyDesiredQuality(
                    track: track, quality: quality, alwaysHighest: false)
                refreshCurrent()
            }
        } else {
            choose(.official(quality), quality: quality, id: id)
        }
    }

    private func rowDetail(_ option: SourceQualityOption,
                           choice: PlaybackSourceChoice, isCurrent: Bool) -> String {
        var parts: [String] = []
        if !option.detail.isEmpty { parts.append(option.detail) }
        if case .official = choice, isPreferred(option.quality) {
            parts.append("期望音质")
        }
        if isCurrent {
            if case .official = choice {} else { parts.append("正在播放") }
        }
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
                && current.quality == option.quality
        case .platform(let id, _):
            return current.servingSourceID == id
                && current.quality == option.quality
        case .custom(let pin):
            return current.servingPin == pin
        }
    }

    /// Whether playback now serves from `choice`'s source
    /// (the tier it landed at may differ from the named one).
    private func landedOnChoice(_ choice: PlaybackSourceChoice) -> Bool {
        switch choice {
        case .downloaded:
            return current.servingSourceID == .local
        case .cached:
            return current.servingSourceID == .cache
        case .official:
            return current.servingSourceID == AudioSourceQuery(track: track).origin
        case .platform(let id, _):
            return current.servingSourceID == id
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
            // Landed means playback now serves from the chosen
            // source; the served tier may honestly sit below
            // the named one (switchSource already says so).
            if !landedOnChoice(choice) {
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
    /// The pin that is the best overall, when the best is a
    /// custom source; only it wears the 最佳 badge.
    let bestPin: CustomSourcePin?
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
        let found = row.result?.found
        // A row with no answer yet — unasked or failed — asks
        // again on tap (Coda `canAsk`).
        let canAsk = found == nil && !row.isQuerying
        Button {
            if found != nil {
                choose(row.pin)
            } else if canAsk {
                search.query(row.pin)
            }
        } label: {
            SourceOptionLabel(
                title: "\(row.pin.platformName) · \(row.pin.tokenTitle)",
                detail: detail(for: row, isCurrent: isCurrent),
                warning: search.warning(for: row),
                isCurrent: isCurrent,
                isBest: bestPin == row.pin,
                isLoading: row.isQuerying || switchingID == rowID,
                isAvailable: found != nil || isCurrent || canAsk,
                isFailed: failedRows[rowID] != nil)
        }
        .buttonStyle(.plain)
        .disabled(found == nil && !canAsk)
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
