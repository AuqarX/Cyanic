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
    /// Tracks with an explicit download in flight: the background
    /// download owns them, the window skips them (Coda
    /// `pendingDownloadTrackIDs`). Not part of `==`: a pending
    /// change restarts an idle window instead of replacing it.
    var pendingKeys: Set<String> = []

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.currentKey == rhs.currentKey
            && lhs.upcoming.map(\.playbackKey) == rhs.upcoming.map(\.playbackKey)
            && lhs.quality == rhs.quality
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

    private struct ResolutionKey: Hashable {
        let playbackKey: String
        let quality: String
    }

    /// One song's answer from the sources, shared by every worker
    /// that asks for it. A resolve races several scripts and
    /// platforms at once; one cut short by a seek, a song change
    /// or buffering would otherwise start over from scratch.
    private enum Resolution {
        case running(Task<CodaChainPrefetchSource?, Never>)
        case finished(CodaChainPrefetchSource?, at: TimeInterval)
    }

    /// How long an answer is reused. A stream address expires, so
    /// a found one is kept briefly; a song no source can prefetch
    /// is not asked again soon.
    static let foundLifetime: TimeInterval = 3 * 60
    static let missingLifetime: TimeInterval = 10 * 60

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

    private func startPathMonitorIfNeeded() {
        guard !pathMonitorStarted else { return }
        pathMonitorStarted = true
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied
            let expensive = path.isExpensive
            let constrained = path.isConstrained
            Task { @MainActor in
                guard let self else { return }
                self.pathConnected = connected
                self.pathExpensive = expensive
                self.pathConstrained = constrained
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
        forgetResolutions(
            keeping: Set(next.upcoming.map(\.playbackKey)), quality: next.quality)
        guard !held else { return }
        startWorker(next)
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
    func prefetch(track: Track, quality: AudioQuality) async {
        startPathMonitorIfNeeded()
        guard permitsNow, !isDownloaded(track) else { return }
        if await CodaChainCacheBridge.shared.prefetchCachedBytes(
            track: track, goal: Self.goal(quality)) != nil {
            return
        }
        guard let source = await resolve(track, quality: quality) else { return }
        _ = try? await store(source, track: track, quality: quality)
    }

    private func startWorker(_ request: CodaChainPrefetchRequest) {
        let ticket = generation
        worker = Task { [weak self] in
            guard let self, self.isCurrent(ticket) else { return }
            await self.run(request, ticket: ticket)
            if self.isCurrent(ticket) { self.worker = nil }
        }
    }

    private func isCurrent(_ ticket: Int) -> Bool {
        ticket == generation && !Task.isCancelled
    }

    /// The song's answer: a recent one, the one already being asked
    /// for, or a new resolve that outlives the worker that started it.
    private func resolve(_ track: Track, quality: AudioQuality) async -> CodaChainPrefetchSource? {
        let key = ResolutionKey(playbackKey: track.playbackKey, quality: quality.menuTier.rawValue)
        let now = ProcessInfo.processInfo.systemUptime
        let task: Task<CodaChainPrefetchSource?, Never>
        switch resolutions[key] {
        case .finished(let source, let time)?
            where now - time < (source == nil ? Self.missingLifetime : Self.foundLifetime):
            return source
        case .running(let running)?:
            task = running
        default:
            let resolver = resolver
            task = Task { await resolver(track, quality) }
            resolutions[key] = .running(task)
        }
        let source = await task.value
        if case .running(let running)? = resolutions[key], running == task {
            resolutions[key] = .finished(source, at: ProcessInfo.processInfo.systemUptime)
        }
        return source
    }

    /// An address that failed to download is not offered again.
    private func forgetResolution(of track: Track, quality: AudioQuality) {
        resolutions[ResolutionKey(
            playbackKey: track.playbackKey, quality: quality.menuTier.rawValue)] = nil
    }

    /// Drops the answers for songs that left the window, stopping
    /// those still being asked for: the queue moved on without them.
    private func forgetResolutions(keeping playbackKeys: Set<String>, quality: AudioQuality) {
        for (key, resolution) in resolutions
        where !playbackKeys.contains(key.playbackKey)
            || key.quality != quality.menuTier.rawValue {
            if case .running(let task) = resolution { task.cancel() }
            resolutions[key] = nil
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
            guard let source = await resolve(track, quality: request.quality) else { continue }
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
                forgetResolution(of: track, quality: request.quality)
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
        let resolution = await CodaChainCustomSourcePriority.$current
            .withValue(.prefetch) {
                await PlaybackSourceResolver.resolve(
                    track, quality: quality, purpose: .prefetch)
            }
        guard let source = resolution.source, !source.isTrial, !source.isLocal else {
            return nil
        }
        return CodaChainPrefetchSource(
            url: source.url,
            servedQuality: source.qualityToken ?? source.quality?.lxType,
            providerLabel: source.pin.map { "\($0.sourceName)/\($0.platform)/\($0.token)" },
            sourceLabel: source.displayName,
            platform: source.pin?.platform ?? source.sourceID.platformCode,
            headers: source.headers,
            expiresAt: source.expiresAt)
    }
}
#endif
