#if os(iOS)
import Foundation
import Observation

// Ported from Coda 0.1.7 `DownloadSourceSearch.swift` (Wow-CaiCai/Coda,
// AGPL-3.0; see COPYING in the Coda repository), adapted to Cyanic's
// store/results/coordinator: rows are built from each script's stored
// capabilities without asking anything, answers come from
// `CodaChainCustomSourceResults` first, and a pin is only asked when
// the listener taps it or taps 「查询其余」.

/// What one custom pin answered, for the picker and download rows.
enum DownloadCandidateResult: Sendable, Equatable {
    struct Found: Sendable, Equatable {
        let quality: AudioQuality?
        let format: String?
        let byteCount: Int64?
        let bitrate: Int?
        let elapsed: TimeInterval
        let isEncrypted: Bool
    }

    case found(Found)
    case failed(String)

    init(outcome: CodaChainCustomSourceResults.Outcome) {
        switch outcome {
        case .found(let found):
            guard found.reached else {
                self = .failed("播放地址无法连接")
                return
            }
            self = .found(Found(
                quality: found.stream.quality,
                format: found.stream.format,
                byteCount: found.byteCount,
                bitrate: found.stream.bitrate,
                elapsed: found.elapsed,
                isEncrypted: CodaChainEncryptedAudio.isEncrypted(found.stream.url)
                    || CodaChainEncryptedAudio.looksEncrypted(found.stream.url)))
        case .failed(let reason):
            self = .failed(reason)
        }
    }

    var found: Found? {
        if case .found(let found) = self { return found }
        return nil
    }
}

/// The custom sources' rows for one song: one section per
/// script, one row per platform and tier it declares. Opening
/// asks nothing; tapping a row asks that pin; 「查询其余」 asks
/// each platform until its first hit.
@MainActor
@Observable
final class CodaChainCustomSourceSearch {
    struct Row: Identifiable {
        let pin: CustomSourcePin
        var result: DownloadCandidateResult?
        var isQuerying = false

        var id: String { "\(pin.platform)|\(pin.token)" }
    }

    struct Platform: Identifiable {
        let code: String
        var rows: [Row] = []

        var id: String { code }
        var name: String { CustomSourcePin.platformName(code) }
    }

    struct Source: Identifiable {
        let sourceID: String
        let sourceName: String
        var platforms: [Platform] = []
        var isLoading = false
        var failure: String?

        var id: String { sourceID }
    }

    let track: Track
    private let query: AudioSourceQuery
    private(set) var sources: [Source] = []
    private(set) var isSearching = false

    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var transientFailures: [String: String] = [:]

    init(track: Track) {
        self.track = track
        query = AudioSourceQuery(track: track)
        refresh()
    }

    // MARK: - Building rows

    /// Rebuilds the rows from the store and the results cache.
    /// Asks nothing.
    func refresh() {
        let store = CodaChainCustomSourceStore.shared
        sources = store.enabledSources.map { source in
            var built = Source(sourceID: source.id, sourceName: source.name)
            built.isLoading = store.statuses[source.id] == .loading
            guard let capabilities = source.capabilities else { return built }
            let codes = LXQualityToken.searchablePlatforms.filter {
                capabilities[$0] != nil
            }
            if codes.isEmpty {
                built.failure = "脚本不支持可匹配的平台"
                return built
            }
            built.platforms = codes.map { code in
                Platform(code: code, rows: Self.tokens(
                    declared: capabilities[code] ?? []).map { token in
                    let pin = CustomSourcePin(
                        sourceID: source.id, sourceName: source.name,
                        platform: code, token: token)
                    return Row(pin: pin, result: result(for: pin))
                })
            }
            return built
        }
    }

    private func result(for pin: CustomSourcePin) -> DownloadCandidateResult? {
        let results = CodaChainCustomSourceResults.shared
        if let transient = transientFailures[rowKey(pin)] {
            return .failed(transient)
        }
        if results.hasFailedPlaying(query, pin) {
            return .failed("该音质刚才无法播放")
        }
        guard let outcome = results.outcome(query, pin) else { return nil }
        return DownloadCandidateResult(outcome: outcome)
    }

    private func rowKey(_ pin: CustomSourcePin) -> String {
        "\(pin.sourceID)|\(pin.platform)|\(pin.token)"
    }

    /// Declared tokens, highest first; a script declaring none
    /// is asked at the basic four.
    private static func tokens(declared: [String]) -> [String] {
        let effective = LXQualityToken.effective(declared)
        return effective.isEmpty
            ? Array(LXQualityToken.basicTokens.reversed())
            : Array(effective.reversed())
    }

    // MARK: - Best

    var hasUnasked: Bool {
        sources.contains { source in
            source.platforms.contains { platform in
                platform.rows.contains { $0.result == nil && !$0.isQuerying }
            }
        }
    }

    /// The best found pin: highest tier, then a plain file over
    /// an encrypted one, then the larger file.
    var bestPin: CustomSourcePin? {
        var best: (pin: CustomSourcePin, found: DownloadCandidateResult.Found)?
        for source in sources {
            for platform in source.platforms {
                for row in platform.rows {
                    guard let found = row.result?.found else { continue }
                    if let current = best {
                        if Self.isBetter(found, than: current.found) {
                            best = (row.pin, found)
                        }
                    } else {
                        best = (row.pin, found)
                    }
                }
            }
        }
        return best?.pin
    }

    private static func isBetter(_ candidate: DownloadCandidateResult.Found,
                                 than current: DownloadCandidateResult.Found) -> Bool {
        let candidateRank = AudioSourceTiers.rank(candidate.quality ?? .standard)
        let currentRank = AudioSourceTiers.rank(current.quality ?? .standard)
        if candidateRank != currentRank { return candidateRank > currentRank }
        if candidate.isEncrypted != current.isEncrypted { return !candidate.isEncrypted }
        return (candidate.byteCount ?? 0) > (current.byteCount ?? 0)
    }

    // MARK: - Asking

    /// Asks one pin (a row tap).
    func query(_ pin: CustomSourcePin) {
        Task { await ask(pin) }
    }

    /// 「查询其余」: every source, each platform until its first
    /// hit.
    func start() {
        guard searchTask == nil else { return }
        isSearching = true
        searchTask = Task { [weak self] in
            guard let self else { return }
            for source in sources {
                if Task.isCancelled { break }
                await askRemaining(sourceID: source.sourceID)
            }
            isSearching = false
            searchTask = nil
            refresh()
        }
    }

    func cancel() {
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
    }

    private func askRemaining(sourceID: String) async {
        // Load the script first when its capabilities are not
        // known yet; a load failure is the section's failure.
        if let index = sources.firstIndex(where: { $0.sourceID == sourceID }),
           sources[index].platforms.isEmpty, sources[index].failure == nil {
            sources[index].isLoading = true
            do {
                _ = try await LXHostCoordinator.shared.loadRuntime(sourceID: sourceID)
                refresh()
            } catch {
                if let index = sources.firstIndex(where: { $0.sourceID == sourceID }) {
                    sources[index].isLoading = false
                    sources[index].failure = "音源加载失败：\(PlaybackFailure.describe(error))"
                }
                return
            }
        }
        guard let source = sources.first(where: { $0.sourceID == sourceID })
        else { return }
        for platform in source.platforms {
            if Task.isCancelled { return }
            for row in platform.rows where row.result == nil {
                if Task.isCancelled { return }
                let outcome = await ask(row.pin)
                if case .found = outcome { break }
                if case .notFound = outcome { break }
            }
        }
    }

    private enum AskOutcome {
        case found
        case failed
        case notFound
    }

    @discardableResult
    private func ask(_ pin: CustomSourcePin) async -> AskOutcome {
        setQuerying(pin, true)
        defer { setQuerying(pin, false) }
        guard let track = await LXHostCoordinator.shared.matchedTrack(
            query: query, platform: pin.platform) else {
            CodaChainCustomSourceResults.shared.record(
                query, pin, .failed("未在该平台找到这首歌"))
            refresh()
            return .notFound
        }
        switch await LXHostCoordinator.shared.askPin(
            query: query, pin: pin, track: track) {
        case .found:
            transientFailures[rowKey(pin)] = nil
            refresh()
            return .found
        case .failed(let reason, _):
            if CodaChainCustomSourceResults.shared.outcome(query, pin) == nil {
                transientFailures[rowKey(pin)] = reason
            }
            refresh()
            return .failed
        case .cancelled:
            return .failed
        }
    }

    private func setQuerying(_ pin: CustomSourcePin, _ value: Bool) {
        for sourceIndex in sources.indices {
            for platformIndex in sources[sourceIndex].platforms.indices {
                for rowIndex in sources[sourceIndex].platforms[platformIndex].rows.indices
                where sources[sourceIndex].platforms[platformIndex].rows[rowIndex].pin == pin {
                    sources[sourceIndex].platforms[platformIndex].rows[rowIndex]
                        .isQuerying = value
                }
            }
        }
    }

    // MARK: - Row text (Coda `CustomSourceSections` detail)

    /// The detail line under one row's title.
    func detail(for row: Row) -> String {
        if row.isQuerying { return "正在查询…" }
        guard let result = row.result else { return "未查询 · 点按查询" }
        switch result {
        case .failed(let reason):
            return reason
        case .found(let found):
            var parts: [String] = []
            if let quality = found.quality {
                parts.append(SourceQualityOption.unifiedTitle(
                    quality: quality, provider: row.pin.platform,
                    bitrate: found.bitrate, estimated: true))
            }
            if let format = found.format, !format.isEmpty {
                parts.append(format.uppercased())
            }
            if let byteCount = found.byteCount, byteCount > 0 {
                parts.append(ByteCountFormatter.string(
                    fromByteCount: byteCount, countStyle: .file))
            }
            parts.append(String(format: "%.1f 秒", found.elapsed))
            if found.isEncrypted { parts.append("加密流") }
            return parts.joined(separator: " · ")
        }
    }

    /// The red line when the found file holds less than the
    /// asked tier.
    func warning(for row: Row) -> String? {
        guard let found = row.result?.found, let quality = found.quality else { return nil }
        let option = SourceQualityOption(
            quality: row.pin.quality, token: row.pin.token,
            title: "", sourceID: .custom).served(quality)
        return option.warning
    }
}
#endif
