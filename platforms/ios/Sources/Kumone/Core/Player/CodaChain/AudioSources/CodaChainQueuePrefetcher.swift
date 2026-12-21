#if os(iOS)
import Foundation
import Network
import UIKit

// 移植自 Coda 0.1.7 `QueuePrefetcher.swift`。适配点：
// - 类名 `CodaChainQueuePrefetcher`（旧链同名类已退役）；
//   窗口限额与网络许可沿用旧链的 `AutoMixPrefetchLimits`
//   与 permits 规则，随本文件一并保留。
// - 字节落盘走 `MusicCacheManager.prefetchDownload`（既有 API），
//   不再自带下载/解密/入册管线；网易云 CDN 双子机切换在交付前
//   用 `NeteaseCDNHost.preferred` 改写。
// - 解析答案缓存（found 3 分钟 / missing 10 分钟）、generation
//   检查、held（缓冲时暂停新启动）语义与 Coda 一致。

/// The bounded prefetch window: at most `tracks` songs whose
/// durations sum to at most `seconds`, capped at `bytes` on
/// disk. Carried over from the retired chain unchanged.
struct AutoMixPrefetchLimits: Equatable, Sendable {
    var tracks = 5
    var seconds: TimeInterval = 20 * 60
    var bytes: Int64 = 100_000_000

    /// The bounded window over `candidates`: at most
    /// `tracks` songs whose durations sum to at most
    /// `seconds`. A candidate with an unknown duration
    /// ends the window rather than being guessed at.
    func window(_ candidates: [Track]) -> [Track] {
        var result: [Track] = []
        var duration: TimeInterval = 0
        for track in candidates {
            guard result.count < tracks, track.duration.isFinite, track.duration > 0,
                  duration + track.duration <= seconds else { break }
            result.append(track)
            duration += track.duration
        }
        return result
    }
}

/// One prefetch window's identity: the playing track and the
/// upcoming tracks it was computed for.
struct CodaChainPrefetchRequest: Equatable, Sendable {
    let currentKey: String
    let upcoming: [Track]
    let quality: AudioQuality
    /// The source scope the window resolves under
    /// (playback source mode, fix222 item 4): part of
    /// the resolution cache key, so an answer resolved
    /// under one mode is never reused under another.
    var sourceScope: String = "" 
    /// Tracks with an explicit download in flight: the background
    /// download owns them, the window skips them (Coda
    /// `pendingDownloadTrackIDs`). Not part of `==`: a pending
    /// change restarts an idle window instead of replacing it.
    var pendingKeys: Set<String> = []

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.currentKey == rhs.currentKey
            && lhs.upcoming.map(\.playbackKey) == rhs.upcoming.map(\.playbackKey)
            && lhs.quality == rhs.quality
            && lhs.sourceScope == rhs.sourceScope
    }
}

/// Where one upcoming song can be fetched from.
struct CodaChainPrefetchSource: Sendable {
    let url: URL
    let servedQuality: String?
    let providerLabel: String?
    let sourceLabel: String?
    let platform: String?
    var headers: [String: String] = [:]
    var expiresAt: Date? = nil
}

/// Fills the music cache with the next few songs while the network
/// is free, so the queue keeps playing when it is not and the
/// AutoMix handoff finds both files local. One bounded worker;
/// every await is followed by a generation check so a late answer
/// cannot start work for a replaced queue.
@MainActor
final class CodaChainQueuePrefetcher {
    typealias Resolver = @MainActor (Track, AudioQuality) async -> CodaChainPrefetchSource?

    private let limits: AutoMixPrefetchLimits
    private let resolver: Resolver
    private let isDownloaded: @MainActor (Track) -> Bool

    private var request: CodaChainPrefetchRequest?
    private var pendingKeys: Set<String> = []
    private var generation = 0
    private var worker: Task<Void, Never>?
    private var windowBytes: Int64 = 0
    private var visitedKeys: Set<String> = []
    private var windowStopped = false
    /// Buffering holds the window: no new song is started, but
    /// nothing is thrown away either, so a seek or a song change
    /// does not restart it.
    private var held = false
    private var resolutions: [ResolutionKey: Resolution] = [:]
    private(set) var completedKeys: [String] = []
    /// Order-settled gate (fix222 item 9): while the
    /// smart-order pick for the current track is still
    /// undecided, window work for non-exempt tracks
    /// waits, so a pick cannot discard downloads that
    /// were started for the displaced next track.
    /// Manual targets (play-next) are exempt. Defaults
    /// to settled so callers that never drive the gate
    /// keep the old behaviour.
    private(set) var orderSettled = true
    private var manualExemptKeys: Set<String> = []
    private var deferredSingles:
        [(track: Track, quality: AudioQuality, sourceScope: String)] = []
    /// Window identity whose power deferral was
    /// already counted, so worker restarts against
    /// the same window do not inflate the count.
    private var powerDeferralRecordedKey: String?
    /// fix227 item 1: the window key whose metered
    /// stop was already counted, so one window stopped
    /// by the gate counts once in the battery report.
    private var meteredStopRecordedKey: String?

    private struct ResolutionKey: Hashable {
        let playbackKey: String
        let quality: String
        /// Source scope (fix222 item 4): track + quality
        /// + source identify a reusable answer.
        let sourceScope: String
    }

    /// One song's answer from the sources, shared by every worker
    /// that asks for it. A resolve races several scripts and
    /// platforms at once; one cut short by a seek, a song change
    /// or buffering would otherwise start over from scratch.
    private enum Resolution {
        case running(Task<CodaChainPrefetchSource?, Never>, startedAt: TimeInterval)
        case finished(CodaChainPrefetchSource?, deadline: TimeInterval)
    }

    /// How long an answer is reused (fix222 item 4).
    /// Signed stream addresses from the platform CDNs
    /// and LX sources typically stay valid for one to
    /// several hours; when the source states an expiry
    /// the answer is kept until 30 s before it, capped
    /// at 30 minutes so a stale pin never outlives a
    /// listening session's source state. Without a
    /// stated expiry the conservative default is
    /// 10 minutes. A song no source can prefetch is not
    /// asked again for 10 minutes. A download refused
    /// as a bad response drops the answer immediately
    /// (signature expiry), so reuse never loops on a
    /// dead address.
    static let foundLifetime: TimeInterval = 10 * 60
    static let foundLifetimeCap: TimeInterval = 30 * 60
    static let missingLifetime: TimeInterval = 10 * 60
    /// Retained answers cap (fix222 item 4): answers
    /// for tracks that left the window stay reusable
    /// across reorder churn, bounded so a long session
    /// cannot accumulate them without limit.
    static let maximumRetainedResolutions = 32
    /// Running resolves kept alive across a window
    /// change; older ones are cancelled.
    static let maximumRetainedRunning = 4

    private let pathMonitor = NWPathMonitor()
    private var pathConnected = true
    private var pathExpensive = false
    private var pathConstrained = false
    private var pathMonitorStarted = false

    init(limits: AutoMixPrefetchLimits = AutoMixPrefetchLimits(),
         resolver: @escaping Resolver = CodaChainQueuePrefetcher.resolveSongURL,
         isDownloaded: @escaping @MainActor (Track) -> Bool = {
             DownloadManager.shared.record(for: $0) != nil
         }) {
        self.limits = limits
        self.resolver = resolver
        self.isDownloaded = isDownloaded
    }

    /// Only a free, unmetered network and a device not saving
    /// power fill the cache ahead of time (Coda `permits`).
    nonisolated static func permits(connected: Bool, expensive: Bool,
                                    constrained: Bool, lowPower: Bool) -> Bool {
        connected && !expensive && !constrained && !lowPower
    }

    /// Whether the window may run now; the playback layer
    /// cancels the window when this turns false (Coda
    /// `updatePrefetch`).
    var permitsNow: Bool {
        Self.permits(
            connected: pathConnected, expensive: pathExpensive,
            constrained: pathConstrained,
            lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    /// fix227 item 1: the metered-network gate's single
    /// source — expensive (cellular/hotspot) or
    /// constrained (Low Data Mode) path. The first
    /// ask starts the path monitor so callers that
    /// never drove `update` still get a live answer.
    var isMeteredNow: Bool {
        startPathMonitorIfNeeded()
        return pathExpensive || pathConstrained
    }

    private func startPathMonitorIfNeeded() {
        guard !pathMonitorStarted else { return }
        pathMonitorStarted = true
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied
            let expensive = path.isExpensive
            let constrained = path.isConstrained
            Task { @MainActor in
                guard let self else { return }
                let wasMetered = self.pathExpensive || self.pathConstrained
                self.pathConnected = connected
                self.pathExpensive = expensive
                self.pathConstrained = constrained
                // fix227 item 1: leaving a metered path
                // resumes a window the gate stopped, the
                // same way power recovery does.
                if wasMetered, !expensive, !constrained,
                   let request = self.request, self.worker == nil,
                   !self.windowStopped, !self.held {
                    self.startWorker(request)
                }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "cyanic.codaChainPrefetch.path"))
    }

    /// - Parameter held: playback is buffering. The window keeps
    ///   its place and the song in hand, and goes on once released.
    func update(_ next: CodaChainPrefetchRequest?, held: Bool = false) {
        startPathMonitorIfNeeded()
        // Pending explicit downloads are handled by the download
        // queue; their change restarts an idle window (Coda).
        let pending = next?.pendingKeys ?? []
        let pendingChanged = pending != pendingKeys
        pendingKeys = pending
        let released = self.held && !held
        self.held = held
        if next == request {
            // An active worker rechecks eligibility after its
            // current song. An idle window resumes with its
            // original byte/track accounting.
            if pendingChanged || released, let next, worker == nil,
               !windowStopped, !held {
                startWorker(next)
            }
            return
        }
        cancel()
        request = next
        completedKeys = []
        windowBytes = 0
        visitedKeys = next.map { Set([$0.currentKey]) } ?? []
        windowStopped = false
        guard let next else { return }
        retainResolutions(
            keeping: Set(next.upcoming.map(\.playbackKey)),
            quality: next.quality, sourceScope: next.sourceScope)
        guard !held else { return }
        startWorker(next)
    }

    /// Drives the order-settled gate (fix222 item 9).
    /// Settling restarts a gated window and drains
    /// deferred single-track prefetches.
    func setOrderSettled(_ settled: Bool,
                         manualExemptKeys: Set<String> = []) {
        orderSettled = settled
        self.manualExemptKeys = manualExemptKeys
        guard settled else { return }
        let singles = deferredSingles
        deferredSingles = []
        for single in singles {
            Task { [weak self] in
                await self?.prefetch(
                    track: single.track, quality: single.quality,
                    sourceScope: single.sourceScope)
            }
        }
        if let request, worker == nil, !windowStopped, !held {
            startWorker(request)
        }
    }

    private func gateAllows(_ track: Track) -> Bool {
        orderSettled || manualExemptKeys.contains(track.playbackKey)
    }

    func cancel() {
        generation += 1
        request = nil
        worker?.cancel()
        worker = nil
    }

    /// Single-track prefetch (the contract's `prefetch`): resolve
    /// and store one song now, through the same answer cache the
    /// window uses.
    func prefetch(track: Track, quality: AudioQuality,
                  sourceScope: String = "") async {
        startPathMonitorIfNeeded()
        if isMeteredNow {
            BatteryUsageStore.shared.recordMeteredGateSkip(gate: "预取窗口")
            return
        }
        guard permitsNow, !isDownloaded(track) else { return }
        if !gateAllows(track) {
            // fix222 item 9: explicit single prefetches
            // for a not-yet-settled next track wait for
            // the settled signal instead of racing the
            // pick.
            if !deferredSingles.contains(where: {
                $0.track.playbackKey == track.playbackKey
            }), deferredSingles.count < 8 {
                deferredSingles.append(
                    (track: track, quality: quality,
                     sourceScope: sourceScope))
            }
            return
        }
        if await CodaChainCacheBridge.shared.prefetchCachedBytes(
            track: track, goal: Self.goal(quality)) != nil {
            return
        }
        guard let source = await resolve(
            track, quality: quality, sourceScope: sourceScope)
        else { return }
        _ = try? await store(source, track: track, quality: quality)
    }

    private func startWorker(_ request: CodaChainPrefetchRequest) {
        let ticket = generation
        TaskLifecycleLedger.shared.begin("prefetchWorker")
        worker = Task { [weak self] in
            defer { TaskLifecycleLedger.shared.end("prefetchWorker") }
            guard let self, self.isCurrent(ticket) else { return }
            await self.run(request, ticket: ticket)
            if self.isCurrent(ticket) { self.worker = nil }
        }
    }

    /// Power recovered (fix222): resume a window that
    /// stopped at the beyond-next power limit.
    func notePowerStateRecovered() {
        if let request, worker == nil, !windowStopped, !held {
            startWorker(request)
        }
    }

    /// 统一受限判定（fix227-B）：与 fix222 分析
    /// 延迟、渲染面降档共用 `PowerConstraintPolicy`
    /// 单一来源（含应用内省电开关）。
    private var powerConstrained: Bool {
        PowerConstraintPolicy.isConstrainedNow
    }

    private func isCurrent(_ ticket: Int) -> Bool {
        ticket == generation && !Task.isCancelled
    }

    /// The song's answer: a recent one, the one already being asked
    /// for, or a new resolve that outlives the worker that started it.
    private func resolve(_ track: Track, quality: AudioQuality,
                         sourceScope: String) async -> CodaChainPrefetchSource? {
        let key = ResolutionKey(
            playbackKey: track.playbackKey,
            quality: quality.menuTier.rawValue,
            sourceScope: sourceScope)
        // fix223 item X4: consult the shared prefetch
        // answer cache before this window's own table —
        // the pre-resolve / LX ladder / AutoMix paths
        // may already hold (or be racing for) this
        // track's answer. A shared hit lands in the
        // local table so the download-refusal forget
        // below keeps working on the same answer.
        if case .finished(let local, let deadline)? = resolutions[key],
           ProcessInfo.processInfo.systemUptime < deadline {
            return local
        }
        if let shared = CodaChainSourceResolver.shared.cachedSharedAnswer(
            track: track, quality: quality, path: .prefetcher),
           let mapped = Self.prefetchSource(from: shared) {
            resolutions[key] = .finished(
                mapped,
                deadline: ProcessInfo.processInfo.systemUptime
                    + Self.lifetime(of: mapped))
            return mapped
        }
        let now = ProcessInfo.processInfo.systemUptime
        let task: Task<CodaChainPrefetchSource?, Never>
        switch resolutions[key] {
        case .finished(let source, let deadline)? where now < deadline:
            return source
        case .running(let running, _)?:
            task = running
        default:
            let resolver = resolver
            task = Task { await resolver(track, quality) }
            resolutions[key] = .running(task, startedAt: now)
        }
        let source = await task.value
        if case .running(let running, _)? = resolutions[key], running == task {
            resolutions[key] = .finished(
                source,
                deadline: ProcessInfo.processInfo.systemUptime
                    + Self.lifetime(of: source))
        }
        return source
    }

    /// Reuse lifetime for one answer (fix222 item 4):
    /// the source's stated expiry minus a 30 s safety
    /// margin, capped; the conservative default when
    /// no expiry is stated.
    private static func lifetime(
        of source: CodaChainPrefetchSource?
    ) -> TimeInterval {
        guard let source else { return missingLifetime }
        guard let expiresAt = source.expiresAt else {
            return foundLifetime
        }
        let remaining = expiresAt.timeIntervalSinceNow - 30
        return min(max(remaining, 0), foundLifetimeCap)
    }

    /// An address the CDN refused is not offered again
    /// (signature expiry); transient network failures
    /// keep the answer for the next window.
    private func forgetResolution(of track: Track, quality: AudioQuality,
                                  sourceScope: String) {
        resolutions[ResolutionKey(
            playbackKey: track.playbackKey,
            quality: quality.menuTier.rawValue,
            sourceScope: sourceScope)] = nil
        // fix223 item X4: the refused address is also
        // dropped from the shared cache so no other
        // path reuses it.
        CodaChainSourceResolver.shared.forgetSharedAnswer(
            track: track, quality: quality)
    }

    /// Maps a shared-cache answer to the prefetcher's
    /// source shape (fix223 item X4). Trial fragments
    /// and local copies stay with playback, matching
    /// `resolveSongURL`'s long-standing filter.
    private static func prefetchSource(
        from source: ResolvedSource
    ) -> CodaChainPrefetchSource? {
        guard !source.isTrial, !source.isLocal else { return nil }
        return CodaChainPrefetchSource(
            url: source.url,
            servedQuality: source.qualityToken ?? source.quality?.lxType,
            providerLabel: source.pin.map { "\($0.sourceName)/\($0.platform)/\($0.token)" },
            sourceLabel: source.displayName,
            platform: source.pin?.platform ?? source.sourceID.platformCode,
            headers: source.headers,
            expiresAt: source.expiresAt)
    }

    /// fix222 item 4: answers for songs that left the
    /// window are retained for reuse instead of being
    /// discarded — a reorder that displaces a track and
    /// a later reorder (or the next track's window)
    /// that brings it back reuses the resolved address
    /// within its TTL instead of paying a second
    /// resolve. Expired answers prune here; running
    /// resolves finish into the cache (bounded), so a
    /// resolve cut short by a reorder is not restarted
    /// from scratch.
    private func retainResolutions(keeping playbackKeys: Set<String>,
                                   quality: AudioQuality,
                                   sourceScope: String) {
        let now = ProcessInfo.processInfo.systemUptime
        for (key, resolution) in resolutions {
            if case .finished(_, let deadline) = resolution,
               now >= deadline {
                resolutions[key] = nil
            }
        }
        let retainedRunning = resolutions
            .filter { key, resolution in
                if case .running = resolution {
                    return !playbackKeys.contains(key.playbackKey)
                        || key.sourceScope != sourceScope
                }
                return false
            }
            .sorted { lhs, rhs in
                guard case .running(_, let lhsAt) = lhs.value,
                      case .running(_, let rhsAt) = rhs.value
                else { return false }
                return lhsAt < rhsAt
            }
        if retainedRunning.count > Self.maximumRetainedRunning {
            for (key, resolution) in retainedRunning
                .prefix(retainedRunning.count - Self.maximumRetainedRunning) {
                if case .running(let task, _) = resolution {
                    task.cancel()
                }
                resolutions[key] = nil
            }
        }
        if resolutions.count > Self.maximumRetainedResolutions {
            let finishedOldest = resolutions
                .filter { _, resolution in
                    if case .finished = resolution { return true }
                    return false
                }
                .sorted { lhs, rhs in
                    guard case .finished(_, let lhsDeadline) = lhs.value,
                          case .finished(_, let rhsDeadline) = rhs.value
                    else { return false }
                    return lhsDeadline < rhsDeadline
                }
            for (key, _) in finishedOldest
                .prefix(resolutions.count - Self.maximumRetainedResolutions) {
                resolutions[key] = nil
            }
        }
    }

    private func run(_ request: CodaChainPrefetchRequest, ticket: Int) async {
        let tracks = limits.window(request.upcoming)
        while let track = tracks.first(where: {
            !visitedKeys.contains($0.playbackKey) && !pendingKeys.contains($0.playbackKey)
        }) {
            guard isCurrent(ticket) else { return }
            // Held: the next song waits for the release (`update`).
            guard !held else { return }
            // fix222 item 9: the order pick for the
            // current track is still undecided — leave
            // this track unvisited; settling restarts
            // the worker against the settled order.
            guard gateAllows(track) else { return }
            // fix227 item 1: the metered gate is
            // rechecked per track — a window started on
            // Wi-Fi stops when the path turns expensive
            // or constrained instead of filling the
            // cache over cellular. The track stays
            // unvisited; leaving the metered path (or
            // the next window update) resumes the
            // worker. Playback itself is never gated.
            if isMeteredNow {
                let windowKey = request.currentKey + "|"
                    + request.upcoming.map(\.playbackKey)
                        .joined(separator: ",")
                if meteredStopRecordedKey != windowKey {
                    meteredStopRecordedKey = windowKey
                    BatteryUsageStore.shared.recordMeteredGateSkip(
                        gate: "预取窗口")
                }
                return
            }
            // fix222 power deferral: under low-power /
            // serious thermal state only the next
            // track's bytes are essential; beyond-next
            // warming waits for recovery (the track
            // stays unvisited, recovery restarts the
            // worker). The next track itself is never
            // deferred — continuity is playback.
            if powerConstrained,
               track.playbackKey != request.upcoming.first?.playbackKey {
                let windowKey = request.currentKey + "|"
                    + request.upcoming.map(\.playbackKey)
                        .joined(separator: ",")
                if powerDeferralRecordedKey != windowKey {
                    powerDeferralRecordedKey = windowKey
                    BatteryUsageStore.shared.recordAnalysisDeferred(
                        lowPower: ProcessInfo.processInfo
                            .isLowPowerModeEnabled)
                }
                return
            }
            visitedKeys.insert(track.playbackKey)
            if isDownloaded(track) { continue }
            if let cached = await CodaChainCacheBridge.shared.prefetchCachedBytes(
                track: track, goal: Self.goal(request.quality)) {
                guard isCurrent(ticket) else { return }
                guard cached <= limits.bytes - windowBytes else {
                    windowStopped = true
                    return
                }
                windowBytes += cached
                continue
            }
            guard isCurrent(ticket) else { return }
            guard let source = await resolve(
                track, quality: request.quality,
                sourceScope: request.sourceScope) else { continue }
            guard isCurrent(ticket) else { return }
            // A better copy is already cached: nothing to fetch.
            guard await CodaChainCacheBridge.shared.prefetchKeeps(
                track: track, servedToken: source.servedQuality) else { continue }
            guard isCurrent(ticket) else { return }
            guard !pendingKeys.contains(track.playbackKey) else {
                visitedKeys.remove(track.playbackKey)
                continue
            }
            do {
                let stored = try await store(source, track: track, quality: request.quality)
                guard isCurrent(ticket) else { return }
                guard let stored else { continue }
                guard stored <= limits.bytes - windowBytes else {
                    windowStopped = true
                    return
                }
                windowBytes += stored
                completedKeys.append(track.playbackKey)
            } catch {
                guard isCurrent(ticket) else { return }
                // fix222 item 4: only a refused address
                // (bad response: expired signature) drops
                // the retained answer; a transient
                // transport failure keeps it for the next
                // window.
                if let urlError = error as? URLError,
                   urlError.code == .badServerResponse {
                    forgetResolution(
                        of: track, quality: request.quality,
                        sourceScope: request.sourceScope)
                }
                // Network trouble ends this window rather than
                // retrying on a playback timer; the next track's
                // window is the retry.
                if error is URLError {
                    windowStopped = true
                    return
                }
            }
        }
    }

    /// Stores one song through the music cache's prefetch fill.
    /// Returns its byte count, or nil when the fill was skipped
    /// (already cached, merged with an in-flight download, energy
    /// gate, or a stream whose headers the existing API cannot carry).
    private func store(_ source: CodaChainPrefetchSource, track: Track,
                       quality: AudioQuality) async throws -> Int64? {
        // A decrypted copy lands in the cache like any other
        // winner (Coda stores the playable file).
        return try await CodaChainCacheBridge.shared.prefetchStore(
            track: track, requestedQuality: quality, source: source)
    }

    /// The goal prefetch fills the cache for: the playback goal,
    /// at the request's tier (Coda `goal`).
    static func goal(_ quality: AudioQuality) -> QualityRace.Goal {
        var goal = QualityRace.Goal.current
        goal.wanted = quality
        return goal
    }

    /// The stream playback would choose for the song
    /// (`PlaybackSourceResolver` with the prefetch purpose), so a
    /// prefetched file is the file playback would have streamed.
    /// Trial fragments are left to playback.
    static func resolveSongURL(track: Track, quality: AudioQuality) async -> CodaChainPrefetchSource? {
        // fix223 item X4: resolve through the shared
        // prefetch answer cache so this window joins a
        // race another path already started (and its
        // own race answers the other three paths). The
        // shared path runs the same prefetch-purpose
        // PlaybackSourceResolver race as before.
        guard let source = try? await CodaChainSourceResolver.shared
            .resolveSharedPrefetch(
                track: track, quality: quality, path: .prefetcher) else {
            return nil
        }
        return prefetchSource(from: source)
    }
}
#endif
