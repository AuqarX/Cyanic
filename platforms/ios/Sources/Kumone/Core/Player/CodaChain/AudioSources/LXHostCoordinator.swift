#if os(iOS)
import Foundation

// LX 宿主管理层：把 Coda 的宿主预加载（`LXHostPreload` +
// `LXScriptRuntime`）接到 Cyanic 的播放链上。脚本与运行时由
// `CodaChainCustomSourceStore` 持有（Coda 的 CustomSourceStore
// 移植件，含旧 LX 存储的一次性迁移）；本层只做解析编排：
// 候选构造、提问竞速、文件探针定档、预解析门控与歌词取词。
//
// - 脚本顺序即优先级：`enabledSources` 的列表顺序就是提问
//   顺序的并列裁决依据，`currentScriptInfo` 按 LX 2.0 字段给
//   （name / version / author / homepage / description）。
// - 宿主预加载：每个启用脚本一个常驻 `LXScriptRuntime`（Store
//   持有），在 App 启动 / 音源变更 / 队列窗口推进时提前
//   `warmUp`，脚本求值与 init 不落在点播路径上，解析不冷启动。
// - 就绪门控：预解析按 build-145 的交接时间预算
//   （`AutoMixHandoffBudget`）提前量启动——解析预算取实测 P95、
//   分析预算 45s、deck-B 备播量由调用方给；过渡窗口只查门控
//   结果（ready / pending / missed），窗口内等待解析次数为 0，
//   过了 `readinessDeadline` 就锁兜底淡化，不等流落地。
// - 宿主未就绪或脚本失败时按 Coda 语义抛错回报（自定义源
//   自己失败，不跨模式兜底）；旧 LX 解析层已删除，没有第二
//   层回退。每次真实提问的结果记入
//   `CodaChainCustomSourceStats`。

enum LXHostCoordinatorError: Error, LocalizedError {
    case noHosts
    case notReady

    var errorDescription: String? {
        switch self {
        case .noHosts: return "没有启用的 LX 音源"
        case .notReady: return "LX 音源宿主尚未就绪"
        }
    }
}

@MainActor
final class LXHostCoordinator {
    static let shared = LXHostCoordinator()

    /// One ready script host, snapshotted from the store for a
    /// single resolve. The store owns the runtime; a script edit
    /// or disable unloads it there, so snapshots never outlive a
    /// resolve.
    private struct HostEntry {
        let sourceID: String
        let sourceName: String
        let runtime: LXScriptRuntime
        let capabilities: LXScriptRuntime.Capabilities

        var isReady: Bool { !capabilities.isEmpty }
    }
    /// Recent custom-resolve durations (seconds) for the P95 budget.
    private var resolveSamples: [TimeInterval] = []
    /// In-flight / finished pre-resolves by `playbackKey|quality`.
    private var preResolveTasks: [String: Task<ResolvedSource?, Never>] = [:]
    private var preResolved: [String: ResolvedSource] = [:]
    /// In-flight custom resolves by `playbackKey|goal`: a tap, a
    /// pre-resolve and the picker asking for the same song share
    /// one race instead of cancelling each other's asks.
    private var inFlightResolves: [String: Task<AudioSourceStream?, Error>] = [:]

    /// How long a resolve waits for hosts still loading before
    /// reporting the custom sources unavailable. Preloaded hosts
    /// make this a cold-start-only path.
    static let hostWaitBudget: TimeInterval = 6
    /// Per-ask budget inside one entry's token walk.
    static let slotBudget: TimeInterval = 8
    /// Per-entry budget: an entry stops starting new token asks
    /// past this, so an all-fail race ends inside the resolver's
    /// 25 s imported-source attempt instead of being cancelled
    /// by it (slot ≤ 8 s, entry ≤ 14 s + one probe ≤ 8 s).
    static let entryBudget: TimeInterval = 14

    private init() {}

    // MARK: - Host lifecycle (preload)

    /// Loads every enabled script's resident host in the store.
    /// Safe to call repeatedly; loaded scripts are left alone.
    func warmUp() {
        Task { @MainActor in
            await CodaChainCustomSourceStore.shared.loadEnabled()
        }
    }

    /// Ready hosts in store (priority) order, waiting up to
    /// `budget` for loads still running.
    private func readyHosts(budget: TimeInterval) async -> [HostEntry] {
        let store = CodaChainCustomSourceStore.shared
        let loadTask = Task { @MainActor in await store.loadEnabled() }
        defer { loadTask.cancel() }
        let deadline = Date().addingTimeInterval(budget)
        while true {
            var ready: [HostEntry] = []
            var loading = false
            for source in store.enabledSources {
                switch store.statuses[source.id] ?? .idle {
                case .ready:
                    if let (runtime, capabilities) = try? await store.runtime(for: source.id),
                       !capabilities.isEmpty {
                        ready.append(HostEntry(
                            sourceID: source.id, sourceName: source.name,
                            runtime: runtime, capabilities: capabilities))
                    }
                case .loading:
                    loading = true
                case .idle, .failed:
                    break
                }
            }
            if !ready.isEmpty || !loading || Date() >= deadline || Task.isCancelled {
                return ready
            }
            try? await Task.sleep(for: .milliseconds(120))
        }
    }

    private static func statusName(_ status: CodaChainCustomSourceStore.Status) -> String {
        switch status {
        case .idle: return "未加载"
        case .loading: return "加载中"
        case .ready: return "就绪"
        case .failed(let reason): return "失败（\(reason)）"
        }
    }

    var hasReadyHost: Bool {
        let store = CodaChainCustomSourceStore.shared
        return store.enabledSources.contains { store.statuses[$0.id] == .ready }
    }

    // MARK: - Custom resolution (Coda CustomAudioSource, adapted)

    /// One script on one platform. It answers in every round its
    /// tiers reach, walking its tokens down from the wanted round.
    private struct Entry: Sendable {
        let sourceID: String
        let sourceName: String
        let platform: String
        let tokens: [String]
        let track: Track
        var label: String { "\(sourceName)/\(platform)" }
    }

    /// The round a token is asked in, higher first: a spatial mix
    /// (when wanted), the effect version (when wanted), then each
    /// tier down the ladder. Tokens of one tier share a round.
    static func round(of token: String) -> Int {
        guard let named = LXQualityToken.named(token) else { return 0 }
        switch named.kind {
        case .spatial: return 100
        case .effect: return 90
        case .ladder: return AudioSourceTiers.rank(named.tier) * 10
        }
    }

    /// Resolves through the preloaded hosts. Throws
    /// `LXHostCoordinatorError` when no host can serve; the
    /// custom sources then fail as themselves (Coda semantics —
    /// there is no second LX layer behind them).
    func customResolve(query: AudioSourceQuery, goal: QualityRace.Goal,
                       within deadline: QualityRace.Deadline?) async throws -> AudioSourceStream? {
        let key = "\(query.playbackKey)|\(goal.wanted.rawValue)|\(goal.strict)|\(goal.spatial)"
        if let inFlight = inFlightResolves[key] {
            return try await inFlight.value
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { throw LXHostCoordinatorError.notReady }
            return try await self.performCustomResolve(query: query, goal: goal, within: deadline)
        }
        inFlightResolves[key] = task
        defer { inFlightResolves[key] = nil }
        return try await task.value
    }

    private func performCustomResolve(query: AudioSourceQuery, goal: QualityRace.Goal,
                                      within deadline: QualityRace.Deadline?) async throws -> AudioSourceStream? {
        let started = Date()
        defer { recordSample(Date().timeIntervalSince(started)) }
        let budget = deadline.map { deadline -> TimeInterval in
            let remaining = deadline.instant - ContinuousClock.now
            let seconds = Double(remaining.components.seconds)
                + Double(remaining.components.attoseconds) / 1e18
            return max(0.5, seconds)
        } ?? Self.hostWaitBudget
        let ready = await readyHosts(budget: min(budget, Self.hostWaitBudget))
        guard !ready.isEmpty else {
            let store = CodaChainCustomSourceStore.shared
            let states = store.enabledSources.map { source in
                "\(source.name)=\(Self.statusName(store.statuses[source.id] ?? .idle))"
            }
            DiagnosticLogStore.shared.append(
                level: .warning, category: "音源解析",
                message: "LX 宿主未就绪",
                detail: "《\(query.track.name)》启用源 \(store.enabledSources.count) 个：\(states.isEmpty ? "无" : states.joined(separator: "；"))")
            throw LXHostCoordinatorError.notReady
        }

        let entries = await buildEntries(query: query, goal: goal, hosts: ready)
        guard !entries.isEmpty else {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "音源解析",
                message: "LX 宿主无可问条目",
                detail: "《\(query.track.name)》就绪宿主 \(ready.count) 个，但没有平台声明可问的档位")
            throw LXHostCoordinatorError.noHosts
        }

        let results = CodaChainCustomSourceResults.shared
        // Known answers first: a fresh found stream meeting the
        // goal plays without asking anyone.
        for entry in entries {
            for token in entry.tokens {
                let pin = CustomSourcePin(
                    sourceID: entry.sourceID, sourceName: entry.sourceName,
                    platform: entry.platform, token: token)
                if let found = results.found(query, pin),
                   goal.meets(found.stream.quality) {
                    results.choose(query, pin)
                    return found.stream
                }
            }
        }

        let raceEntries: [@Sendable () async -> QualityRace.Answer<AudioSourceStream>] =
            entries.map { entry in
                { [weak self] in
                    guard let self else { return .failed("宿主已释放", nil) }
                    return await self.ask(entry: entry, query: query, goal: goal)
                }
            }
        let (winner, answers) = await QualityRace.run(
            raceEntries, goal: goal, deadline: deadline,
            initial: min(3, raceEntries.count), hedge: 2.0)
        if let winner, case .found(let stream, _)? = answers[winner] {
            if let pin = stream.pin { results.choose(query, pin) }
            return stream
        }
        // Nothing met the goal: the best answer below it still plays
        // (QualityRace already picked it as winner when present).
        var reasons: [String] = []
        for answer in answers {
            if case .failed(let reason, _)? = answer { reasons.append(reason) }
        }
        DiagnosticLogStore.shared.append(
            level: .warning, category: "音源解析",
            message: "自定义源解析失败",
            detail: "《\(query.track.name)》条目 \(entries.count) 个，耗时 \(String(format: "%.1f", Date().timeIntervalSince(started)))s：\(reasons.prefix(3).joined(separator: "；"))")
        throw CodaChainResolveError.allSourcesFailed([
            .init(source: .custom, kind: .noStream,
                  reason: reasons.prefix(3).joined(separator: "；").isEmpty
                      ? "LX 音源没有返回可播放地址"
                      : reasons.prefix(3).joined(separator: "；")),
        ])
    }

    private func buildEntries(query: AudioSourceQuery, goal: QualityRace.Goal,
                              hosts: [HostEntry]) async -> [Entry] {
        // Matched tracks per platform, searched once and cached.
        var tracksByPlatform: [String: Track] = [query.originCode: query.track]
        for platform in LXQualityToken.searchablePlatforms where platform != query.originCode {
            if let matched = await AudioSourceTrackMatcher.matchedTrack(query, on: platform) {
                tracksByPlatform[platform] = matched
            }
        }
        let results = CodaChainCustomSourceResults.shared
        let last = results.lastChosen(query)
        var scored: [(entry: Entry, score: Double, order: Int)] = []
        var order = 0
        for host in hosts {
            for platform in Self.platformOrder(origin: query.originCode) {
                guard let track = tracksByPlatform[platform] else { continue }
                let declared = host.capabilities[platform] ?? []
                guard !declared.isEmpty else { continue }
                let tokens = Self.askTokens(declared: declared, goal: goal)
                guard !tokens.isEmpty else { continue }
                var score = 0.0
                if platform == query.originCode { score += 20 }
                if last?.sourceID == host.sourceID, last?.platform == platform { score += 50 }
                let known = tokens.contains { token in
                    let pin = CustomSourcePin(
                        sourceID: host.sourceID, sourceName: host.sourceName,
                        platform: platform, token: token)
                    return results.found(query, pin) != nil
                }
                if known { score += 30 }
                scored.append((
                    Entry(sourceID: host.sourceID, sourceName: host.sourceName,
                          platform: platform, tokens: tokens, track: track),
                    score, order))
                order += 1
            }
        }
        return scored
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
            .map(\.entry)
    }

    /// The track's own platform first, then the searchable rest.
    private static func platformOrder(origin: String) -> [String] {
        [origin] + LXQualityToken.searchablePlatforms.filter { $0 != origin }
    }

    /// Tokens one entry is asked at, best first (Coda
    /// `CustomAudioSource.tokens`): spatial mixes when wanted,
    /// the effect tier when wanted, then the ladder from the
    /// wanted tier itself down — the master tier asks `master`
    /// (or the script's `jymaster` word), never a basic-tier
    /// ceiling. Script words are used (`spoken`), never
    /// canonical names the script did not declare.
    private static func askTokens(declared: [String], goal: QualityRace.Goal) -> [String] {
        LXQualityToken.tokens(for: goal.wanted, declared: declared,
                              spatial: goal.spatial)
    }

    /// Asks one entry down its tokens; the first playable answer
    /// wins for that entry. Every answer is recorded.
    private func ask(entry: Entry, query: AudioSourceQuery,
                     goal: QualityRace.Goal) async -> QualityRace.Answer<AudioSourceStream> {
        // The store reloads on demand, so confirm the script is
        // still enabled: a mid-race disable must not resurrect it.
        guard CodaChainCustomSourceStore.shared.enabledSources.contains(where: { $0.id == entry.sourceID }),
              let (runtime, _) = try? await CodaChainCustomSourceStore.shared.runtime(for: entry.sourceID) else {
            return .failed("「\(entry.sourceName)」宿主未就绪", nil)
        }
        let results = CodaChainCustomSourceResults.shared
        var lastReason = "没有返回可播放地址"
        let entryStart = Date()
        for token in entry.tokens {
            if Task.isCancelled { return .failed("请求被取消", nil) }
            if Date().timeIntervalSince(entryStart) >= Self.entryBudget {
                lastReason = "查找超时"
                break
            }
            let pin = CustomSourcePin(
                sourceID: entry.sourceID, sourceName: entry.sourceName,
                platform: entry.platform, token: token)
            if results.hasFailedPlaying(query, pin) { continue }
            if let found = results.found(query, pin) {
                return .found(found.stream, found.stream.quality)
            }
            if case .failed(let reason)? = results.outcome(query, pin) {
                lastReason = reason
                continue
            }
            let askStart = Date()
            let slot = min(Self.slotBudget,
                           max(2.5, Self.entryBudget - Date().timeIntervalSince(entryStart)))
            do {
                let address = try await AudioSourceResolver.withTimeout(slot) {
                    try await runtime.musicURL(
                        platform: entry.platform, quality: token,
                        musicInfo: Self.musicInfo(for: entry.track, platform: entry.platform))
                }
                let checked = await Self.checkedStream(
                    from: address, pin: pin, token: token,
                    durationMS: query.durationMS)
                if Task.isCancelled { return .failed("请求被取消", nil) }
                switch checked {
                case .stream(let stream, let reached):
                    results.record(query, pin, .found(.init(
                        stream: stream, reached: reached,
                        elapsed: Date().timeIntervalSince(askStart))))
                    CodaChainCustomSourceStats.shared.note(
                        entry.sourceID, platform: entry.platform, token: token, found: true)
                    return .found(stream, stream.quality)
                case .rejected(let reason):
                    results.record(query, pin, .failed(reason))
                    CodaChainCustomSourceStats.shared.note(
                        entry.sourceID, platform: entry.platform, token: token, found: false)
                    lastReason = reason
                    continue
                }
            } catch is CancellationError {
                // A cancelled ask gave no verdict: recording it
                // would block this pin for the failure lifetime
                // and make later resolves fail with 请求被取消
                // without asking anyone.
                return .failed("请求被取消", nil)
            } catch is AudioSourceResolver.TimeoutError {
                // The slot expired with no answer: not a verdict
                // either, so the pin stays askable; the stats
                // still count the miss.
                CodaChainCustomSourceStats.shared.note(
                    entry.sourceID, platform: entry.platform, token: token, found: false)
                lastReason = "查找超时"
            } catch {
                let reason = PlaybackFailure.describe(error)
                results.record(query, pin, .failed(reason))
                CodaChainCustomSourceStats.shared.note(
                    entry.sourceID, platform: entry.platform, token: token, found: false)
                lastReason = reason
            }
        }
        return .failed("「\(entry.sourceName)」\(lastReason)", nil)
    }

    private enum CheckedStream {
        case stream(AudioSourceStream, reached: Bool)
        case rejected(String)
    }

    /// Builds a stream from a script's answer, checked against
    /// the file itself (Coda `CustomAudioSource.checked`): the
    /// first 42 bytes name the real tier, so a master ask served
    /// at high resolution is labelled master and a 16-bit file
    /// is never inflated. Encrypted answers (a `#cyanic-ekey=` /
    /// `#cyanic-spade=` fragment from the host preload) are
    /// rejected: Cyanic has no QMC/Qishui decryption, so the pin
    /// is recorded failed and the race moves on. A probe that
    /// cannot connect returns the stream unchecked at the asked
    /// tier — it does not veto the answer.
    private static func checkedStream(from address: String, pin: CustomSourcePin,
                                      token: String, durationMS: Int) async -> CheckedStream {
        if address.contains("#cyanic-ekey=") || address.contains("#cyanic-spade=") {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "音源解析",
                message: "加密流已跳过，换候选",
                detail: "「\(pin.sourceName)」\(pin.platform) \(token) 带解密密钥标记，当前链路无法解密")
            return .rejected("返回的是加密文件，当前链路无法解密播放")
        }
        guard let url = LXScriptRuntime.url(address), url.host != nil else {
            return .rejected("返回的播放地址无效")
        }
        do {
            let found = try await CodaChainAudioQualityCheck.checked(
                url: url, durationMS: durationMS, token: token)
            // An encrypted QQ container (mgg/mflac/qmc…) whose
            // header the probe cannot recognize is not playable
            // here: reject it now so the race moves to the next
            // candidate instead of failing at the player. A
            // recognized header under such an extension (a
            // backend serving decrypted bytes) still plays.
            let encryptedExtensions: Set<String> = [
                "mgg", "mflac", "qmc0", "qmc3", "qmcflac", "qmcogg", "tkm",
            ]
            if found.reached, found.format == nil,
               encryptedExtensions.contains(url.pathExtension.lowercased()) {
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "音源解析",
                    message: "加密流已跳过，换候选",
                    detail: "「\(pin.sourceName)」\(pin.platform) \(token) 返回 .\(url.pathExtension.lowercased()) 加密文件，探针未识别出可播容器")
                return .rejected("返回的是加密文件（\(url.pathExtension.lowercased())），当前链路无法解密播放")
            }
            let tier = found.quality ?? CustomSourcePin.quality(token: token)
            let stream = AudioSourceStream(
                url: url, quality: tier, qualityToken: token,
                bitrate: found.bitrate,
                title: SourceQualityOption.unifiedTitle(quality: tier, bitrate: found.bitrate),
                format: found.format
                    ?? (url.pathExtension.isEmpty ? nil : url.pathExtension),
                expiresAt: CodaChainCustomSourceResults.expiry(of: url),
                pin: pin)
            return .stream(stream, reached: found.reached)
        } catch {
            return .rejected(PlaybackFailure.describe(error))
        }
    }

    /// The LX `musicInfo` for one platform's track. Core fields are
    /// always present; the track's native metadata rides along so
    /// scripts reading platform-specific keys keep working.
    nonisolated static func musicInfo(for track: Track, platform: String) -> [String: Any] {
        var info: [String: Any] = [:]
        for (key, value) in track.sourceMetadata { info[key] = value }
        info["name"] = track.name
        info["singer"] = track.artistNames
        info["albumName"] = track.album.name
        info["duration"] = Int(track.duration.rounded())
        info["songmid"] = track.sourceMetadata["songmid"] ?? String(track.id)
        info["source"] = platform
        if let img = track.album.picUrl { info["img"] = img }
        if let hash = track.sourceMetadata["hash"] { info["hash"] = hash }
        if let copyright = track.sourceMetadata["copyrightId"] {
            info["copyrightId"] = copyright
        }
        return info
    }

    // MARK: - Lyrics (LX `lyric` action)

    /// One script's lyric answer, normalized by the host preload.
    struct CodaChainResolvedLyrics {
        let lyric: String
        let tlyric: String?
        let rlyric: String?
        let lxlyric: String?
        let yrc: String?
    }

    /// Lyrics from the custom sources: every ready host that
    /// declared the LX `lyric` action is asked, the track's own
    /// platform first, then the searchable rest through matched
    /// tracks — the same walk the retired LX layer made. Scripts
    /// without a lyric declaration are skipped, so a lyric-less
    /// script set simply yields nil, as before.
    func resolveLyrics(for track: Track) async -> CodaChainResolvedLyrics? {
        // Lyric hosts are gathered from the store directly, not
        // through `readyHosts`: a script declaring only `lyric`
        // has no musicUrl capabilities, so the store marks it
        // failed for playback while its runtime can still answer
        // lyric calls.
        let store = CodaChainCustomSourceStore.shared
        await store.loadEnabled()
        var hosts: [(runtime: LXScriptRuntime, declared: Set<String>)] = []
        for source in store.enabledSources {
            guard let (runtime, _) = try? await store.runtime(for: source.id) else { continue }
            let declared = runtime.lyricPlatformsSnapshot()
            if !declared.isEmpty { hosts.append((runtime, declared)) }
        }
        guard !hosts.isEmpty else { return nil }
        let query = AudioSourceQuery(track: track)
        let primary = AudioSourceID(platformCode: query.originCode)?.platformCode ?? "wy"
        let platforms = [primary] + LXQualityToken.searchablePlatforms.filter { $0 != primary }
        for host in hosts {
            let declared = host.declared
            for platform in platforms where declared.contains(platform) {
                let requestTrack: Track
                if platform == primary {
                    requestTrack = track
                } else {
                    guard let matched = await AudioSourceTrackMatcher.matchedTrack(query, on: platform) else {
                        continue
                    }
                    requestTrack = matched
                }
                for attempt in 0..<2 {
                    if Task.isCancelled { return nil }
                    if let payload = try? await host.runtime.lyric(
                        platform: platform,
                        musicInfo: Self.musicInfo(for: requestTrack, platform: platform)),
                       let lyrics = await Self.lyricPayload(from: payload) {
                        return lyrics
                    }
                    if attempt == 0 { try? await Task.sleep(for: .milliseconds(350)) }
                }
            }
        }
        return nil
    }

    /// Turns the preload's normalized lyric fields into a result,
    /// fetching a pointed-to LRC file when the script gave a URL
    /// instead of text. The lyric itself (or its verbatim form)
    /// must be non-empty.
    private static func lyricPayload(from payload: [String: String]) async -> CodaChainResolvedLyrics? {
        func text(_ key: String) -> String? {
            guard let value = payload[key],
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return value
        }
        var lyric = text("lyric")
        let yrc = text("yrc")
        if lyric == nil, let urlString = text("url"), let url = URL(string: urlString),
           let (data, response) = try? await URLSession.shared.data(from: url),
           (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true {
            lyric = String(data: data, encoding: .utf8)
        }
        guard let lyric = lyric ?? yrc,
              !lyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return CodaChainResolvedLyrics(
            lyric: lyric, tlyric: text("tlyric"), rlyric: text("rlyric"),
            lxlyric: text("lxlyric"), yrc: yrc)
    }

    // MARK: - Picker probing

    /// Per-song tiers for the source picker: known answers first,
    /// then a bounded probe of the own platform's declared tokens.
    func probeOptions(query: AudioSourceQuery) async throws -> [SourceQualityOption] {
        var options: [SourceQualityOption] = []
        var seen = Set<String>()
        func add(_ option: SourceQualityOption) {
            if seen.insert(option.id).inserted { options.append(option) }
        }
        for (pin, found) in CodaChainCustomSourceResults.shared.foundStreams(query) {
            guard let tier = found.stream.quality else { continue }
            add(SourceQualityOption(
                quality: tier, token: pin.token,
                title: SourceQualityOption.unifiedTitle(quality: tier, bitrate: found.stream.bitrate),
                sourceID: .custom, bitrate: found.stream.bitrate,
                format: found.stream.format, detail: pin.sourceName))
        }
        let ready = await readyHosts(budget: 3)
        guard let host = ready.first,
              let declared = host.capabilities[query.originCode], !declared.isEmpty else {
            return options
        }
        // Probe the top declared tokens with real asks (bounded):
        // declared is not served, and the picker must not advertise
        // tiers this song does not have.
        let tokens = Array(LXQualityToken.effective(declared).reversed().prefix(5))
        let entry = Entry(
            sourceID: host.sourceID, sourceName: host.sourceName,
            platform: query.originCode, tokens: tokens, track: query.track)
        for token in tokens {
            if Task.isCancelled { break }
            let pin = CustomSourcePin(
                sourceID: host.sourceID, sourceName: host.sourceName,
                platform: query.originCode, token: token)
            if let found = CodaChainCustomSourceResults.shared.found(query, pin),
               let tier = found.stream.quality {
                add(SourceQualityOption(
                    quality: tier, token: token,
                    title: SourceQualityOption.unifiedTitle(quality: tier, bitrate: found.stream.bitrate),
                    sourceID: .custom, bitrate: found.stream.bitrate,
                    format: found.stream.format, detail: host.sourceName))
                continue
            }
            let single = Entry(
                sourceID: entry.sourceID, sourceName: entry.sourceName,
                platform: entry.platform, tokens: [token], track: entry.track)
            let askedAt = Date()
            let answer = await ask(entry: single, query: query, goal: QualityRace.Goal(wanted: .standard))
            let responseMS = Int(Date().timeIntervalSince(askedAt) * 1000)
            switch answer {
            case .found(let stream, _):
                if let tier = stream.quality {
                    add(SourceQualityOption(
                        quality: tier, token: token,
                        title: SourceQualityOption.unifiedTitle(quality: tier, bitrate: stream.bitrate),
                        sourceID: .custom, bitrate: stream.bitrate,
                        format: stream.format, responseTimeMS: responseMS,
                        detail: host.sourceName))
                }
            case .failed(let reason, _):
                let classified = CodaChainResolveError.classify(
                    AudioSourceMiss.noStream(reason), source: .custom)
                add(SourceQualityOption(
                    quality: CustomSourcePin.quality(token: token), token: token,
                    title: SourceQualityOption.unifiedTitle(quality: CustomSourcePin.quality(token: token)),
                    sourceID: .custom, available: false,
                    unavailableKind: classified.kind,
                    unavailableReason: reason,
                    responseTimeMS: responseMS, detail: host.sourceName))
            }
        }
        return options.sorted {
            AudioSourceTiers.rank($0.quality) > AudioSourceTiers.rank($1.quality)
        }
    }

    // MARK: - Readiness gate & pre-resolve lead (build-145 budget)

    enum GateResult: Sendable {
        case ready(ResolvedSource)
        /// Still resolving, with time left to land.
        case pending
        /// Past the readiness deadline: lock the fallback fade.
        case missed
    }

    private func preResolveKey(track: Track, quality: AudioQuality) -> String {
        "\(track.playbackKey)|\(quality.menuTier.rawValue)"
    }

    /// Starts the incoming track's resolve once the remaining time
    /// enters the handoff lead, and warms the hosts a little
    /// earlier so script init never eats the resolve budget.
    func schedulePreResolve(next: Track, quality: AudioQuality,
                            remaining: TimeInterval, deckBAllowance: TimeInterval) {
        let lead = AutoMixHandoffBudget.leadSeconds(
            prepareWindow: AutoMix017Preferences.shared.preloadLeadTime,
            resolveBudget: AutoMixHandoffBudget.resolveBudget(samples: resolveSamples),
            analysisBudget: AutoMixHandoffBudget.analysisBudget,
            deckBAllowance: deckBAllowance,
            tailAllowance: 5)
        if remaining <= lead + 30 { warmUp() }
        guard remaining <= lead else { return }
        let key = preResolveKey(track: next, quality: quality)
        guard preResolveTasks[key] == nil, preResolved[key] == nil else { return }
        preResolveTasks[key] = Task { @MainActor [weak self] in
            let resolved = try? await CodaChainSourceResolver.shared.resolve(
                track: next, quality: quality, purpose: .prefetch)
            guard let self else { return resolved }
            if let resolved { self.preResolved[key] = resolved }
            self.preResolveTasks[key] = nil
            return resolved
        }
    }

    /// The transition window's only question. It never waits on a
    /// resolve: ready answers play, pending keeps resolving until
    /// the deadline, missed locks the fallback fade.
    func gate(track: Track, quality: AudioQuality,
              remaining: TimeInterval, deckBAllowance: TimeInterval) -> GateResult {
        let key = preResolveKey(track: track, quality: quality)
        if let resolved = preResolved[key] {
            preResolved[key] = nil
            return .ready(resolved)
        }
        schedulePreResolve(next: track, quality: quality,
                           remaining: remaining, deckBAllowance: deckBAllowance)
        if remaining > AutoMixHandoffBudget.readinessDeadline(deckBAllowance: deckBAllowance) {
            return .pending
        }
        // Past the deadline the window does not wait, even if the
        // resolve is still running: the fallback fade locks now,
        // and a late answer only helps the next handoff.
        return .missed
    }

    func cancelPreResolve(track: Track, quality: AudioQuality) {
        let key = preResolveKey(track: track, quality: quality)
        preResolveTasks[key]?.cancel()
        preResolveTasks[key] = nil
        preResolved[key] = nil
    }

    func cancelAllPreResolves() {
        for task in preResolveTasks.values { task.cancel() }
        preResolveTasks.removeAll()
        preResolved.removeAll()
    }

    private func recordSample(_ seconds: TimeInterval) {
        resolveSamples.append(seconds)
        if resolveSamples.count > 40 { resolveSamples.removeFirst(resolveSamples.count - 40) }
    }
}
#endif
