import Foundation

/// Lightweight energy counters for field verification of the
/// power optimizations: how often the periodic and per-track
/// background work actually ran. Counters are lock-guarded and
/// cheap enough for the 2 s position tick; PlayerService logs
/// a snapshot on background enter/exit and on background track
/// changes so a diagnostic export can prove the cadence tiers
/// and gates are doing what the code claims.
final class EnergyDiagnostics: @unchecked Sendable {
    static let shared = EnergyDiagnostics()

    private let lock = NSLock()
    private var positionTicks = 0
    private var lyricPublishes = 0
    private var liveActivityPushes = 0
    private var cacheDownloadsStarted = 0
    private var cacheDownloadsSkipped = 0
    private var beatAnalysesStarted = 0
    private var beatAnalysesSkipped = 0
    private var preResolvesStarted = 0

    private init() {}

    func notePositionTick() {
        lock.lock()
        positionTicks += 1
        lock.unlock()
    }

    func noteLyricPublish() {
        lock.lock()
        lyricPublishes += 1
        lock.unlock()
    }

    func noteLiveActivityPush() {
        lock.lock()
        liveActivityPushes += 1
        lock.unlock()
    }

    func noteCacheDownloadStarted() {
        lock.lock()
        cacheDownloadsStarted += 1
        lock.unlock()
    }

    func noteCacheDownloadSkipped() {
        lock.lock()
        cacheDownloadsSkipped += 1
        lock.unlock()
    }

    func noteBeatAnalysisStarted() {
        lock.lock()
        beatAnalysesStarted += 1
        lock.unlock()
    }

    func noteBeatAnalysisSkipped() {
        lock.lock()
        beatAnalysesSkipped += 1
        lock.unlock()
    }

    func notePreResolveStarted() {
        lock.lock()
        preResolvesStarted += 1
        lock.unlock()
    }

    /// One-line counter summary for the diagnostic log. Resets
    /// the counters so each line covers the interval since the
    /// previous snapshot.
    func snapshotAndReset() -> String {
        lock.lock()
        let line = "位置 tick \(positionTicks)，歌词发布 \(lyricPublishes)，"
            + "Live Activity 推送 \(liveActivityPushes)，"
            + "缓存下载 启动 \(cacheDownloadsStarted)/跳过 \(cacheDownloadsSkipped)，"
            + "BeatNet 分析 启动 \(beatAnalysesStarted)/跳过 \(beatAnalysesSkipped)，"
            + "LX 预解析 \(preResolvesStarted)"
        positionTicks = 0
        lyricPublishes = 0
        liveActivityPushes = 0
        cacheDownloadsStarted = 0
        cacheDownloadsSkipped = 0
        beatAnalysesStarted = 0
        beatAnalysesSkipped = 0
        preResolvesStarted = 0
        lock.unlock()
        return line
    }
}
