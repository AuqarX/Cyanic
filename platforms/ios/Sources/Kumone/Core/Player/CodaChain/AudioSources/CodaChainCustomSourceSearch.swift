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
        let quality: AudioQuality
        let format: String?
        let byteCount: Int64?
        let bitrate: Int?
        let elapsed: TimeInterval
        let isEncrypted: Bool
    }

    case found(Found)
    case failed(String)

    /// A recorded answer, as a source list shows it.
    init(outcome: CodaChainCustomSourceResults.Outcome, token: String) {
        switch outcome {
        case .failed(let reason):
            self = .failed(reason)
        case .found(let found):
            guard found.reached else {
                self = .failed("播放地址无法连接")
                return
            }
            self = .found(Found(
                quality: found.stream.quality ?? CustomSourcePin.quality(token: token),
                format: found.stream.format,
                byteCount: found.byteCount,
                bitrate: found.stream.bitrate,
                elapsed: found.elapsed,
                isEncrypted: CodaChainEncryptedAudio.isEncrypted(found.stream.url)))
        }
    }

    var found: Found? {
        if case .found(let found) = self { return found }
        return nil
    }
}

/// Every enabled custom source on every platform and tier it
/// declares, as the 音源优选 page and the download picker list
/// them.
///
/// Opening the list asks nothing: each row shows what
/// `CodaChainCustomSourceResults` already holds — from
/// playback, prefetch or an earlier look — and stays "未查询"
/// otherwise. A row is asked for when the user taps it, the
/// rest when the user asks for them.
@MainActor
@Observable
final class CodaChainCustomSourceSearch {
    struct Row: Identifiable, Equatable {
        let pin: CustomSourcePin
        var result: DownloadCandidateResult?
        var isQuerying = false

        var id: String { "\(pin.platform)|\(pin.token)" }
    }

    struct Platform: Identifiable, Equatable {
        let code: String
        var rows: [Row] = []

        var id: String { code }
        var name: String { CustomSourcePin.platformName(code) }
    }

    struct Source: Identifiable, Equatable {
        let sourceID: String
        let sourceName: String
        var platforms: [Platform] = []
        var isLoading = false
        var failure: String?

        var id: String { sourceID }
    }

    /// How a row's request ended, for deciding what to ask next.
    private enum Asked { case found, failed, notFound }

    let track: Track
    private let query: AudioSourceQuery
    private let store: CodaChainCustomSourceStore
    /// Stops each platform at its first tier that answers,
    /// highest first: enough to learn the best a source offers,
    /// at a fraction of the requests.
    private let firstFoundOnly = true
    private(set) var sources: [Source] = []
    private(set) var isSearching = false

    /// Answers not worth keeping for other readers (a refusal
    /// for asking too often, a script that would not load), by row.
    @ObservationIgnored private var transient: [String: String] = [:]
    @ObservationIgnored private var loadFailures: [String: String] = [:]
    @ObservationIgnored private var querying: Set<String> = []
    @ObservationIgnored private var loading: Set<String> = []
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []

    init(track: Track) {
        self.track = track
        query = AudioSourceQuery(track: track)
        store = .shared
        refresh()
        // Answers that arrive from playback while the list is open show at once.
        observeResults()
    }

    deinit { tasks.forEach { $0.cancel() } }

    private func observeResults() {
        withObservationTracking {
            _ = CodaChainCustomSourceResults.shared.revision
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.refresh()
                self.observeResults()
            }
        }
    }

    /// Asks for every row without an answer and returns once all have one.
    func run() async {
        start()
        while let task = tasks.first {
            await task.value
            tasks.removeFirst()
        }
    }

    // MARK: - Best

    /// Results found so far, best first: higher tier, then one
    /// that plays straight away over an encrypted one, then
    /// larger file.
    var bestPin: CustomSourcePin? {
        let found = sources.flatMap { $0.platforms.flatMap(\.rows) }.compactMap { row -> (CustomSourcePin, DownloadCandidateResult.Found)? in
            if case .found(let value)? = row.result { return (row.pin, value) }
            return nil
        }
        return found.max { lhs, rhs in
            let l = AudioSourceTiers.rank(lhs.1.quality), r = AudioSourceTiers.rank(rhs.1.quality)
            if l != r { return l < r }
            if lhs.1.isEncrypted != rhs.1.isEncrypted { return lhs.1.isEncrypted }
            return (lhs.1.byteCount ?? 0) < (rhs.1.byteCount ?? 0)
        }?.0
    }

    /// Rows nobody has asked about yet, of scripts that can be asked now.
    var hasUnasked: Bool {
        sources.contains { source in
            source.failure == nil
                && (source.platforms.isEmpty || source.platforms.contains { $0.rows.contains { $0.result == nil && !$0.isQuerying } })
        }
    }

    // MARK: - Showing what is known

    private static func key(_ pin: CustomSourcePin) -> String { "\(pin.sourceID)|\(pin.platform)|\(pin.token)" }

    /// Rebuilds the rows from the scripts' declared tiers and the answers on record.
    func refresh() {
        let results = CodaChainCustomSourceResults.shared
        let rebuilt: [Source] = store.enabledSources.map { script in
            var source = Source(sourceID: script.id, sourceName: script.name)
            source.failure = loadFailures[script.id]
            if let capabilities = script.capabilities {
                let codes = LXHostCoordinator.platforms(for: query.originCode, declared: capabilities)
                if codes.isEmpty, source.failure == nil { source.failure = "脚本不支持可匹配的平台" }
                source.platforms = codes.map { code in
                    Platform(code: code, rows: Self.tokens(declared: capabilities[code] ?? []).map { token in
                        let pin = CustomSourcePin(sourceID: script.id, sourceName: script.name, platform: code, token: token)
                        var row = Row(pin: pin, isQuerying: querying.contains(Self.key(pin)))
                        if let reason = transient[Self.key(pin)] {
                            row.result = .failed(reason)
                        } else if results.hasFailedPlaying(query, pin) {
                            row.result = .failed("该音质刚才无法播放")
                        } else if let outcome = results.outcome(query, pin) {
                            row.result = DownloadCandidateResult(outcome: outcome, token: token)
                        }
                        return row
                    })
                }
            }
            source.isLoading = loading.contains(script.id)
                || source.platforms.contains { $0.rows.contains(where: \.isQuerying) }
            return source
        }
        if rebuilt != sources { sources = rebuilt }
        let searching = !querying.isEmpty || !loading.isEmpty
        if searching != isSearching { isSearching = searching }
    }

    // MARK: - Asking

    /// Asks one row's script, platform and tier: one request.
    func query(_ pin: CustomSourcePin) {
        guard !querying.contains(Self.key(pin)) else { return }
        tasks.append(Task { [weak self] in _ = await self?.ask(pin) })
    }

    /// Asks every row without an answer, each platform stopping
    /// at its first tier that answers.
    func start() {
        for script in store.enabledSources {
            let id = script.id
            tasks.append(Task { [weak self] in await self?.askRemaining(sourceID: id) })
        }
    }

    func cancel() {
        tasks.forEach { $0.cancel() }
        tasks = []
        querying.removeAll()
        loading.removeAll()
        refresh()
    }

    private func askRemaining(sourceID: String) async {
        if store.sources.first(where: { $0.id == sourceID })?.capabilities == nil || store.statuses[sourceID] != .ready {
            loading.insert(sourceID)
            refresh()
            do {
                _ = try await store.runtime(for: sourceID)
                loadFailures[sourceID] = nil
            } catch {
                loadFailures[sourceID] = "音源加载失败：\(PlaybackFailure.describe(error))"
            }
            loading.remove(sourceID)
            refresh()
            guard loadFailures[sourceID] == nil else { return }
        }
        guard let platforms = sources.first(where: { $0.sourceID == sourceID })?.platforms else { return }
        await withTaskGroup(of: Void.self) { group in
            for platform in platforms {
                group.addTask { [weak self] in await self?.askRemaining(sourceID: sourceID, platform: platform.code) }
            }
        }
    }

    private func askRemaining(sourceID: String, platform: String) async {
        func rows() -> [Row] {
            sources.first { $0.sourceID == sourceID }?.platforms.first { $0.code == platform }?.rows ?? []
        }
        for pin in rows().map(\.pin) {
            guard !Task.isCancelled else { return }
            guard let row = rows().first(where: { $0.pin == pin }) else { continue }
            switch row.result {
            case .found?: if firstFoundOnly { return } else { continue }
            case .failed?: continue
            case nil: break
            }
            switch await ask(pin) {
            case .found: if firstFoundOnly { return }
            case .failed: continue
            case .notFound: return
            }
        }
    }

    private func ask(_ pin: CustomSourcePin) async -> Asked {
        let key = Self.key(pin)
        querying.insert(key)
        transient[key] = nil
        refresh()
        defer {
            querying.remove(key)
            refresh()
        }
        switch await LXHostCoordinator.shared.askPin(query: query, pin: pin) {
        case .found(let found):
            return found.reached ? .found : .failed
        case .notFound:
            return .notFound
        case .cancelled:
            return .failed
        case .failed(let reason, _):
            // `ask` keeps every answer about the song; anything else stays with this list.
            if CodaChainCustomSourceResults.shared.outcome(query, pin) == nil { transient[key] = reason }
            return .failed
        }
    }

    // MARK: - Platforms and tiers

    /// Every tier the script lists for the platform, LX Music's
    /// further tiers and the scripts' aliases included, each
    /// tier once, highest first; LX's basic four when it lists
    /// none CodaChain knows.
    nonisolated static func tokens(declared: [String]) -> [String] {
        let known = LXQualityToken.effective(declared)
        return (known.isEmpty ? LXQualityToken.basicTokens : known).reversed()
    }

    // MARK: - Row text (Coda `DownloadSourcePicker` detail)

    /// The detail line under one row's title.
    func detail(for row: Row) -> String {
        if row.isQuerying { return "正在查询…" }
        guard let result = row.result else { return "未查询 · 点按查询" }
        switch result {
        case .failed(let reason):
            return reason
        case .found(let found):
            let title = SourceQualityOption.unifiedTitle(
                quality: found.quality, bitrate: found.bitrate, estimated: true)
            var parts = [found.isEncrypted ? "\(title) · 加密流" : title]
            if found.elapsed > 0 {
                parts.append(String(format: "%.1f 秒", found.elapsed))
            }
            if let byteCount = found.byteCount {
                parts.append(ByteCountFormatter.string(
                    fromByteCount: byteCount, countStyle: .file))
            }
            if let format = found.format, !format.isEmpty {
                parts.append(format.uppercased())
            }
            return parts.joined(separator: " · ")
        }
    }

    /// The red line when the found file holds less than the
    /// asked tier.
    func warning(for row: Row) -> String? {
        guard let found = row.result?.found else { return nil }
        let requested = row.pin.quality
        guard AudioSourceTiers.rank(found.quality) < AudioSourceTiers.rank(requested) else { return nil }
        let title = SourceQualityOption.unifiedTitle(
            quality: found.quality, bitrate: found.bitrate, estimated: true)
        return "标称音质与实际不符：实际为\(title)"
    }
}
#endif
