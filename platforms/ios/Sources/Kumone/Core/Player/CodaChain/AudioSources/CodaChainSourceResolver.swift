#if os(iOS)
import Foundation

// CodaChain 播放链的音源层集成契约。播放链（双 deck 引擎）只依赖
// 本文件：解析、预取、按歌档位、最佳报价四件事都在这里收口；
// 平台接口（网易云 / QQ）只调用其既有公开解析接口，不改其代码。

/// Why a resolve is happening. Prefetch skips whole-file sources and
/// never waits on the foreground budget; a quality probe only reads
/// tiers and must not disturb playback state.
enum CodaChainResolvePurpose: Sendable, Equatable {
    case playback
    case prefetch
    case download
    case qualityProbe
}

/// A held reference to a cached file while it plays. The music cache
/// trims by LRU with a protected key; a lease marks the entry played
/// on release so a playing file is never the trim victim mid-song.
/// (MusicCacheManager has no retain API; the lease is the CodaChain
/// side of that contract — integration must pass the lease's
/// `playbackKey` as the protected key to `trim` / `clearAll`.)
struct CodaChainCacheLease: Sendable {
    let playbackKey: String
    let entryID: String
    let fileURL: URL
    /// The cache entry held, for the release stamp. Internal: the
    /// playback layer only needs the key / URL above.
    let entry: MusicCacheManager.Entry

    func release() async {
        await CodaChainCacheBridge.shared.releaseLease(self)
    }
}

/// One resolved, playable source — the contract's answer type.
struct ResolvedSource: Sendable {
    let url: URL
    /// Extra request headers the stream needs (empty for plain CDN links).
    let headers: [String: String]
    /// The tier actually served, when known.
    let quality: AudioQuality?
    /// The LX token served (`320k`, `flac`, …), when the source speaks tokens.
    let qualityToken: String?
    /// Bits per second, when reported.
    let bitrate: Int?
    /// Container / codec label (`flac`, `mp3`, …) when known.
    let format: String?
    let sourceID: AudioSourceID
    /// Plays from disk (download or music cache); no network, no signature.
    let isLocal: Bool
    /// Held while a cached file plays; nil for remote streams and downloads.
    let cacheLease: CodaChainCacheLease?
    /// When the signed address stops working, when the source says.
    let expiresAt: Date?
    /// A preview fragment. Only returned when nothing full-length answered.
    let isTrial: Bool
    /// The script / platform / tier that gave the address (custom sources).
    let pin: CustomSourcePin?
    /// Third-party priority's official fallback produced
    /// this stream (fix166): a prepared fallback is not
    /// reused at playback start — the custom sources get
    /// one user-priority re-ask first.
    var officialFallback = false

    var displayName: String { pin.map { "\($0.sourceName) · \($0.platformName)" } ?? sourceID.displayName }
}

/// Why a resolve failed, split finely enough for the source picker
/// to grey out tiers with a reason and for the player to roll back
/// (retry another source vs. stop): a signature that expired is
/// worth one re-resolve, no permission is not, a network failure
/// ends the prefetch window but not the song.
enum CodaChainResolveError: Error, LocalizedError, Sendable {
    /// The signed address was refused as expired / invalid signature
    /// (HTTP 401/403 with an expiry-shaped answer, QQ vkey expiry).
    /// Re-resolving the same source once is worthwhile.
    case signatureExpired(source: AudioSourceID, reason: String)
    /// The account may not play this song/tier (VIP, paid album, no
    /// copyright, region). Retrying the same source is pointless.
    case noPermission(source: AudioSourceID, reason: String)
    /// Transport failed (DNS, connect, TLS, timeout mid-body).
    case networkFailure(reason: String)
    /// The source has no copy of the same recording.
    case noMatch(source: AudioSourceID)
    /// The source has the recording but gave no full stream.
    case noStream(source: AudioSourceID, reason: String)
    /// The source did not answer in its budget.
    case timeout(source: AudioSourceID)
    /// An encrypted file could not be made playable.
    case decryptFailed(reason: String)
    /// Nothing is enabled that could be asked.
    case noSourceAvailable
    /// Third-party mode with no enabled custom source: the
    /// listener can fix this (import a source, or switch the
    /// source mode), so it is presented as guidance, never as
    /// a resolve failure (fix166).
    case noCustomSourceEnabled
    case cancelled
    /// Every asked source failed; carries each one's reason, in
    /// preference order, for the failure sheet.
    case allSourcesFailed([SourceFailure])

    struct SourceFailure: Sendable, Equatable {
        let source: AudioSourceID
        let kind: Kind
        let reason: String
    }

    enum Kind: String, Sendable, Equatable, Hashable {
        case signatureExpired
        case noPermission
        case network
        case noMatch
        case noStream
        case timeout
        case decryptFailed
        case other

        /// Short label for the picker's greyed-out rows.
        var panelLabel: String {
            switch self {
            case .signatureExpired: return "链接已过期"
            case .noPermission: return "无播放权限"
            case .network: return "网络失败"
            case .noMatch: return "无此歌曲"
            case .noStream: return "无完整音源"
            case .timeout: return "查找超时"
            case .decryptFailed: return "解密失败"
            case .other: return "不可用"
            }
        }
    }

    var kind: Kind {
        switch self {
        case .signatureExpired: return .signatureExpired
        case .noPermission: return .noPermission
        case .networkFailure: return .network
        case .noMatch: return .noMatch
        case .noStream: return .noStream
        case .timeout: return .timeout
        case .decryptFailed: return .decryptFailed
        case .noSourceAvailable, .noCustomSourceEnabled, .cancelled, .allSourcesFailed: return .other
        }
    }

    /// True only for the `.cancelled` case (Kind folds it into
    /// `.other`, so cancellation checks must not go through `kind`).
    var isCancelled: Bool {
        if case .cancelled = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .signatureExpired(let source, let reason):
            return "\(source.displayName)：\(reason)"
        case .noPermission(let source, let reason):
            return "\(source.displayName)：\(reason)"
        case .networkFailure(let reason):
            return reason
        case .noMatch(let source):
            return "\(source.displayName)：没有找到同一首歌"
        case .noStream(let source, let reason):
            return "\(source.displayName)：\(reason)"
        case .timeout(let source):
            return "\(source.displayName)：查找超时"
        case .decryptFailed(let reason):
            return "加密文件无法播放：\(reason)"
        case .noSourceAvailable:
            return "没有可用的音源"
        case .noCustomSourceEnabled:
            return "第三方模式下没有启用的自定义音源，请到设置-自定义源管理导入，或切换音源模式"
        case .cancelled:
            return "请求被取消"
        case .allSourcesFailed(let failures):
            guard let first = failures.first else { return "没有可用的音源" }
            return failures.prefix(3)
                .map { "\($0.source.displayName)：\($0.reason)" }
                .joined(separator: "；") + (failures.count > 3 ? "（\(first.source.displayName) 等）" : "")
        }
    }

    /// Classifies an arbitrary error from a platform client / LX
    /// layer into the contract's kinds. Signature expiry is judged
    /// from HTTP status plus expiry-shaped wording; permission from
    /// VIP / copyright wording and the platforms' refusal codes.
    static func classify(_ error: Error, source: AudioSourceID) -> CodaChainResolveError {
        if error is CancellationError { return .cancelled }
        if let chain = error as? CodaChainResolveError { return chain }
        if let miss = error as? AudioSourceMiss {
            switch miss {
            case .noMatch: return .noMatch(source: source)
            case .noStream(let reason): return .noStream(source: source, reason: reason)
            case .noPermission(let reason): return .noPermission(source: source, reason: reason)
            case .signatureExpired(let reason): return .signatureExpired(source: source, reason: reason)
            case .timedOut: return .timeout(source: source)
            }
        }
        let reason = PlaybackFailure.describe(error)
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorTimedOut: return .timeout(source: source)
            case NSURLErrorCancelled: return .cancelled
            default: return .networkFailure(reason: reason)
            }
        }
        if let status = StreamAttempts.refusalStatus(error) {
            if status == 401 || status == 403 {
                if Self.looksExpired(reason) {
                    return .signatureExpired(source: source, reason: reason)
                }
                return .noPermission(source: source, reason: reason)
            }
            if status == 404 { return .noMatch(source: source) }
            if status == 408 || status == 429 || status >= 500 {
                return .networkFailure(reason: reason)
            }
        }
        if Self.looksExpired(reason) {
            return .signatureExpired(source: source, reason: reason)
        }
        if Self.looksNoPermission(reason) {
            return .noPermission(source: source, reason: reason)
        }
        return .noStream(source: source, reason: reason)
    }

    private static func looksExpired(_ reason: String) -> Bool {
        let text = reason.lowercased()
        return ["过期", "失效", "签名", "expired", "expire", "signature", "invalid sign", "vkey"]
            .contains { text.contains($0) }
    }

    private static func looksNoPermission(_ reason: String) -> Bool {
        let text = reason.lowercased()
        return ["vip", "会员", "付费", "购买", "版权", "下架", "需要登录", "未登录",
                "没有播放权限", "无权限", "permission", "copyright", "region"]
            .contains { text.contains($0) }
    }
}

/// The best tier the sources had for a song at the current goal, as
/// the last full resolution found it (`BestOfferMemory`).
struct BestOffer: Sendable, Equatable {
    let quality: AudioQuality?
    let qualityToken: String?
    let checkedAt: Date
    /// Lowest rank a local copy needs to be as good as anything the
    /// sources had; a local file at or above it plays without a race.
    let floorRank: Int
}

/// The one entry point the CodaChain playback layer uses for audio
/// sources. Local copies (download, then music cache at the best
/// offer) answer first; otherwise every enabled source races for
/// the expected tier (`PlaybackSourceResolver` + `QualityRace`),
/// and the winner is recorded so the next play can stay local.
@MainActor
final class CodaChainSourceResolver {
    static let shared = CodaChainSourceResolver()

    private let prefetcher = CodaChainQueuePrefetcher()
    /// Per-song stream-failure bookkeeping for the playing song.
    let streamAttempts = StreamAttempts()

    // MARK: - Shared prefetch answer cache (fix223 item X4)
    //
    // Four paths resolve the same upcoming track at
    // prefetch purpose: PlayerService's next-track
    // pre-resolve, the LX readiness ladder, the queue
    // prefetcher's window, and the AutoMix coordinator's
    // incoming resolve. Before this cache each raced the
    // sources on its own (the prefetcher through a
    // private table, the ladder through its gate), so
    // one track could pay two or three full races in
    // the same handoff window. All four now ask here:
    // a fresh answer is returned as-is, an in-flight
    // race is joined, and only a genuine miss starts a
    // new race. Playback-purpose resolves deliberately
    // bypass the cache (stream-failure exclusions and
    // the official-fallback re-ask semantics live on
    // that path; the playback bottom line is unchanged).
    // Only remote answers are cached: a local answer
    // may carry a cache lease, and a lease must have
    // exactly one holder.
    private struct SharedAnswerKey: Hashable {
        let playbackKey: String
        let qualityTier: String
        let sourceScope: String
    }

    private struct SharedAnswer {
        let source: ResolvedSource
        let deadline: Date
    }

    private var sharedAnswers: [SharedAnswerKey: SharedAnswer] = [:]
    private var sharedAnswerOrder: [SharedAnswerKey] = []
    // fix227 item 4: graded negative answers beside
    // the positive ones, so a track every source
    // refused is not re-raced by each of the four
    // paths in turn. Lifetimes follow Coda's
    // `AudioSourceFailureMemory`: noMatch 10 minutes
    // (the recording is not there), noStream and
    // noPermission 60 seconds (account state can
    // change). Playback-purpose resolves bypass this
    // cache entirely, so a user tap is never refused
    // by a remembered miss.
    private struct SharedFailure {
        let error: CodaChainResolveError
        let deadline: Date
    }

    private var sharedFailures: [SharedAnswerKey: SharedFailure] = [:]
    private var sharedFailureOrder: [SharedAnswerKey] = []

    private static let maximumSharedFailures = 64
    private var sharedInFlight: [SharedAnswerKey: Task<ResolvedSource, Error>] = [:]

    /// Retained shared answers cap; the window only
    /// ever needs the current handoff pair plus reorder
    /// churn, mirroring the prefetcher's own bound.
    private static let maximumSharedAnswers = 32

    private init() {}

    private func sharedKey(track: Track, quality: AudioQuality) -> SharedAnswerKey {
        SharedAnswerKey(
            playbackKey: track.playbackKey,
            qualityTier: quality.menuTier.rawValue,
            sourceScope: SettingsManager.shared.playbackSourceMode.rawValue)
    }

    /// Reuse lifetime for one shared answer: the
    /// source's stated expiry minus a 30 s safety
    /// margin, capped at 30 minutes; 10 minutes when
    /// no expiry is stated (same口径 as the prefetcher
    /// table this cache now fronts).
    private static func sharedLifetime(of source: ResolvedSource) -> TimeInterval {
        guard let expiresAt = source.expiresAt else { return 10 * 60 }
        return min(max(expiresAt.timeIntervalSinceNow - 30, 0), 30 * 60)
    }

    /// A fresh shared answer for this track, if one is
    /// cached. Synchronous peek for callers that keep
    /// their own scheduling (the prefetcher's window
    /// worker consults this before starting its task).
    func cachedSharedAnswer(track: Track, quality: AudioQuality,
                            path: ResolveSharedPath) -> ResolvedSource? {
        let key = sharedKey(track: track, quality: quality)
        guard let answer = sharedAnswers[key] else {
            // A peek miss is not counted: the caller is
            // about to ask `resolveSharedPrefetch`, which
            // records the miss (or join) once.
            return nil
        }
        guard Date() < answer.deadline else {
            sharedAnswers[key] = nil
            sharedAnswerOrder.removeAll { $0 == key }
            return nil
        }
        BatteryUsageStore.shared.recordResolveShared(
            path: path, hit: true, join: false)
        return answer.source
    }

    /// Resolves a track at prefetch purpose through the
    /// shared answer cache: cache hit returns at once,
    /// an in-flight race for the same key is joined,
    /// otherwise one race runs and its remote answer is
    /// cached for the other three paths.
    func resolveSharedPrefetch(track: Track, quality: AudioQuality,
                               path: ResolveSharedPath) async throws -> ResolvedSource {
        let key = sharedKey(track: track, quality: quality)
        if let answer = sharedAnswers[key], Date() < answer.deadline {
            BatteryUsageStore.shared.recordResolveShared(
                path: path, hit: true, join: false)
            return answer.source
        }
        if let failure = sharedFailures[key] {
            if Date() < failure.deadline {
                BatteryUsageStore.shared.recordResolveShared(
                    path: path, hit: false, join: false, negative: true)
                throw failure.error
            }
            sharedFailures[key] = nil
            sharedFailureOrder.removeAll { $0 == key }
        }
        if let running = sharedInFlight[key] {
            BatteryUsageStore.shared.recordResolveShared(
                path: path, hit: false, join: true)
            return try await running.value
        }
        // fix227 item 1: on a metered path no new
        // prefetch race starts. Cached answers above
        // cost no network and still serve; playback
        // resolves never reach this cache. The four
        // paths share this one gate.
        if prefetcher.isMeteredNow {
            BatteryUsageStore.shared.recordMeteredGateSkip(gate: "共查")
            throw CodaChainResolveError.networkFailure(
                reason: "计量网络门控：预取暂停")
        }
        BatteryUsageStore.shared.recordResolveShared(
            path: path, hit: false, join: false)
        let task = Task<ResolvedSource, Error> { @MainActor in
            try await CodaChainCustomSourcePriority.$current
                .withValue(.prefetch) {
                    try await self.resolve(
                        track: track, quality: quality, purpose: .prefetch)
                }
        }
        sharedInFlight[key] = task
        defer { sharedInFlight[key] = nil }
        do {
            let source = try await task.value
            storeSharedAnswer(source, for: key)
            return source
        } catch {
            storeSharedFailure(error, for: key)
            throw error
        }
    }

    /// Remembers a race failure at its graded
    /// lifetime (fix227 item 4); transient failures
    /// (network, timeout, signature, decrypt,
    /// cancellation) are not remembered — the next
    /// ask may well succeed.
    private func storeSharedFailure(_ error: Error, for key: SharedAnswerKey) {
        guard let resolveError = error as? CodaChainResolveError,
              let lifetime = Self.negativeLifetime(of: resolveError) else { return }
        sharedFailures[key] = SharedFailure(
            error: resolveError,
            deadline: Date().addingTimeInterval(lifetime))
        sharedFailureOrder.removeAll { $0 == key }
        sharedFailureOrder.append(key)
        while sharedFailureOrder.count > Self.maximumSharedFailures {
            let evicted = sharedFailureOrder.removeFirst()
            sharedFailures[evicted] = nil
        }
    }

    private static func negativeLifetime(of error: CodaChainResolveError) -> TimeInterval? {
        switch error {
        case .noMatch:
            return 10 * 60
        case .noStream, .noPermission:
            return 60
        case .allSourcesFailed(let failures):
            let kinds = Set(failures.map(\.kind))
            if kinds == [.noMatch] { return 10 * 60 }
            if kinds.isSubset(of: [.noMatch, .noStream, .noPermission]),
               !kinds.isEmpty {
                return 60
            }
            return nil
        case .signatureExpired, .networkFailure, .timeout,
             .decryptFailed, .noSourceAvailable,
             .noCustomSourceEnabled, .cancelled:
            return nil
        }
    }

    private func storeSharedAnswer(_ source: ResolvedSource, for key: SharedAnswerKey) {
        // Local answers can carry a cache lease with a
        // single-holder contract; they are also cheap
        // to re-resolve from disk. Only remote answers
        // (the ones that cost a race) are shared.
        guard !source.isLocal, source.cacheLease == nil else { return }
        sharedAnswers[key] = SharedAnswer(
            source: source,
            deadline: Date().addingTimeInterval(Self.sharedLifetime(of: source)))
        sharedAnswerOrder.removeAll { $0 == key }
        sharedAnswerOrder.append(key)
        while sharedAnswerOrder.count > Self.maximumSharedAnswers {
            let evicted = sharedAnswerOrder.removeFirst()
            sharedAnswers[evicted] = nil
        }
    }

    /// Drops one shared answer (a stream failure proved
    /// the address dead); the next ask re-races.
    func forgetSharedAnswer(track: Track, quality: AudioQuality) {
        let key = sharedKey(track: track, quality: quality)
        sharedAnswers[key] = nil
        sharedAnswerOrder.removeAll { $0 == key }
        sharedFailures[key] = nil
        sharedFailureOrder.removeAll { $0 == key }
    }

    /// Resolves one track to a playable source.
    ///
    /// - Throws: `CodaChainResolveError` — signature expiry, no
    ///   permission and network failure are distinct cases so the
    ///   caller can retry, roll back, or report accurately.
    func resolve(track: Track, quality: AudioQuality,
                 purpose: CodaChainResolvePurpose = .playback) async throws -> ResolvedSource {
        let resolution = await PlaybackSourceResolver.resolve(
            track, quality: quality, purpose: purpose,
            excluding: purpose == .playback ? streamAttempts.excluded : [])
        if let source = resolution.source {
            if purpose == .playback {
                streamAttempts.resolved(resolution.attemptedSources)
            }
            return source
        }
        throw resolution.error
    }

    /// A `playable()` failure, classified honestly: only a
    /// decryption failure is `decryptFailed`; a network or
    /// key-fetch failure keeps its own kind.
    private static func playableFailure(_ error: Error,
                                        source: AudioSourceID) -> CodaChainResolveError {
        if error is CodaChainEncryptedAudio.Failure
            || error is CodaChainQMCDecryptor.Failure
            || error is CodaChainQishuiAudioError {
            return .decryptFailed(reason: PlaybackFailure.describe(error))
        }
        return CodaChainResolveError.classify(error, source: source)
    }

    /// Resolves through one named source (the picker's switch-to
    /// action, or a tier change on that source).
    func resolve(track: Track, source id: AudioSourceID,
                 quality: AudioQuality) async throws -> ResolvedSource {
        let resolution = await AudioSourceResolver.resolve(track, source: id, quality: quality)
        guard let resolved = resolution.source else {
            guard !resolution.failures.isEmpty else {
                throw CodaChainResolveError.noSourceAvailable
            }
            throw CodaChainResolveError.allSourcesFailed(resolution.failures.map {
                .init(source: $0.source, kind: $0.kind, reason: $0.reason)
            })
        }
        let playable: ResolvedAudioSource
        do {
            playable = try await resolved.playable()
        } catch {
            throw Self.playableFailure(error, source: resolved.id)
        }
        return await CodaChainCacheBridge.shared.resolvedSource(
            from: playable, track: track, requestedQuality: quality)
    }

    /// Warms the cache (and the LX resolve cache) for one upcoming
    /// track. Fire-and-forget from the caller's side; failures only
    /// consume the slot.
    func prefetch(track: Track, quality: AudioQuality) async {
        await prefetcher.prefetch(
            track: track, quality: quality,
            sourceScope: SettingsManager.shared.playbackSourceMode.rawValue)
    }

    /// Drives the prefetcher's order-settled gate
    /// (fix222 item 9): window work waits for the
    /// smart-order pick to settle; manual targets are
    /// exempt.
    func setPrefetchOrderSettled(_ settled: Bool,
                                 manualExemptKeys: Set<String> = []) {
        prefetcher.setOrderSettled(
            settled, manualExemptKeys: manualExemptKeys)
    }

    /// Power recovered (fix222): resume prefetch work
    /// deferred by the low-power/thermal limit.
    func notePowerRecovered() {
        prefetcher.notePowerStateRecovered()
    }

    /// Offers a prefetch window (current + upcoming) to the bounded
    /// prefetcher. `held` pauses new starts while playback buffers.
    func updatePrefetchWindow(current: Track?, upcoming: [Track],
                              quality: AudioQuality, held: Bool = false) {
        prefetcher.update(
            current.map {
                CodaChainPrefetchRequest(
                    currentKey: $0.playbackKey, upcoming: upcoming,
                    quality: quality,
                    sourceScope: SettingsManager.shared
                        .playbackSourceMode.rawValue,
                    pendingKeys: Set(DownloadManager.shared.activeDownloads.keys))
            },
            held: held)
    }

    /// Whether the prefetch window may run now (Coda
    /// `QueuePrefetcher.permits`): the playback layer cancels
    /// the window when this turns false.
    var prefetchPermitted: Bool { prefetcher.permitsNow }

    /// Whether the current path is metered (fix227
    /// item 1): the LX pre-resolve and the AutoMix
    /// analysis download consult this before starting
    /// network work that playback does not need.
    var meteredNow: Bool { prefetcher.isMeteredNow }

    /// The own platform's official tiers for the picker.
    func officialQualities(track: Track) async -> PlaybackSourceResolver.SectionResult {
        await PlaybackSourceResolver.officialQualities(track: track)
    }

    /// One other platform's tiers for the picker.
    func platformQualities(track: Track, source id: AudioSourceID) async -> PlaybackSourceResolver.SectionResult {
        await PlaybackSourceResolver.platformQualities(track: track, source: id)
    }

    /// The local copies' picker rows.
    func localQualities(track: Track) async -> [SourceQualityOption] {
        await PlaybackSourceResolver.localQualities(track: track)
    }

    /// Resolves one named custom pin (the picker's custom-row
    /// pick), playable and cache-bridged like any resolution.
    func resolvePin(track: Track, pin: CustomSourcePin) async throws -> ResolvedSource {
        let stream = try await LXHostCoordinator.shared.resolvePin(
            query: AudioSourceQuery(track: track), pin: pin)
        let resolved = ResolvedAudioSource(id: .custom, stream: stream)
        let playable: ResolvedAudioSource
        do {
            playable = try await resolved.playable()
        } catch {
            throw Self.playableFailure(error, source: .custom)
        }
        return await CodaChainCacheBridge.shared.resolvedSource(
            from: playable, track: track, requestedQuality: pin.quality)
    }

    /// The remembered best offer for the song at the current goal,
    /// or nil when nothing recent is known.
    func bestOffer(track: Track) async -> BestOffer? {
        await BestOfferMemory.shared.bestOffer(
            playbackKey: track.playbackKey, goal: QualityRace.Goal.current)
    }

    /// Preloads the LX hosts so the first tap does not pay script
    /// evaluation + init (see `LXHostCoordinator`).
    func warmUpLXHosts() {
        LXHostCoordinator.shared.warmUp()
    }

    /// The playing stream failed: bookkeep the exclusion / pin
    /// retry so the next `resolve` steps to another candidate.
    func streamFailed(_ source: ResolvedSource, track: Track, error: Error?) async {
        // fix223 item X4: a failed stream invalidates
        // any shared answer for this track — the next
        // prefetch ask must re-race, not reuse the
        // address that just failed.
        for key in sharedAnswers.keys where key.playbackKey == track.playbackKey {
            sharedAnswers[key] = nil
            sharedAnswerOrder.removeAll { $0 == key }
        }
        if CodaChainHostCooldown.isTransportFailure(error) {
            CodaChainHostCooldown.shared.noteFailure(host: source.url.host)
        }
        await streamAttempts.streamFailed(
            source.sourceID, pin: source.pin, track: track, error: error,
            host: source.url.host)
    }

    /// A new song starts with every source available.
    func resetStreamAttempts() {
        streamAttempts.reset()
    }
}
#endif

/// A pick in the source picker (Coda `PlaybackSourceChoice`):
/// what the listener chose, landed by `PlayerService`.
enum PlaybackSourceChoice: Sendable, Equatable, Hashable {
    case official(AudioQuality)
    case platform(AudioSourceID, AudioQuality)
    case custom(CustomSourcePin)
    case downloaded
    case cached

    /// The success line (Coda `switchedMessage`).
    func switchedMessage(quality: AudioQuality?) -> String {
        let tier = quality.map { "（\($0.unifiedName)）" } ?? ""
        switch self {
        case .official:
            return "已切换到官方音源\(tier)"
        case .platform(let id, _):
            return "已切换到\(id.displayName)\(tier)"
        case .custom(let pin):
            return "已切换到\(pin.sourceName) · \(pin.platformName)\(tier)"
        case .downloaded:
            return "已切换到已下载的文件\(tier)"
        case .cached:
            return "已切换到已缓存的文件\(tier)"
        }
    }
}
