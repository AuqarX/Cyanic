#if os(iOS)
import Foundation
import Network
import UIKit

/// How far ahead the music cache fills while the network
/// is free: a few songs, a short stretch of listening,
/// and a bounded number of bytes (Coda's `PrefetchLimits`,
/// renamed — Cyanic's `PlaybackQueuePlan` is a different
/// queue-rules layer).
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

/// One prefetch window's identity: the playing track and
/// the upcoming keys it was computed for. A new window
/// replaces the old wholesale (generation bump); an
/// identical request is a no-op so the per-tick caller
/// can offer it freely.
struct QueuePrefetchRequest: Equatable, Sendable {
    let currentKey: String
    let upcomingKeys: [String]
}

/// Fills the music cache with the next few songs while
/// the network is free, so segment pre-rendering finds
/// both files local and analysis never re-downloads a
/// byte playback already fetched (Coda's
/// `QueuePrefetcher`, on Cyanic's `MusicCacheManager`
/// as the one byte store).
///
/// One bounded worker; every await is followed by a
/// generation check so a late answer cannot start work
/// for a replaced queue. Failures are not retried inside
/// a window: a network error ends the window, an
/// unresolvable song only consumes its slot — the next
/// window (next track) is the retry.
@MainActor
final class QueuePrefetcher {
    /// Resolves one track's stream for prefetching.
    /// Returns nil when no stream is available (the slot
    /// is consumed, the window continues).
    typealias Resolver = @MainActor (Track) async -> PrefetchSource?

    struct PrefetchSource: Sendable {
        let url: URL
        let servedQuality: String?
        let providerLabel: String?
        let sourceLabel: String?
        let platform: String?
    }

    private let limits: AutoMixPrefetchLimits
    private let resolver: Resolver
    private let qualityFor: @MainActor (Track) -> AudioQuality
    private let isDownloaded: @MainActor (Track) -> Bool
    private let onStored: @MainActor (Track, URL) async -> Void

    private var request: QueuePrefetchRequest?
    private var generation = 0
    private var worker: Task<Void, Never>?
    private var windowBytes: Int64 = 0
    private var visitedKeys: Set<String> = []
    private var windowStopped = false
    private(set) var completedKeys: [String] = []

    private let pathMonitor = NWPathMonitor()
    private var pathConnected = true
    private var pathExpensive = false
    private var pathConstrained = false
    private var pathMonitorStarted = false

    init(limits: AutoMixPrefetchLimits = AutoMixPrefetchLimits(),
         resolver: @escaping Resolver,
         qualityFor: @escaping @MainActor (Track) -> AudioQuality,
         isDownloaded: @escaping @MainActor (Track) -> Bool,
         onStored: @escaping @MainActor (Track, URL) async -> Void) {
        self.limits = limits
        self.resolver = resolver
        self.qualityFor = qualityFor
        self.isDownloaded = isDownloaded
        self.onStored = onStored
    }

    /// Only a free network and a device not saving power
    /// fill the cache ahead of time. The metered-path
    /// rule follows the music cache's own policy: a
    /// metered path may fill in the foreground (the user
    /// can see the trade), never in the background.
    nonisolated static func permits(connected: Bool, expensive: Bool,
                                    constrained: Bool, lowPower: Bool,
                                    inBackground: Bool) -> Bool {
        guard connected, !lowPower else { return false }
        if (expensive || constrained), inBackground { return false }
        return true
    }

    private var permitsNow: Bool {
        Self.permits(
            connected: pathConnected, expensive: pathExpensive,
            constrained: pathConstrained,
            lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
            inBackground: UIApplication.shared.applicationState == .background)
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
        pathMonitor.start(queue: DispatchQueue(label: "cyanic.queuePrefetch.path"))
    }

    /// Offers a new window. Identical requests resume an
    /// idle window with its original accounting; a
    /// different request cancels the worker and starts
    /// fresh accounting.
    func update(_ next: QueuePrefetchRequest?, tracks: [Track]) {
        startPathMonitorIfNeeded()
        if next == request {
            if let next, worker == nil, !windowStopped {
                startWorker(next, tracks: tracks)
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
        startWorker(next, tracks: tracks)
    }

    func cancel() {
        generation += 1
        request = nil
        worker?.cancel()
        worker = nil
    }

    private func startWorker(_ request: QueuePrefetchRequest, tracks: [Track]) {
        let ticket = generation
        worker = Task { [weak self] in
            guard let self, self.isCurrent(ticket) else { return }
            await self.run(request, tracks: tracks, ticket: ticket)
            if self.isCurrent(ticket) { self.worker = nil }
        }
    }

    private func isCurrent(_ ticket: Int) -> Bool {
        ticket == generation && !Task.isCancelled
    }

    private func run(_ request: QueuePrefetchRequest, tracks: [Track], ticket: Int) async {
        let window = limits.window(tracks)
        while let track = window.first(where: { !visitedKeys.contains($0.playbackKey) }) {
            guard isCurrent(ticket) else { return }
            guard permitsNow else { return }
            visitedKeys.insert(track.playbackKey)
            if isDownloaded(track) { continue }
            let quality = qualityFor(track)
            if let cached = await MusicCacheManager.shared.prefetchCachedBytes(
                track: track, requestedQuality: quality) {
                guard isCurrent(ticket) else { return }
                guard cached <= limits.bytes - windowBytes else {
                    windowStopped = true
                    return
                }
                windowBytes += cached
                continue
            }
            guard isCurrent(ticket), permitsNow else { return }
            guard let source = await resolver(track) else { continue }
            guard isCurrent(ticket), permitsNow else { return }
            do {
                let stored = try await MusicCacheManager.shared.prefetchDownload(
                    track: track, requestedQuality: quality,
                    streamURL: source.url, servedQuality: source.servedQuality,
                    providerLabel: source.providerLabel,
                    sourceLabel: source.sourceLabel, platform: source.platform)
                guard isCurrent(ticket) else { return }
                guard let stored else { continue }
                guard stored <= limits.bytes - windowBytes else {
                    windowStopped = true
                    return
                }
                windowBytes += stored
                completedKeys.append(track.playbackKey)
                if let file = await MusicCacheManager.shared.anyCachedFileURL(
                    playbackKey: track.playbackKey) {
                    await onStored(track, file)
                }
            } catch {
                guard isCurrent(ticket) else { return }
                // Network trouble ends this window rather
                // than retrying on a playback timer; the
                // next track's window is the retry.
                if error is URLError {
                    windowStopped = true
                    return
                }
            }
        }
    }
}
#endif
