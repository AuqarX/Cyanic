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

    private init() {}

    // MARK: - Host lifecycle (preload)

    /// Loads every enabled script's resident host in the store.
    /// Safe to call repeatedly; loaded scripts are left alone.
    func warmUp() {
        // Official mode never asks custom sources (memory
        // optimization A): hosts stay released there and
        // rebuild on demand after a mode switch back.
        guard SettingsManager.shared.playbackSourceMode.usesCustom else { return }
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
            var loading = store.initialLoadInFlight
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
                case .idle:
                    // A released (or never-loaded) enabled
                    // host: the load task above rebuilds it
                    // cold, so wait for it within the same
                    // 6 s budget instead of reporting no
                    // hosts (memory optimization A).
                    loading = true
                case .failed:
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
                       within deadline: QualityRace.Deadline?,
                       priority: CodaChainCustomSourcePriority = .user) async throws -> AudioSourceStream? {
        let key = "\(query.playbackKey)|\(goal.wanted.rawValue)|\(goal.strict)|\(goal.spatial)|\(priority.rawValue)"
        if let inFlight = inFlightResolves[key] {
            return try await inFlight.value
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { throw LXHostCoordinatorError.notReady }
            return try await self.performCustomResolve(
                query: query, goal: goal, within: deadline, priority: priority)
        }
        inFlightResolves[key] = task
        defer { inFlightResolves[key] = nil }
        return try await task.value
    }

    /// One script on one platform, walking its tokens down the
    /// rounds (Coda `EntryState`).
    private final class EntryState: @unchecked Sendable {
        let entry: Entry
        var firstError: String?
        var unchecked: AudioSourceStream?
        var done = false

        init(entry: Entry) { self.entry = entry }

        var reason: String {
            firstError ?? "「\(entry.sourceName)」\(CustomSourcePin.platformName(entry.platform)) 没有返回可播放地址"
        }
    }

    private func performCustomResolve(query: AudioSourceQuery, goal: QualityRace.Goal,
                                      within deadline: QualityRace.Deadline?,
                                      priority: CodaChainCustomSourcePriority) async throws -> AudioSourceStream? {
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
                detail: "《\(query.track.name)》启用源 \(store.enabledSources.count) 个：\(states.isEmpty ? "无" : states.joined(separator: "；"))", runCategory: .source)
            throw LXHostCoordinatorError.notReady
        }

        let states = await prepare(query: query, goal: goal, hosts: ready)
        guard !states.isEmpty else {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "音源解析",
                message: "LX 宿主无可问条目",
                detail: "《\(query.track.name)》就绪宿主 \(ready.count) 个，但没有平台声明可问的档位", runCategory: .source)
            throw LXHostCoordinatorError.noHosts
        }

        let results = CodaChainCustomSourceResults.shared
        // Known answers first: a fresh found stream meeting the
        // goal plays without asking anyone.
        for state in states {
            for token in state.entry.tokens {
                let pin = CustomSourcePin(
                    sourceID: state.entry.sourceID, sourceName: state.entry.sourceName,
                    platform: state.entry.platform, token: token)
                if let found = results.found(query, pin),
                   goal.meets(found.stream.quality) {
                    results.choose(query, pin)
                    return found.stream
                }
            }
        }

        // Rounds, highest first: each round races the entries
        // whose tokens reach it, under the priority's staging.
        let rounds = Array(Set(states.flatMap { $0.entry.tokens.map(Self.round) }))
            .sorted(by: >)
        var bestBelow: AudioSourceStream?
        for round in rounds {
            if Task.isCancelled { throw CancellationError() }
            let contenders = states.filter { state in
                !state.done && state.entry.tokens.contains { Self.round(of: $0) == round }
            }
            guard !contenders.isEmpty else { continue }
            let roundWindow = round >= 100
                ? min(QualityRace.window, QualityRace.spatialWindow)
                : QualityRace.window
            let roundDeadline = QualityRace.Deadline(after: roundWindow, within: deadline)
            let staging = priority.staging
            let raceEntries: [@Sendable () async -> QualityRace.Answer<AudioSourceStream>] =
                contenders.map { state in
                    { [weak self] in
                        guard let self else { return .failed("宿主已释放", nil) }
                        return await self.answer(state: state, round: round, query: query, goal: goal)
                    }
                }
            let (winner, answers) = await QualityRace.run(
                raceEntries, goal: goal, deadline: roundDeadline,
                initial: staging.initial, hedge: staging.hedge)
            if let winner, case .found(let stream, _)? = answers[winner] {
                if goal.meets(stream.quality) {
                    if let pin = stream.pin { results.choose(query, pin) }
                    return stream
                }
                if bestBelow == nil
                    || AudioSourceTiers.rank(stream.quality ?? .standard)
                        > AudioSourceTiers.rank(bestBelow?.quality ?? .standard) {
                    bestBelow = stream
                }
                // A lower round cannot beat the best in hand.
                let bestRank = AudioSourceTiers.rank(stream.quality ?? .standard) * 10
                if let next = rounds.first(where: { $0 < round }), next < bestRank {
                    break
                }
            }
            if let deadline, ContinuousClock.now >= deadline.instant { break }
        }
        if let bestBelow {
            if let pin = bestBelow.pin { results.choose(query, pin) }
            return bestBelow
        }
        // The last round's unchecked answers (addresses that
        // could not be probed) still play.
        for state in states {
            if let unchecked = state.unchecked {
                if let pin = unchecked.pin { results.choose(query, pin) }
                return unchecked
            }
        }
        let reasons = Self.failureReasons(states.map(\.reason))
        DiagnosticLogStore.shared.append(
            level: .warning, category: "音源解析",
            message: "自定义源解析失败",
            detail: "《\(query.track.name)》条目 \(states.count) 个，耗时 \(String(format: "%.1f", Date().timeIntervalSince(started)))s：\(reasons.prefix(3).joined(separator: "；"))", runCategory: .source)
        throw CodaChainResolveError.allSourcesFailed([
            .init(source: .custom, kind: .noStream,
                  reason: reasons.prefix(3).joined(separator: "；").isEmpty
                      ? "LX 音源没有返回可播放地址"
                      : reasons.prefix(3).joined(separator: "；")),
        ])
    }

    /// Failure aggregation (Coda): 「不支持」 noise is dropped
    /// unless it is all there is.
    private static func failureReasons(_ reasons: [String]) -> [String] {
        let meaningful = reasons.filter { !$0.contains("不支持") }
        return meaningful.isEmpty ? reasons : meaningful
    }

    /// Builds the entry states: matched tracks per platform,
    /// declared tokens per host, scored so the likely answer is
    /// asked first (Coda `entries`).
    private func prepare(query: AudioSourceQuery, goal: QualityRace.Goal,
                         hosts: [HostEntry]) async -> [EntryState] {
        var tracksByPlatform: [String: Track] = [query.originCode: query.track]
        for platform in LXQualityToken.searchablePlatforms where platform != query.originCode {
            if let matched = await AudioSourceTrackMatcher.matchedTrack(query, on: platform) {
                tracksByPlatform[platform] = matched
            }
        }
        let results = CodaChainCustomSourceResults.shared
        let stats = CodaChainCustomSourceStats.shared
        let last = results.lastChosen(query)
        var scored: [(state: EntryState, score: Double, order: Int)] = []
        var order = 0
        for host in hosts {
            for platform in Self.platformOrder(origin: query.originCode) {
                guard let track = tracksByPlatform[platform] else { continue }
                let declared = host.capabilities[platform] ?? []
                guard !declared.isEmpty else { continue }
                let tokens = Self.askTokens(declared: declared, goal: goal)
                guard !tokens.isEmpty else { continue }
                var score = stats.successRate(host.sourceID, platform: platform) * 10
                if platform == query.originCode { score += 20 }
                if last?.sourceID == host.sourceID, last?.platform == platform { score += 50 }
                var knownMeets = false
                var knownAny = false
                for token in tokens {
                    let pin = CustomSourcePin(
                        sourceID: host.sourceID, sourceName: host.sourceName,
                        platform: platform, token: token)
                    guard let found = results.found(query, pin) else { continue }
                    knownAny = true
                    if goal.meetsTier(found.stream.quality),
                       !CodaChainEncryptedAudio.isEncrypted(found.stream.url) {
                        knownMeets = true
                    }
                }
                if knownMeets { score += 100 } else if knownAny { score += 30 }
                scored.append((
                    EntryState(entry: Entry(
                        sourceID: host.sourceID, sourceName: host.sourceName,
                        platform: platform, tokens: tokens, track: track)),
                    score, order))
                order += 1
            }
        }
        return scored
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
            .map(\.state)
    }

    /// The track's own platform first, then the searchable rest.
    private static func platformOrder(origin: String) -> [String] {
        [origin] + LXQualityToken.searchablePlatforms.filter { $0 != origin }
    }

    /// Tokens one entry is asked at, best first (Coda
    /// `CustomAudioSource.tokens`).
    private static func askTokens(declared: [String], goal: QualityRace.Goal) -> [String] {
        LXQualityToken.tokens(for: goal.wanted, declared: declared,
                              spatial: goal.spatial)
    }

    /// One entry's answer in one round (Coda `answer`): walk
    /// the round's tokens, record every real verdict, and stop
    /// the entry on a no-match or a script timeout.
    private func answer(state: EntryState, round: Int, query: AudioSourceQuery,
                        goal: QualityRace.Goal) async -> QualityRace.Answer<AudioSourceStream> {
        let entry = state.entry
        for token in entry.tokens where Self.round(of: token) == round {
            if Task.isCancelled { return .failed("请求被取消", nil) }
            let pin = CustomSourcePin(
                sourceID: entry.sourceID, sourceName: entry.sourceName,
                platform: entry.platform, token: token)
            switch await askPin(query: query, pin: pin, track: entry.track) {
            case .found(let found):
                if found.stream.quality != nil {
                    return .found(found.stream, found.stream.quality)
                }
                state.unchecked = found.stream
            case .failed(let reason, let stopsEntry):
                state.firstError = state.firstError ?? reason
                if stopsEntry { state.done = true; return .failed(state.reason, nil) }
            case .cancelled:
                return .failed("请求被取消", nil)
            }
        }
        return .failed(state.reason, nil)
    }

    enum PinAskResult {
        case found(CodaChainCustomSourceResults.Found)
        case failed(String, stopsEntry: Bool)
        case cancelled
    }

    /// Asks one pin (Coda `ask`): the script call runs detached,
    /// so a cancelled race never records a verdict the script
    /// did not give — only real answers land in the results and
    /// the stats.
    func askPin(query: AudioSourceQuery, pin: CustomSourcePin,
                track: Track) async -> PinAskResult {
        let results = CodaChainCustomSourceResults.shared
        if results.hasFailedPlaying(query, pin) {
            return .failed("「\(pin.sourceName)」\(pin.platformName) 该音质刚才无法播放", stopsEntry: false)
        }
        if let found = results.found(query, pin) { return .found(found) }
        if case .failed(let reason)? = results.outcome(query, pin) {
            return .failed(reason, stopsEntry: false)
        }
        let stats = CodaChainCustomSourceStats.shared
        let isLastToken = LXQualityToken.named(pin.token)?.tier == .standard
        if stats.neverServes(pin.sourceID, platform: pin.platform, token: pin.token),
           !isLastToken {
            return .failed(
                "「\(pin.sourceName)」\(pin.platformName) 该音质从未返回过", stopsEntry: false)
        }
        guard CodaChainCustomSourceStore.shared.enabledSources
                .contains(where: { $0.id == pin.sourceID }),
              let (runtime, _) = try? await CodaChainCustomSourceStore.shared
                .runtime(for: pin.sourceID) else {
            return .failed("「\(pin.sourceName)」宿主未就绪", stopsEntry: true)
        }
        let askStart = Date()
        let outcome = await Self.detachedAsk(
            runtime: runtime, pin: pin, track: track, durationMS: query.durationMS)
        switch outcome {
        case .cancelled:
            return .cancelled
        case .stream(let stream, let reached, let byteCount):
            let found = CodaChainCustomSourceResults.Found(
                stream: stream, byteCount: byteCount, reached: reached,
                elapsed: Date().timeIntervalSince(askStart))
            results.record(query, pin, .found(found))
            stats.note(pin.sourceID, platform: pin.platform, token: pin.token,
                       found: stream.quality == nil ? nil : true)
            return .found(found)
        case .rejected(let reason):
            results.record(query, pin, .failed(reason))
            stats.note(pin.sourceID, platform: pin.platform, token: pin.token, found: false)
            return .failed("「\(pin.sourceName)」\(pin.platformName) \(reason)", stopsEntry: false)
        case .scriptError(let error):
            let reason = PlaybackFailure.describe(error)
            let stops = Self.stopsEntry(error)
            if !stops {
                results.record(query, pin, .failed(reason))
            }
            stats.note(pin.sourceID, platform: pin.platform, token: pin.token, found: false)
            return .failed("「\(pin.sourceName)」\(pin.platformName) \(reason)", stopsEntry: stops)
        }
    }

    private static func stopsEntry(_ error: Error) -> Bool {
        if let miss = error as? AudioSourceMiss, case .noMatch = miss { return true }
        if let runtimeError = error as? LXScriptRuntime.RuntimeError,
           case .requestTimedOut = runtimeError { return true }
        return false
    }

    private enum DetachedOutcome {
        case stream(AudioSourceStream, reached: Bool, byteCount: Int64?)
        case rejected(String)
        case scriptError(Error)
        case cancelled
    }

    /// Runs the script call detached and waits without letting
    /// outer cancellation reach it (Coda `waitDetached`): a
    /// cancelled waiter abandons the answer, the script's own
    /// verdict is simply never recorded.
    private static func detachedAsk(runtime: LXScriptRuntime, pin: CustomSourcePin,
                                    track: Track, durationMS: Int) async -> DetachedOutcome {
        let gate = AskGate()
        let work = Task.detached {
            do {
                let address = try await runtime.musicURL(
                    platform: pin.platform, quality: pin.token,
                    musicInfo: musicInfo(for: track, platform: pin.platform))
                switch await checkedStream(
                    from: address, pin: pin, token: pin.token, durationMS: durationMS) {
                case .stream(let stream, let reached, let byteCount):
                    gate.finish(.stream(stream, reached: reached, byteCount: byteCount))
                case .rejected(let reason):
                    gate.finish(.rejected(reason))
                }
            } catch {
                gate.finish(.scriptError(error))
            }
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.wait(continuation)
            }
        } onCancel: {
            work.cancel()
            gate.finish(.cancelled)
        }
    }

    private final class AskGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<DetachedOutcome, Never>?
        private var result: DetachedOutcome?

        func wait(_ continuation: CheckedContinuation<DetachedOutcome, Never>) {
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(returning: result)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func finish(_ value: DetachedOutcome) {
            lock.lock()
            guard result == nil else { lock.unlock(); return }
            result = value
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(returning: value)
        }
    }

    /// Resolves one named pin (the picker's custom-row pick,
    /// Coda `CustomAudioSource.resolve(track:pin:)`).
    func resolvePin(query: AudioSourceQuery, pin: CustomSourcePin) async throws -> AudioSourceStream {
        let store = CodaChainCustomSourceStore.shared
        guard store.sources.contains(where: { $0.id == pin.sourceID }) else {
            throw AudioSourceMiss.noStream("音源「\(pin.sourceName)」已被删除")
        }
        let results = CodaChainCustomSourceResults.shared
        if let found = results.found(query, pin), found.reached {
            results.choose(query, pin)
            return found.stream
        }
        guard let track = await AudioSourceTrackMatcher.matchedTrack(
            query, on: pin.platform) else {
            results.record(query, pin, .failed("未在该平台找到这首歌"))
            throw AudioSourceMiss.noMatch
        }
        switch await askPin(query: query, pin: pin, track: track) {
        case .found(let found):
            results.choose(query, pin)
            return found.stream
        case .failed(let reason, _):
            throw AudioSourceMiss.noStream(reason)
        case .cancelled:
            throw CancellationError()
        }
    }

    /// The matched track for one platform (the search object's
    /// per-platform ask), or nil when the platform has no copy.
    func matchedTrack(query: AudioSourceQuery, platform: String) async -> Track? {
        await AudioSourceTrackMatcher.matchedTrack(query, on: platform)
    }

    // MARK: - Lyrics (LX `lyric` action)

    /// One script's lyric answer, normalized to the LX fields
    /// (`LXHostPreload` does the field picking and length
    /// checks; `url` is followed here when no inline text came).
    struct ResolvedLyrics: Sendable {
        let lyric: String
        let tlyric: String?
        let rlyric: String?
        let lxlyric: String?
        let yrc: String?
    }

    /// Asks the ready hosts for a song's lyrics, in store
    /// (priority) order: the track's own platform first, then
    /// the other platforms a script declares `lyric` for, with
    /// the catalogue-matched copy as the request track. Nil
    /// when no host serves lyrics for the song — the caller
    /// then falls through to the catalogue sources.
    func resolveLyrics(for track: Track) async -> ResolvedLyrics? {
        let query = AudioSourceQuery(track: track)
        let hosts = await readyHosts(budget: Self.hostWaitBudget)
        guard !hosts.isEmpty else { return nil }
        var tracksByPlatform: [String: Track] = [query.originCode: query.track]
        for host in hosts {
            let declared = host.runtime.lyricPlatformsSnapshot()
            guard !declared.isEmpty else { continue }
            for platform in Self.platformOrder(origin: query.originCode)
            where declared.contains(platform) {
                let requestTrack: Track
                if let known = tracksByPlatform[platform] {
                    requestTrack = known
                } else if let matched = await AudioSourceTrackMatcher
                    .matchedTrack(query, on: platform) {
                    tracksByPlatform[platform] = matched
                    requestTrack = matched
                } else {
                    continue
                }
                for attempt in 0..<2 {
                    if Task.isCancelled { return nil }
                    if let fields = try? await host.runtime.lyric(
                        platform: platform,
                        musicInfo: Self.musicInfo(for: requestTrack, platform: platform)),
                       let lyrics = await Self.resolvedLyrics(from: fields) {
                        return lyrics
                    }
                    if attempt == 0 {
                        try? await Task.sleep(for: .milliseconds(350))
                    }
                }
            }
        }
        return nil
    }

    /// Builds the answer from the runtime's normalized fields:
    /// inline text wins, a bare `yrc` stands in for the lyric,
    /// and a lyric-file `url` is followed when neither came.
    private static func resolvedLyrics(from fields: [String: String]) async -> ResolvedLyrics? {
        func text(_ key: String) -> String? {
            guard let value = fields[key],
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            return value
        }
        var lyric = text("lyric") ?? text("yrc")
        if lyric == nil, let urlString = text("url"),
           let url = URL(string: urlString),
           let (data, response) = try? await URLSession.shared.data(from: url),
           (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true {
            lyric = String(data: data, encoding: .utf8)
        }
        guard let lyric,
              !lyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return ResolvedLyrics(
            lyric: lyric, tlyric: text("tlyric"), rlyric: text("rlyric"),
            lxlyric: text("lxlyric"), yrc: text("yrc"))
    }

    /// Loads one script's runtime for the search object.
    func loadRuntime(sourceID: String) async throws
        -> (LXScriptRuntime, LXScriptRuntime.Capabilities) {
        try await CodaChainCustomSourceStore.shared.runtime(for: sourceID)
    }

    private enum CheckedStream {
        case stream(AudioSourceStream, reached: Bool, byteCount: Int64?)
        case rejected(String)
    }

    /// Builds a stream from a script's answer, checked against
    /// the file itself (Coda `CustomAudioSource.checked`): the
    /// key is found first, the probe reads decrypted bytes, and
    /// the title carries the estimated bitrate （约）.
    private static func checkedStream(from address: String, pin: CustomSourcePin,
                                      token: String, durationMS: Int) async -> CheckedStream {
        if address.contains("#\(CodaChainEncryptedAudio.qishuiFragmentName)=")
            || address.contains("#cyanic-spade=") {
            return .rejected("返回的是汽水加密流，当前链路不支持")
        }
        guard let url = LXScriptRuntime.url(address), url.host != nil else {
            return .rejected("返回的播放地址无效")
        }
        do {
            let keyed = try await CodaChainEncryptedAudio.keyed(url)
            let found = try await CodaChainAudioQualityCheck.checked(
                url: keyed?.url ?? url, durationMS: durationMS, token: token,
                decryptor: keyed?.decryptor)
            let encryptedExtensions = CodaChainEncryptedAudio.encryptedExtensions
            if found.reached, found.format == nil,
               encryptedExtensions.contains(url.pathExtension.lowercased()) {
                return .rejected("返回的是加密文件（\(url.pathExtension.lowercased())），未能取得解密密钥")
            }
            let tier = found.quality ?? CustomSourcePin.quality(token: token)
            let stream = AudioSourceStream(
                url: keyed?.url ?? url, quality: tier, qualityToken: token,
                bitrate: found.bitrate,
                title: SourceQualityOption.unifiedTitle(
                    quality: tier, provider: pin.platform,
                    bitrate: found.bitrate, estimated: true),
                format: found.format
                    ?? (url.pathExtension.isEmpty ? nil : url.pathExtension),
                expiresAt: CodaChainCustomSourceResults.expiry(
                    of: CodaChainEncryptedAudio.remote(url)),
                pin: pin)
            return .stream(stream, reached: found.reached, byteCount: found.byteCount)
        } catch {
            return .rejected(PlaybackFailure.describe(error))
        }
    }

    /// The LX `musicInfo` for one platform's track (Coda's
    /// explicit fields): core fields always present, platform
    /// handles by catalogue code, the track's native metadata
    /// underneath so scripts reading their own keys keep working.
    nonisolated static func musicInfo(for track: Track, platform: String) -> [String: Any] {
        var info: [String: Any] = [:]
        for (key, value) in track.sourceMetadata { info[key] = value }
        info["name"] = track.name
        info["singer"] = track.artists.map(\.name).joined(separator: "、")
        info["albumName"] = track.album.name
        let seconds = max(0, Int(track.duration.rounded()))
        info["interval"] = String(format: "%02d:%02d", seconds / 60, seconds % 60)
        info["source"] = platform
        info["img"] = ""
        info["albumId"] = ""
        info["types"] = [Any]()
        info["_types"] = [String: Any]()
        info["typeUrl"] = [String: Any]()
        switch platform {
        case "wy":
            info["songmid"] = track.id > 0 ? String(track.id)
                : (track.sourceMetadata["songmid"] ?? "")
        case "tx":
            info["songmid"] = track.sourceMetadata["songmid"] ?? String(track.id)
            if let media = track.sourceMetadata["strMediaMid"], !media.isEmpty {
                info["strMediaMid"] = media
            }
            info["songId"] = track.sourceMetadata["songId"] ?? String(track.id)
        case "kg":
            let hash = (track.sourceMetadata["hash"] ?? "").uppercased()
            info["hash"] = hash
            info["songmid"] = track.sourceMetadata["albumAudioID"] ?? hash
            if let albumAudioID = track.sourceMetadata["albumAudioID"] {
                info["albumAudioID"] = albumAudioID
            }
        case "kw":
            info["songmid"] = track.sourceMetadata["songmid"]
                ?? track.sourceMetadata["copyrightId"] ?? String(track.id)
        default:
            info["songmid"] = track.sourceMetadata["songmid"] ?? String(track.id)
        }
        if let copyright = track.sourceMetadata["copyrightId"] {
            info["copyrightId"] = copyright
        }
        return info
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
            let resolved = try? await CodaChainCustomSourcePriority.$current
                .withValue(.prefetch) {
                    try await CodaChainSourceResolver.shared.resolve(
                        track: next, quality: quality, purpose: .prefetch)
                }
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

    /// Waits for the gate's in-flight pre-resolve instead of
    /// starting a second direct resolve (perf fix 6.1): the
    /// pending answer lands in `preResolved` for the gate's
    /// next question either way. Returns nil when no gate
    /// task is running or it produced nothing.
    func awaitPreResolve(track: Track, quality: AudioQuality) async -> ResolvedSource? {
        let key = preResolveKey(track: track, quality: quality)
        if let resolved = preResolved[key] {
            preResolved[key] = nil
            return resolved
        }
        guard let task = preResolveTasks[key] else { return nil }
        _ = await task.value
        if let resolved = preResolved[key] {
            preResolved[key] = nil
            return resolved
        }
        return nil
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
