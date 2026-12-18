#if os(iOS)
import Foundation

// LX 宿主管理层：把 Coda 的宿主预加载（`LXHostPreload` +
// `LXScriptRuntime`）接到 Cyanic 现有 LX 解析层上。
//
// - 用户音源脚本与配置格式不变：脚本仍从 `LXSourceStore` 读
//   （`playbackSources` 顺序即优先级），`currentScriptInfo` 按
//   LX 2.0 字段给（name / version / author / homepage / description）。
// - 宿主预加载：每个启用脚本一个常驻 `LXScriptRuntime`，在
//   App 启动 / 音源变更 / 队列窗口推进时提前 `warmUp`，脚本求值
//   与 init 不落在点播路径上，解析不冷启动。
// - 就绪门控：预解析按 build-145 的交接时间预算
//   （`AutoMixHandoffBudget`）提前量启动——解析预算取实测 P95、
//   分析预算 45s、deck-B 备播量由调用方给；过渡窗口只查门控
//   结果（ready / pending / missed），窗口内等待解析次数为 0，
//   过了 `readinessDeadline` 就锁兜底淡化，不等流落地。
// - 宿主未就绪或脚本失败时抛错，由 `LXCustomAudioSource` 回退
//   Cyanic 现有 `LXUserAPIService`（同一批脚本、常驻引擎），
//   歌曲不会因宿主冷启动而不可播。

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

    private struct HostEntry {
        let sourceID: String
        let sourceName: String
        let fingerprint: String
        let runtime: LXScriptRuntime
        var capabilities: LXScriptRuntime.Capabilities = [:]
        var loadTask: Task<LXScriptRuntime.Capabilities, Error>?
        var loadFailed = false
        var lastUsedAt = Date()

        var isReady: Bool { !capabilities.isEmpty && !loadFailed }
    }

    private var hosts: [String: HostEntry] = [:]
    /// Recent custom-resolve durations (seconds) for the P95 budget.
    private var resolveSamples: [TimeInterval] = []
    /// In-flight / finished pre-resolves by `playbackKey|quality`.
    private var preResolveTasks: [String: Task<ResolvedSource?, Never>] = [:]
    private var preResolved: [String: ResolvedSource] = [:]

    /// How long a resolve waits for hosts still loading before
    /// giving up to the fallback layer. Preloaded hosts make this
    /// a cold-start-only path.
    static let hostWaitBudget: TimeInterval = 6
    /// Per-entry ask budget inside one custom race.
    static let slotBudget: TimeInterval = 12

    private init() {}

    // MARK: - Host lifecycle (preload)

    /// Creates and loads a resident host per enabled script.
    /// Safe to call repeatedly; unchanged scripts keep their host.
    func warmUp() {
        let sources = LXSourceStore.shared.playbackSources
        let liveIDs = Set(sources.map(\.id))
        for (id, entry) in hosts where !liveIDs.contains(id) {
            entry.runtime.close()
            hosts[id] = nil
        }
        for source in sources {
            _ = ensureHost(for: source)
        }
    }

    private func ensureHost(for source: LXSourceStore.Source) -> HostEntry {
        let fingerprint = Self.fingerprint(of: source.script)
        if let existing = hosts[source.id], existing.fingerprint == fingerprint {
            return existing
        }
        hosts[source.id]?.runtime.close()
        let runtime = LXScriptRuntime(name: source.name)
        runtime.onUpdateNotice = { notice in
            Task { @MainActor in
                DiagnosticLogStore.shared.append(
                    level: .info, category: "LX 音源",
                    message: "音源更新提示",
                    detail: notice.log + (notice.url.map { " \($0.absoluteString)" } ?? ""))
            }
        }
        var entry = HostEntry(sourceID: source.id, sourceName: source.name,
                              fingerprint: fingerprint, runtime: runtime)
        let info: [String: String] = [
            "name": source.name,
            "version": source.version,
            "author": source.author,
            "homepage": source.homepage,
            "description": source.description,
        ]
        let script = source.script
        entry.loadTask = Task {
            try await runtime.load(script: script, info: info)
        }
        hosts[source.id] = entry
        Task { @MainActor [weak self] in
            guard let self, let task = self.hosts[source.id]?.loadTask else { return }
            do {
                let capabilities = try await task.value
                guard self.hosts[source.id]?.fingerprint == fingerprint else { return }
                self.hosts[source.id]?.capabilities = capabilities
                self.hosts[source.id]?.loadFailed = false
                DiagnosticLogStore.shared.append(
                    level: .info, category: "LX 音源",
                    message: "宿主预加载完成",
                    detail: "「\(source.name)」平台=\(capabilities.keys.sorted())")
            } catch {
                guard self.hosts[source.id]?.fingerprint == fingerprint else { return }
                self.hosts[source.id]?.loadFailed = true
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "LX 音源",
                    message: "宿主预加载失败",
                    detail: "「\(source.name)」：\(error.localizedDescription)")
            }
        }
        return entry
    }

    /// Ready hosts, waiting up to `budget` for loads still running.
    private func readyHosts(budget: TimeInterval) async -> [HostEntry] {
        warmUp()
        let deadline = Date().addingTimeInterval(budget)
        while true {
            let ready = hosts.values.filter(\.isReady)
            let loading = hosts.values.contains { $0.loadTask != nil && !$0.isReady && !$0.loadFailed }
            if !ready.isEmpty || !loading || Date() >= deadline || Task.isCancelled {
                return ready.sorted { $0.sourceName < $1.sourceName }
            }
            try? await Task.sleep(for: .milliseconds(120))
        }
    }

    var hasReadyHost: Bool { hosts.values.contains(where: \.isReady) }

    private static func fingerprint(of script: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in script.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return "\(script.utf8.count)-\(String(hash, radix: 16))"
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
    /// `LXHostCoordinatorError` when no host can serve, so the
    /// caller can fall back to the existing LX layer.
    func customResolve(query: AudioSourceQuery, goal: QualityRace.Goal,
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
        guard !ready.isEmpty else { throw LXHostCoordinatorError.notReady }

        let entries = await buildEntries(query: query, goal: goal, hosts: ready)
        guard !entries.isEmpty else { throw LXHostCoordinatorError.noHosts }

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
        guard let host = hosts[entry.sourceID], host.isReady else {
            return .failed("「\(entry.sourceName)」宿主未就绪", nil)
        }
        hosts[entry.sourceID]?.lastUsedAt = Date()
        let results = CodaChainCustomSourceResults.shared
        var lastReason = "没有返回可播放地址"
        for token in entry.tokens {
            if Task.isCancelled { return .failed("请求被取消", nil) }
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
            do {
                let address = try await AudioSourceResolver.withTimeout(Self.slotBudget) {
                    try await host.runtime.musicURL(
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
                    return .found(stream, stream.quality)
                case .rejected(let reason):
                    results.record(query, pin, .failed(reason))
                    lastReason = reason
                    continue
                }
            } catch {
                let reason = PlaybackFailure.describe(error)
                results.record(query, pin, .failed(reason))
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
            return .rejected("返回的是加密文件，当前链路无法解密播放")
        }
        guard let url = LXScriptRuntime.url(address), url.host != nil else {
            return .rejected("返回的播放地址无效")
        }
        do {
            let found = try await CodaChainAudioQualityCheck.checked(
                url: url, durationMS: durationMS, token: token)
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
    static func musicInfo(for track: Track, platform: String) -> [String: Any] {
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
