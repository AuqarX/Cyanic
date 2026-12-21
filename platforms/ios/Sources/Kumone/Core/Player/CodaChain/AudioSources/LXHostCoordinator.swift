#if os(iOS)
import Foundation

// LX 解析编排层：Coda 0.1.7 `CustomAudioSource` 的移植件，接在
// Cyanic 的播放链上。脚本与运行时由 `CodaChainCustomSourceStore`
// 持有；本层做候选构造与打分、逐档竞速、单次提问与结果记录、
// `musicInfo` 构造、文件探针定档，以及 Cyanic 的歌词取词与
// AutoMix 交接门控（后两者是 Cyanic 胶水，不改变解析行为）。
//
// - 每个启用脚本在每个可供歌 ID 的平台上是一个竞速条目：曲目
//   本平台用自有 ID，其余平台用搜索找到的 ID（`musicInfo`）。
// - 条目按目标档位逐轮提问（`QualityRace`）：每轮问所有能供该
//   档的条目，已知答案复用（`CodaChainCustomSourceResults`），
//   统计决定提问顺序与永不供档的跳过
//   （`CodaChainCustomSourceStats`）。
// - 一次提问发出后即使调用方取消也跑完并记录（服务已计数）；
//   只有真实答案进结果与统计。

@MainActor
final class LXHostCoordinator {
    static let shared = LXHostCoordinator()

    /// Recent custom-resolve durations (seconds) for the P95 budget.
    private var resolveSamples: [TimeInterval] = []

    /// 预取失败冷却（build-164）：同一曲目同一档位在预取/
    /// 后台优先级下连续失败时，按 10→20→40→80→120 秒递增
    /// 冷却，冷却内直接返回缓存失败不再问脚本；用户主动
    /// 解析（.user）不受冷却限制，成功即清零。
    private var prefetchFailures: [String: (at: Date, attempts: Int, reason: String)] = [:]
    /// In-flight / finished pre-resolves by `playbackKey|quality`.
    private var preResolveTasks: [String: Task<ResolvedSource?, Never>] = [:]
    private var preResolved: [String: ResolvedSource] = [:]
    /// 预解析保留顺序（内存治理 fix166）：预解析只
    /// 服务下一首交接，保留最近 4 个键（跳歌/换档
    /// 产生的旧键及时淘汰），不再无上限累积。
    private var preResolvedOrder: [String] = []
    /// fix227 item 1: pre-resolve keys whose metered
    /// stop was already counted, so the gate ticking
    /// every clock beat counts once per track. A key
    /// leaves the set when its pre-resolve lands.
    private var meteredCountedKeys: Set<String> = []

    private init() {}

    // MARK: - Host lifecycle

    /// Loads every enabled script's host in the store, as the
    /// settings page does. Safe to call repeatedly; loaded
    /// scripts are left alone.
    func warmUp() {
        Task { @MainActor in
            await CodaChainCustomSourceStore.shared.loadEnabled()
        }
    }

    // MARK: - Entries

    /// One script on one platform. It answers in every round its tiers reach.
    struct Entry: Sendable {
        let script: String
        let scriptID: String
        let platform: String
        var label: String { "\(script)/\(platform)" }
    }

    /// Platforms a script declares and CodaChain can find the
    /// song on, the track's own first (Coda
    /// `CustomAudioSource.platforms`).
    nonisolated static func platforms(for originCode: String, declared: LXScriptRuntime.Capabilities) -> [String] {
        let own: String? = LXQualityToken.searchablePlatforms.contains(originCode) ? originCode : nil
        let order = (own.map { [$0] } ?? []) + LXQualityToken.searchablePlatforms.filter { $0 != own }
        return order.filter { declared[$0] != nil }
    }

    /// Every enabled script on every platform CodaChain can find
    /// the song on, each a separate entry, most likely first: an
    /// address already known that serves the tier, the one the
    /// song last played from, the track's own platform, then
    /// each platform by how often the script found songs there
    /// (Coda `CustomAudioSource.entries`).
    nonisolated static func entries(_ query: AudioSourceQuery, quality: AudioQuality, spatial: Bool = false,
                                    store: CodaChainCustomSourceStore = .shared) async -> [Entry] {
        let goal = QualityRace.Goal(wanted: quality, spatial: spatial)
        let ranked: [(entry: Entry, score: Double)] = await MainActor.run {
            let results = CodaChainCustomSourceResults.shared
            let stats = CodaChainCustomSourceStats.shared
            let last = results.lastChosen(query)
            let everyPlatform = Dictionary(uniqueKeysWithValues: LXQualityToken.searchablePlatforms.map { ($0, [String]()) })
            return store.enabledSources.flatMap { script in
            // Platforms the script declared last time it loaded, or every one before that.
            let declared = script.capabilities ?? everyPlatform
            return platforms(for: query.originCode, declared: declared).map { platform in
                var score = stats.successRate(script.id, platform: platform) * 10
                if platform == platforms(for: query.originCode, declared: everyPlatform).first { score += 20 }
                if last?.sourceID == script.id, last?.platform == platform { score += 50 }
                let known = LXQualityToken.tokenOrder.compactMap { token -> AudioSourceStream? in
                    let pin = CustomSourcePin(sourceID: script.id, sourceName: script.name, platform: platform, token: token)
                    return results.found(query, pin)?.stream
                }
                // A stream that has to be downloaded whole before playing ranks behind an immediate one.
                if known.contains(where: { goal.meets($0.quality) && !Self.requiresWholeFileDecryption($0.url) }) {
                    score += 100
                } else if !known.isEmpty {
                    score += 30
                }
                return (Entry(script: script.name, scriptID: script.id, platform: platform), score)
            }
            }
        }
        // Stable: equal scores keep the list order.
        return ranked.enumerated()
            .sorted { $0.element.score != $1.element.score ? $0.element.score > $1.element.score : $0.offset < $1.offset }
            .map(\.element.entry)
    }

    /// Whether playing this address requires downloading and
    /// decrypting the whole file upfront: never — QMC and
    /// fast-start Qishui decrypt on the fly in the engine
    /// (Coda `ContentDecryption.requiresWholeFileDecryption`),
    /// so an encrypted answer is not a slow source.
    private nonisolated static func requiresWholeFileDecryption(_ url: URL) -> Bool {
        CodaChainEncryptedAudio.requiresWholeFileDecryption(url)
    }

    /// The round a token is asked in, higher first: a spatial mix
    /// (when wanted), the effect version (when wanted), then each
    /// tier down the ladder. Tokens of one tier (hires and
    /// flac24bit) share a round.
    nonisolated static func round(of token: String) -> Int {
        guard let named = LXQualityToken.named(token) else { return 0 }
        switch named.kind {
        case .spatial: return 100
        case .effect: return 90
        case .ladder: return AudioSourceTiers.rank(named.tier) * 10
        }
    }

    // MARK: - Resolve

    /// What went wrong, per script: the first platform tried is
    /// the track's own (or the closest to it), so its answer
    /// says the most (Coda `CustomAudioSource.Failure`).
    struct Failure: LocalizedError {
        var reasons: [(script: String, reason: String)]
        var errorDescription: String? {
            reasons.prefix(3).map { "「\($0.script)」\($0.reason)" }.joined(separator: "；")
        }
    }

    /// What one entry has learned so far in one resolve. Its
    /// rounds run one after another, never at once. Every
    /// mutable field is lock-guarded (build-165 crash fix):
    /// answers write from race child tasks on the global
    /// executor while the coordinator reads between rounds,
    /// and build-164 left a torn-field deinit signature —
    /// an `Error` existential or the `unchecked` tuple
    /// written on one thread and released on another must
    /// never tear.
    private final class EntryState: @unchecked Sendable {
        let entry: Entry
        private let lock = NSLock()
        private var _runtime: LXScriptRuntime?
        /// The tokens to ask, from the wanted tier down.
        private var _tokens: [String] = []
        private var _info: [String: Any]?
        private var _firstError: Error?
        /// An address the server did not answer the check for,
        /// used only when no tier could be checked.
        private var _unchecked: (AudioSourceStream, String)?
        /// The entry will not answer at any lower tier.
        private var _done = false

        init(_ entry: Entry) { self.entry = entry }

        var runtime: LXScriptRuntime? {
            get { lock.lock(); defer { lock.unlock() }; return _runtime }
            set { lock.lock(); _runtime = newValue; lock.unlock() }
        }

        var tokens: [String] {
            get { lock.lock(); defer { lock.unlock() }; return _tokens }
            set { lock.lock(); _tokens = newValue; lock.unlock() }
        }

        var info: [String: Any]? {
            get { lock.lock(); defer { lock.unlock() }; return _info }
            set { lock.lock(); _info = newValue; lock.unlock() }
        }

        var firstError: Error? {
            get { lock.lock(); defer { lock.unlock() }; return _firstError }
            set { lock.lock(); _firstError = newValue; lock.unlock() }
        }

        /// Records the first failure only; later ones never
        /// replace it (atomic read-modify-write).
        func noteError(_ error: Error) {
            lock.lock()
            if _firstError == nil { _firstError = error }
            lock.unlock()
        }

        var unchecked: (AudioSourceStream, String)? {
            get { lock.lock(); defer { lock.unlock() }; return _unchecked }
            set { lock.lock(); _unchecked = newValue; lock.unlock() }
        }

        /// Keeps the first unchecked address only.
        func noteUnchecked(_ stream: AudioSourceStream, token: String) {
            lock.lock()
            if _unchecked == nil { _unchecked = (stream, token) }
            lock.unlock()
        }

        var done: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _done }
            set { lock.lock(); _done = newValue; lock.unlock() }
        }

        var reason: String? {
            firstError.map { "\(CustomSourcePin.platformName(entry.platform)) \(PlaybackFailure.describe($0))" }
        }

        /// Whether a round below `round` still has a tier to ask.
        func asks(below round: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return !_done && _tokens.contains { LXHostCoordinator.round(of: $0) < round }
        }
    }

    /// A tier at a time, from the wanted one down: every script
    /// on every platform that offers the tier is asked for it at
    /// once. The first stream serving the expected tier wins;
    /// failing that, the best of the round, and the next round
    /// goes on only while a lower tier could still beat what
    /// was found. Playback asks a whole round at once; prefetch
    /// and background work start its entries a few at a time
    /// (`CodaChainCustomSourcePriority.staging`).
    ///
    /// - Parameter deadline: the deadline of the race this one
    ///   runs inside; this race ends a little before it, so its
    ///   best answer counts there.
    func customResolve(query: AudioSourceQuery, goal: QualityRace.Goal,
                       within deadline: QualityRace.Deadline?,
                       priority: CodaChainCustomSourcePriority = .user) async throws -> AudioSourceStream? {
        let started = Date()
        defer { recordSample(Date().timeIntervalSince(started)) }
        let failureKey = "\(query.playbackKey)|\(AudioSourceTiers.rank(goal.wanted))"
        if priority != .user, let cached = prefetchFailures[failureKey] {
            let cooldown = min(30.0, 5.0 * pow(2.0, Double(min(cached.attempts - 1, 4))))
            if Date().timeIntervalSince(cached.at) < cooldown {
                throw CodaChainResolveError.allSourcesFailed([
                    .init(source: .custom, kind: .noStream,
                          reason: cached.reason.isEmpty ? "脚本未返回任何档位结果（预取冷却）" : cached.reason),
                ])
            }
        }
        let store = CodaChainCustomSourceStore.shared
        let entries = await Self.entries(query, quality: goal.wanted, spatial: goal.spatial, store: store)
        guard !entries.isEmpty else { return nil }
        let states = entries.map(EntryState.init)
        await Self.prepare(states, goal: goal, store: store)
        try Task.checkCancellation()
        let staging = priority == .user ? (initial: Int.max, hedge: TimeInterval?.none) : priority.staging
        let raceDeadline = QualityRace.Deadline(
            after: goal.spatial ? min(QualityRace.window, QualityRace.spatialWindow) : QualityRace.window,
            within: deadline)
        let rounds = Set(states.filter { !$0.done }.flatMap { $0.tokens.map(Self.round) }).sorted(by: >)
        var best: (stream: AudioSourceStream, score: Int)?
        // Prefetch and background resolves (next-track
        // preparation) skip the rounds and go straight to
        // the ladder probe below: it verifies each tier's
        // real address and locks the highest playable one,
        // so the transition starts on the prepared result
        // instead of re-racing at the seam (fix166b).
        if priority == .user {
        for (index, round) in rounds.enumerated() {
            let active = states.filter { state in !state.done && state.tokens.contains { Self.round(of: $0) == round } }
            guard !active.isEmpty else { continue }
            let runs: [@Sendable () async -> QualityRace.Answer<AudioSourceStream>] = active.map { state in
                { await Self.answer(state, round: round, query: query, priority: priority, store: store) }
            }
            // At the master stop (fix166): an answer below
            // the master tier does not win the round at
            // once — the round's other entries get the floor
            // grace to serve the master tier, so automatic
            // playback lands on the custom sources' highest
            // playable tier without a manual panel pick.
            let (winner, answers) = await QualityRace.run(
                runs, goal: goal, deadline: raceDeadline,
                initial: staging.initial, hedge: staging.hedge,
                isSlow: { Self.requiresWholeFileDecryption($0.url) },
                winRankFloor: goal.wanted == .master
                    ? AudioSourceTiers.fineRank(.master) : nil)
            try Task.checkCancellation()
            if let winner, case .found(let stream, let served)? = answers[winner] {
                let slow = Self.requiresWholeFileDecryption(stream.url)
                let score = Self.score(served, slow: slow, goal: goal)
                if best == nil || score > best!.score { best = (stream, score) }
                if goal.meets(served), !slow { break }
            }
            guard let found = best else { continue }
            // Past the window what was found plays, and a lower
            // round cannot beat a tier at or above its own.
            if goal.meets(found.stream.quality) || ContinuousClock.now >= raceDeadline.instant { break }
            let next = rounds.dropFirst(index + 1).first { next in
                states.contains { state in !state.done && state.tokens.contains { Self.round(of: $0) == next } }
            }
            guard let next else { break }
            if (found.stream.quality.map { AudioSourceTiers.rank($0) * 10 } ?? -1) >= next { break }
        }
        }
        if best == nil {
            // The rounds produced nothing. When no entry
            // recorded a real refusal either, the rounds
            // never actually asked the script (the build-165
            // instant-failure signature: 0.0s, unnamed) —
            // say so in the log, then probe the ladder
            // pin by pin, the path the panel pick uses.
            if priority == .user, states.allSatisfy({ $0.firstError == nil }) {
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "音源解析",
                    message: "竞速轮次未实际提问，转阶梯预解析",
                    detail: "《\(query.track.name)》条目 \(states.count) 个，已停 \(states.filter { $0.done }.count) 个，档位表 \(states.map { "\($0.entry.platform):\($0.tokens.count)" }.joined(separator: "、"))",
                    runCategory: .source)
            }
            if let probed = await ladderProbe(
                query: query, goal: goal, states: states,
                deadline: deadline ?? raceDeadline, priority: priority) {
                let slow = Self.requiresWholeFileDecryption(probed.url)
                best = (probed, Self.score(probed.quality, slow: slow, goal: goal))
            }
            try Task.checkCancellation()
        }
        if let stream = best?.stream {
            prefetchFailures[failureKey] = nil
            if let pin = stream.pin { CodaChainCustomSourceResults.shared.choose(query, pin) }
            return stream
        }
        let failure = Self.failure(states)
        DiagnosticLogStore.shared.append(
            level: .warning, category: "音源解析",
            message: "自定义源解析失败",
            detail: "《\(query.track.name)》条目 \(states.count) 个，耗时 \(String(format: "%.1f", Date().timeIntervalSince(started)))s：\(failure.errorDescription ?? "")", runCategory: .source)
        var reason = failure.errorDescription ?? ""
        if reason.isEmpty {
            // No entry named a refusal: carry the per-entry
            // state summary instead of a generic no-address
            // line (fix168), and do not bench the song in
            // the prefetch cooldown for an unnamed
            // transient.
            let summary = states.map { state in
                state.reason ?? "\(CustomSourcePin.platformName(state.entry.platform)) 未提问"
            }.joined(separator: "；")
            reason = summary.isEmpty ? "脚本未返回任何档位结果" : summary
        }
        if priority != .user, failure.errorDescription?.isEmpty == false {
            let attempts = (prefetchFailures[failureKey]?.attempts ?? 0) + 1
            prefetchFailures[failureKey] = (Date(), attempts, reason)
            // 失败冷却表封顶（内存治理 fix166）：超
            // 96 条按时间淘汰最旧，冷却语义不变。
            if prefetchFailures.count > 96 {
                let oldest = prefetchFailures.sorted { $0.value.at < $1.value.at }
                for entry in oldest.prefix(prefetchFailures.count - 96) {
                    prefetchFailures[entry.key] = nil
                }
            }
        }
        throw CodaChainResolveError.allSourcesFailed([
            .init(source: .custom, kind: .noStream,
                  reason: reason.isEmpty ? "脚本未返回任何档位结果" : reason),
        ])
    }

    /// The quality ladder, probed pin by pin from the top
    /// tier down (fix166b): every ask is a real request
    /// whose address is format- and reachability-checked
    /// by `ask`, so the locked tier is the highest one
    /// this source can actually serve for this song, not
    /// merely the highest it declares. Next-track
    /// preparation runs this directly; a user tap runs it
    /// when the rounds produced nothing. Pins the rounds
    /// just asked and failed are not asked again — their
    /// recorded reason is carried into the failure detail
    /// instead, so a genuine no-copy still fails fast and
    /// named. The first verified answer meeting the goal
    /// wins at once; below-goal verified answers are kept
    /// while higher rounds on other entries are probed.
    private func ladderProbe(query: AudioSourceQuery, goal: QualityRace.Goal,
                             states: [EntryState], deadline: QualityRace.Deadline,
                             priority: CodaChainCustomSourcePriority) async -> AudioSourceStream? {
        // Pins are built from each script's live capabilities
        // (fix168), not from prepare's tokens: on build-166
        // prepare left every entry unarmed and done, the old
        // `where !state.done` gate then skipped the whole
        // ladder, and no 选档行 ever reached the log. Loading
        // here is the same bounded retry prepare uses, and
        // askPin loads on its own path too, so a transient
        // prepare failure no longer decides the outcome.
        let store = CodaChainCustomSourceStore.shared
        var pinsByRound: [Int: [(pin: CustomSourcePin, state: EntryState)]] = [:]
        var attemptedScripts: Set<String> = []
        var capabilitiesByScript: [String: LXScriptRuntime.Capabilities] = [:]
        for state in states {
            // The build phase honors the same deadline as
            // the probe phase: script loads must not eat
            // the whole preparation budget before a single
            // pin is asked (fix168 review).
            guard ContinuousClock.now < deadline.instant, !Task.isCancelled else { break }
            let scriptID = state.entry.scriptID
            if !attemptedScripts.contains(scriptID) {
                attemptedScripts.insert(scriptID)
                switch await Self.loadRuntimeWithRetry(scriptID, store: store) {
                case .success(let (runtime, capabilities)):
                    capabilitiesByScript[scriptID] = capabilities
                    for peer in states where peer.entry.scriptID == scriptID {
                        if peer.runtime == nil { peer.runtime = runtime }
                    }
                case .failure(let error):
                    for peer in states where peer.entry.scriptID == scriptID {
                        peer.noteError(error)
                    }
                }
            }
            guard let declared = capabilitiesByScript[scriptID]?[state.entry.platform] else {
                if capabilitiesByScript[scriptID] != nil {
                    state.noteError(AudioSourceMiss.noStream("不支持\(CustomSourcePin.platformName(state.entry.platform))"))
                }
                continue
            }
            let tokens = LXQualityToken.tokens(for: goal.wanted, declared: declared, spatial: goal.spatial)
            if state.tokens.isEmpty { state.tokens = tokens }
            for token in tokens {
                let pin = CustomSourcePin(
                    sourceID: scriptID, sourceName: state.entry.script,
                    platform: state.entry.platform, token: token)
                pinsByRound[Self.round(of: token), default: []].append((pin: pin, state: state))
            }
        }
        let rounds = pinsByRound.keys.sorted(by: >)
        var best: (stream: AudioSourceStream, rank: Int)?
        func consider(_ stream: AudioSourceStream, pin: CustomSourcePin) -> Bool {
            var stream = stream
            stream.pin = pin
            let rank = stream.quality.map(AudioSourceTiers.fineRank) ?? -1
            if best == nil || rank > best!.rank { best = (stream, rank) }
            return goal.meets(stream.quality)
        }
        // Platform song matches resolve once, in parallel
        // (fix170): every pin of a platform reuses the
        // same musicInfo instead of re-running the
        // platform search per pin — the serial ladder
        // paid that search once per tier. A platform
        // whose match lookup throws is left unprecomputed
        // and its pins fall back to the self-contained
        // askPin path, which reports the failure itself.
        let ladderPlatforms = Array(Set(pinsByRound.values.flatMap { $0.map(\.pin.platform) }))
        var infoByPlatform: [String: [String: Any]] = [:]
        var notFoundPlatforms: Set<String> = []
        // 预计算受 deadline 约束（fix170 复核）：已过
        // deadline 直接跳过预计算进轮内守卫；收集
        // 途中过线取消剩余平台任务，不让最慢平台的
        // 搜索 gate 住首个 pin ask。
        if ContinuousClock.now < deadline.instant {
            await withTaskGroup(of: (String, [String: Any]?, Bool).self) { group in
                for platform in ladderPlatforms {
                    group.addTask {
                        do {
                            let info = try await Self.musicInfo(platform: platform, query: query)
                            return (platform, info, info == nil)
                        } catch {
                            return (platform, nil, false)
                        }
                    }
                }
                for await (platform, info, isNotFound) in group {
                    if let info { infoByPlatform[platform] = info }
                    else if isNotFound { notFoundPlatforms.insert(platform) }
                    if ContinuousClock.now >= deadline.instant {
                        group.cancelAll()
                    }
                }
            }
        }
        func askLadderPin(_ pin: CustomSourcePin) async -> PinAskResult {
            if let info = infoByPlatform[pin.platform] {
                return await askPinWithInfo(query: query, pin: pin, info: info)
            }
            if notFoundPlatforms.contains(pin.platform) {
                return await askPinWithInfo(query: query, pin: pin, info: nil)
            }
            return await askPin(query: query, pin: pin)
        }
        for round in rounds {
            let roundPins = (pinsByRound[round] ?? []).filter { !$0.state.done }
            var pending: [(pin: CustomSourcePin, state: EntryState)] = []
            for (pin, state) in roundPins {
                guard ContinuousClock.now < deadline.instant, !Task.isCancelled else {
                    if let best {
                        logLadder(query: query, stream: best.stream, priority: priority)
                    } else {
                        logLadderMiss(query: query, states: states, priority: priority)
                    }
                    return best?.stream
                }
                if let known = CodaChainCustomSourceResults.shared.outcome(
                    query, pin, failureMaxAge: priority == .user ? 30 : .infinity) {
                    switch known {
                    case .found(let result):
                        if consider(result.stream, pin: pin) {
                            logLadder(query: query, stream: best!.stream, priority: priority)
                            return best!.stream
                        }
                        continue
                    case .failed(let reason):
                        state.noteError(AudioSourceMiss.noStream(reason))
                        continue
                    }
                }
                pending.append((pin: pin, state: state))
            }
            // Round pins ask concurrently (fix170, capped
            // at 4 so probe buffers cannot stack up):
            // JS calls still serialize on the runtime
            // queue, but platform searches and address
            // probes overlap instead of queuing tier by
            // tier. Results are considered in the round's
            // original pin order, so the locked tier is
            // the same one the serial ladder would lock;
            // the round barrier stays — a lower round is
            // probed only after this one fully resolves.
            var pendingIndex = 0
            while pendingIndex < pending.count {
                guard ContinuousClock.now < deadline.instant, !Task.isCancelled else {
                    if let best {
                        logLadder(query: query, stream: best.stream, priority: priority)
                    } else {
                        logLadderMiss(query: query, states: states, priority: priority)
                    }
                    return best?.stream
                }
                let chunk = Array(pending[pendingIndex..<min(pendingIndex + 4, pending.count)])
                let chunkResults = await withTaskGroup(
                    of: (Int, PinAskResult).self, returning: [Int: PinAskResult].self
                ) { group in
                    for (chunkIndex, item) in chunk.enumerated() {
                        group.addTask {
                            (chunkIndex, await askLadderPin(item.pin))
                        }
                    }
                    var collected: [Int: PinAskResult] = [:]
                    for await (chunkIndex, result) in group {
                        collected[chunkIndex] = result
                    }
                    return collected
                }
                for (chunkIndex, item) in chunk.enumerated() {
                    guard let result = chunkResults[chunkIndex] else { continue }
                    switch result {
                    case .found(let found):
                        if consider(found.stream, pin: item.pin) {
                            logLadder(query: query, stream: best!.stream, priority: priority)
                            return best!.stream
                        }
                    case .notFound:
                        item.state.noteError(AudioSourceMiss.noStream("未在该平台找到这首歌"))
                        item.state.done = true
                    case .failed(let reason, _):
                        item.state.noteError(AudioSourceMiss.noStream(reason))
                    case .cancelled:
                        if let best {
                            logLadder(query: query, stream: best.stream, priority: priority)
                        } else {
                            logLadderMiss(query: query, states: states, priority: priority)
                        }
                        return best?.stream
                    }
                }
                pendingIndex += chunk.count
            }
            if let best, goal.meets(best.stream.quality) { break }
        }
        if let best {
            logLadder(query: query, stream: best.stream, priority: priority)
        } else {
            logLadderMiss(query: query, states: states, priority: priority)
        }
        return best?.stream
    }

    /// The ladder locked nothing: leave the per-entry
    /// reasons in the log so the failure names its tier
    /// and cause, on every exit path (fix168).
    private func logLadderMiss(query: AudioSourceQuery, states: [EntryState],
                               priority: CodaChainCustomSourcePriority) {
        let reasons = states.map { state in
            state.reason ?? "\(CustomSourcePin.platformName(state.entry.platform)) 未提问"
        }.joined(separator: "；")
        DiagnosticLogStore.shared.append(
            level: .warning, category: "音源解析",
            message: priority == .user ? "阶梯选档无结果" : "预备选档无结果",
            detail: "《\(query.track.name)》\(reasons)",
            runCategory: .source)
    }

    /// One line per locked ladder result: which source,
    /// platform and tier the preparation settled on, and
    /// that its address passed the check.
    private func logLadder(query: AudioSourceQuery, stream: AudioSourceStream,
                           priority: CodaChainCustomSourcePriority) {
        let pin = stream.pin
        let served = stream.quality.map { String(describing: $0) } ?? "未测出"
        DiagnosticLogStore.shared.append(
            level: .info, category: "音源解析",
            message: priority == .user ? "阶梯选档" : "预备选档",
            detail: "《\(query.track.name)》custom \(pin?.sourceName ?? "?")/\(pin?.platform ?? "?") \(pin?.token ?? "?") → \(served)，地址校验\(stream.quality == nil ? "未确认（兜底）" : "通过")",
            runCategory: .source)
    }

    /// How an answer ranks against the other rounds': meeting
    /// the goal, then the tier, then the tier served; a quick
    /// one above a slow one.
    private nonisolated static func score(_ served: AudioQuality?, slow: Bool, goal: QualityRace.Goal) -> Int {
        var score = goal.meets(served) ? 200 : goal.meetsTier(served) ? 100 : (served.map(AudioSourceTiers.rank) ?? -1) * 2
        if !slow { score += 1 }
        return score
    }

    /// Loads every script and works out the tiers each entry
    /// asks; a platform a script does not serve answers no
    /// round. Loads run one script at a time with a bounded
    /// retry (fix168): on build-166 every entry of the
    /// resident script reported a runtime-not-ready reason
    /// long after the host-ready line had landed, and no entry
    /// ever reached the script. The parallel task-group load
    /// could hand this function no result for a script at
    /// all; a sequential load cannot lose a result that
    /// way — each script ends armed, or failed with the
    /// store's own named reason. A load failure no longer
    /// marks the entry done: the ladder probe loads on
    /// demand, so a transient failure here must not bar
    /// the entry from it.
    private nonisolated static func prepare(_ states: [EntryState], goal: QualityRace.Goal,
                                store: CodaChainCustomSourceStore) async {
        let scripts = Array(Set(states.map(\.entry.scriptID)))
        var loaded: [String: Result<(LXScriptRuntime, LXScriptRuntime.Capabilities), Error>] = [:]
        for id in scripts {
            loaded[id] = await loadRuntimeWithRetry(id, store: store)
        }
        for state in states {
            switch loaded[state.entry.scriptID] {
            case .success(let (runtime, capabilities))?:
                guard let declared = capabilities[state.entry.platform] else {
                    state.firstError = AudioSourceMiss.noStream("不支持\(CustomSourcePin.platformName(state.entry.platform))")
                    state.done = true
                    continue
                }
                state.runtime = runtime
                state.tokens = LXQualityToken.tokens(for: goal.wanted, declared: declared, spatial: goal.spatial)
            case .failure(let error)?:
                state.firstError = error
            case nil:
                state.firstError = AudioSourceMiss.noStream("音源脚本加载结果丢失")
            }
        }
    }

    /// One script's runtime, with bounded retries: a plain
    /// load, then a forced reload that drops the resident
    /// runtime and loads afresh, so a runtime lost to a
    /// memory reclaim or a replaced in-flight load is
    /// rebuilt instead of reported as never ready (fix168).
    /// The wait is bounded — at most three attempts with a
    /// short backoff — never an instant refusal.
    private nonisolated static func loadRuntimeWithRetry(_ id: String, store: CodaChainCustomSourceStore) async -> Result<(LXScriptRuntime, LXScriptRuntime.Capabilities), Error> {
        var lastError: Error = LXScriptRuntime.RuntimeError.notLoaded
        for attempt in 0..<3 {
            // Cancellation ends the retry at once: a resolve
            // the race already abandoned must not keep
            // loading scripts behind it (fix168 review).
            if Task.isCancelled { return .failure(CancellationError()) }
            do {
                return .success(try await store.runtime(for: id))
            } catch is CancellationError {
                return .failure(CancellationError())
            } catch {
                lastError = error
            }
            if attempt == 1 {
                do {
                    return .success(try await store.reloadRuntime(for: id))
                } catch is CancellationError {
                    return .failure(CancellationError())
                } catch {
                    lastError = error
                }
            }
            if attempt < 2 {
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        return .failure(lastError)
    }

    /// One entry's answer in one round: the first of its tokens
    /// of that round that serves. A tier already answered is
    /// taken from `CodaChainCustomSourceResults` without a
    /// request; a tier the script never serves is passed over; a
    /// script that times out or has no copy of the song answers
    /// no lower round. An address whose server did not answer
    /// the check is kept for the entry's last round.
    private nonisolated static func answer(_ state: EntryState, round: Int,
                               query: AudioSourceQuery,
                               priority: CodaChainCustomSourcePriority,
                               store: CodaChainCustomSourceStore) async -> QualityRace.Answer<AudioSourceStream> {
        let entry = state.entry
        let script = (id: entry.scriptID, name: entry.script)
        let platform = entry.platform
        func found(_ stream: AudioSourceStream, _ token: String) -> QualityRace.Answer<AudioSourceStream> {
            var stream = stream
            stream.pin = CustomSourcePin(sourceID: script.id, sourceName: script.name, platform: platform, token: token)
            return .found(stream, stream.quality)
        }
        for token in state.tokens where Self.round(of: token) == round {
            guard !Task.isCancelled, !state.done else { break }
            let pin = CustomSourcePin(sourceID: script.id, sourceName: script.name, platform: platform, token: token)
            let (known, failedPlaying, neverServes) = await MainActor.run {
                (CodaChainCustomSourceResults.shared.outcome(
                    query, pin,
                    failureMaxAge: priority == .user ? 30 : .infinity),
                 CodaChainCustomSourceResults.shared.hasFailedPlaying(query, pin),
                 CodaChainCustomSourceStats.shared.neverServes(script.id, platform: platform, token: token))
            }
            if failedPlaying {
                state.noteError(AudioSourceMiss.noStream("该音质刚才无法播放"))
                continue
            }
            switch known {
            case .found(let result)?:
                if result.stream.quality != nil { return found(result.stream, token) }
                state.noteUnchecked(result.stream, token: token)
                state.noteError(AudioSourceMiss.noStream("播放地址无法连接"))
                continue
            case .failed(let reason)?:
                state.noteError(AudioSourceMiss.noStream(reason))
                continue
            case nil:
                break
            }
            // fix227 item 4: a tier the script never
            // serves (0 successes, 3+ misses inside
            // 24 h) is not asked again today — the
            // last tier included; asking it anyway
            // only spends a request the day's record
            // already answered.
            if neverServes {
                state.noteError(AudioSourceMiss.noStream("该音质从未供档，当日停问"))
                continue
            }
            do {
                var info = state.info
                if info == nil {
                    guard let fetched = try await musicInfo(platform: platform, query: query) else {
                        throw AudioSourceMiss.noMatch
                    }
                    state.info = fetched
                    info = fetched
                }
                var runtime = state.runtime
                if runtime == nil {
                    // Prepare could not arm this entry; load
                    // on demand with the same bounded retry
                    // instead of refusing the round outright
                    // (fix168).
                    switch await loadRuntimeWithRetry(script.id, store: store) {
                    case .success(let (loadedRuntime, _)):
                        state.runtime = loadedRuntime
                        runtime = loadedRuntime
                    case .failure(let error):
                        state.noteError(error)
                    }
                }
                guard let runtime, let info else { break }
                let result = try await ask(pin, info: info, runtime: runtime, query: query).stream
                // The server did not answer the check: a lower tier may.
                if result.quality == nil {
                    state.noteUnchecked(result, token: token)
                    state.noteError(AudioSourceMiss.noStream("播放地址无法连接"))
                    continue
                }
                return found(result, token)
            } catch is CancellationError {
                return .failed(PlaybackFailure.describe(CancellationError()), nil)
            } catch {
                state.noteError(error)
                // No copy of the song on this platform, or a
                // server that does not answer: no lower tier
                // will do better.
                if (error as? AudioSourceMiss) == .noMatch { state.done = true }
                if case LXScriptRuntime.RuntimeError.requestTimedOut = error { state.done = true }
            }
        }
        if !state.asks(below: round), let unchecked = state.unchecked { return found(unchecked.0, unchecked.1) }
        return .failed(state.reason ?? AudioSourceMiss.noMatch.localizedDescription, nil)
    }

    /// What went wrong, per script, in list order: unsupported
    /// platforms left out unless nothing else failed.
    private nonisolated static func failure(_ states: [EntryState]) -> Failure {
        let all = states.compactMap { state in state.reason.map { (script: state.entry.script, reason: $0) } }
        let meaningful = all.filter { !$0.reason.contains("不支持") }
        return Failure(reasons: meaningful.isEmpty ? all : meaningful)
    }

    // MARK: - One request

    /// Asks one script for one platform and tier and reads the
    /// first bytes of the address. The answer is recorded in
    /// `CodaChainCustomSourceResults` for every later reader; a
    /// request already sent still finishes and is recorded when
    /// the caller stops waiting, since the service counted it
    /// either way.
    nonisolated static func ask(_ pin: CustomSourcePin, info: [String: Any], runtime: LXScriptRuntime,
                    query: AudioSourceQuery) async throws -> CodaChainCustomSourceResults.Found {
        let durationMS = query.durationMS
        let request = Task<CodaChainCustomSourceResults.Found, Error> {
            let clock = ContinuousClock()
            let start = clock.now
            do {
                let address = try await runtime.musicURL(platform: pin.platform, quality: pin.token, musicInfo: info)
                var found = try await checked(address, durationMS: durationMS, pin: pin)
                let elapsed = (clock.now - start).components
                found.elapsed = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                let answer = found
                await MainActor.run {
                    CodaChainCustomSourceResults.shared.record(query, pin, .found(answer))
                    CodaChainCustomSourceStats.shared.note(pin.sourceID, platform: pin.platform, token: pin.token,
                                                           found: answer.stream.quality == nil ? nil : true)
                }
                return answer
            } catch {
                // Name the refusal with its platform and tier
                // (fix168): a script error used to surface as
                // the bare "音源没有返回有效地址", which
                // hid which tier refused and what the script
                // actually said.
                let platformName = CustomSourcePin.platformName(pin.platform)
                let named: Error
                if case LXScriptRuntime.RuntimeError.script(let message) = error {
                    let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
                    named = AudioSourceMiss.noStream(
                        detail.isEmpty
                            ? "脚本未返回地址（\(platformName) \(pin.token) 档无结果）"
                            : "脚本报错：\(detail)（\(platformName) \(pin.token)）")
                } else {
                    named = error
                }
                let reason = PlaybackFailure.describe(named)
                await MainActor.run {
                    guard !(error is CancellationError) else { return }
                    CodaChainCustomSourceResults.shared.record(query, pin, .failed(reason))
                    CodaChainCustomSourceStats.shared.note(pin.sourceID, platform: pin.platform, token: pin.token, found: false)
                }
                throw named
            }
        }
        return try await waitDetached(request)
    }

    /// The task's value, or `CancellationError` as soon as the
    /// caller is cancelled, leaving the task to finish on its own.
    ///
    /// fix223 item X6: the wait also carries a hard
    /// timeout. The script runtime bounds its own calls,
    /// but a task that never finishes (a hung script
    /// bridge, a probe stuck past its own deadlines)
    /// would otherwise hold this continuation — and the
    /// race slot behind it — forever. On timeout the
    /// gate finishes with a transport timeout (the
    /// detached task still completes and records its
    /// answer through its own path); `finish` is
    /// first-wins, so a late completion cannot
    /// double-resume.
    private nonisolated static func waitDetached<T: Sendable>(_ task: Task<T, Error>) async throws -> T {
        let gate = DetachedWait<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.start(continuation)
                Task {
                    do { gate.finish(.success(try await task.value)) } catch { gate.finish(.failure(error)) }
                }
                Task {
                    try? await Task.sleep(for: .seconds(90))
                    gate.finish(.failure(URLError(.timedOut)))
                }
            }
        } onCancel: {
            gate.finish(.failure(CancellationError()))
        }
    }

    private final class DetachedWait<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var result: Result<T, Error>?

        func start(_ continuation: CheckedContinuation<T, Error>) {
            lock.lock()
            if let result { lock.unlock(); continuation.resume(with: result); return }
            self.continuation = continuation
            lock.unlock()
        }

        func finish(_ value: Result<T, Error>) {
            lock.lock()
            guard result == nil else { lock.unlock(); return }
            result = value
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(with: value)
        }
    }

    /// Reads the first bytes of the address to learn its tier,
    /// format and size, and drops previews (Coda
    /// `CustomAudioSource.checked`, over the shared probe). A
    /// probe that cannot connect returns no tier; the caller
    /// tries a lower tier before falling back to the address.
    private nonisolated static func checked(_ address: String, durationMS: Int,
                                pin: CustomSourcePin) async throws -> CodaChainCustomSourceResults.Found {
        guard !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AudioSourceMiss.noStream("脚本返回了空地址（\(CustomSourcePin.platformName(pin.platform)) \(pin.token)）")
        }
        guard let parsed = LXScriptRuntime.url(address), parsed.host != nil else {
            throw AudioSourceMiss.noStream("返回的播放地址格式无效（\(CustomSourcePin.platformName(pin.platform)) \(pin.token)）")
        }
        // An encrypted file is checked through its key, which
        // the address keeps carrying to playback.
        let keyed = try await CodaChainEncryptedAudio.keyed(parsed)
        let url = keyed?.url ?? parsed
        let found = try await CodaChainAudioQualityCheck.checked(
            url: url, durationMS: durationMS, token: pin.token, decryptor: keyed?.decryptor)
        // Second consecutive transport failure on this host:
        // decking the address unchecked is what froze playback
        // at 0.0–0.4 s (fix165). Drop the candidate so the
        // race moves on; the first failure still plays
        // unchecked, as Coda does.
        if !found.reached,
           CodaChainHostCooldown.shared.failureCount(host: url.host) >= 2 {
            throw AudioSourceMiss.noStream("该音源主机暂时不可用，正在换源")
        }
        let stream = AudioSourceStream(
            url: url, quality: found.quality, qualityToken: pin.token,
            bitrate: found.bitrate, title: found.title,
            format: found.format,
            expiresAt: CodaChainCustomSourceResults.expiry(of: url),
            pin: pin)
        return .init(stream: stream, byteCount: found.byteCount,
                     reached: found.reached, elapsed: 0)
    }

    // MARK: - Pin asks (picker / download)

    enum PinAskResult {
        case found(CodaChainCustomSourceResults.Found)
        case failed(String, stopsEntry: Bool)
        case notFound
        case cancelled
    }

    /// Asks one pin for the source list (Coda
    /// `DownloadSourceSearch.ask`): the runtime loads, the song
    /// is found on the platform, and the one request is recorded
    /// by `ask`. A song the platform does not have is recorded
    /// and stops the platform; anything else stays with the list.
    func askPin(query: AudioSourceQuery, pin: CustomSourcePin) async -> PinAskResult {
        let info: [String: Any]?
        do {
            info = try await Self.musicInfo(platform: pin.platform, query: query)
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed(PlaybackFailure.describe(error), stopsEntry: false)
        }
        return await askPinWithInfo(query: query, pin: pin, info: info)
    }

    /// Pin ask with a precomputed platform musicInfo
    /// (fix170): the ladder resolves each platform's
    /// song match once and reuses it across that
    /// platform's pins instead of re-searching per pin.
    /// `info == nil` is the platform-has-no-copy answer.
    func askPinWithInfo(query: AudioSourceQuery, pin: CustomSourcePin,
                        info: [String: Any]?) async -> PinAskResult {
        let runtime: LXScriptRuntime
        // Same bounded load retry as prepare (fix168): a
        // pin ask must not fail on a transiently unloaded
        // runtime the panel path would have rebuilt.
        switch await Self.loadRuntimeWithRetry(pin.sourceID, store: .shared) {
        case .success(let (loaded, _)):
            runtime = loaded
        case .failure(let error):
            if error is CancellationError { return .cancelled }
            return .failed(PlaybackFailure.describe(error), stopsEntry: false)
        }
        guard let info else {
            CodaChainCustomSourceResults.shared.record(query, pin, .failed("未在该平台找到这首歌"))
            return .notFound
        }
        do {
            return .found(try await Self.ask(pin, info: info, runtime: runtime, query: query))
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed(PlaybackFailure.describe(error), stopsEntry: false)
        }
    }

    /// The stream one custom source gives for one platform and
    /// tier: the address already on record while it is fresh,
    /// else one request (Coda `CustomAudioSource.resolve(track:pin:)`).
    func resolvePin(query: AudioSourceQuery, pin: CustomSourcePin) async throws -> AudioSourceStream {
        guard CodaChainCustomSourceStore.shared.sources.contains(where: { $0.id == pin.sourceID }) else {
            throw AudioSourceMiss.noStream("音源「\(pin.sourceName)」已被删除")
        }
        let results = CodaChainCustomSourceResults.shared
        if let known = results.found(query, pin), known.reached {
            var stream = known.stream
            stream.pin = pin
            results.choose(query, pin)
            return stream
        }
        let (runtime, _) = try await CodaChainCustomSourceStore.shared.runtime(for: pin.sourceID)
        guard let info = try await Self.musicInfo(platform: pin.platform, query: query) else {
            throw AudioSourceMiss.noMatch
        }
        var stream = try await Self.ask(pin, info: info, runtime: runtime, query: query).stream
        try Task.checkCancellation()
        stream.pin = pin
        results.choose(query, pin)
        return stream
    }

    /// The matched track for one platform, or nil when the
    /// platform has no copy.
    func matchedTrack(query: AudioSourceQuery, platform: String) async -> Track? {
        await AudioSourceTrackMatcher.matchedTrack(query, on: platform)
    }

    /// Loads one script's runtime for the search object.
    func loadRuntime(sourceID: String) async throws
        -> (LXScriptRuntime, LXScriptRuntime.Capabilities) {
        try await CodaChainCustomSourceStore.shared.runtime(for: sourceID)
    }

    // MARK: - Song IDs

    /// The LX `musicInfo` for one platform, or nil when
    /// CodaChain cannot find the song there (Coda
    /// `CustomAudioSource.musicInfo`).
    nonisolated static func musicInfo(platform: String, query: AudioSourceQuery) async throws -> [String: Any]? {
        var info: [String: Any] = [
            "name": query.title,
            "singer": query.artists.joined(separator: "、"),
            "albumName": query.album,
            "interval": interval(query.durationMS),
            "source": platform,
            "img": "",
            "albumId": "",
            "types": [] as [Any],
            "_types": [:] as [String: Any],
            "typeUrl": [:] as [String: Any],
        ]
        switch platform {
        case "wy":
            var id = query.neteaseID ?? (query.originCode == "wy" ? query.track.id : nil)
            if id == nil {
                id = try await AudioSourceTrackMatcher.searchTrack(query, on: "wy")?.id
            }
            guard let id, id > 0 else { return nil }
            info["songmid"] = String(id)
        case "tx":
            var mid = query.originCode == "tx" ? query.songmid : nil
            var mediaMid = query.originCode == "tx" ? query.mediaMid : nil
            var songID = query.originCode == "tx" ? query.songID : nil
            if mid == nil {
                let song = try await AudioSourceTrackMatcher.searchTrack(query, on: "tx")
                mid = song?.sourceMetadata["songmid"]
                mediaMid = song?.sourceMetadata["strMediaMid"] ?? song?.sourceMetadata["media_mid"]
                songID = (song?.id ?? 0) > 0 ? song?.id
                    : song?.sourceMetadata["songId"].flatMap(Int.init)
            }
            guard let mid, !mid.isEmpty else { return nil }
            info["songmid"] = mid
            info["strMediaMid"] = mediaMid ?? mid
            info["songId"] = songID ?? 0
        case "kg":
            var hash = query.originCode == "kg" ? query.hash : nil
            var albumAudioID = query.originCode == "kg" ? query.albumAudioID : nil
            if hash == nil {
                let song = try await AudioSourceTrackMatcher.searchTrack(query, on: "kg")
                hash = song?.sourceMetadata["hash"]
                albumAudioID = song?.sourceMetadata["albumAudioID"]
            }
            guard let hash, !hash.isEmpty else { return nil }
            info["hash"] = hash.uppercased()
            info["songmid"] = albumAudioID ?? hash.uppercased()
            info["albumAudioId"] = albumAudioID ?? ""
        case "kw":
            if let id = query.kuwoID {
                info["songmid"] = id
            } else {
                guard let song = try await CodaChainCustomSourceSongSearch.shared.song(platform: "kw", query: query) else { return nil }
                info["songmid"] = song.songmid
            }
        case "qs":
            if let id = query.qishuiID {
                info["songmid"] = id
            } else {
                guard let song = try await CodaChainCustomSourceSongSearch.shared.song(platform: "qs", query: query) else { return nil }
                info["songmid"] = song.songmid
            }
            info["id"] = info["songmid"]
        case "mg":
            guard let song = try await CodaChainCustomSourceSongSearch.shared.song(platform: "mg", query: query) else { return nil }
            info["songmid"] = song.songmid
            info["copyrightId"] = song.copyrightID ?? ""
            info["albumId"] = song.albumID ?? ""
        default:
            return nil
        }
        return info
    }

    private nonisolated static func interval(_ durationMS: Int) -> String {
        let seconds = max(0, durationMS / 1000)
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    /// The LX `musicInfo` for one platform's already-matched
    /// track, with the same fields `musicInfo(platform:query:)`
    /// builds and no search: the lyric ask's request track is
    /// already the platform's copy.
    nonisolated static func musicInfo(for track: Track, platform: String) -> [String: Any] {
        var info: [String: Any] = [
            "name": track.name,
            "singer": track.artists.map(\.name).joined(separator: "、"),
            "albumName": track.album.name,
            "interval": interval(track.durationMS),
            "source": platform,
            "img": "",
            "albumId": "",
            "types": [] as [Any],
            "_types": [:] as [String: Any],
            "typeUrl": [:] as [String: Any],
        ]
        switch platform {
        case "wy":
            info["songmid"] = track.id > 0 ? String(track.id) : (track.sourceMetadata["songmid"] ?? "")
        case "tx":
            let mid = track.sourceMetadata["songmid"] ?? String(track.id)
            info["songmid"] = mid
            info["strMediaMid"] = track.sourceMetadata["strMediaMid"]
                ?? track.sourceMetadata["media_mid"] ?? mid
            info["songId"] = track.sourceMetadata["songId"].flatMap(Int.init) ?? track.id
        case "kg":
            let hash = (track.sourceMetadata["hash"] ?? "").uppercased()
            info["hash"] = hash
            info["songmid"] = track.sourceMetadata["albumAudioID"] ?? hash
            info["albumAudioId"] = track.sourceMetadata["albumAudioID"] ?? ""
        case "kw":
            info["songmid"] = track.sourceMetadata["songmid"]
                ?? track.sourceMetadata["copyrightId"] ?? String(track.id)
        case "qs":
            let id = track.sourceMetadata["songmid"] ?? String(track.id)
            info["songmid"] = id
            info["id"] = id
        case "mg":
            info["songmid"] = track.sourceMetadata["songmid"] ?? String(track.id)
            info["copyrightId"] = track.sourceMetadata["copyrightId"] ?? ""
            info["albumId"] = track.sourceMetadata["albumId"] ?? ""
        default:
            info["songmid"] = track.sourceMetadata["songmid"] ?? String(track.id)
        }
        return info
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

    /// Asks the enabled hosts for a song's lyrics, in store
    /// (priority) order: the track's own platform first, then
    /// the other platforms a script declares `lyric` for, with
    /// the catalogue-matched copy as the request track. Nil
    /// when no host serves lyrics for the song — the caller
    /// then falls through to the catalogue sources.
    func resolveLyrics(for track: Track) async -> ResolvedLyrics? {
        let query = AudioSourceQuery(track: track)
        let store = CodaChainCustomSourceStore.shared
        for source in store.enabledSources {
            guard let (runtime, _) = try? await store.runtime(for: source.id) else { continue }
            let declared = runtime.lyricPlatformsSnapshot()
            guard !declared.isEmpty else { continue }
            let lyricCapabilities = Dictionary(uniqueKeysWithValues: declared.map { ($0, [String]()) })
            for platform in Self.platforms(for: query.originCode, declared: lyricCapabilities) {
                if Task.isCancelled { return nil }
                let info: [String: Any]?
                do {
                    info = try await Self.musicInfo(platform: platform, query: query)
                } catch {
                    continue
                }
                guard let info else { continue }
                // One retry after a short pause: lyric endpoints
                // are flakier than address ones, and a second ask
                // is cheap (Cyanic's lyric glue; Coda has no
                // lyric action to align with).
                for attempt in 0..<2 {
                    if Task.isCancelled { return nil }
                    if let fields = try? await runtime.lyric(platform: platform, musicInfo: info),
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
        // fix227 item 1: on a metered path the ladder
        // pre-resolve does not start — the handoff
        // falls back to the fade and the next track
        // resolves at playback purpose when it starts.
        // Current playback is never gated.
        if CodaChainSourceResolver.shared.meteredNow {
            if !meteredCountedKeys.contains(key) {
                meteredCountedKeys.insert(key)
                BatteryUsageStore.shared.recordMeteredGateSkip(gate: "预解析")
            }
            return
        }
        meteredCountedKeys.remove(key)
        TaskLifecycleLedger.shared.begin("lxPreResolve")
        preResolveTasks[key] = Task { @MainActor [weak self] in
            defer { TaskLifecycleLedger.shared.end("lxPreResolve") }
            // fix223 item X4: the ladder asks the shared
            // prefetch answer cache — if the pre-resolve,
            // the prefetcher window, or the AutoMix
            // coordinator already raced this track, this
            // joins or reuses that answer instead of
            // starting a second race.
            let resolved = try? await CodaChainSourceResolver.shared
                .resolveSharedPrefetch(
                    track: next, quality: quality, path: .lxLadder)
            guard let self else { return resolved }
            if let resolved {
                self.preResolved[key] = resolved
                self.preResolvedOrder.removeAll { $0 == key }
                self.preResolvedOrder.append(key)
                while self.preResolvedOrder.count > 4 {
                    let evicted = self.preResolvedOrder.removeFirst()
                    self.preResolved[evicted] = nil
                }
            }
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
            preResolvedOrder.removeAll { $0 == key }
            meteredCountedKeys.remove(key)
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
            preResolvedOrder.removeAll { $0 == key }
            return resolved
        }
        guard let task = preResolveTasks[key] else { return nil }
        _ = await task.value
        if let resolved = preResolved[key] {
            preResolved[key] = nil
            preResolvedOrder.removeAll { $0 == key }
            return resolved
        }
        return nil
    }

    func cancelPreResolve(track: Track, quality: AudioQuality) {
        let key = preResolveKey(track: track, quality: quality)
        preResolveTasks[key]?.cancel()
        preResolveTasks[key] = nil
        preResolved[key] = nil
        preResolvedOrder.removeAll { $0 == key }
    }

    /// Cancels pre-resolves for tracks no longer in
    /// the keep set (fix222 lifecycle audit): a track
    /// change used to leave the displaced next
    /// track's resolve running to its race deadline
    /// for a seam that will not happen. Cancelled
    /// tasks still end through their own completion,
    /// so the lifecycle counts stay paired.
    func cancelStalePreResolves(
        keeping: [(track: Track, quality: AudioQuality)]
    ) {
        let keepKeys = Set(keeping.map {
            preResolveKey(track: $0.track, quality: $0.quality)
        })
        for (key, task) in preResolveTasks where !keepKeys.contains(key) {
            task.cancel()
            preResolveTasks[key] = nil
        }
        for key in preResolved.keys where !keepKeys.contains(key) {
            preResolved[key] = nil
            preResolvedOrder.removeAll { $0 == key }
        }
    }

    func cancelAllPreResolves() {
        for task in preResolveTasks.values { task.cancel() }
        preResolveTasks.removeAll()
        preResolved.removeAll()
        preResolvedOrder.removeAll()
    }

    /// 内存警告回收（内存治理 fix166）：取消在途预
    /// 解析并清暂存与冷却表；脚本运行时不卸载
    /// （卸载后下一次解析要付脚本冷启动，正在
    /// 播放的流不受影响）。由 MemoryWarningReclaimer
    /// 在主线程调用。
    func handleMemoryWarning() {
        cancelAllPreResolves()
        prefetchFailures.removeAll()
        resolveSamples.removeAll()
    }

    private func recordSample(_ seconds: TimeInterval) {
        resolveSamples.append(seconds)
        if resolveSamples.count > 40 { resolveSamples.removeFirst(resolveSamples.count - 40) }
    }
}
#endif
