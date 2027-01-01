import AVFoundation
import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

/// Task lifecycle ledger (fix222 lifecycle audit):
/// start/end pairing counts for every long-lived
/// background task class (pre-resolve, analysis,
/// prefetch, maintenance rings), so a task that never
/// ends shows up as a nonzero active count instead of
/// silently holding the process awake. Face A will
/// fold this into BatteryUsageStore
/// (`recordTaskLifecycle(name:event:)`); until then
/// the counts live here and the all-zero transition
/// is journalled for the pause-settle acceptance.
final class TaskLifecycleLedger: @unchecked Sendable {
    static let shared = TaskLifecycleLedger()

    private let lock = NSLock()
    private var active: [String: Int] = [:]
    private var started: [String: Int] = [:]
    private var ended: [String: Int] = [:]

    private init() {}

    func begin(_ name: String) {
        lock.lock()
        active[name, default: 0] += 1
        started[name, default: 0] += 1
        lock.unlock()
        // fix222 整合：转发 store 计数，电池报告
        // 「任务生命周期」行逐类可见悬挂任务。
        BatteryUsageStore.shared.recordTaskLifecycle(name: name, event: .began)
    }

    func end(_ name: String) {
        lock.lock()
        let was = active[name, default: 0]
        active[name] = max(was - 1, 0)
        ended[name, default: 0] += 1
        let totalActive = active.values.reduce(0, +)
        let totalStarted = started.values.reduce(0, +)
        let snapshot = snapshotLocked()
        lock.unlock()
        BatteryUsageStore.shared.recordTaskLifecycle(name: name, event: .ended)
        if was == 0 {
            Task { @MainActor in
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "后台衔接",
                    message: "任务计数配平异常：\(name) 无开始记录的结束",
                    detail: snapshot, runCategory: .background)
            }
        } else if totalActive == 0, totalStarted > 0 {
            Task { @MainActor in
                DiagnosticLogStore.shared.append(
                    level: .info, category: "后台衔接",
                    message: "后台任务计数归零",
                    detail: snapshot, runCategory: .background)
            }
        }
    }

    func snapshot() -> String {
        lock.lock()
        defer { lock.unlock() }
        return snapshotLocked()
    }

    private func snapshotLocked() -> String {
        started.keys.sorted().map { name in
            "\(name)：开始 \(started[name, default: 0]) / 结束 \(ended[name, default: 0]) / 在飞 \(active[name, default: 0])"
        }.joined(separator: "；")
    }
}

enum RepeatMode: String, CaseIterable {
    case off, all, one

    var next: RepeatMode {
        switch self {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }
}

/// One row of the effective queue: the position in the effective
/// order plus the track occurrence at that position. Positions are
/// occurrence-accurate, so duplicate songs in one queue stay
/// distinct rows (unlike playbackKey identity).
struct QueueEntry: Identifiable {
    let position: Int
    let track: Track

    var id: Int { position }
}

/// Where the current queue came from — used for scrobbling and UI affordances.
enum PlaySource: Equatable {
    case playlist(Int)
    case album(Int)
    case artist(Int)
    case daily
    case cloud
    case none

    var sourceID: Int {
        switch self {
        case .playlist(let id), .album(let id), .artist(let id): return id
        default: return 0
        }
    }
}

/// Where playback started from — listed under "Recently Played" in the Dock
/// menu, where picking one reloads it and starts playing again.
///
/// This is deliberately separate from `PlaySource`: heartbeat mode plays out
/// of the liked-songs playlist for scrobbling purposes, but as a *place* it is
/// its own thing, and the recents page has no source at all.
struct PlayContext: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// Reloaded by id.
        case playlist, album, artist
        /// Fixed per-account entry points, each reloaded from its own API.
        case daily, cloud, recents, heartbeat, fm
    }

    let kind: Kind
    /// Zero for the fixed entry points, which have no id of their own.
    let id: Int
    let name: String
    /// 平台与平台内 ID（#137 C10）：LX（QQ 等）歌单/
    /// 专辑的 id 是字符串且与网易云数值 id 不同域，
    /// 旧口径只能落 .recents 误归属。nil 表示网易云
    /// 旧口径（按 id 走网易云接口重载）；非空时重载
    /// 走 LXCatalogService 对应平台。album 另需
    /// artistName 供官方曲目解析兜底匹配。
    var platform: String? = nil
    var providerID: String? = nil
    var artistName: String? = nil

    static func playlist(id: Int, name: String) -> PlayContext {
        .init(kind: .playlist, id: id, name: name)
    }

    static func album(id: Int, name: String) -> PlayContext {
        .init(kind: .album, id: id, name: name)
    }

    static func artist(id: Int, name: String) -> PlayContext {
        .init(kind: .artist, id: id, name: name)
    }

    /// LX 歌单上下文（#137 C10）：与网易版同为
    /// .playlist 归属，最近播放按平台+ID 重载。
    static func lxPlaylist(platform: LXCatalogPlatform, id: String, name: String) -> PlayContext {
        .init(kind: .playlist, id: Int(id) ?? 0, name: name,
              platform: platform.rawValue, providerID: id)
    }

    /// LX 专辑上下文（#137 C10）：与网易版同为
    /// .album 归属；id 可缺失（聚合遗留条目），
    /// 重载时按专辑名+歌手名走官方曲目解析。
    static func lxAlbum(platform: LXCatalogPlatform, id: String?, name: String, artistName: String) -> PlayContext {
        .init(kind: .album, id: id.flatMap(Int.init) ?? 0, name: name,
              platform: platform.rawValue, providerID: id, artistName: artistName)
    }

    static var daily: PlayContext { .init(kind: .daily, id: 0, name: String(localized: "每日推荐")) }

    /// 平台每日推荐上下文（fix170）：QQ 每日 30 首与
    /// 网易云每日推荐是两个不同入口，最近播放按
    /// 平台重载、不串数据。
    static func daily(platform: LXCatalogPlatform) -> PlayContext {
        .init(kind: .daily, id: 0, name: String(localized: "每日推荐"),
              platform: platform == .wy ? nil : platform.rawValue)
    }

    /// QQ 心动上下文（fix170）：重载走 QQ 官方沉浸
    /// 刷歌流，与网易云心动（种子智能列表）分开。
    static var qqHeartbeat: PlayContext {
        .init(kind: .heartbeat, id: 0, name: String(localized: "心动模式"),
              platform: LXCatalogPlatform.tx.rawValue)
    }

    /// QQ 歌手漫游 Star Mix 上下文（fix171）：电台
    /// 以 providerID "radio:<id>" 标记，重载与队尾
    /// 续拉走 QQ 电台歌曲流。
    static func qqStarMix(radioID: String, name: String) -> PlayContext {
        .init(kind: .playlist, id: Int(radioID) ?? 0, name: name,
              platform: LXCatalogPlatform.tx.rawValue,
              providerID: "radio:\(radioID)")
    }
    static var cloud: PlayContext { .init(kind: .cloud, id: 0, name: String(localized: "音乐云盘")) }
    static var recents: PlayContext { .init(kind: .recents, id: 0, name: String(localized: "最近播放")) }
    static var heartbeat: PlayContext { .init(kind: .heartbeat, id: 0, name: String(localized: "心动模式")) }
    static var fm: PlayContext { .init(kind: .fm, id: 0, name: String(localized: "私人漫游")) }

    /// Identity is the place, not its current title — a renamed playlist is
    /// still the same entry in the recents list. LX places
    /// (#137 C10) are identified by platform + provider
    /// id: a QQ playlist and a NetEase playlist sharing
    /// a numeric id are different places.
    static func == (lhs: PlayContext, rhs: PlayContext) -> Bool {
        lhs.kind == rhs.kind && lhs.id == rhs.id
            && lhs.platform == rhs.platform
            && lhs.providerID == rhs.providerID
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(kind)
        hasher.combine(id)
        hasher.combine(platform)
        hasher.combine(providerID)
    }
}

enum RightPanel {
    case lyrics, queue
}

/// The playback engine: queue, shuffle/repeat, personal FM, URL resolution,
/// lyrics, scrobbling. Modeled on YesPlayMusic's Player class, backed by
/// the CodaChain (Coda 0.1.7 streaming engine + AutoMix017).
/// Coarse playback position (fix227-C ⑦: published at
/// 2 Hz; fine-grained surfaces read the extrapolation
/// clock instead), isolated so publishes only re-render
/// the coarse consumers that observe it — not every view
/// holding the PlayerService.
@MainActor
@Observable
final class PlaybackClock {
    var progress: TimeInterval = 0
    /// 播放/暂停状态镜像（灵动岛环显隐用）：由 PlayerService
    /// 在 isPlaying 变化时同步，只在状态翻转时发布，不随
    /// tick 高频更新。缓冲卡住期间 isPlaying 保持 true，
    /// 本值同为 true（环保持显示、进度停住）。
    private(set) var isPlaying = false

    func setPlaying(_ playing: Bool) {
        guard isPlaying != playing else { return }
        isPlaying = playing
    }
}

/// fix227-C ⑦ 位置外推时钟（MeloX PlaybackTimelineClock 移植）：
/// 引擎 100ms 采样喂入本时钟，UI/进度条/歌词以任意帧率读
/// 外推值（锚点 + 流逝×速率），不再逐帧直读引擎位置。
/// 周期采样漂移吸收：死区 0.045s 内忽略（引擎按渲染块
/// 量化报告位置，约 23–46ms 台阶）；漂移 >0.35s 硬重锚；
/// 正漂移每采样吸收 25%；负漂移保持单调、最多后置锚点
/// 0.03s 等音频追上，不让歌词/进度倒退。seek/切歌/倍速/
/// 暂停/恢复走 reanchor 即时重锚，不等周期采样纠正。
struct PlaybackTimelineClock: Sendable {
    private enum PeriodicDriftMetrics {
        static let jitterDeadband: TimeInterval = 0.045
        static let hardReanchorThreshold: TimeInterval = 0.35
        static let forwardCorrectionGain: Double = 0.25
        static let backwardHoldThreshold: TimeInterval = 0.10
        static let backwardHoldGain: Double = 0.25
        static let maximumBackwardHold: TimeInterval = 0.03
    }

    private var anchorPosition: TimeInterval = 0
    private var anchorDate = Date()
    private var playbackRate: Double = 0

    mutating func reanchor(
        to position: TimeInterval,
        rate: Double,
        at date: Date = Date()
    ) {
        anchorPosition = position.isFinite
            ? max(position, 0)
            : 0
        playbackRate = rate.isFinite
            ? max(rate, 0)
            : 0
        anchorDate = date
    }

    mutating func synchronizePeriodic(
        to position: TimeInterval,
        rate: Double,
        at date: Date = Date(),
        duration: TimeInterval
    ) {
        let measured = position.isFinite ? max(position, 0) : 0
        let normalizedRate = rate.isFinite ? max(rate, 0) : 0
        guard normalizedRate > 0,
              playbackRate > 0,
              abs(normalizedRate - playbackRate) < 0.001 else {
            reanchor(to: measured, rate: normalizedRate, at: date)
            return
        }

        let predicted = self.position(at: date, duration: duration)
        let delta = measured - predicted
        if abs(delta) <= PeriodicDriftMetrics.jitterDeadband {
            return
        }
        if abs(delta) > PeriodicDriftMetrics.hardReanchorThreshold {
            reanchor(to: measured, rate: normalizedRate, at: date)
            return
        }

        if delta > 0 {
            let corrected = predicted
                + delta * PeriodicDriftMetrics.forwardCorrectionGain
            reanchor(to: corrected, rate: normalizedRate, at: date)
        } else if -delta > PeriodicDriftMetrics.backwardHoldThreshold {
            // Keep the projected timeline monotonic: briefly hold at the
            // current predicted position instead of stepping lyrics backwards.
            let holdDuration = min(
                (-delta - PeriodicDriftMetrics.backwardHoldThreshold)
                    * PeriodicDriftMetrics.backwardHoldGain,
                PeriodicDriftMetrics.maximumBackwardHold
            )
            anchorPosition = predicted
            playbackRate = normalizedRate
            anchorDate = date.addingTimeInterval(holdDuration)
        }
    }

    func position(
        at date: Date = Date(),
        duration: TimeInterval
    ) -> TimeInterval {
        let elapsed = max(
            date.timeIntervalSince(anchorDate),
            0
        )
        let estimated = max(
            anchorPosition + elapsed * playbackRate,
            0
        )
        guard duration.isFinite, duration > 0 else {
            return estimated
        }
        return min(estimated, duration)
    }
}

// The lyric engine is MeloX's (Core/Lyrics): PlayerService owns the
// `LyricsStore`, feeds it Echo tracks, and keeps the seek-target hold and
// system-surface lyric feed; lyric views derive focus from the MeloX
// synchronizer over `PlayerStore`.

@MainActor
@Observable
final class PlayerService {
    static let shared = PlayerService()

    // MARK: - Observable state

    private(set) var queue: [Track] = []
    /// 生效顺序：`queue` 的下标排列（恒为 queue.indices 的
    /// 一个排列）。顺序播放时即原始顺序；随机开启时为
    /// 「已播历史 + 当前 + 随机待播」。队列的单一事实源，
    /// 下一首/上一首/预备下一首全部按它推导。
    private(set) var effectiveOrder: [Int] = []
    /// 「下一首播放」插入的 queue 下标（FIFO 顺序），在
    /// 生效序中紧跟当前曲之后成块；开始播放或被跳过后
    /// 退出本表（条目本身留在队列里成为普通出现位置）。
    @ObservationIgnored private var playNextIndices: [Int] = []
    /// 随机+列表循环回绕时预生成的下一轮顺序：预备下一首
    /// （peek）与真正回绕共用同一份，避免预解析的目标与
    /// 实际回绕落点不一致。队列/模式任何变动即失效。
    @ObservationIgnored private var pendingCycleOrder: [Int]?
    private(set) var currentIndex = -1
    private(set) var currentTrack: Track?
    /// 冷启动续播恢复是否已落定（同步快照 + 后台队列合并全部
    /// 完成）。迷你栏门控以此强制 accessory 在恢复落定后重挂
    /// 一次，消除首帧以无歌状态挂载后迟迟不出现的竞态（#90）。
    private(set) var launchRestoreSettled = false
    /// 冷启动同步快照已应用的曲目 key（无快照时为 nil）：
    /// 后台完整恢复合并队列时据此区分「快照先行赋值」与
    /// 「用户已抢先播放」，前者合并、后者让路。
    @ObservationIgnored private var launchSnapshotKey: String?
    /// 最近一次写入单曲快照的 key：位置落盘每秒跑，只在
    /// 曲目变化时重写快照文件。
    @ObservationIgnored private var lastSnapshotKey: String?
    /// Signature of the last full-state snapshot actually
    /// written. The periodic foreground save re-encodes up to
    /// 1000 tracks every few seconds; when the queue, order,
    /// recents and a 30-second progress bucket are unchanged,
    /// the encode+write is skipped (the per-second position
    /// file already carries the exact resume point).
    @ObservationIgnored private var lastPersistedStateSignature: Int?
    private(set) var source: PlaySource = .none
    private(set) var isPlaying = false {
        didSet {
            guard oldValue != isPlaying else { return }
            // 同步给高频时钟的窄口径镜像（灵动岛环只观察
            // clock 判显隐，不订阅本服务的高频发布）。
            clock.setPlaying(isPlaying)
            updateListeningTime()
            BatteryUsageStore.shared.notePlayback(
                playing: isPlaying, rendering: backendIsRenderingAudio)
            if isPlaying, backendHasItem, let track = currentTrack {
                beginListeningStart(track: track)
            }
#if os(iOS)
            if !isPlaying, UIApplication.shared.applicationState == .background {
                settlePausedListeningSession()
            }
#endif
            updateSystemLyric()
#if os(iOS)
            HomeWidgetStatePublisher.shared.publish(
                track: currentTrack, isPlaying: isPlaying, duration: duration,
                elapsed: livePlaybackTime, rate: timelineEffectiveRate,
                artworkData: lyricArtworkData,
                next: naturalNextTrack, reanchor: true)
#endif
        }
    }
    private(set) var isBuffering = false {
        didSet {
            updateSystemLyric()
            BatteryUsageStore.shared.notePlayback(
                playing: isPlaying, rendering: backendIsRenderingAudio)
#if os(iOS)
            guard oldValue != isBuffering else { return }
            // fix245：缓冲进出即时发布小组件——速率
            // 翻转硬变更即时 reload，缓冲期小组件与
            // 本体同冻结、恢复同推进，不等心跳纠正。
            HomeWidgetStatePublisher.shared.publish(
                track: currentTrack, isPlaying: isPlaying, duration: duration,
                elapsed: livePlaybackTime, rate: timelineEffectiveRate,
                artworkData: lyricArtworkData,
                next: naturalNextTrack, reanchor: true)
#endif
        }
    }
    private(set) var duration: TimeInterval = 0
    /// True when the shown tier was checked against the audio file itself (not just the source's label).
    private(set) var servedQualityMeasured = false
    /// Single source of truth for the quality badge: the canonical LX
    /// type (`AudioQuality.lxType`) of the tier the current stream is
    /// actually playing at, or nil while the tier is still unresolved
    /// (badge shows 检测中). Every write goes through
    /// `publishServedQuality`, which normalizes provider vocabularies
    /// (LX types, NetEase levels, bitrate labels) to this form, so the
    /// badge, the menu hint and the log can never disagree about what
    /// is playing. The menu checkmark is the separate selection truth
    /// (`currentQuality`).
    private(set) var servedQuality: String?
    /// The tier label exactly as the source returned it (before
    /// normalization), kept for the menu hint and the four-value log.
    private(set) var servedQualityProviderLabel: String?
    /// Canonical tier measured from the audio itself (track probe or
    /// file header); nil when nothing could be measured yet.
    private(set) var servedQualityMeasuredTier: String?
    /// User selection in force when the current stream was resolved
    /// (per-track override or the effective tier, including 总是最高
    /// resolving to `.master`).
    private(set) var qualitySelectionTier: AudioQuality?
    /// Tier the current resolve actually requested. Downgrade判定
    /// compares the served tier against this snapshot, never against a
    /// live selection that may have changed since the resolve started.
    /// Processing no longer caps the request (the engine chain decodes
    /// any tier); the only cap left is the per-track compat fallback
    /// after an engine-chain failure.
    private(set) var requestedQualityTier: AudioQuality?
    /// The route that supplied the playable URL for the
    /// current track, derived from the loaded stream (Coda
    /// reads the serving source, never a stored label).
    var servedSourceLabel: String? { currentLoadedSource?.sourceLabel }
    /// The resolved quality belongs to one concrete track. Keeping the key
    /// next to the label prevents a late resolver from making the next song
    /// appear to have the previous song's quality.
    private(set) var servedQualityTrackKey: String?
    private(set) var isTrial = false
    let clock = PlaybackClock()
    /// MeloX lyric engine state (Core/Lyrics). PlayerService owns the store
    /// and feeds it Echo tracks; lyric views observe the store directly.
    let lyricsStore = LyricsStore(service: LyricsService(
        settings: AppSettings.shared,
        neteaseLyrics: EchoLyricsSupplyAdapter.neteaseLyrics))
    /// Bridge consumed by the MeloX lyric views
    /// (`@Environment(PlayerStore.self)`).
    @ObservationIgnored lazy var meloPlayerStore = PlayerStore(service: self)
    /// Bumped whenever the lyric time basis jumps (seek, scrub end, track
    /// change, rate change) so MeloX's synchronizer re-anchors immediately.
    private(set) var lyricSeekRevision = 0
    /// Current lyric line identity from the MeloX timeline; drives the mini
    /// player second line and the system surfaces.
    private(set) var highlightedLyricID: LyricLine.ID?
    /// NetEase id resolved for lyric lookup (own id for NetEase tracks, a
    /// metadata match otherwise). Read by PlayerStore's Song mapping.
    private(set) var resolvedNeteaseLyricID: Int?
    #if os(iOS)
    let lyricsLiveActivityController = LyricsLiveActivityController()
    let lyricsNotificationController = LyricsNotificationController()
    /// MeloX floating-lyrics (PiP) controller; the app root hosts its
    /// picture-in-picture source and the player exposes the toggle.
    @ObservationIgnored lazy var floatingLyricsController = FloatingLyricsController(
        player: meloPlayerStore, settings: AppSettings.shared, lyricsStore: lyricsStore)
    #endif
    @ObservationIgnored private var lyricArtworkData: Data?
    @ObservationIgnored private var lyricArtworkKey: String?
    @ObservationIgnored private var lastSystemLyricPlaying = false
    /// Last lyric text actually handed to the system
    /// surfaces. The pre-first-line fallback (first line's
    /// text with a nil highlight) changes the text without
    /// changing the ID, so publishing keys off the text too.
    @ObservationIgnored private var lastSystemLyricText: String?
    @ObservationIgnored private var lastLiveActivityPushAt = Date.distantPast
    let sleepTimer = SleepTimer()
    /// Passthrough to the clock so existing `progress` reads/writes keep working.
    var progress: TimeInterval {
        get { clock.progress }
        set { clock.progress = newValue }
    }
    var repeatMode: RepeatMode = .off {
        didSet {
            UserDefaults.standard.set(repeatMode.rawValue, forKey: "player.repeat")
            // Mode rides the full-state snapshot; the
            // toggle sites don't all call persistState(),
            // so mark dirty for the periodic flush (H37).
            statePersistDirty = true
        }
    }

    private(set) var shuffleEnabled = false {
        didSet {
            UserDefaults.standard.set(shuffleEnabled, forKey: "player.shuffle")
            statePersistDirty = true
        }
    }

    /// fix231: a manual drag reorder (or a smart-order pick)
    /// breaks the album's own sequencing, so the
    /// album-order no-transition rule stops applying for
    /// the rest of this queue. Reset when a new queue
    /// starts in `play(tracks:source:...)`.
    private var albumOrderBrokenByReorder = false

    /// Apple Music AutoPlay: when the effective order runs out
    /// with repeat off, similar songs are appended and playback
    /// continues. Persisted like shuffle/repeat.
    var autoPlayEnabled = false {
        didSet {
            UserDefaults.standard.set(autoPlayEnabled, forKey: "player.autoPlay")
            if autoPlayEnabled {
                // 重新开启续播即重置枯竭守卫（fix194）：
                // 上一轮零新增暂停不带进新一轮。
                resetAutoPlayDryGuard()
                prefetchAutoPlayIfNeeded()
            } else {
                autoPlayFetchTask?.cancel()
                autoPlayFetchTask = nil
            }
        }
    }

    /// AutoMix master switch: the queue capsule and
    /// 设置 → AutoMix share `AutoMix017Preferences.isEnabled`
    /// (the same `automix.enabled` key the retired store
    /// wrote); this setter is the single write path so
    /// switching off also settles any in-flight transition
    /// and re-applies the resident loudness trim under the
    /// new switch state.
    func setAutoMixEnabled(_ enabled: Bool) {
        AutoMix017Preferences.shared.isEnabled = enabled
        autoMixEnabled = enabled
        if !enabled {
            cancelTransition()
        } else {
            autoMixCoordinator.configurationDidChange()
        }
        applyResidentTrimFromDisk()
    }

    /// Stored mirror of `AutoMix017Preferences.isEnabled` so
    /// `@Observable` views (the playback-page capsule) track
    /// the toggle; every write goes through
    /// `setAutoMixEnabled`, which keeps the two in step.
    private(set) var autoMixEnabled = AutoMix017Preferences.shared.isEnabled

    // MARK: - Output route perception

    /// The current output port's name ("扬声器", an
    /// AirPlay receiver, Bluetooth headphones…), from
    /// `AVAudioSession.currentRoute`.
    var currentOutputRouteName: String {
#if os(iOS)
        AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? "未知输出"
#else
        "未知输出"
#endif
    }

    var isAirPlayRoute: Bool {
#if os(iOS)
        AVAudioSession.sharedInstance().currentRoute.outputs
            .contains { $0.portType == .airPlay }
#else
        false
#endif
    }

    var isBluetoothRoute: Bool {
#if os(iOS)
        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP
                || $0.portType == .bluetoothLE
        }
#else
        false
#endif
    }

    /// Hardware output latency (render → ear), seconds.
    /// Perception layer only: seam scheduling never
    /// reads this (an estimated compensation would
    /// pollute local playback when the estimate is
    /// wrong — Coda's AirPlay v1 rule).
    var outputLatencySeconds: TimeInterval {
#if os(iOS)
        AVAudioSession.sharedInstance().outputLatency
#else
        0
#endif
    }

    /// The media position the listener is hearing right
    /// now: the render position minus the output
    /// latency. For countdowns and "how long until I
    /// hear the seam" perception; playback state and
    /// seam triggers keep using the render clock.
    var audiblePlaybackTime: TimeInterval {
        max(livePlaybackTime - outputLatencySeconds, 0)
    }

    /// Seconds until the listener hears the current
    /// track end (perception-layer countdown).
    var audibleRemainingSeconds: TimeInterval {
        max(duration - audiblePlaybackTime, 0)
    }

    /// Whether AutoPlay can fetch similar songs for the current
    /// queue's tail. Local/unknown-source tracks have no similar
    /// source, so the queue button disables (official behaviour
    /// for imported music).
    var autoPlayAvailable: Bool {
        guard !isFMMode, let seed = autoPlaySeedTrack else { return false }
        return Self.autoPlayPlatform(for: seed) != nil
    }

    private var autoPlaySeedTrack: Track? {
        if let lastPosition = effectiveOrder.indices.last,
           effectiveOrder.indices.contains(lastPosition) {
            return queue[effectiveOrder[lastPosition]]
        }
        return currentTrack
    }

    private static func autoPlayPlatform(for track: Track) -> LXCatalogPlatform? {
        let source = (track.source ?? track.sourceMetadata["source"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch source {
        case "", "wy", "163", "netease", "neteasecloudmusic", "cloudmusic":
            return .wy
        case "tx", "qq", "qqmusic", "qq-music":
            return .tx
        case "kg": return .kg
        case "kw": return .kw
        // Legacy am/dz/ytm seeds (build132): no catalogue
        // remains to continue from, so auto-play reports
        // unavailable instead of inventing a route.
        default:
            return nil
        }
    }

    func toggleAutoPlay() {
        guard !isFMMode, autoPlayAvailable else { return }
        autoPlayEnabled.toggle()
    }

    func toggleAutoMix() {
        setAutoMixEnabled(!autoMixEnabled)
    }

    var volume: Float = 1 {
        didSet {
#if os(iOS)
            // iOS output volume is owned by the system. The visible control
            // is MPVolumeView; the chain stays at the fade gain so it
            // cannot cap the system volume behind the user's back.
            applyChainVolume()
#else
            applyChainVolume()
            UserDefaults.standard.set(volume, forKey: "player.volume")
#endif
        }
    }

    /// Playback speed is owned by the player so it is consistent across the
    /// full-screen player, mini-player, CarPlay and interruption resume.
    var playbackRate: Float = 1 {
        didSet {
            let clamped = min(max(playbackRate, 0.5), 2.0)
            if clamped != playbackRate {
                playbackRate = clamped
                return
            }
            UserDefaults.standard.set(Double(playbackRate), forKey: "player.playbackRate")
            // fix227-C ⑦ 倍速即时重锚：先以旧锚点算当前
            // 外推位置，再以新速率重锚，进度/歌词不跳变。
            reanchorTimelineClock(
                to: estimatedPlaybackTime(),
                rate: isPlaying ? Double(playbackRate) : 0)
            guard isPlaying else { return }
            backendSetRate(playbackRate)
            lyricSeekRevision &+= 1
            updateSystemLyric()
            // The sampler's sleep was scaled by the old rate.
            restartLyricSampling()
            NowPlayingManager.shared.updateElapsed(nowPlayingAnchorElapsed, rate: nowPlayingAnchorRate)
#if os(iOS)
            // fix245：倍速变化即时发布小组件新速率，
            // 外推与本体同倍速，不再恒 1x 分叉。
            HomeWidgetStatePublisher.shared.publish(
                track: currentTrack, isPlaying: isPlaying, duration: duration,
                elapsed: livePlaybackTime, rate: timelineEffectiveRate,
                artworkData: lyricArtworkData,
                next: naturalNextTrack, reanchor: true)
#endif
        }
    }

    private(set) var isFMMode = false
    /// 心动模式归属平台（fix170）：QQ 心动队列尾续拉
    /// 官方沉浸刷歌流；网易云心动维持种子智能列表
    /// 重载口径。非心动队列为 nil。
    @ObservationIgnored private var heartbeatPlatform: LXCatalogPlatform?
    /// QQ 心动模式是否生效中（fix217）：推荐页心动卡
    /// 以此判定卡面跟随正在播曲目。归属本身不入观察
    /// （与 starMixRadioID 同口径），卡面重算由
    /// currentTrack 变化驱动、读时取现值。
    var isQQHeartbeatActive: Bool { heartbeatPlatform == .tx }
    /// 网易云心动红心歌单 id（fix194）：队尾续播以
    /// 队尾曲为种子走 intelligence 列表再生（官方
    /// 心动滚动语义），不再只靠 simiSong 通用续播
    /// 枯竭见底。非网易云心动队列为 nil。
    @ObservationIgnored private var heartbeatPlaylistID: Int?
    /// QQ 歌手漫游 Star Mix 电台 id（fix171）：队尾
    /// 续拉同一电台的下一批歌曲；非 Star Mix 队列
    /// 为 nil。卡片左下「当前曲」以此判归属。
    @ObservationIgnored private(set) var starMixRadioID: String?
    private(set) var fmUpcoming: [Track] = []
    /// Where playback was most recently started from, newest first —
    /// surfaced as "Recently Played" in the Dock menu.
    private(set) var recentContexts: [PlayContext] = []
    /// Songs actually started on this device, newest first. Separate from the
    /// NetEase play-count ranking and from `recentContexts`, which stores places.
    private(set) var recentTracks: [Track] = []
    /// The lyric line under the MeloX timeline focus, for the mini player
    /// and other compact surfaces. Nil before the first line or without
    /// lyrics.
    var currentLyricLine: LyricLine? {
        guard let highlightedLyricID else { return nil }
        return lyricsStore.lyrics.first { $0.id == highlightedLyricID }
    }
    /// The time basis MeloX lyric views render against: the scrub preview
    /// while dragging, the seek target while AVPlayer catches up, and the
    /// engine position otherwise.
    var karaokeTime: TimeInterval {
        if isScrubbing { return progress }
        if let lyricSeekTarget { return lyricSeekTarget.target }
        return estimatedPlaybackTime()
    }

    /// fix227-C ⑦ 外推播放位置：拖动预览与 seek 乐观锚
    /// 优先（与 karaokeTime 同口径），其余读外推时钟。
    /// 引擎采样由位置环 100ms 喂入（死区/硬重锚吸收
    /// 漂移），本读数零引擎查询；系统面锚点仍读
    /// livePlaybackTime 原始引擎位置，精度不降。
    func estimatedPlaybackTime(at date: Date = Date()) -> TimeInterval {
        if isScrubbing { return progress }
        if let lyricSeekTarget { return lyricSeekTarget.target }
        guard backendHasItem else { return progress }
        return timelineClock.position(at: date, duration: duration)
    }

    /// 外推时钟的有效速率：真正出声时才推进。缓冲/加载/
    /// 续播 seek 未落地时为 0，时钟冻结在引擎实测位置，
    /// 不外推假进度（与 nowPlayingAnchorRate 同口径，
    /// 另加缓冲冻结）。
    /// fix245：internal 供小组件发布器心跳回读同口径速率。
    var timelineEffectiveRate: Double {
        (isPlaying && backendIsAudiblyPlaying && !isBuffering && !isRestoringSeek)
            ? Double(playbackRate) : 0
    }

    /// seek/切歌/倍速/暂停落定等事件的即时重锚：外推
    /// 时钟与 2Hz 发布值同帧落到事件位置，不等下一
    /// 周期采样或发布节拍。
    private func reanchorTimelineClock(to position: TimeInterval, rate: Double) {
        timelineClock.reanchor(to: position, rate: rate)
        if progress != position {
            progress = position
        }
        lastProgressPublishAt = Date()
    }
    var activePanel: RightPanel?
    /// iPad 迷你栏歌词/队列右侧抽屉（2027-01-02 定版：
    /// 右侧滑出、无压暗、在迷你栏上方不挡栏、系统液态
    /// 玻璃）。根窗口 overlay 呈现，迷你栏按钮切换。
    var miniUtilityDrawer: RightPanel?
    var showNowPlaying = false
    /// 用户主动点播计数：play(tracks:)/playTrack/playQueueIndex
    /// 等用户入口每次真正开始播放时递增；自动切歌
    /// （advanceToNext/startPlaying）不递增。主窗口据此
    /// 判定本次播放的来源 tab（搜索内点播武装迷你栏并
    /// 展开播放页，自动切歌不重复展开）。
    private(set) var userPlayBeganToken = 0
    /// Set by the player screen (tap on the artist); the main window pushes it onto the current tab.
    var pendingDestination: Destination?

    /// Resolves the artist-page destination for one of a track's artists
    /// by the track's source platform. Returns nil when the artist cannot
    /// be opened (blank name, or a platform with no artist page); the
    /// unsupported-platform case keeps its toast, the blank-name case is
    /// a silent no-op so a tap on a non-navigable name does nothing.
    func artistDestination(for artist: ArtistRef, track: Track) -> Destination? {
        guard !artist.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let source = (track.source ?? track.sourceMetadata["source"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch source {
        case "", "wy", "163", "netease", "neteasecloudmusic", "cloudmusic":
            return artist.id > 0
                ? .artist(artist.id, seedName: artist.name, seedAvatarURL: artist.picUrl?.resizedImageURL(512))
                : .lxArtist(source: .wy, name: artist.name, avatarURL: artist.picUrl,
                            artistID: artist.providerID)
        default:
            let key = ["qq", "qqmusic", "qq-music"].contains(source) ? "tx" : source
            guard let platform = LXCatalogPlatform(rawValue: key) else {
                FeedbackCenter.shared.show("暂不支持打开该平台的歌手页", kind: .failure)
                return nil
            }
            // Tracks carry the platform-native singer id (QQ mid)
            // on the artist ref;
            // pass it through so follow/brief on the artist page
            // never has to guess the singer from the name alone.
            // The page still resolves by official search when a
            // track arrived without one.
            let providerID = artist.providerID ?? (artist.id > 0 ? String(artist.id) : nil)
            return .lxArtist(source: platform, name: artist.name, avatarURL: artist.picUrl,
                             artistID: providerID)
        }
    }

    /// Opens the artist page of one of the current track's artists and closes the player.
    /// Used where the player has no presentation of its own to host the
    /// artist page (iPad embedded player, macOS): the main window pushes
    /// the destination onto the current tab. The iPhone full-screen
    /// player instead presents the artist page over itself (see
    /// NowPlayingView) so the player stays up underneath.
    func openArtist(_ artist: ArtistRef, for track: Track) {
        guard let destination = artistDestination(for: artist, track: track) else { return }
        pendingDestination = destination
        showNowPlaying = false
    }

    /// Opens a destination from a surface without its own
    /// navigation stack (queue panel overlay): closes the
    /// panel and player, the main window pushes the
    /// destination onto the current tab.
    func openDestination(_ destination: Destination) {
        activePanel = nil
        pendingDestination = destination
        showNowPlaying = false
    }

    /// The list the player is walking through, in effective order.
    var activeQueue: [Track] {
        effectiveOrder.compactMap { queue.indices.contains($0) ? queue[$0] : nil }
    }

    /// Upcoming rows of the current cycle (effective positions
    /// after the current one), occurrence-accurate. The queue UI
    /// iterates these so duplicate songs keep distinct identities
    /// and row actions land on the exact occurrence tapped.
    var upcomingEntries: [QueueEntry] {
        guard currentIndex >= 0, currentIndex + 1 < effectiveOrder.count else {
            return []
        }
        // 不设上限（#125：原 prefix(200) 使队列显示截断，
        // 用户要求不限量；列表渲染走 List/LazyVStack 懒加载）。
        return ((currentIndex + 1)..<effectiveOrder.count).map { position in
            QueueEntry(position: position, track: queue[effectiveOrder[position]])
        }
    }

    /// 完整队列（生效序全部位置，含当前曲之前的已播段）：
    /// 队列 UI 用它渲染，打开时定位当前行、可向上翻看
    /// 已播歌曲、向下滚到队尾。不设数量上限。
    var queueEntries: [QueueEntry] {
        effectiveOrder.indices.compactMap { position -> QueueEntry? in
            let queueIndex = effectiveOrder[position]
            guard queue.indices.contains(queueIndex) else { return nil }
            return QueueEntry(position: position, track: queue[queueIndex])
        }
    }

    /// 队列 UI 全量列表的拖动重排（fix232 全行可拖）：
    /// 已播行、当前行与待播行均可拖起、落点不限段。
    /// 已播行拖入待播段重新排入待播、待播行拖入已播
    /// 段移出待播；拖当前行只改其队列位置、播放不
    /// 中断（currentIndex 跟随出现位置、下一首按新
    /// 位置之后取）。顺序规划走纯函数层，预取/分析
    /// 作废与 LX 预解析刷新走既有手动重排路径。
    func moveQueueEntries(
        fromOffsets: IndexSet, toOffset: Int, settle: Bool = true
    ) {
        guard let planned = PlaybackQueuePlan.moveEntries(
            order: effectiveOrder, block: playNextIndices,
            currentIndex: currentIndex,
            fromOffsets: fromOffsets, toOffset: toOffset) else { return }
        statePersistDirty = true
        effectiveOrder = planned.order
        playNextIndices = planned.block
        currentIndex = planned.currentIndex
        pendingCycleOrder = nil
        // fix241-C ④ 队列拖动去抖：手柄拖动跨行只改
        // 本地生效序（settle=false），中间顺序不付
        // AutoMix 作废 + LX 预解析刷新；松手由
        // settleQueueDragReorder 一次结算。onMove
        // （VoiceOver）等非拖动调用 settle=true 即时
        // 结算，语义不变。
        guard settle else {
            queueDragReorderPending = true
            armQueueDragSettleBackstop()
            return
        }
        queueDragReorderPending = false
        queueDragSettleTask?.cancel()
        queueDragSettleTask = nil
        noteManualQueueReorder()
#if os(iOS)
        refreshLXPreResolves()
#endif
    }

    /// fix241-C ④：拖动松手一次结算。未跨行（无待
    /// 结算重排）时无操作。
    func settleQueueDragReorder() {
        queueDragSettleTask?.cancel()
        queueDragSettleTask = nil
        guard queueDragReorderPending else { return }
        queueDragReorderPending = false
        noteManualQueueReorder()
#if os(iOS)
        refreshLXPreResolves()
#endif
    }

    /// 拖动手势被打断（onEnded 不来）的结算兜底：
    /// 末次跨行后 1.5 秒无新跨行即结算，避免顺序
    /// 改了却永不作废旧预取。正常松手先于兜底结算
    /// 并取消本任务；按住不动超过 1.5 秒会中途结算
    /// 一次，后续跨行重新记待结算、松手再结算。
    private func armQueueDragSettleBackstop() {
        queueDragSettleTask?.cancel()
        queueDragSettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, !Task.isCancelled else { return }
            self.settleQueueDragReorder()
        }
    }

    var upcomingTracks: [Track] {
        upcomingEntries.map(\.track)
    }

    func playQueueIndex(_ index: Int) {
        guard effectiveOrder.indices.contains(index) else { return }
        if index == currentIndex {
            if !isPlaying { togglePlayPause() }
            return
        }
        userPlayBeganToken += 1
        jumpToEffectivePosition(index)
    }

    /// Track-based jump kept for CarPlay's Up Next list, which
    /// hands back a track rather than a position: lands on the
    /// first upcoming occurrence of that track.
    func jumpTo(_ track: Track) {
        let key = track.playbackKey
        if let entry = upcomingEntries.first(where: { $0.track.playbackKey == key }) {
            jumpToQueuePosition(entry.position)
            return
        }
        if let position = effectiveOrder.firstIndex(where: {
            queue[$0].playbackKey == key
        }) {
            jumpToQueuePosition(position)
        }
    }

    /// Queue-row tap: jump within the effective order without the
    /// user-play token (the player is already open; arming logic
    /// for fresh taps does not apply).
    func jumpToQueuePosition(_ position: Int) {
        guard effectiveOrder.indices.contains(position), position != currentIndex else {
            return
        }
        jumpToEffectivePosition(position)
    }

    /// Starts the effective position, keeping the play-next block
    /// semantics: tapping a queued play-next entry starts it in
    /// place — the block entries queued before it stay in the
    /// queue as the played segment right before the new current
    /// row, so Previous and tapping them still reach them
    /// (F4-14, user decision 2026-12-18); tapping any other row
    /// moves the pending play-next block to right after the
    /// tapped row.
    private func jumpToEffectivePosition(_ position: Int) {
        // 块内跳播原地起播、块外跳播移块（纯函数
        // 规划，Coda 借鉴 #6）；startEffectivePosition
        // 负责修剪已被到达的块成员。
        guard let plan = PlaybackQueuePlan.jumpPlan(
            order: effectiveOrder, block: playNextIndices,
            position: position) else { return }
        effectiveOrder = plan.order
        startEffectivePosition(plan.targetPosition, autoAdvance: false)
    }

    /// Starts playback at an effective position. Play-next entries
    /// at or before the new position (including the one starting)
    /// leave the pending block: they have been reached or passed.
    private func startEffectivePosition(_ position: Int, autoAdvance: Bool,
                                        startOffset: TimeInterval = 0) {
        guard effectiveOrder.indices.contains(position) else { return }
        currentIndex = position
        if !playNextIndices.isEmpty {
            playNextIndices = PlaybackQueuePlan.prunedBlock(
                order: effectiveOrder, block: playNextIndices,
                startedPosition: position)
        }
        startPlaying(queue[effectiveOrder[position]],
                     resumeAt: startOffset > 0 ? startOffset : nil,
                     autoAdvance: autoAdvance,
                     transitionEntry: startOffset > 0)
        // fix194：起播即查队尾预取窗。原挂载点在 AutoMix
        // drive 尾部（1Hz 节流且多重守卫后），队尾窗在
        // 起播瞬间命中时不等下一 tick；预取守卫自带
        // 距离与单飞判定，此处多调一次无副作用。
        prefetchAutoPlayIfNeeded()
    }

    /// Removes queue entries by queue index and remaps every
    /// index-based structure. Callers only remove entries after
    /// the current position, so `currentIndex` stays valid.
    private func removeQueueEntries(_ queueIndices: [Int]) {
        statePersistDirty = true
        guard !queueIndices.isEmpty else { return }
        let removed = Set(queueIndices)
        queue = queue.enumerated()
            .filter { !removed.contains($0.offset) }
            .map(\.element)
        let planned = PlaybackQueuePlan.removingEntries(
            order: effectiveOrder, block: playNextIndices, removed: removed)
        effectiveOrder = planned.order
        playNextIndices = planned.block
        pendingCycleOrder = nil
        noteManualQueueReorder()
    }

    var hasCurrentTrack: Bool { currentTrack != nil }

    /// 最近播放的歌手名（按最近出现顺序去重）：关注歌手
    /// 排序用（#139 批 4 自 PlaybackRecentSnapshot 迁入，
    /// 派生逻辑逐字保留；读 recentTracks 注册追踪）。
    var recentArtistNames: [String] {
        var seen = Set<String>()
        var names: [String] = []
        for track in recentTracks {
            for artist in track.artists where seen.insert(artist.name).inserted {
                names.append(artist.name)
            }
        }
        return names
    }

    /// Whether the system can restore something meaningful after the app has
    /// been terminated or the AVPlayer item has been released.
    var hasResumablePlayback: Bool {
        currentTrack != nil || !queue.isEmpty || !recentContexts.isEmpty
    }

    @ObservationIgnored private var lastProgressPersistAt = Date.distantPast
    @ObservationIgnored private var lastPositionPersistAt = Date.distantPast
    func savePlaybackProgress() {
        // Periodic/pause/background save: the full state
        // only re-encodes when a structural mutation
        // marked it dirty (heat fix H37); the position
        // file below is the progress authority restore
        // prefers.
        flushPersistedStateIfDirty()
        // The lightweight position file is written synchronously so a
        // background kill cannot lose it to a still-encoding snapshot.
        persistPosition(progress)
        lastProgressPersistAt = Date()
    }

    var currentQuality: AudioQuality {
        // The current network's desired tier (Coda reads the
        // preference directly; no per-track override).
        SettingsManager.shared.effectiveAudioQuality
    }

    /// The tier the current stream is actually playing at, normalized
    /// through `AudioQuality(lxType:)`. Nil while unresolved or when
    /// the stored result belongs to another track (a late resolver
    /// must never label the next song with the previous tier).
    var currentServedQuality: AudioQuality? {
        guard servedQualityTrackKey == currentTrack?.playbackKey,
              let servedQuality else { return nil }
        return AudioQuality(lxType: servedQuality)
    }

    /// Position in the highest-to-lowest quality order (smaller =
    /// better), compared by LX type so the legacy 320k alias
    /// (.higher) ranks with .exhigh. Platform-independent twin of
    /// the iOS-only `qualityRank(_:)` used by the resolvers.
    nonisolated static func qualityTierRank(_ tier: AudioQuality) -> Int {
        AudioQuality.allCases.firstIndex { $0.lxType == tier.lxType } ?? .max
    }

    /// Canonical LX type for any provider vocabulary: LX types,
    /// NetEase level names, and numeric bitrate labels. Returns nil
    /// for "unknown" and anything unmappable, so an unverifiable
    /// label shows 检测中 instead of leaking raw text ("EXHIGH",
    /// "未知（音源未返回音质字段）") into the badge. Numeric labels
    /// bucket at the same 224 kbps threshold the stream measurement
    /// uses; the raw label survives in `servedQualityProviderLabel`
    /// and the log.
    nonisolated static func canonicalQualityType(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        if raw.lowercased() == "preview" { return "preview" }
        if let quality = AudioQuality(lxType: raw) { return quality.lxType }
        if let quality = AudioQuality(neteaseLevel: raw) { return quality.lxType }
        let numeric = raw.lowercased()
            .replacingOccurrences(of: "kbps", with: "")
            .replacingOccurrences(of: "k", with: "")
        if let kbps = Int(numeric), kbps > 0 {
            return kbps >= 224 ? "320k" : "128k"
        }
        return nil
    }

    /// The one write path for the badge truth. Normalizes the
    /// display tier, records the provider label and measured tier
    /// beside it, and logs the four-value对照 (请求档 / 解析档 /
    /// 实测档 / 显示档 + 判定依据) whenever the badge value changes.
    private func publishServedQuality(displayRaw: String?,
                                      providerLabel: String?,
                                      measuredTier: String?,
                                      basis: String,
                                      for track: Track) {
        // A preview stream keeps its 试听 identity: the
        // measured bitrate of a 30-second clip must never
        // relabel it as a full-song tier.
        let isPreview = displayRaw?.lowercased() == "preview"
            || providerLabel?.lowercased() == "preview"
        let display = isPreview ? "preview" : Self.canonicalQualityType(displayRaw)
        let measured = Self.canonicalQualityType(measuredTier)
        let previousDisplay = servedQualityTrackKey == track.playbackKey ? servedQuality : nil
        servedQualityProviderLabel = providerLabel
        servedQualityMeasuredTier = measured
        servedQualityMeasured = measured != nil
        servedQuality = display
        servedQualityTrackKey = track.playbackKey
        NowPlayingManager.shared.updateResolvedQuality(display, for: track)
        if display != previousDisplay {
            logServedQualityBadge(track: track, providerLabel: providerLabel,
                                  measuredTier: measured, display: display, basis: basis)
        }
    }

    /// Clears the badge truth for a new resolve (track change or
    /// re-resolve after a pick), logging the visible reset to 检测中
    /// so a stale tier can be traced if one ever survives.
    private func clearServedQuality(for track: Track) {
        let previousDisplay = servedQuality
        servedQuality = nil
        servedQualityProviderLabel = nil
        servedQualityMeasuredTier = nil
        servedQualityMeasured = false
        servedQualityTrackKey = nil
        if previousDisplay != nil {
            logServedQualityBadge(track: track, providerLabel: nil,
                                  measuredTier: nil, display: nil,
                                  basis: "新解析开始，旧徽标已清除")
        }
    }

    /// Four-value对照 log for every badge update: what was selected,
    /// what the resolve requested (after the processing cap), what
    /// the source returned, what the file measured, and what the
    /// badge now shows, with the判定依据.
    private func logServedQualityBadge(track: Track,
                                       providerLabel: String?,
                                       measuredTier: String?,
                                       display: String?,
                                       basis: String) {
        let selection = qualitySelectionTier ?? currentQuality
        let requested = requestedQualityTier ?? selection
        let providerCanonical = Self.canonicalQualityType(providerLabel)
        let providerLine: String = {
            guard let providerLabel else { return "无" }
            if let providerCanonical, providerCanonical != providerLabel {
                return "\(providerLabel) → 规范化 \(providerCanonical)"
            }
            return providerLabel
        }()
        let displayLine = display.flatMap(AudioQuality.init(lxType:))?.sourceDisplayName ?? "检测中"
        DiagnosticLogStore.shared.append(
            level: .info, category: "播放音质",
            message: "徽标更新：《\(track.name)》→ \(displayLine)",
            detail: [
                "歌曲：\(track.name) · \(track.artistNames)",
                "所选音质：\(selection.displayName)（\(selection.lxType)）",
                "请求档：\(requested.displayName)（\(requested.lxType)）",
                "解析档（音源返回）：\(providerLine)",
                "实测档：\(measuredTier ?? "未测出")",
                "显示档：\(displayLine)\(display.map { "（\($0)）" } ?? "")",
                "判定依据：\(basis)",
            ].joined(separator: "\n"), runCategory: .source)
    }

    // MARK: - CodaChain playback chain (Coda 0.1.7)
    //
    // The whole playback backend is Coda 0.1.7's chain: the
    // streaming engine (`CodaChainEngine`, two decks over
    // `CodaChainAudioPlayer`) driven through the AutoMix017
    // engine/coordinator pair, fed by `CodaChainSourceResolver`
    // (official accounts + LX scripts + local files racing under
    // the source-mode rules). The retired AVPlayer/EngineAudioPlayer
    // dual chain, its byte-mirror loader and the pre-resolve
    // standby probe are gone; the service-level flow follows
    // Coda's `PlayerService`: resolve → open (with a whole-file
    // retry for parser-class failures) → publish, and source
    // switches land at the live position with rollback to the
    // previous stream on failure.

    @ObservationIgnored private let chainEngine = CodaChainEngine()
    @ObservationIgnored private lazy var autoMixEngine = AutoMix017Engine(facade: chainEngine)
    @ObservationIgnored private let autoMixAnalyzer = AutoMix017AudioAnalyzer()
    @ObservationIgnored private lazy var autoMixCoordinator = makeAutoMixCoordinator()

    /// One opened stream, in the shape the service publishes
    /// from. iOS builds it from `ResolvedSource`; macOS (where
    /// the AudioSources layer is not compiled) builds it from
    /// the desktop official/unblock resolve.
    private struct LoadedSource {
        var url: URL
        var headers: [String: String] = [:]
        var quality: AudioQuality?
        var qualityToken: String?
        var bitrate: Int?
        var format: String?
        var sourceLabel: String
        /// Catalogue platform code of the serving source, for
        /// lyric realignment against the served cut.
        var platformCode: String = "wy"
        var isLocal: Bool
        var isTrial: Bool

        /// The LX type the badge publishes for this stream.
        var displayRaw: String? {
            if isTrial { return "preview" }
            return qualityToken ?? quality?.lxType
        }

        /// Explicit memberwise init: the `init(resolved:)`
        /// below would otherwise suppress the synthesized
        /// one the memberwise call sites rely on.
        init(url: URL, headers: [String: String] = [:],
             quality: AudioQuality?, qualityToken: String?,
             bitrate: Int?, format: String?,
             sourceLabel: String, platformCode: String = "wy",
             isLocal: Bool, isTrial: Bool) {
            self.url = url
            self.headers = headers
            self.quality = quality
            self.qualityToken = qualityToken
            self.bitrate = bitrate
            self.format = format
            self.sourceLabel = sourceLabel
            self.platformCode = platformCode
            self.isLocal = isLocal
            self.isTrial = isTrial
        }

#if os(iOS)
        init(resolved: ResolvedSource) {
            url = resolved.url
            headers = resolved.headers
            quality = resolved.quality
            qualityToken = resolved.qualityToken
            bitrate = resolved.bitrate
            format = resolved.format
            sourceLabel = resolved.displayName
            platformCode = resolved.pin?.platform
                ?? resolved.sourceID.platformCode ?? "wy"
            isLocal = resolved.isLocal
            isTrial = resolved.isTrial
        }
#endif
    }

    @ObservationIgnored private var currentLoadedSource: LoadedSource?
    /// URL of the stream currently loaded on the chain
    /// (PlayerStore's beat analysis reads it).
    @ObservationIgnored private var currentResolvedURL: URL?
    var currentAudioSourceURL: URL? { currentResolvedURL }
    /// The source identity serving the current stream, for the
    /// quality picker's exact current-row match.
#if os(iOS)
    private(set) var servingSourceID: AudioSourceID?
#endif
    /// A source switch is landing (the picker shows it).
    private(set) var isSwitchingSource = false
    /// Bitrate of the serving stream when the source reported
    /// one (the picker's header line).
    var currentServedBitrate: Int? {
        guard servedQualityTrackKey == currentTrack?.playbackKey else { return nil }
        return currentLoadedSource?.bitrate
    }
#if os(iOS)
    /// The resolved source serving now (the picker's current
    /// line reads it).
    var servingResolvedSource: ResolvedSource? { currentResolvedSource }
    /// The custom pin serving now, when a script is playing.
    var servingPin: CustomSourcePin? {
        servingSourceID == .custom ? currentResolvedSource?.pin : nil
    }
#endif
    /// AutoMix transition progress for the quality capsule
    /// (Coda `AutoMixTransitionStatus`).
    let autoMixTransition = AutoMixTransitionStatus()

    /// The network flipped under a playing song: migrate to
    /// the new network's desired quality (Coda).
    func migrateToCurrentNetworkQuality() {
        guard isPlaying, let track = currentTrack else { return }
        let target = SettingsManager.shared.effectiveAudioQuality
        let serving = currentServedQuality ?? requestedQualityTier
        guard target != serving else { return }
        Task { @MainActor [weak self] in
            await self?.selectQualityAndWait(
                target, alwaysHighest: SettingsManager.shared.alwaysHighestQuality,
                track: track)
        }
    }
    /// Fade gain applied on top of the chain volume (1 = unity;
    /// on iOS the system owns output volume, fades dip below
    /// unity briefly; on macOS it multiplies `volume`).
    @ObservationIgnored private var chainFadeGain: Float = 1
    /// A chain load is in flight (start, switch or retry): the
    /// position tick keeps buffering honest meanwhile.
    @ObservationIgnored private var chainLoadInFlight = false
    /// Consecutive stream-failure re-resolves for the current
    /// start (the old four-round bad-source budget).
    @ObservationIgnored private var streamFailureRounds = 0
    /// Last configuration the coordinator was armed with; a
    /// change re-arms the seam (item ⑬).
    @ObservationIgnored private var lastAutoMixConfiguration: AutoMix017Configuration?
    /// Single-deck fallback armed by the coordinator, executed
    /// at the plan's seam point by the position tick.
    @ObservationIgnored private var pendingSingleDeckFallback:
        (context: PreparedAutoMix017Context, generation: Int)?
    @ObservationIgnored private var singleDeckFadeInFlight = false
    /// Smart-order pick bookkeeping: one pick per track start.
    @ObservationIgnored private var orderPickGeneration = -1
    @ObservationIgnored private var orderWarmTask: Task<Void, Never>?
    /// fix222 items 9/10: order-settled state for the
    /// current track. Prefetch-class work (audio window,
    /// LX pre-resolve, next-track pre-resolve, cover
    /// prefetch, AutoMix warm-up) waits until the pick
    /// has decided and the 2 s debounce (fix202) has
    /// passed without a new pick, so a pick can no
    /// longer discard work started for the displaced
    /// next track. Manual targets are exempt.
    @ObservationIgnored private var orderSettled = true
    /// fix241-C ④：队列拖动待结算标记与兜底任务。
    @ObservationIgnored private var queueDragReorderPending = false
    @ObservationIgnored private var queueDragSettleTask: Task<Void, Never>?
    @ObservationIgnored private var orderSettleDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var currentStartWasManual = false
    /// Normalized playback key of the manual next target
    /// (play-next block head), exempt from the settle
    /// gate.
    @ObservationIgnored private var manualExemptNextKey: String?
    /// fix222 power deferral: the pick decision was
    /// deferred by low-power/thermal state; recovery
    /// re-runs it (or, past the settle deadline,
    /// catches the analyses up).
    @ObservationIgnored private var pickDeferredByPower = false
    @ObservationIgnored private var powerStateObservers: [NSObjectProtocol] = []
    /// 应用内省电开关上次已知值（fix227-B）：开
    /// 关翻转检测用，无关 defaults 写入不触发
    /// 恢复路径。
    @ObservationIgnored private var lastKnownAppPowerSaving = false
    /// Cache limit last folded into the engine settings.
    @ObservationIgnored private var chainSettingsCacheLimit: Int64 = -1
    /// Last chain-settings refresh (heat fix H34: the
    /// per-tick refresh now runs at most every 5 s).
    @ObservationIgnored private var lastChainSettingsRefreshAt: TimeInterval = 0
    /// Spectrum analysis gate observer (heat fix H13):
    /// installs/removes the engine tap with the gate.
    @ObservationIgnored private var spectrumAnalysisObserver: NSObjectProtocol?
    /// Last full AutoMix drive (heat fix H35: 1 Hz
    /// while the seam is far away).
    @ObservationIgnored private var lastAutoMixDriveAt: TimeInterval = 0
    /// Normalized next/upcoming cache for the AutoMix
    /// drive (H35), keyed by the raw peeked tracks'
    /// identities so a queue edit invalidates it.
    @ObservationIgnored private var normalizedPeekCache:
        (generation: Int, currentIndex: Int, nextKey: String?,
         upcomingKeys: [String], next: Track?, upcoming: [Track])?
    /// Full-state persist dirty flag (heat fix H37):
    /// structural mutations set it (via persistState()
    /// and the recents/mode writers); the periodic
    /// save only encodes when it is set.
    @ObservationIgnored private var statePersistDirty = true
    @ObservationIgnored private var positionTickerTask: Task<Void, Never>?
    /// fix227-C ⑦ 外推时钟：位置环每 tick 以引擎采样喂入，
    /// UI/进度条/歌词读 estimatedPlaybackTime 外推值；
    /// progress 发布降为 2Hz（见 handlePositionTick）。
    @ObservationIgnored private var timelineClock = PlaybackTimelineClock()
    @ObservationIgnored private var lastProgressPublishAt = Date.distantPast
    /// NowPlaying elapsed 写入节拍的独立记账：与改前同一
    /// 0.45/1.9 位置差门，不随 progress 发布降频变化。
    @ObservationIgnored private var lastNowPlayingElapsedSent: TimeInterval?
    @ObservationIgnored private var tickerGeneration = 0
    /// Frozen-position buffering backstop (the chain reports
    /// `.loading` itself; this covers a deck whose position
    /// stops without a state change).
    @ObservationIgnored private var chainStallPosition: TimeInterval = -1
    @ObservationIgnored private var chainStallSince: Date?
    @ObservationIgnored private var chainStallBuffering = false
    @ObservationIgnored private var chainPlaybackEnded = false
    @ObservationIgnored fileprivate var stallAnchorWall: Date?
    @ObservationIgnored fileprivate var stallAnchorPosition: TimeInterval = -1
    @ObservationIgnored fileprivate var stallRecoverySuppressedUntil: Date = .distantPast
    /// 卡住换源轮次（build-164 复核 M2）：streamFailureRounds
    /// 被 startPlaying 与装载成功双清零，卡住路径的 12 轮
    /// 上限永不触发；专用计数在真正换源时 +1，位置实质
    /// 推进（≥15 秒）或切歌时清零，≥4 走终态。
    @ObservationIgnored private var stallRecoveryRounds = 0
    /// 健康推进累计（复核 N1）：单锚窗增量只有 0.1–2 秒，
    /// 「单窗 ≥15 秒」永不触发；改为累计满 15 秒清零轮次。
    @ObservationIgnored private var stallHealthyAdvance: TimeInterval = 0
    @ObservationIgnored fileprivate var lastPrepareDuration: TimeInterval = 0
    @ObservationIgnored private var resolveDurationSamples: [TimeInterval] = []

#if os(iOS)
    @ObservationIgnored private var currentResolvedSource: ResolvedSource?
    /// Cache lease held for the playing cached file; its
    /// playbackKey is the protected key cache trims must keep.
    @ObservationIgnored private var currentCacheLease: CodaChainCacheLease?
    @ObservationIgnored private var activeCacheWriter: CodaChainStreamingAudioCacheWriter?
    @ObservationIgnored private var standbyCacheWriter: CodaChainStreamingAudioCacheWriter?
    /// Resolved incoming sources by coordinator source identity,
    /// held between the coordinator's resolve and the hand-over
    /// adoption (or its discard).
    @ObservationIgnored private var incomingResolvedSources:
        [ObjectIdentifier: ResolvedSource] = [:]
    /// A next track resolved ahead of its start by the handoff
    /// preparation; consumed by the start (or the coordinator's
    /// resolve) when it still matches the request.
    private struct PreparedNextResolved {
        let trackKey: String
        let requestedQuality: AudioQuality
        let sourceMode: PlaybackSourceMode
        let resolved: ResolvedSource
        let preparedAt: Date
        /// fix249 面B⑤：新鲜期取地址实际有效期与
        /// 600 秒上限的较小者——min(expiresAt-30s,
        /// preparedAt+600s)。旧 150 秒一刀切让长效
        /// 地址被反复重解析（预取 churn）；expiresAt
        /// 未知（本地/无签名）按 600 秒封顶，临期
        /// 地址提前 30 秒失效留重解析余量。
        var isFresh: Bool {
            let cap = preparedAt.addingTimeInterval(600)
            let deadline = resolved.expiresAt
                .map { min($0.addingTimeInterval(-30), cap) }
                ?? cap
            return Date() < deadline
        }
    }
    @ObservationIgnored private var preparedNextResolved: PreparedNextResolved?
#endif

    /// The playbackKey cache maintenance must never evict: the
    /// playing file's lease key, else the current track's.
    var protectedCachePlaybackKey: String? {
#if os(iOS)
        currentCacheLease?.playbackKey ?? currentTrack?.playbackKey
#else
        currentTrack?.playbackKey
#endif
    }

    // MARK: Chain setup

    /// Wires the chain once at runtime start: engine settings,
    /// spectrum feed, engine/coordinator callbacks, the
    /// position ticker, the AutoMix017 self-checks and the
    /// LX host warm-up. The signal path is direct: rate node
    /// → AutoMix EQ → master limiter, no user effect nodes.
    private func setupChain() {
        refreshChainSettings(force: true)
        // Heat fix H13: the spectrum tap follows the
        // analysis gate instead of staying installed for
        // the whole session. Gate closed (background, no
        // bars, no backdrop) → sampleSink = nil → the
        // deck removes its filter entry and the mixer
        // tap uninstalls; gate open → the cached feed
        // (which follows per-track store swaps through
        // the feed box) reinstalls.
        applySpectrumTapState()
        registerPowerStateObservers()
        spectrumAnalysisObserver = NotificationCenter.default.addObserver(
            forName: AudioSpectrum.analysisStateDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applySpectrumTapState()
            }
        }
        bindChainEvents()
        // fix241-C ②：冷启动不强制创建 AutoMix 协调
        // 器、不预跑自检——协调器 lazy 首次真用（起播
        // 后 drive/warmUp）时创建，自检随首次起播
        // 后台补跑（runAutoMixSelfChecksOnce）。
        startPositionTicker()
        DiagnosticLogStore.shared.append(
            level: .info, category: "播放链",
            message: "CodaChain 播放链已加载",
            detail: "Coda 0.1.7 Streaming 流式管线 + LXHostPreload + AutoMix017（AGPL-3.0），双 deck 引擎驱动", runCategory: .playback)
        // LX host warm-up is not done here (perf fix
        // 4.2 + fix241-C ②): refreshLXPreResolves
        // gates warm-up/pre-resolve until first play
        // or entering the queue surface; a tap before
        // that waits on the host-readiness gate in
        // the resolve path. IOSMainWindow still calls
        // LXHostCoordinator.warmUp() directly at cold
        // start — that call site is outside this
        // face's file list and needs the same gate.
    }

    @ObservationIgnored private var autoMixSelfChecksDone = false

    /// AutoMix017 自检（fix241-C ② 延迟到首次起播）：
    /// 纯计算+日志，detached utility 后台跑，不占
    /// 起播关键路径；每进程只跑一次。
    private func runAutoMixSelfChecksOnce() {
        guard !autoMixSelfChecksDone else { return }
        autoMixSelfChecksDone = true
        Task.detached(priority: .utility) {
            let check = AutoMix017SelfChecks.runSelfChecks()
            DiagnosticLogStore.shared.append(
                level: check.passed == check.total ? .info : .warning,
                category: "自动过渡",
                message: "AutoMix017 自检 \(check.passed)/\(check.total) 通过",
                detail: check.failures.isEmpty
                    ? "Coda 0.1.7 规划器/过渡控制器/协调器 15 项等价物自检"
                    : "未通过：\(check.failures.joined(separator: "；"))", runCategory: .playback)
        }
    }

    /// Installs or removes the engine spectrum tap to
    /// match the analysis gate (heat fix H13). Setting
    /// `sampleSink = nil` removes the deck's filter
    /// entry, which uninstalls the mixer tap outright.
    private func applySpectrumTapState() {
        if AudioSpectrum.shared.isAnalysisEnabled {
            if autoMixEngine.sampleSink == nil {
                autoMixEngine.sampleSink =
                    AudioSpectrum.shared.engineTapFeed()
            }
        } else if autoMixEngine.sampleSink != nil {
            autoMixEngine.sampleSink = nil
        }
    }

    /// Folds the music-cache limit into the engine settings
    /// (cache switch + per-file cap). The user agent stays the
    /// chain default (the LX agent the CDNs expect) and the
    /// output sample-rate cap keeps the settings default
    /// (fix241: 96 kHz, user-approved deviation from
    /// Coda); this fold never overrides it.
    ///
    /// Heat fix H34: called from the 10 Hz position
    /// tick, this used to spawn a Task + actor hop +
    /// volume statfs ten times a second just to notice
    /// a settings change. It now runs at most every
    /// 5 s (a limit change lands within 5 s), and the
    /// volume read itself is cached inside
    /// MusicCacheManager.
    private func refreshChainSettings(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastChainSettingsRefreshAt >= 5 else { return }
        lastChainSettingsRefreshAt = now
        Task { @MainActor [weak self] in
            let limit = await MusicCacheManager.shared.effectiveLimitBytes()
            guard let self, force || limit != self.chainSettingsCacheLimit else { return }
            self.chainSettingsCacheLimit = limit
            var settings = self.chainEngine.settings
            settings.enableAudioCache = limit > 0
            settings.maximumCacheFileBytes = limit > 0
                ? min(limit, 512_000_000) : 512_000_000
            self.chainEngine.settings = settings
        }
    }

    private func bindChainEvents() {
        autoMixEngine.onStateChanged = { [weak self] in
            self?.handleChainStateChanged()
        }
        autoMixEngine.onSeekCompleted = { [weak self] in
            self?.handleChainSeekCompleted()
        }
        autoMixEngine.onEnded = { [weak self] in
            self?.handleChainEnded()
        }
        autoMixEngine.onFailure = { [weak self] error in
            self?.handleChainFailure(error)
        }
    }

    private func handleChainStateChanged() {
        let state = autoMixEngine.state
        if state == .playing {
            chainPlaybackEnded = false
            if !chainLoadInFlight { isBuffering = false }
            handoffFirstAudioReached()
            if !isScrubbing, lyricSeekTarget == nil {
                lyricSeekRevision &+= 1
                updateSystemLyric()
            }
        } else if state == .loading {
            isBuffering = true
        } else if state == .paused || state == .ready {
            isBuffering = false
        }
        updateListeningTime()
    }

    private func handleChainEnded() {
        chainPlaybackEnded = true
        // A hand-over in flight owns the end: the controller
        // finishes the outgoing deck itself and the incoming
        // song is already adopted; advancing here would skip it.
        if autoMixCoordinator.isEngaged { return }
        handleItemEnded()
    }

    private func handleChainSeekCompleted() {
        guard seekInFlight else { return }
        seekInFlight = false
        seekRetryCount = 0
        if queuedSeekTarget == nil {
            if let pending = lyricSeekTarget {
                let landed = backendPosition
                let resolved = landed.isFinite ? landed : pending.target
                lyricSeekTarget = nil
                progress = resolved
                lyricSeekRevision &+= 1
                beginSeekVerification(landed: resolved)
                updateSystemLyric()
                persistPosition(resolved)
            }
            let completions = queuedSeekCompletions
            queuedSeekCompletions = []
            completions.forEach { $0() }
            restoreAudioAfterSeek()
        }
        drainSeek()
        updateListeningTime()
    }

    // MARK: Coordinator wiring

    private func makeAutoMixCoordinator() -> AutoMix017PlaybackCoordinator {
        let coordinator = AutoMix017PlaybackCoordinator(
            engine: autoMixEngine,
            analyzer: autoMixAnalyzer,
            resolve: { [weak self] track in
                guard let self else { throw CancellationError() }
                return try await self.resolveIncomingForAutoMix(track)
            },
            discard: { [weak self] source in
                self?.discardIncomingForAutoMix(source)
            })
        coordinator.onTransitionBegan = { [weak self] context, plan in
            guard let self else { return }
            self.transitionBeganGeneration = self.resolveGeneration
            self.beginHandoffBackgroundTask(reason: "自动过渡")
            self.autoMixTransition.begin(title: context.incoming.name)
            self.armPillWatchdog(context: context, plan: plan)
        }
        coordinator.onTransitionProgress = { [weak self] fraction in
            self?.autoMixTransition.update(fraction: fraction)
        }
        coordinator.onPlaybackHandoff = { [weak self] context in
            self?.adoptAutoMixHandoff(context)
        }
        coordinator.onTransitionCompleted = { [weak self] context in
            self?.clearPillWatchdog()
            self?.autoMixTransition.end()
            self?.completeAutoMixHandoff(context)
        }
        coordinator.onTransitionEnded = { [weak self] in
            // A begun transition was cancelled (skip/pause/seek)
            // or its completion was dropped: clear the mix pill
            // so the quality capsule comes back.
            guard let self, self.autoMixTransition.isActive else { return }
            self.clearPillWatchdog()
            self.autoMixTransition.end()
            DiagnosticLogStore.shared.append(
                level: .info, category: "自动过渡",
                message: "过渡已结束（取消或降级），音质胶囊恢复",
                detail: "胶囊档位：\(self.currentServedQuality?.displayName ?? "未定")，来源：\(self.servedSourceLabel ?? "未知")", runCategory: .playback)
        }
        coordinator.onSingleDeckFallback = { [weak self] context in
            guard let self else { return }
            // The deck could not prepare, but the plan's entry
            // point still governs: arm the fallback and let the
            // position tick fire it at the seam.
            self.pendingSingleDeckFallback = (context, self.resolveGeneration)
            DiagnosticLogStore.shared.append(
                level: .warning, category: "自动过渡",
                message: "双 deck 准备失败，已武装单 deck 淡出衔接",
                detail: "入场点 \(String(format: "%.1f", context.plan.incomingStartTime)) 秒，seam 点执行淡出+推进", runCategory: .playback)
        }
        return coordinator
    }

    /// The coordinator's resolve: the handoff preparation's
    /// answer first, then the LX readiness gate, then a direct
    /// prefetch-purpose resolve. The resolved source is held
    /// for adoption and its cache writer is installed on the
    /// standby deck before the coordinator loads it.
    private func resolveIncomingForAutoMix(
        _ track: Track
    ) async throws -> AutoMix017IncomingSource {
        let quality = SettingsManager.shared.effectiveAudioQuality
#if os(iOS)
        let resolved: ResolvedSource
        if let prepared = consumePreparedNextResolved(for: track, quality: quality) {
            resolved = prepared
        } else {
            switch LXHostCoordinator.shared.gate(
                track: track, quality: quality,
                remaining: remainingSeconds, deckBAllowance: 12) {
            case .ready(let gated):
                resolved = gated
            case .pending, .missed:
                // Same merge discipline as performPreResolve
                // (perf fix 6.1): await the gate task, else
                // resolve directly at prefetch priority.
                if let gated = await LXHostCoordinator.shared.awaitPreResolve(
                    track: track, quality: quality) {
                    resolved = gated
                } else {
                    // fix223 item X4: shared prefetch
                    // answer cache — the prefetcher
                    // window or the ladder may already
                    // hold this track's answer.
                    // fix247: on a metered path the
                    // shared prefetch gate refuses new
                    // races, which killed every seam on
                    // cellular. The incoming resolve is
                    // seam-essential — this song starts
                    // playing seconds later either way —
                    // so it resolves at playback purpose
                    // there; beyond-next prefetch stays
                    // gated.
                    if CodaChainSourceResolver.shared.meteredNow {
                        resolved = try await CodaChainSourceResolver.shared
                            .resolve(track: track, quality: quality,
                                     purpose: .playback)
                    } else {
                        resolved = try await CodaChainSourceResolver.shared
                            .resolveSharedPrefetch(
                                track: track, quality: quality, path: .autoMix)
                    }
                }
            }
        }
        let incoming = AutoMix017IncomingSource(
            source: AutoMix017PlaybackSource(
                url: resolved.url, format: resolved.format,
                bufferDuration: 8, headers: resolved.headers),
            isLocal: resolved.isLocal,
            servedQuality: resolved.qualityToken ?? resolved.quality?.lxType,
            durationMS: track.durationMS > 0 ? track.durationMS : nil)
        incomingResolvedSources[ObjectIdentifier(incoming)] = resolved
        await installStandbyWriter(track: track, resolved: resolved,
                                   requestedQuality: quality)
        return incoming
#else
        let loaded = try await resolveMacOSSource(track: track, quality: quality)
        return AutoMix017IncomingSource(
            source: AutoMix017PlaybackSource(
                url: loaded.url, format: loaded.format,
                bufferDuration: 8, headers: loaded.headers),
            isLocal: loaded.isLocal,
            servedQuality: loaded.qualityToken ?? loaded.quality?.lxType,
            durationMS: track.durationMS > 0 ? track.durationMS : nil)
#endif
    }

    private func discardIncomingForAutoMix(_ source: AutoMix017IncomingSource) {
#if os(iOS)
        if let resolved = incomingResolvedSources.removeValue(
            forKey: ObjectIdentifier(source)), let lease = resolved.cacheLease {
            Task { await lease.release() }
        }
        standbyCacheWriter?.cancel()
        standbyCacheWriter = nil
        autoMixEngine.installStandbyHTTPSink(nil)
#endif
    }

    /// Seconds left on the current track (render clock).
    private var remainingSeconds: TimeInterval {
        duration > 0 ? max(duration - livePlaybackTime, 0) : .infinity
    }

    // MARK: Opening streams

    private enum ChainOpenOutcome {
        case opened(LoadedSource)
        case noSourceAvailable
        /// Third-party mode with no enabled custom source
        /// (fix166): presented as guidance, not a failure.
        case noCustomSourceEnabled
        case failed(Error)
        case superseded
    }

    /// Resolves and loads one track on the chain, following
    /// Coda's `openResolvedSource` loop: resolve → load; a
    /// parser/codec failure retries once as a whole-file
    /// download; any other load failure reports the stream
    /// failed (the resolver excludes it) and the loop resolves
    /// the next candidate, until the sources run out.
    private func openResolvedSource(
        track: Track, generation: Int, requestedQuality: AudioQuality,
        startAt: TimeInterval
    ) async -> ChainOpenOutcome {
        chainLoadInFlight = true
        // generation 化清零（复核 S-a）：被 force 作废的旧
        // 装载恢复时不得清掉新装载的在途标志。
        defer { if generation == resolveGeneration { chainLoadInFlight = false } }
#if os(iOS)
        // A prepared handoff answer that still matches the
        // request opens directly (the LX start fast path).
        if let prepared = consumePreparedNextResolved(
            for: track, quality: requestedQuality) {
            let loaded = LoadedSource(resolved: prepared)
            if await loadChainSource(track: track, loaded: loaded,
                                     resolved: prepared, startAt: startAt,
                                     generation: generation) {
                return .opened(loaded)
            }
            guard generation == resolveGeneration, !Task.isCancelled else {
                return .superseded
            }
            await CodaChainSourceResolver.shared.streamFailed(
                prepared, track: track, error: autoMixEngine.error)
        }
        var passes = 0
        while passes < 6 {
            passes += 1
            guard generation == resolveGeneration, !Task.isCancelled else {
                return .superseded
            }
            let resolved: ResolvedSource
            do {
                resolved = try await CodaChainSourceResolver.shared.resolve(
                    track: track, quality: requestedQuality, purpose: .playback)
            } catch let error as CodaChainResolveError {
                if case .noCustomSourceEnabled = error { return .noCustomSourceEnabled }
                if case .noSourceAvailable = error { return .noSourceAvailable }
                if case .cancelled = error { return .superseded }
                return .failed(error)
            } catch {
                return .failed(error)
            }
            guard generation == resolveGeneration, !Task.isCancelled else {
                if let lease = resolved.cacheLease {
                    Task { await lease.release() }
                }
                return .superseded
            }
            let loaded = LoadedSource(resolved: resolved)
            if await loadChainSource(track: track, loaded: loaded,
                                     resolved: resolved, startAt: startAt,
                                     generation: generation) {
                return .opened(loaded)
            }
            guard generation == resolveGeneration, !Task.isCancelled else {
                return .superseded
            }
            // The stream itself failed: exclude it and let the
            // next pass resolve another candidate.
            await CodaChainSourceResolver.shared.streamFailed(
                resolved, track: track, error: autoMixEngine.error)
        }
        return .failed(CodaChainResolveError.allSourcesFailed([]))
#else
        do {
            let loaded = try await resolveMacOSSource(
                track: track, quality: requestedQuality)
            guard generation == resolveGeneration, !Task.isCancelled else {
                return .superseded
            }
            if await loadChainSource(track: track, loaded: loaded,
                                     startAt: startAt, generation: generation) {
                return .opened(loaded)
            }
            return .failed(autoMixEngine.error ?? URLError(.cannotOpenFile))
        } catch {
            return .failed(error)
        }
#endif
    }

    /// Loads one resolved source on the active deck. A
    /// parser/codec-class failure retries once through a
    /// whole-file download (Coda's `playsAsWholeFile` path);
    /// the deck itself already retried a NetEase CDN twin host
    /// for network-class failures.
    private func loadChainSource(
        track: Track, loaded: LoadedSource,
        resolved: ResolvedSource? = nil,
        startAt: TimeInterval, generation: Int
    ) async -> Bool {
        let extended = startAt > 0 || loaded.isLocal
        let bufferDuration = extended ? 30.0 : 8.0
#if os(iOS)
        if let resolved {
            await installActiveWriter(track: track, resolved: resolved,
                                      requestedQuality: requestedQualityTier ?? currentQuality)
        } else {
            activeCacheWriter?.cancel()
            activeCacheWriter = nil
            autoMixEngine.installActiveHTTPSink(nil)
        }
#endif
        var started = await autoMixEngine.load(
            loaded.url, identifier: track.playbackKey, headers: loaded.headers,
            startAt: startAt, autoplay: isPlaying,
            bufferDuration: bufferDuration,
            startTimeout: loaded.url.isFileURL ? nil : AutoMix017StreamTimeout.noData)
        guard generation == resolveGeneration, !Task.isCancelled else { return false }
        if !started, !loaded.url.isFileURL,
           StreamAttempts.playsAsWholeFile(autoMixEngine.error) {
            // The streaming parser could not read this stream:
            // download it whole and open it as a file.
            if let fileURL = try? await CodaChainWholeFileDownload.fetch(
                loaded.url, headers: loaded.headers, settings: chainEngine.settings) {
                guard generation == resolveGeneration, !Task.isCancelled else {
                    return false
                }
                started = await autoMixEngine.load(
                    fileURL, identifier: track.playbackKey, headers: [:],
                    startAt: startAt, autoplay: isPlaying,
                    bufferDuration: bufferDuration, startTimeout: nil)
            }
        }
        guard generation == resolveGeneration, !Task.isCancelled else { return false }
        if started {
            currentLoadedSource = loaded
            currentResolvedURL = loaded.url
#if os(iOS)
            CodaChainHostCooldown.shared.noteSuccess(host: loaded.url.host)
#endif
            // The re-resolve landed: the next freeze is a new
            // stall, not the tail of the suppressed one
            // (fix165; the flat 20 s window delayed round two
            // to exactly +20 s).
            stallRecoverySuppressedUntil = .distantPast
            stallAnchorWall = nil
#if os(iOS)
            if let resolved {
                currentResolvedSource = resolved
                servingSourceID = resolved.sourceID
                currentCacheLease = resolved.cacheLease
            }
#endif
            if let corrected = autoMixEngine.playbackDuration(
                referenceDuration: track.duration), corrected > 1 {
                duration = corrected
            }
        }
        return started
    }

#if os(iOS)
    private func installActiveWriter(track: Track, resolved: ResolvedSource,
                                     requestedQuality: AudioQuality) async {
        activeCacheWriter?.cancel()
        activeCacheWriter = await CodaChainStreamingAudioCacheWriter.make(
            track: track, url: resolved.url,
            requestedQuality: requestedQuality,
            servedQuality: resolved.qualityToken ?? resolved.quality?.lxType,
            providerLabel: nil,
            sourceLabel: resolved.displayName,
            platform: resolved.pin?.platform ?? resolved.sourceID.platformCode,
            settings: chainEngine.settings)
        if let writer = activeCacheWriter {
            autoMixEngine.installActiveHTTPSink { chunk in writer.receive(chunk) }
        } else {
            autoMixEngine.installActiveHTTPSink(nil)
        }
    }

    private func installStandbyWriter(track: Track, resolved: ResolvedSource,
                                      requestedQuality: AudioQuality) async {
        standbyCacheWriter?.cancel()
        standbyCacheWriter = await CodaChainStreamingAudioCacheWriter.make(
            track: track, url: resolved.url,
            requestedQuality: requestedQuality,
            servedQuality: resolved.qualityToken ?? resolved.quality?.lxType,
            providerLabel: nil,
            sourceLabel: resolved.displayName,
            platform: resolved.pin?.platform ?? resolved.sourceID.platformCode,
            settings: chainEngine.settings)
        if let writer = standbyCacheWriter {
            autoMixEngine.installStandbyHTTPSink { chunk in writer.receive(chunk) }
        } else {
            autoMixEngine.installStandbyHTTPSink(nil)
        }
    }

    /// Hands the prepared stream to a start (or the
    /// coordinator's resolve) when it still matches the
    /// request: same track, tier and source mode, fresh.
    private func consumePreparedNextResolved(
        for track: Track, quality: AudioQuality
    ) -> ResolvedSource? {
        guard let prepared = preparedNextResolved else { return nil }
        guard prepared.trackKey == track.playbackKey else { return nil }
        // A prepared official fallback in third-party
        // priority is re-asked at playback start (fix166):
        // the prefetch may have missed the custom sources
        // transiently, and the user-priority ask must get
        // its chance before the fallback plays.
        if prepared.resolved.officialFallback,
           SettingsManager.shared.playbackSourceMode == .thirdParty {
            // fix249 面B⑤：官方兜底起播前重问是既定
            // 流程、不是预取浪费，不计作废。
            dropPreparedNextResolved(countAsDiscard: false)
            DiagnosticLogStore.shared.append(
                level: .info, category: "后台衔接",
                message: "预备为官方兜底，起播前重问自定义源",
                detail: "《\(track.name)》", runCategory: .source)
            return nil
        }
        guard prepared.requestedQuality == quality,
              prepared.sourceMode == SettingsManager.shared.playbackSourceMode,
              prepared.isFresh,
              !prepared.resolved.url.isFileURL
                || FileManager.default.fileExists(atPath: prepared.resolved.url.path)
        else {
            dropPreparedNextResolved()
            DiagnosticLogStore.shared.append(
                level: .info, category: "后台衔接",
                message: "预备结果已过期，重新解析",
                detail: "《\(track.name)》的预备与当前请求不一致（音质/音源模式变化或地址过期）。", runCategory: .source)
            return nil
        }
        preparedNextResolved = nil
        DiagnosticLogStore.shared.append(
            level: .info, category: "后台衔接",
            message: "衔接命中预解析：《\(track.name)》",
            detail: "直接使用曲末前备好的地址起播，不再联网等待。", runCategory: .source)
        return prepared.resolved
    }

    private func dropPreparedNextResolved(countAsDiscard: Bool = true) {
        if countAsDiscard, preparedNextResolved != nil {
            BatteryUsageStore.shared.notePrefetchDiscarded()
        }
        if let lease = preparedNextResolved?.resolved.cacheLease {
            Task { await lease.release() }
        }
        preparedNextResolved = nil
    }
#endif

    // MARK: Resolve and load

    private func resolveAndLoad(_ track: Track, generation: Int,
                                requestedQuality: AudioQuality) async {
        guard !Task.isCancelled, generation == resolveGeneration else { return }
        isRestoringSeek = false
        let resolveStartedAt = Date()
        let startAt = pendingSeek ?? 0
        pendingSeek = nil
        let outcome = await openResolvedSource(
            track: track, generation: generation,
            requestedQuality: requestedQuality, startAt: startAt)
        guard generation == resolveGeneration, !Task.isCancelled else { return }
        switch outcome {
        case .opened(let loaded):
            recordResolveDuration(Date().timeIntervalSince(resolveStartedAt))
            // 不在此清 streamFailureRounds：坏链能装载成功、播一段再卡住，清零会让换源上限永不触发、反复选中同类坏链。轮次只在切歌/手动点播清（startPlaying）。
            consecutiveFailures = 0
            publishLoadedSource(loaded, track: track, generation: generation,
                                basis: "音源解析档")
            landAfterChainLoad(track: track, startAt: startAt)
        case .noCustomSourceEnabled:
            // A fixable setup state, not a resolve failure
            // (fix166): one guidance prompt and a stop — the
            // next song faces the same state, so an
            // auto-advance start stops here too instead of
            // burning the queue's failure budget.
            DiagnosticLogStore.shared.append(
                level: .info, category: "音源解析",
                message: "第三方模式无启用的自定义音源，已提示导入",
                detail: "《\(track.name)》未解析：第三方模式下没有启用的自定义音源。", runCategory: .source)
            FeedbackCenter.shared.show(
                "第三方模式下没有启用的自定义音源，请到设置-自定义源管理导入，或切换音源模式", kind: .info)
            stopAfterPlaybackFailure()
        case .noSourceAvailable:
            if currentStartWasAutoAdvance {
                skipAfterHandoffFailure(track: track, reason: "没有可用的播放音源")
            } else {
                FeedbackCenter.shared.show(
                    "没有可用的播放音源，请登录账号或启用音源", kind: .failure)
                stopAfterPlaybackFailure()
            }
        case .failed(let error):
            handleOpenFailure(track: track, generation: generation,
                              requestedQuality: requestedQuality,
                              startAt: startAt, error: error)
        case .superseded:
            break
        }
    }

    /// A start whose every source failed: an auto-advance
    /// start skips to the next song; a manual start stops
    /// with the real reason (Coda has no retry-once round —
    /// the resolver's own attempts are the budget).
    private func handleOpenFailure(track: Track, generation: Int,
                                   requestedQuality: AudioQuality,
                                   startAt: TimeInterval, error: Error) {
        DiagnosticLogStore.shared.append(
            level: .error, category: "播放换源",
            message: "《\(track.name)》音源解析失败",
            detail: AutoMix017Failure.describe(error), runCategory: .source)
        if currentStartWasAutoAdvance {
            skipAfterHandoffFailure(
                track: track, reason: "音源解析失败：\(error.localizedDescription)")
        } else {
            FeedbackCenter.shared.show(
                "《\(track.name)》音源不可用：\(error.localizedDescription)",
                kind: .failure)
            stopAfterPlaybackFailure()
        }
    }

    /// Publishes a loaded stream: badge truth, resident trim,
    /// cache protection, and the measurement probe.
    private func publishLoadedSource(_ loaded: LoadedSource, track: Track,
                                     generation: Int, basis: String) {
        isTrial = loaded.isTrial
        publishServedQuality(
            displayRaw: loaded.displayRaw,
            providerLabel: loaded.qualityToken ?? loaded.quality?.lxType,
            measuredTier: nil, basis: basis, for: track)
        applyResidentTrimFromDisk()
#if os(iOS)
        if let key = protectedCachePlaybackKey {
            Task { await MusicCacheManager.shared.trim(protectedPlaybackKey: key) }
        }
#endif
        probeLoadedSource(track: track, loaded: loaded, generation: generation)
    }

    /// Landing after a chain load: entry fades, lyric anchor,
    /// seek completions queued before the item existed, and
    /// the next-track preparation slices.
    private func landAfterChainLoad(track: Track, startAt: TimeInterval) {
        fadeTask?.cancel()
        if startAt > 0 {
            isRestoringSeek = true
            beginLyricSeek(to: startAt)
            let landed = backendPosition
            if landed.isFinite {
                lyricSeekTarget = nil
                progress = landed
                lyricSeekRevision &+= 1
                beginSeekVerification(landed: landed)
                persistPosition(landed)
            }
            isRestoringSeek = false
            updateSystemLyric()
        }
        // fix235：先落定缓冲态再重锚，否则
        // timelineEffectiveRate 读到起播时的 isBuffering
        // 旧值，环与外推时钟仍按冻结发布。
        isBuffering = autoMixEngine.state == .loading
        // fix235：落地即同帧重锚四处表面（startAt 为 0
        // 时此前不重锚，NowPlaying 速率与灵动岛环要等
        // 下一节拍/歌词行才从冻结翻到推进）。
        reanchorSystemSurfaces(landed: livePlaybackTime)
        if startTransitionEntry {
            backendGain = 0
            fadeVolume(to: chainRestingGain, duration: 0.8,
                       curve: AutoMix017Preferences.shared.configuration.fadeCurve)
        } else if fadeEnabled {
            backendGain = 0
            fadeVolume(to: chainRestingGain, duration: 0.6)
        } else {
            backendGain = chainRestingGain
        }
        isPlaying = true
        // 全新起播的 isPlaying 同值赋值不触发 didSet，
        // 在此补触发监听开始（fix170 复核 S1）：流字
        // 段已由 publishLoadedSource 落定，QQ 上下文
        // 捕获与 NCBL `_plv` 在此才有真实流信息；
        // beginListeningStart 自带 startScrobbled 守
        // 卫防重复。
        beginListeningStart(track: track)
        if !queuedSeekCompletions.isEmpty {
            let completions = queuedSeekCompletions
            queuedSeekCompletions = []
            completions.forEach { $0() }
        }
        handoffFirstAudioReached()
        scheduleTrackChangePreResolves(generation: resolveGeneration)
        warmUpAutoMixForCurrentTrack()
        updateHandoffPreparation(position: livePlaybackTime)
    }

    /// Measures the loaded file (bitrate tier, trial-length
    /// guard, lyric realignment) off the start path. A stream
    /// measured as a short preview for a full-length song is
    /// rejected and re-resolved, exactly as the old chain did.
    private func probeLoadedSource(track: Track, loaded: LoadedSource,
                                   generation: Int) {
        Task { [weak self] in
            guard let self else { return }
            let asset = AVURLAsset(url: loaded.url)
            let probed = await self.loadAudioTrack(from: asset, timeout: 6)
            guard generation == self.resolveGeneration,
                  self.currentTrack?.playbackKey == track.playbackKey else { return }
            var measured = await Self.measuredQuality(
                claimed: loaded.qualityToken ?? loaded.quality?.lxType,
                track: probed)
            if measured == nil, let bitrate = loaded.bitrate, bitrate > 0 {
                measured = AudioSourceTiers.tier(forBitrate: bitrate)?.lxType
            }
            if measured == nil {
                measured = Self.tierFromURL(loaded.url)
            }
            let assetSeconds = (try? await asset.load(.duration))?.seconds ?? 0
            guard generation == self.resolveGeneration,
                  self.currentTrack?.playbackKey == track.playbackKey else { return }
            // Trial-length guard: a ≤35 s file for a ≥60 s song
            // is a preview fragment wearing a full tier's label.
            if !loaded.isTrial, assetSeconds > 0, assetSeconds <= 35,
               track.duration >= 60 {
#if os(iOS)
                if let resolved = self.currentResolvedSource {
                    await CodaChainSourceResolver.shared.streamFailed(
                        resolved, track: track, error: nil)
                }
#endif
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "播放音质",
                    message: "《\(track.name)》音源为试听片段，正在换源",
                    detail: String(format: "实测时长 %.0f 秒，曲库时长 %.0f 秒", assetSeconds, track.duration), runCategory: .source)
                self.startPlaying(track, indexUnchanged: true,
                                  resumeAt: self.progress > 3 ? self.progress : nil,
                                                                    autoAdvance: self.currentStartWasAutoAdvance)
                return
            }
            let verified = self.verifiedServedQuality(
                providerQuality: loaded.displayRaw, audioTrack: probed)
            let display = loaded.isTrial ? "preview" : (verified ?? measured)
            self.publishServedQuality(
                displayRaw: display,
                providerLabel: loaded.qualityToken ?? loaded.quality?.lxType,
                measuredTier: measured,
                basis: measured != nil ? "文件实测档" : "音源解析档", for: track)
            await self.realignLyrics(
                for: track,
                servedPlatform: loaded.platformCode,
                generation: generation)
        }
    }

    // MARK: Stream switching (quality picker)

    /// Lands a different stream of the current song at the
    /// live position (Coda's `switchStream`): on failure the
    /// previous stream reloads at the same position and the
    /// published state rolls back.
    private func switchStream(
        to loaded: LoadedSource,
        resolved: ResolvedSource? = nil,
        track: Track
    ) async -> Bool {
        guard currentTrack?.playbackKey == track.playbackKey else { return false }
        cancelTransition()
        let generation = resolveGeneration
        let position = backendHasItem ? livePlaybackTime : progress
        let wasPlaying = isPlaying
        let previousLoaded = currentLoadedSource
        let previousServed = (
            servedQuality, servedQualityProviderLabel, servedQualityMeasuredTier,
            servedQualityMeasured, servedQualityTrackKey, isTrial)
#if os(iOS)
        let previousResolved = currentResolvedSource
        let previousLease = currentCacheLease
        let previousServingID = servingSourceID
#else
        let previousResolved: ResolvedSource? = nil
#endif
        isSwitchingSource = true
        defer { isSwitchingSource = false }
        chainLoadInFlight = true
        let started = await loadChainSource(
            track: track, loaded: loaded,
            resolved: resolved,
            startAt: position, generation: generation)
        if generation == resolveGeneration { chainLoadInFlight = false }
        guard generation == resolveGeneration,
              currentTrack?.playbackKey == track.playbackKey else { return false }
        if started {
#if os(iOS)
            if let previousLease, previousLease.entryID != currentCacheLease?.entryID {
                Task { await previousLease.release() }
            }
#endif
            publishLoadedSource(loaded, track: track, generation: generation,
                                basis: "音源切换")
            reanchorSystemSurfaces(landed: livePlaybackTime)
            persistPosition(livePlaybackTime)
            if wasPlaying, autoMixEngine.state != .playing {
                backendPlay()
            }
            warmUpAutoMixForCurrentTrack()
            return true
        }
        // Roll back to the previous stream at the same position.
        if let previousLoaded {
            _ = await loadChainSource(
                track: track, loaded: previousLoaded,
                resolved: previousResolved,
                startAt: position, generation: generation)
            servedQuality = previousServed.0
            servedQualityProviderLabel = previousServed.1
            servedQualityMeasuredTier = previousServed.2
            servedQualityMeasured = previousServed.3
            servedQualityTrackKey = previousServed.4
            isTrial = previousServed.5
#if os(iOS)
            servingSourceID = previousServingID
#endif
            reanchorSystemSurfaces(landed: livePlaybackTime)
        }
        FeedbackCenter.shared.show("音源切换失败，已恢复原音源", kind: .failure)
        return false
    }

#if os(iOS)
    /// The picker's pick landing (Coda `switchSource(to:choice)`):
    /// resolve the chosen source exactly, then switch streams
    /// at the live position with rollback. A pick made while
    /// the song is still loading replaces the loading stream
    /// (Coda `switchStream` with a choice); offline picks
    /// only save the preference.
    func switchSource(to choice: PlaybackSourceChoice, quality: AudioQuality,
                      track: Track) async {
        guard currentTrack?.playbackKey == track.playbackKey else { return }
        guard !isSwitchingSource else { return }
        if SettingsManager.shared.isOffline {
            FeedbackCenter.shared.show("联网后才能切换音源", kind: .info)
            return
        }
        // Same source, same tier, already serving: nothing to
        // land. While loading, the serving state is not the
        // pick's answer yet, so the pick still replaces it.
        if backendHasItem, !isBuffering, isCurrentChoice(choice, quality: quality) {
            let actual = currentServedQuality
            if let actual, actual != quality,
               !SettingsManager.shared.alwaysHighestQuality {
                FeedbackCenter.shared.show(
                    "当前可播放音质为\(actual.unifiedName)", kind: .info)
            }
            return
        }
        isSwitchingSource = true
        defer { isSwitchingSource = false }
        let resolved: ResolvedSource
        do {
            resolved = try await resolveChoice(choice, quality: quality, track: track)
        } catch {
            FeedbackCenter.shared.show(
                "该音源暂时无法播放：\(error.localizedDescription)", kind: .failure)
            return
        }
        if resolved.isTrial {
            FeedbackCenter.shared.show(
                "此音质仅可试听，继续原音质完整播放", kind: .failure)
            return
        }
        requestedQualityTier = quality
        qualitySelectionTier = quality
        let switched = await switchStream(
            to: LoadedSource(resolved: resolved), resolved: resolved, track: track)
        if switched {
            FeedbackCenter.shared.show(
                choice.switchedMessage(quality: resolved.quality), kind: .success)
            if let actual = resolved.quality, actual != quality,
               !SettingsManager.shared.alwaysHighestQuality {
                FeedbackCenter.shared.show(
                    "当前可播放音质为\(actual.unifiedName)", kind: .info)
            }
        }
    }

    private func isCurrentChoice(_ choice: PlaybackSourceChoice,
                                 quality: AudioQuality) -> Bool {
        switch choice {
        case .custom(let pin):
            return servingPin == pin
        case .downloaded:
            return servingSourceID == .local
        case .cached:
            return servingSourceID == .cache
        case .official:
            guard let currentTrack else { return false }
            return servingSourceID == AudioSourceQuery(track: currentTrack).origin
                && currentServedQuality == quality
        case .platform(let id, _):
            return servingSourceID == id && currentServedQuality == quality
        }
    }

    private func resolveChoice(_ choice: PlaybackSourceChoice, quality: AudioQuality,
                               track: Track) async throws -> ResolvedSource {
        switch choice {
        case .custom(let pin):
            return try await CodaChainSourceResolver.shared.resolvePin(
                track: track, pin: pin)
        case .platform(let id, _):
            return try await CodaChainSourceResolver.shared.resolve(
                track: track, source: id, quality: quality)
        case .official:
            // An official pick also becomes the current
            // network's desired quality (Coda).
            SettingsManager.shared.setDesiredQualityTier(
                DesiredQualityTier(legacyQuality: quality, alwaysHighest: false),
                metered: SettingsManager.shared.isCellularConnection)
            guard let own = AudioSourceQuery(track: track).origin else {
                throw AudioSourceMiss.noStream("没有官方音源")
            }
            return try await CodaChainSourceResolver.shared.resolve(
                track: track, source: own, quality: quality)
        case .downloaded, .cached:
            let copies = await CodaChainCacheBridge.shared.localCopies(for: track)
            let wantedDownload = choice == .downloaded
            guard let copy = copies.first(where: { $0.isDownload == wantedDownload })
            else {
                throw AudioSourceMiss.noStream("本地文件已不可用")
            }
            return await CodaChainCacheBridge.shared.resolvedSource(
                from: ResolvedAudioSource(
                    id: copy.isDownload ? .local : .cache, stream: copy.stream),
                track: track, requestedQuality: quality)
        }
    }
#endif

    @discardableResult
    func selectQualityAndWait(_ quality: AudioQuality, alwaysHighest: Bool,
                              track: Track) async -> Bool {
        guard currentTrack?.playbackKey == track.playbackKey else { return false }
        guard !isSwitchingSource else { return false }
        // Coda `switchStream` writes the preference first, so
        // it persists even when the switch itself must wait
        // (offline, still loading): the active network's
        // desired tier takes the choice.
        SettingsManager.shared.setDesiredQualityTier(
            alwaysHighest ? .highest
                : DesiredQualityTier(legacyQuality: quality, alwaysHighest: false),
            metered: SettingsManager.shared.isCellularConnection)
        if SettingsManager.shared.isOffline {
            FeedbackCenter.shared.show("音质偏好已保存，联网播放时生效", kind: .info)
            return false
        }
        // Already serving this tier: nothing to move. While
        // the song is still loading the pick replaces the
        // loading stream instead (Coda `switchStream`).
        if backendHasItem, !isBuffering, currentServedQuality == quality, !alwaysHighest {
            return true
        }
        isSwitchingSource = true
        defer { isSwitchingSource = false }
        qualitySelectionTier = quality
        requestedQualityTier = quality
#if os(iOS)
        let resolved: ResolvedSource
        do {
            resolved = try await CodaChainSourceResolver.shared.resolve(
                track: track, quality: quality, purpose: .playback)
        } catch {
            FeedbackCenter.shared.show(
                "当前音源暂不支持此音质，继续原音质播放", kind: .failure)
            return false
        }
        guard currentTrack?.playbackKey == track.playbackKey else { return false }
        if resolved.isTrial {
            FeedbackCenter.shared.show(
                "此音质仅可试听，继续原音质完整播放", kind: .failure)
            return false
        }
        let switched = await switchStream(
            to: LoadedSource(resolved: resolved), resolved: resolved, track: track)
        if switched, let actual = resolved.quality, actual != quality, !alwaysHighest {
            FeedbackCenter.shared.show(
                "当前可播放音质为\(actual.unifiedName)", kind: .info)
        }
        return switched
#else
        do {
            let loaded = try await resolveMacOSSource(track: track, quality: quality)
            return await switchStream(to: loaded, track: track)
        } catch {
            FeedbackCenter.shared.show(
                "当前音源暂不支持此音质，继续原音质播放", kind: .failure)
            return false
        }
#endif
    }

    // MARK: Chain failure handling

    /// A stream that failed mid-play (or never started):
    /// report it to the resolver (the pin or source is set
    /// aside by `StreamAttempts`), then re-resolve at the
    /// frozen position. Exhaustion is the resolver's: when
    /// every source is set aside the re-resolve fails and
    /// `handleOpenFailure` skips or stops.
    private func handleChainFailure(_ error: Error, forceDuringLoad: Bool = false) {
        // forceDuringLoad（build-164 卡住恢复）：装载等待超时后
        // 强制换源，startPlaying 会取消旧 resolveTask 并递增
        // generation 使旧装载作废，不与在途装载竞态发布。
        guard let track = currentTrack, forceDuringLoad || !chainLoadInFlight else { return }
        let position = backendPosition
        if position.isFinite, duration > 30, position > duration - 3 { return }
        streamFailureRounds += 1
        guard streamFailureRounds <= 12 else {
            if currentStartWasAutoAdvance {
                skipAfterHandoffFailure(
                    track: track, reason: "换源仍失败：\(error.localizedDescription)")
            } else {
                DiagnosticLogStore.shared.append(
                    level: .error, category: "播放换源",
                    message: "《\(track.name)》换源仍失败，已停止播放",
                    detail: AutoMix017Failure.describe(error), runCategory: .source)
                FeedbackCenter.shared.show("《\(track.name)》音源不可用，已停止播放", kind: .failure)
                stopAfterPlaybackFailure()
            }
            return
        }
#if os(iOS)
        let failedResolved = currentResolvedSource
        if let url = currentResolvedURL, url.isFileURL {
            Task { await MusicCacheManager.shared.removeEntry(forFileURL: url) }
        }
#endif
        DiagnosticLogStore.shared.append(
            level: .warning, category: "播放换源",
            message: "《\(track.name)》当前音源不可用，正在换源",
            detail: "\(AutoMix017Failure.describe(error))\n地址主机：\(currentResolvedURL?.host ?? "-")", runCategory: .source)
        let shortReason = error.localizedDescription.count > 40
            ? String(error.localizedDescription.prefix(40)) + "…"
            : error.localizedDescription
        FeedbackCenter.shared.show(
            "音源地址无法播放（\(shortReason)），正在换源重试", kind: .failure)
        let resumePosition = max(progress, position)
        let resumeAt = resumePosition > 3 ? resumePosition : nil
        let autoAdvance = currentStartWasAutoAdvance
#if os(iOS)
        // 先等坏候选排除落账再重新解析，否则新一轮解析
        // 可能抢在 markUnplayable 前又选中同一条坏链。
        Task { @MainActor [weak self] in
            if let failedResolved {
                await CodaChainSourceResolver.shared.streamFailed(
                    failedResolved, track: track, error: error)
            }
            guard let self, self.currentTrack?.playbackKey == track.playbackKey,
                  self.isPlaying else { return }
            self.startPlaying(track, indexUnchanged: true, resumeAt: resumeAt,
                              autoAdvance: autoAdvance)
        }
#else
        startPlaying(track, indexUnchanged: true, resumeAt: resumeAt,
                     autoAdvance: autoAdvance)
#endif
    }

    /// Stops the chain and releases its per-track resources
    /// (writers, lease, prepared answers). The next start
    /// loads onto a clean engine.
    private func stopChain() {
        // The chain is being torn down: settle the
        // coordinator and the mix pill with it, not just
        // the decks (idempotent for callers that already
        // cancelled the transition).
        cancelTransition()
        autoMixEngine.clear()
        currentLoadedSource = nil
        currentResolvedURL = nil
        chainPlaybackEnded = false
#if os(iOS)
        currentResolvedSource = nil
        servingSourceID = nil
        if let lease = currentCacheLease {
            currentCacheLease = nil
            Task { await lease.release() }
        }
        activeCacheWriter?.cancel()
        activeCacheWriter = nil
        standbyCacheWriter?.cancel()
        standbyCacheWriter = nil
        autoMixEngine.installActiveHTTPSink(nil)
        autoMixEngine.installStandbyHTTPSink(nil)
#endif
    }

    // MARK: Loudness trim & beat timeline

    /// Applies the current track's resident loudness trim
    /// from the analysis disk cache (whole-song constant
    /// toward the house level). No cached analysis → unity;
    /// the seam staging carries its own trims during overlaps.
    private func applyResidentTrimFromDisk() {
        guard let track = currentTrack else {
            autoMixEngine.setActiveDeckTrimDB(0)
            return
        }
        let configuration = AutoMix017Preferences.shared.configuration
        guard configuration.loudnessCompensationEnabled else {
            autoMixEngine.setActiveDeckTrimDB(0)
            return
        }
        let key = track.playbackKey
        Task { @MainActor [weak self] in
            let analysis = await AutoMix017AnalysisDiskStore.shared
                .loadAnalysis(forTrackKey: key)
            guard let self, self.currentTrack?.playbackKey == key else { return }
            let trim = self.autoMixCoordinator.loudnessTrimDB(
                for: analysis, configuration: configuration)
            self.autoMixEngine.setActiveDeckTrimDB(trim)
        }
    }

    /// Beat timeline for the flowing-light background,
    /// analyzed by the 017 analyzer (disk cache first, then a
    /// full-track pass). The caller owns source selection
    /// (cached file preferred, stream retry on failure).
    /// Beat timeline from an already-computed AutoMix
    /// analysis (fix223 item X3): memory/disk cache only,
    /// no decode. Returns nil on a cache miss so the
    /// caller can fall back to `beatTimeline(for:...)`,
    /// whose analyzer joins any in-flight AutoMix pass
    /// for the same track instead of decoding twice.
    func cachedBeatTimeline(for track: Track) async -> PlaybackBeatTimeline? {
        guard let analysis = await autoMixCoordinator
            .cachedAnalysis(for: track) else {
            return nil
        }
        return PlaybackBeatTimeline(analysis: analysis)
    }

    func beatTimeline(for track: Track, sourceURL: URL,
                      duration: TimeInterval) async -> PlaybackBeatTimeline? {
        let source = AutoMix017PlaybackSource(
            url: sourceURL, format: sourceURL.pathExtension,
            bufferDuration: 8, headers: [:])
        guard let analysis = await autoMixCoordinator.analysis(
            for: track, source: source, isLocal: sourceURL.isFileURL,
            duration: duration, level: servedQuality ?? "") else {
            return nil
        }
        return PlaybackBeatTimeline(analysis: analysis)
    }

    private func recordResolveDuration(_ seconds: TimeInterval) {
        resolveDurationSamples.append(seconds)
        if resolveDurationSamples.count > 40 {
            resolveDurationSamples.removeFirst(resolveDurationSamples.count - 40)
        }
    }

#if os(macOS)
    /// Desktop resolve: stage 4 removed the built-in NetEase
    /// playback chain and macOS has no plugin stream source
    /// (the CodaChain is iOS-only), so no source can answer
    /// here. The shell stays so the macOS target keeps
    /// compiling; every macOS resolve fails with this reason.
    private func resolveMacOSSource(track: Track, quality: AudioQuality) async throws -> LoadedSource {
        throw NSError(
            domain: "Cyanic.Player", code: -1,
            userInfo: [NSLocalizedDescriptionKey: "macOS 无可用音源"])
    }
#endif


    // MARK: - Engine position & system anchors

    /// Live playback position straight from the chain, for smooth
    /// per-frame karaoke highlighting (the published `progress` is
    /// intentionally coarse).
    var livePlaybackTime: TimeInterval {
        // Nothing loaded yet (cold-start restore still resolving the
        // source): the chain reports 0, but the lyric basis must stay on
        // the restored position (`progress`), not jump to the song start
        // and then leap forward when the restore seek lands.
        guard backendHasItem else { return progress }
        return backendPosition
    }

    /// 系统面（锁屏/控制中心/灵动岛经 Now Playing）的时间锚点：
    /// 与歌词同一引擎实时位置。粗粒度 `progress` 只供 UI，
    /// 不再供给系统面——此前锚点取 progress 可滞后真实位置
    /// 约半秒，且新曲发布把 elapsed 写 0，系统在解析窗口内
    /// 从 0 外推，锁屏进度与声音对不上。
    var nowPlayingAnchorElapsed: TimeInterval { livePlaybackTime }

    /// 锚点速率：只在真正出声时为播放速率；解析中或续播
    /// seek 未落地时为 0，系统停在锚点不外推假进度，seek
    /// 落地后由 reanchorSystemSurfaces 以落点重新锚定。
    var nowPlayingAnchorRate: Double {
        (isPlaying && backendHasItem && !isRestoringSeek)
            ? Double(playbackRate) : 0
    }

    /// seek 落地后的统一重锚：系统面无条件以引擎落点重写
    /// elapsed+rate（不等歌词行变化才纠正），歌词面强制
    /// 刷新并重启采样环。四处表面（播放页歌词、锁屏、
    /// 灵动岛、控制中心）从同一锚点出发。
    private func reanchorSystemSurfaces(landed: TimeInterval) {
        // fix227-C ⑦ 系统面重锚同帧重锚外推时钟，四处
        // 表面（播放页/锁屏/灵动岛/控制中心）同锚点。
        reanchorTimelineClock(to: landed, rate: timelineEffectiveRate)
        NowPlayingManager.shared.reanchor(elapsed: landed, rate: nowPlayingAnchorRate)
        #if os(iOS)
        refreshSystemLyricSurfaces()
        #endif
        restartLyricSampling()
#if os(iOS)
            HomeWidgetStatePublisher.shared.publish(
                track: currentTrack, isPlaying: isPlaying, duration: duration,
                elapsed: livePlaybackTime, rate: timelineEffectiveRate,
                artworkData: lyricArtworkData,
                next: naturalNextTrack, reanchor: true)
#endif
    }

    private var isInBackground: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .background
        #else
        false
        #endif
    }

    // MARK: Backend dispatch
    //
    // Every transport/position touchpoint goes through these
    // helpers onto the CodaChain, so NowPlaying, lyrics and
    // persistence read one position.

    /// Position reported by the chain's active deck.
    private var backendPosition: TimeInterval {
        autoMixEngine.currentPlaybackTime ?? progress
    }

    /// Whether the chain has a loaded track (vs. still resolving).
    private var backendHasItem: Bool {
        autoMixEngine.hasCurrentItem
    }

    /// 小组件命令桥读的内部访问口（fix187）：引擎是否已加载曲目。
    var hasLoadedBackendItem: Bool { backendHasItem }

    /// Whether the chain is audibly advancing right now.
    private var backendIsAudiblyPlaying: Bool {
        autoMixEngine.state == .playing
    }

    /// Whether audio is actually rendering (not merely requested):
    /// the chain playing and not buffering. Listening-time accrual
    /// keys off this so buffering stalls do not count as listened
    /// time.
    private var backendIsRenderingAudio: Bool {
        autoMixEngine.state == .playing && !isBuffering
    }

    /// Resting gain of the chain: unity — the loudness trim
    /// lives on the deck gains inside the transition
    /// controller, so the fade layer rests at 1.
    private var chainRestingGain: Float { 1 }

    /// Fade gain of the chain (1 = unity on iOS; the system owns
    /// output volume, fades only dip below unity briefly).
    private var backendGain: Float {
        get { chainFadeGain }
        set {
            chainFadeGain = newValue
            applyChainVolume()
        }
    }

    private func applyChainVolume() {
#if os(iOS)
        autoMixEngine.volume = chainFadeGain
#else
        autoMixEngine.volume = volume * chainFadeGain
#endif
    }

    private func backendPlay() {
        didStartPlaybackThisProcess = true
        // Rate changes while paused do not reach the deck (the
        // didSet only applies while playing), so re-assert it.
        autoMixEngine.rate = playbackRate
        autoMixEngine.play()
        // fix227-C ⑦ 恢复播放即时重锚：以链实测位置与
        // 当前速率起锚，周期采样随后只做漂移吸收。
        timelineClock.reanchor(to: backendPosition, rate: Double(playbackRate))
        startPositionTicker()
        restartLyricSampling()
    }

    private func backendPause() {
        autoMixEngine.pause()
        // fix227-C ⑦ 暂停落定冻结外推时钟在引擎实测
        // 位置（速率 0），暂停期读数不漂移。
        timelineClock.reanchor(to: backendPosition, rate: 0)
    }

    private func backendSetRate(_ rate: Float) {
        autoMixEngine.rate = rate
    }

    // MARK: - Lyrics synchronization (MeloX host wiring)
    //
    // MeloX's views derive focus from `PlayerStore.estimatedProgress()`
    // (this service's `karaokeTime`) plus the synchronizer's transition
    // scheduling. PlayerService only owns the seek-target hold (so lyrics
    // stay on the requested position while AVPlayer catches up), the
    // seek-revision bumps that re-anchor the synchronizer, and the system
    // surfaces' current-line feed (lock screen / Live Activity / lyrics
    // notifications), computed with MeloX's own timeline.

    /// Seek target the engine has not landed on yet. While set, lyric time
    /// stays optimistically anchored at the target and engine samples are
    /// ignored for the time basis. The deadline is a backstop: a seek that
    /// never lands releases the target instead of pinning lyrics forever.
    @ObservationIgnored private var lyricSeekTarget: (target: TimeInterval, deadline: Date)?
    /// Post-seek drift verification (Coda's multi-point recheck):
    /// after a seek lands, the landing anchor is projected
    /// forward by accumulated playing time and compared against
    /// the engine position at 0.4/1.2/3.0 s checkpoints. Drift
    /// beyond 0.12 s (stall recovery, decode gap, rate change)
    /// forces a hard lyric re-anchor instead of letting the
    /// sweep run offset until the next seek. Projection
    /// accumulates only while playing, so pauses freeze both
    /// sides and never manufacture drift.
    // 检查点按播放时钟（accumulatedPlaying）推进
    // （F4-13）：暂停期投影与引擎同冻结，墙钟推进
    // 会白白烧掉检查点，恢复后的偏移无人复核。
    @ObservationIgnored private var seekVerification: (trackKey: String, anchorPosition: TimeInterval,
                                   accumulatedPlaying: TimeInterval, lastSampleDate: Date,
                                   wasPlaying: Bool,
                                   checkpoints: [TimeInterval])?
    @ObservationIgnored private var lyricSamplingTask: Task<Void, Never>?
    @ObservationIgnored private var isSamplingLyricClock = false
    @ObservationIgnored private var lastLyricSampleAt = Date.distantPast
    // fix222 §3.2-12：LA/歌词通知推送 1s 合并窗状态。
    @ObservationIgnored private var pendingLyricSurfacePushTask: Task<Void, Never>?
    @ObservationIgnored private var pendingLyricSurfacePush: (lines: [LyricLine], highlightedID: LyricLine.ID?)?
    /// Double guard with `resolveGeneration` for lyric loads: a superseded
    /// request may not publish even within the same track generation.
    @ObservationIgnored private var lyricsRequestID = UUID()

    /// Optimistic lyric alignment for a seek: anchor lyric time at the
    /// target now; the sampling loop releases the hold once the engine
    /// lands (or the deadline passes).
    private func beginLyricSeek(to seconds: TimeInterval) {
        guard seconds.isFinite, seconds >= 0 else { return }
        // fix227-C ⑦ seek 即时重锚：乐观锚在目标、速率
        // 0 冻结，落地后由 beginSeekVerification 以引擎
        // 落点重锚并恢复速率。
        reanchorTimelineClock(to: seconds, rate: 0)
#if os(iOS)
        // fix245：seek 起点即时发布小组件——锚点落
        // 目标位置速率 0 冻结，与播放页乐观锚同帧；
        // 落地后 reanchorSystemSurfaces 恢复速率发布。
        HomeWidgetStatePublisher.shared.publish(
            track: currentTrack, isPlaying: isPlaying, duration: duration,
            elapsed: seconds, rate: 0,
            artworkData: lyricArtworkData,
            next: naturalNextTrack, reanchor: true)
#endif
        lyricSeekTarget = (seconds, Date().addingTimeInterval(5))
        // A new seek supersedes any verification still running
        // for the previous landing.
        seekVerification = nil
        lyricSeekRevision &+= 1
        updateSystemLyric()
        // The sampler may be sleeping until the next lyric transition;
        // restart it so the hold is polled at 100 ms until it lands.
        restartLyricSampling()
    }

    /// Starts post-seek drift verification from a landed
    /// position. Called at every seek-landing release site; the
    /// sampling loop runs the checkpoints.
    private func beginSeekVerification(landed: TimeInterval) {
        guard landed.isFinite, let trackKey = currentTrack?.playbackKey else { return }
        // fix227-C ⑦ seek 落地即时重锚：外推时钟与发布
        // 值同帧落到引擎落点，后续漂移由复核检查点与
        // 周期采样吸收。
        reanchorTimelineClock(to: landed, rate: timelineEffectiveRate)
        seekVerification = (trackKey: trackKey, anchorPosition: landed,
                            accumulatedPlaying: 0, lastSampleDate: Date(),
                            wasPlaying: isPlaying,
                            checkpoints: [0.4, 1.2, 3.0])
        // Wake the sampler now so the first checkpoint is not
        // left to whatever sleep the loop was in (the hold's
        // 100 ms polling usually covers this, but landing paths
        // outside the hold must not rely on it).
        restartLyricSampling()
    }

    /// Runs due drift checkpoints against the engine position.
    /// Returns how soon the sampler should wake for the next
    /// checkpoint, or nil when no verification is pending.
    private func runSeekVerification(enginePosition: TimeInterval) -> TimeInterval? {
        guard var verification = seekVerification else { return nil }
        guard verification.trackKey == currentTrack?.playbackKey, !isScrubbing else {
            seekVerification = nil
            return nil
        }
        let now = Date()
        let delta = max(0, now.timeIntervalSince(verification.lastSampleDate))
        verification.lastSampleDate = now
        // Credit the interval by the state it was spent in (the
        // previous sample's), not the state at its end: a
        // pause→resume inside one long sampler sleep must not
        // bill the paused seconds as playing time and fake a
        // drift spike at the next checkpoint.
        if verification.wasPlaying {
            verification.accumulatedPlaying += delta * Double(playbackRate)
        }
        verification.wasPlaying = isPlaying
        let projected = verification.anchorPosition + verification.accumulatedPlaying
        let drift = enginePosition - projected
        // F4-13：检查点与投影同走播放时钟，暂停期
        // 不消耗检查点，恢复播放后继续复核。
        while let checkpoint = verification.checkpoints.first,
              verification.accumulatedPlaying >= checkpoint {
            verification.checkpoints.removeFirst()
            if abs(drift) > 0.12 {
                lyricSeekRevision &+= 1
                updateSystemLyric()
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "歌词同步",
                    message: "seek 后漂移复核触发重锚",
                    detail: "复核点 \(checkpoint)s，漂移 \(String(format: "%+.3f", drift))s，引擎 \(String(format: "%.3f", enginePosition))s，投影 \(String(format: "%.3f", projected))s", runCategory: .lyrics)
                verification.anchorPosition = enginePosition
                verification.accumulatedPlaying = 0
            }
        }
        seekVerification = verification.checkpoints.isEmpty ? nil : verification
        guard let next = verification.checkpoints.first else { return nil }
        // 暂停期播放时钟不走：不安排检查点唤醒，靠
        // 采样环 5 秒背靠背与恢复播放时的同步重启
        // （resumeWithFade → refreshLyricsSync）续查。
        guard isPlaying else { return nil }
        return max(0.05, (next - verification.accumulatedPlaying) / max(Double(playbackRate), 0.5))
    }

    /// Re-anchors lyric surfaces at the engine position and forces the
    /// MeloX synchronizer to recompute focus immediately.
    func refreshLyricsSync() {
        lyricSeekRevision &+= 1
        updateSystemLyric()
        restartLyricSampling()
    }

    /// Transition-driven sampling: releases landed seek holds and keeps
    /// the system lyric surfaces on the current line. The in-player
    /// views run on MeloX's own synchronizer; this loop only feeds
    /// system surfaces. Returns how long the sampling task should sleep
    /// before the next sample: until the next lyric transition (or the
    /// next Live Activity compact-scroll heartbeat), 100 ms while a
    /// seek hold is outstanding, and a 1 s backstop while paused or
    /// without lyrics. State changes (play/pause, seek, track change,
    /// lyric load) refresh the surfaces synchronously and restart the
    /// sampler, so the long sleeps never delay a visible update.
    private func sampleLyricClock() -> TimeInterval {
        EnergyDiagnostics.shared.noteLyricSampleTick()
        // fix222 §3.1-8：采样去重簿记。采样进行中发生的
        // 行变化重启（updateSystemLyric 内）不再取消任务
        // 立即重采样——本次采样已按新行算好下一次唤醒，
        // 直接返回该延迟即可，每行少一次 tick。
        isSamplingLyricClock = true
        lastLyricSampleAt = Date()
        defer { isSamplingLyricClock = false }
        guard !isScrubbing else { return 0.25 }
        let seconds = backendPosition
        guard seconds.isFinite else { return 1 }
        if let pending = lyricSeekTarget {
            if Date() > pending.deadline {
                if isRestoringSeek {
                    // A cold-start restore seek can legitimately take
                    // longer than the hold deadline (ready-wait plus a
                    // network range request). Its completion always
                    // re-anchors, so extend the hold instead of snapping
                    // lyrics back to the not-yet-seeked engine time.
                    lyricSeekTarget = (pending.target, Date().addingTimeInterval(5))
                    return 0.1
                }
                // The seek never landed: void its completion and hand time
                // back to the engine.
                lyricSeekTarget = nil
                if seekInFlight {
                    seekGeneration &+= 1
                    seekInFlight = false
                    drainSeek()
                }
                lyricSeekRevision &+= 1
                beginSeekVerification(landed: seconds)
            } else if !seekInFlight, !isRestoringSeek, abs(seconds - pending.target) <= 0.6 {
                lyricSeekTarget = nil
                lyricSeekRevision &+= 1
                beginSeekVerification(landed: seconds)
            }
        }
        // Post-seek drift checkpoints: wake in time for the next
        // one even when the next lyric transition is far away.
        let verificationWake = runSeekVerification(enginePosition: seconds)
        let position = updateSystemLyric()
        if lyricSeekTarget != nil { return 0.1 }
        // 暂停/无歌词时 5 秒背靠背即可：播放、seek、换歌、
        // 歌词加载都会同步刷新并重启采样环，长睡不延迟
        // 任何可见更新（此前 1 秒空转）。seek 复核检查点
        // 按播放时钟推进（F4-13），暂停期不消耗、恢复后由同步重启续查。
        guard isPlaying, !lyricsStore.lyrics.isEmpty else {
            if let verificationWake { return min(5, verificationWake) }
            #if os(iOS)
            // fix203: the paused backstop also rides the
            // shared background beat grid.
            if isInBackground { return WakeBeatGrid.ceilToBeat(5) }
            #endif
            return 5
        }
        var delay: TimeInterval = 1
        if let nextTransitionTime = position.nextTransitionTime {
            let adjustedNow = karaokeTime
                + AppSettings.shared.effectiveLyricsAdvanceTime(for: lyricsStore.lyrics)
            let remaining = (nextTransitionTime - adjustedNow)
                / max(Double(playbackRate), 0.5)
            // A stall (buffering) makes this wake early; the next
            // sample recomputes the remainder, so early is harmless.
            delay = min(max(remaining, 0.05), 30)
        }
        #if os(iOS)
        if lyricsLiveActivityController.needsCompactScrollHeartbeat {
            let heartbeatDelay = Self.liveActivityHeartbeatInterval
                - Date().timeIntervalSince(lastLiveActivityPushAt)
            delay = min(delay, max(heartbeatDelay, 0.05))
        }
        #endif
        if let verificationWake {
            // Post-seek drift checkpoints keep their exact
            // timing; only steady-state wakes ride the grid.
            return min(delay, verificationWake)
        }
        #if os(iOS)
        if isInBackground {
            // fix203: steady-state lyric wakes (next line
            // transition, Live Activity heartbeat) land on
            // the shared 1 s beat grid in the background,
            // so a lock-screen line change can land up to
            // 1 s late while the three background loops
            // wake together. The in-player synchronizer is
            // unaffected, and seek holds above keep their
            // 0.1 s polling.
            return WakeBeatGrid.ceilToBeat(delay)
        }
        #endif
        return delay
    }

    /// Restarts the sampling task so it samples immediately and then
    /// sleeps until the next scheduled wake-up. No-op before the task
    /// is first created in `init`.
    private func restartLyricSampling() {
        guard lyricSamplingTask != nil else { return }
        // fix222：采样环自身触发的重启（行变化）距上次
        // 采样 <0.3s 时跳过立即重采样，沿用本次采样
        // 算好的下一次唤醒；外部重启（seek/播放态/换歌
        // 同步刷新）不在采样中，照常立即重启。
        if isSamplingLyricClock,
           Date().timeIntervalSince(lastLyricSampleAt) < 0.3 {
            return
        }
        lyricSamplingTask?.cancel()
        TaskLifecycleLedger.shared.begin("lyricSampling")
        lyricSamplingTask = Task { @MainActor [weak self] in
            defer { TaskLifecycleLedger.shared.end("lyricSampling") }
            while !Task.isCancelled {
                guard let self else { return }
                let delay = self.sampleLyricClock()
                // fix222 lifecycle audit: paused with
                // no seek pending, the sampling ring
                // exits instead of waking every 5 s
                // forever; play/seek/track-change
                // restarts it synchronously.
                if !self.isPlaying, self.lyricSeekTarget == nil,
                   !self.isRestoringSeek, !self.isScrubbing {
                    return
                }
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    /// Live Activity compact-scroll heartbeat cadence. Only used while
    /// the current line's compact text actually needs scrolling (the
    /// widget interpolates between pushed distances; it cannot advance
    /// the scroll on its own).
    // fix222 §3.1-2：紧凑滚动心跳 2s→4s，滚动距离阈值
    // 在 LyricsLiveActivityController 同步加大。
    private static let liveActivityHeartbeatInterval: TimeInterval = 4

    /// Computes the highlighted line with MeloX's timeline and, on change
    /// (or a play/pause flip), feeds the lock screen, Live Activity and
    /// lyrics notifications. Before the first timed line starts, falls
    /// back to the first line so system surfaces never show a stale
    /// placeholder.
    @discardableResult
    private func updateSystemLyric() -> LyricPlaybackPosition {
        let lines = lyricsStore.lyrics
        let advance = AppSettings.shared.effectiveLyricsAdvanceTime(for: lines)
        let position = LyricPlaybackTimeline.position(at: karaokeTime + advance, in: lines)
        let newID = position.highlightedLyricID
        let newText = newID.flatMap { id in lines.first { $0.id == id }?.text }
            ?? lines.first?.text
        let lineChanged = newID != highlightedLyricID
        let textChanged = newText != lastSystemLyricText
        let playingChanged = isPlaying != lastSystemLyricPlaying
        // Assign only on change: these are @Observable-tracked and the sampler runs
        // at 10 Hz.
        if highlightedLyricID != newID { highlightedLyricID = newID }
        lastSystemLyricPlaying = isPlaying
        #if os(iOS)
        if lineChanged || textChanged {
            lastSystemLyricText = newText
            NowPlayingManager.shared.updateCurrentLyric(newText)
        }
        // Live Activity progress is state-driven (the widget's
        // ProgressView extrapolates from the pushed interval): refresh
        // it on line and play-state changes. The only periodic push
        // left is the compact-scroll heartbeat, and only while the
        // current line's compact text overflows and is still
        // travelling; the controller additionally drops pushes whose
        // scroll distance barely moved.
        let inBackground = UIApplication.shared.applicationState == .background
        let heartbeatDue = isPlaying
            && !inBackground
            && !PowerConstraintPolicy.isConstrainedNow
            && lyricsLiveActivityController.needsCompactScrollHeartbeat
            && Date().timeIntervalSince(lastLiveActivityPushAt)
                >= Self.liveActivityHeartbeatInterval
        if lineChanged || textChanged || playingChanged || heartbeatDue {
            // fix222 §3.2-12：行变化推送走 1s 合并窗
            // （锁屏行晚 ≤1s）；播放态变化与心跳立即推，
            // 并取消待合并的尾随推送（本次已带最新行）。
            requestSystemLyricSurfacePush(
                lines: lines, highlightedID: newID,
                immediate: playingChanged || heartbeatDue)
        }
        #endif
        // A line or play-state change moves the next transition (or
        // starts/stops the clock): reschedule the sampler now instead
        // of letting it sleep on the old timetable. When this runs
        // inside the sampler itself, the restart simply replaces the
        // current task with one that resamples immediately.
        if lineChanged || textChanged || playingChanged {
            restartLyricSampling()
        }
        return position
    }

    #if os(iOS)
    /// fix222 §3.2-12：LA/歌词通知推送合并节流。距上次
    /// 实际推送 <1s 的行变化只更新待推载荷，窗末尾随
    /// 推送一次（锁屏行切换晚 ≤1s）；immediate（播放态
    /// 变化/心跳/设置刷新）立即推送并清待推。
    private func requestSystemLyricSurfacePush(
        lines: [LyricLine], highlightedID: LyricLine.ID?, immediate: Bool
    ) {
        if immediate {
            pendingLyricSurfacePushTask?.cancel()
            pendingLyricSurfacePushTask = nil
            pendingLyricSurfacePush = nil
            pushSystemLyricSurfaces(lines: lines, highlightedID: highlightedID)
            return
        }
        // fix241-C ⑤：合并窗按热分档加宽（normal
        // 1 秒不变，fair 1.5 / 受限 2.5 / critical
        // 4 秒）；窗尾尾随推送恒带最新行，锁屏行
        // 不丢。播放态变化仍 immediate 不经本窗。
        let window = powerTier.liveActivityCoalesceWindow
        let elapsed = Date().timeIntervalSince(lastLiveActivityPushAt)
        if elapsed >= window {
            pushSystemLyricSurfaces(lines: lines, highlightedID: highlightedID)
            return
        }
        pendingLyricSurfacePush = (lines, highlightedID)
        guard pendingLyricSurfacePushTask == nil else { return }
        let wait = max(0.05, window - elapsed)
        pendingLyricSurfacePushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self, !Task.isCancelled else { return }
            self.pendingLyricSurfacePushTask = nil
            guard let pending = self.pendingLyricSurfacePush else { return }
            self.pendingLyricSurfacePush = nil
            self.pushSystemLyricSurfaces(
                lines: pending.lines, highlightedID: pending.highlightedID)
        }
    }

    private func pushSystemLyricSurfaces(lines: [LyricLine], highlightedID: LyricLine.ID?) {
        EnergyDiagnostics.shared.noteLiveActivityPush()
        lastLiveActivityPushAt = Date()
        let song = currentTrack.map { Song(track: $0, neteaseID: resolvedNeteaseLyricID) }
        // 高亮行按 advance 提前量计算（highlightedID 已含），
        // 但 Live Activity 的进度条必须用引擎真实位置：此前
        // 传 advance 调整后的进度，灵动岛进度被提前量顶偏，
        // 与声音和锁屏对不上。
        // fix249-C ①：LA 未启用且控制器已发布
        // inactive 时跳过 update 调用（每歌词行
        // 不再进控制器）；首次未启用仍调用一次，
        // 由控制器结束残留活动，关开关时序不变。
        if AppSettings.shared.lyricsLiveActivityEnabled
            || !lyricsLiveActivityController.hasPublishedInactive {
            lyricsLiveActivityController.update(
                song: song, lyrics: lines, highlightedID: highlightedID,
                isPlaying: isPlaying,
                // fix235：解析中/续播 seek 未落地/缓冲时位置
                // 冻结，环不得外推；与 NowPlaying 锚点速率
                // 同口径（另加缓冲冻结同 timelineEffectiveRate）。
                isAdvancing: timelineEffectiveRate > 0,
                progress: livePlaybackTime, duration: duration,
                artworkData: lyricArtworkData, settings: AppSettings.shared)
        }
        lyricsNotificationController.update(
            song: song, lyrics: lines, highlightedID: highlightedID,
            isPlaying: isPlaying, settings: AppSettings.shared)
#if os(iOS)
            HomeWidgetStatePublisher.shared.publish(
                track: currentTrack, isPlaying: isPlaying, duration: duration,
                elapsed: livePlaybackTime, rate: timelineEffectiveRate,
                artworkData: lyricArtworkData,
                next: naturalNextTrack, reanchor: false)
#endif
    }

    /// 立即重发桌面小组件状态（fix192 收藏翻面用）：签名含
    /// 收藏态，App 内或小组件星星切换后星星即时跟随。
    func republishWidgetState() {
#if os(iOS)
        HomeWidgetStatePublisher.shared.publish(
            track: currentTrack, isPlaying: isPlaying, duration: duration,
            elapsed: livePlaybackTime, rate: timelineEffectiveRate,
            artworkData: lyricArtworkData,
            next: naturalNextTrack, reanchor: true)
#endif
    }

    /// Forces a Live Activity / notification refresh (artwork arrived,
    /// settings flipped) without waiting for the next line change.
    func refreshSystemLyricSurfaces() {
        // fix222：设置/封面触发的强制刷新立即推送，并清
        // 掉待合并尾随推送，避免窗末重复推同一状态。
        pendingLyricSurfacePushTask?.cancel()
        pendingLyricSurfacePushTask = nil
        pendingLyricSurfacePush = nil
        pushSystemLyricSurfaces(lines: lyricsStore.lyrics, highlightedID: highlightedLyricID)
        NowPlayingManager.shared.refreshLockScreenMetadata()
        // A settings flip may have just enabled compact scrolling;
        // reschedule so heartbeat wakes start without waiting out
        // the current transition sleep.
        restartLyricSampling()
    }

    private func fetchLyricArtwork(for track: Track) {
        guard lyricArtworkKey != track.playbackKey else { return }
        lyricArtworkKey = track.playbackKey
        lyricArtworkData = nil
#if os(iOS)
            HomeWidgetStatePublisher.shared.publish(
                track: currentTrack, isPlaying: isPlaying, duration: duration,
                elapsed: livePlaybackTime, rate: timelineEffectiveRate,
                artworkData: lyricArtworkData,
                next: naturalNextTrack, reanchor: true)
#endif

        Task { [weak self] in
            // fix192：1000 档供桌面小组件超大尺寸封面
            // （约 310pt@3x≈930px；256 档发虚）；Live
            // Activity 同吃一份，清晰度同步提升。
            guard let url = track.album.picUrl?.resizedImageURL(1000),
                  let image = await ImageCache.shared.image(for: url),
                  let data = image.jpegData(compressionQuality: 0.8) else { return }
            await MainActor.run {
                guard let self, self.currentTrack?.playbackKey == track.playbackKey else { return }
                self.lyricArtworkData = data
                self.refreshSystemLyricSurfaces()
            }
        }
    }
    #endif

    @ObservationIgnored private var resolveGeneration = 0
    /// Only the newest track may own resolver/lyrics work.  Cancelling the
    /// previous tasks also prevents rapid next/previous taps from keeping
    /// several source requests, AVAsset probes and lyric parsers alive at once.
    @ObservationIgnored private var resolveTask: Task<Void, Never>?
    @ObservationIgnored private var lyricsTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSeek: TimeInterval?
    /// 续播时正处在「先 seek 后放声」的窗口内：此时引擎时间还是 0，
    /// 歌词和进度都必须以 `progress`（恢复的位置）为准。
    @ObservationIgnored private var isRestoringSeek = false
    @ObservationIgnored private var consecutiveFailures = 0

    // MARK: - Background handoff (曲末衔接)
    //
    // A track that ends in the background must not start its source
    // resolution at the end event: once the audio stops, iOS can
    // suspend the app within seconds and the network resolve (LX JS
    // sources especially) may never finish, which reads as "下一首
    // 卡住 / 直接结束播放". Instead the next track is resolved
    // while the current one still has time to play — the LX
    // readiness gate and the resolver's prefetch window warm the
    // direct link, the AutoMix coordinator plans and pre-loads
    // the standby deck, and a background task is held until the
    // next track produces audio.

    /// 切歌分片错峰（#138 P8）：起播关键路径（解析→
    /// 出声）先行，非关键同窗任务延后到出声后分片
    /// 执行，切歌瞬间不与首帧/首声抢主线程与连接池。
    /// 分片只改调度时机，不改任何任务内容与语义：
    /// 打卡上报内容、看门狗/预备窗、后台口径不变。
    /// 时序：出声后 打卡收尾 +350ms → 打卡开始
    /// +500ms（链内）→ LX 预解析下一首 +700ms →
    /// 动态封面合成 +1200ms（NowPlayingManager 前
    /// 台分片）→ LX 预解析下下首 +2600ms。
    private enum TrackChangeSlice {
        static let scrobbleFinish: Duration = .milliseconds(350)
        static let scrobbleStart: Duration = .milliseconds(500)
        static let preResolveNext: Duration = .milliseconds(700)
        /// 第二片在第一片后追加等待（累计出声后
        /// 约 +2600ms）。
        static let preResolveSecond: Duration = .milliseconds(1900)
    }

    /// 切歌分片任务（LX 预解析两片）：新切歌取消
    /// 旧片，防快速连切时旧分片叠加执行。
    @ObservationIgnored private var trackChangeSliceTask: Task<Void, Never>?

    @ObservationIgnored private var preResolveTask: Task<Void, Never>?
    /// playbackKey of the track the in-flight pre-resolve targets.
    @ObservationIgnored private var preResolveTargetKey: String?
    /// Pre-resolve failures by track key, so a failing
    /// source is retried on a backoff instead of every
    /// position tick (which would also burn the track's
    /// resolve-burst budget before its real start).
    /// fix241-C ③：单槽改按曲字典——两首交替成为
    /// 下一首（重排/随机）时单槽互相覆盖、退避计数
    /// 清零，同一首反复预备-失败循环（日志《两三
    /// 句》10/10、《黄昏晓》6/6）；字典按曲记账，
    /// 成功或起播后清该曲，上限 32 条防无界增长。
    @ObservationIgnored private var preResolveFailures:
        [String: (at: Date, attempts: Int)] = [:]
    /// Safety net for a missed end-of-track event.
    @ObservationIgnored private var endWatchdogTask: Task<Void, Never>?
    /// resolveGeneration whose end event was already handled, so the
    /// watchdog can never double-advance.
    @ObservationIgnored private var endHandledGeneration = -1
    @ObservationIgnored private var lastTrackEndedAt: Date?
    /// The current start came from an automatic advance (track end /
    /// skip), not a user tap: failures retry once, then skip.
    @ObservationIgnored private var currentStartWasAutoAdvance = false
    /// Set when an auto-advance start is waiting for its first audio;
    /// the first-audio hooks release the handoff background task.
    @ObservationIgnored private var handoffAwaitingFirstAudio = false
#if os(iOS)
    @ObservationIgnored private var handoffBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var handoffBeganAt: Date?
    /// fix222 item 16: merged non-playback background
    /// tail (reporting + analysis + maintenance) under
    /// one assertion with a 60 s budget.
    @ObservationIgnored private var backgroundTailAssertion: UIBackgroundTaskIdentifier = .invalid
#endif
    @ObservationIgnored private var backgroundTailTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundTailDeadline: Date?
    @ObservationIgnored private var reportingFlushInFlight = false
    @ObservationIgnored private var pendingScrobbleLoaded = false
    @ObservationIgnored private var scrobbled = false
    @ObservationIgnored private var startScrobbled = false
    @ObservationIgnored private var listeningSeconds: TimeInterval = 0
    @ObservationIgnored private var listeningAnchor: TimeInterval?
    @ObservationIgnored private var listeningStartTask: Task<ListeningSegmentContext?, Never>?
    @ObservationIgnored private var listeningFinishTask: Task<Void, Never>?
    /// Whether the current session's start report is live with
    /// the plugin (plugin pairing: a pause-settle end consumes
    /// it, the re-armed start restores it).
    @ObservationIgnored private var listeningStartAccepted = false
    /// Seconds of the current listening session already sent to NetEase
    /// (pause/background segments report incrementally; the final settle
    /// only sends the remainder, so a session is never double-counted).
    @ObservationIgnored private var listeningReportedSeconds: Int = 0
    /// QQ 时长上报段上下文（fix170）：起播时捕获的 QQ
    /// 歌曲身份与实际播放流 vkey；段结算与 NCBL 并行
    /// 独立记账（QQ 每日上限在 QQDurationReporter 内）。
    @ObservationIgnored private var qqListeningSong: QQReportSong?
    @ObservationIgnored private var qqStreamVKey: String?
    @ObservationIgnored private var qqServedOfficialQQ = false
    @ObservationIgnored private var qqStreamIsTrial = false
    @ObservationIgnored private var qqReportedSeconds: Int = 0
    /// 汽水时长上报段上下文（三边同报）：起播捕获的
    /// 汽水曲目（本平台直取/跨平台严格匹配/ID 映射
    /// 缓存），段结算与 NCBL/QQ 并行独立记账。
    @ObservationIgnored private var qishuiListeningTrack: Track?
    @ObservationIgnored private var qishuiReportedSeconds: Int = 0
    @ObservationIgnored private var qishuiContextMatchTask: Task<Void, Never>?
    /// Segments whose NCBL settle failed even after the silent
    /// retry. Each carries its own song payload, so a later flush
    /// can re-send it without touching the then-current session.
    /// Capped so a long outage cannot grow this without bound.
    @ObservationIgnored private var pendingScrobbleSegments: [PendingScrobbleSegment] = []
    /// NCBL readback batch (fix223 B2): accepted
    /// segments queue here (deduped by trackID, so
    /// same-track segments share one confirmation)
    /// and one task confirms them in two shared
    /// rounds. The task is bounded by the
    /// background-tail deadline when a tail is
    /// running and is cancelled with it.
    @ObservationIgnored private var readbackPendingSongs: [NeteaseNCBLSong] = []
    @ObservationIgnored private var readbackTask: Task<Void, Never>?
    /// Pending-segment retry backoff (fix223 B3,
    /// mirroring `PendingFavoriteSyncStore`):
    /// 60 s × 2^n capped at 30 minutes, at most
    /// 3 due segments attempted per flush round.
    /// Accounting is never dropped by backoff —
    /// the segment stays persisted and retries
    /// when due; the cap only spreads a failure
    /// day's requests instead of re-sending the
    /// whole queue on every settle.
    private static let scrobbleRetryBackoffBase: TimeInterval = 60
    private static let scrobbleRetryBackoffCap: TimeInterval = 30 * 60
    private static let scrobbleFlushRoundLimit = 3

    /// One listening segment's settle outcome. `accepted`
    /// means the built-in NCBL ingest acknowledged the settle
    /// file; `failed` keeps the segment in the pending queue
    /// for the next flush. The built-in NCBL reporter is the
    /// only reporter (fix170 restore): segment events are
    /// never dispatched to the plugin.
    private enum ListeningReportOutcome: Sendable {
        case accepted
        case failed
    }

    /// Everything one listening segment's settle needs, resolved
    /// at start: the NCBL song payload, the NetEase track it
    /// names (the ids the readback and journals key on) and
    /// the served tier.
    private struct ListeningSegmentContext: Sendable {
        let song: NeteaseNCBLSong
        let trackID: Int
        let sourceID: Int
        let track: Track
        let quality: AudioQuality
        /// Whether the `_plv` start report was accepted.
        var startAccepted: Bool
    }

    private struct PendingScrobbleSegment: Sendable {
        let id: UUID
        let song: NeteaseNCBLSong
        let trackID: Int
        let sourceID: Int
        let trackPlaybackKey: String
        let trackName: String
        let seconds: Int
        let interrupted: Bool
        var startAccepted: Bool
        let queuedAt: Date
        /// Retry backoff state (fix223 B3, mirroring
        /// `PendingFavoriteSyncStore`): consecutive
        /// failed attempts and the earliest next
        /// attempt. A segment inside its backoff is
        /// skipped by flushes instead of being
        /// re-sent on every settle.
        var attemptCount: Int = 0
        var nextAttemptAt: Date = .distantPast

        init(context: ListeningSegmentContext, seconds: Int, interrupted: Bool) {
            self.id = UUID()
            self.song = context.song
            self.trackID = context.trackID
            self.sourceID = context.sourceID
            self.trackPlaybackKey = context.track.playbackKey
            self.trackName = context.track.name
            self.seconds = seconds
            self.interrupted = interrupted
            self.startAccepted = context.startAccepted
            self.queuedAt = Date()
        }

        init(restored: PersistedScrobbleSegment) {
            self.id = restored.id
            self.song = NeteaseNCBLSong(
                trackID: restored.songTrackID,
                sourceID: restored.songSourceID,
                sourceName: restored.songSourceName,
                durationSeconds: restored.songDurationSeconds,
                bitrateKbps: restored.songBitrateKbps,
                level: restored.songLevel,
                fee: restored.songFee,
                vipType: restored.songVipType)
            self.trackID = restored.trackID
            self.sourceID = restored.sourceID
            self.trackPlaybackKey = restored.trackPlaybackKey
            self.trackName = restored.trackName
            self.seconds = restored.seconds
            self.interrupted = restored.interrupted
            self.startAccepted = restored.startAccepted
            self.queuedAt = restored.queuedAt
            self.attemptCount = restored.attemptCount ?? 0
            self.nextAttemptAt = restored.nextAttemptAt ?? .distantPast
        }

        var persisted: PersistedScrobbleSegment {
            PersistedScrobbleSegment(
                id: id,
                songTrackID: song.trackID, songSourceID: song.sourceID,
                songSourceName: song.sourceName,
                songDurationSeconds: song.durationSeconds,
                songBitrateKbps: song.bitrateKbps, songLevel: song.level,
                songFee: song.fee, songVipType: song.vipType,
                trackID: trackID, sourceID: sourceID,
                trackPlaybackKey: trackPlaybackKey, trackName: trackName,
                seconds: seconds, interrupted: interrupted,
                startAccepted: startAccepted, queuedAt: queuedAt,
                attemptCount: attemptCount, nextAttemptAt: nextAttemptAt)
        }
    }

    /// On-disk form of a pending NCBL segment (fix222
    /// item 16): the queue persists before any send, so
    /// a process death mid-flush loses no accounting.
    /// A segment whose send was accepted but whose
    /// removal was not yet persisted can resend once
    /// after a crash — bounded to one segment and
    /// preferred over losing it.
    private struct PersistedScrobbleSegment: Codable, Sendable {
        var id: UUID
        var songTrackID: Int
        var songSourceID: Int
        var songSourceName: String
        var songDurationSeconds: Int
        var songBitrateKbps: Int
        var songLevel: String
        var songFee: Int
        var songVipType: String
        var trackID: Int
        var sourceID: Int
        var trackPlaybackKey: String
        var trackName: String
        var seconds: Int
        var interrupted: Bool
        var startAccepted: Bool
        var queuedAt: Date
        /// Backoff state (fix223 B3); optional so
        /// queues persisted before backoff existed
        /// still decode.
        var attemptCount: Int?
        var nextAttemptAt: Date?
    }
    @ObservationIgnored private var runtimeStarted = false
    /// fix241-C ② 冷启动未起播门：本进程尚未首次
    /// 起播、用户也未进入播放相关面（队列面）时，
    /// LX 宿主预热/预解析/预取窗不预跑（日志实证
    /// 冷启动首分钟 JS 爆发与 AutoMix 时钟空转）。
    /// 首次起播（startPlaying/backendPlay）或进入
    /// 相关面后放行；自动起播开关开时起播即放行，
    /// 不延迟续播。IOSMainWindow 的 LX 宿主预热
    /// 直调不在本面文件内，须由该面同口径门控。
    @ObservationIgnored private var didStartPlaybackThisProcess = false
    @ObservationIgnored private var playbackSurfaceEntered = false

    /// 用户进入播放相关面（队列面）：放行冷启动
    /// 延迟的 LX 预热/预解析并立即补刷一次。
    func notePlaybackSurfaceEntered() {
        guard !playbackSurfaceEntered else { return }
        playbackSurfaceEntered = true
#if os(iOS)
        refreshLXPreResolves()
#endif
    }
    /// 运行时系统面（音频会话/引擎接线/远程命令）是否已
    /// 激活（fix166 冷启动）：startRuntime 只启动续播解码
    /// 并排队激活，激活在首帧后执行；用户首帧后抢先点播
    /// 时由 play/toggle 入口同步补激活，不等排队任务。
    @ObservationIgnored private var runtimeActivated = false
    /// 后台续播解码结果（激活与解码谁后到谁触发落定）。
    @ObservationIgnored private var pendingLaunchRestore: (state: PersistedState?, position: PersistedPosition?)?
    @ObservationIgnored private var launchRestoreDecodeFinished = false

    private init() {
        // 冷启动打点的 t0 锚点：本单例在场景搭建期最早被触达
        // （根视图 @StateObject 初始化），在此落定进程启动时刻。
        StartupTiming.anchorProcessStart()
        sleepTimer.onDeadlineReached = { [weak self] in
            self?.pause()
            NotificationCenter.default.post(name: .moumusicSleepTimerFired, object: nil)
        }
#if os(iOS)
        volume = 1
#else
        volume = UserDefaults.standard.object(forKey: "player.volume") as? Float ?? 0.8
#endif
        if let storedRate = UserDefaults.standard.object(forKey: "player.playbackRate") as? Double {
            playbackRate = min(max(Float(storedRate), 0.5), 2.0)
        } else {
            playbackRate = 1
        }
        repeatMode = UserDefaults.standard.string(forKey: "player.repeat")
            .flatMap(RepeatMode.init) ?? .off
        shuffleEnabled = UserDefaults.standard.bool(forKey: "player.shuffle")
        autoPlayEnabled = UserDefaults.standard.bool(forKey: "player.autoPlay")
        // One-time cleanup of the deleted crossfade
        // settings keys (Coda borrow #9).
        UserDefaults.standard.removeObject(forKey: "player.crossfade")
        UserDefaults.standard.removeObject(forKey: "player.crossfadeDuration")
        // #91 冷启动迷你栏首帧在场：单曲快照的纯状态应用在
        // init 内同步完成（只读本地文件+解码一首歌，不触碰
        // 音频会话/远程命令中心）。此前快照应用在首帧后的
        // startRuntime→restoreState 里，首帧 currentTrack 仍
        // 为空，迷你栏要等运行时启动后才挂载。系统面副作用
        // （Now Playing 元数据、歌词加载）仍留在 restoreState。
        applyLaunchSnapshotState()
    }

    /// Starts the parts of the player that touch system audio and media
    /// services.  Keeping this out of the singleton initializer is important
    /// on iOS: SwiftUI creates shared observable objects while the app scene
    /// is still being brought up, and iOS 27 can terminate an app that calls
    /// into an audio session or remote-command center too early.
    func startRuntime() {
        guard !runtimeStarted else { return }
        runtimeStarted = true
        // fix166 冷启动：续播完整状态的磁盘解码立即在后台
        // 启动（与首帧渲染并行，纯文件 IO 不占主线程）；
        // 系统面激活（音频会话 setActive、引擎接线、远程
        // 命令中心、Now Playing 元数据）整体延后到首帧
        // 上屏后——原同步段实测占锚点→首帧 1163ms 中的
        // 约 400ms（真机日志：播放链 +236ms 后主线程静默
        // 至首帧 +1163ms）。单曲快照已在 init 同步应用，
        // 迷你栏首帧在场不受影响；自动起播在激活与解码
        // 双落定后触发，墙钟不晚于原路径。
        beginLaunchRestoreDecode()
        Task { @MainActor [weak self] in
            await StartupTiming.waitForFirstFrame()
            self?.activateRuntimeIfNeeded()
        }
    }

    /// 激活运行时系统面（幂等）：首帧后由 startRuntime 的
    /// 排队任务调用；用户抢先点播时由 play/toggle 入口
    /// 同步调用，点播不等待排队任务。
    func activateRuntimeIfNeeded() {
        if !runtimeStarted {
            startRuntime()
        }
        guard !runtimeActivated else { return }
        runtimeActivated = true

        #if os(iOS)
        // 后台下载会话尽早接回（Coda 借鉴 #5）：系统
        // 唤醒交付的完成事件在此补投。
        BackgroundDownloadService.shared.activate()
        // CodaChain 播放链（Coda 0.1.7 整链）：引擎/音源/
        // AutoMix017 接线、自检与 LX 宿主预热都在 setupChain。
        setupChain()
        // 队列规则自检同为纯计算+日志，移出同步段
        // （fix165 性能 B1-3）；音频会话激活与引擎接线
        // 保留同步（续播恢复依赖）。
        Task.detached(priority: .utility) {
            await StartupTiming.waitForFirstFrame()
            let queueCheck = PlaybackQueuePlan.runSelfChecks()
            DiagnosticLogStore.shared.append(
                level: queueCheck.passed == queueCheck.total ? .info : .warning,
                category: "队列规则自检",
                message: "队列规则自检 \(queueCheck.passed)/\(queueCheck.total) 通过",
                detail: "Play Next 插入/移动、拖动、跳播、修剪、删除重映射、追加、周期、推进决策九组规则", runCategory: .playback)
        }
        // AutoMix017 自检在 setupChain 内后台执行并记诊断日志。
        do {
            let mixOptions: AVAudioSession.CategoryOptions = UserDefaults.standard.bool(forKey: "moumusic.mixWithOthers") ? [.mixWithOthers] : []
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: Self.audioSessionMode, policy: Self.audioSessionPolicy(mixing: !mixOptions.isEmpty), options: mixOptions)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            print("Failed to activate audio session: \(error)")
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // 回前台恢复：频谱分析（仍受条可见性门控）、
                // 0.1 秒位置观察、低延迟 IO buffer、后台延后
                // 的动态封面补生成。
                AudioSpectrum.shared.setAppInForeground(true)
                guard let self else { return }
                self.autoMixEngine.setBackgroundBeatAligned(false)
                self.startPositionTicker()
                self.applyIOBufferDuration(background: false)
                NowPlayingManager.shared.resumePendingDynamicArtwork()
                DiagnosticLogStore.shared.append(
                    level: .info, category: "后台治理",
                    message: "回前台：已恢复前台工作集",
                    detail: "位置观察 0.1s、IO buffer 0.02s、频谱分析随条可见性、动态封面补生成、歌词同步恢复", runCategory: .background)
                DiagnosticLogStore.shared.append(
                    level: .info, category: "能耗计数",
                    message: "后台区间能耗计数（回前台结算）",
                    detail: EnergyDiagnostics.shared.snapshotAndReset(), runCategory: .energy)
                guard self.currentTrack != nil else { return }
                // Reanchor from the engine after background suspension; a
                // projected clock may span missed engine events.
                self.sampleLyricClock()
                self.refreshLyricsSync()
                // Complete any lyric race whose supplemental
                // sources were deferred in the background.
                self.lyricsStore.refreshDeferredLyricsIfNeeded()
                // After suspension (e.g. LiveContainer) the lock-screen
                // lyric may lag the engine; rewrite the current line once
                // from the reanchored cursor.
                NowPlayingManager.shared.refreshLockScreenMetadata()
            }
        }

        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // 进后台治理：停频谱 FFT 并卸引擎 tap
                    // （EQ 在 AVPlayer tap 内先于分析执行，
                    // 不受影响）、位置观察降 0.5 Hz、IO buffer
                    // 放大、全状态周期落盘停（只剩 10 秒位置
                    // 落盘）、动态封面只读缓存不生成、歌词
                    // 视图同步与跑马灯/轮换随 scenePhase 停。
                    // 后台保留：音频渲染、曲末 30 秒预备窗口、
                    // 10 秒位置落盘、锁屏歌词行变化推送。
                    AudioSpectrum.shared.setAppInForeground(false)
                    self.autoMixEngine.setBackgroundBeatAligned(true)
                    self.startPositionTicker()
                    self.applyIOBufferDuration(background: true)
                    DiagnosticLogStore.shared.append(
                        level: .info, category: "后台治理",
                        message: "进后台：已停非必要工作",
                        detail: "频谱 FFT 停+引擎 tap 卸、位置观察/AutoMix 时钟/歌词采样对齐 1s 网格（末 10 秒快速道 0.25s）、IO buffer 0.15s、全状态周期落盘停、动态封面仅缓存、歌词视图同步停、跑马灯/封面轮换停；保留音频渲染/曲末预备/10 秒位置落盘/锁屏歌词推送", runCategory: .background)
                    DiagnosticLogStore.shared.append(
                        level: .info, category: "能耗计数",
                        message: "前台区间能耗计数（进后台结算）",
                        detail: EnergyDiagnostics.shared.snapshotAndReset(), runCategory: .energy)
                    self.settlePausedListeningSession()
                    // The periodic persist only runs every 5 s while
                    // playing; save once more on the way out so a
                    // background kill cannot lose the latest position.
                    if self.currentTrack != nil {
                        self.savePlaybackProgress()
                    }
                }
            }
        }

        // 小组件/意图等纯后台冷启动路径不会触发 didEnterBackgroundNotification，
        // 激活当下若已处于后台，立即补齐整套后台治理，避免按前台满血功耗运行。
        if UIApplication.shared.applicationState == .background {
            AudioSpectrum.shared.setAppInForeground(false)
            autoMixEngine.setBackgroundBeatAligned(true)
            applyIOBufferDuration(background: true)
            DiagnosticLogStore.shared.append(
                level: .info, category: "后台治理",
                message: "后台冷启动：已直接切入后台工作集",
                detail: "频谱 FFT 停+引擎 tap 卸、AutoMix 时钟对齐 5s 网格、IO buffer 0.15s",
                runCategory: .background)
        } else {
            applyIOBufferDuration(background: false)
        }

        // Resume after interruptions (phone calls, WeChat voice messages, …).
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                self?.handleAudioInterruption(note)
            }
        }
        // A media-services reset invalidates the audio session and
        // can stop the engine outright; re-activate and rebuild
        // instead of leaving a silent, still-"playing" queue.
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMediaServicesReset()
            }
        }
        // Pause when the output route disappears (headphones unplugged).
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard SettingsManager.shared.autoPauseOnRouteChange,
                      let reasonValue = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue)
                else { return }
                switch reason {
                case .oldDeviceUnavailable:
                    // 拔出耳机/断开输出：自动暂停并打标记，
                    // 重新戴上时自动续播。
                    guard self.isPlaying else { return }
                    self.pausedByRouteDisconnect = true
                    self.pause()
                    // pause() 按手动暂停清标记，自动暂停
                    // 须在调用后重新置位。
                    self.pausedByRouteDisconnect = true
                case .newDeviceAvailable:
                    // 重新戴上耳机/新输出可用：只续播被
                    // 拔出自动暂停的那一次；手动暂停已清
                    // 标记，不会误开播。
                    guard self.pausedByRouteDisconnect,
                          !self.isPlaying,
                          self.currentTrack != nil else { return }
                    self.pausedByRouteDisconnect = false
                    self.togglePlayPause()
                default:
                    break
                }
            }
        }
        // Route perception (Coda's AirPlay small print,
        // iOS form): every route change journals the new
        // output — name, AirPlay/Bluetooth, output
        // latency — so a seam that sounded late on
        // AirPlay is diagnosable from the log. The
        // latency itself is perception-only: it never
        // moves seam scheduling (Coda v1 records, does
        // not guess).
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                let reasonValue = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                let reason = reasonValue.flatMap { AVAudioSession.RouteChangeReason(rawValue: $0) }
                DiagnosticLogStore.shared.append(
                    level: .info, category: "音频路由",
                    message: "输出路由变化：\(self.currentOutputRouteName)",
                    detail: String(
                        format: "原因 %@，AirPlay %@，蓝牙 %@，输出延迟 %.0fms（仅感知层，不改 seam 调度）",
                        reason.map { "\($0)" } ?? "未知",
                        self.isAirPlayRoute ? "是" : "否",
                        self.isBluetoothRoute ? "是" : "否",
                        self.outputLatencySeconds * 1000), runCategory: .playback)
            }
        }
        #endif

        // The position ticker owns only coarse state (progress
        // thumb, duration correction, fade self-healing, handoff
        // upkeep). Lyric time is fed by the transition-scheduled
        // sampling loop below; the ticker never rewrites a lyric
        // sample. fix227-C ⑦: the 0.1 s foreground cadence is
        // the engine sampling rate feeding the extrapolation
        // clock (stall/handoff watchdogs keep their timing);
        // the observable progress publish inside the tick is
        // thinned to 2 Hz and UI surfaces read extrapolated
        // values between publishes. Cadence: 0.1 s in the foreground; in the
        // background it rides the shared 1 s beat grid with the
        // AutoMix clock and lyric sampling (fix203), with a
        // 0.25 s fast lane for the last 10 s, seek holds and an
        // armed single-deck fallback — the background body
        // needs nothing finer (handoff windows are tens of
        // seconds wide, the lock screen extrapolates from the
        // Now Playing anchor), and a 10 Hz main-runloop wakeup
        // all night is pure drain. Chain state events
        // (buffering, first audio) arrive through the engine
        // callbacks bound in setupChain.
        startPositionTicker()

        TaskLifecycleLedger.shared.begin("lyricSampling")
        lyricSamplingTask = Task { @MainActor [weak self] in
            defer { TaskLifecycleLedger.shared.end("lyricSampling") }
            while !Task.isCancelled {
                guard let self else { return }
                let delay = self.sampleLyricClock()
                // fix222 lifecycle audit: paused with
                // no seek pending, the sampling ring
                // exits instead of waking every 5 s
                // forever; play/seek/track-change
                // restarts it synchronously.
                if !self.isPlaying, self.lyricSeekTarget == nil,
                   !self.isRestoringSeek, !self.isScrubbing {
                    return
                }
                try? await Task.sleep(for: .seconds(delay))
            }
        }

        NowPlayingManager.shared.attach(to: self)
        restoreSystemSideEffects()
        finishLaunchRestoreIfReady()
        StartupTiming.mark("运行时激活完成")
    }

    /// Starts (or restarts) the position ticker: the chain's
    /// coarse clock. Cadence: 0.1 s foreground; background
    /// on the shared 1 s beat grid (fix203), 0.25 s in the
    /// fast lane (seek hold, armed single-deck fallback,
    /// or the last 10 s) so handoff windows and the end
    /// watchdog stay timely without a 10 Hz wakeup all night.
    private func startPositionTicker() {
        tickerGeneration += 1
        let generation = tickerGeneration
        positionTickerTask?.cancel()
        TaskLifecycleLedger.shared.begin("positionTicker")
        positionTickerTask = Task { @MainActor [weak self] in
            defer { TaskLifecycleLedger.shared.end("positionTicker") }
            while !Task.isCancelled {
                guard let self, generation == self.tickerGeneration else { return }
                self.handlePositionTick()
                // fix222 lifecycle audit: the ticker
                // used to run forever (10 Hz foreground,
                // 1 s grid background) after a pause.
                // Nothing it drives matters while
                // stopped — handoff windows, the end
                // watchdog and listening accumulation
                // are playback-only, and `backendPlay`
                // restarts the ticker on resume.
                if !self.isPlaying, !self.isBuffering,
                   self.lyricSeekTarget == nil,
                   !self.isRestoringSeek, !self.isScrubbing,
                   self.pendingSingleDeckFallback == nil {
                    return
                }
                let interval = self.desiredTickerInterval()
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    private func desiredTickerInterval() -> TimeInterval {
#if os(iOS)
        guard UIApplication.shared.applicationState == .background else {
            return 0.1
        }
        // fix203: the background steady state rides the
        // shared 1 s beat grid (`WakeBeatGrid`) so this
        // ticker, the AutoMix hand-over clock and lyric
        // sampling wake together once per second instead
        // of at three unrelated phases. The fast lane
        // stays for the last 10 s (handoff windows, end
        // watchdog), seek holds and an armed single-deck
        // fallback. AutoMix engagement alone no longer
        // fast-lanes: away from the seam the per-tick
        // drive self-throttles to 1 s
        // (`driveAutoMixPreparation`), every pill-watchdog
        // threshold is ≥ 1 s, and the seam itself lives
        // inside the last-10 s lane — engagement used to
        // hold the ticker at 4 Hz for most of every
        // AutoMix track.
        // fix222 §3.2-15：快速道 30s→10s。接缝执行点
        // 仍在快速道内：双 deck 接缝由 AutoMix 时钟的
        // 20ms 紧轮询（末 0.25s）执行，与位置环无关；
        // 单 deck 回退一经武装即由本条件首项进快速道
        // （不看剩余秒数），其执行检查 position >=
        // plan.outgoingStartTime 恒在 4Hz 下跑；曲末
        // 看门狗在 ≤3s 武装，落在 10s 道内。10–30s
        // 窗口位置环走 1s 网格，driveAutoMixPreparation
        // 的准备/门控领先量均为数十秒级，1Hz 足够。
        let fastLane = pendingSingleDeckFallback != nil
            || lyricSeekTarget != nil
            || isRestoringSeek
            || remainingSeconds <= 10
        return fastLane ? 0.25 : WakeBeatGrid.delayToNextBeat()
#else
        return 0.1
#endif
    }

    @ObservationIgnored private var lastAppliedIOBufferDuration: TimeInterval = -1

    /// IO buffer sizing by app state. The background value
    /// (0.15 s) cuts the real-time render thread's wakeup rate
    /// roughly an order of magnitude versus the low-latency
    /// foreground value; nothing audible changes (the extra
    /// latency only shifts output timing, and the position
    /// anchors read the player timeline, not the output clock).
    /// Applied only on state flips so a playing engine is not
    /// reconfigured repeatedly; the per-tick recoverIfStopped
    /// backstop covers a graph that hiccups on the switch.
    private func applyIOBufferDuration(background: Bool) {
        #if os(iOS)
        // 后台固定 0.15s；前台开启全局省电时也适当放宽到 0.05s（普通前台 0.02s）
        let target: TimeInterval = background
            ? 0.15
            : (PowerConstraintPolicy.isConstrainedNow ? 0.05 : 0.02)
        guard target != lastAppliedIOBufferDuration else { return }
        lastAppliedIOBufferDuration = target
        try? AVAudioSession.sharedInstance().setPreferredIOBufferDuration(target)
        #endif
    }

    /// Coarse position body shared by the AVPlayer periodic
    /// observer and the engine-chain ticker: progress publishing,
    /// position persistence, fade self-healing and duration
    /// correction. Lyric time is fed by the transition-scheduled
    /// sampler, never by this tick.
    private func handlePositionTick() {
        EnergyDiagnostics.shared.notePositionTick()
        sleepTimer.fireIfDue()
        // Listening time accumulates by wall-clock difference
        // (systemUptime anchor), so its cadence does not
        // affect the total; keep it on every tick. The tick
        // itself runs at 0.1 s foreground / 1 s beat grid
        // background (0.25 s in the last-10 s fast lane),
        // so no further thinning happens here.
        updateListeningTime()
        BatteryUsageStore.shared.notePlayback(
            playing: isPlaying, rendering: backendIsRenderingAudio)
        if isScrubbing {
            // 拖动手势被打断时 onEnded 可能不来：预览停滞超过 5 秒
            // 视为拖动已结束，交还引擎，避免歌词时钟冻结在拖动位置。
            guard Date().timeIntervalSince(lastScrubPreviewAt) > 5 else { return }
            isScrubbing = false
            refreshLyricsSync()
        }
        let seconds = backendPosition
        guard seconds.isFinite else { return }

        // Chain stall backstop: a deck waiting on the network
        // reports `.loading` itself, but a frozen position
        // without a state change (away from the track end)
        // still reads as buffering.
        if isPlaying, lyricSeekTarget == nil, !isRestoringSeek,
           duration <= 0 || seconds < duration - 1 {
            if abs(seconds - chainStallPosition) > 0.05 {
                chainStallPosition = seconds
                chainStallSince = nil
                if chainStallBuffering {
                    chainStallBuffering = false
                    if autoMixEngine.state == .playing { isBuffering = false }
                }
            } else if let since = chainStallSince {
                if Date().timeIntervalSince(since) > 0.8 {
                    chainStallBuffering = true
                    isBuffering = true
                }
            } else {
                chainStallSince = Date()
            }
        } else {
            chainStallPosition = seconds
            chainStallSince = nil
        }

        // fix227-C ⑦ 引擎采样喂外推时钟：位置环保持
        // 100ms 采样节拍（停滞检测/接缝看门狗等播放
        // 关键路径不变），采样只喂时钟做漂移吸收
        // （死区 0.045s、硬重锚 0.35s），UI 读外推值。
        // seek 乐观锚/续播定位期间不喂（引擎位置尚未
        // 到达目标），落地重锚后恢复喂入。缓冲时有效
        // 速率 0，时钟冻结在实测位置不外推假进度。
        if lyricSeekTarget == nil, !isRestoringSeek {
            timelineClock.synchronizePeriodic(
                to: seconds, rate: timelineEffectiveRate, duration: duration)
        }

        // Position is enqueued to disk every 5 seconds
        // while playing (background serial queue; heat
        // fix H38, was 1 s), so a force-quit (no
        // willTerminate, possibly no background save
        // either) restores to within ~5 s of the kill
        // point. Skipped during seek holds, when the chain
        // still reports the pre-seek position. Background
        // playback stretches the interval to 10 s (the
        // enter-background / pause / track-change saves still
        // land immediately and synchronously), so the
        // periodic atomic write stops pinning the SoC
        // awake all night.
        if isPlaying, lyricSeekTarget == nil, !isRestoringSeek,
           Date().timeIntervalSince(lastPositionPersistAt) >= (isInBackground ? 10 : 5) {
            persistPosition(seconds, synchronous: false)
        }

        // Self-healing: once no fade is running, the audible state must match what the UI says
        // (an interrupted fade used to leave the song playing after "pause", or silent after play).
        if Date() > fadeDeadline {
            if !isPlaying, backendIsAudiblyPlaying {
                backendPause()
                backendGain = chainRestingGain
                // 暂停落定后以链的实际位置冻结歌词，避免停在淡出前的位置。
                reanchorTimelineClock(to: livePlaybackTime, rate: 0)
                updateSystemLyric()
            } else if isPlaying, abs(backendGain - chainRestingGain) > 0.01, !transitionOwnsGain {
                // An active transition ramp owns the gain;
                // the self-heal must not pull the incoming
                // deck to unity mid-overlap (review P1-1).
                // The target is the chain's resting gain
                // (resident level on the AVPlayer chain).
                backendGain = chainRestingGain
            }
        }

        // 音源给出的音频长度有时和曲库元数据不一致（例如解析到了另一版
        // 录音）。只信曲库时长会让「已播放」超过「总时长」，进度条也会溢出。
        // 真实音频更长时以它为准，更新一次即可。
        let itemSeconds = autoMixEngine.playbackDuration(
            referenceDuration: currentTrack?.duration ?? 0) ?? 0
        if itemSeconds.isFinite, itemSeconds > 1,
           itemSeconds > duration + 0.75,
           let track = currentTrack {
            duration = itemSeconds
            NowPlayingManager.shared.updateMetadata(for: track, duration: itemSeconds)
            if progress > itemSeconds { progress = itemSeconds }
        }

        // The cache limit can change in settings mid-track;
        // fold it into the engine settings when it does.
        refreshChainSettings()

        updateStallRecovery(position: seconds)

        // Background handoff upkeep runs on the corrected duration:
        // pre-resolve the next track inside the last 20 s, arm the
        // end watchdog inside the last 3 s.
        updateHandoffPreparation(position: seconds)
        updateAutoMixPillWatchdog(position: seconds)

        // While a seek is in flight the thumb stays at the
        // requested target instead of bouncing back to the
        // pre-seek position.
        let displayPosition = lyricSeekTarget?.target ?? seconds
        // After an engine-chain track end the queue-end path reset
        // progress to 0; do not bounce it back to the end position.
        let suppressEndedPublish = chainPlaybackEnded && !isPlaying
        if !suppressEndedPublish {
            // fix227-C ⑦ NowPlaying elapsed 写入节拍不变：
            // 与改前同一位置差门（前台 0.45、后台/tab
            // 过渡 1.9）独立记账，锁屏/灵动岛/LA 进度
            // 精度不随 progress 发布降频变化；锚点仍取
            // 引擎实测位置（nowPlayingAnchorElapsed）。
            let elapsedGate = (isInBackground || TabTransitionGate.shared.isActive) ? 1.9 : 0.45
            if lastNowPlayingElapsedSent.map({ abs(displayPosition - $0) > elapsedGate }) ?? true {
                lastNowPlayingElapsedSent = displayPosition
                NowPlayingManager.shared.updateElapsed(
                    nowPlayingAnchorElapsed,
                    rate: nowPlayingAnchorRate
                )
            }
            // fix227-C ⑦ progress 发布降为 2Hz（墙钟
            // 0.5s 节拍，与倍速无关）：进度条/时间行/环
            // 改读外推值逐帧呈现，2Hz 发布只驱动歌词
            // 同步器等粗粒度消费者。后台与 tab 过渡期
            // （fix176）放宽到 2s 节拍：0.35s 过渡动画
            // 内不发布、结束下一节拍补发，迷你栏与
            // 播放页不陪跑重算。seek/切歌/暂停等事件
            // 经 reanchorTimelineClock 即时发布，不等
            // 节拍。值未变（缓冲冻结）不写，零失效重绘。
            let publishInterval = (isInBackground || TabTransitionGate.shared.isActive) ? 2.0 : 0.5
            if Date().timeIntervalSince(lastProgressPublishAt) >= publishInterval {
                lastProgressPublishAt = Date()
                if progress != displayPosition {
                    progress = displayPosition
                }
                // 全状态落盘（编码最多 1000 首队列）后台不再周期
                // 执行：后台只保留 10 秒级的位置文件落盘（上方
                // persistPosition），全状态靠曲目变化、暂停与进
                // 后台瞬间的即时保存兜底。
                if isPlaying, !isInBackground,
                   Date().timeIntervalSince(lastProgressPersistAt) >= 5 {
                    savePlaybackProgress()
                }
            }
        }
    }


    /// Set while the user drags the seek bar so the time observer doesn't fight the thumb.
    @ObservationIgnored var isScrubbing = false
    /// 最近一次拖动预览的时间：手势被打断时靠它识别残留的 isScrubbing。
    @ObservationIgnored private var lastScrubPreviewAt = Date.distantPast
    /// 拔出耳机/断开输出设备自动暂停的标记：新设备可用
    /// （重新戴上）时据此自动续播；用户手动暂停清掉，
    /// 手动暂停后戴上耳机不自作主张开播。
    @ObservationIgnored private var pausedByRouteDisconnect = false

    #if os(iOS)
    @ObservationIgnored private var wasPlayingBeforeInterruption = false

    private func handleMediaServicesReset() {
        DiagnosticLogStore.shared.append(
            level: .warning, category: "后台衔接",
            message: "媒体服务已重置，恢复音频链",
            detail: "CodaChain，\(isPlaying ? "播放中" : "暂停中")", runCategory: .playback)
        activateAudioSession()
        guard currentTrack != nil else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.autoMixEngine.rebuildForRouteChange()
            if self.isPlaying, self.autoMixEngine.state == .failed {
                // The rebuild could not revive the deck: restart
                // the track at the frozen position.
                if let track = self.currentTrack {
                    self.startPlaying(
                        track, indexUnchanged: true,
                        resumeAt: self.progress > 3 ? self.progress : nil,
                                                autoAdvance: self.currentStartWasAutoAdvance)
                }
            } else if self.isPlaying {
                self.backendPlay()
            }
        }
    }

    private func handleAudioInterruption(_ note: Notification) {
        guard let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        switch type {
        case .began:
            wasPlayingBeforeInterruption = isPlaying
            if isPlaying {
                // The system already silenced us; pause the chain
                // so its timeline freezes instead of drifting.
                // A prepared (not yet begun) seam is dropped: its
                // start point cannot survive the freeze, and the
                // coordinator re-arms after the resume. A seam
                // already under way freezes with both decks and
                // resumes in place.
                autoMixEngine.pause()
                if !autoMixEngine.isTransitionActive {
                    autoMixCoordinator.cancelPreparation()
                }
                isPlaying = false
                NowPlayingManager.shared.updateElapsed(nowPlayingAnchorElapsed, rate: nowPlayingAnchorRate)
            }
        case .ended:
            let optionsValue = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            guard wasPlayingBeforeInterruption, options.contains(.shouldResume) else { return }
            wasPlayingBeforeInterruption = false
            activateAudioSession()
            backendPlay()
            isPlaying = true
            refreshLyricsSync()
            NowPlayingManager.shared.updateElapsed(nowPlayingAnchorElapsed, rate: nowPlayingAnchorRate)
            DiagnosticLogStore.shared.append(
                level: .info, category: "后台衔接",
                message: "中断结束，已恢复播放",
                detail: "CodaChain，位置 \(String(format: "%.1f", progress)) 秒", runCategory: .playback)
        @unknown default:
            break
        }
    }
    #endif

    // MARK: - Entry points

    /// - Parameter context: the place these tracks came from. Supplying it
    ///   lists that place in the Dock menu's recently played section; callers
    ///   playing an ad-hoc selection (search results, a single track) omit it.
    func play(tracks: [Track], source: PlaySource, startAt track: Track? = nil,
              context: PlayContext? = nil) {
        let startIndex = track.flatMap { startTrack in
            tracks.firstIndex { $0.playbackKey == startTrack.playbackKey }
        }
        play(tracks: tracks, source: source, startAtIndex: startIndex, context: context)
    }

    /// Occurrence-accurate entry point: `startAtIndex` is the
    /// tapped row's index in `tracks` (the full, unfiltered
    /// context list), so duplicate songs start at the exact
    /// occurrence tapped. `shuffleOrder` is the detail pages'
    /// shuffle-play button: it turns shuffle on and walks a
    /// shuffled effective order over the untouched original list.
    func play(tracks: [Track], source: PlaySource, startAtIndex: Int?,
              context: PlayContext? = nil, shuffleOrder: Bool = false) {
        guard !tracks.isEmpty else { return }
        // 首帧后抢先点播：运行时系统面可能尚未激活，
        // 同步补激活再走解析/起播（fix166 冷启动）。
        activateRuntimeIfNeeded()
        userPlayBeganToken += 1
        // 用户新点播使进行中的续拉取歌过期（fix170
        // 复核 S4）：取消任务，fetch 侧另以 token 校验
        // 防过期批次 append 进新队列并跳过点播曲目。
        autoPlayFetchTask?.cancel()
        autoPlayFetchTask = nil
        if let context { recordRecent(context) }
        // QQ 心动续拉标记（fix170）：心动上下文按平台
        // 记账，QQ 心动在队列尾续拉官方沉浸刷歌流；
        // 非心动起播清掉标记。
        if context?.kind == .heartbeat {
            heartbeatPlatform = context?.platform.flatMap(LXCatalogPlatform.init(rawValue:)) ?? .wy
        } else {
            heartbeatPlatform = nil
        }
        // fix194：网易云心动记住红心歌单 id，队尾续播
        // 走 intelligence 再生；其余心动形态（QQ/酷狗/
        // 酷我）与非心动队列清 nil。
        if context?.kind == .heartbeat,
           case .playlist(let playlistID) = source, playlistID > 0 {
            heartbeatPlaylistID = playlistID
        } else {
            heartbeatPlaylistID = nil
        }
        // QQ 歌手漫游 Star Mix 续拉标记（fix171）：
        // providerID "radio:<id>" 的歌单上下文记电台
        // id，队尾续拉同电台下一批；其余起播清掉。
        if let providerID = context?.providerID,
           providerID.hasPrefix("radio:") {
            starMixRadioID = String(providerID.dropFirst("radio:".count))
        } else {
            starMixRadioID = nil
        }
        resetAutoPlayDryGuard()
        autoPlayRotation = 0
        isFMMode = false
        queue = tracks
        self.source = source
        albumOrderBrokenByReorder = false
        playNextIndices = []
        pendingCycleOrder = nil
        if shuffleOrder {
            shuffleEnabled = true
        }
        if shuffleEnabled {
            // An explicit tapped song leads the shuffled order; a
            // plain play-all starts from a random entry.
            let startQueueIndex = startAtIndex.flatMap {
                tracks.indices.contains($0) ? $0 : nil
            } ?? Int.random(in: tracks.indices)
            var rest = tracks.indices.filter { $0 != startQueueIndex }
            rest.shuffle()
            effectiveOrder = [startQueueIndex] + rest
            currentIndex = 0
        } else {
            // fix247: the tapped song leads the queue.
            // The whole context list stays queued; the
            // effective order rotates at the tapped
            // occurrence so the playing song shows first
            // and the rest follow in list order (wrapping
            // to the head), which also keeps album-order
            // adjacency intact for a mid-album tap.
            let startQueueIndex = startAtIndex.flatMap {
                tracks.indices.contains($0) ? $0 : nil
            } ?? 0
            effectiveOrder = Array(startQueueIndex..<tracks.count)
                + Array(0..<startQueueIndex)
            currentIndex = 0
        }
        startEffectivePosition(currentIndex, autoAdvance: false)
    }

    func playTrack(_ track: Track) {
        if let position = effectiveOrder.firstIndex(where: {
            queue[$0].playbackKey == track.playbackKey
        }) {
            userPlayBeganToken += 1
            jumpToEffectivePosition(position)
        } else {
            play(tracks: [track], source: .none)
        }
    }

    /// 「下一首播放」（Play Next，#135）：把曲目插到当前
    /// 曲之后一位（生效序 currentIndex + 1），下一首立即
    /// 播它，口径对齐 Apple Music（官方支持文档：长按
    /// 单曲/专辑/歌单选 Play Next 即紧跟当前曲播放）。
    ///
    /// 语义细则：
    /// - 连续点多次 Play Next：每次都插在当前曲正后方
    ///   一位，后点的先播（与 Apple Music 一致的 LIFO）；
    ///   整组插入（专辑/歌单）组内保持原顺序成块。
    /// - 重复曲目：永远新插入一份出现位置，不移动队列
    ///   里已有的同一首（与 Apple Music 一致）；队列行以
    ///   生效序位置为标识，重复出现互不冲突。
    /// - 无正在播放（空队列/未起播）：整批成为队列并从
    ///   第一首开始播放（Apple Music 空闲时点 Play Next
    ///   直接起播；随机开启时第一首领衔、其余洗牌，与
    ///   play 的显式起点口径一致），来源上下文透传，
    ///   最近播放记录不丢。
    /// - 随机模式：插入位置恒在生效序当前曲之后一位，
    ///   play-next 块在随机开关切换时保持紧跟当前曲
    ///   （toggleShuffle 已按块保留），播完块内曲目后
    ///   回到随机待播序。
    /// - FM 漫游中：插进 FM 即将播放队列最前方（下一首
    ///   漫游曲之前），不退出漫游，与 addToQueue 的 FM
    ///   尾部排听相对。
    /// - 插入后立即重算下一首准备：LX 预解析窗口（下
    ///   2 首）与曲末衔接/交叉淡化的下一首推导都按新
    ///   生效序现读（peekNextTrack/peekUpcomingTracks
    ///   实时推导），并主动触发一次衔接准备重算，旧
    ///   下一首的预备在下一 tick 前即被新目标取代，
    ///   不会误播旧下一首。
    func playNext(_ tracks: [Track], source: PlaySource = .none,
                  context: PlayContext? = nil,
                  collectionTitle: String? = nil) {
        guard !tracks.isEmpty else { return }
        if isFMMode {
            fmUpcoming.insert(contentsOf: tracks, at: 0)
#if os(iOS)
            refreshLXPreResolves()
#endif
            updateHandoffPreparation(position: livePlaybackTime)
            showPlayNextFeedback(tracks: tracks, collectionTitle: collectionTitle)
            return
        }
        if currentTrack == nil || effectiveOrder.isEmpty || currentIndex < 0 {
            play(tracks: tracks, source: source, startAtIndex: 0, context: context)
            showPlayNextFeedback(tracks: tracks, collectionTitle: collectionTitle)
            return
        }
        insertPlayNextEntries(tracks)
        persistState()
#if os(iOS)
        refreshLXPreResolves()
#endif
        updateHandoffPreparation(position: livePlaybackTime)
        showPlayNextFeedback(tracks: tracks, collectionTitle: collectionTitle)
    }

    /// 队列内行「下一首播放」的移动语义（#135，对齐
    /// Apple Music 在 Playing Next 里把曲目提到下一首
    /// 的口径）：把生效序 `position` 处的待播出现位置
    /// 移到当前曲之后一位，成为 play-next 块的新块首，
    /// 块内其余曲目相对顺序不变。当前行、已播行与
    /// 已经是下一首的行不移动（菜单层对这三类隐藏
    /// 该项，此处守卫兜底：播放推进后位置语义变化
    /// 时静默不动作）。移动只改生效序，原始队列顺序
    /// 不变，与拖动重排同口径。
    func moveToPlayNext(atPosition position: Int) {
        guard let planned = PlaybackQueuePlan.moveToPlayNext(
            order: effectiveOrder, block: playNextIndices,
            currentIndex: currentIndex, position: position) else { return }
        let track = queue[effectiveOrder[position]]
        effectiveOrder = planned.order
        playNextIndices = planned.block
        pendingCycleOrder = nil
        noteManualQueueReorder()
        persistState()
#if os(iOS)
        refreshLXPreResolves()
#endif
        updateHandoffPreparation(position: livePlaybackTime)
        showPlayNextFeedback(tracks: [track], collectionTitle: nil)
    }

    /// Play Next 操作反馈：单曲报歌名，整组报集合名
    /// 与首数。长歌名不手工截断——反馈条统一两行
    /// 上限、超长由系统省略，与既有反馈同口径。
    private func showPlayNextFeedback(tracks: [Track], collectionTitle: String?) {
        if tracks.count == 1, let track = tracks.first {
            FeedbackCenter.shared.show(
                String(localized: "下一首播放：\(track.name)"), kind: .success)
        } else if let collectionTitle, !collectionTitle.isEmpty {
            FeedbackCenter.shared.show(
                String(localized: "下一首播放：《\(collectionTitle)》（\(tracks.count) 首）"),
                kind: .success)
        } else {
            FeedbackCenter.shared.show(
                String(localized: "下一首播放（\(tracks.count) 首）"), kind: .success)
        }
    }

    /// Insert a track right after the current one.
    /// 播放页 ••• 的既有入口，语义并入 playNext（#135）：
    /// 反馈文案随之统一为「下一首播放：歌名」；
    /// playNow 时插入后立即切到它（空闲起播情形下
    /// playNext 已起播，不再二次推进）。
    func addToPlayNext(_ track: Track, playNow: Bool = false) {
        let wasIdle = !isFMMode
            && (currentTrack == nil || effectiveOrder.isEmpty || currentIndex < 0)
        playNext([track])
        if playNow, !wasIdle {
            advanceToNext(userInitiated: true)
        }
    }

    /// 长按菜单「加入播放列表」：往后排听——曲目追加到
    /// 播放队列尾部稍后听（随机开启时批内洗牌，与自动
    /// 续播同口径）。无当前播放时整批成为队列并开始
    /// 播放，与 addToPlayNext 的空队列语义一致。操作后
    /// 反馈条提示已加入播放列表。FM 漫游中排进 FM 即将
    /// 播放队列尾部（不退出漫游）；空队列时整批成队列
    /// 播放并透传来源上下文（最近播放记录不丢）。
    func addToQueue(_ tracks: [Track], source: PlaySource = .none,
                    context: PlayContext? = nil) {
        guard !tracks.isEmpty else { return }
        if isFMMode {
            fmUpcoming.append(contentsOf: tracks)
            FeedbackCenter.shared.show(
                String(localized: "已加入播放列表（\(tracks.count) 首）"), kind: .success)
            return
        }
        if currentTrack == nil || effectiveOrder.isEmpty {
            play(tracks: tracks, source: source, context: context)
            FeedbackCenter.shared.show(String(localized: "已加入播放列表"), kind: .success)
            return
        }
        let base = queue.count
        queue.append(contentsOf: tracks)
        var generator = SystemRandomNumberGenerator()
        effectiveOrder = PlaybackQueuePlan.appendedOrder(
            order: effectiveOrder, base: base, count: tracks.count,
            shuffle: shuffleEnabled, using: &generator)
        pendingCycleOrder = nil
        persistState()
#if os(iOS)
        refreshLXPreResolves()
#endif
        FeedbackCenter.shared.show(
            String(localized: "已加入播放列表（\(tracks.count) 首）"), kind: .success)
    }

    /// Appends entries to the queue and splices them into the
    /// effective order as the play-next block right after the
    /// current position. Each insertion lands at
    /// currentIndex + 1 (#135, Apple Music Play Next
    /// semantics): a later insertion plays before earlier
    /// ones (LIFO), while one batch keeps its internal
    /// order. `playNextIndices` always mirrors the block in
    /// play order (block head first), which the jump and
    /// shuffle paths rely on.
    ///
    /// `afterExistingBlock` keeps the pre-#135 FIFO landing
    /// (behind the whole block) for the similar-songs radio:
    /// a radio batch must not leapfrog tracks the user
    /// explicitly queued with Play Next.
    private func insertPlayNextEntries(_ tracks: [Track],

                                       afterExistingBlock: Bool = false) {
        statePersistDirty = true
        guard !tracks.isEmpty else { return }
        let base = queue.count
        queue.append(contentsOf: tracks)
        let newIndices = Array(base..<(base + tracks.count))
        // 顺序规则走纯函数层（Coda 借鉴 #6）。
        let planned = PlaybackQueuePlan.insertPlayNext(
            order: effectiveOrder, block: playNextIndices,
            currentIndex: currentIndex, newIndices: newIndices,
            afterExistingBlock: afterExistingBlock)
        effectiveOrder = planned.order
        playNextIndices = planned.block
        pendingCycleOrder = nil
        noteManualQueueReorder()
    }

    /// 长按拖动调整即将播放的顺序。`toOffset` 是即将播放列表里的目标位置。
    /// 重排只动生效序中当前曲之后的一段，原始顺序保持不变。
    func moveUpcoming(fromOffsets: IndexSet, toOffset: Int) {
        statePersistDirty = true
        guard let planned = PlaybackQueuePlan.moveUpcoming(
            order: effectiveOrder, block: playNextIndices,
            currentIndex: currentIndex,
            fromOffsets: fromOffsets, toOffset: toOffset) else { return }
        effectiveOrder = planned.order
        playNextIndices = planned.block
        pendingCycleOrder = nil
        noteManualQueueReorder()
#if os(iOS)
        refreshLXPreResolves()
#endif
    }

    /// 相似歌曲: queues NetEase's similar songs (`/v1/discovery/simiSong`) after the current track.
    func queueSimilarSongs() {
        guard let track = currentTrack else { return }
        Task { @MainActor in
            let source = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
            var seedID: Int? = (source.isEmpty || ["wy", "163", "netease"].contains(source)) ? track.id : nil
            if seedID == nil { seedID = await LXCatalogService.matchingTrack(track, on: "wy")?.id }
            guard let seedID, let songs = try? await LXCatalogService.similarSongs(platform: .wy, id: seedID, limit: 20), !songs.isEmpty else {
                FeedbackCenter.shared.show("没有找到相似歌曲", kind: .failure)
                return
            }
            let existing = Set(activeQueue.map(\.playbackKey))
            let fresh = songs.map { $0.normalizedForLXPlayback() }.filter { !existing.contains($0.playbackKey) }
            insertPlayNextEntries(fresh, afterExistingBlock: true)
            FeedbackCenter.shared.show("已添加 \(fresh.count) 首相似歌曲到下一首播放", kind: .success)
#if os(iOS)
            refreshLXPreResolves()
#endif
        }
    }

    @discardableResult
    func resumeLastPlayback() -> Bool {
        // The persisted queue normally restores `currentTrack` during
        // startRuntime(). Keep a defensive fallback for a remote command
        // arriving while that state is still being rebuilt.
        if currentTrack == nil, !activeQueue.isEmpty {
            let index = min(max(currentIndex, 0), activeQueue.count - 1)
            currentIndex = index
            currentTrack = activeQueue[index]
            duration = activeQueue[index].duration
            NowPlayingManager.shared.updateMetadata(for: activeQueue[index], duration: duration)
        }

        guard let track = currentTrack else {
            // A queue-less install can still have a recent playlist context.
            // Resolve it asynchronously rather than making the system Play
            // button appear broken.
            guard let context = recentContexts.first else { return false }
            play(context: context)
            return true
        }

        if isPlaying { return true }
        // 系统播放键/远程命令重播：卡住换源轮次清零
        // （复核 P2，终态后锁屏按播放不得立即再终态）。
        stallRecoveryRounds = 0
        stallHealthyAdvance = 0
        if !backendHasItem {
            // Restored session: re-resolve the source.
            let resumeAt = SettingsManager.shared.resumePlaybackPosition ? pendingSeek : nil
            startPlaying(
                track,
                indexUnchanged: true,
                resumeAt: resumeAt,
                            )
            return true
        }

        backendPlay()
        isPlaying = true
        refreshLyricsSync()
        NowPlayingManager.shared.updateElapsed(nowPlayingAnchorElapsed, rate: nowPlayingAnchorRate)
        persistState()
        return true
    }

    // MARK: Fade in / out (设置 → 播放设置 → 播放暂停淡入淡出)

    @ObservationIgnored private var fadeTask: Task<Void, Never>?
    /// Until this moment a fade owns the player gain; afterwards the gain / pause state must match `isPlaying`.
    @ObservationIgnored private var fadeDeadline = Date.distantPast
    private var fadeEnabled: Bool {
        UserDefaults.standard.object(forKey: "moumusic.fadeEnabled") as? Bool ?? true
    }

    /// Ramps the active chain's gain; `then` runs only if the ramp was not interrupted.
    /// `curve` shapes the ramp for AutoMix entries/exits
    /// (the settings fade curve); nil keeps the plain
    /// linear ramp every other caller expects.
    private func fadeVolume(to target: Float, duration: Double,
                            curve: AutoMixFadeCurve? = nil,
                            then: (@MainActor () -> Void)? = nil) {
        fadeTask?.cancel()
        fadeDeadline = Date().addingTimeInterval(duration + 0.3)
        guard fadeEnabled, duration > 0 else {
            backendGain = target
            then?()
            return
        }
        let start = backendGain
        fadeTask = Task { @MainActor [weak self] in
            let steps = 16
            for step in 1...steps {
                try? await Task.sleep(nanoseconds: UInt64(duration / Double(steps) * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                let progress = Float(step) / Float(steps)
                self.backendGain = start + (target - start)
                    * Self.shapedFadeProgress(progress, curve: curve,
                                              rising: target >= start)
            }
            then?()
        }
    }

    /// Fade-curve shaping: equal power follows the
    /// sin/cos pair the dual-deck automation uses, smooth
    /// eases the same pair with a smoothstep warp, linear
    /// (and nil) is identity. Endpoints stay exact.
    private static func shapedFadeProgress(
        _ progress: Float, curve: AutoMixFadeCurve?,
        rising: Bool
    ) -> Float {
        switch curve {
        case .equalPower:
            return rising
                ? sin(progress * .pi / 2)
                : 1 - cos(progress * .pi / 2)
        case .smooth:
            let warped = progress * progress * (3 - 2 * progress)
            return rising
                ? sin(warped * .pi / 2)
                : 1 - cos(warped * .pi / 2)
        case .linear, nil:
            return progress
        }
    }

    private func pauseWithFade() {
        cancelTransition()
        isPlaying = false
        AudioSpectrum.shared.reset()
        // 暂停即以当前位置冻结歌词，避免暂停后继续外推。
        updateSystemLyric()
        fadeVolume(to: 0, duration: 0.25) { [weak self] in
            guard let self, !self.isPlaying else { return }
            self.backendPause()
            self.backendGain = self.chainRestingGain
            // 淡出期间链还在走：暂停落定后以实际位置冻结歌词与进度，
            // 否则暂停状态下高亮停在淡出开始前的位置。
            // fix227-C ⑦ 冻结外推时钟同点（backendPause
            // 已以引擎位置重锚，此处同帧对齐发布值）。
            self.reanchorTimelineClock(to: self.livePlaybackTime, rate: 0)
            self.updateSystemLyric()
            // Persist the frozen position now; the periodic persist
            // stops once paused, so without this the saved position
            // could lag the pause point by up to the persist interval.
            self.savePlaybackProgress()
        }
    }

    private func resumeWithFade() {
        cancelBackgroundTailForPlayback()
#if os(iOS)
        // The pause cancelled the next-track cover
        // prefetch (lifecycle audit); a settled order
        // re-schedules it on resume.
        if orderSettled {
            NowPlayingManager.shared.noteOrderSettled()
        }
#endif
        fadeTask?.cancel()
        if fadeEnabled { backendGain = 0 }
        backendPlay()
        isPlaying = true
        // 恢复播放时以当前链位置重锚歌词，避免用暂停前的旧锚点外推。
        refreshLyricsSync()
        fadeVolume(to: chainRestingGain, duration: 0.45)
    }

    func togglePlayPause() {
        activateRuntimeIfNeeded()
        guard let track = currentTrack else {
            _ = resumeLastPlayback()
            return
        }
        if isPlaying {
            pausedByRouteDisconnect = false
            pauseWithFade()
            handoffAwaitingFirstAudio = false
            endHandoffBackgroundTask(reason: "用户暂停")
            notePlaybackStoppedForLifecycle()
            startBackgroundTail(reason: "用户暂停")
        } else if !backendHasItem {
            // 用户手动重播：卡住换源轮次清零（复核 N1，
            // 终态停止后同曲重播不得立即再终态）。
            stallRecoveryRounds = 0
            stallHealthyAdvance = 0
            // Restored session: re-resolve the source and keep the saved position.
            let resumeAt = SettingsManager.shared.resumePlaybackPosition ? pendingSeek : nil
            startPlaying(track, indexUnchanged: true, resumeAt: resumeAt,
                         autoAdvance: currentStartWasAutoAdvance)
            return
        } else {
            stallRecoveryRounds = 0
            stallHealthyAdvance = 0
            resumeWithFade()
        }
        NowPlayingManager.shared.updateElapsed(nowPlayingAnchorElapsed, rate: nowPlayingAnchorRate)
    }

    func pause() {
        pausedByRouteDisconnect = false
        pauseWithFade()
        NowPlayingManager.shared.updateElapsed(nowPlayingAnchorElapsed, rate: nowPlayingAnchorRate)
        // A user pause abandons any in-flight handoff; the prepared
        // stream stays cached for the next play.
        handoffAwaitingFirstAudio = false
        endHandoffBackgroundTask(reason: "用户暂停")
        notePlaybackStoppedForLifecycle()
            startBackgroundTail(reason: "用户暂停")
    }

    func next() {
        activateRuntimeIfNeeded()
        cancelTransition()
        guard autoMixEnabled else {
            advanceToNext(userInitiated: true)
            return
        }
        // Manual skips only micro-fade (~0.3 s) against
        // clicks; the full overlap is for natural ends.
        fadeVolume(to: 0, duration: 0.15) { [weak self] in
            guard let self else { return }
            self.advanceToNext(userInitiated: true)
            self.fadeVolume(to: self.chainRestingGain, duration: 0.3)
        }
    }

    func previous() {
        activateRuntimeIfNeeded()
        if isFMMode { return }
        cancelTransition()
        let position = backendHasItem ? livePlaybackTime : progress
        if position > 3 || effectiveOrder.isEmpty || currentIndex <= 0 {
            // Past the first seconds (or already at the first
            // effective entry): restart the current song. Previous
            // never wraps to the end of the queue.
            seek(to: 0)
            return
        }
        if autoMixEnabled {
            fadeVolume(to: 0, duration: 0.15) { [weak self] in
                guard let self, self.currentIndex > 0 else { return }
                self.startEffectivePosition(self.currentIndex - 1, autoAdvance: false)
                self.fadeVolume(to: self.chainRestingGain, duration: 0.3)
            }
            return
        }
        startEffectivePosition(currentIndex - 1, autoAdvance: false)
    }

    /// While the scrubber is dragged, the engine still reports the old
    /// media position. The preview position becomes the lyric time basis
    /// (`karaokeTime`) so focus and word progress preview the drag target
    /// and freeze there until the seek lands.
    func updateScrubPreview(_ seconds: TimeInterval) {
        guard seconds.isFinite, seconds >= 0 else { return }
        lastScrubPreviewAt = Date()
        let target = min(seconds, duration > 0 ? duration : seconds)
        // fix227-C ⑦ 拖动预览冻结外推时钟在预览位，
        // 松手 seek 落地后重锚恢复。
        reanchorTimelineClock(to: target, rate: 0)
        updateSystemLyric()
    }

    /// Seeks so the tapped lyric line becomes current. MeloX displays
    /// lyrics `effectiveLyricsAdvanceTime` early, so the media target is
    /// `line.time - advance`; views must use this entry point (or
    /// replicate the subtraction) instead of seeking to `line.time`.
    func seek(toLyricLine line: LyricLine, completion: (@MainActor () -> Void)? = nil) {
        let advance = AppSettings.shared.effectiveLyricsAdvanceTime(for: lyricsStore.lyrics)
        seek(to: max(line.time - advance, 0), completion: completion)
    }

    @ObservationIgnored private var seekInFlight = false
    /// 作废过期 seek 回调：看门狗或切歌后，旧回调不得再改状态。
    @ObservationIgnored private var seekGeneration = 0
    @ObservationIgnored private var seekRetryCount = 0
    @ObservationIgnored private var lastSeekRequestAt = Date.distantPast
    @ObservationIgnored private var queuedSeekTarget: TimeInterval?
    @ObservationIgnored private var queuedSeekCompletions: [@MainActor () -> Void] = []

    /// Chase-style seeking: while one seek is running only the newest target is kept, so scrubbing quickly
    /// never piles up requests on a streaming asset.
    func seek(to seconds: TimeInterval, completion: (@MainActor () -> Void)? = nil) {
        guard seconds.isFinite, seconds >= 0 else { return }
        cancelTransition()
        let seconds = duration > 0 ? min(seconds, duration) : seconds
        updateListeningTime()
        listeningAnchor = nil
        isScrubbing = false
        progress = seconds
        seekRetryCount = 0
        guard backendHasItem else {
            // 音源还在解析、链尚无条目：记下目标，条目就绪时由
            // resolveAndLoad 的续播定位执行，避免这次 seek 被吞掉；
            // 回调也排队，条目就绪放声时一并执行。歌词先乐观锚到目标，
            // 续播定位落地时再复核。
            pendingSeek = seconds
            beginLyricSeek(to: seconds)
            NowPlayingManager.shared.updateElapsed(
                seconds,
                rate: isPlaying ? Double(playbackRate) : 0
            )
            if let completion { queuedSeekCompletions.append(completion) }
            return
        }
        // 引擎要过一会儿才真的跳过去：先让歌词乐观锚在目标时间，
        // 落地后由 resync 复核漂移。
        beginLyricSeek(to: seconds)
        NowPlayingManager.shared.updateElapsed(
            seconds,
            rate: isPlaying ? Double(playbackRate) : 0
        )
        queuedSeekTarget = seconds
        lastSeekRequestAt = Date()
        if let completion { queuedSeekCompletions.append(completion) }
        drainSeek()
    }

    private func drainSeek() {
        guard !seekInFlight, let target = queuedSeekTarget else { return }
        queuedSeekTarget = nil
        seekInFlight = true
        seekGeneration &+= 1
        let generation = seekGeneration
        let trackKey = currentTrack?.playbackKey
        // The chain seeks the active deck (cancelling any
        // prepared seam) and reports the landing through
        // `onSeekCompleted`; the watchdog force-lands if the
        // deck settles without a completion event (a seek to
        // the current position while paused).
        autoMixEngine.seek(to: target)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.seekInFlight,
                  generation == self.seekGeneration,
                  self.currentTrack?.playbackKey == trackKey else { return }
            self.handleChainSeekCompleted()
        }
    }

    /// A seek must never leave the player silent or paused behind the UI's back.
    private func restoreAudioAfterSeek() {
        guard isPlaying else { return }
        fadeTask?.cancel()
        fadeDeadline = .distantPast
        if seekFadeInPending {
            // Repeat-one single-deck restart: the entry
            // fades in on the settings curve instead of
            // snapping back from the fade-out's silence.
            seekFadeInPending = false
            backendGain = 0
            fadeVolume(to: chainRestingGain, duration: 0.8,
                       curve: AutoMix017Preferences.shared.configuration.fadeCurve)
        } else if abs(backendGain - chainRestingGain) > 0.01, !transitionOwnsGain {
            // During a transition overlap the ramp owns the main
            // gain; a seek landing (repeat-one restart) must not
            // slam it back to unity over the outgoing tail.
            backendGain = chainRestingGain
        }
        if autoMixEngine.state != .playing {
            backendPlay()
        }
    }

    func toggleShuffle() {
        guard !isFMMode else { return }
        shuffleEnabled.toggle()
        pendingCycleOrder = nil
        if shuffleEnabled {
            if currentIndex >= 0, effectiveOrder.indices.contains(currentIndex) {
                // Current song stays pinned at its position: the
                // heard history keeps its order (so Previous walks
                // back through what actually played), the play-next
                // block stays next, everything else shuffles.
                let history = Array(effectiveOrder[...currentIndex])
                let historySet = Set(history)
                let blockSet = Set(playNextIndices)
                var rest = queue.indices.filter {
                    !historySet.contains($0) && !blockSet.contains($0)
                }
                rest.shuffle()
                effectiveOrder = history + playNextIndices + rest
            } else if !queue.isEmpty {
                // A restored queue can exist before the current
                // item is resolved. Build the shuffled order now
                // instead of leaving the queue unwalkable.
                effectiveOrder = Array(queue.indices).shuffled()
                currentIndex = -1
            }
        } else {
            if currentIndex >= 0, effectiveOrder.indices.contains(currentIndex) {
                // Back to the original order, current song pinned;
                // the play-next block stays right after it.
                let currentQueueIndex = effectiveOrder[currentIndex]
                let blockSet = Set(playNextIndices)
                var order = queue.indices.filter { !blockSet.contains($0) }
                if let basePosition = order.firstIndex(of: currentQueueIndex) {
                    order.insert(contentsOf: playNextIndices, at: basePosition + 1)
                    effectiveOrder = order
                    currentIndex = basePosition
                } else {
                    effectiveOrder = Array(queue.indices)
                    currentIndex = currentQueueIndex
                }
            } else if !queue.isEmpty {
                effectiveOrder = Array(queue.indices)
                currentIndex = -1
            }
        }
        persistState()
        noteManualQueueReorder()
        // fix194：随机开关改变队尾种子与预取窗，重置
        // 枯竭守卫并立即查预取。
        resetAutoPlayDryGuard()
        prefetchAutoPlayIfNeeded()
#if os(iOS)
        refreshLXPreResolves()
#endif
    }

    func cycleRepeatMode() {
        guard !isFMMode else { return }
        repeatMode = repeatMode.next
        pendingCycleOrder = nil
        // fix194：循环模式切换重置续播枯竭守卫并立即
        // 查队尾预取窗（单曲循环切走后队尾续播恢复）。
        resetAutoPlayDryGuard()
        prefetchAutoPlayIfNeeded()
#if os(iOS)
        refreshLXPreResolves()
#endif
    }

    /// Removes one upcoming row (by effective position) from
    /// both the original order and the effective order.
    func removeUpcoming(atPosition position: Int) {
        guard effectiveOrder.indices.contains(position), position > currentIndex else {
            return
        }
        removeQueueEntries([effectiveOrder[position]])
#if os(iOS)
        refreshLXPreResolves()
#endif
    }

    // MARK: - Personal FM

    /// 漫游队列平台（fix259）：首页平台为网易/QQ
    /// 时走各自官方私人漫游流；酷狗/酷我无官方
    /// 个性化流，维持推荐流拼装。
    private var fmPlatform: LXCatalogPlatform {
#if os(iOS)
        if SettingsManager.shared.homeRecommendationMode == .lx {
            return SettingsManager.shared.homeRecommendationPlatform
        }
#endif
        return .wy
    }

    private var fmUsesOfficialStream: Bool {
        fmPlatform == .wy || fmPlatform == .tx
    }

    func startFM() {
        guard !isFMMode || !isPlaying else { return }
#if os(iOS)
        if SettingsManager.shared.homeRecommendationMode == .lx,
           !fmUsesOfficialStream,
           !CodaChainCustomSourceStore.shared.hasEnabledSources {
            FeedbackCenter.shared.show("请先在设置 → 自定义源管理中启用一个音源", kind: .failure)
            return
        }
#endif
        recordRecent(.fm)
        autoPlayFetchTask?.cancel()
        autoPlayFetchTask = nil
        heartbeatPlatform = nil
        heartbeatPlaylistID = nil
        resetAutoPlayDryGuard()
        autoPlayRotation = 0
        starMixRadioID = nil
        isFMMode = true
        shuffleEnabled = false
        repeatMode = .off
        queue = []
        effectiveOrder = []
        playNextIndices = []
        pendingCycleOrder = nil
        currentIndex = -1
        source = .none
        Task { await fmAdvance() }
    }

    func fmNext() {
        guard isFMMode else { return }
        Task { await fmAdvance() }
    }

    func fmTrash() {
        guard isFMMode, let track = currentTrack else { return }
        Task {
            await fmAdvance()
#if os(iOS)
            guard SettingsManager.shared.homeRecommendationMode != .lx else { return }
#endif
            // Stage 3: the catalogue funnel routes the dislike
            // to the NetEase plugin while it is enabled (a write:
            // a plugin throw does not fall back inside the funnel).
            try? await LXCatalogService.fmTrash(track: track)
        }
    }

    /// Keeps the FM upcoming list stocked after a hand-over
    /// adoption consumed its head (the chain already started
    /// the song, so this only refills, never starts).
    private func refillFMUpcomingIfNeeded() async {
        guard isFMMode, fmUpcoming.count < 2 else { return }
#if os(iOS)
        if SettingsManager.shared.homeRecommendationMode == .lx, !fmUsesOfficialStream {
            let platform = SettingsManager.shared.homeRecommendationPlatform
            if let tracks = try? await LXCatalogService.recommendedTracks(
                platform: platform, limit: 30), !tracks.isEmpty {
                fmUpcoming.append(contentsOf: tracks)
            }
            return
        }
#endif
        if let more = try? await LXCatalogService.personalFM(platform: fmPlatform), !more.isEmpty {
            fmUpcoming.append(contentsOf: more)
        }
    }

    private func fmAdvance() async {
#if os(iOS)
        if SettingsManager.shared.homeRecommendationMode == .lx, !fmUsesOfficialStream {
            guard CodaChainCustomSourceStore.shared.hasEnabledSources else {
                FeedbackCenter.shared.show("请先在设置 → 自定义源管理中启用一个音源", kind: .failure)
                endHandoffBackgroundTask(reason: "漫游取歌失败")
                return
            }
            if fmUpcoming.isEmpty {
                let platform = SettingsManager.shared.homeRecommendationPlatform
                // 刚启动时推荐流偶尔返回空（登录态 / 网络尚未就绪），
                // 之前只能「换个平台再回来」才恢复，这里补几次短重试。
                for attempt in 0..<3 {
                    let tracks = (try? await LXCatalogService.recommendedTracks(platform: platform, limit: 30)) ?? []
                    if !tracks.isEmpty {
                        fmUpcoming = tracks
                        break
                    }
                    if attempt < 2 { try? await Task.sleep(for: .seconds(1)) }
                }
            }
            guard !fmUpcoming.isEmpty else {
                FeedbackCenter.shared.show("漫游暂时没有歌曲，请检查网络或更换推荐平台", kind: .failure)
                endHandoffBackgroundTask(reason: "漫游取歌失败")
                return
            }
            let track = fmUpcoming.removeFirst()
            startPlaying(track, indexUnchanged: true, autoAdvance: true)
            return
        }
#endif
        if fmUpcoming.isEmpty {
            for attempt in 0..<3 {
                if let tracks = try? await LXCatalogService.personalFM(platform: fmPlatform), !tracks.isEmpty {
                    fmUpcoming = tracks
                    break
                }
                if attempt == 2 {
                    FeedbackCenter.shared.show(String(localized: "获取私人漫游数据失败"), kind: .failure)
                    endHandoffBackgroundTask(reason: "漫游取歌失败")
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        guard !fmUpcoming.isEmpty else {
            endHandoffBackgroundTask(reason: "漫游取歌失败")
            return
        }
        let track = fmUpcoming.removeFirst()
        startPlaying(track, indexUnchanged: true, autoAdvance: true)
        if fmUpcoming.count < 1 {
            if let more = try? await LXCatalogService.personalFM(platform: fmPlatform) {
                fmUpcoming.append(contentsOf: more)
            }
        }
    }

    // MARK: - Advancing

    private func advanceToNext(userInitiated: Bool,
                               startOffset: TimeInterval = 0) {
        if !userInitiated {
            // Hold background time from the advance itself: FM mode
            // fetches its next batch before startPlaying runs, and
            // that fetch must not race app suspension. A fresh
            // auto-advance target also gets its own one-retry budget.
            beginHandoffBackgroundTask(reason: "曲末衔接")
        }
        if isFMMode {
            Task { await fmAdvance() }
            return
        }
        // 顺序决策走纯函数层（Coda 借鉴 #6）：副作用
        // （自动续播取歌、停播、反馈）留在本层执行。
        switch PlaybackQueuePlan.nextDecision(
            orderCount: effectiveOrder.count, currentIndex: currentIndex,
            repeatMode: repeatMode, shuffleEnabled: shuffleEnabled) {
        case .none:
            return
        case .start(let nextPosition):
            startEffectivePosition(nextPosition, autoAdvance: !userInitiated,
                                   startOffset: startOffset)
            return
        case .wrap(let reshuffle):
            // At the last effective entry. Repeat-one natural
            // ends never reach here (handleItemEnded replays
            // in place); a repeat-one advance is a manual skip
            // or a failure skip, and wraps like repeat-all.
            if reshuffle {
                effectiveOrder = consumeCycleOrder()
            }
            startEffectivePosition(0, autoAdvance: !userInitiated,
                                   startOffset: startOffset)
            return
        case .endOfQueue:
            break
        }
        switch repeatMode {
        case .off:
            if userInitiated {
                FeedbackCenter.shared.show(String(localized: "已经是最后一首了"), kind: .info)
            } else if heartbeatPlatform != nil || starMixRadioID != nil
                || (autoPlayEnabled && autoPlayAvailable) {
                // 队尾续播统一入口（fix194）：心动双平台
                // 与 Star Mix 本身即续播语义，豁免自动
                // 续播开关（原仅 QQ 心动/Star Mix 豁免，
                // 网易云心动被开关门挡死）；普通队列走
                // 开关+可用双门。取歌失败如实停播，原因
                // 由取歌侧 toast 明示（见 stopAtQueueEnd
                // 的 .fetchEmpty 口径）。
                let handoffReason: String
                if starMixRadioID != nil {
                    handoffReason = "歌手漫游续拉取歌"
                } else if heartbeatPlatform != nil {
                    handoffReason = "心动续拉取歌"
                } else {
                    handoffReason = "自动续播取歌"
                }
                beginHandoffBackgroundTask(reason: handoffReason)
                autoPlayFetchTask?.cancel()
                let token = userPlayBeganToken
                autoPlayFetchTask = Task { [weak self] in
                    guard let self else { return }
                    let appended = await self.fetchAndAppendAutoPlayBatch(fromQueueEnd: true)
                    guard !Task.isCancelled, token == self.userPlayBeganToken else { return }
                    self.autoPlayFetchTask = nil
                    // The user may have paused while the batch
                    // was fetching: keep the appended songs but
                    // do not restart playback behind their back.
                    guard self.isPlaying else { return }
                    if appended > 0, self.currentIndex + 1 < self.effectiveOrder.count {
                        self.startEffectivePosition(self.currentIndex + 1, autoAdvance: true)
                    } else {
                        self.stopAtQueueEnd(reason: .fetchEmpty)
                    }
                }
            } else if !autoPlayEnabled {
                // fix194：开关关队尾停播给原因，不静默。
                stopAtQueueEnd(reason: .switchOff)
            } else {
                stopAtQueueEnd(reason: .unavailable)
            }
        case .all, .one:
            // 已由上方 .wrap 决策处理，不会到达。
            break
        }
    }

    /// 队尾停播原因（fix194）：停播必须明示原因，
    /// 不再静默停。switchOff/unavailable 由停播侧
    /// toast；fetchEmpty 的具体原因（取歌失败/无新
    /// 相似歌曲）已由取歌侧 toast，停播侧只记日志
    /// 不重复弹。
    private enum AutoPlayStopReason {
        case switchOff
        case unavailable
        case fetchEmpty

        var logDetail: String {
            switch self {
            case .switchOff:
                return "自动续播已关闭，最后一首结束即停播，锁屏状态已同步为暂停。"
            case .unavailable:
                return "当前队列没有可用的相似歌曲来源，最后一首结束即停播，锁屏状态已同步为暂停。"
            case .fetchEmpty:
                return "续播取歌未取得新歌曲，最后一首结束即停播，锁屏状态已同步为暂停。"
            }
        }
    }

    /// Natural queue end with repeat off (and no AutoPlay
    /// batch forthcoming): settle state, lock screen and the
    /// handoff background task together.
    private func stopAtQueueEnd(reason: AutoPlayStopReason = .fetchEmpty) {
        cancelTransition()
        isPlaying = false
        handoffAwaitingFirstAudio = false
        // 队列自然播完：把进度归零再持久化，下次启动不会又停在
        // 结尾位置（否则会显示成上一次听完时的进度）。
        reanchorTimelineClock(to: 0, rate: 0)
        refreshLyricsSync()
        NowPlayingManager.shared.updateElapsed(0, rate: 0)
        savePlaybackProgress()
        DiagnosticLogStore.shared.append(
            level: .info, category: "后台衔接",
            message: "队列播完，正常结束",
            detail: reason.logDetail, runCategory: .playback)
        switch reason {
        case .switchOff:
            FeedbackCenter.shared.show(
                String(localized: "自动续播已关闭，播放结束"), kind: .info)
        case .unavailable:
            FeedbackCenter.shared.show(
                String(localized: "当前歌曲没有可用的相似歌曲来源，播放结束"), kind: .info)
        case .fetchEmpty:
            break
        }
        endHandoffBackgroundTask(reason: "队列结束")
        notePlaybackStoppedForLifecycle()
        startBackgroundTail(reason: "队列结束")
    }

    // MARK: - AutoPlay （自动续播）

    @ObservationIgnored private var autoPlayFetchTask: Task<Void, Never>?

    /// AutoPlay dry-batch guard (fix172 复核 B1 起，
    /// fix194 推广全部续播路径）：相似歌曲窗口与
    /// 猜你喜欢流都没有游标，整批可能全是已入队
    /// 歌曲。连续两批零新增即暂停本队列的预取续
    /// 拉，不再每 tick 重取、不连弹 toast；队尾终
    /// 局仍取一次。新起播/模式切换/重开开关重置。
    @ObservationIgnored private var autoPlayDryBatches = 0
    @ObservationIgnored private var autoPlayRefillExhausted = false
    @ObservationIgnored private var autoPlayDryToastShown = false
    /// 续播取歌轮换计数（fix194）：驱动 simiSong
    /// offset 与酷狗/酷我搜索页轮换，窗口见底后
    /// 换窗继续取；成功追加或空批都前进一格。
    @ObservationIgnored private var autoPlayRotation = 0

    private func resetAutoPlayDryGuard() {
        autoPlayDryBatches = 0
        autoPlayRefillExhausted = false
        autoPlayDryToastShown = false
    }

    /// Prefetch trigger: entering the last two effective
    /// positions fetches the next similar batch early, so
    /// the queue page shows the continuation and the
    /// handoff never waits on the network. Repeat-all
    /// included (fix194): the appended batch extends the
    /// effective order before the wrap decision is taken,
    /// so the loop wraps at the new tail instead of never
    /// continuing; repeat-one is the explicit exception.
    private func prefetchAutoPlayIfNeeded() {
        // 心动双平台与 Star Mix 在队尾两首内预拉下
        // 一批（fix170/171 口径，fix194 扩到网易云
        // 心动），不等播完才取流；心动本身即续播
        // 语义，豁免自动续播开关。
        let heartbeatRefill = heartbeatPlatform != nil || starMixRadioID != nil
        guard (autoPlayEnabled && autoPlayAvailable) || heartbeatRefill,
              repeatMode != .one,
              !isFMMode, currentIndex >= 0,
              effectiveOrder.count - currentIndex <= 2,
              !autoPlayRefillExhausted,
              autoPlayFetchTask == nil else { return }
        autoPlayFetchTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.fetchAndAppendAutoPlayBatch()
            if !Task.isCancelled { self.autoPlayFetchTask = nil }
        }
    }

    /// Fetches one similar batch and appends it to both
    /// orders. Returns how many songs were appended.
    /// fix194 取数防枯竭：网易云心动走 intelligence
    /// 再生（队尾种子）；普通网易云多子种子 + offset
    /// 轮换扩窗；QQ 心动沉浸流空批回退猜你喜欢流；
    /// 酷狗/酷我搜索页轮换；空批换批重试一次；
    /// dry 守卫推广全部路径。
    private func fetchAndAppendAutoPlayBatch(
        fromQueueEnd: Bool = false
    ) async -> Int {
        // 队列代次守卫（fix170 复核 S4）：取歌期间
        // 用户新点播（userPlayBeganToken 变化）或任务
        // 被取消时，本批过期——不 append、不弹失败
        // 提示、不重试。
        let token = userPlayBeganToken
        let starMixID = starMixRadioID
        let heartbeat = heartbeatPlatform
        guard let seed = autoPlaySeedTrack else {
            logAutoPlayDecision(seed: nil, platform: nil, source: "无种子",
                                window: 0, fresh: 0, appended: 0)
            return 0
        }
        // 平台判定前置（fix194）：心动/Star Mix 归属
        // 平台优先于队尾种子平台，用户向队尾追加异
        // 平台曲后种子平台漂移也不绕过续拉口径
        // （fix171 Star Mix 口径推广到心动双平台）。
        let platform: LXCatalogPlatform?
        if starMixID != nil || heartbeat == .tx {
            platform = .tx
        } else if heartbeat == .wy {
            platform = .wy
        } else {
            platform = Self.autoPlayPlatform(for: seed)
        }
        guard let platform else {
            logAutoPlayDecision(seed: seed, platform: nil, source: "无可用平台",
                                window: 0, fresh: 0, appended: 0)
            return 0
        }
        let existing = Set(activeQueue.map(\.playbackKey))
        var fetched: [Track] = []
        var failureReason: String?
        var fetchSource = ""
        var windowCount = 0
        for attempt in 0..<2 {
            do {
                if let starMixID {
                    // Star Mix 续拉（fix172）：猜你喜欢流
                    // 无游标，续拉重复调用并按 songmid 对
                    // 队列去重；存量非 99 电台上下文走旧
                    // 电台路径。
                    fetchSource = "歌手漫游"
                    if starMixID == "99" {
                        let batch = try await LXCatalogService.qqGuessTracks(first: false)
                        windowCount = batch.count
                        let queueMids = Set(activeQueue.compactMap {
                            $0.sourceMetadata["songmid"]
                        })
                        var batchSeen = Set<String>()
                        fetched = batch.filter { track in
                            guard let mid = track.sourceMetadata["songmid"],
                                  !mid.isEmpty else { return true }
                            return !queueMids.contains(mid)
                                && batchSeen.insert(mid).inserted
                        }
                        DiagnosticLogStore.shared.append(
                            level: fetched.isEmpty ? .warning : .info,
                            category: "QQ 音乐",
                            message: "歌手漫游续拉",
                            detail: "猜你喜欢流本批 \(batch.count) 首，去重后新增 \(fetched.count) 首",
                            runCategory: .network, importance: .debug)
                    } else {
                        fetched = try await LXCatalogService.qqRadioTracks(id: starMixID)
                        windowCount = fetched.count
                    }
                } else {
                    switch platform {
                    case .wy:
                        fetched = try await fetchNetEaseAutoPlayTracks(
                            seed: seed, existing: existing, token: token,
                            source: &fetchSource, window: &windowCount)
                    case .tx, .qs:
                        if heartbeat == .tx {
                            // QQ 心动续拉（fix170，fix217 主路
                            // 切换）：id=99 猜你喜欢流优先
                            // （immersiveStreamTracks 主路），
                            // 下一批原样续队、不按种子重排；
                            // 本批去重零新增时先宿主直连
                            // id=99 补批（firstplay=0，同
                            // Star Mix 口径按 songmid 去
                            // 重），两通道均无新货才回退官
                            // 方雷达流。
                            fetchSource = "猜你喜欢 id=99"
                            var stream = try await LXCatalogService.immersiveStreamTracks(platform: .tx)
                            windowCount = stream.count
                            let streamFresh = stream
                                .map { $0.normalizedForLXPlayback() }
                                .filter { !existing.contains($0.playbackKey) }
                            if streamFresh.isEmpty {
                                fetchSource = "猜你喜欢 id=99+宿主直连补批"
                                let guess = try await LXCatalogService.qqGuessTracks(first: false)
                                windowCount += guess.count
                                let queueMids = Set(activeQueue.compactMap {
                                    $0.sourceMetadata["songmid"]
                                })
                                var batchSeen = Set<String>()
                                stream = guess.filter { track in
                                    guard let mid = track.sourceMetadata["songmid"],
                                          !mid.isEmpty else { return true }
                                    return !queueMids.contains(mid)
                                        && batchSeen.insert(mid).inserted
                                }
                                let guessFresh = stream
                                    .map { $0.normalizedForLXPlayback() }
                                    .filter { !existing.contains($0.playbackKey) }
                                if guessFresh.isEmpty {
                                    fetchSource = "猜你喜欢 id=99+雷达回退"
                                    let radar = try await LXCatalogService.qqRadarStreamTracks()
                                    windowCount += radar.count
                                    stream = radar
                                }
                            }
                            fetched = stream
                        } else {
                            fetchSource = "推荐"
                            let batch = try await LXCatalogService.recommendedTracks(platform: platform, limit: 30)
                            windowCount = batch.count
                            let seedArtists = Set(seed.artists.map(\.name))
                            fetched = batch.sorted { lhs, rhs in
                                let lhsSame = lhs.artists.contains { seedArtists.contains($0.name) }
                                let rhsSame = rhs.artists.contains { seedArtists.contains($0.name) }
                                return lhsSame && !rhsSame
                            }
                        }
                    case .kg, .kw:
                        // Search-only sources: continue with the
                        // seed artist's catalogue from official
                        // search (no similarity endpoint exists).
                        // fix194：搜索页随轮换计数翻页，首页
                        // 见底后换页继续取。
                        fetchSource = "歌手搜索"
                        let artistName = seed.artists.first?.name ?? ""
                        guard !artistName.isEmpty else { throw AutoPlayFetchError.noSeed }
                        fetched = try await LXCatalogService.search(
                            artistName, platform: platform,
                            page: 1 + autoPlayRotation % 3, limit: 30)
                        windowCount = fetched.count
                    case .aggregate:
                        throw AutoPlayFetchError.noSeed
                    }
                }
                failureReason = nil
                // 空批换批重试（fix194）：取到数据但去
                // 重后零新增时，前进轮换计数换种子/换
                // 窗再取一次，不直接判枯竭。
                let attemptFresh = fetched
                    .map { $0.normalizedForLXPlayback() }
                    .filter { !existing.contains($0.playbackKey) }
                if attemptFresh.isEmpty, attempt == 0 {
                    guard token == userPlayBeganToken, !Task.isCancelled else { return 0 }
                    autoPlayRotation += 1
                    continue
                }
                break
            } catch {
                failureReason = error.localizedDescription
                if attempt == 0 {
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            guard token == userPlayBeganToken, !Task.isCancelled else { return 0 }
        }
        guard token == userPlayBeganToken, !Task.isCancelled else { return 0 }
        let fresh = fetched
            .map { $0.normalizedForLXPlayback() }
            .filter { !existing.contains($0.playbackKey) }
        let batch = Array(fresh.prefix(15))
        autoPlayRotation += 1
        guard !batch.isEmpty else {
            // dry 记账（fix194 推广全部续播路径）：
            // 预取空批静默；连续两批零新增暂停预取，
            // 暂停或队尾终局时 toast 一次明示原因，
            // 不再每 tick 重取、连弹提示。
            autoPlayDryBatches += 1
            let suspended = autoPlayDryBatches >= 2
            if suspended { autoPlayRefillExhausted = true }
            logAutoPlayDecision(seed: seed, platform: platform, source: fetchSource,
                                window: windowCount, fresh: 0, appended: 0)
            if (suspended || fromQueueEnd), !autoPlayDryToastShown {
                autoPlayDryToastShown = true
                if starMixID != nil {
                    FeedbackCenter.shared.show(
                        failureReason.map { "歌手漫游续拉取歌失败：\($0)" } ?? "歌手漫游暂时没有新的歌曲",
                        kind: .failure)
                } else if heartbeat != nil {
                    FeedbackCenter.shared.show(
                        failureReason.map { "心动续拉取歌失败：\($0)" } ?? "心动模式暂时没有新的歌曲",
                        kind: .failure)
                } else if let failureReason {
                    FeedbackCenter.shared.show("自动续播取歌失败：\(failureReason)", kind: .failure)
                } else {
                    FeedbackCenter.shared.show("自动续播没有找到新的相似歌曲", kind: .failure)
                }
            }
            return 0
        }
        appendAutoPlayBatch(batch)
        resetAutoPlayDryGuard()
        logAutoPlayDecision(seed: seed, platform: platform, source: fetchSource,
                            window: windowCount, fresh: fresh.count, appended: batch.count)
        return batch.count
    }

    /// 网易云续播取歌（fix194）：心动队列先以队尾
    /// 曲为种子走 intelligence 列表再生（官方心动
    /// 滚动语义），空/失败回退多子种子 simiSong；
    /// 普通队列多子种子轮换——种子池为生效序尾部
    /// 最近 5 首平台一致者、队尾优先，逐种子以
    /// offset 轮换窗累计新增至 10 首或种子耗尽。
    private func fetchNetEaseAutoPlayTracks(
        seed: Track, existing: Set<String>, token: Int,
        source: inout String, window: inout Int
    ) async throws -> [Track] {
        if heartbeatPlatform == .wy, let playlistID = heartbeatPlaylistID {
            source = "intelligence"
            var seedTrack: Track? = seed.id > 0 ? seed : nil
            if seedTrack == nil {
                seedTrack = await LXCatalogService.matchingTrack(seed, on: "wy")
            }
            if let seedTrack {
                let regenerated = (try? await LXCatalogService.intelligenceList(
                    track: seedTrack, playlistID: playlistID)) ?? []
                window = regenerated.count
                let regeneratedFresh = regenerated
                    .map { $0.normalizedForLXPlayback() }
                    .filter { !existing.contains($0.playbackKey) }
                if !regeneratedFresh.isEmpty {
                    return regenerated
                }
            }
            source = "intelligence+simiSong"
        } else {
            source = "simiSong"
        }
        let candidates = autoPlaySeedCandidates(platform: .wy)
        guard !candidates.isEmpty else { throw AutoPlayFetchError.noSeed }
        var collected: [Track] = []
        var collectedKeys = Set<String>()
        var lastError: Error?
        var anySuccess = false
        for candidate in candidates {
            var candidateID: Int? = candidate.id > 0 ? candidate.id : nil
            if candidateID == nil {
                candidateID = await LXCatalogService.matchingTrack(candidate, on: "wy")?.id
            }
            guard let candidateID else { continue }
            do {
                let windowTracks = try await LXCatalogService.similarSongs(
                    platform: .wy, id: candidateID, limit: 20,
                    offset: autoPlayRotation * 5)
                anySuccess = true
                window += windowTracks.count
                for track in windowTracks {
                    let normalized = track.normalizedForLXPlayback()
                    if !existing.contains(normalized.playbackKey),
                       collectedKeys.insert(normalized.playbackKey).inserted {
                        collected.append(track)
                    }
                }
            } catch {
                lastError = error
            }
            guard token == userPlayBeganToken, !Task.isCancelled else {
                throw CancellationError()
            }
            if collected.count >= 10 { break }
        }
        if !anySuccess, let lastError { throw lastError }
        return collected
    }

    /// 续播种子池（fix194）：生效序尾部最近 5 首
    /// 中平台一致者，队尾优先，playbackKey 去重。
    private func autoPlaySeedCandidates(platform: LXCatalogPlatform) -> [Track] {
        var candidates: [Track] = []
        var seen = Set<String>()
        for position in effectiveOrder.reversed().prefix(5) {
            let track = queue[position]
            guard Self.autoPlayPlatform(for: track) == platform else { continue }
            if seen.insert(track.playbackKey).inserted {
                candidates.append(track)
            }
        }
        return candidates
    }

    /// 续播判定诊断行（fix194）：每次取歌完成记
    /// 一行，模式/开关/心动/种子/窗口/新增全量
    /// 可对账（日志复盘不再靠排除法）。
    private func logAutoPlayDecision(
        seed: Track?, platform: LXCatalogPlatform?, source: String,
        window: Int, fresh: Int, appended: Int
    ) {
        let repeatText: String
        switch repeatMode {
        case .off: repeatText = "顺序"
        case .all: repeatText = "列表循环"
        case .one: repeatText = "单曲循环"
        }
        let seedText = seed.map { "\($0.name)#\($0.id)" } ?? "无"
        let platformText = platform?.rawValue ?? "无"
        let heartbeatText = heartbeatPlatform?.rawValue ?? "无"
        let starMixText = starMixRadioID ?? "无"
        DiagnosticLogStore.shared.append(
            level: .info, category: "自动续播",
            message: "续播判定",
            detail: "模式=\(repeatText) 随机=\(shuffleEnabled ? "开" : "关") 开关=\(autoPlayEnabled ? "开" : "关") 心动平台=\(heartbeatText) StarMix=\(starMixText) 种子平台=\(platformText) 种子=\(seedText) 来源=\(source) 窗口=\(window) 新增=\(fresh) 追加=\(appended) 轮换=\(autoPlayRotation)",
            runCategory: .playback, importance: .important)
    }

    private enum AutoPlayFetchError: LocalizedError {
        case noSeed
        var errorDescription: String? { "没有可用的相似歌曲种子" }
    }

    /// Appends an AutoPlay batch to the queue tail. Under
    /// shuffle the batch is internally shuffled; appended
    /// songs are ordinary queue entries (deletable, movable,
    /// covered by pre-resolve and cover prefetch).
    private func appendAutoPlayBatch(_ batch: [Track]) {
        guard !batch.isEmpty else { return }
        let base = queue.count
        queue.append(contentsOf: batch)
        var generator = SystemRandomNumberGenerator()
        effectiveOrder = PlaybackQueuePlan.appendedOrder(
            order: effectiveOrder, base: base, count: batch.count,
            shuffle: shuffleEnabled, using: &generator)
        pendingCycleOrder = nil
        persistState()
#if os(iOS)
        refreshLXPreResolves()
#endif
        DiagnosticLogStore.shared.append(
            level: .info, category: "自动续播",
            message: "已追加 \(batch.count) 首相似歌曲",
            detail: "队列共 \(queue.count) 首，继续播放。", runCategory: .playback)
    }

    /// The next shuffle cycle: a fresh permutation whose first
    /// entry is not the song that just finished the previous
    /// cycle (when the queue holds more than one entry).
    private func makeCycleOrder() -> [Int] {
        var generator = SystemRandomNumberGenerator()
        return PlaybackQueuePlan.cycleOrder(
            queueCount: queue.count, lastPlayed: effectiveOrder.last,
            using: &generator)
    }

    /// The pending cycle order, generated once and shared by
    /// next-track peeking (pre-resolve / cover prefetch) and the
    /// actual wrap, so preparation targets the real landing.
    private func pendingCycleOrderForPeek() -> [Int] {
        if let pendingCycleOrder { return pendingCycleOrder }
        let order = makeCycleOrder()
        pendingCycleOrder = order
        return order
    }

    private func consumeCycleOrder() -> [Int] {
        defer { pendingCycleOrder = nil }
        return pendingCycleOrder ?? makeCycleOrder()
    }

    private func handleItemEnded() {
        // 单曲循环过渡已重启同一条目：旧 playthrough 的
        // 曲末事件在 seek 落地前到达时忽略，避免二次重启。
        // 双 deck 采纳后主 deck 是新一圈的入场曲，其曲末
        // 是真实事件，不在此忽略。
        // A repeat-one overlap's outgoing deck ends on the
        // secondary channel (handled as a transition finish);
        // the primary's end event is always the live lap's.
        endHandledGeneration = resolveGeneration
        lastTrackEndedAt = Date()
        endWatchdogTask?.cancel()
        endWatchdogTask = nil
        var endDetailLines = ["歌曲：《\(currentTrack?.name ?? "-")》", "播放链：CodaChain"]
#if os(iOS)
        endDetailLines.append("应用状态：\(UIApplication.shared.applicationState == .background ? "后台" : "前台")")
        endDetailLines.append("下一首预备：\(preparedNextResolved != nil ? "已备好" : (preResolveTask != nil ? "预解析进行中" : "未预备"))")
#endif
        DiagnosticLogStore.shared.append(
            level: .info, category: "后台衔接",
            message: "曲末事件，开始衔接",
            detail: endDetailLines.joined(separator: "\n"), runCategory: .playback)
        scrobbleIfNeeded(completed: true)
        if sleepStopAtTrackEnd || sleepTimer.consumeEndOfCurrentTrack() {
            sleepStopAtTrackEnd = false
            progress = duration
            updateSystemLyric()
            pause()
            stopChain()
            endHandoffBackgroundTask(reason: "睡眠定时到点")
            notePlaybackStoppedForLifecycle()
        startBackgroundTail(reason: "睡眠定时到点")
            return
        }
        if repeatMode == .one, !isFMMode {
            resetListeningSession()
            if let track = currentTrack { beginListeningStart(track: track) }
            seek(to: 0)
            backendPlay()
            isPlaying = true
            // A fresh playthrough of the same generation: the end
            // watchdog must be allowed to guard its end too,
            // and the AutoMix transition may run again on
            // the next lap (review P1-3).
            endHandledGeneration = -1
            transitionBeganGeneration = -1
            return
        }
        advanceToNext(userInitiated: false)
    }

    // MARK: - AutoMix transition (Coda 0.1.7 AutoMix017)
    //
    // The transition machinery is Coda 0.1.7's, ported as
    // AutoMix017: the coordinator resolves and analyzes the
    // pair, the planner decides the seam, and the deck
    // transition controller drives both decks through the
    // overlap (faders, tempo bends, transition EQ, loudness
    // ride). Queue identity advances at the hand-over
    // midpoint, exactly where Coda swaps the current track.
    // This section is the service-side drive: per-tick
    // preparation, hand-over adoption, the single-deck
    // fallback, smart queue order, and the settings page's
    // audition/feedback entries.

    /// resolveGeneration whose transition already began, so
    /// the per-tick trigger fires once per track.
    @ObservationIgnored private var transitionBeganGeneration = -1
    /// Mix-pill watchdog anchors, captured when a
    /// transition begins. The pill must never outlive
    /// its transition: the position tick force-settles
    /// it (through `cancelTransition`) when the engine
    /// already finished, the current song left the
    /// transition's pair, playback ran past the seam
    /// window, or the percent stopped moving past the
    /// plan's own duration. This is the backstop behind
    /// the controller's hand-over-based completion —
    /// build-149 stranded the pill at 97% with the next
    /// song already playing normally.
    @ObservationIgnored private var pillWatchdogContext: PreparedAutoMix017Context?
    @ObservationIgnored private var pillWatchdogOutgoingKey: String?
    @ObservationIgnored private var pillWatchdogTargetKey: String?
    @ObservationIgnored private var pillWatchdogPlanDuration: TimeInterval = 0
    @ObservationIgnored private var pillWatchdogOutgoingWindowEnd: TimeInterval = 0
    @ObservationIgnored private var pillWatchdogIncomingWindowEnd: TimeInterval = 0
    @ObservationIgnored private var pillWatchdogBeganAt: Date?
    @ObservationIgnored private var pillWatchdogLastPercent: Int?
    /// When the displayed percent last changed, counted
    /// in playing time only (a pause or interruption
    /// freezes the percent legitimately and must not
    /// trip the watchdog on resume).
    @ObservationIgnored private var pillWatchdogPercentStaleSince: Date?
    /// The transition trigger consumed the sleep timer's
    /// end-of-track stop; the natural end must honour it.
    @ObservationIgnored private var sleepStopAtTrackEnd = false
    /// The current start is a single-deck AutoMix entry
    /// (fade in from the silence the fade-out left).
    @ObservationIgnored private var startTransitionEntry = false
    /// Repeat-one single-deck restart: the seek landing
    /// fades in instead of snapping the gain back.
    @ObservationIgnored private var seekFadeInPending = false
#if os(iOS)
    /// Outgoing deck's cache writer/lease, released when the
    /// hand-over completes (the deck fades out until then).
    @ObservationIgnored private var outgoingCacheWriter: CodaChainStreamingAudioCacheWriter?
    @ObservationIgnored private var outgoingCacheLease: CodaChainCacheLease?
#endif

    /// Whether a transition currently owns the chain gain
    /// (the fade self-heal must not fight the ramp).
    private var transitionOwnsGain: Bool {
        autoMixEngine.isTransitionActive || singleDeckFadeInFlight
    }

    /// Drops any prepared or running transition. A hand-over
    /// that already gave playback to the incoming song keeps
    /// it (the coordinator/engine retain that deck); the
    /// outgoing resources settle at completion.
    private func cancelTransition() {
        pendingSingleDeckFallback = nil
        if singleDeckFadeInFlight {
            singleDeckFadeInFlight = false
            backendGain = chainRestingGain
        }
        autoMixCoordinator.cancel()
        // Belt and braces: whatever path tore the transition
        // down, the mix pill must not outlive it.
        clearPillWatchdog()
        autoMixTransition.end()
    }

    /// Captures the running transition's identity and
    /// seam window for the pill watchdog.
    private func armPillWatchdog(
        context: PreparedAutoMix017Context,
        plan: AutoMixTransitionPlan
    ) {
        pillWatchdogContext = context
        pillWatchdogOutgoingKey = context.outgoingKey
        pillWatchdogTargetKey = context.incoming.playbackKey
        pillWatchdogPlanDuration = plan.duration
        pillWatchdogOutgoingWindowEnd = plan.outgoingStartTime
            + AutoMixTempoEnvelope.contentDuration(
                wallClockDuration: plan.duration,
                startRate: 1,
                endRate: plan.outgoingEndPlaybackRate)
        pillWatchdogIncomingWindowEnd = plan.incomingStartTime
            + AutoMixTempoEnvelope.contentDuration(
                wallClockDuration: plan.duration,
                startRate: plan.incomingStartPlaybackRate,
                endRate: 1)
        pillWatchdogBeganAt = Date()
        pillWatchdogLastPercent = autoMixTransition.percent
        pillWatchdogPercentStaleSince = nil
    }

    private func clearPillWatchdog() {
        pillWatchdogContext = nil
        pillWatchdogOutgoingKey = nil
        pillWatchdogTargetKey = nil
        pillWatchdogBeganAt = nil
        pillWatchdogLastPercent = nil
        pillWatchdogPercentStaleSince = nil
    }

    /// Pill watchdog, driven by the position tick. The
    /// controller now completes on the hand-over itself,
    /// so this only fires when a completion was dropped
    /// somewhere above it — but a stranded pill blocks
    /// the quality capsule, so the backstop is
    /// unconditional. Settling goes through
    /// `cancelTransition` (which retains the handed-off
    /// deck), plus the normal completion settle when
    /// the incoming song was already adopted, so the
    /// outgoing deck's cache resources never leak.
    private func updateAutoMixPillWatchdog(position: TimeInterval) {
        guard autoMixTransition.isActive else {
            if pillWatchdogBeganAt != nil { clearPillWatchdog() }
            return
        }
        guard let beganAt = pillWatchdogBeganAt else {
            // Pill active without anchors (a begin path
            // that skipped arming): anchor now so the
            // engine-inactive arm can still settle it.
            pillWatchdogBeganAt = Date()
            pillWatchdogLastPercent = autoMixTransition.percent
            return
        }
        let now = Date()
        // Percent-stale tracking in playing time only.
        if isPlaying, autoMixTransition.percent == pillWatchdogLastPercent {
            if pillWatchdogPercentStaleSince == nil {
                pillWatchdogPercentStaleSince = now
            }
        } else {
            pillWatchdogLastPercent = autoMixTransition.percent
            pillWatchdogPercentStaleSince = nil
        }
        guard isPlaying else { return }
        let elapsed = now.timeIntervalSince(beganAt)
        let stale = pillWatchdogPercentStaleSince
            .map { now.timeIntervalSince($0) } ?? 0
        let currentKey = currentTrack?.playbackKey
        var reason: String?
        if !autoMixEngine.isTransitionActive, elapsed > 1 {
            reason = "引擎过渡已结束但 pill 未清零"
        } else if let currentKey,
                  let targetKey = pillWatchdogTargetKey,
                  currentKey != targetKey,
                  currentKey != pillWatchdogOutgoingKey {
            reason = "当前曲已不是过渡目标曲"
        } else if let targetKey = pillWatchdogTargetKey,
                  currentKey == targetKey, stale >= 2,
                  position >= pillWatchdogIncomingWindowEnd + 1 {
            reason = "播放位置已越过过渡窗终点"
        } else if let outgoingKey = pillWatchdogOutgoingKey,
                  currentKey == outgoingKey, stale >= 2,
                  position >= pillWatchdogOutgoingWindowEnd + 1 {
            reason = "播放位置已越过过渡窗终点"
        } else if elapsed > pillWatchdogPlanDuration + 2, stale >= 2 {
            reason = "过渡超过计划时长未完成"
        } else if stale > pillWatchdogPlanDuration + 2 {
            reason = "percent 长时间未更新"
        }
        guard let reason else { return }
        let percent = autoMixTransition.percent ?? 0
        let adoptedContext = currentKey == pillWatchdogTargetKey
            ? pillWatchdogContext : nil
        DiagnosticLogStore.shared.append(
            level: .warning, category: "自动过渡",
            message: "AutoMix pill 看门狗清零：\(reason)",
            detail: [
                "percent \(percent)%",
                String(format: "计划时长 %.1f 秒，已持续 %.1f 秒，percent 停滞 %.1f 秒",
                       pillWatchdogPlanDuration, elapsed, stale),
                "目标曲《\(pillWatchdogContext?.incoming.name ?? "-")》，当前曲《\(currentTrack?.name ?? "-")》",
                String(format: "位置 %.1f 秒", position),
            ].joined(separator: "，"), runCategory: .playback)
        cancelTransition()
        if let adoptedContext {
            completeAutoMixHandoff(adoptedContext)
        }
    }

    /// Track-start warm-up: resolve + analyze the next seam
    /// immediately (disk cache makes repeats free), so the
    /// plan exists long before the seam window opens.
    private func warmUpAutoMixForCurrentTrack() {
        // fix222 item 9: seam warm-up resolves and
        // analyzes the incoming track — prefetch-class
        // work that waits for the settled order.
        guard orderSettled, isPlaying, let outgoing = currentTrack,
              let loaded = currentLoadedSource else { return }
        if sleepTimer.state == .endOfCurrentTrack { return }
        autoMixCoordinator.warmUp(
            isEnabled: autoMixEnabled,
            outgoing: outgoing,
            outgoingSource: AutoMix017PlaybackSource(
                url: loaded.url, format: loaded.format,
                bufferDuration: 8, headers: loaded.headers),
            outgoingSourceIsLocal: loaded.isLocal,
            outgoingDuration: duration,
            incoming: peekNextTrack()?.normalizedForLXPlayback(),
            configuration: AutoMix017Preferences.shared.configuration)
    }

    /// Per-tick AutoMix drive: configuration re-arm, the
    /// single-deck fallback trigger, LX gate scheduling, the
    /// resolver prefetch window, coordinator preparation,
    /// smart order, and the handoff preparation window.
    ///
    /// Heat fix H35: while the seam is far away
    /// (remaining > 35 s, no transition prepared or
    /// armed) the full drive runs at 1 Hz instead of
    /// 10 Hz — nothing it schedules is time-critical
    /// out there (the LX gate, prefetch window and
    /// coordinator all work to leads measured in tens
    /// of seconds), and the end watchdog arms at
    /// ≤3 s, well inside the unthrottled window. The
    /// normalized next/upcoming tracks are cached
    /// against the raw peeked identities, so the
    /// 10 Hz window near the seam stops rebuilding
    /// Track copies and dictionaries every tick.
    private func driveAutoMixPreparation(position: TimeInterval) {
        let remaining = remainingSeconds
        let seamIsNear = remaining <= 35
            || autoMixEngine.hasPreparedAutoMix
            || autoMixEngine.isTransitionActive
            || pendingSingleDeckFallback != nil
        if !seamIsNear {
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastAutoMixDriveAt >= 1 else { return }
            lastAutoMixDriveAt = now
        }
        let configuration = AutoMix017Preferences.shared.configuration
        if let last = lastAutoMixConfiguration, last != configuration {
            autoMixCoordinator.configurationDidChange()
        }
        lastAutoMixConfiguration = configuration
        executeSingleDeckFallbackIfDue(position: position)
        guard isPlaying, backendHasItem, let outgoing = currentTrack,
              let loaded = currentLoadedSource else { return }
        // End-of-track sleep armed: no seam; the natural end
        // stops (handleItemEnded consumes the stop).
        if sleepTimer.state == .endOfCurrentTrack {
            autoMixCoordinator.cancelPreparation()
            return
        }
        let peeked = normalizedPeek()
        // fix222 item 9: settle check runs before any
        // prefetch-class scheduling in this tick, and
        // the settle deadline (handoff lead + 15 s)
        // guarantees the order is settled before the
        // pre-resolve lead opens, so gating below can
        // never make the next resolve late.
        updateOrderSettle(remaining: remaining, configuration: configuration)
#if os(iOS)
        // fix249 面B⑤：coordinator 已规划同 incoming
        // （源已解析持有）时跳过 LX 预解析，不重复
        // 解析同一首；规划取消后下 tick 自动恢复。
        if let next = peeked.next, orderGateAllows(next),
           autoMixCoordinator.plannedIncomingKey != next.playbackKey {
            LXHostCoordinator.shared.schedulePreResolve(
                next: next,
                quality: SettingsManager.shared.effectiveAudioQuality,
                remaining: remaining, deckBAllowance: 12)
        }
        if CodaChainSourceResolver.shared.prefetchPermitted,
           !SettingsManager.shared.alwaysHighestQuality {
            // fix241-C ⑤：fair 档起预取窗只留下一首，
            // 下下首字节预取延迟到恢复。
            let windowUpcoming = powerTier.defersBeyondNextPrefetch
                ? Array(peeked.upcoming.prefix(1))
                : peeked.upcoming
            CodaChainSourceResolver.shared.updatePrefetchWindow(
                current: outgoing,
                upcoming: windowUpcoming,
                quality: SettingsManager.shared.effectiveAudioQuality,
                held: isBuffering)
        } else {
            CodaChainSourceResolver.shared.updatePrefetchWindow(
                current: nil, upcoming: [],
                quality: SettingsManager.shared.effectiveAudioQuality)
        }
#endif
        if orderSettled {
            autoMixCoordinator.prepareIfNeeded(
            isEnabled: autoMixEnabled,
            isPlaying: isPlaying,
            repeatsCurrentSong: repeatMode == .one && !isFMMode,
            isAlbumOrderContinuation: isAlbumSegue(),
            outgoing: outgoing,
            outgoingSource: AutoMix017PlaybackSource(
                url: loaded.url, format: loaded.format,
                bufferDuration: 8, headers: loaded.headers),
            outgoingSourceIsLocal: loaded.isLocal,
            outgoingDuration: duration,
            outgoingProgress: position,
            incoming: peeked.next,
            configuration: configuration)
        }
        schedulePreResolveIfNeeded(remaining: remaining)
        if remaining <= 3 {
            armEndWatchdog(remaining: remaining)
        }
        prefetchAutoPlayIfNeeded()
    }

    /// Normalized next + upcoming tracks for the
    /// AutoMix drive, cached (H35). The cache key is
    /// the raw peeked tracks' identities (id + source
    /// + songmid — everything normalization reads)
    /// plus the resolve generation and queue position,
    /// so any queue edit, mode flip or track change
    /// misses and rebuilds; a hit returns the same
    /// normalized copies the uncached path would build.
    private func normalizedPeek() -> (next: Track?, upcoming: [Track]) {
        let rawNext = peekNextTrack()
        let rawUpcoming = peekUpcomingTracks(limit: 8)
        func identity(of track: Track) -> String {
            // playbackKey covers platform, provider id, name
            // and artists; durationMS catches same-key edits.
            // (id+source+songmid alone missed metadata the
            // normalized copy carries, e.g. hash enrichment.)
            "\(track.playbackKey)|\(track.durationMS)"
        }
        let nextKey = rawNext.map(identity)
        let upcomingKeys = rawUpcoming.map(identity)
        if let cache = normalizedPeekCache,
           cache.generation == resolveGeneration,
           cache.currentIndex == currentIndex,
           cache.nextKey == nextKey,
           cache.upcomingKeys == upcomingKeys {
            return (cache.next, cache.upcoming)
        }
        let next = rawNext?.normalizedForLXPlayback()
        let upcoming = rawUpcoming.map { $0.normalizedForLXPlayback() }
        normalizedPeekCache = (
            generation: resolveGeneration,
            currentIndex: currentIndex,
            nextKey: nextKey,
            upcomingKeys: upcomingKeys,
            next: next,
            upcoming: upcoming)
        return (next, upcoming)
    }

    /// Item ⑤ execution: at the plan's seam point, fade the
    /// active deck out and advance at the plan's entry
    /// offset, so the incoming song still enters on its
    /// phrase point instead of 0 s.
    private func executeSingleDeckFallbackIfDue(position: TimeInterval) {
        guard let pending = pendingSingleDeckFallback,
              pending.generation == resolveGeneration, isPlaying,
              !singleDeckFadeInFlight else { return }
        let plan = pending.context.plan
        guard position >= plan.outgoingStartTime else { return }
        pendingSingleDeckFallback = nil
        if sleepTimer.consumeEndOfCurrentTrack() {
            sleepStopAtTrackEnd = true
            return
        }
        singleDeckFadeInFlight = true
        transitionBeganGeneration = resolveGeneration
        beginHandoffBackgroundTask(reason: "单 deck 淡出衔接")
        let fadeDuration = min(max(plan.duration, 0.8), max(remainingSeconds, 0.8))
        let generation = resolveGeneration
        let outgoingKey = pending.context.outgoingKey
        autoMixEngine.fadeOutActiveDeck(
            duration: fadeDuration, curve: plan.fadeCurve
        ) { [weak self] in
            guard let self else { return }
            self.singleDeckFadeInFlight = false
            guard generation == self.resolveGeneration, self.isPlaying,
                  self.currentTrack?.playbackKey == outgoingKey else { return }
            self.advanceToNext(userInitiated: false,
                               startOffset: plan.incomingStartTime)
        }
    }

    /// Hand-over midpoint: the incoming deck now carries
    /// playback. Queue identity, badge truth, listening
    /// session, lyrics and system surfaces adopt the incoming
    /// song; the outgoing deck's cache resources settle at
    /// completion.
    private func adoptAutoMixHandoff(_ context: PreparedAutoMix017Context) {
        let incoming = context.incoming
        // AutoMix 采纳绕过 startPlaying 切歌：卡住换源轮次
        // 在此清零，新曲不继承旧曲预算（复核 P1）。
        stallRecoveryRounds = 0
        stallHealthyAdvance = 0
        scrobbleIfNeeded(completed: true)
        advanceQueueIdentity(to: incoming)
        resolveGeneration += 1
        let generation = resolveGeneration
        endHandledGeneration = -1
        orderPickGeneration = -1
        resetOrderSettle(manual: false)
        currentStartWasAutoAdvance = true
        handoffAwaitingFirstAudio = true
        lastTrackEndedAt = Date()

        let loaded: LoadedSource
#if os(iOS)
        let resolved = incomingResolvedSources.removeValue(
            forKey: ObjectIdentifier(context.source))
        if let resolved {
            loaded = LoadedSource(resolved: resolved)
            outgoingCacheWriter = activeCacheWriter
            outgoingCacheLease = currentCacheLease
            activeCacheWriter = standbyCacheWriter
            standbyCacheWriter = nil
            currentResolvedSource = resolved
            servingSourceID = resolved.sourceID
            currentCacheLease = resolved.cacheLease
        } else {
            loaded = LoadedSource(
                url: context.source.source.url,
                headers: context.source.source.headers,
                quality: nil,
                qualityToken: context.source.servedQuality,
                bitrate: nil,
                format: context.source.source.format,
                sourceLabel: servedSourceLabel ?? "音源",
                platformCode: incoming.source ?? "wy",
                isLocal: context.source.isLocal,
                isTrial: false)
        }
#else
        loaded = LoadedSource(
            url: context.source.source.url,
            headers: context.source.source.headers,
            quality: nil,
            qualityToken: context.source.servedQuality,
            bitrate: nil,
            format: context.source.source.format,
            sourceLabel: servedSourceLabel ?? "音源",
            platformCode: incoming.source ?? "wy",
            isLocal: context.source.isLocal,
            isTrial: false)
#endif
        currentLoadedSource = loaded
        currentResolvedURL = loaded.url
        duration = autoMixEngine.playbackDuration(
            referenceDuration: incoming.duration) ?? incoming.duration
        // fix227-C ⑦ AutoMix 接缝交接即时重锚：外推
        // 时钟落到入站曲实测位置，不带出站曲锚点跨缝
        // 外推（周期采样的硬重锚只作兜底）。
        reanchorTimelineClock(to: backendPosition, rate: timelineEffectiveRate)
        qualitySelectionTier = currentQuality
        requestedQualityTier = SettingsManager.shared.effectiveAudioQuality
        clearServedQuality(for: incoming)
        highlightedLyricID = nil
        lastSystemLyricText = nil
        resolvedNeteaseLyricID = nil
        resetListeningSession()
        beginListeningStart(track: incoming)
        recordRecentTrack(incoming)
        lyricSeekTarget = nil
        lyricsRequestID = UUID()
        lyricSeekRevision &+= 1
#if os(iOS)
        NowPlayingManager.shared.updateCurrentLyric(nil)
        lyricsLiveActivityController.stop()
        lyricsNotificationController.stop()
#endif
        publishLoadedSource(loaded, track: incoming, generation: generation,
                            basis: "自动过渡入场")
        NowPlayingManager.shared.updateMetadata(for: incoming, duration: duration)
        reanchorSystemSurfaces(landed: livePlaybackTime)
        persistState()
        persistPosition(progress)
        beginLyricsLoad(track: incoming, generation: generation)
        handoffFirstAudioReached()
        scheduleTrackChangePreResolves(generation: generation)
        DiagnosticLogStore.shared.append(
            level: .info, category: "自动过渡",
            message: "过渡中点已采纳入场曲：《\(incoming.name)》",
            detail: String(format: "入场点 %.1f 秒，过渡时长 %.1f 秒", context.plan.incomingStartTime, context.plan.duration), runCategory: .playback)
    }

    /// Hand-over completion: release the outgoing deck's
    /// cache resources and warm the next seam.
    private func completeAutoMixHandoff(_ context: PreparedAutoMix017Context) {
#if os(iOS)
        outgoingCacheWriter?.cancel()
        outgoingCacheWriter = nil
        if let lease = outgoingCacheLease {
            outgoingCacheLease = nil
            Task { await lease.release() }
        }
#endif
        warmUpAutoMixForCurrentTrack()
        updateHandoffPreparation(position: livePlaybackTime)
    }

    /// Advances queue identity to a track the chain has
    /// already started (AutoMix hand-over): FM upcoming,
    /// play-next consumption, effective successor, or the
    /// repeat-all wrap.
    private func advanceQueueIdentity(to incoming: Track) {
        if isFMMode {
            if fmUpcoming.first?.playbackKey == incoming.playbackKey {
                fmUpcoming.removeFirst()
            }
            currentTrack = incoming
            Task { await refillFMUpcomingIfNeeded() }
            return
        }
        guard !effectiveOrder.isEmpty, currentIndex >= 0 else {
            currentTrack = incoming
            return
        }
        let nextPosition = currentIndex + 1
        if nextPosition < effectiveOrder.count,
           queue[effectiveOrder[nextPosition]].playbackKey == incoming.playbackKey {
            currentIndex = nextPosition
        } else if repeatMode == .all {
            effectiveOrder = consumeCycleOrder()
            currentIndex = 0
        } else if let position = effectiveOrder.firstIndex(where: {
            queue[$0].playbackKey == incoming.playbackKey
        }) {
            currentIndex = position
        }
        if effectiveOrder.indices.contains(currentIndex) {
            playNextIndices.removeAll { $0 == effectiveOrder[currentIndex] }
        }
        currentTrack = incoming
    }

    /// Starts the lyric load (with its two empty-result
    /// retries) for a track start or hand-over adoption.
    private func beginLyricsLoad(track: Track, generation: Int) {
        lyricsTask?.cancel()
        lyricsTask = Task { [weak self] in
            guard let self else { return }
            await self.loadLyrics(for: track, generation: generation)
            // A lyric lookup that came back empty is often just a failed request: try again twice more.
            for delay in [2_500_000_000, 6_000_000_000] as [UInt64] {
                guard !Task.isCancelled, generation == self.resolveGeneration,
                      self.lyricsStore.lyrics.isEmpty, self.lyricsStore.plainText == nil else { return }
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled, generation == self.resolveGeneration else { return }
                await self.loadLyrics(for: track, generation: generation)
            }
        }
    }

    // MARK: Audition & feedback (settings page)

    /// Jumps to just before the armed seam so the listener
    /// can hear the hand-over (the coordinator keeps the
    /// plan and re-arms deck preparation after the seek).
    func auditionNextSeam() {
        guard autoMixEnabled else {
            FeedbackCenter.shared.show("自动过渡未开启", kind: .info)
            return
        }
        guard isPlaying, currentTrack != nil, peekNextTrack() != nil else {
            FeedbackCenter.shared.show("当前没有可试听的过渡", kind: .info)
            return
        }
        guard autoMixCoordinator.lastSeam != nil else {
            FeedbackCenter.shared.show("下一过渡尚未规划完成，稍后再试", kind: .info)
            return
        }
        autoMixCoordinator.auditionNextSeam()
        FeedbackCenter.shared.show("已跳到过渡前，约 6 秒后听到衔接", kind: .success)
    }

    /// Records the listener's verdict on the last seam into
    /// the feedback corpus (the coordinator folds it into
    /// the learning bias).
    func markLastSeam(verdict: AutoMix017Feedback.Verdict) {
        guard autoMixCoordinator.lastSeam != nil else {
            FeedbackCenter.shared.show("还没有可标记的过渡", kind: .info)
            return
        }
        autoMixCoordinator.markLastSeam(verdict: verdict)
        FeedbackCenter.shared.show(
            verdict == .good ? "已记录：上一过渡好" : "已记录：上一过渡不好",
            kind: .success)
    }

    // MARK: Smart queue order (item ⑨)

    // MARK: Order settle (fix222 items 9/10)

    /// Whether prefetch-class work for `track` (a
    /// normalized upcoming track) may start: the order
    /// is settled, or the track is the manual target.
    private func orderGateAllows(_ track: Track) -> Bool {
        orderSettled || track.playbackKey == manualExemptNextKey
    }

    /// Cover-prefetch gate for NowPlayingManager: the
    /// natural next track's cover waits for the settled
    /// order unless it is the manual target.
    var nextTrackPrefetchSettled: Bool {
        guard let next = peekNextTrack() else { return true }
        return orderGateAllows(next.normalizedForLXPlayback())
    }

    /// Power-constraint deferral state (fix222,
    /// unified source fix227-B): non-essential
    /// analysis and beyond-next prefetch wait while
    /// the unified constraint holds — Low Power Mode,
    /// a serious-or-worse thermal state, or the
    /// in-app power-saving switch
    /// (`PowerConstraintPolicy`, shared with the
    /// render-surface degradation table). Cached
    /// analyses and
    /// the imminent seam's head/tail analysis are
    /// never deferred, and the settle deadline still
    /// bounds every deferral, so playback is never
    /// affected.
    private var powerConstrained: Bool {
        PowerConstraintPolicy.isConstrainedNow
    }

    /// fix241-C ⑤ 热降载分档（与 powerConstrained
    /// 同源三输入：低电量、热状态、应用内省电
    /// 开关，统一走 PowerConstraintPolicy）：fair
    /// 档即延迟非必要分析与下下首预取、加宽 LA
    /// 合并窗，serious/critical 逐级加强。
    private var powerTier: PowerConstraintPolicy.Tier {
        PowerConstraintPolicy.tierNow
    }

    /// 上次已记日志的分档（fix241-C ⑦）：分档变化
    /// 才记一行，日志可回答「当时 thermal 几档、
    /// 降载动没动」。
    @ObservationIgnored private var lastLoggedPowerTier:
        PowerConstraintPolicy.Tier?

    private func logPowerTierIfChanged(reason: String) {
        let tier = powerTier
        guard tier != lastLoggedPowerTier else { return }
        let previous = lastLoggedPowerTier
        lastLoggedPowerTier = tier
        let info = ProcessInfo.processInfo
        DiagnosticLogStore.shared.append(
            level: tier >= .constrained ? .warning : .info,
            category: "热降载",
            message: "热状态分档 \(previous?.logName ?? "-") → \(tier.logName)（\(reason)）",
            detail: "thermal=\(PowerConstraintPolicy.thermalLogName(info.thermalState)) 低电量=\(info.isLowPowerModeEnabled ? "开" : "关") 应用内省电=\(PowerConstraintPolicy.appPowerSavingEnabled ? "开" : "关")；动作：分析延迟=\(tier.defersNonEssentialAnalysis ? "是" : "否") 下下首预取延迟=\(tier.defersBeyondNextPrefetch ? "是" : "否") LA合并窗=\(tier.liveActivityCoalesceWindow)s JS空闲下限=\(Int(tier.idleJSTimerFloorMilliseconds))ms 自动网络整轮暂停=\(tier.pausesAutomaticNetworkRounds ? "是" : "否")",
            runCategory: .energy)
    }

    private func registerPowerStateObservers() {
        guard powerStateObservers.isEmpty else { return }
        // fix241-C ⑦：冷启动记一行初始热状态分档，
        // 降载链从日志可见（此前热/低电量零日志行）。
        logPowerTierIfChanged(reason: "启动采样")
        let center = NotificationCenter.default
        for name in [
            Notification.Name.NSProcessInfoPowerStateDidChange,
            ProcessInfo.thermalStateDidChangeNotification,
        ] {
            powerStateObservers.append(center.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handlePowerStateChange()
                }
            })
        }
        // 应用内省电开关翻转同样走恢复路径：开关
        // 落盘触发 UserDefaults 变更通知，只在开
        // 关值真翻转时处理（无关 defaults 写入不
        // 惊动补跑）；关→开时 handlePowerStateChange
        // 的受限守卫直接返回，延迟在下一次门控读
        // 实时状态时自然生效。
        lastKnownAppPowerSaving =
            PowerConstraintPolicy.appPowerSavingEnabled
        powerStateObservers.append(center.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let current =
                    PowerConstraintPolicy.appPowerSavingEnabled
                guard current != self.lastKnownAppPowerSaving
                else { return }
                self.lastKnownAppPowerSaving = current
                self.handlePowerStateChange()
            }
        })
    }

    /// Power state recovered: re-run a deferred pick
    /// while the order is still unsettled; past the
    /// settle deadline, catch the seam analyses up and
    /// resume the full prefetch window.
    private func handlePowerStateChange() {
        // fix241-C ⑤⑦：分档变化先记日志；fair 档起
        // 即降载（分析/预取延迟在各门控读实时分档
        // 生效），只有恢复到 normal 才补跑被延迟的
        // pick 与预取（fair 仍延迟，不提前补跑）。
        logPowerTierIfChanged(reason: "状态变化")
        guard powerTier == .normal else { return }
        let wasDeferred = pickDeferredByPower
        pickDeferredByPower = false
#if os(iOS)
        CodaChainSourceResolver.shared.notePowerRecovered()
#endif
        guard isPlaying else { return }
        if wasDeferred, !orderSettled {
            orderPickGeneration = -1
            startOrderPickDecision(
                configuration: AutoMix017Preferences.shared.configuration)
        } else if wasDeferred {
            warmUpAutoMixForCurrentTrack()
        }
        refreshLXPreResolvesIfAvailable()
    }

    private func refreshLXPreResolvesIfAvailable() {
#if os(iOS)
        refreshLXPreResolves()
#endif
    }

    private func manualExemptKeys() -> Set<String> {
        manualExemptNextKey.map { [$0] } ?? []
    }

    private func refreshManualExemptNextKey() {
        manualExemptNextKey = playNextIndices.first.map {
            queue[$0].normalizedForLXPlayback().playbackKey
        }
    }

    /// A new track starts: the order is unsettled until
    /// this track's pick decides (or the deadline
    /// settles it). Manual starts decide from cached
    /// analyses only, so a tap never waits on analysis.
    private func resetOrderSettle(manual: Bool) {
        orderSettleDebounceTask?.cancel()
        orderSettleDebounceTask = nil
        orderSettled = false
        currentStartWasManual = manual
        refreshManualExemptNextKey()
#if os(iOS)
        CodaChainSourceResolver.shared.setPrefetchOrderSettled(
            false, manualExemptKeys: manualExemptKeys())
        // fix222 lifecycle audit: pre-resolves for
        // tracks this start displaced are cancelled
        // instead of running to their deadline for a
        // seam that will not happen; the current and
        // next tracks keep theirs.
        let quality = SettingsManager.shared.effectiveAudioQuality
        var keep: [(track: Track, quality: AudioQuality)] = []
        if let current = currentTrack {
            keep.append((current.normalizedForLXPlayback(), quality))
        }
        if let next = peekNextTrack() {
            keep.append((next.normalizedForLXPlayback(), quality))
        }
        LXHostCoordinator.shared.cancelStalePreResolves(keeping: keep)
#endif
    }

    /// The remaining-time lead the settle deadline is
    /// measured against: the same handoff lead the LX
    /// pre-resolve starts at, so settling at lead + 15
    /// always precedes the pre-resolve window.
    private func settleLeadSeconds(
        configuration: AutoMix017Configuration
    ) -> TimeInterval {
#if os(iOS)
        return AutoMixHandoffBudget.leadSeconds(
            prepareWindow: configuration.preloadLeadTime,
            resolveBudget: AutoMixHandoffBudget.resolveBudget(
                samples: resolveDurationSamples),
            analysisBudget: AutoMixHandoffBudget.analysisBudget,
            deckBAllowance: 12, tailAllowance: 5)
#else
        return max(configuration.preloadLeadTime, 75)
#endif
    }

    /// Per-tick settle drive: enforce the deadline,
    /// then start the one pick decision for this track.
    private func updateOrderSettle(
        remaining: TimeInterval,
        configuration: AutoMix017Configuration
    ) {
        guard !orderSettled else { return }
        if remaining <= settleLeadSeconds(configuration: configuration) + 15 {
            settleOrderNow(reason: "定稿时限")
            return
        }
        guard orderPickGeneration != resolveGeneration else { return }
        startOrderPickDecision(configuration: configuration)
    }

    /// The one pick decision per outgoing track
    /// (fix222 item 10). Scoring reads disk-cached
    /// candidate analyses only — candidate analysis
    /// warming moved behind the settled signal
    /// (fix222 item 11), so the decision lands in
    /// seconds instead of after up to eight sequential
    /// candidate analyses, and losers are never
    /// analyzed for a seam they will not play.
    private func startOrderPickDecision(
        configuration: AutoMix017Configuration
    ) {
        // A seam still finishing from the previous
        // track defers the decision to the next tick
        // (the settle deadline bounds the wait); it
        // must not settle the order by default.
        guard !autoMixCoordinator.isEngaged else { return }
        guard autoMixEnabled, configuration.orderEnabled,
              configuration.mode == .smart,
              isPlaying, !isFMMode, !shuffleEnabled, repeatMode != .one,
              let outgoing = currentTrack,
              let loaded = currentLoadedSource else {
            settleOrderNow(reason: "无智能重排")
            return
        }
        let candidates = peekUpcomingTracks(limit: 8).filter { track in
            guard let queueIndex = queue.firstIndex(where: {
                $0.playbackKey == track.playbackKey
            }) else { return false }
            return !playNextIndices.contains(queueIndex)
        }
        // Too few candidates yet (autoplay may still
        // append): defer; the deadline settles.
        guard candidates.count > 1 else { return }
        orderPickGeneration = resolveGeneration
        let generation = resolveGeneration
        let manual = currentStartWasManual
        orderWarmTask?.cancel()
        TaskLifecycleLedger.shared.begin("orderPick")
        orderWarmTask = Task { @MainActor [weak self] in
            defer { TaskLifecycleLedger.shared.end("orderPick") }
            guard let self else { return }
            let outgoingAnalysis: AutoMix017TrackAnalysis?
            if manual {
                // Manual start: cached analyses only, so
                // the tap's next-track preparation never
                // waits on a decode. A miss settles with
                // the listed order for this track.
                outgoingAnalysis = await AutoMix017AnalysisDiskStore.shared
                    .loadAnalysis(forTrackKey: outgoing.playbackKey)
            } else if self.powerTier.defersNonEssentialAnalysis {
                // fix222 power deferral（fix241-C ⑤ 扩到
                // fair 档）：smart-order
                // analysis is non-essential — cached
                // analyses still score, but a fresh
                // decode waits for power recovery. The
                // order stays unsettled (the settle
                // deadline still bounds it) and recovery
                // re-runs this decision.
                outgoingAnalysis = await AutoMix017AnalysisDiskStore.shared
                    .loadAnalysis(forTrackKey: outgoing.playbackKey)
                if outgoingAnalysis == nil {
                    guard generation == self.resolveGeneration else { return }
                    self.pickDeferredByPower = true
                    BatteryUsageStore.shared.recordAnalysisDeferred(
                        lowPower: ProcessInfo.processInfo
                            .isLowPowerModeEnabled)
                    return
                }
            } else {
                let source = AutoMix017PlaybackSource(
                    url: loaded.url, format: loaded.format,
                    bufferDuration: 8, headers: loaded.headers)
                outgoingAnalysis = await self.autoMixCoordinator.analysis(
                    for: outgoing, source: source, isLocal: loaded.isLocal,
                    duration: self.duration, level: self.servedQuality ?? "")
            }
            guard generation == self.resolveGeneration,
                  !self.orderSettled else { return }
            guard let outgoingAnalysis else {
                self.settleOrderNow(reason: "无当前曲分析")
                return
            }
            let winnerKey = await self.autoMixCoordinator.pickNextTrack(
                outgoing: outgoing, outgoingAnalysis: outgoingAnalysis,
                candidates: candidates, configuration: configuration)
            guard generation == self.resolveGeneration,
                  !self.orderSettled else { return }
            if let winnerKey,
               winnerKey != candidates.first?.playbackKey {
                self.commitOrderPick(winnerKey: winnerKey)
            }
            if manual {
                self.settleOrderNow(reason: "手动切歌定稿")
            } else {
                self.scheduleOrderSettleDebounce(generation: generation)
            }
        }
    }

    /// fix202's 2 s debounce, promoted to the settle
    /// definition: the pick has decided and no new
    /// pick or manual reorder lands inside the window.
    private func scheduleOrderSettleDebounce(generation: Int) {
        orderSettleDebounceTask?.cancel()
        orderSettleDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled,
                  generation == self.resolveGeneration,
                  !self.orderSettled else { return }
            self.settleOrderNow(reason: "重排防抖定稿")
        }
    }

    /// Releases every gated prefetch for the settled
    /// order: the audio window, LX pre-resolve, the
    /// next-track pre-resolve (next drive tick), the
    /// cover prefetch and the AutoMix warm-up, whose
    /// pair analysis is the settled candidate's
    /// analysis (fix222 item 11).
    private func settleOrderNow(reason: String) {
        guard !orderSettled else { return }
        orderSettled = true
        orderSettleDebounceTask?.cancel()
        orderSettleDebounceTask = nil
        orderWarmTask?.cancel()
        orderWarmTask = nil
        DiagnosticLogStore.shared.append(
            level: .info, category: "自动过渡",
            message: "播放顺序定稿（\(reason)），预取放行",
            detail: "下一首：\(peekNextTrack()?.name ?? "-")",
            runCategory: .playback)
#if os(iOS)
        CodaChainSourceResolver.shared.setPrefetchOrderSettled(
            true, manualExemptKeys: manualExemptKeys())
        NowPlayingManager.shared.noteOrderSettled()
        refreshLXPreResolves()
#endif
        warmUpAutoMixForCurrentTrack()
    }

    /// A manual queue reorder (fix222 item 10
    /// exception): re-arms one pick, resets the settle
    /// gate, and exempts the play-next target so its
    /// preparation starts immediately.
    private func noteManualQueueReorder() {
        albumOrderBrokenByReorder = true
        autoMixCoordinator.noteManualReorder()
        refreshManualExemptNextKey()
        orderPickGeneration = -1
        orderSettleDebounceTask?.cancel()
        orderSettleDebounceTask = nil
        orderSettled = false
#if os(iOS)
        CodaChainSourceResolver.shared.setPrefetchOrderSettled(
            false, manualExemptKeys: manualExemptKeys())
#endif
        if !isPlaying {
            settleOrderNow(reason: "暂停手动重排")
        }
    }

    /// Moves the winning candidate to the first movable
    /// upcoming slot (after the play-next block).
    private func commitOrderPick(winnerKey: String) {
        guard currentIndex >= 0, currentIndex + 1 < effectiveOrder.count else { return }
        var target = currentIndex + 1
        while target < effectiveOrder.count,
              playNextIndices.contains(effectiveOrder[target]) {
            target += 1
        }
        guard target < effectiveOrder.count,
              let winnerPosition = effectiveOrder.firstIndex(where: {
                  queue[$0].playbackKey == winnerKey
              }),
              winnerPosition > target else { return }
        let winnerIndex = effectiveOrder.remove(at: winnerPosition)
        effectiveOrder.insert(winnerIndex, at: target)
        pendingCycleOrder = nil
        albumOrderBrokenByReorder = true
        BatteryUsageStore.shared.noteOrderPick()
        persistState()
        DiagnosticLogStore.shared.append(
            level: .info, category: "自动过渡",
            message: "智能顺序已调整下一首：《\(queue[winnerIndex].name)》",
            detail: "按与当前曲的过渡兼容度排序（play-next 块不受影响）", runCategory: .playback)
        // fix202: the next track just changed — cancel any
        // in-flight cover prefetch for the displaced track
        // and re-schedule against the new one (debounced
        // inside NowPlayingManager), instead of paying a
        // full cover synthesis for a track that will not
        // play next.
        NowPlayingManager.shared.noteNextTrackOrderChanged()
    }

    // MARK: Album-order detection

    /// fix231: album-order no-transition applies only when
    /// the queue itself came from playing a whole album
    /// (`source == .album`) in its own order. Ordinary
    /// playlists — liked songs included — search and
    /// recommendation queues always transition, even when
    /// consecutive tracks happen to be same-album neighbours
    /// by track number; the old same-album fallback below
    /// misjudged exactly those queues. Shuffle, a manual
    /// drag reorder or a smart-order pick also restore
    /// transitions for the rest of the queue.
    private func isAlbumSegue() -> Bool {
        guard case .album = source, !albumOrderBrokenByReorder,
              !shuffleEnabled, !isFMMode, repeatMode != .one,
              let outgoing = currentTrack,
              let incoming = peekNextTrack() else { return false }
        let landingPosition = currentIndex + 1 < effectiveOrder.count
            ? currentIndex + 1 : 0
        guard effectiveOrder.indices.contains(landingPosition) else { return false }
        // playNextIndices holds queue indices, not order
        // positions.
        if playNextIndices.contains(effectiveOrder[landingPosition]) { return false }
        return trackNumbersAdjacent(outgoing: outgoing, incoming: incoming)
    }

    private func trackNumbersAdjacent(outgoing: Track, incoming: Track) -> Bool {
        guard outgoing.trackNo > 0, incoming.trackNo > 0 else {
            // No track numbers: the caller already proved
            // the queue is a whole-album play, so queue
            // order itself is the album order.
            return true
        }
        let sameDisc = (outgoing.disc ?? "") == (incoming.disc ?? "")
        if sameDisc { return incoming.trackNo == outgoing.trackNo + 1 }
        // Disc change: first track of a later disc.
        return incoming.trackNo == 1 && outgoing.trackNo > 1
    }

    // MARK: - Background handoff machinery

    /// The track a natural advance would start, without
    /// mutating playback state. Mirrors `advanceToNext`:
    /// FM upcoming, repeat-one replay, effective successor,
    /// repeat-all wrap (reshuffled cycle under shuffle).
    private func peekNextTrack() -> Track? {
        if isFMMode { return fmUpcoming.first }
        guard !effectiveOrder.isEmpty, currentIndex >= 0 else { return nil }
        if repeatMode == .one { return queue[effectiveOrder[currentIndex]] }
        let nextPosition = currentIndex + 1
        if nextPosition < effectiveOrder.count {
            return queue[effectiveOrder[nextPosition]]
        }
        guard repeatMode == .all else { return nil }
        if shuffleEnabled {
            return pendingCycleOrderForPeek().first.map { queue[$0] }
        }
        return queue[effectiveOrder[0]]
    }

    /// Natural-advance target for cover prefetch and other
    /// next-track preparation outside the service.
    var naturalNextTrack: Track? { peekNextTrack() }

    /// The next `limit` tracks a natural advance would start,
    /// in order, without mutating playback state. Repeat-one
    /// has no next (the current song replays), so pre-resolve
    /// windows stay empty under it.
    private func peekUpcomingTracks(limit: Int) -> [Track] {
        if repeatMode == .one, !isFMMode { return [] }
        if isFMMode { return Array(fmUpcoming.prefix(limit)) }
        guard !effectiveOrder.isEmpty, currentIndex >= 0, limit > 0 else { return [] }
        let currentQueueIndex = effectiveOrder[currentIndex]
        var result: [Track] = []
        var cycle = effectiveOrder
        var position = currentIndex + 1
        while result.count < limit {
            if position >= cycle.count {
                guard repeatMode == .all else { break }
                cycle = shuffleEnabled ? pendingCycleOrderForPeek() : effectiveOrder
                position = 0
                if cycle.isEmpty { break }
            }
            let queueIndex = cycle[position]
            if queueIndex == currentQueueIndex { break }
            result.append(queue[queueIndex])
            position += 1
        }
        return result
    }

#if os(iOS)
    /// Warms the next tracks' direct links: the LX readiness
    /// gate schedules the incoming resolve inside its lead,
    /// and the resolver's prefetch window downloads the
    /// following bytes. Runs on playback start and on every
    /// queue mutation. limitOverride serves the track-change
    /// slices (#138 P8): first slice warms only the next
    /// track, second slice adds the one after; nil follows
    /// the foreground/background rule (background warms the
    /// next track only).
    private func refreshLXPreResolves(limitOverride: Int? = nil) {
        // fix241-C ②：冷启动未起播且未进入相关面时
        // 不起 LX 宿主/预解析/预取窗；首次起播落地
        // （scheduleTrackChangePreResolves）与进入
        // 队列面都会补刷，不丢预备。
        guard didStartPlaybackThisProcess
            || playbackSurfaceEntered else { return }
        LXHostCoordinator.shared.warmUp()
        // fix241-C ⑤：fair 档起下下首预解析/预取延迟，
        // 只暖下一首保衔接。
        let tierLimit = powerTier.defersBeyondNextPrefetch ? 1 : 2
        let limit = min(
            limitOverride ?? (isInBackground ? 1 : 2), tierLimit)
        let upcoming = peekUpcomingTracks(limit: limit)
            .map { $0.normalizedForLXPlayback() }
        let quality = SettingsManager.shared.effectiveAudioQuality
        let meteredTightened = CodaChainSourceResolver.shared.meteredNow
            && PowerConstraintPolicy.isConstrainedNow
            && remainingSeconds > 18
        if !meteredTightened, let next = upcoming.first, orderGateAllows(next) {
            LXHostCoordinator.shared.schedulePreResolve(
                next: next, quality: quality,
                remaining: remainingSeconds, deckBAllowance: 12)
        }
        // Coda `updatePrefetch` gate: the window runs only
        // while playing, on a permitted network, and not under
        // 总是最高 (the cache target tier is then undecided);
        // otherwise the window is cancelled, not held.
        if isPlaying, CodaChainSourceResolver.shared.prefetchPermitted,
           !SettingsManager.shared.alwaysHighestQuality {
            CodaChainSourceResolver.shared.updatePrefetchWindow(
                current: currentTrack, upcoming: upcoming,
                quality: quality, held: isBuffering)
        } else {
            CodaChainSourceResolver.shared.updatePrefetchWindow(
                current: nil, upcoming: [], quality: quality)
        }
    }

    /// 切歌后 LX 预解析分片（#138 P8）：出声后第一
    /// 片只暖下一首（手动跳歌与曲末衔接都先受益），
    /// 第二片再补下下首。后台口径不变：后台只预解
    /// 析下一首且立即执行，保曲末衔接预备窗。分片
    /// 以 generation 守卫，快速连切时旧片不执行。
    private func scheduleTrackChangePreResolves(generation: Int) {
        trackChangeSliceTask?.cancel()
        guard !isInBackground else {
            refreshLXPreResolves()
            return
        }
        TaskLifecycleLedger.shared.begin("trackChangeSlice")
        trackChangeSliceTask = Task(priority: .utility) { [weak self] in
            defer { TaskLifecycleLedger.shared.end("trackChangeSlice") }
            try? await Task.sleep(for: TrackChangeSlice.preResolveNext)
            guard !Task.isCancelled, let self,
                  generation == self.resolveGeneration else { return }
            self.refreshLXPreResolves(limitOverride: 1)
            try? await Task.sleep(for: TrackChangeSlice.preResolveSecond)
            guard !Task.isCancelled,
                  generation == self.resolveGeneration else { return }
            self.refreshLXPreResolves(limitOverride: 2)
        }
    }
#endif

    /// Mid-playback stall watchdog (#125): a position frozen for
    /// ≥8 s while playing (not seeking/scrubbing, not within 2 s
    /// of the end) means the current direct link died or the CDN
    /// stalled. Recovery reuses the chain failure path (report
    /// the stream failed, re-resolve, resume at the frozen
    /// position, ≤4 rounds then skip/stop with reason).
    /// Suppressed for 20 s after each trigger so the re-resolve
    /// gets room to land; a successful re-load clears the
    /// suppression (fix165). Start-of-track freezes (anchor and
    /// position both <2 s, buffering) decide in 4 s, and an
    /// unknown duration no longer disarms the watchdog.
    fileprivate func updateStallRecovery(position: TimeInterval) {
        let now = Date()
        guard isPlaying, backendHasItem, let track = currentTrack,
              lyricSeekTarget == nil, !isRestoringSeek, !isScrubbing,
              position.isFinite, duration <= 0 || position < duration - 2 else {
            stallAnchorWall = nil
            stallAnchorPosition = position
            return
        }
        // 墙钟锚点（Coda 借鉴 #2）：无锚点、位置倒退
        // （外部 seek 已被上方守卫排除，此为兜底）或
        // 位置推进达到期望的 50% 时重锚；否则墙钟
        // 累计满 8 秒即判定卡住。倍速参与期望换算，
        // 0.5× 慢放不误判。
        guard let anchorWall = stallAnchorWall else {
            stallAnchorWall = now
            stallAnchorPosition = position
            return
        }
        let wallDelta = now.timeIntervalSince(anchorWall)
        let advanced = position - stallAnchorPosition
        let expected = wallDelta * Double(max(playbackRate, 0.5))
        // A small backward jitter (deck re-reporting around a
        // frozen sample) is still a freeze; only a real seek
        // (>2 s back, already guarded above) re-anchors.
        if advanced < -2 || advanced >= expected * 0.5 {
            // 健康推进累计满 15 秒：卡住换源轮次清零
            // （复核 M2/N1；位置倒退视为新语境，累计归零）。
            if advanced > 0 {
                stallHealthyAdvance += advanced
                if stallHealthyAdvance >= 15 {
                    stallRecoveryRounds = 0
                    stallHealthyAdvance = 0
                }
            } else {
                stallHealthyAdvance = 0
            }
            stallAnchorWall = now
            stallAnchorPosition = position
            return
        }
        // Start-of-track fast lane: a track that never got
        // past 2 s and is buffering is a dead link, not a slow
        // one — 4 s of freeze decides it, ahead of the deck's
        // 12 s start deadline. Mid-track freezes keep 8 s.
        let startStall = stallAnchorPosition < 2 && position < 2 && isBuffering
        guard wallDelta >= (startStall ? 4 : 8) else { return }
        guard now >= stallRecoverySuppressedUntil else { return }
        stallHealthyAdvance = 0
        stallAnchorWall = nil
        stallRecoverySuppressedUntil = now.addingTimeInterval(20)
        DiagnosticLogStore.shared.append(
            level: .warning, category: "播放卡住",
            message: "《\(track.name)》播放卡住，自动换源续播",
            detail: [
                String(format: "卡住位置 %.1f / %.1f 秒", position, duration),
                String(format: "墙钟判据：%.0f 秒内位置推进 %.2f 秒（倍速 %.2f×，阈值 50%%）",
                       startStall ? 4.0 : 8.0, advanced, Double(playbackRate)),
                "播放链：CodaChain",
                "地址主机：\(currentResolvedURL?.host ?? "-")",
                "处理：拒绝当前地址、重新解析并从卡住位置续播（上限四轮）",
            ].joined(separator: "\n"), runCategory: .playback)
        recoverFromStall(trackKey: track.playbackKey, position: position)
    }

    /// 卡住恢复（build-164）：handleChainFailure 在
    /// chainLoadInFlight 时直接返回，卡住恢复曾被静默吞掉
    /// （23:30:35 看门狗触发后无换源日志、38 秒后用户重开
    /// App）。装载中则每 2 秒重试、最多 4 次（fix165：
    /// 触发时距装载开始至少 4–8 秒，deck 起播截止 12 秒，
    /// 等 8 秒后装载仍未结束即可强制换源），装载结束仍
    /// 卡住才真正换源；位置已推进或已切歌则放弃。
    private func recoverFromStall(trackKey: String, position: TimeInterval, attempt: Int = 0) {
        guard currentTrack?.playbackKey == trackKey else { return }
        // 等待期内用户暂停/拖动/歌词跳转：取消恢复，绝不
        // 经 startPlaying 把播放拉起（复核 M1）。
        guard isPlaying, !isScrubbing, lyricSeekTarget == nil else {
            DiagnosticLogStore.shared.append(
                level: .info, category: "播放卡住",
                message: "用户已暂停或操作中，取消卡住恢复",
                detail: "等待装载期间播放状态变化", runCategory: .playback)
            return
        }
        if chainLoadInFlight {
            guard attempt < 4 else {
                if backendPosition > position + 2 {
                    DiagnosticLogStore.shared.append(
                        level: .info, category: "播放卡住",
                        message: "卡住已自行恢复，取消换源",
                        detail: "位置已推进至 \(String(format: "%.1f", backendPosition)) 秒", runCategory: .playback)
                    return
                }
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "播放卡住",
                    message: "卡住恢复等待装载超时，强制换源",
                    detail: "等待 \(attempt * 2) 秒后装载仍未结束", runCategory: .playback)
                stallSwitchSource(forceDuringLoad: true)
                return
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                self.recoverFromStall(trackKey: trackKey, position: position, attempt: attempt + 1)
            }
            return
        }
        if attempt > 0, backendPosition > position + 2 {
            DiagnosticLogStore.shared.append(
                level: .info, category: "播放卡住",
                message: "卡住已自行恢复，取消换源",
                detail: "位置已推进至 \(String(format: "%.1f", backendPosition)) 秒", runCategory: .playback)
            return
        }
        stallSwitchSource(forceDuringLoad: false)
    }

    /// 卡住换源入口（复核 M2）：专用轮次计数封顶 4 轮，
    /// 超限走终态（自动续播跳下一首、手动停止），不再
    /// 无界 ping-pong 换源。
    private func stallSwitchSource(forceDuringLoad: Bool) {
        guard let track = currentTrack else { return }
        guard stallRecoveryRounds < 4 else {
            if currentStartWasAutoAdvance {
                skipAfterHandoffFailure(
                    track: track, reason: "播放反复卡住，换源四轮仍未恢复")
            } else {
                DiagnosticLogStore.shared.append(
                    level: .error, category: "播放卡住",
                    message: "《\(track.name)》反复卡住，换源四轮仍未恢复，已停止播放",
                    detail: "卡住换源轮次达到上限", runCategory: .playback)
                FeedbackCenter.shared.show("《\(track.name)》播放反复卡住，已停止播放", kind: .failure)
                stopAfterPlaybackFailure()
            }
            return
        }
        stallRecoveryRounds += 1
        handleChainFailure(URLError(.timedOut), forceDuringLoad: forceDuringLoad)
    }

    /// Per-tick handoff upkeep, driven by the position
    /// ticker: the AutoMix drive (gate scheduling, prefetch
    /// window, coordinator preparation, smart order), the
    /// next-track pre-resolve inside its lead, and the end
    /// watchdog inside the last 3 s.
    private func updateHandoffPreparation(position: TimeInterval) {
        guard isPlaying, backendHasItem, currentTrack != nil, duration > 0 else { return }
        let remaining = duration - position
        guard remaining > 0 else { return }
        driveAutoMixPreparation(position: position)
    }

    private func schedulePreResolveIfNeeded(remaining: TimeInterval) {
        // Repeat-one restarts the same item in place; there is no
        // next track to prepare.
        guard repeatMode != .one else { return }
        // Normalize first: startPlaying resolves the normalized track,
        // and normalization can change the playbackKey (source alias
        // mapping), so the preparation must be keyed — and resolved —
        // against the normalized identity.
        guard let next = peekNextTrack()?.normalizedForLXPlayback() else { return }
        // fix222 item 9: next-track pre-resolve waits
        // for the settled order (manual targets exempt);
        // the settle deadline precedes the handoff lead,
        // so this never delays the resolve past its
        // window.
        guard orderGateAllows(next) else { return }
        let key = next.playbackKey
        // fix249 面B⑤：coordinator 已规划同 incoming
        // 时衔接预备亦跳过——incoming 源已由规划
        // 持有，重复预解析只添 churn；规划取消后
        // 下 tick 自动恢复预备。
        if autoMixCoordinator.plannedIncomingKey == key {
            return
        }
#if os(iOS)
        if let prepared = preparedNextResolved, prepared.trackKey == key, prepared.isFresh {
            return
        }
#endif
        if preResolveTargetKey == key, preResolveTask != nil { return }
#if os(iOS)
        // fix241-C ③ 计量暂停不循环重试：计量网络下
        // 预备解析注定被门控暂停时不启动解析、不刷
        // 开始/失败日志，只按曲记一笔长退避（尝试数
        // 抬到 4 档 = 48 秒起、后续每窗至多廉价复查
        // 一次计量状态）；离开计量网络后退避届满即
        // 正常预备，曲末真起播解析不受影响。
        if CodaChainSourceResolver.shared.meteredNow {
            let existing = preResolveFailures[key]
            preResolveFailures[key] = (
                at: Date(),
                attempts: max(existing?.attempts ?? 0, 4))
            return
        }
#endif
        // 失败退避递增（build-164，fix241-C ③ 按曲
        // 记账）：同一首下一曲预备连续失败时间隔
        // 6→12→24→48→96→120 秒封顶，避免源不可用期
        // 每 6 秒重问一轮解析（日志 ×345 重试风暴）；
        // 成功后清该曲计数，正常预备节奏不受影响。
        if let failure = preResolveFailures[key] {
            let backoff = min(120.0, 6.0 * pow(2.0, Double(min(failure.attempts - 1, 5))))
            if Date().timeIntervalSince(failure.at) < backoff {
                return
            }
        }
        preResolveTask?.cancel()
        preResolveTargetKey = key
        EnergyDiagnostics.shared.notePreResolveStarted()
        beginHandoffBackgroundTask(reason: "预解析下一首")
        DiagnosticLogStore.shared.append(
            level: .info, category: "后台衔接",
            message: "开始预备下一首：《\(next.name)》",
            detail: String(format: "当前曲剩余 %.1f 秒，后台完成取链预备", remaining), runCategory: .source)
        let startedAt = Date()
        TaskLifecycleLedger.shared.begin("nextPreResolve")
        preResolveTask = Task { [weak self] in
            defer { TaskLifecycleLedger.shared.end("nextPreResolve") }
            guard let self else { return }
            await self.performPreResolve(next: next, startedAt: startedAt)
        }
    }

    private func performPreResolve(next: Track, startedAt: Date) async {
        let key = next.playbackKey
        // The next track starts with no per-track override (startPlaying
        // clears it), so its request tier is the settings selection.
        let requested = SettingsManager.shared.effectiveAudioQuality
#if os(iOS)
        // The LX gate's answer first (it may already hold the
        // link), then a direct prefetch-purpose resolve.
        let resolved: ResolvedSource
        switch LXHostCoordinator.shared.gate(
            track: next, quality: requested,
            remaining: remainingSeconds, deckBAllowance: 12) {
        case .ready(let gated):
            resolved = gated
        case .pending, .missed:
            // Wait for the gate's own resolve first (perf
            // fix 6.1); only when it produced nothing does
            // the direct resolve run, at prefetch priority
            // so its merge key matches the other paths.
            if let gated = await LXHostCoordinator.shared.awaitPreResolve(
                track: next, quality: requested) {
                resolved = gated
                break
            }
            do {
                // fix223 item X4: shared prefetch answer
                // cache (see CodaChainSourceResolver).
                resolved = try await CodaChainSourceResolver.shared
                    .resolveSharedPrefetch(
                        track: next, quality: requested, path: .preResolve)
            } catch {
                if preResolveTargetKey == key {
                    recordResolveDuration(Date().timeIntervalSince(startedAt))
                    logPreResolveFailure(next: next, reason: error.localizedDescription)
                    preResolveTask = nil
                    preResolveTargetKey = nil
                }
                return
            }
        }
        guard preResolveTargetKey == key else {
            if let lease = resolved.cacheLease {
                Task { await lease.release() }
            }
            return
        }
        recordResolveDuration(Date().timeIntervalSince(startedAt))
        lastPrepareDuration = Date().timeIntervalSince(startedAt)
        // 预备成功清零该曲失败退避计数（复核 S-f）。
        preResolveFailures[key] = nil
        // fix249 面B⑤：同 key 刷新替换旧预备不计作废
        // （地址续期是预取的正常周转）；换了曲才计。
        dropPreparedNextResolved(
            countAsDiscard: preparedNextResolved?.trackKey != key)
        preparedNextResolved = PreparedNextResolved(
            trackKey: key,
            requestedQuality: requested,
            sourceMode: SettingsManager.shared.playbackSourceMode,
            resolved: resolved,
            preparedAt: Date())
        DiagnosticLogStore.shared.append(
            level: .info, category: "后台衔接",
            message: "下一首预备完成：《\(next.name)》",
            detail: [
                String(format: "预备耗时 %.2f 秒", Date().timeIntervalSince(startedAt)),
                "来源：\(resolved.displayName)",
                "地址主机：\(resolved.url.host ?? "-")",
            ].joined(separator: "\n"), runCategory: .source)
        // 分阶段内存采样（fix170）：与切歌采样对照，
        // 归因阶梯预解析对切歌峰值的贡献。
        DiagnosticLogStore.shared.recordMemorySample(scene: "下一首预备完成")
        // The direct link just landed: warm the following
        // track and let the AutoMix drive react now instead
        // of on the next position tick.
        refreshLXPreResolves(limitOverride: 2)
        driveAutoMixPreparation(position: livePlaybackTime)
        if preResolveTargetKey == key {
            preResolveTask = nil
            preResolveTargetKey = nil
        }
#else
        // macOS: no LX layer; the desktop resolve is fast
        // enough at the switch, so preparation only records
        // the attempt for the failure backoff.
        _ = try? await resolveMacOSSource(track: next, quality: requested)
        recordResolveDuration(Date().timeIntervalSince(startedAt))
        lastPrepareDuration = Date().timeIntervalSince(startedAt)
        if preResolveTargetKey == key {
            preResolveTask = nil
            preResolveTargetKey = nil
        }
#endif
    }

    private func logPreResolveFailure(next: Track, reason: String) {
        let attempts = (preResolveFailures[next.playbackKey]?.attempts ?? 0) + 1
        preResolveFailures[next.playbackKey] = (Date(), attempts)
        // 字典上限：超 32 条淘汰最旧记账，防长队列
        // 逐曲失败无界增长。
        if preResolveFailures.count > 32,
           let oldest = preResolveFailures.min(
               by: { $0.value.at < $1.value.at })?.key {
            preResolveFailures[oldest] = nil
        }
        let backoff = min(120.0, 6.0 * pow(2.0, Double(min(attempts - 1, 5))))
        // A failed preparation is not yet a failed handoff: the real
        // start resolves again (and its failure path retries/skips).
        DiagnosticLogStore.shared.append(
            level: .warning, category: "后台衔接",
            message: "下一首预备失败：《\(next.name)》",
            detail: "\(reason)\n同曲第 \(attempts) 次预备失败，退避 \(Int(backoff)) 秒后再预备；曲末将按正常流程重新解析。", runCategory: .source)
    }

    /// Backstop for a missed end-of-track event. The chain's
    /// ended event is normally reliable, but a suspended
    /// callback would otherwise leave the queue frozen at
    /// the end position forever. Fires only when the position
    /// is at the end and the end was not already handled for
    /// this generation, so it can never double-advance. A
    /// hand-over in flight owns the end and suppresses it.
    private func armEndWatchdog(remaining: TimeInterval) {
        guard endWatchdogTask == nil else { return }
        let generation = resolveGeneration
        endWatchdogTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(remaining + 2.5))
            guard let self, !Task.isCancelled else { return }
            self.endWatchdogTask = nil
            guard generation == self.resolveGeneration,
                  self.endHandledGeneration != generation,
                  self.isPlaying, self.duration > 0,
                  !self.autoMixCoordinator.isEngaged else { return }
            let position = self.backendPosition
            let chainEnded = self.autoMixEngine.state == .ended
                || self.autoMixEngine.state == .failed
                || !self.backendIsAudiblyPlaying
            guard chainEnded || position >= self.duration - 0.5 else { return }
            DiagnosticLogStore.shared.append(
                level: .warning, category: "后台衔接",
                message: "结束看门狗触发衔接",
                detail: String(format: "曲末事件未到，位置 %.1f / %.1f 秒，按正常结束推进。", position, self.duration), runCategory: .playback)
            self.handleItemEnded()
        }
    }

    /// Terminal stop for a failed start: state, lock screen and the
    /// handoff background task all settle together so the system
    /// surfaces never claim playback that is not happening.
    private func stopAfterPlaybackFailure() {
        // Playback stopped for good: a transition in
        // flight is over too — its pill must not strand
        // over the capsule in the stopped state (the
        // watchdog only runs while playing).
        cancelTransition()
        isPlaying = false
        handoffAwaitingFirstAudio = false
        NowPlayingManager.shared.updateElapsed(nowPlayingAnchorElapsed, rate: nowPlayingAnchorRate)
        endHandoffBackgroundTask(reason: "播放失败停下")
        notePlaybackStoppedForLifecycle()
        startBackgroundTail(reason: "播放失败停下")
    }

    /// Auto-advance failure fallback: skip to the next track and
    /// keep the queue playing instead of silently ending it. Bounded
    /// by the shared consecutive-failure budget so a dead source
    /// cannot spin through the whole queue.
    private func skipAfterHandoffFailure(track: Track, reason: String) {
        consecutiveFailures += 1
        guard consecutiveFailures < 5 else {
            DiagnosticLogStore.shared.append(
                level: .error, category: "后台衔接",
                message: "连续衔接失败，已停下队列",
                detail: "《\(track.name)》：\(reason)\n连续失败 \(consecutiveFailures) 首，不再自动跳过。", runCategory: .playback)
            FeedbackCenter.shared.show("连续多首播放失败，已停止播放", kind: .failure)
            stopAfterPlaybackFailure()
            return
        }
        DiagnosticLogStore.shared.append(
            level: .warning, category: "后台衔接",
            message: "衔接失败，跳下一首继续播",
            detail: "《\(track.name)》：\(reason)\n连续失败 \(consecutiveFailures) 首。", runCategory: .playback)
        advanceToNext(userInitiated: false)
    }

    /// First audio of an auto-advanced track: the handoff is done,
    /// release the background task and log the audible gap.
    private func handoffFirstAudioReached() {
        guard handoffAwaitingFirstAudio else { return }
        handoffAwaitingFirstAudio = false
        let gap = lastTrackEndedAt.map { Date().timeIntervalSince($0) }
        DiagnosticLogStore.shared.append(
            level: .info, category: "后台衔接",
            message: "衔接完成：《\(currentTrack?.name ?? "-")》已出声",
            detail: gap.map { String(format: "曲末到出声间隔 %.2f 秒", $0) } ?? "无曲末间隔记录", runCategory: .playback)
        endHandoffBackgroundTask(reason: "下一首已出声")
    }

    /// 会话策略单一事实源（Coda 借鉴 #1）：.playback +
    /// mode .default + routeSharingPolicy .longFormAudio
    /// ——系统对长音频的保活与锁屏呈现优待（longFormAudio
    /// 是 RouteSharingPolicy 而非 Mode，Coda 同款用法）；
    /// 与现有语义不冲突：类别仍 .playback（后台
    /// 播放/锁屏控件不变）、mixWithOthers 选项照旧、
    /// AVAudioEngine 自解码链不受 policy 影响。全部
    /// setCategory 站点统一走本策略，避免漂移；
    /// 与其他音频同时播放时 policy 回 .default
    /// （Coda PlayerServiceIOS 同口径）。
#if os(iOS)
    static var audioSessionMode: AVAudioSession.Mode { .default }

    static func audioSessionPolicy(mixing: Bool) -> AVAudioSession.RouteSharingPolicy {
        mixing ? .default : .longFormAudio
    }
#endif

    /// Re-asserts the playback audio session. The category is set at
    /// runtime start, but interruptions, media-service resets and
    /// settings toggles can deactivate or reconfigure it; every
    /// track start re-activates so background playback never begins
    /// on a dead session.
    private func activateAudioSession() {
#if os(iOS)
        do {
            let mixOptions: AVAudioSession.CategoryOptions = UserDefaults.standard.bool(forKey: "moumusic.mixWithOthers") ? [.mixWithOthers] : []
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: Self.audioSessionMode, policy: Self.audioSessionPolicy(mixing: !mixOptions.isEmpty), options: mixOptions)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "后台衔接",
                message: "音频会话激活失败",
                detail: error.localizedDescription, runCategory: .playback)
        }
#endif
    }

    private func beginHandoffBackgroundTask(reason: String) {
#if os(iOS)
        guard handoffBackgroundTask == .invalid else { return }
        handoffBeganAt = Date()
        handoffBackgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "TrackHandoff"
        ) { [weak self] in
            Task { @MainActor in
                self?.endHandoffBackgroundTask(reason: "系统到期强制释放")
            }
        }
        if handoffBackgroundTask != .invalid {
            TaskLifecycleLedger.shared.begin("handoffBGTask")
        }
        DiagnosticLogStore.shared.append(
            level: .info, category: "后台衔接",
            message: "已申请后台延长期",
            detail: "原因：\(reason)", runCategory: .background)
#endif
    }

    private func endHandoffBackgroundTask(reason: String) {
#if os(iOS)
        guard handoffBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(handoffBackgroundTask)
        handoffBackgroundTask = .invalid
        TaskLifecycleLedger.shared.end("handoffBGTask")
        if let beganAt = handoffBeganAt {
            BatteryUsageStore.shared.recordBGTask(
                bucket: .playback,
                seconds: Date().timeIntervalSince(beganAt))
            handoffBeganAt = nil
        }
        DiagnosticLogStore.shared.append(
            level: .info, category: "后台衔接",
            message: "已释放后台延长期",
            detail: "原因：\(reason)", runCategory: .background)
#endif
    }

    // MARK: - Source resolution

    private func startPlaying(_ track: Track, indexUnchanged: Bool = false,
                              resumeAt: TimeInterval? = nil,
                              autoAdvance: Bool = false,
                              transitionEntry: Bool = false) {
        // fix241-C ②：首次起播放行 LX/AutoMix 预跑门；
        // AutoMix 自检随首次起播后台补跑（冷启动不预跑）。
        if !didStartPlaybackThisProcess {
            didStartPlaybackThisProcess = true
            runAutoMixSelfChecksOnce()
        }
        cancelBackgroundTailForPlayback()
        // Every start path funnels here (fix166 review
        // S4): queue jumps and FM starts that skip the
        // play/toggle/next/previous entries still get the
        // deferred runtime wiring before they resolve.
        activateRuntimeIfNeeded()
        // A single-deck AutoMix entry: the outgoing side
        // already faded to silence, so this start fades
        // in even when it lands through a seek.
        startTransitionEntry = transitionEntry
        seekFadeInPending = false
        cancelTransition()
        resolveTask?.cancel()
        lyricsTask?.cancel()
        // 切歌分片（#138 P8）：上一首的未执行分片
        // 作废，本首出声后重新排片。
        trackChangeSliceTask?.cancel()
        trackChangeSliceTask = nil
        orderWarmTask?.cancel()
        orderWarmTask = nil
        pendingSingleDeckFallback = nil
        sleepStopAtTrackEnd = false
        let track = track.normalizedForLXPlayback()
        currentStartWasAutoAdvance = autoAdvance
        handoffAwaitingFirstAudio = autoAdvance
        endWatchdogTask?.cancel()
        endWatchdogTask = nil
        // A preparation for a different track is stale the moment
        // playback jumps elsewhere; a preparation for this track is
        // exactly what the resolver is about to consume.
#if os(iOS)
        if let prepared = preparedNextResolved, prepared.trackKey != track.playbackKey {
            dropPreparedNextResolved()
        }
#endif
        if let target = preResolveTargetKey, target != track.playbackKey {
            preResolveTask?.cancel()
            preResolveTask = nil
            preResolveTargetKey = nil
        }
        activateAudioSession()
        if autoAdvance {
            beginHandoffBackgroundTask(reason: "曲末衔接")
        }
        // Capture the request for this track before launching the async
        // resolver. Reading `currentQuality` inside that task is racy: a fast
        // next/previous tap can replace the current track and its override
        // before the old task gets scheduled, making the new song inherit the
        // previous song's lossless request.
        let selectionTier = currentQuality
        let requestedQuality = selectionTier
        // Stop and detach the previous item before starting an asynchronous
        // URL/lyric resolution. Otherwise a fast next/previous tap leaves the
        // old AVPlayerItem audible until the new source responds.
        scrobbleIfNeeded(completed: false)
        listeningAnchor = nil
        stopChain()
        // 切歌或用户重新点播清零换源轮次与已拒绝候选；同曲
        // 换源续播（indexUnchanged）必须保留，否则坏候选
        // （加密 .mflac/.mgg 无密钥、IP 直链卡死）被反复
        // 选中，卡住→换源→同链→再卡住/从头播循环。
        let sameTrackRecovery = indexUnchanged
            && currentTrack?.playbackKey == track.playbackKey
        if !sameTrackRecovery {
            streamFailureRounds = 0
            stallRecoveryRounds = 0
            stallHealthyAdvance = 0
        }
        if currentTrack?.playbackKey != track.playbackKey {
            BatteryUsageStore.shared.noteTrackChange()
        }
#if os(iOS)
        // A new song starts with every source available;
        // same-track recovery keeps exclusions.
        if !sameTrackRecovery {
            CodaChainSourceResolver.shared.resetStreamAttempts()
        }
#endif
        currentTrack = track
        if resumeAt == nil || !indexUnchanged {
            recordRecentTrack(track)
        }
        progress = resumeAt ?? 0
        pendingSeek = resumeAt
        isRestoringSeek = false
        duration = track.duration
        // 已经接近结尾的旧进度不再续播，避免一打开就停在末尾或立刻跳下一首。
        if let resumeAt, track.duration > 0, resumeAt >= track.duration - 3 {
            progress = 0
            pendingSeek = nil
        }
        // The position file must name the new track right away, or a
        // kill during source resolution would restore the old track's
        // position file against this track's queue entry.
        persistPosition(progress)
        // fix227-C ⑦ 切歌即时重锚：新曲外推时钟落在
        // 起播位、速率 0，首帧音频后由位置环采样接管
        // （速率失配即硬重锚，不带旧曲锚点外推）。
        timelineClock.reanchor(to: progress, rate: 0)
        lastProgressPublishAt = Date()
#if os(iOS)
        // 切歌同步点：新曲目立即发布到桌面小组件（封面未到先占位）。
        HomeWidgetStatePublisher.shared.publish(
            track: currentTrack, isPlaying: isPlaying, duration: duration,
            elapsed: progress, rate: 0, artworkData: nil,
            next: naturalNextTrack, reanchor: true)
#endif
        #if os(iOS)
        // Per-track energy accounting in the background: the
        // counters since the last snapshot describe the
        // previous track's background cadence (tick rate,
        // lyric/Live Activity pushes, gated downloads).
        if isInBackground {
            DiagnosticLogStore.shared.append(
                level: .info, category: "能耗计数",
                message: "后台切歌能耗计数（上一曲区间）",
                detail: EnergyDiagnostics.shared.snapshotAndReset(), runCategory: .energy)
        }
        #endif
        // 换歌时清掉上一首的定位状态，并把歌词状态归零（续播会重新锚到恢复位置）。
        lyricSeekTarget = nil
        lyricsRequestID = UUID()
        // Seek completions belong to the previous AVItem/track. Do not let a
        // late completion unlock or consume a target for the new song.
        queuedSeekTarget = nil
        // 上一首未落地的 seek 回调也要执行完（多为 UI 状态复位），
        // 否则调用方的抑制标志会卡住。
        let staleSeekCompletions = queuedSeekCompletions
        queuedSeekCompletions = []
        staleSeekCompletions.forEach { $0() }
        seekGeneration &+= 1
        seekRetryCount = 0
        seekInFlight = false
        isScrubbing = false
        // Snapshot the selection/request for this resolve and reset
        // the badge truth in the same synchronous step as the track
        // change, so no frame can show the previous tier (or a
        // checkmark/hint pair from different resolves).
        qualitySelectionTier = selectionTier
        requestedQualityTier = requestedQuality
        clearServedQuality(for: track)
        isTrial = false
        highlightedLyricID = nil
        lastSystemLyricText = nil
        resolvedNeteaseLyricID = nil
        resetListeningSession()
        isPlaying = true
        // 内存采样（内存优化 A 组）：切歌起播时记一行
        // phys_footprint，同场景 180 秒内合并计数。
        DiagnosticLogStore.shared.recordMemorySample(scene: "切歌")
        // Drop the previous track's lyric focus; the revision bump forces
        // word-timed views to redraw against the new track.
        lyricSeekRevision &+= 1
        #if os(iOS)
        NowPlayingManager.shared.updateCurrentLyric(nil)
        lyricsLiveActivityController.stop()
        lyricsNotificationController.stop()
        #endif
        // Before the URL is even resolved: holds the bars still rather than
        // letting them fall back to the decorative animation for the moment it
        // takes to find out whether this source can be tapped.
        AudioSpectrum.shared.beginPreparing()
        // A fresh track start means any earlier transition is
        // over; never let its mix pill linger over the capsule.
        autoMixTransition.end()
        resolveGeneration += 1
        let generation = resolveGeneration
        orderPickGeneration = -1
        resetOrderSettle(manual: !autoAdvance)
        // Loading state from the moment the resolve starts: the
        // player shows buffering until the new item produces
        // audio (the position tick keeps it honest afterwards).
        isBuffering = true

        NowPlayingManager.shared.updateMetadata(for: track, duration: track.duration)
        persistState()

        resolveTask = Task { [weak self] in
            guard let self else { return }
            await self.resolveAndLoad(
                track,
                generation: generation,
                requestedQuality: requestedQuality
            )
        }
        beginLyricsLoad(track: track, generation: generation)
    }

    private func loadAudioTrack(from asset: AVURLAsset, timeout: TimeInterval) async -> AVAssetTrack? {
        await withTaskGroup(of: AVAssetTrack?.self) { group in
            group.addTask {
                try? await asset.loadTracks(withMediaType: .audio).first
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Returns the quality of the bytes that AVFoundation is actually about
    /// to play.  Provider `type` fields are useful fallbacks, but they are
    /// frequently copied from a capability list; the track's estimated data
    /// rate is the safer source for the label shown beside the scrubber.
    private func verifiedServedQuality(
        providerQuality: String?,
        audioTrack: AVAssetTrack?
    ) -> String? {
        let normalizedProvider = providerQuality?.lowercased()
            .replacingOccurrences(of: " ", with: "")
        let requiresTechnicalVerification = [
            "master", "jymaster", "master_quality", "master-quality",
            "atmos", "immersive", "jyeffect", "dolby", "dolby-atmos", "dolbyatmos",
            "surround", "spatial", "spatial-audio", "sky",
            "flac24bit", "flac24", "hires", "highres",
        ].contains(normalizedProvider ?? "")

        // A semantic tier such as Atmos or Master is not safe to display
        // until the actual audio track has been inspected.  If a source does
        // not expose track metadata, show "检测中" rather than repeating a
        // capability label that may not belong to this URL.
        guard let audioTrack else {
            return requiresTechnicalVerification ? nil : providerQuality
        }
        let rate = audioTrack.estimatedDataRate
        guard rate.isFinite, rate > 0 else {
            return requiresTechnicalVerification ? nil : providerQuality
        }

        // CD-quality FLAC is commonly around 1.4 Mbps. Do not call that
        // Hi-Res merely because it is lossless; use a higher conservative
        // threshold so an account/source cannot advertise Hi-Res for a plain
        // lossless URL. A source must provide a genuinely larger stream.
        switch Int(rate.rounded()) {
        case 1_800_000...:
            return "flac24bit"
        case 600_000..<1_800_000:
            return "flac"
        case 300_000..<600_000:
            return "320k"
        default:
            return "128k"
        }
    }

    /// What the decoder is actually going to get: codec, sample rate, bit depth, channels, data rate.
    private struct StreamFacts {
        let format: AudioFormatID
        let sampleRate: Double
        let channels: Int
        let bits: Int
        let bitrate: Double
    }

    private static func streamFacts(of track: AVAssetTrack) async -> StreamFacts? {
        guard let descriptions = try? await track.load(.formatDescriptions),
              let description = descriptions.first,
              let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              basic.mSampleRate > 0 else { return nil }
        let rate = (try? await track.load(.estimatedDataRate)) ?? 0
        return StreamFacts(format: basic.mFormatID, sampleRate: basic.mSampleRate,
                           channels: Int(basic.mChannelsPerFrame), bits: Int(basic.mBitsPerChannel),
                           bitrate: Double(rate))
    }

    /// Quality label derived from the stream's real properties (nil when the track cannot be read).
    /// A claimed tier is kept only if the measured stream satisfies it.
    private static func measuredQuality(claimed: String?, track: AVAssetTrack?) async -> String? {
        guard let track, let facts = await streamFacts(of: track) else { return nil }
        let lossless = facts.format == kAudioFormatFLAC || facts.format == kAudioFormatAppleLossless
        let dolby = facts.format == kAudioFormatEnhancedAC3 || facts.format == kAudioFormatAC3
        // Hi-Res class, as the resolve-time header probe judges
        // it (Coda `losslessTier`): above 48 kHz or above
        // 16 bit. The bitrate term covers FLAC tracks whose
        // format description reports no bit depth.
        let hiRes = lossless && (facts.sampleRate > 48_000 || facts.bits > 16 || facts.bitrate >= 1_800_000)
        let claim = (claimed ?? "").lowercased().replacingOccurrences(of: " ", with: "")
        switch claim {
        case "master", "jymaster", "master_quality", "master-quality":
            // A master ask (or an official master label) served
            // at high resolution is master — a 96 kHz master
            // file is not demoted to Hi-Res for missing
            // 176.4 kHz (Coda `labelled`).
            if hiRes { return "jymaster" }
        case "atmos", "immersive", "spatial", "spatial-audio", "jyeffect":
            // A Hi-Res stereo file is just Hi-Res: Spatial needs more than two channels.
            if facts.channels >= 3 { return "atmos" }
        case "dolby", "dolby-atmos", "dolbyatmos":
            if dolby { return "dolby" }
        case "surround", "sky":
            if facts.channels >= 6 { return "surround" }
        default:
            break
        }
        if dolby { return "dolby" }
        if facts.channels >= 6 { return "surround" }
        if lossless { return hiRes ? "flac24bit" : "flac" }
        // Streamed MP3s routinely report an estimated data rate of 0
        // (no sample table to estimate from). "Could not measure" is
        // not "128k": return nil so the caller falls back to the
        // file-header probe and then to the source's own label. Only
        // a positively measured lower bitrate downgrades the label.
        guard facts.bitrate > 0 else { return nil }
        return facts.bitrate >= 224_000 ? "320k" : "128k"
    }

    /// Lyrics of the same song from the platform that actually served the
    /// audio (its cut can differ in length). Replaces the displayed lyrics
    /// with the served platform's version, parsed by MeloX's parser.
    private func realignLyrics(for track: Track, servedPlatform: String, generation: Int) async {
#if os(iOS)
        // A concrete MeloX source preference is the user's explicit choice;
        // aligning to the served platform must not override it.
        guard AppSettings.shared.lyricsSourcePreference == .automatic,
              let matched = await LXCatalogService.matchingTrack(track, on: servedPlatform),
              let native = try? await LXCatalogService.nativeLyrics(for: matched) else { return }
        let lines = EchoPlatformLyricsFallback.parse(native: native)
        guard !lines.isEmpty, !Task.isCancelled, generation == resolveGeneration,
              currentTrack?.playbackKey == track.playbackKey else { return }
        lyricsStore.publishExternal(
            lines: lines, plainText: nil, source: .echoPlatform,
            songID: lyricsStore.songID ?? 0)
        updateSystemLyric()
        writeLyricsSidecarIfCached(track: track, lines: lines)
        DiagnosticLogStore.shared.append(level: .info, category: "歌词", message: "\(track.name)：歌词改用 \(servedPlatform) 平台的版本",
                                         detail: "音频取自 \(servedPlatform)，与歌曲自身平台的版本时长不同，歌词按实际播放的版本对齐。", runCategory: .lyrics)
#endif
    }

    /// QQ CDN filename-prefix → tier heuristic (host-side
    /// measurement of the served stream; applies to plugin and
    /// LX answers alike).
    private static func tierFromURL(_ url: URL) -> String? {
        let guess = qqTier(forFilename: url.lastPathComponent)
        if guess != "unknown", guess != "192k" { return guess }
        return url.pathExtension.lowercased() == "flac" ? "flac" : nil
    }

    private static func qqTier(forFilename filename: String) -> String {
        let value = filename.uppercased()
        if value.hasPrefix("AI00") { return "jymaster" }
        if value.hasPrefix("Q000") { return "flac24bit" }
        if value.hasPrefix("Q001") { return "atmos" }
        if value.hasPrefix("D004") { return "dolby" }
        if value.hasPrefix("F000") { return "flac" }
        if value.hasPrefix("M800") { return "320k" }
        if value.hasPrefix("C600") { return "192k" }
        if value.hasPrefix("M500") { return "128k" }
        return "unknown"
    }

    /// Reloads lyrics for the current track (lyric source preference
    /// changed in settings or the player menu).
    func reloadLyrics() {
        guard let track = currentTrack else { return }
        lyricsTask?.cancel()
        let generation = resolveGeneration
        lyricsTask = Task { [weak self] in
            await self?.loadLyrics(for: track, generation: generation)
        }
    }

    /// Lyric loading: resolve the NetEase id the pipeline keys on,
    /// run the Cyanic five-source race (NetEase / QQ Music / Kugou /
    /// AMLL / LRCLIB, ranked by measured word coverage; a pinned
    /// source runs first with an automatic fallback), and only when
    /// that finds nothing fall back to Echo's platform supply (LX
    /// scripts and catalogues).
    private func loadLyrics(for track: Track, generation: Int) async {
        guard generation == resolveGeneration else { return }
        let requestID = UUID()
        lyricsRequestID = requestID
        let sourceKey = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
        // Qishui tracks: plugin word-timed (KRC) lyrics by
        // exact track ID first, before the five-source race.
        if sourceKey == "qs" || sourceKey == "qishui",
           AppSettings.shared.lyricsSourcePreference == .automatic,
           let native = try? await LXCatalogService.nativeLyrics(for: track) {
            let lines = EchoPlatformLyricsFallback.parse(native: native)
            if !lines.isEmpty, !Task.isCancelled, generation == resolveGeneration,
               currentTrack?.playbackKey == track.playbackKey {
                lyricsStore.publishExternal(
                    lines: lines, plainText: nil, source: .echoPlatform,
                    songID: track.id)
                updateSystemLyric()
                #if os(iOS)
                fetchLyricArtwork(for: track)
                writeLyricsSidecarIfCached(track: track, lines: lines)
                #endif
                return
            }
        }
        var neteaseID: Int? = ["wy", "netease", "163", ""].contains(sourceKey) ? track.id : nil
        if neteaseID == nil {
            neteaseID = await LXCatalogService.matchingTrack(track, on: "wy")?.id
        }
        guard !Task.isCancelled, generation == resolveGeneration, requestID == lyricsRequestID,
              currentTrack?.playbackKey == track.playbackKey else { return }
        resolvedNeteaseLyricID = neteaseID
        let song = Song(track: track, neteaseID: neteaseID)
        await lyricsStore.load(for: song)
        guard !Task.isCancelled, generation == resolveGeneration, requestID == lyricsRequestID,
              currentTrack?.playbackKey == track.playbackKey else { return }
        updateSystemLyric()
        #if os(iOS)
        fetchLyricArtwork(for: track)
        writeLyricsSidecarIfCached(track: track, lines: lyricsStore.lyrics)
        #endif
        guard lyricsStore.lyrics.isEmpty, lyricsStore.plainText == nil else { return }
        let fallback = await EchoPlatformLyricsFallback.lines(for: track)
        guard !Task.isCancelled, generation == resolveGeneration, requestID == lyricsRequestID,
              currentTrack?.playbackKey == track.playbackKey, !fallback.isEmpty else { return }
        lyricsStore.publishExternal(
            lines: fallback, plainText: nil, source: .echoPlatform, songID: song.id)
        updateSystemLyric()
        #if os(iOS)
        writeLyricsSidecarIfCached(track: track, lines: fallback)
        #endif
        DiagnosticLogStore.shared.append(
            level: .info, category: "歌词", message: "平台歌词兜底",
            detail: "\(track.name) · 来源 \(track.source ?? "wy") · \(fallback.count) 行", runCategory: .lyrics)
    }

#if os(iOS)
    /// Persists the landed lyrics as the `.lrc` sidecar
    /// next to the track's cached audio, so the score
    /// compiler's offline paths (echo throw, vocal
    /// exchange) can read the words from disk. No cache
    /// file, no sidecar — the in-memory timing the
    /// planner uses is unaffected either way.
    private func writeLyricsSidecarIfCached(track: Track, lines: [LyricLine]) {
        guard !lines.isEmpty else { return }
        let key = track.playbackKey
        Task.detached(priority: .utility) {
            guard let file = await MusicCacheManager.shared.anyCachedFileURL(
                playbackKey: key) else { return }
            LyricsSidecar.write(lines: lines, for: file)
        }
    }
#endif

    // MARK: - Scrobble

#if os(iOS)
    /// NetEase track an NCBL report should name for a playing
    /// track: the track itself for NetEase playback, otherwise the
    /// metadata-matched NetEase song (the same match lyrics use),
    /// so LX/aggregate playback still reports against the real
    /// catalogue entry with its true duration and fee.
    private func neteaseScrobbleTarget(for track: Track) async -> Track? {
        if (track.source ?? track.sourceMetadata["source"] ?? "wy") == "wy" {
            return track
        }
        // The match is the funnel's strict same-recording match
        // (the NetEase plugin's search supplies the candidates).
        // Stage 4 drops the looser built-in second chance: a
        // segment the strict match cannot name is not reported
        // rather than reported against a merely similar song.
        return await LXCatalogService.matchingTrack(track, on: "wy")
    }

#endif

    /// Builds the NCBL song payload from the resolved NetEase
    /// track: queue source first, album id as the sourceId
    /// fallback so search / single-song / FM playback never
    /// reports sourceId 0; bitrate/level describe the stream
    /// actually served.
    private func ncblSong(for neteaseTrack: Track, queueSourceID: Int,
                          tier: AudioQuality) -> NeteaseNCBLSong {
        NeteaseNCBLSong(
            trackID: neteaseTrack.id,
            sourceID: queueSourceID > 0 ? queueSourceID : neteaseTrack.album.id,
            sourceName: "list",
            durationSeconds: max(0, neteaseTrack.durationMS / 1_000),
            bitrateKbps: Self.ncblBitrateKbps(for: tier),
            level: tier.neteaseLevel,
            fee: neteaseTrack.fee,
            vipType: String(AccountStore.shared.vipType))
    }

    private static func ncblBitrateKbps(for tier: AudioQuality) -> Int {
        switch tier {
        case .standard: return 128
        case .higher: return 192
        case .exhigh: return 320
        case .lossless, .atmos, .dolby, .surround: return 999
        case .hires, .master: return 2_400
        }
    }

    /// Pause/background settle: report the not-yet-reported segment as an
    /// `interrupt` play event but keep the session open, so resuming
    /// continues the same session (no duplicate start report, no lost tail
    /// if the app is killed while paused).
    private func settlePausedListeningSession() {
        guard !isPlaying, currentTrack != nil, !scrobbled else { return }
        scrobbleIfNeeded(completed: false, final: false)
    }

    private func resetListeningSession() {
        scrobbled = false
        startScrobbled = false
        listeningSeconds = 0
        listeningAnchor = nil
        listeningReportedSeconds = 0
        listeningStartAccepted = false
        qqListeningSong = nil
        qqStreamVKey = nil
        qqServedOfficialQQ = false
        qqStreamIsTrial = false
        qqReportedSeconds = 0
        qqContextMatchTask?.cancel()
        qqContextMatchTask = nil
        qishuiListeningTrack = nil
        qishuiReportedSeconds = 0
        qishuiContextMatchTask?.cancel()
        qishuiContextMatchTask = nil
    }

    /// 起播捕获 QQ 上报上下文（fix170）：QQ 平台曲目
    /// 直接解析其 songmid；非 QQ 平台且已登录 QQ 时，
    /// 异步通过 `LXCatalogService.matchingTrack` 严格匹配
    /// 同录音版本 QQ 曲目，实现跨平台双端同步上报。
    private func captureQQListeningContext(track: Track) {
        let platform = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
        if ["tx", "qq", "qqmusic", "qq-music"].contains(platform) {
            applyQQListeningContext(from: track, originalTrack: track, isCrossPlatformMatch: false)
            return
        }
        guard QQMusicSessionStore.shared.isLoggedIn else { return }
        qqContextMatchTask?.cancel()
        let playbackKey = track.playbackKey
        qqContextMatchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: TrackChangeSlice.scrobbleStart)
            guard !Task.isCancelled, let self,
                  self.currentTrack?.playbackKey == playbackKey,
                  self.qqListeningSong == nil else { return }
            guard let matched = await LXCatalogService.matchingTrack(track, on: "tx") else {
                return
            }
            guard !Task.isCancelled,
                  self.currentTrack?.playbackKey == playbackKey,
                  self.qqListeningSong == nil else { return }
            self.applyQQListeningContext(from: matched, originalTrack: track, isCrossPlatformMatch: true)
        }
    }

    private func applyQQListeningContext(
        from qqTrack: Track,
        originalTrack: Track,
        isCrossPlatformMatch: Bool
    ) {
        let metadata = qqTrack.sourceMetadata
        let pluginData = Self.qqPluginData(from: metadata["plugin_data"])
        func metaValue(_ keys: [String]) -> String? {
            for key in keys {
                if let value = metadata[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !value.isEmpty {
                    return value
                }
            }
            return nil
        }
        var songMid = metaValue(["songmid", "qqMid", "mid"])
            ?? pluginData["qqMid"] ?? ""
        var numericID: Int? = metaValue(["songId", "qqSongId"]).flatMap(Int.init)
            ?? pluginData["qqSongId"].flatMap(Int.init)
        if numericID == nil, !songMid.isEmpty, songMid.allSatisfy(\.isNumber) {
            numericID = Int(songMid)
        }
        if songMid.isEmpty, let numericID {
            songMid = String(numericID)
        }
        guard !songMid.isEmpty else {
            if !isCrossPlatformMatch, qqIdentityMissLoggedKey != originalTrack.playbackKey {
                qqIdentityMissLoggedKey = originalTrack.playbackKey
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "QQ 时长上报",
                    message: "QQ 曲目身份缺失",
                    detail: "歌曲《\(originalTrack.name)》无 songmid/数字 ID 上下文，本曲不上报（metadata 键：\(metadata.keys.sorted().prefix(16).joined(separator: ","))）",
                    runCategory: .playback)
            }
            return
        }
        let mediaMid = metaValue(["strMediaMid", "media_mid", "mediaMid"])
            ?? pluginData["qqMediaMid"]
        let durationMS = qqTrack.durationMS > 0
            ? qqTrack.durationMS
            : (originalTrack.durationMS > 0
                ? originalTrack.durationMS
                : Int((originalTrack.duration * 1_000).rounded()))
        // 仅曲目变化时重置已报账本（fix170 复核 S2）：
        // 网易云未登录时 beginListeningStart 每次翻转
        // 重进捕获，同曲只刷新流字段，不清账防双计。
        if qqListeningSong?.songMid != songMid {
            qqReportedSeconds = 0
        }
        qqListeningSong = QQReportSong(
            songMid: songMid, numericID: numericID, title: qqTrack.name,
            artistNames: qqTrack.artists.map(\.name), durationMS: durationMS,
            mediaMid: mediaMid)
#if os(iOS)
        if isCrossPlatformMatch {
            qqServedOfficialQQ = false
            qqStreamIsTrial = false
            qqStreamVKey = nil
        } else {
            qqServedOfficialQQ = servingSourceID == .qq
            qqStreamIsTrial = currentResolvedSource?.isTrial ?? false
            // 实际流 vkey（fix173）：官方 QQ 流直接取；
            // custom 流若落 QQ CDN 且 URL 带 vkey 参数，
            // 该 vkey 即本曲真实 vkey，一并绑定（非 QQ
            // CDN 的 vkey 参数不取，防误绑他源 token）。
            if let url = currentResolvedURL,
               let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let vkey = components.queryItems?.first(where: { $0.name == "vkey" })?.value,
               !vkey.isEmpty,
               qqServedOfficialQQ || Self.isQQCDNURL(url) {
                qqStreamVKey = vkey
            } else {
                qqStreamVKey = nil
            }
        }
#else
        qqServedOfficialQQ = false
        qqStreamIsTrial = false
        qqStreamVKey = nil
#endif
    }

    private var qqIdentityMissLoggedKey: String?
    @ObservationIgnored private var qqContextMatchTask: Task<Void, Never>?

    private static func qqPluginData(from encoded: String?) -> [String: String] {
        guard let encoded,
              let object = (try? JSONSerialization.jsonObject(
                with: Data(encoded.utf8))) as? [String: Any] else { return [:] }
        var values: [String: String] = [:]
        for (key, value) in object {
            if let string = value as? String, !string.isEmpty {
                values[key] = string
            } else if let number = value as? NSNumber {
                values[key] = number.stringValue
            }
        }
        return values
    }

    private static func isQQCDNURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased()
        return host.contains("qqmusic") || host.contains("gtimg")
            || host.hasSuffix("music.tc.qq.com") || host.contains("y.qq.com")
            || host.contains("stream.qqmusic")
    }

    /// 段结算分发 QQ 上报（fix170）：与 NCBL 段会计
    /// 并行独立——QQ 段只报真实出声秒数、增量发送；
    /// 上报器内部处理会话/vkey/台账/回读，失败静默
    /// 降级不阻塞播放链。
    private func dispatchQQSegment(cappedPlayed: Int, minimumSegment: Int, completed: Bool) {
        guard let song = qqListeningSong else { return }
        let qqSegment = cappedPlayed - qqReportedSeconds
        guard qqSegment >= minimumSegment else { return }
        let firstForSession = qqReportedSeconds == 0
        qqReportedSeconds += qqSegment
        let segment = QQReportSegment(
            song: song, seconds: qqSegment, interrupted: !completed,
            firstForSession: firstForSession, streamVKey: qqStreamVKey,
            servedOfficialQQ: qqServedOfficialQQ, isTrial: qqStreamIsTrial)
        Task {
            await QQDurationReporter.shared.reportSegment(segment)
        }
    }

    /// 起播捕获汽水上报上下文（三边同报）：汽水曲目
    /// 直接取其原生 ID；非汽水曲目且汽水已登录时，
    /// 先查 ID 映射缓存（命中直接构造汽水曲目），
    /// 未命中异步严格匹配同录音汽水曲目并写回缓存。
    /// 匹配不上只报本平台（网易/QQ 照常），不编造。
    private func captureQishuiListeningContext(track: Track) {
        let platform = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
        if ["qs", "qishui"].contains(platform) {
            applyQishuiListeningContext(from: track, originalTrack: track)
            return
        }
        guard OfficialCollectionsService.isLoggedIn(.qs) else { return }
        let keys = CyanicLyricIDMapping.reportKeys(
            source: track.source ?? track.sourceMetadata["source"],
            songmid: track.sourceMetadata["songmid"],
            numericID: track.id, title: track.name,
            artist: track.artists.first?.name ?? "",
            durationSeconds: max(0, track.durationMS / 1_000))
        if let cachedID = CyanicLyricIDMapping.shared.qishuiID(forKeys: keys) {
            var matched = track
            var metadata = matched.sourceMetadata
            metadata["songmid"] = cachedID
            metadata["source"] = "qs"
            metadata["plugin_source"] = "qishui"
            matched = matched.withSource("qs", metadata: metadata)
            applyQishuiListeningContext(from: matched, originalTrack: track)
            return
        }
        qishuiContextMatchTask?.cancel()
        let playbackKey = track.playbackKey
        qishuiContextMatchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: TrackChangeSlice.scrobbleStart)
            guard !Task.isCancelled, let self,
                  self.currentTrack?.playbackKey == playbackKey,
                  self.qishuiListeningTrack == nil else { return }
            guard let matched = await LXCatalogService.matchingTrack(track, on: "qs")
            else { return }
            guard !Task.isCancelled,
                  self.currentTrack?.playbackKey == playbackKey,
                  self.qishuiListeningTrack == nil else { return }
            if let qishuiID = matched.sourceMetadata["songmid"],
               !qishuiID.isEmpty {
                CyanicLyricIDMapping.shared.recordQishuiID(qishuiID, forKeys: keys)
            }
            self.applyQishuiListeningContext(from: matched, originalTrack: track)
        }
    }

    private func applyQishuiListeningContext(from qishuiTrack: Track,
                                             originalTrack: Track) {
        let trackID = (qishuiTrack.sourceMetadata["songmid"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trackID.isEmpty else { return }
        // 同曲只刷新曲目不清账（与 QQ 同口径防双计）。
        if qishuiListeningTrack?.sourceMetadata["songmid"] != trackID {
            qishuiReportedSeconds = 0
        }
        qishuiListeningTrack = qishuiTrack
        _ = originalTrack
    }

    /// 段结算分发汽水上报：增量秒数、段 ID 新生成，
    /// 上报器内部待补/退避/去重，失败不阻塞播放链。
    private func dispatchQishuiSegment(cappedPlayed: Int,
                                       minimumSegment: Int,
                                       completed: Bool) {
        guard let qishuiTrack = qishuiListeningTrack else { return }
        let segmentSeconds = cappedPlayed - qishuiReportedSeconds
        guard segmentSeconds >= minimumSegment else { return }
        let firstForSession = qishuiReportedSeconds == 0
        qishuiReportedSeconds += segmentSeconds
        let trackID = qishuiTrack.sourceMetadata["songmid"] ?? ""
        guard !trackID.isEmpty else { return }
        let segment = QishuiReportSegment(
            id: UUID(), trackID: trackID, title: qishuiTrack.name,
            artistNames: qishuiTrack.artists.map(\.name),
            albumName: qishuiTrack.album.name,
            albumID: qishuiTrack.sourceMetadata["albumId"],
            coverURL: qishuiTrack.album.picUrl,
            durationSeconds: max(0, qishuiTrack.durationMS / 1_000),
            seconds: segmentSeconds, completed: completed,
            firstForSession: firstForSession, startSent: false,
            queuedAt: Date(), attemptCount: 0, nextAttemptAt: .distantPast)
        Task {
            await QishuiDurationReporter.shared.reportSegment(segment)
        }
    }

    private func updateListeningTime() {
        let now = ProcessInfo.processInfo.systemUptime
        if let anchor = listeningAnchor {
            listeningSeconds += max(0, now - anchor)
        }
        listeningAnchor = !scrobbled && isPlaying && !seekInFlight
            && backendIsRenderingAudio ? now : nil
    }

    private func beginListeningStart(track: Track) {
        guard !startScrobbled else { return }
        // QQ 上报上下文独立于网易云登录门捕获（fix170）：
        // 只登录 QQ 时 QQ 段照常上报。
        captureQQListeningContext(track: track)
        captureQishuiListeningContext(track: track)
        guard AccountStore.shared.isLoggedIn else {
            ListeningSyncStore.shared.markSignedOut()
            return
        }
        startScrobbled = true
        let queueSourceID = source.sourceID
        let previousFinish = listeningFinishTask
        let previousStart = listeningStartTask
        listeningStartTask = Task { [weak self] in
            await previousFinish?.value
            _ = await previousStart?.value
            // 切歌分片（#138 P8）：打卡开始延后到出声
            // 后分片执行；与上一首收尾的链式顺序
            // （先收尾、后开始）与上报内容不变。
            try? await Task.sleep(for: TrackChangeSlice.scrobbleStart)
            guard !Task.isCancelled, let self else { return nil }
#if os(iOS)
            guard let neteaseTrack = await self.neteaseScrobbleTarget(for: track) else {
                return nil
            }
#else
            let neteaseTrack = track
#endif
            let tier = self.currentServedQuality ?? self.requestedQualityTier ?? .exhigh
            let song = self.ncblSong(for: neteaseTrack, queueSourceID: queueSourceID, tier: tier)
            var context = ListeningSegmentContext(
                song: song,
                trackID: neteaseTrack.id,
                sourceID: song.sourceID,
                track: neteaseTrack, quality: tier,
                startAccepted: false)
            // Built-in NCBL is the only reporter (fix170
            // restore): the `_plv` start goes through
            // NeteaseNCBLReporter regardless of plugin state,
            // and segment events are never dispatched to the
            // plugin. A transport failure may follow a
            // successful server write; do not retry the start.
            context.startAccepted = await NeteaseNCBLReporter.reportStart(song: song)
            self.listeningStartAccepted = context.startAccepted
            // Carry the resolved payload so a later finish never
            // reads state a track change has already reset.
            return context
        }
    }

    private func syncListeningFinish(seconds: Int, interrupted: Bool, final: Bool) {
        guard startScrobbled, let startTask = listeningStartTask else { return }
        listeningFinishTask = Task { [weak self] in
            guard let context = await startTask.value else {
                ListeningSyncStore.shared.recordFailure()
                return
            }
            // 切歌分片（#138 P8）：打卡收尾的网络上报
            // 延后分片执行；段捕获与上报口径不变，只
            // 改上报时机。暂停收尾不走分片睡眠，收尾
            // 预算由后台收尾统一管理（fix222 第 16 项）。
            if self?.isPlaying == true {
                try? await Task.sleep(for: TrackChangeSlice.scrobbleFinish)
            }
            guard AccountStore.shared.isLoggedIn else {
                ListeningSyncStore.shared.markSignedOut()
                return
            }
            guard let self else { return }
            var segment = PendingScrobbleSegment(
                context: context, seconds: seconds, interrupted: interrupted)
            segment.startAccepted = self.listeningStartAccepted
            // fix222 item 16: persist before any send, so
            // the segment survives process death; the
            // flush removes it only on acceptance.
            self.queuePendingScrobbleSegment(segment)
            if self.isPlaying {
                await self.flushReportingQueue(deadline: nil)
            } else {
                self.startBackgroundTail(reason: "上报收尾")
            }
        }
    }

    /// Flushes the persisted NCBL queue (and the QQ
    /// reporter's pending queue) in order. Each segment
    /// gets one attempt plus one silent retry when the
    /// budget allows; failures stay queued. With a
    /// deadline (background tail) the flush stops at
    /// the budget and the remainder waits for the next
    /// playback period or wake — execution is capped,
    /// data is not dropped (fix222 item 16).
    private func flushReportingQueue(deadline: Date?) async {
        guard !reportingFlushInFlight else { return }
        reportingFlushInFlight = true
        defer { reportingFlushInFlight = false }
        loadPendingScrobbleSegmentsIfNeeded()
        let flushStartedAt = Date()
#if os(iOS)
        // During playback the flush holds its own short
        // assertion; under the tail the tail's assertion
        // covers it.
        let assertion = deadline == nil
            ? UIApplication.shared.beginBackgroundTask(
                withName: "ListeningFinish", expirationHandler: nil)
            : .invalid
        defer {
            if assertion != .invalid {
                UIApplication.shared.endBackgroundTask(assertion)
            }
        }
#endif
        // fix223 B3: only due segments are attempted
        // (backoff not yet expired), at most
        // `scrobbleFlushRoundLimit` per round; the
        // rest stay persisted for a later flush. The
        // old shape re-sent the whole queue on every
        // settle plus a 3 s silent retry, which a
        // failure day amplified to ~44 requests per
        // track. No user-facing toast for a stats
        // sync either way.
        let now = Date()
        let dueSegments = pendingScrobbleSegments.filter { $0.nextAttemptAt <= now }
        let roundSegments = Array(dueSegments.prefix(Self.scrobbleFlushRoundLimit))
        let backoffSkipped = pendingScrobbleSegments.count - dueSegments.count
        let roundSkipped = dueSegments.count - roundSegments.count
        if backoffSkipped > 0 || roundSkipped > 0 {
            DiagnosticLogStore.shared.append(
                level: .info, category: "网易云时长",
                message: "待补报退避跳过",
                detail: "本轮尝试 \(roundSegments.count) 段，退避中跳过 \(backoffSkipped) 段，超单轮上限顺延 \(roundSkipped) 段",
                runCategory: .network)
        }
        var acceptedThisFlush = 0
        for queued in roundSegments {
            if Task.isCancelled { break }
            if let deadline, Date() >= deadline { break }
            guard let index = pendingScrobbleSegments.firstIndex(
                where: { $0.id == queued.id }) else { continue }
            var segment = pendingScrobbleSegments[index]
            let outcome = await reportListeningSegment(&segment)
            if outcome != .failed {
                removePendingScrobbleSegment(id: segment.id)
                ListeningSyncStore.shared.record(seconds: segment.seconds)
                addDailyReportedSeconds(segment.seconds)
                acceptedThisFlush += 1
                scheduleNCBLReadback(song: segment.song)
            } else {
                segment.attemptCount += 1
                let delay = min(
                    Self.scrobbleRetryBackoffBase
                        * pow(2, Double(segment.attemptCount - 1)),
                    Self.scrobbleRetryBackoffCap)
                segment.nextAttemptAt = Date().addingTimeInterval(delay)
                updatePendingScrobbleSegment(segment)
                ListeningSyncStore.shared.recordFailure()
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "网易云时长",
                    message: "听歌时长上报未确认，已排队待补报",
                    detail: "trackID=\(segment.trackID) sourceId=\(segment.sourceID) seconds=\(segment.seconds) interrupted=\(segment.interrupted) 第 \(segment.attemptCount) 次失败，\(Int(delay)) 秒后重试", runCategory: .network)
            }
        }
        await QQDurationReporter.shared.flushPendingForTail(deadline: deadline)
        await QishuiDurationReporter.shared.flushPendingForTail(deadline: deadline)
        // fix223 B2 merge: when this flush accepted a
        // segment, its readback fetches the weekly
        // ranking and applies it to the account page
        // (`applyRemoteRecords`), so the separate
        // refresh fetch only runs when no readback
        // is coming (queue already empty / all
        // backoff-skipped with nothing accepted).
        if acceptedThisFlush == 0,
           pendingScrobbleSegments.isEmpty,
           deadline == nil || Date().addingTimeInterval(10) < deadline!,
           let uid = AccountStore.shared.profile?.userId {
            await ListeningSyncStore.shared.refreshRemoteRecords(uid: uid)
        }
        let flushSeconds = Date().timeIntervalSince(flushStartedAt)
        if flushSeconds > 0.5 {
            BatteryUsageStore.shared.recordBGTask(
                bucket: .reporting, seconds: flushSeconds)
        }
    }

    // MARK: - Background tail (fix222 item 16)

    /// Merged non-playback tail: reporting flush first,
    /// then in-flight analysis may finish inside the
    /// remaining budget, then cache maintenance — one
    /// assertion, 60 s total. Work past the budget
    /// defers: reporting segments stay in the persisted
    /// queue, analysis keeps its per-segment cache, so
    /// the cap bounds execution time, never data.
    /// Playback stopped (fix222 lifecycle audit):
    /// every prefetch-class task ends here instead of
    /// running out its own deadline — LX pre-resolves,
    /// the next-track pre-resolve ladder, AutoMix
    /// preparation and the cover prefetch. Finished
    /// work survives (prepared sources, cached
    /// analyses, partial downloads); only in-flight
    /// execution stops. The maintenance rings
    /// (position ticker, lyric sampling) exit on
    /// their idle condition within a tick.
    private func notePlaybackStoppedForLifecycle() {
#if os(iOS)
        LXHostCoordinator.shared.cancelAllPreResolves()
#endif
        preResolveTask?.cancel()
        preResolveTask = nil
        preResolveTargetKey = nil
        autoMixCoordinator.cancelPreparation()
        NowPlayingManager.shared.cancelNextTrackPrefetch()
    }

    private func startBackgroundTail(reason: String) {
        guard !isPlaying, backgroundTailTask == nil else { return }
        TaskLifecycleLedger.shared.begin("backgroundTail")
        let deadline = Date().addingTimeInterval(60)
        backgroundTailDeadline = deadline
#if os(iOS)
        backgroundTailAssertion = UIApplication.shared.beginBackgroundTask(
            withName: "BackgroundTail"
        ) { [weak self] in
            Task { @MainActor in
                self?.finishBackgroundTail(reason: "系统到期")
            }
        }
#endif
        DiagnosticLogStore.shared.append(
            level: .info, category: "后台衔接",
            message: "后台收尾开始（60 秒预算）",
            detail: "原因：\(reason)", runCategory: .background)
        backgroundTailTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.flushReportingQueue(deadline: deadline)
            if Task.isCancelled { return }
            // fix223 B2: the readback batch is part
            // of the tail budget — it gets the
            // remaining window to land its +5 s
            // round, then `finishBackgroundTail`
            // cancels it into the unconfirmed
            // terminal state instead of letting its
            // sleeps outlive the assertion.
            while Date() < deadline, self.readbackTask != nil {
                try? await Task.sleep(for: .milliseconds(500))
                if Task.isCancelled { return }
            }
            let analysisStartedAt = Date()
            while Date() < deadline,
                  BatteryUsageStore.memoryContextFlags.analysisActive {
                try? await Task.sleep(for: .milliseconds(500))
                if Task.isCancelled { return }
            }
            if BatteryUsageStore.memoryContextFlags.analysisActive {
                // Budget spent: stop the analysis; its
                // finished segments stay cached for the
                // next run.
                self.autoMixCoordinator.cancelPreparation()
                self.orderWarmTask?.cancel()
            }
            let analysisSeconds = Date().timeIntervalSince(analysisStartedAt)
            if analysisSeconds > 0.5 {
                BatteryUsageStore.shared.recordBGTask(
                    bucket: .analysis, seconds: analysisSeconds)
            }
            if Date() < deadline {
                let maintenanceStartedAt = Date()
#if os(iOS)
                await MusicCacheManager.shared.sweepExpiredPartials()
#endif
                let maintenanceSeconds =
                    Date().timeIntervalSince(maintenanceStartedAt)
                if maintenanceSeconds > 0.5 {
                    BatteryUsageStore.shared.recordBGTask(
                        bucket: .maintenance,
                        seconds: maintenanceSeconds)
                }
            }
            self.finishBackgroundTail(reason: reason)
        }
    }

    private func finishBackgroundTail(reason: String, cancelReadback: Bool = true) {
        if backgroundTailTask != nil {
            TaskLifecycleLedger.shared.end("backgroundTail")
        }
        backgroundTailTask?.cancel()
        backgroundTailTask = nil
        backgroundTailDeadline = nil
        // fix223 B2: budget spent — the readback
        // batch ends as unconfirmed (its sleeps
        // throw on cancel and log the terminal
        // line); queued songs are dropped with it.
        // Confirmation is diagnostic only, so no
        // accounting rides on this. On playback
        // resume the batch survives instead: the
        // tail budget lifts and it confirms under
        // playback.
        if cancelReadback {
            readbackTask?.cancel()
            readbackTask = nil
            readbackPendingSongs = []
        }
#if os(iOS)
        if backgroundTailAssertion != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTailAssertion)
            backgroundTailAssertion = .invalid
        }
#endif
        DiagnosticLogStore.shared.append(
            level: .info, category: "后台衔接",
            message: "后台收尾结束",
            detail: "原因：\(reason)", runCategory: .background)
    }

    /// Playback resumed: the tail's assertion is no
    /// longer needed; queued reporting flushes under
    /// playback instead.
    private func cancelBackgroundTailForPlayback() {
        guard backgroundTailTask != nil else { return }
        finishBackgroundTail(reason: "恢复播放", cancelReadback: false)
        Task { @MainActor [weak self] in
            // The cancelled tail flush unwinds first;
            // then the playback flush takes over.
            for _ in 0..<20 {
                guard let self, self.reportingFlushInFlight else { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            await self?.flushReportingQueue(deadline: nil)
        }
    }

    /// Queues one accepted segment for batched
    /// readback confirmation (fix223 B2). Songs
    /// arriving while a batch is confirming join
    /// the next batch; the same trackID never
    /// queues twice, so pause-settle segments of
    /// one track share one confirmation. When the
    /// batch's weekly fetch could not be applied
    /// (fetch failure) and no background tail is
    /// budgeting the work, one fallback
    /// `refreshRemoteRecords` keeps the account
    /// page current — the merge never leaves it
    /// staler than the old separate fetch did.
    private func scheduleNCBLReadback(song: NeteaseNCBLSong) {
        if !readbackPendingSongs.contains(where: { $0.trackID == song.trackID }) {
            readbackPendingSongs.append(song)
        }
        guard readbackTask == nil else { return }
        readbackTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !self.readbackPendingSongs.isEmpty, !Task.isCancelled {
                let batch = self.readbackPendingSongs
                self.readbackPendingSongs = []
                let outcome = await NeteaseNCBLReporter.confirmReadback(
                    songs: batch,
                    deadline: { [weak self] in self?.backgroundTailDeadline })
                if !outcome.appliedWeekly,
                   !Task.isCancelled,
                   self.backgroundTailDeadline == nil,
                   let uid = AccountStore.shared.profile?.userId {
                    await ListeningSyncStore.shared.refreshRemoteRecords(uid: uid)
                }
            }
            self.readbackTask = nil
        }
    }

    /// Settles one segment through the built-in NCBL
    /// reporter (fix170 restore: the only reporter). The
    /// host keeps the segment accounting (media cap, 24 h
    /// ceiling, pending queue); the wire is the `_pld`
    /// settle record, and the reporter's readback poll logs
    /// the 已接收/已入账确认 outcome off the settle chain.
    /// Segments already in the pending queue settle through
    /// this same built-in channel — one segment, one
    /// reporter, never both.
    private func reportListeningSegment(_ segment: inout PendingScrobbleSegment) async -> ListeningReportOutcome {
        // `_plv` 开始未被接收时 settle 前补发一次
        // （fix170 复核建议）：重复 `_plv` 无害，避免
        // 无开始配对的裸 `_pld` 入账口径漂移；补发
        // 后回写 startAccepted，待补段下轮不重复补发。
        if !segment.startAccepted {
            segment.startAccepted = await NeteaseNCBLReporter.reportStart(song: segment.song)
        }
        let outcome = await NeteaseNCBLReporter.reportFinish(
            song: segment.song, playedSeconds: segment.seconds,
            interrupted: segment.interrupted)
        return outcome == .failed ? .failed : .accepted
    }

    private static var pendingScrobbleFileURL: URL {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return support
            .appendingPathComponent("EchoMusic", isDirectory: true)
            .appendingPathComponent("pending-scrobble.json")
    }

    private func loadPendingScrobbleSegmentsIfNeeded() {
        guard !pendingScrobbleLoaded else { return }
        pendingScrobbleLoaded = true
        guard let data = try? Data(contentsOf: Self.pendingScrobbleFileURL),
              let restored = try? JSONDecoder().decode(
                [PersistedScrobbleSegment].self, from: data)
        else { return }
        pendingScrobbleSegments = restored.map {
            PendingScrobbleSegment(restored: $0)
        }
        prunePendingScrobbleSegments()
    }

    private func persistPendingScrobbleSegments() {
        let url = Self.pendingScrobbleFileURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        let persisted = pendingScrobbleSegments.map(\.persisted)
        if let data = try? JSONEncoder().encode(persisted) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Bounds the persisted queue by age and count
    /// (fix222 item 16): segments older than 7 days
    /// are dropped with a log line (a settle that old
    /// no longer pairs with a live session), and the
    /// queue caps at 100 segments.
    private func prunePendingScrobbleSegments() {
        let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
        let before = pendingScrobbleSegments.count
        pendingScrobbleSegments.removeAll { $0.queuedAt < cutoff }
        if pendingScrobbleSegments.count > 100 {
            pendingScrobbleSegments.removeFirst(
                pendingScrobbleSegments.count - 100)
        }
        if pendingScrobbleSegments.count != before {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "网易云时长",
                message: "待补报队列修剪",
                detail: "修剪前 \(before) 段，修剪后 \(pendingScrobbleSegments.count) 段",
                runCategory: .network)
            persistPendingScrobbleSegments()
        }
    }

    private func queuePendingScrobbleSegment(_ segment: PendingScrobbleSegment) {
        loadPendingScrobbleSegmentsIfNeeded()
        pendingScrobbleSegments.append(segment)
        prunePendingScrobbleSegments()
        persistPendingScrobbleSegments()
    }

    private func updatePendingScrobbleSegment(_ segment: PendingScrobbleSegment) {
        guard let index = pendingScrobbleSegments.firstIndex(
            where: { $0.id == segment.id }) else { return }
        pendingScrobbleSegments[index] = segment
        persistPendingScrobbleSegments()
    }

    private func removePendingScrobbleSegment(id: UUID) {
        pendingScrobbleSegments.removeAll { $0.id == id }
        persistPendingScrobbleSegments()
    }

    // MARK: - Daily reporting ceiling

    /// The official ledger credits at most 24 hours per day.
    /// Track the seconds already accepted today (Asia/Shanghai)
    /// so reporting never crosses that ceiling; segments beyond
    /// it are truncated, and fully-exhausted days skip reporting.
    private static let dailyReportedSecondsLimit = 24 * 3_600

    private func dailyReportedSeconds() -> Int {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: "netease.ncblDailyDate") == Self.dailyDateKey() else {
            return 0
        }
        return defaults.integer(forKey: "netease.ncblDailySeconds")
    }

    private func addDailyReportedSeconds(_ seconds: Int) {
        let defaults = UserDefaults.standard
        // 先读后写（fix170 复核 S3）：日期不符时
        // dailyReportedSeconds() 返回 0，避免昨日秒
        // 数结转进今日台账提前误触 24h 上限。
        let current = dailyReportedSeconds()
        defaults.set(Self.dailyDateKey(), forKey: "netease.ncblDailyDate")
        defaults.set(current + seconds, forKey: "netease.ncblDailySeconds")
    }

    private static func dailyDateKey() -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        let parts = calendar.dateComponents([.year, .month, .day], from: Date())
        return "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }

    /// Reports the not-yet-reported listening segment. `completed` marks
    /// a natural track end (`playend`); skips and pauses report the
    /// actual elapsed segment as `interrupt`, matching the official
    /// client. `final` closes the session (track end / track change);
    /// pause settles keep it open for resume.
    private func scrobbleIfNeeded(completed: Bool, final: Bool = true) {
        updateListeningTime()
        guard let track = currentTrack, !scrobbled else { return }
        let played = Int(listeningSeconds)
        let total = Int(duration.rounded())
        // 实际收听累计仍以当前媒体长度为上限，避免重复定位造成超长上报。
        let mediaSeconds = autoMixEngine.playbackDuration(
            referenceDuration: track.duration) ?? 0
        let cap = mediaSeconds.isFinite && mediaSeconds > 1 ? mediaSeconds : duration
        let cappedPlayed: Int
        if cap > 0 {
            let ceiling = Int(cap.rounded())
            cappedPlayed = min(played, ceiling)
        } else {
            cappedPlayed = played
        }
        let segment = cappedPlayed - listeningReportedSeconds
        // 误触级短听不报；播完的尾段哪怕只有几秒也如实上报。
        let minimumSegment = completed ? 1 : 5
        guard segment >= minimumSegment, cappedPlayed < 3 * 3600 else {
            if final { scrobbled = true }
            return
        }
        // QQ 段分发（fix170）：在 NCBL 每日额度门之前，
        // QQ 上报不被网易云额度耗尽连带跳过。
        dispatchQQSegment(cappedPlayed: cappedPlayed,
                          minimumSegment: minimumSegment, completed: completed)
        // 汽水段分发（三边同报）：与 QQ 同位置，
        // 不被网易云每日额度门连带跳过。
        dispatchQishuiSegment(cappedPlayed: cappedPlayed,
                              minimumSegment: minimumSegment, completed: completed)
        // 官方每日收听时长上限 24 小时：本段按今日剩余额度截断，
        // 额度耗尽则整段不报（只记诊断日志，不阻塞播放）。
        let dailyAllowance = Self.dailyReportedSecondsLimit - dailyReportedSeconds()
        guard dailyAllowance > 0 else {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "网易云时长",
                message: "今日上报已达 24 小时上限，跳过本段",
                detail: "trackID=\(track.id) segment=\(segment)", runCategory: .network)
            listeningReportedSeconds += segment
            if final {
                scrobbled = true
                listeningAnchor = nil
            }
            return
        }
        let reportSegment = min(segment, dailyAllowance)
        // 把「曲库时长 / 实际音频时长 / 上报秒数」写进日志：用户反馈
        // 「时长没加」时，可以直接看出是媒体只有 30 秒还是上报被拒。
        DiagnosticLogStore.shared.append(
            level: .info, category: "网易云时长",
            message: "准备上报《\(track.name)》\(reportSegment) 秒",
            detail: [
                "已播放：\(played) 秒",
                "本段上报：\(reportSegment) 秒（此前已报 \(listeningReportedSeconds) 秒）",
                "曲库时长：\(total) 秒",
                String(format: "实际音频：%.1f 秒", mediaSeconds),
                "是否播完：\(completed ? "是" : "否")",
                "歌曲平台：\(track.source ?? "wy")",
            ].joined(separator: "\n"), runCategory: .network)
        listeningReportedSeconds += segment
        if final {
            scrobbled = true
            listeningAnchor = nil
        }
        syncListeningFinish(seconds: reportSegment, interrupted: !completed, final: final)
    }

    // MARK: - Persistence

    private static let recentContextsLimit = 6
    private static let recentTracksLimit = 100

    private func recordRecent(_ context: PlayContext) {
        recentContexts.removeAll { $0 == context }
        recentContexts.insert(context, at: 0)
        if recentContexts.count > Self.recentContextsLimit {
            recentContexts.removeLast(recentContexts.count - Self.recentContextsLimit)
        }
        // Recents ride the full-state snapshot; some
        // callers (startFM) mutate the queue without a
        // persistState() of their own, so mark dirty
        // here and let the periodic flush land it (H37).
        statePersistDirty = true
    }

    private func recordRecentTrack(_ track: Track) {
        recentTracks.removeAll { $0.playbackKey == track.playbackKey }
        recentTracks.insert(track, at: 0)
        if recentTracks.count > Self.recentTracksLimit {
            recentTracks.removeLast(recentTracks.count - Self.recentTracksLimit)
        }
        statePersistDirty = true
    }

    /// Reloads a place from the recents list and starts playing it again.
    func play(context: PlayContext) {
        // Personal FM is a stream, not a fixed list — restart it in place.
        guard context.kind != .fm else { return startFM() }
        Task {
            do {
                guard let resolved = try await resolve(context) else { return }
                play(tracks: resolved.tracks, source: resolved.source, context: context)
            } catch {
                FeedbackCenter.shared.show(error.localizedDescription, kind: .failure)
            }
        }
    }

    // CarPlay uses the same context resolver as the in-app queue. Keeping this
    // internal avoids a second playback pipeline while leaving the method out
    // of the public package API.
    func resolve(_ context: PlayContext) async throws -> (tracks: [Track], source: PlaySource)? {
        // #137 C10：LX 上下文按平台重载（调用既有
        // LXCatalogService，不动各平台接口实现）；
        // source 保持 .none——PlaySource 的数值 id
        // 只服务网易云听歌上报，LX 曲目不冒充。
        if let platformRaw = context.platform,
           let platform = LXCatalogPlatform(rawValue: platformRaw),
           platform != .wy {
            switch context.kind {
            case .playlist:
                guard let providerID = context.providerID else { return nil }
                // QQ 歌手漫游 Star Mix 重载（fix171）：
                // "radio:<id>" 拉电台新一批歌曲。
                if providerID.hasPrefix("radio:") {
                    let tracks = try await LXCatalogService.qqRadioTracks(
                        id: String(providerID.dropFirst("radio:".count)))
                    return (tracks, .none)
                }
                let detail = try await LXCatalogService.playlistDetail(
                    source: platform, id: providerID)
                return (detail.tracks, .none)
            case .album:
                let tracks = try await LXCatalogService.albumTracks(
                    source: platform, albumID: context.providerID,
                    name: context.name, artistName: context.artistName ?? "")
                return (tracks, .none)
            case .daily:
                // 每日推荐按平台重载（fix170）：QQ 上下文
                // 拉 QQ 每日 30 首，不串网易云数据。
                let tracks = try await LXCatalogService.dailyRecommendSongs(platform: platform)
                return (tracks, .daily)
            case .heartbeat where platform == .tx:
                // QQ 心动重载拉官方沉浸刷歌流（fix170）。
                let tracks = try await LXCatalogService.immersiveStreamTracks(platform: .tx)
                return (tracks, .none)
            default:
                return nil
            }
        }
        switch context.kind {
        case .fm:
            return nil
        case .album:
            return (try await LXCatalogService.albumTracks(
                source: .wy, albumID: String(context.id),
                name: context.name, artistName: context.artistName ?? ""), .album(context.id))
        case .artist:
            return (try await LXCatalogService.artistTracks(
                source: .wy, id: String(context.id)), .artist(context.id))
        case .daily:
            // Daily songs ride the catalogue funnel (the
            // NetEase plugin supplies them; no plugin, no data).
            let tracks = try await LXCatalogService.dailySongs()
                .map { $0.normalizedForLXPlayback() }
            return (tracks, .daily)
        case .cloud:
            let songs = try await LXCatalogService.cloudSongs().data?.compactMap(\.simpleSong) ?? []
            return (songs, .cloud)
        case .recents:
            return (recentTracks, .none)
        case .heartbeat:
            // Regenerated from a fresh seed, the same way the Home card does it.
            guard let liked = AccountStore.shared.likedSongsPlaylist,
                  let seed = AccountStore.shared.likedTrackIDs.randomElement() else { return nil }
            // Heartbeat rides the catalogue funnel; the seed
            // track resolves through the funnel too, with an
            // id-only stand-in when details cannot load (the
            // funnel keys the seed off the id alone).
            let seedDetails = try? await LXCatalogService.songDetails(ids: [seed])
            let seedTrack = seedDetails?.first
                ?? Track(id: seed, name: "", artists: [],
                         album: AlbumRef(id: 0, name: "", picUrl: nil),
                         durationMS: 0, source: "wy")
            let tracks = try await LXCatalogService.intelligenceList(
                track: seedTrack, playlistID: liked.id)
            return (tracks, .playlist(liked.id))
        case .playlist:
            let response = try await LXCatalogService.playlistDetail(playlistID: context.id)
            var tracks = response.playlist.tracks
            // The funnel's playlist completion already fills every
            // resolvable track in trackIds order. Fetch only ids
            // still missing (entries the detail payload could not
            // resolve) and merge them back in trackIds order.
            let have = Set(tracks.map(\.id))
            let missing = response.playlist.trackIds.map(\.id).filter { !have.contains($0) }
            if !missing.isEmpty,
               let more = try? await LXCatalogService.songDetails(ids: missing) {
                var byID = Dictionary(
                    tracks.map { ($0.id, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                for song in more { byID[song.id] = song }
                tracks = response.playlist.trackIds.map(\.id).compactMap { byID[$0] }
            }
            return (tracks, .playlist(context.id))
        }
    }

    private struct PersistedState: Codable, Sendable {
        var queue: [Track]
        var currentID: Int?
        var currentKey: String?
        var repeatMode: String
        var shuffle: Bool
        /// Effective order (queue indices), current position in
        /// it, and pending play-next entries. Optional so state
        /// files from before the index-based queue still decode;
        /// restore rebuilds the order when they are absent.
        var effectiveOrder: [Int]? = nil
        var currentPosition: Int? = nil
        var playNextIndices: [Int]? = nil
        /// Optional so state files written before recents existed still decode.
        var recentContexts: [PlayContext]?
        var recentTracks: [Track]?
        var currentTime: TimeInterval?
        /// fix194：队列归属标记随状态恢复——此前心动/
        /// Star Mix 标记只存内存，崩溃重启后恢复的
        /// 心动队列失去续拉归属（开关门+标记丢失叠
        /// 加停播）。可选字段保旧状态文件可解码。
        var sourceKind: String? = nil
        var sourceID: Int? = nil
        var heartbeatPlatformRaw: String? = nil
        var heartbeatPlaylistID: Int? = nil
        var starMixRadioID: String? = nil
    }

    /// Lightweight per-second position record. The full state snapshot
    /// encodes up to 1000 tracks off-actor every 5 s, so a force-quit
    /// can restore a position several seconds stale (or lose the
    /// in-flight write entirely). This tiny file is written
    /// synchronously every second while playing and wins over the
    /// snapshot's `currentTime` when it names the restored track.
    private struct PersistedPosition: Codable, Sendable {
        var key: String
        var time: TimeInterval
        var at: TimeInterval
    }

    /// 冷启动单曲快照：只存当前曲目一首，冷启动时同步解码
    /// 赋值，让 currentTrack 在首帧前就绪——迷你栏首帧即挂载
    /// （不再等后台解码完整队列后迟到挂载、偶发不出现），
    /// zoom 源也随之在场。进度仍以每秒位置文件为准（更新鲜），
    /// 快照里的 time 只作位置文件缺失时的兜底。
    private struct PersistedLastTrack: Codable, Sendable {
        var track: Track
        var time: TimeInterval
        var at: TimeInterval
    }

    /// 位置落盘的串行后台队列（性能治理，审计 #8）：每秒
    /// tick 的编码+原子写移出主线程；暂停/切歌/进后台/
    /// seek 落地等即时保存点仍同步写，恢复语义不变。
    private static let positionPersistQueue = DispatchQueue(
        label: "moumusic.player.position-persist", qos: .utility)

    /// 完整状态落盘的串行后台队列：与签名跳过配套，
    /// 保证多次 persistState 的编码+原子写按调用序落地，
    /// 旧写不会盖掉新写后被签名跳过而粘滞。
    private static let statePersistQueue = DispatchQueue(
        label: "moumusic.player.state-persist", qos: .utility)

    private func persistPosition(_ value: TimeInterval, synchronous: Bool = true) {
        guard let track = currentTrack, value.isFinite, value >= 0 else { return }
        // 曲目变化时同步刷新单曲快照（冷启动同步恢复用）；
        // 同曲每秒落盘不重复写。
        if lastSnapshotKey != track.playbackKey {
            persistLastTrackSnapshot(track: track, time: value)
        }
        lastPositionPersistAt = Date()
        let record = PersistedPosition(
            key: track.playbackKey,
            time: value,
            at: Date().timeIntervalSince1970
        )
        let url = Self.positionFileURL
        if synchronous {
            // 同步点也走同一串行队列并等它落地：与在途的
            // tick 异步写保持先后序，旧位置不会盖掉新位置。
            Self.positionPersistQueue.sync {
                guard let data = try? JSONEncoder().encode(record) else { return }
                try? data.write(to: url, options: .atomic)
            }
        } else {
            Self.positionPersistQueue.async {
                guard let data = try? JSONEncoder().encode(record) else { return }
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    /// 落盘路径只算一次：此前计算属性每次访问都执行
    /// createDirectory，每秒落盘路径上多一次目录操作。
    private static let supportDirectoryURL: URL = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kumone", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return support
    }()

    private static let positionFileURL: URL =
        supportDirectoryURL.appendingPathComponent("player-position.json")

    private static let lastTrackFileURL: URL =
        supportDirectoryURL.appendingPathComponent("player-last-track.json")

    /// 同步写单曲快照（编码一首歌的开销可忽略）：完整状态
    /// 落盘与曲目变化时都走这里，保证冷启动同步恢复读到的
    /// 永远是最近一首。
    private func persistLastTrackSnapshot(track: Track, time: TimeInterval) {
        lastSnapshotKey = track.playbackKey
        let snapshot = PersistedLastTrack(
            track: track,
            time: time,
            at: Date().timeIntervalSince1970
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: Self.lastTrackFileURL, options: .atomic)
    }

    /// Structural-mutation save: marks the full state
    /// dirty and flushes it now. Every queue/order/
    /// mode mutation site already calls this; the
    /// periodic save goes through
    /// `flushPersistedStateIfDirty` instead (H37).
    private func persistState() {
        statePersistDirty = true
        flushPersistedStateIfDirty()
    }

    private func flushPersistedStateIfDirty() {
        // Heat fix H37: dirty-flag driven. The periodic
        // 5 s save used to hash up to 1000 playback keys
        // on the main actor just to discover nothing
        // changed, and the progress/30 bucket in the
        // signature forced a full re-encode + atomic
        // write every 30 s of playback. The bucket is
        // gone (exact position lives in the position
        // file, which restore prefers; the snapshot's
        // currentTime is only a fallback), the queue/
        // recents hash is integer-only (id + duration,
        // no playbackKey string construction), and the
        // whole computation only runs when a structural
        // mutation marked the state dirty.
        guard statePersistDirty else { return }
        statePersistDirty = false
        var hasher = Hasher()
        hasher.combine(queue.count)
        var queueFingerprint: UInt64 = 0
        for track in queue.prefix(1000) {
            queueFingerprint = queueFingerprint &* 1_099_511_628_211
                &+ UInt64(bitPattern: Int64(track.id)) &* 31
                &+ UInt64(bitPattern: Int64(track.durationMS))
            // Identity beyond id+duration: NetEase and QQ reuse
            // numeric ids, so mix the platform and provider id
            // (the playbackKey components) or a same-id swap
            // would leave the signature unchanged and the edit
            // would never reach disk.
            queueFingerprint = queueFingerprint &* 1_099_511_628_211
                &+ UInt64(bitPattern: Int64(track.playbackKey.hashValue))
        }
        hasher.combine(queueFingerprint)
        hasher.combine(currentTrack?.playbackKey)
        hasher.combine(currentIndex)
        hasher.combine(repeatMode.rawValue)
        hasher.combine(shuffleEnabled)
        hasher.combine(heartbeatPlatform?.rawValue)
        hasher.combine(heartbeatPlaylistID)
        hasher.combine(starMixRadioID)
        hasher.combine(effectiveOrder)
        hasher.combine(playNextIndices)
        hasher.combine(recentContexts.count)
        for context in recentContexts { hasher.combine(context) }
        hasher.combine(recentTracks.count)
        var recentsFingerprint: UInt64 = 0
        for track in recentTracks {
            recentsFingerprint = recentsFingerprint &* 1_099_511_628_211
                &+ UInt64(bitPattern: Int64(track.id)) &* 31
                &+ UInt64(bitPattern: Int64(track.durationMS))
            recentsFingerprint = recentsFingerprint &* 1_099_511_628_211
                &+ UInt64(bitPattern: Int64(track.playbackKey.hashValue))
        }
        hasher.combine(recentsFingerprint)
        let signature = hasher.finalize()
        guard signature != lastPersistedStateSignature else { return }
        lastPersistedStateSignature = signature

        // 单曲快照与完整状态同批落盘：完整状态后台编码期间
        // 被强杀时，快照已是最新一首，冷启动仍能恢复。
        if let track = currentTrack {
            persistLastTrackSnapshot(track: track, time: progress)
        }
        let persistedSource: (kind: String, id: Int)
        switch source {
        case .playlist(let id): persistedSource = ("playlist", id)
        case .album(let id): persistedSource = ("album", id)
        case .artist(let id): persistedSource = ("artist", id)
        case .daily: persistedSource = ("daily", 0)
        case .cloud: persistedSource = ("cloud", 0)
        case .none: persistedSource = ("none", 0)
        }
        let state = PersistedState(
            queue: Array(queue.prefix(1000)),
            currentID: currentTrack?.id,
            currentKey: currentTrack?.playbackKey,
            repeatMode: repeatMode.rawValue,
            shuffle: shuffleEnabled,
            effectiveOrder: effectiveOrder,
            currentPosition: currentIndex >= 0 ? currentIndex : nil,
            playNextIndices: playNextIndices,
            recentContexts: recentContexts,
            recentTracks: recentTracks,
            currentTime: progress,
            sourceKind: persistedSource.kind,
            sourceID: persistedSource.id,
            heartbeatPlatformRaw: heartbeatPlatform?.rawValue,
            heartbeatPlaylistID: heartbeatPlaylistID,
            starMixRadioID: starMixRadioID
        )
        // Encode off the main actor too: the queue can hold 1000 tracks,
        // and encoding it synchronously on the track-change path is a
        // visible hitch. The snapshot is a Sendable value copy.
        // Writes ride a serial queue so they land in call order:
        // with the signature skip above, an out-of-order older
        // write landing last would otherwise stick.
        let url = Self.stateFileURL
        Self.statePersistQueue.async {
            guard let data = try? JSONEncoder().encode(state) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    /// 冷启动续播恢复（#90 重做，单开关口径）：先同步应用
    /// 单曲快照（首帧前 currentTrack 就绪，迷你栏首帧即挂载、
    /// zoom 源在场），再后台解码完整状态（队列可达 1000 首）
    /// 合并队列/下标/最近播放，最后按合并后的唯一开关
    /// 「启动时自动播放上次歌曲」（resumePlaybackPosition）
    /// 决定是否自动从落盘进度起播。旧实现只有后台解码一条
    /// 路：currentTrack 迟到赋值让迷你栏偶发不出现、主窗口
    /// 的一次性自动播放检查也常在恢复前跑完而失效。
    /// 续播恢复的系统面副作用（远程命令已 attach 后才
    /// 可调用）：Now Playing 元数据与歌词加载。快照状态
    /// 本身已在 init 应用（迷你栏首帧在场），此处只补
    /// init 阶段不能触碰的系统媒体服务。
    private func restoreSystemSideEffects() {
        if let track = currentTrack, launchSnapshotKey == track.playbackKey {
            NowPlayingManager.shared.updateMetadata(for: track, duration: duration)
            Task {
                await loadLyrics(for: track, generation: resolveGeneration)
            }
        }
    }

    /// 后台解码完整续播状态（队列/下标/最近播放）：纯
    /// 文件读取与 JSON 解码在 detached 任务执行，与首帧
    /// 渲染并行；落定合并等运行时激活后由
    /// finishLaunchRestoreIfReady 触发（自动起播依赖
    /// 音频会话与引擎接线）。
    private func beginLaunchRestoreDecode() {
        // 快照状态通常已在 init 内应用；init 未应用时
        // （如快照在 init 后才落盘的边缘情形）先补状态，
        // 保证首帧迷你栏与激活后的元数据口径一致。
        if launchSnapshotKey == nil {
            applyLaunchSnapshotState()
        }
        let stateURL = Self.stateFileURL
        let positionURL = Self.positionFileURL
        Task.detached(priority: .userInitiated) { [weak self] in
            let state = (try? Data(contentsOf: stateURL)).flatMap {
                try? JSONDecoder().decode(PersistedState.self, from: $0)
            }
            let position = (try? Data(contentsOf: positionURL)).flatMap {
                try? JSONDecoder().decode(PersistedPosition.self, from: $0)
            }
            await MainActor.run {
                guard let self else { return }
                self.pendingLaunchRestore = (state: state, position: position)
                self.launchRestoreDecodeFinished = true
                self.finishLaunchRestoreIfReady()
            }
        }
    }

    /// 激活与解码双落定后合并续播状态（任一先到都只
    /// 记账不落定）；finishLaunchRestore 内部的用户抢先
    /// 播放守卫不变。
    private func finishLaunchRestoreIfReady() {
        guard runtimeActivated, launchRestoreDecodeFinished,
              let pending = pendingLaunchRestore else { return }
        pendingLaunchRestore = nil
        finishLaunchRestore(state: pending.state, position: pending.position)
    }

    /// 同步应用单曲快照的纯状态部分：只解码一首歌，开销可
    /// 忽略，在 init 内完成，首帧渲染前 currentTrack 已就绪
    /// （迷你栏首帧即挂载、zoom 源在场）。进度取每秒位置
    /// 文件（更新鲜），快照 time 兜底；两者同受续播开关与
    /// 曲末守卫约束（见 restoredResumeTime）。不触碰任何
    /// 系统媒体服务——Now Playing 元数据与歌词加载由
    /// restoreState 在 startRuntime 阶段补上。
    private func applyLaunchSnapshotState() {
        guard let data = try? Data(contentsOf: Self.lastTrackFileURL),
              let snapshot = try? JSONDecoder().decode(PersistedLastTrack.self, from: data)
        else { return }
        let position = (try? Data(contentsOf: Self.positionFileURL)).flatMap {
            try? JSONDecoder().decode(PersistedPosition.self, from: $0)
        }
        let track = snapshot.track
        currentTrack = track
        duration = track.duration
        let resume = restoredResumeTime(track: track, position: position,
                                        fallbackTime: snapshot.time)
        progress = resume
        pendingSeek = resume > 0 ? resume : nil
        launchSnapshotKey = track.playbackKey
        lastSnapshotKey = track.playbackKey
    }

    /// 恢复进度口径（快照与完整恢复共用）：开关关则不恢复
    /// 进度；开关开取位置文件（命名本曲时）否则兜底值；
    /// 上次已听到结尾的进度不再恢复（否则重开停在末尾，
    /// 看起来像记住了上上次的进度）。
    private func restoredResumeTime(track: Track, position: PersistedPosition?,
                                    fallbackTime: TimeInterval) -> TimeInterval {
        let positionFileTime = position.flatMap { record in
            record.key == track.playbackKey ? record.time : nil
        }
        let savedTime = SettingsManager.shared.resumePlaybackPosition
            ? max(0, positionFileTime ?? fallbackTime)
            : 0
        let trackDuration = track.duration
        return (savedTime > 1 && (trackDuration <= 0 || savedTime < trackDuration - 3))
            ? savedTime : 0
    }

    /// 后台完整恢复落定：合并队列/下标/最近播放，随后按
    /// 唯一开关自动起播。用户已抢先播放时全程让路（不覆盖
    /// 正在播的状态、不自动起播）；快照先行赋值不算抢先，
    /// 队列围绕快照曲目合并。
    private func finishLaunchRestore(state: PersistedState?, position: PersistedPosition?) {
        defer {
            launchRestoreSettled = true
            StartupTiming.mark("续播状态恢复完成")
#if os(iOS)
            HomeWidgetStatePublisher.shared.publish(
                track: currentTrack, isPlaying: isPlaying, duration: duration,
                elapsed: livePlaybackTime, rate: timelineEffectiveRate,
                artworkData: lyricArtworkData,
                next: naturalNextTrack, reanchor: true)
#endif
        }
        guard !isPlaying, !backendHasItem else { return }
        if let current = currentTrack, launchSnapshotKey != current.playbackKey {
            return
        }
        guard let state else {
            // 完整状态缺失/解码失败：快照曲目单曲成队保底，
            // 迷你栏与自动起播仍可用（切歌等队列功能降级）。
            if let track = currentTrack, queue.isEmpty {
                queue = [track]
                effectiveOrder = [0]
                playNextIndices = []
                currentIndex = 0
            }
            autoplayAfterLaunchRestoreIfNeeded()
            return
        }
        // Recents outlive the queue: restore them before bailing out on an
        // empty queue, or the next played track persists an empty list over
        // them and the Dock menu loses its history for good.
        if recentContexts.isEmpty, recentTracks.isEmpty {
            recentContexts = Array((state.recentContexts ?? []).prefix(Self.recentContextsLimit))
            recentTracks = Array((state.recentTracks ?? []).prefix(Self.recentTracksLimit))
        }
        guard !state.queue.isEmpty else {
            if let track = currentTrack, queue.isEmpty {
                queue = [track]
                effectiveOrder = [0]
                playNextIndices = []
                currentIndex = 0
            }
            autoplayAfterLaunchRestoreIfNeeded()
            return
        }
        queue = state.queue
        // Upgrading from a build that had no on-device recents: seed the list
        // from the last persisted queue so the page is not empty.
        if recentTracks.isEmpty {
            var seeded = state.queue
            if let index = state.currentKey.flatMap({ key in
                seeded.firstIndex(where: { $0.playbackKey == key })
            }) ?? state.currentID.flatMap({ id in
                seeded.firstIndex(where: { $0.id == id })
            }) {
                seeded.insert(seeded.remove(at: index), at: 0)
            }
            recentTracks = Array(seeded.prefix(Self.recentTracksLimit))
        }
        shuffleEnabled = state.shuffle
        // fix194：恢复队列归属标记（心动/Star Mix 续
        // 拉归属与来源），重启后的心动队列继续按心
        // 动语义续播，不再退化为普通队列被开关门挡。
        switch state.sourceKind {
        case "playlist": source = .playlist(state.sourceID ?? 0)
        case "album": source = .album(state.sourceID ?? 0)
        case "artist": source = .artist(state.sourceID ?? 0)
        case "daily": source = .daily
        case "cloud": source = .cloud
        default: source = .none
        }
        heartbeatPlatform = state.heartbeatPlatformRaw
            .flatMap(LXCatalogPlatform.init(rawValue:))
        heartbeatPlaylistID = state.heartbeatPlaylistID
        starMixRadioID = state.starMixRadioID
        pendingCycleOrder = nil
        // Restore the saved effective order when it is still a
        // permutation of the restored queue; older state files
        // (and truncated queues) rebuild it around the current
        // song instead.
        let savedOrder = state.effectiveOrder
        let orderIsValid = savedOrder.map {
            $0.count == queue.count && Set($0) == Set(queue.indices)
        } ?? false
        let restoredQueueIndex = state.currentKey.flatMap { key in
            queue.firstIndex { $0.playbackKey == key }
        } ?? state.currentID.flatMap { id in
            queue.firstIndex { $0.id == id }
        }
        if orderIsValid, let savedOrder {
            effectiveOrder = savedOrder
            playNextIndices = (state.playNextIndices ?? []).filter {
                queue.indices.contains($0)
            }
        } else {
            playNextIndices = []
            if shuffleEnabled {
                if let restoredQueueIndex {
                    var rest = queue.indices.filter { $0 != restoredQueueIndex }
                    rest.shuffle()
                    effectiveOrder = [restoredQueueIndex] + rest
                } else {
                    effectiveOrder = Array(queue.indices).shuffled()
                }
            } else {
                effectiveOrder = Array(queue.indices)
            }
        }
        let restoredPosition: Int? = {
            if orderIsValid, let savedPosition = state.currentPosition,
               effectiveOrder.indices.contains(savedPosition),
               state.currentKey == nil
                || queue[effectiveOrder[savedPosition]].playbackKey == state.currentKey {
                return savedPosition
            }
            return restoredQueueIndex.flatMap { queueIndex in
                effectiveOrder.firstIndex(of: queueIndex)
            }
        }()
        if let idx = restoredPosition {
            currentIndex = idx
            currentTrack = activeQueue[idx]
            duration = activeQueue[idx].duration
            let resume = restoredResumeTime(track: activeQueue[idx], position: position,
                                            fallbackTime: state.currentTime ?? 0)
            progress = resume
            pendingSeek = resume > 0 ? resume : nil
            NowPlayingManager.shared.updateMetadata(for: activeQueue[idx], duration: duration)
            let restoredTrack = activeQueue[idx]
            Task {
                await loadLyrics(for: restoredTrack, generation: resolveGeneration)
            }
        } else if let track = currentTrack {
            // 状态队列里找不到快照曲目（队列已被改写）：快照
            // 曲目单曲成队保底，不丢当前曲。
            queue = [track]
            effectiveOrder = [0]
            playNextIndices = []
            currentIndex = 0
        }
        autoplayAfterLaunchRestoreIfNeeded()
    }

    /// 合并后唯一开关的自动起播：开关开时进入软件即自动
    /// 从上次落盘进度继续播（pendingSeek 已按开关与曲末
    /// 守卫算好，startPlaying 的恢复分支先 seek 落地再
    /// 放声，音画同步口径不变）；开关关不自动播，手动
    /// 点播从头开始。用户已发起解析/播放时不重复起播。
    private func autoplayAfterLaunchRestoreIfNeeded() {
        guard SettingsManager.shared.resumePlaybackPosition,
              !isPlaying, !backendHasItem, resolveTask == nil,
              let track = currentTrack else { return }
        startRuntime()
        startPlaying(track, indexUnchanged: true, resumeAt: pendingSeek,
                     autoAdvance: currentStartWasAutoAdvance)
    }

    private static let stateFileURL: URL =
        supportDirectoryURL.appendingPathComponent("player-state.json")
}


/// AutoMix transition progress (Coda `AutoMixTransitionStatus`):
/// percent nil means no transition is running.
@MainActor
@Observable
final class AutoMixTransitionStatus {
    private(set) var percent: Int?
    private(set) var incomingTitle: String?

    var isActive: Bool { percent != nil }

    func begin(title: String?) {
        incomingTitle = title
        percent = 0
    }

    func update(fraction: Double) {
        guard percent != nil else { return }
        percent = min(100, max(0, Int((fraction * 100).rounded(.down))))
    }

    func end() {
        percent = nil
        incomingTitle = nil
    }
}
