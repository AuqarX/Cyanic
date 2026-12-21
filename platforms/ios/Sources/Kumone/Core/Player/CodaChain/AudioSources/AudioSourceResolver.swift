#if os(iOS)
import Foundation
import os.log

// 移植自 Coda 0.1.7 `AudioSourceResolver.swift`（含 QualityRace、
// TimeoutGate、AudioSourceFailureMemory）。适配点：
// - 平台集合按 Cyanic 口径（wy / tx 登录平台 + kg / kw 搜索源），
//   无汽水整文件源。
// - 档位 rank 走 `AudioSourceTiers.rank`。
// - Goal.current 读 Cyanic SettingsManager（effectiveAudioQuality /
//   alwaysHighestQuality）；空间混音档 = surround / dolby / atmos。

/// Finds a full-length stream for a track from sources other than
/// its own platform's: the enabled LX custom sources and the other
/// platforms' own interfaces, all asked at once. The first answer
/// that serves the expected tier wins (`QualityRace`).
enum AudioSourceResolver {
    enum Purpose {
        case playback
        /// Prefetch skips sources that fetch a whole file per request.
        case prefetch
    }

    /// Why one source could not serve the song.
    struct Failure: Sendable, Equatable {
        let source: AudioSourceID
        let kind: CodaChainResolveError.Kind
        let reason: String
    }

    struct Resolution {
        let source: ResolvedAudioSource?
        /// Sources that were tried and failed, plus the one returned.
        let attemptedSources: Set<AudioSourceID>
        /// One entry per source that failed, in preference order.
        var failures: [Failure] = []
    }

    /// A platform's own interface.
    static let sourceTimeout: TimeInterval = 10
    /// Imported scripts load, search and call their own servers in turn.
    static let importedTimeout: TimeInterval = 25

    /// How many winning streams that cannot be decrypted are set
    /// aside, one after another, before the song gives up.
    static let decryptRetryLimit = 3

    private static let log = Logger(subsystem: "cyanic.audio-source", category: "resolver")

    /// Every platform's own stream source, in preference order.
    /// Stage 4: NetEase / QQ are plugin-only — an enabled plugin
    /// platform contributes its descriptor stream source
    /// (`ScriptAudioSource` in `.platform` mode, or `.foreign` for
    /// a `foreignSongs` plugin) under the platform's own id, and
    /// a platform without an enabled plugin simply has no source
    /// here (its tracks race the other platforms, LX and local).
    /// Kugou / Kuwo keep their anonymous host sources. The
    /// registry is read fresh on every call — plugin state
    /// changes apply at once, nothing is cached.
    @MainActor
    private static var platformSources: [any AudioSource] {
        var sources: [any AudioSource] = []
        for provider in [MusicProvider.netease, .qq] {
            if let platform = PluginManager.shared.platform(for: provider),
               let source = platform.descriptor.audioSource
                   ?? platform.descriptor.foreignAudioSource {
                sources.append(PluginPlatformSource(plugin: source))
            }
        }
        sources.append(KugouAudioSource())
        sources.append(KuwoAudioSource())
        return sources
    }

    /// Match-only and source-only plugin sources, wrapped so a
    /// plugin sharing a platform's id races under its own id
    /// (`<id>-match`): the failure memory, the timeout and the
    /// stream-failed exclusion stay per supply path, never shared
    /// with the platform source of the same platform.
    @MainActor
    private static var matchSources: [PluginMatchSource] {
        PluginManager.shared.foreignAudioSources.compactMap { source in
            guard let script = source as? ScriptAudioSource else { return nil }
            return PluginMatchSource(script: script)
        }
    }

    /// Whether `id` is answered by a plugin script (an enabled
    /// platform's plugin source, a match source, or a source-only
    /// plugin), which earns the imported-script timeout: a script
    /// loads, searches and calls its own servers in turn.
    @MainActor
    private static func isPluginBacked(_ id: AudioSourceID) -> Bool {
        let base = id.rawValue.hasSuffix(PluginMatchSource.idSuffix)
            ? String(id.rawValue.dropLast(PluginMatchSource.idSuffix.count))
            : id.rawValue
        if PluginManager.shared.sources[base] != nil { return true }
        guard let provider = MusicProvider(rawValue: base),
              let platform = PluginManager.shared.platform(for: provider)
        else { return false }
        return platform.descriptor.audioSource != nil
            || platform.descriptor.foreignAudioSource != nil
    }

    /// How long one source has to answer.
    @MainActor
    static func timeout(for id: AudioSourceID) -> TimeInterval {
        id.isImported || isPluginBacked(id) ? importedTimeout : sourceTimeout
    }

    /// The other platforms, asked at once for a track; never the
    /// track's own platform (asked as the official answer) or the
    /// custom sources. Kugou / Kuwo answer anonymously, so they are
    /// candidates even signed out; NetEase / QQ need their account.
    /// Match-only and source-only plugin sources join as
    /// candidates for other platforms' tracks — a match source
    /// never answers its own platform's tracks (the enabled
    /// plugin's platform source is that platform's official
    /// answer).
    @MainActor
    static func platformCandidates(_ query: AudioSourceQuery,
                                   excluding excluded: Set<AudioSourceID>,
                                   purpose: Purpose = .playback) async -> [any AudioSource] {
        let origin = query.origin
        var usable: [any AudioSource] = []
        for source in platformSources where source.id != origin && !excluded.contains(source.id) {
            if await source.isAvailable() { usable.append(source) }
        }
        for source in matchSources
        where source.platformID != origin && !excluded.contains(source.id) {
            if await source.isAvailable() { usable.append(source) }
        }
        return usable
    }

    /// The track's own platform source, when it has one.
    @MainActor
    static func ownPlatformSource(_ query: AudioSourceQuery) -> (any AudioSource)? {
        platformSources.first { $0.id == query.origin }
    }

    /// One platform's own source by id (the picker's sections).
    /// A match source answers to its own `<id>-match` id, so a
    /// tier switch on a stream it won finds it again.
    @MainActor
    static func platformSource(_ id: AudioSourceID) -> (any AudioSource)? {
        if let source = platformSources.first(where: { $0.id == id }) { return source }
        guard let match = matchSources.first(where: { $0.id == id }) else { return nil }
        return match
    }

    /// The enabled custom sources alone. An encrypted winner that
    /// cannot be decrypted is set aside and the next one asked.
    static func resolve(
        _ track: Track,
        quality: AudioQuality,
        excluding excluded: Set<AudioSourceID> = []
    ) async -> Resolution {
        let source = LXCustomAudioSource()
        guard !excluded.contains(source.id), await source.isAvailable() else {
            return Resolution(source: nil, attemptedSources: [])
        }
        let query = AudioSourceQuery(track: track)
        var failures: [Failure] = []
        for iteration in 0...decryptRetryLimit {
            if iteration > 0 {
                BatteryUsageStore.shared.noteResolutionRetry()
            }
            let stream: AudioSourceStream
            switch await attempt(source, query: query, quality: quality, timeout: importedTimeout) {
            case .found(let found): stream = found
            case .failed(let failure):
                failures.append(failure)
                return Resolution(source: nil, attemptedSources: [source.id], failures: failures)
            }
            let winner = ResolvedAudioSource(id: source.id, stream: stream)
            do {
                return Resolution(source: try await winner.playable(),
                                  attemptedSources: [source.id], failures: failures)
            } catch {
                let classified = CodaChainResolveError.classify(error, source: source.id)
                failures.append(.init(source: source.id, kind: classified.kind,
                                      reason: classified.errorDescription ?? ""))
                guard !Task.isCancelled, let pin = winner.pin else { break }
                // The next lookup skips this script, platform and tier.
                await MainActor.run {
                    DiagnosticLogStore.shared.append(
                        level: .warning, category: "音源解析",
                        message: "解密失败，换下一个候选",
                        detail: "\(pin.sourceName)/\(pin.platform)/\(pin.token)：\(classified.errorDescription ?? "")", runCategory: .source)
                }
                await CodaChainCustomSourceResults.shared.markUnplayable(query, pin)
            }
        }
        return Resolution(source: nil, attemptedSources: [source.id], failures: failures)
    }

    /// One source alone: the custom sources or another platform, for
    /// a switch to that source or a tier change on it.
    static func resolve(_ track: Track, source id: AudioSourceID,
                        quality: AudioQuality) async -> Resolution {
        if id == .custom { return await resolve(track, quality: quality) }
        if id.isLocal {
            // A manual pick of a local row bypasses the source
            // mode like every other pick: the file on disk
            // answers directly.
            switch await attempt(LocalAudioSource(), query: AudioSourceQuery(track: track),
                                 quality: quality, timeout: sourceTimeout) {
            case .found(let stream):
                return Resolution(source: ResolvedAudioSource(id: id, stream: stream),
                                  attemptedSources: [id])
            case .failed(let failure):
                return Resolution(source: nil, attemptedSources: [id], failures: [failure])
            }
        }
        let source = await MainActor.run { platformSource(id) }
        guard let source, await source.isAvailable() else {
            return Resolution(source: nil, attemptedSources: [])
        }
        let limit = await MainActor.run { timeout(for: id) }
        switch await attempt(source, query: AudioSourceQuery(track: track),
                             quality: quality, timeout: limit) {
        case .found(let stream):
            return Resolution(source: ResolvedAudioSource(id: id, stream: stream),
                              attemptedSources: [id])
        case .failed(let failure):
            return Resolution(source: nil, attemptedSources: [id], failures: [failure])
        }
    }

    /// The tiers a source offers for the track, for the source
    /// picker. A platform that refuses this account everything
    /// throws `CodaChainResolveError.noPermission`.
    static func qualityOptions(for track: Track, source id: AudioSourceID) async throws -> [SourceQualityOption] {
        if id == .custom {
            return try await LXCustomAudioSource().qualityOptions(AudioSourceQuery(track: track))
        }
        let source = await MainActor.run { platformSource(id) }
        guard let source else { return [] }
        do {
            return try await source.qualityOptions(AudioSourceQuery(track: track))
        } catch let error as CodaChainResolveError {
            throw error
        } catch {
            return []
        }
    }

    enum Outcome: Sendable {
        case found(AudioSourceStream)
        case failed(Failure)
    }

    /// One source's answer, with the classified reason when it has no stream.
    static func attempt(
        _ source: any AudioSource,
        query: AudioSourceQuery,
        quality: AudioQuality,
        timeout: TimeInterval
    ) async -> Outcome {
        // Imported scripts can be edited, replaced or recover at any time.
        // Plugin match sources are scripts too: their misses are
        // never remembered against them (or the platform id they
        // match for). A plugin platform source's miss is
        // remembered under the platform id, like any platform
        // source's miss.
        let remembers = !source.id.isImported && !(source is PluginMatchSource)
        if remembers, let failure = await AudioSourceFailureMemory.shared.failure(source.id, query) {
            return .failed(failure)
        }
        // fix204 电池用量：真实解析才计时计次（失败记忆
        // 短路不耗功不计）；本地/缓存源读盘不计。插件桶
        // 含宿主平台源（酷狗/酷我），页面口径已明示。
        let batteryBucket: BatteryResolutionBucket? = source.id.isLocal ? nil
            : (source.id.isImported ? .lx : .plugin)
        let batteryStartedAt = Date()
        do {
            let stream = try await withTimeout(timeout) {
                try await source.resolve(query, quality: quality)
            }
            guard let stream else { throw AudioSourceMiss.noMatch }
            if let batteryBucket {
                BatteryUsageStore.shared.noteResolution(
                    bucket: batteryBucket,
                    milliseconds: Int(Date().timeIntervalSince(batteryStartedAt) * 1000),
                    failed: false)
            }
            return .found(stream)
        } catch {
            if let batteryBucket {
                BatteryUsageStore.shared.noteResolution(
                    bucket: batteryBucket,
                    milliseconds: Int(Date().timeIntervalSince(batteryStartedAt) * 1000),
                    failed: true)
            }
            let classified = CodaChainResolveError.classify(error, source: source.id)
            let failure = Failure(source: source.id, kind: classified.kind,
                                  reason: classified.errorDescription ?? PlaybackFailure.describe(error))
            if !Task.isCancelled {
                if remembers, let miss = error as? AudioSourceMiss {
                    await AudioSourceFailureMemory.shared.remember(miss, source: source.id, query)
                }
                log.error("source=\(source.id.rawValue, privacy: .public) operation=resolve error=\(failure.reason, privacy: .public)")
            }
            return .failed(failure)
        }
    }

    struct TimeoutError: LocalizedError {
        var errorDescription: String? { "查找超时" }
    }

    /// Returns at the deadline even when the operation ignores
    /// cancellation, e.g. while it waits for a shared script load.
    static func withTimeout<T: Sendable>(
        _ seconds: TimeInterval,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let gate = TimeoutGate<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.start(continuation)
                let work = Task {
                    do { gate.finish(.success(try await operation())) }
                    catch { gate.finish(.failure(error)) }
                }
                let timer = Task {
                    try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    gate.finish(.failure(TimeoutError()))
                }
                gate.own([work], timer)
            }
        } onCancel: {
            gate.finish(.failure(CancellationError()))
        }
    }

    private final class TimeoutGate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var result: Result<T, Error>?
        private var work: [Task<Void, Never>] = []
        private var timer: Task<Void, Error>?

        func start(_ continuation: CheckedContinuation<T, Error>) {
            lock.lock()
            // Cancelled before it began.
            if let result { lock.unlock(); continuation.resume(with: result); return }
            self.continuation = continuation
            lock.unlock()
        }

        func own(_ work: [Task<Void, Never>], _ timer: Task<Void, Error>) {
            lock.lock()
            self.work = work
            self.timer = timer
            let done = result != nil
            lock.unlock()
            if done { work.forEach { $0.cancel() }; timer.cancel() }
        }

        func finish(_ value: Result<T, Error>) {
            lock.lock()
            guard result == nil else { lock.unlock(); return }
            result = value
            let waiting = continuation
            continuation = nil
            let tasks = work
            let timer = timer
            lock.unlock()
            tasks.forEach { $0.cancel() }
            timer?.cancel()
            waiting?.resume(with: value)
        }
    }
}

/// An enabled plugin platform's stream source (stage 4: the
/// platform's only supply). The host mechanisms around the
/// script stay: `PluginAskGate` coalesces concurrent identical
/// asks, `PluginMissMemory` remembers a miss for its window so
/// the race records the failure without re-asking the script on
/// every resolve, probe and retry, and a caller cancellation
/// the gate could not observe is re-checked before the outcome
/// is acted on. A permission refusal is the plugin account's
/// own verdict and is rethrown untouched (never remembered).
struct PluginPlatformSource: AudioSource, Sendable {
    let plugin: ScriptAudioSource

    var id: AudioSourceID { plugin.id }

    func isAvailable() async -> Bool {
        await plugin.isAvailable()
    }

    func isSignedIn() async -> Bool {
        await plugin.isSignedIn()
    }

    /// Miss-memory session dimension (stage 4 review H1):
    /// the plugin's current session fingerprint, read once
    /// per ask. A re-login or credential renewal changes
    /// it, so misses remembered under the old session stop
    /// benching the song immediately.
    private func sessionKey() async -> String {
        // The fingerprint lives on the owning `ScriptPlatform`
        // (keyed by the same source id), not on the audio
        // source itself.
        await MainActor.run {
            PluginManager.shared.platforms[plugin.sourceID]?.sessionFingerprint ?? ""
        }
    }

    func resolve(_ query: AudioSourceQuery, quality: AudioQuality) async throws -> AudioSourceStream? {
        // A remembered plugin miss: the same song at the same
        // tier fails at once for the memory's lifetime — the
        // race records this source's failure and moves on to
        // the remaining sources, and the fresh miss already
        // left its 插件 journal line for this window.
        let session = await sessionKey()
        if let remembered = await PluginMissMemory.shared.miss(
            source: plugin.sourceID, session: session, query: query, quality: quality) {
            throw remembered
        }
        let outcome = await PluginAskGate.shared.ask(
            source: plugin.sourceID, query: query, quality: quality
        ) { [plugin] in
            do {
                return PluginAskOutcome(stream: try await plugin.resolve(query, quality: quality), error: nil)
            } catch {
                return PluginAskOutcome(stream: nil, error: error)
            }
        }
        // The gate does not answer caller cancellation
        // (fix166 review S2): a resolve the race already
        // abandoned must not go on to act on the outcome.
        // Miss bookkeeping below is kept — the memory serves
        // the next ask either way.
        if Task.isCancelled { throw CancellationError() }
        if let stream = outcome.stream {
            await PluginMissMemory.shared.clear(
                source: plugin.sourceID, session: session, query: query, quality: quality)
            return stream
        }
        if let error = outcome.error {
            if let miss = error as? AudioSourceMiss {
                if case .noPermission = miss { throw miss }
                await PluginMissMemory.shared.remember(
                    miss, source: plugin.sourceID, session: session, query: query, quality: quality)
                await Self.journalPluginFailure(id: id, query: query, pluginError: miss)
                throw miss
            }
            if error is CancellationError || Task.isCancelled { throw error }
            await PluginMissMemory.shared.rememberTransient(
                source: plugin.sourceID, session: session, query: query, quality: quality)
            await Self.journalPluginFailure(id: id, query: query, pluginError: error)
            throw error
        }
        // The plugin answered with no stream and no refusal
        // (kept for source shapes that still return nil): a
        // definite miss, remembered like a `noStream` refusal.
        let miss = AudioSourceMiss.noStream("插件未返回播放地址（期望档 \(String(describing: quality))，无拒绝原因）")
        await PluginMissMemory.shared.remember(
            miss, source: plugin.sourceID, session: session, query: query, quality: quality)
        await Self.journalPluginFailure(id: id, query: query, pluginError: miss)
        throw miss
    }

    func qualityOptions(_ query: AudioSourceQuery) async throws -> [SourceQualityOption] {
        // The panel asks per tier, so the memory is read across
        // tiers here — but only a no-copy miss skips the plugin:
        // a no-stream miss at one tier says nothing about the
        // tiers the plugin could list. An empty answer maps to
        // the section's "没有找到这首歌或暂无可播放音质" wording
        // in `PlaybackSourceResolver.sectionResult`.
        if await PluginMissMemory.shared.hasNoMatchMiss(
            source: plugin.sourceID, session: await sessionKey(), query: query) {
            return []
        }
        do {
            return try await plugin.qualityOptions(query)
        } catch let miss as AudioSourceMiss {
            if case .noPermission(let reason) = miss {
                throw CodaChainResolveError.noPermission(source: id, reason: reason)
            }
            await Self.journalPluginFailure(id: id, query: query, pluginError: miss)
            return []
        } catch {
            if error is CancellationError || Task.isCancelled { throw error }
            await Self.journalPluginFailure(id: id, query: query, pluginError: error)
            return []
        }
    }

    /// Plugin failure journal: one 插件 line per fresh miss
    /// naming the plugin's own reason. A remembered miss does
    /// not journal again — the fresh miss already left its line
    /// for this window.
    private static func journalPluginFailure(id: AudioSourceID, query: AudioSourceQuery,
                                             pluginError: Error?) async {
        let reason = pluginError.map { PlaybackFailure.describe($0) } ?? "插件无此曲"
        await MainActor.run {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "插件",
                message: "插件音源未供流（\(id.displayName)）",
                detail: "歌曲：《\(query.title)》\n插件原因：\(reason)",
                runCategory: .source)
        }
    }
}

/// A match-only or source-only plugin source as a race candidate.
/// It races under its own id — `<platform>-match` when it shares
/// a platform's id — so its failures, timeout and exclusions
/// never bench the platform source beside it.
struct PluginMatchSource: AudioSource, Sendable {
    static let idSuffix = "-match"

    let script: ScriptAudioSource

    /// The platform this source matches for, in resolver ids.
    var platformID: AudioSourceID { script.id }

    var id: AudioSourceID {
        switch script.id {
        case .netease, .qq, .kugou, .kuwo:
            return AudioSourceID(rawValue: script.id.rawValue + Self.idSuffix)
        default:
            return script.id
        }
    }

    func isAvailable() async -> Bool { await script.isAvailable() }
    func isSignedIn() async -> Bool { await script.isSignedIn() }

    func resolve(_ query: AudioSourceQuery, quality: AudioQuality) async throws -> AudioSourceStream? {
        try await script.resolve(query, quality: quality)
    }

    func qualityOptions(_ query: AudioSourceQuery) async throws -> [SourceQualityOption] {
        try await script.qualityOptions(query)
    }
}

/// A source's definite answer that it cannot serve the song.
enum AudioSourceMiss: LocalizedError, Equatable {
    /// The platform has no copy of the same recording.
    case noMatch
    /// It has the recording but gave no full stream.
    case noStream(String)
    /// The account may not play it (VIP / paid / copyright).
    case noPermission(String)
    /// The signed address was refused as expired.
    case signatureExpired(String)
    /// The source did not answer inside its budget (a plugin
    /// script that never settled its call).
    case timedOut(String)

    var errorDescription: String? {
        switch self {
        case .noMatch: return "没有找到同一首歌"
        case .noStream(let reason): return reason
        case .noPermission(let reason): return reason
        case .signatureExpired(let reason): return reason
        case .timedOut(let reason): return reason
        }
    }

    /// Whether the platform has the song rarely changes; whether the
    /// account may play it can change at any moment; a signature
    /// refusal is about one address, never remembered.
    var lifetime: TimeInterval? {
        switch self {
        case .noMatch: return 10 * 60
        case .noStream: return 60
        case .noPermission: return 60
        case .signatureExpired: return nil
        case .timedOut: return 60
        }
    }
}

/// One plugin ask's answer, boxed for the gate below.
struct PluginAskOutcome: @unchecked Sendable {
    let stream: AudioSourceStream?
    let error: Error?
}

/// Concurrent identical plugin asks share one script call
/// (fix166): playback, prefetch, tier probes and retries used
/// to ask the same plugin for the same song and tier at the
/// same moment, each paying the script round-trip and each
/// leaving its own fallback line. A finished ask is never
/// reused — the next ask goes through `PluginMissMemory` or
/// asks again, as in Coda.
actor PluginAskGate {
    static let shared = PluginAskGate()

    private struct Key: Hashable {
        let source: String
        let playbackKey: String
        let quality: String
    }

    private var inFlight: [Key: Task<PluginAskOutcome, Never>] = [:]

    func ask(source: String, query: AudioSourceQuery, quality: AudioQuality,
             operation: @escaping @Sendable () async -> PluginAskOutcome) async -> PluginAskOutcome {
        let key = Key(source: source, playbackKey: query.playbackKey, quality: quality.rawValue)
        if let running = inFlight[key] { return await running.value }
        let task = Task { await operation() }
        inFlight[key] = task
        let outcome = await task.value
        inFlight[key] = nil
        return outcome
    }
}

/// Remembers, for a while, that a plugin could not serve a
/// song at a tier, so the plugin platform source fails at once
/// instead of re-asking the script on every resolve (fix166).
/// Definite misses (no copy, no stream) hold for ten minutes —
/// the same window the match cache and the failure memory give
/// a platform's no-match answer; transient failures (timeout,
/// script error) hold for a minute. A permission refusal is
/// never remembered here: the platform source rethrows it
/// untouched. A plugin success clears the entry, so a plugin
/// that recovers serves the next ask at once.
actor PluginMissMemory {
    static let shared = PluginMissMemory()

    static let definiteLifetime: TimeInterval = 10 * 60
    static let transientLifetime: TimeInterval = 60

    private struct Key: Hashable {
        let source: String
        /// Plugin session fingerprint at ask time (stage 4
        /// review H1): a miss remembered under an expired or
        /// replaced session must not bench the same song
        /// after re-login — the new session asks fresh.
        let session: String
        let playbackKey: String
        let quality: String
    }

    private var misses: [Key: (miss: AudioSourceMiss, expiry: Date, definite: Bool)] = [:]

    func miss(source: String, session: String, query: AudioSourceQuery,
              quality: AudioQuality) -> AudioSourceMiss? {
        let key = Key(source: source, session: session, playbackKey: query.playbackKey, quality: quality.rawValue)
        guard let entry = misses[key] else { return nil }
        if entry.expiry > Date() { return entry.miss }
        misses[key] = nil
        return nil
    }

    /// Whether any tier holds a no-copy miss for the song
    /// (the quality panel's cross-tier read).
    func hasNoMatchMiss(source: String, session: String, query: AudioSourceQuery) -> Bool {
        let now = Date()
        return misses.contains { key, entry in
            guard key.source == source, key.session == session, key.playbackKey == query.playbackKey,
                  entry.expiry > now else { return false }
            if case .noMatch = entry.miss { return true }
            return false
        }
    }

    func remember(_ miss: AudioSourceMiss, source: String, session: String,
                  query: AudioSourceQuery, quality: AudioQuality) {
        let definite: Bool
        switch miss {
        case .noMatch, .noStream:
            definite = true
        case .timedOut:
            definite = false
        case .noPermission, .signatureExpired:
            return
        }
        store(miss, definite: definite, source: source, session: session, query: query, quality: quality)
    }

    func rememberTransient(source: String, session: String, query: AudioSourceQuery,
                           quality: AudioQuality) {
        store(.timedOut("插件暂时没有响应"), definite: false,
              source: source, session: session, query: query, quality: quality)
    }

    func clear(source: String, session: String, query: AudioSourceQuery, quality: AudioQuality) {
        misses[Key(source: source, session: session, playbackKey: query.playbackKey,
                   quality: quality.rawValue)] = nil
    }

    func removeAll() {
        misses.removeAll()
    }

    private func store(_ miss: AudioSourceMiss, definite: Bool, source: String, session: String,
                       query: AudioSourceQuery, quality: AudioQuality) {
        let now = Date()
        if misses.count > 500 { misses = misses.filter { $0.value.expiry > now } }
        let lifetime = definite ? Self.definiteLifetime : Self.transientLifetime
        misses[Key(source: source, session: session, playbackKey: query.playbackKey,
                   quality: quality.rawValue)] = (miss, now.addingTimeInterval(lifetime), definite)
    }
}

/// Remembers, for a while, that a platform has no copy of a song, so
/// skipping back and forth does not search every platform again.
actor AudioSourceFailureMemory {
    static let shared = AudioSourceFailureMemory()

    private struct Key: Hashable {
        let source: AudioSourceID
        let playbackKey: String
    }

    private var misses: [Key: (failure: AudioSourceResolver.Failure, expiry: Date)] = [:]

    func failure(_ source: AudioSourceID, _ query: AudioSourceQuery) -> AudioSourceResolver.Failure? {
        let key = Key(source: source, playbackKey: query.playbackKey)
        guard let miss = misses[key] else { return nil }
        if miss.expiry > Date() { return miss.failure }
        misses[key] = nil
        return nil
    }

    func remember(_ miss: AudioSourceMiss, source: AudioSourceID, _ query: AudioSourceQuery) {
        guard let lifetime = miss.lifetime else { return }
        let now = Date()
        if misses.count > 500 { misses = misses.filter { $0.value.expiry > now } }
        let classified = CodaChainResolveError.classify(miss, source: source)
        misses[Key(source: source, playbackKey: query.playbackKey)] = (
            .init(source: source, kind: classified.kind,
                  reason: miss.errorDescription ?? ""),
            now.addingTimeInterval(lifetime))
    }

    func removeAll() {
        misses.removeAll()
    }
}

/// Answers that arrive in any order, judged by the tier they serve:
/// the first one that meets the expected tier wins at once;
/// otherwise the best one (the earliest among equals) once every
/// source has answered or the window has passed, whichever comes
/// first.
///
/// Entries start in the order given, `initial` at first; one more
/// starts when an answer fails or falls short of the goal, or when
/// `hedge` seconds pass without one, so a quota is spent only as
/// far as needed.
///
/// A slow answer (`isSlow`: an encrypted file that has to be
/// downloaded whole before it plays) does not win at once even at
/// the expected tier: for `slowGrace` seconds the race looks on
/// for one that plays straight away.
enum QualityRace {
    /// How long a ready answer below the expected tier waits for a better one.
    static let window: TimeInterval = 6
    /// How long a ready answer that meets the tier waits for the spatial mix.
    static let spatialWindow: TimeInterval = 3
    /// How long a slow answer that meets the goal waits for a quick one.
    static let slowGrace: TimeInterval = 2
    /// How much earlier than the race around it a nested race ends,
    /// so its best answer arrives while the outer race still waits.
    static let nestedLead: TimeInterval = 0.2
    /// How often a waiting race looks at its deadline, which may be pulled in.
    static let deadlinePoll: Duration = .milliseconds(100)

    /// When a race stops waiting for a better tier. It can be pulled
    /// in, never pushed out. A race nested in another (the custom
    /// sources inside playback's race) follows the outer one's,
    /// `nestedLead` earlier, so the two never wait on each other.
    final class Deadline: @unchecked Sendable {
        private let lock = NSLock()
        private var end: ContinuousClock.Instant
        private let outer: Deadline?
        private let lead: Duration

        init(after seconds: TimeInterval, within outer: Deadline? = nil,
             lead: TimeInterval = QualityRace.nestedLead) {
            end = ContinuousClock.now + .seconds(max(0, seconds))
            self.outer = outer
            self.lead = .seconds(lead)
        }

        var instant: ContinuousClock.Instant {
            lock.lock()
            let own = end
            lock.unlock()
            guard let outer else { return own }
            return min(own, outer.instant - lead)
        }

        func pull(to instant: ContinuousClock.Instant) {
            lock.lock()
            end = min(end, instant)
            lock.unlock()
        }
    }

    enum Answer<T: Sendable>: Sendable {
        case found(T, AudioQuality?)
        /// The reason, and whatever the source returned that still matters.
        case failed(String, T?)
    }

    /// What a race is after: the slider's tier, whether the master
    /// tier must be the master tier （母带 stop) rather than the best
    /// on offer （总是最高， met by high-resolution lossless, where
    /// custom sources top out), and whether a spatial mix is wanted
    /// first (Cyanic's surround / dolby / atmos stops).
    struct Goal: Sendable, Equatable {
        var wanted: AudioQuality
        var strict = false
        var spatial = false

        /// Tiers that count as the spatial mix (Coda `.sky`):
        /// Cyanic's `.surround` and `.dolby`. The effect tier
        /// `.atmos` （高清臻音， Coda `.jyeffect`) is a different
        /// version of the song, not a spatial mix, so it never
        /// satisfies a spatial goal. (`QualityRaceSpatialTiers`
        /// keeps the wider legacy set for the desired-quality
        /// migration only.)
        static let spatialTiers: Set<AudioQuality> = [.surround, .dolby]

        /// Whether an answer that was the best for this goal is also
        /// the best for `other`: the same kind of goal, asking no
        /// higher a tier.
        func covers(_ other: Goal) -> Bool {
            strict == other.strict && spatial == other.spatial
                && AudioSourceTiers.rank(wanted) >= AudioSourceTiers.rank(other.wanted)
        }

        @MainActor static var current: Goal {
            // 期望音质： the current network's desired tier; the
            // `.highest` stop is the non-strict goal, and 优先全景声
            // asks for a spatial mix ahead of the tier.
            let settings = SettingsManager.shared
            let desired = settings.desiredQualityTier
            return Goal(wanted: desired.requestedQuality,
                        strict: desired != .highest,
                        spatial: settings.preferSpatialAudio)
        }

        /// The tier alone; the spatial mix is judged separately.
        func meetsTier(_ served: AudioQuality?) -> Bool {
            guard let served else { return false }
            let wantedRank = AudioSourceTiers.rank(wanted)
            let needed = strict ? wantedRank
                : min(wantedRank, AudioSourceTiers.rank(.hires))
            return AudioSourceTiers.rank(served) >= needed
        }

        /// Wins at once: the spatial mix when it is wanted, else the tier.
        func meets(_ served: AudioQuality?) -> Bool {
            guard let served else { return false }
            return spatial ? Self.spatialTiers.contains(served) : meetsTier(served)
        }
    }

    static func meets(_ served: AudioQuality?, wanted: AudioQuality) -> Bool {
        Goal(wanted: wanted).meets(served)
    }

    private enum Event<T: Sendable>: Sendable {
        case answered(Int, Answer<T>)
        case windowEnded
        /// No answer came for a while: start one more entry.
        case hedge(Int)
        /// A slow answer has waited long enough for a quick one.
        case graceEnded
        /// A below-floor answer has waited long enough for
        /// an at-floor one (fix166).
        case floorEnded
    }

    static func run<T: Sendable>(
        _ entries: [@Sendable () async -> Answer<T>],
        wanted: AudioQuality,
        window: TimeInterval = QualityRace.window,
        initial: Int = .max,
        hedge: TimeInterval? = nil,
        slowGrace: TimeInterval = QualityRace.slowGrace,
        isSlow: (@Sendable (T) -> Bool)? = nil
    ) async -> (winner: Int?, answers: [Answer<T>?]) {
        await run(entries, goal: Goal(wanted: wanted), window: window, initial: initial,
                  hedge: hedge, slowGrace: slowGrace, isSlow: isSlow)
    }

    /// When nothing wins at once: the spatial mix if it was wanted
    /// and came, then the first answer meeting the tier, then the
    /// highest tier.
    ///
    /// - Parameters:
    ///   - deadline: what the race goes by instead of `window`, when
    ///     shared with a race nested in one of the entries.
    ///   - catchUp: once the first `lead` entries have all answered
    ///     and one of them has a stream, the others have at most
    ///     `seconds` more to beat it, rather than the rest of the window.
    /// - Parameters:
    ///   - holdIndex: an entry whose answer is worth waiting
    ///     for even after another entry meets the goal below
    ///     `holdBelowRank` (fix166: in automatic mode at the
    ///     最高 stop, an official answer meeting only the
    ///     Hi-Res floor must not cut off the custom sources
    ///     still resolving the master tier). The held win is
    ///     released as soon as the held entry answers, the
    ///     window ends, or every entry has answered.
    ///   - holdBelowRank: served ranks below this are held;
    ///     an answer at or above it wins at once as before.
    static func run<T: Sendable>(
        _ entries: [@Sendable () async -> Answer<T>],
        goal: Goal,
        window: TimeInterval = QualityRace.window,
        deadline shared: Deadline? = nil,
        initial: Int = .max,
        hedge: TimeInterval? = nil,
        catchUp: (lead: Int, seconds: TimeInterval)? = nil,
        slowGrace: TimeInterval = QualityRace.slowGrace,
        isSlow: (@Sendable (T) -> Bool)? = nil,
        holdIndex: Int? = nil,
        holdBelowRank: Int? = nil,
        winRankFloor: Int? = nil,
        floorGrace: TimeInterval = 2.5
    ) async -> (winner: Int?, answers: [Answer<T>?]) {
        guard !entries.isEmpty else { return (nil, []) }
        let deadline = shared ?? Deadline(after: window)
        return await withTaskGroup(of: Event<T>.self) { group in
            var started = 0
            var hedgeRound = 0
            for index in 0..<min(max(1, initial), entries.count) {
                let entry = entries[index]
                group.addTask { .answered(index, await entry()) }
                started += 1
            }
            if let hedge, started < entries.count {
                let round = hedgeRound
                group.addTask {
                    try? await Task.sleep(nanoseconds: UInt64(max(0, hedge) * 1_000_000_000))
                    return .hedge(round)
                }
            }
            group.addTask {
                // The deadline may be pulled in while the race waits.
                let clock = ContinuousClock()
                while !Task.isCancelled {
                    let left = deadline.instant - clock.now
                    if left <= .zero { break }
                    try? await Task.sleep(for: min(left, QualityRace.deadlinePoll))
                }
                return .windowEnded
            }
            defer { group.cancelAll() }

            var answers: [Answer<T>?] = Array(repeating: nil, count: entries.count)
            var remaining = entries.count
            var best: (index: Int, rank: Int, servedRank: Int)?
            var windowEnded = false
            var graceStarted = false
            var graceEnded = false
            var floorStarted = false
            var floorEnded = false
            var leadAnswered = 0
            var caughtUp = false
            for await event in group {
                var startNext = 0
                switch event {
                case .answered(let index, let answer):
                    answers[index] = answer
                    remaining -= 1
                    if let catchUp, index < catchUp.lead { leadAnswered += 1 }
                    if case .found(let value, let served) = answer {
                        let slow = isSlow?(value) == true
                        let held = holdIndex != nil && index != holdIndex
                            && answers[holdIndex!] == nil
                            && (served.map(AudioSourceTiers.fineRank) ?? -1) < (holdBelowRank ?? Int.max)
                        // Below the win floor (fix166): meeting
                        // the goal's coarse floor is not enough
                        // for an instant win while a higher
                        // tier may still answer — the answer is
                        // tracked as best and released by the
                        // floor grace, the window, or the last
                        // answer.
                        let belowFloor = winRankFloor != nil
                            && (served.map(AudioSourceTiers.fineRank) ?? -1) < winRankFloor!
                        if goal.meets(served), !slow, !held, !belowFloor { return (index, answers) }
                        if belowFloor, goal.meets(served), !floorStarted {
                            floorStarted = true
                            group.addTask {
                                try? await Task.sleep(nanoseconds: UInt64(max(0, floorGrace) * 1_000_000_000))
                                return .floorEnded
                            }
                        }
                        // Only reached with the spatial mix wanted, or
                        // for a slow answer: one meeting the goal, then
                        // the tier, outranks every other one; a quick
                        // one beats a slow one of the same rank.
                        var rank = goal.meets(served) ? 200 : goal.meetsTier(served) ? 100
                            : (served.map(AudioSourceTiers.rank) ?? -1) * 2
                        if !slow { rank += 1 }
                        let servedRank = served.map(AudioSourceTiers.fineRank) ?? -1
                        // Equal race rank: the higher served tier
                        // wins (fix166 — a held official answer
                        // at the Hi-Res floor must not tie-win
                        // over the custom master tier).
                        if best == nil || rank > best!.rank
                            || (rank == best!.rank && servedRank > best!.servedRank) {
                            best = (index, rank, servedRank)
                        }
                        if slow, goal.meets(served), !graceStarted {
                            graceStarted = true
                            group.addTask {
                                try? await Task.sleep(nanoseconds: UInt64(max(0, slowGrace) * 1_000_000_000))
                                return .graceEnded
                            }
                            // Look for a quick one while the slow one waits.
                            startNext += 1
                        }
                    }
                    // A failure or an answer short of the goal: look further.
                    startNext += 1
                case .windowEnded:
                    windowEnded = true
                case .graceEnded:
                    graceEnded = true
                case .floorEnded:
                    floorEnded = true
                case .hedge(let round):
                    startNext = round == hedgeRound ? 1 : 0
                }
                if graceEnded, let best, best.rank >= 200 { return (best.index, answers) }
                // The held entry answered (either way): a held
                // goal-meeting win no longer waits (fix166).
                if let holdIndex, answers[holdIndex] != nil,
                   let best, best.rank >= 200 { return (best.index, answers) }
                if let catchUp, !caughtUp, best != nil,
                   leadAnswered >= min(catchUp.lead, entries.count) {
                    caughtUp = true
                    deadline.pull(to: ContinuousClock.now + .seconds(max(0, catchUp.seconds)))
                }
                for _ in 0..<startNext where started < entries.count && !(windowEnded && best != nil) {
                    let index = started
                    let entry = entries[index]
                    group.addTask { .answered(index, await entry()) }
                    started += 1
                    hedgeRound += 1
                    if let hedge, started < entries.count {
                        let round = hedgeRound
                        group.addTask {
                            try? await Task.sleep(nanoseconds: UInt64(max(0, hedge) * 1_000_000_000))
                            return .hedge(round)
                        }
                    }
                }
                if let best, floorEnded, best.rank >= 200 { return (best.index, answers) }
                if let best, windowEnded || remaining == 0 { return (best.index, answers) }
                if remaining == 0 { break }
            }
            return (best?.index, answers)
        }
    }
}
#endif
