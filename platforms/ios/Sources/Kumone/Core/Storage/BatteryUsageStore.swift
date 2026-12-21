import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if os(iOS)
import UIKit
#endif

// fix204 电池用量归因（用户 2026-12-21 定版）：设置「电池用量」
// 详情页的数据层。只记数不记内容：所有埋点都是计数器自增或
// 段落结算，批量落盘到 Application Support/EchoMusic/
// battery-usage.json，日快照保留 30 天。系统不提供「某 App 占
// 全天电量百分比」，本层只做 App 自身能耗归因：播放时长分
// 前后台、每播放小时电量估算（电量变化通知采样、零轮询，
// 标估算）、四组归因计数与参考线判定。与诊断日志「能耗
// 计数」同源双记（EnergyDiagnostics 转发），同日对账一致。

enum BatteryMetricStatus: Sendable {
    case normal
    case warning
    case critical

    var label: String {
        switch self {
        case .normal: return "正常"
        case .warning: return "临界"
        case .critical: return "超线"
        }
    }
}

enum BatteryMetricGroup: String, CaseIterable, Sendable {
    case playback = "播放链"
    case background = "后台与系统"
    case coverLyrics = "封面与歌词"
    case networkStorage = "网络与存储"
}

/// 一天的全部归因计数。字段只增不改名；新字段 decode 时
/// 缺失按 0 处理，旧快照可继续读。
struct BatteryDailySnapshot: Codable, Sendable {
    var foregroundPlaySeconds: Double = 0
    var backgroundPlaySeconds: Double = 0
    var bufferingSeconds: Double = 0
    var trackChanges = 0
    var autoMixAnalyses = 0
    var autoMixAnalysisMs: Int64 = 0
    var orderPicks = 0
    var prefetchDiscards = 0
    var lxResolutions = 0
    var lxResolutionMs: Int64 = 0
    var lxResolutionFailures = 0
    var pluginResolutions = 0
    var pluginResolutionMs: Int64 = 0
    var pluginResolutionFailures = 0
    var resolutionRetries = 0
    var jsTimerFiresLX = 0
    var jsTimerFiresPlugin = 0
    var jsPeakPerMinuteLX = 0
    var jsPeakPerMinutePlugin = 0
    var tickPeakPerSecond: Double = 0
    var bgTaskStarts = 0
    var bgTaskSeconds: Double = 0
    var backgroundWakes = 0
    var widgetRefreshes = 0
    var widgetDecodes = 0
    var liveActivityPushes = 0
    var coverRealHits = 0
    var coverSynthetic = 0
    var coverCircuitBreaks = 0
    var coverInconclusiveAttempts = 0
    var coverInconclusiveTracksAtLimit = 0
    var coverWallMsBackground: Int64 = 0
    var coverWallMsTotal: Int64 = 0
    var lyricFetches = 0
    var lyricFrames = 0
    var lyricAbnormalFrames = 0
    var networkRequests = 0
    var networkFailures = 0
    var networkRetries = 0
    var networkUpBytes: Int64 = 0
    var networkDownBytes: Int64 = 0
    var downloadsStarted = 0
    var downloadsCompleted = 0
    var downloadBytes: Int64 = 0
    var cacheSweepFiles = 0
    var cacheEvictFiles = 0
    var cacheEvictBytes: Int64 = 0
    var memoryPeakMB: Double = 0
    var batteryDrainPercent: Double = 0
    var batteryPlaySecondsAtDrain: Double = 0

    var totalPlaySeconds: Double { foregroundPlaySeconds + backgroundPlaySeconds }

    /// 封面墙钟占比：后台封面墙钟 / 后台播放时长。后台
    /// 播放不足 60 秒时样本太小，返回 nil 显示「—」。
    var coverWallRatioPercent: Double? {
        guard backgroundPlaySeconds >= 60 else { return nil }
        return Double(coverWallMsBackground) / (backgroundPlaySeconds * 1000) * 100
    }

    var lyricAbnormalPercent: Double? {
        guard lyricFrames > 0 else { return nil }
        return Double(lyricAbnormalFrames) / Double(lyricFrames) * 100
    }

    init() {}
}

extension BatteryDailySnapshot {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        foregroundPlaySeconds = try container.decodeIfPresent(Double.self, forKey: .foregroundPlaySeconds) ?? 0
        backgroundPlaySeconds = try container.decodeIfPresent(Double.self, forKey: .backgroundPlaySeconds) ?? 0
        bufferingSeconds = try container.decodeIfPresent(Double.self, forKey: .bufferingSeconds) ?? 0
        trackChanges = try container.decodeIfPresent(Int.self, forKey: .trackChanges) ?? 0
        autoMixAnalyses = try container.decodeIfPresent(Int.self, forKey: .autoMixAnalyses) ?? 0
        autoMixAnalysisMs = try container.decodeIfPresent(Int64.self, forKey: .autoMixAnalysisMs) ?? 0
        orderPicks = try container.decodeIfPresent(Int.self, forKey: .orderPicks) ?? 0
        prefetchDiscards = try container.decodeIfPresent(Int.self, forKey: .prefetchDiscards) ?? 0
        lxResolutions = try container.decodeIfPresent(Int.self, forKey: .lxResolutions) ?? 0
        lxResolutionMs = try container.decodeIfPresent(Int64.self, forKey: .lxResolutionMs) ?? 0
        lxResolutionFailures = try container.decodeIfPresent(Int.self, forKey: .lxResolutionFailures) ?? 0
        pluginResolutions = try container.decodeIfPresent(Int.self, forKey: .pluginResolutions) ?? 0
        pluginResolutionMs = try container.decodeIfPresent(Int64.self, forKey: .pluginResolutionMs) ?? 0
        pluginResolutionFailures = try container.decodeIfPresent(Int.self, forKey: .pluginResolutionFailures) ?? 0
        resolutionRetries = try container.decodeIfPresent(Int.self, forKey: .resolutionRetries) ?? 0
        jsTimerFiresLX = try container.decodeIfPresent(Int.self, forKey: .jsTimerFiresLX) ?? 0
        jsTimerFiresPlugin = try container.decodeIfPresent(Int.self, forKey: .jsTimerFiresPlugin) ?? 0
        jsPeakPerMinuteLX = try container.decodeIfPresent(Int.self, forKey: .jsPeakPerMinuteLX) ?? 0
        jsPeakPerMinutePlugin = try container.decodeIfPresent(Int.self, forKey: .jsPeakPerMinutePlugin) ?? 0
        tickPeakPerSecond = try container.decodeIfPresent(Double.self, forKey: .tickPeakPerSecond) ?? 0
        bgTaskStarts = try container.decodeIfPresent(Int.self, forKey: .bgTaskStarts) ?? 0
        bgTaskSeconds = try container.decodeIfPresent(Double.self, forKey: .bgTaskSeconds) ?? 0
        backgroundWakes = try container.decodeIfPresent(Int.self, forKey: .backgroundWakes) ?? 0
        widgetRefreshes = try container.decodeIfPresent(Int.self, forKey: .widgetRefreshes) ?? 0
        widgetDecodes = try container.decodeIfPresent(Int.self, forKey: .widgetDecodes) ?? 0
        liveActivityPushes = try container.decodeIfPresent(Int.self, forKey: .liveActivityPushes) ?? 0
        coverRealHits = try container.decodeIfPresent(Int.self, forKey: .coverRealHits) ?? 0
        coverSynthetic = try container.decodeIfPresent(Int.self, forKey: .coverSynthetic) ?? 0
        coverCircuitBreaks = try container.decodeIfPresent(Int.self, forKey: .coverCircuitBreaks) ?? 0
        coverInconclusiveAttempts = try container.decodeIfPresent(Int.self, forKey: .coverInconclusiveAttempts) ?? 0
        coverInconclusiveTracksAtLimit = try container.decodeIfPresent(Int.self, forKey: .coverInconclusiveTracksAtLimit) ?? 0
        coverWallMsBackground = try container.decodeIfPresent(Int64.self, forKey: .coverWallMsBackground) ?? 0
        coverWallMsTotal = try container.decodeIfPresent(Int64.self, forKey: .coverWallMsTotal) ?? 0
        lyricFetches = try container.decodeIfPresent(Int.self, forKey: .lyricFetches) ?? 0
        lyricFrames = try container.decodeIfPresent(Int.self, forKey: .lyricFrames) ?? 0
        lyricAbnormalFrames = try container.decodeIfPresent(Int.self, forKey: .lyricAbnormalFrames) ?? 0
        networkRequests = try container.decodeIfPresent(Int.self, forKey: .networkRequests) ?? 0
        networkFailures = try container.decodeIfPresent(Int.self, forKey: .networkFailures) ?? 0
        networkRetries = try container.decodeIfPresent(Int.self, forKey: .networkRetries) ?? 0
        networkUpBytes = try container.decodeIfPresent(Int64.self, forKey: .networkUpBytes) ?? 0
        networkDownBytes = try container.decodeIfPresent(Int64.self, forKey: .networkDownBytes) ?? 0
        downloadsStarted = try container.decodeIfPresent(Int.self, forKey: .downloadsStarted) ?? 0
        downloadsCompleted = try container.decodeIfPresent(Int.self, forKey: .downloadsCompleted) ?? 0
        downloadBytes = try container.decodeIfPresent(Int64.self, forKey: .downloadBytes) ?? 0
        cacheSweepFiles = try container.decodeIfPresent(Int.self, forKey: .cacheSweepFiles) ?? 0
        cacheEvictFiles = try container.decodeIfPresent(Int.self, forKey: .cacheEvictFiles) ?? 0
        cacheEvictBytes = try container.decodeIfPresent(Int64.self, forKey: .cacheEvictBytes) ?? 0
        memoryPeakMB = try container.decodeIfPresent(Double.self, forKey: .memoryPeakMB) ?? 0
        batteryDrainPercent = try container.decodeIfPresent(Double.self, forKey: .batteryDrainPercent) ?? 0
        batteryPlaySecondsAtDrain = try container.decodeIfPresent(Double.self, forKey: .batteryPlaySecondsAtDrain) ?? 0
    }
}

struct BatteryMetricRow: Identifiable, Sendable {
    let id: String
    let group: BatteryMetricGroup
    let name: String
    let valueText: String
    /// 占比条填充 0...1。
    let fraction: Double
    /// 参考线竖线位置 0...1；无参考线为 nil。
    let referenceFraction: Double?
    let status: BatteryMetricStatus
    /// 超线/临界时的一句可能原因（只写可核查机制）。
    let reason: String?
    /// 近 7 天该指标原始值（旧→新），展开小图用。
    let dailyValues: [Double]
    let dailyPeakText: String
}

struct BatteryTrendDay: Identifiable, Sendable {
    let id: String
    let label: String
    let backgroundHours: Double
    let isToday: Bool
    let isAbnormal: Bool
    let coverRatioPercent: Double?
}

struct BatteryUsageReport: Sendable {
    let generatedAt: Date
    let today: BatteryDailySnapshot
    let rows: [BatteryMetricRow]
    let trend: [BatteryTrendDay]
    let abnormalCount: Int
    let warningCount: Int
    let estimateText: String
    let overheadText: String
    let exportText: String

    func rows(in group: BatteryMetricGroup) -> [BatteryMetricRow] {
        rows.filter { $0.group == group }
    }

    func abnormalCount(in group: BatteryMetricGroup) -> Int {
        rows.filter { $0.group == group && $0.status == .critical }.count
    }
}

enum BatteryTickKind: Sendable {
    case position
    case autoMixClock
    case lyricSample
}

enum BatteryJSRuntime: Sendable {
    case lx
    case plugin
}

enum BatteryResolutionBucket: Sendable {
    case lx
    case plugin
}

final class BatteryUsageStore: @unchecked Sendable {
    static let shared = BatteryUsageStore()

    private let lock = NSLock()
    private var days: [String: BatteryDailySnapshot] = [:]
    private var loaded = false
    private var started = false
    private var dirty = false
    private var lastSaveAt = Date.distantPast

    // 段落会计：当前段落种类与起点，状态变化时结算，
    // 跨午夜切分到两天。
    private enum SegmentKind {
        case idle
        case foregroundPlay
        case backgroundPlay
        case buffering
    }
    private var segmentKind: SegmentKind = .idle
    private var segmentStart = Date()
    private var lastPlaying = false
    private var lastRendering = false
    private var appInForeground = true
    private var cumulativePlaySeconds: Double = 0

    // 后台速率口径：JS 分钟桶与三环秒桶只在后台累计，
    // 前台高频 tick（位置 0.1s）不进速率判定。
    private var jsMinuteKeyLX = -1
    private var jsMinuteCountLX = 0
    private var jsMinuteKeyPlugin = -1
    private var jsMinuteCountPlugin = 0
    private var tickBuckets: [Int: Int] = [:]
    private var backgroundEnteredSecond = 0

    // 电量采样：系统通知驱动、零轮询。充电时重置基线。
    private var lastBatteryLevel: Double = -1
    private var lastBatteryPlaySeconds: Double = 0
    private var batteryCharging = false

    // 小组件共享计数基线（扩展侧只增，主 App 读增量入账）。
    private var widgetRefreshBaseline = 0
    private var widgetDecodeBaseline = 0

    private var bgTaskStartTimes: [Int: Date] = [:]
    private var bgTaskNextToken = 0

    // 开销自证：计数调用次数与聚合耗时累计。
    private var noteCallCount = 0
    private var aggregationMsTotal: Double = 0
    private var aggregationDayKey = ""

    private var observers: [NSObjectProtocol] = []

    private init() {}

    // MARK: - Lifecycle

    func start() {
        lock.lock()
        if started {
            lock.unlock()
            return
        }
        started = true
        lock.unlock()
        loadIfNeeded()
        #if os(iOS)
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: nil) { [weak self] _ in
            self?.handleForeground()
        })
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: nil) { [weak self] _ in
            self?.handleBackground()
        })
        observers.append(center.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil, queue: nil) { [weak self] _ in
            self?.handleTerminate()
        })
        observers.append(center.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: nil) { [weak self] _ in
            self?.sampleMemory()
        })
        // UIDevice 为主 actor 隔离面，电量监测的开启与
        // 通知注册统一在主 actor 完成（零轮询）。
        Task { @MainActor [weak self] in
            self?.beginBatteryMonitoring()
        }
        #endif
        sampleMemory()
        lock.lock()
        ingestWidgetCountersLocked()
        lock.unlock()
        runSelfCheck()
    }

    private func handleForeground() {
        lock.lock()
        settleSegmentLocked(to: Date())
        if !appInForeground {
            appInForeground = true
            withTodayLocked { $0.backgroundWakes += 1 }
        }
        segmentKind = kindLocked()
        ingestWidgetCountersLocked()
        lock.unlock()
        sampleMemory()
    }

    private func handleBackground() {
        lock.lock()
        settleSegmentLocked(to: Date())
        appInForeground = false
        backgroundEnteredSecond = Int(ProcessInfo.processInfo.systemUptime)
        segmentKind = kindLocked()
        saveLocked(force: true)
        lock.unlock()
    }

    private func handleTerminate() {
        lock.lock()
        settleSegmentLocked(to: Date())
        saveLocked(force: true)
        lock.unlock()
    }

    #if os(iOS)
    @MainActor
    private func beginBatteryMonitoring() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let center = NotificationCenter.default
        let levelObserver = center.addObserver(
            forName: UIDevice.batteryLevelDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            self?.handleBatteryChange()
        }
        let stateObserver = center.addObserver(
            forName: UIDevice.batteryStateDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            self?.handleBatteryChange()
        }
        lock.lock()
        observers.append(levelObserver)
        observers.append(stateObserver)
        lock.unlock()
        handleBatteryChange()
    }
    #endif

    private func handleBatteryChange() {
        #if os(iOS)
        // 调用点均在主线程（主 actor 启动 + .main 队列通知）。
        let (level, charging) = MainActor.assumeIsolated {
            (Double(UIDevice.current.batteryLevel),
             UIDevice.current.batteryState == .charging
                || UIDevice.current.batteryState == .full)
        }
        lock.lock()
        batteryCharging = charging
        guard level >= 0 else {
            lock.unlock()
            return
        }
        settleSegmentLocked(to: Date())
        if batteryCharging || lastBatteryLevel < 0 {
            lastBatteryLevel = level
            lastBatteryPlaySeconds = cumulativePlaySeconds
            lock.unlock()
            return
        }
        let drain = lastBatteryLevel - level
        if drain > 0 {
            let playDelta = max(0, cumulativePlaySeconds - lastBatteryPlaySeconds)
            withTodayLocked {
                $0.batteryDrainPercent += drain * 100
                $0.batteryPlaySecondsAtDrain += playDelta
            }
        }
        lastBatteryLevel = level
        lastBatteryPlaySeconds = cumulativePlaySeconds
        dirty = true
        lock.unlock()
        #endif
    }

    // MARK: - Playback accounting

    /// PlayerService 在 isPlaying 变化与位置 tick 时喂入。
    /// rendering 口径与听歌时长一致（引擎在播且非缓冲）。
    func notePlayback(playing: Bool, rendering: Bool) {
        lock.lock()
        noteCallCount += 1
        lastPlaying = playing
        lastRendering = rendering
        settleSegmentLocked(to: Date())
        segmentKind = kindLocked()
        lock.unlock()
    }

    func noteTrackChange() {
        lock.lock()
        noteCallCount += 1
        withTodayLocked { $0.trackChanges += 1 }
        lock.unlock()
    }

    func noteAutoMixAnalysis(milliseconds: Int) {
        lock.lock()
        noteCallCount += 1
        withTodayLocked {
            $0.autoMixAnalyses += 1
            $0.autoMixAnalysisMs += Int64(max(0, milliseconds))
        }
        lock.unlock()
    }

    func noteOrderPick() {
        lock.lock()
        noteCallCount += 1
        withTodayLocked { $0.orderPicks += 1 }
        lock.unlock()
    }

    func notePrefetchDiscarded() {
        lock.lock()
        noteCallCount += 1
        withTodayLocked { $0.prefetchDiscards += 1 }
        lock.unlock()
    }

    func noteResolution(bucket: BatteryResolutionBucket, milliseconds: Int, failed: Bool) {
        lock.lock()
        noteCallCount += 1
        withTodayLocked {
            switch bucket {
            case .lx:
                $0.lxResolutions += 1
                $0.lxResolutionMs += Int64(max(0, milliseconds))
                if failed { $0.lxResolutionFailures += 1 }
            case .plugin:
                $0.pluginResolutions += 1
                $0.pluginResolutionMs += Int64(max(0, milliseconds))
                if failed { $0.pluginResolutionFailures += 1 }
            }
        }
        lock.unlock()
    }

    func noteResolutionRetry() {
        lock.lock()
        noteCallCount += 1
        withTodayLocked { $0.resolutionRetries += 1 }
        lock.unlock()
    }

    // MARK: - Background & system

    func noteJSTimerFire(_ runtime: BatteryJSRuntime) {
        lock.lock()
        noteCallCount += 1
        withTodayLocked {
            switch runtime {
            case .lx: $0.jsTimerFiresLX += 1
            case .plugin: $0.jsTimerFiresPlugin += 1
            }
        }
        if !appInForeground {
            let minute = Int(Date().timeIntervalSince1970) / 60
            switch runtime {
            case .lx:
                if minute != jsMinuteKeyLX {
                    jsMinuteKeyLX = minute
                    jsMinuteCountLX = 0
                }
                jsMinuteCountLX += 1
                let peak = jsMinuteCountLX
                withTodayLocked { if peak > $0.jsPeakPerMinuteLX { $0.jsPeakPerMinuteLX = peak } }
            case .plugin:
                if minute != jsMinuteKeyPlugin {
                    jsMinuteKeyPlugin = minute
                    jsMinuteCountPlugin = 0
                }
                jsMinuteCountPlugin += 1
                let peak = jsMinuteCountPlugin
                withTodayLocked { if peak > $0.jsPeakPerMinutePlugin { $0.jsPeakPerMinutePlugin = peak } }
            }
        }
        lock.unlock()
    }

    func noteTick(_ kind: BatteryTickKind) {
        lock.lock()
        noteCallCount += 1
        if !appInForeground {
            let second = Int(ProcessInfo.processInfo.systemUptime)
            tickBuckets[second, default: 0] += 1
            if tickBuckets.count > 240 {
                tickBuckets = tickBuckets.filter { $0.key > second - 120 }
            }
            let rate = trailingTickRateLocked(nowSecond: second)
            withTodayLocked { if rate > $0.tickPeakPerSecond { $0.tickPeakPerSecond = rate } }
        }
        lock.unlock()
    }

    func noteBackgroundTaskBegan() -> Int {
        lock.lock()
        noteCallCount += 1
        bgTaskNextToken += 1
        let token = bgTaskNextToken
        bgTaskStartTimes[token] = Date()
        withTodayLocked { $0.bgTaskStarts += 1 }
        lock.unlock()
        return token
    }

    func noteBackgroundTaskEnded(token: Int) {
        lock.lock()
        noteCallCount += 1
        if let startedAt = bgTaskStartTimes.removeValue(forKey: token) {
            let seconds = max(0, Date().timeIntervalSince(startedAt))
            withTodayLocked { $0.bgTaskSeconds += seconds }
        }
        lock.unlock()
    }

    func noteLiveActivityPush() {
        lock.lock()
        noteCallCount += 1
        withTodayLocked { $0.liveActivityPushes += 1 }
        lock.unlock()
    }

    // MARK: - Cover & lyrics

    func noteCoverDelivery(realHit: Bool, syntheticHit: Bool, wallMs: Int, background: Bool) {
        lock.lock()
        noteCallCount += 1
        withTodayLocked {
            if realHit { $0.coverRealHits += 1 }
            if syntheticHit { $0.coverSynthetic += 1 }
            $0.coverWallMsTotal += Int64(max(0, wallMs))
            if background { $0.coverWallMsBackground += Int64(max(0, wallMs)) }
        }
        lock.unlock()
    }

    func noteCoverCircuitBreak() {
        lock.lock()
        noteCallCount += 1
        withTodayLocked { $0.coverCircuitBreaks += 1 }
        lock.unlock()
    }

    func noteCoverInconclusiveAttempt(used: Int, limit: Int) {
        lock.lock()
        noteCallCount += 1
        withTodayLocked {
            $0.coverInconclusiveAttempts += 1
            if used >= limit { $0.coverInconclusiveTracksAtLimit += 1 }
        }
        lock.unlock()
    }

    func noteLyricFetch() {
        lock.lock()
        noteCallCount += 1
        withTodayLocked { $0.lyricFetches += 1 }
        lock.unlock()
    }

    func noteLyricFrame(abnormal: Bool) {
        lock.lock()
        noteCallCount += 1
        withTodayLocked {
            $0.lyricFrames += 1
            if abnormal { $0.lyricAbnormalFrames += 1 }
        }
        lock.unlock()
    }

    // MARK: - Network & storage

    func noteNetworkRequest() {
        lock.lock()
        noteCallCount += 1
        withTodayLocked { $0.networkRequests += 1 }
        lock.unlock()
    }

    func noteNetworkBytes(up: Int64, down: Int64) {
        lock.lock()
        noteCallCount += 1
        withTodayLocked {
            $0.networkUpBytes += max(0, up)
            $0.networkDownBytes += max(0, down)
        }
        lock.unlock()
    }

    func noteNetworkFailure() {
        lock.lock()
        noteCallCount += 1
        withTodayLocked { $0.networkFailures += 1 }
        lock.unlock()
    }

    func noteNetworkRetry() {
        lock.lock()
        noteCallCount += 1
        withTodayLocked { $0.networkRetries += 1 }
        lock.unlock()
    }

    func noteDownloadStarted() {
        lock.lock()
        noteCallCount += 1
        withTodayLocked { $0.downloadsStarted += 1 }
        lock.unlock()
    }

    func noteDownloadCompleted(bytes: Int64) {
        lock.lock()
        noteCallCount += 1
        withTodayLocked {
            $0.downloadsCompleted += 1
            $0.downloadBytes += max(0, bytes)
        }
        lock.unlock()
    }

    func noteCacheSweep(files: Int) {
        lock.lock()
        noteCallCount += 1
        withTodayLocked { $0.cacheSweepFiles += max(0, files) }
        lock.unlock()
    }

    func noteCacheEvict(files: Int, bytes: Int64) {
        lock.lock()
        noteCallCount += 1
        withTodayLocked {
            $0.cacheEvictFiles += max(0, files)
            $0.cacheEvictBytes += max(0, bytes)
        }
        lock.unlock()
    }

    func sampleMemory() {
        let megabytes = Self.physFootprintMB()
        guard megabytes > 0 else { return }
        lock.lock()
        withTodayLocked { if megabytes > $0.memoryPeakMB { $0.memoryPeakMB = megabytes } }
        lock.unlock()
    }

    var isAppInForeground: Bool {
        lock.lock()
        defer { lock.unlock() }
        return appInForeground
    }

    // MARK: - Report

    func settingsBriefText() -> String {
        loadIfNeeded()
        lock.lock()
        settleSegmentLocked(to: Date())
        ingestWidgetCountersLocked()
        let today = days[Self.dayKey(for: Date())] ?? BatteryDailySnapshot()
        let charging = batteryCharging
        lock.unlock()
        let abnormalCount = Self.evaluate(today: today, charging: charging)
            .filter { $0.status == .critical }.count
        let base = "后台 \(Self.formatHoursMinutes(today.backgroundPlaySeconds))"
        if abnormalCount > 0 {
            return "\(base) · 异常 \(abnormalCount)"
        }
        return base
    }

    func makeReport() -> BatteryUsageReport {
        loadIfNeeded()
        let startedAt = ProcessInfo.processInfo.systemUptime
        let now = Date()
        let todayKey = Self.dayKey(for: now)
        lock.lock()
        if aggregationDayKey != todayKey {
            aggregationDayKey = todayKey
            aggregationMsTotal = 0
        }
        settleSegmentLocked(to: now)
        ingestWidgetCountersLocked()
        let daysCopy = days
        let charging = batteryCharging
        let calls = noteCallCount
        let aggregationBefore = aggregationMsTotal
        lock.unlock()

        let today = daysCopy[todayKey] ?? BatteryDailySnapshot()
        let lastSeven = Self.lastSevenDayKeys(endingAt: now)
        var rows = Self.evaluate(today: today, charging: charging)
        rows = rows.map { row in
            let values = lastSeven.map { key in
                Self.dailyValue(rowID: row.id, snapshot: daysCopy[key] ?? BatteryDailySnapshot())
            }
            return BatteryMetricRow(
                id: row.id, group: row.group, name: row.name,
                valueText: row.valueText, fraction: row.fraction,
                referenceFraction: row.referenceFraction, status: row.status,
                reason: row.reason, dailyValues: values,
                dailyPeakText: Self.dailyPeakText(rowID: row.id, values: values))
        }
        let trend = lastSeven.map { key -> BatteryTrendDay in
            let snapshot = daysCopy[key] ?? BatteryDailySnapshot()
            let ratio = snapshot.coverWallRatioPercent
            return BatteryTrendDay(
                id: key,
                label: Self.dayLabel(forKey: key),
                backgroundHours: snapshot.backgroundPlaySeconds / 3600,
                isToday: key == todayKey,
                isAbnormal: (ratio ?? 0) >= 6 && snapshot.backgroundPlaySeconds >= 300,
                coverRatioPercent: ratio)
        }
        let abnormalCount = rows.filter { $0.status == .critical }.count
        let warningCount = rows.filter { $0.status == .warning }.count
        let estimate = Self.estimateText(today: today, charging: charging)
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - startedAt) * 1000
        let overheadMs = aggregationBefore + elapsedMs
        let playMs = max(1, today.totalPlaySeconds * 1000)
        let overheadPercent = overheadMs / playMs * 100
        let overheadText = String(
            format: "归因开销自证：今日聚合耗时 %.1fms（占播放时长 %.3f%%）· 计数调用 %d 次",
            overheadMs, overheadPercent, calls)
        let exportText = Self.exportText(
            now: now, today: today, rows: rows, trend: trend,
            estimate: estimate, overheadText: overheadText)

        lock.lock()
        aggregationMsTotal += elapsedMs
        if dirty, Date().timeIntervalSince(lastSaveAt) > 30 {
            saveLocked(force: false)
        }
        lock.unlock()

        return BatteryUsageReport(
            generatedAt: now, today: today, rows: rows, trend: trend,
            abnormalCount: abnormalCount, warningCount: warningCount,
            estimateText: estimate, overheadText: overheadText,
            exportText: exportText)
    }

    // MARK: - Evaluation

    static func evaluate(today: BatteryDailySnapshot, charging: Bool) -> [BatteryMetricRow] {
        func row(_ id: String, _ group: BatteryMetricGroup, _ name: String,
                 _ valueText: String, _ fraction: Double,
                 _ reference: Double?, _ status: BatteryMetricStatus,
                 _ reason: String?) -> BatteryMetricRow {
            BatteryMetricRow(
                id: id, group: group, name: name, valueText: valueText,
                fraction: min(1, max(0, fraction)), referenceFraction: reference,
                status: status, reason: status == .normal ? nil : reason,
                dailyValues: [], dailyPeakText: "")
        }
        func graded(_ value: Double, warning: Double, critical: Double) -> BatteryMetricStatus {
            if value >= critical { return .critical }
            if value >= warning { return .warning }
            return .normal
        }

        let coverRatio = today.coverWallRatioPercent
        let lyricAbnormal = today.lyricAbnormalPercent
        let coverStatus: BatteryMetricStatus = coverRatio.map {
            graded($0, warning: 4.8, critical: 6)
        } ?? .normal
        let inconclusiveStatus: BatteryMetricStatus =
            today.coverInconclusiveTracksAtLimit >= 1 ? .critical
            : (today.coverInconclusiveAttempts >= 3 ? .warning : .normal)

        return [
            // 播放链
            row("playDuration", .playback, "播放时长",
                formatDuration(today.totalPlaySeconds),
                today.totalPlaySeconds / 3600 / 8, nil, .normal, nil),
            row("trackChanges", .playback, "切歌",
                "\(today.trackChanges) 次",
                Double(today.trackChanges) / 120, nil, .normal, nil),
            row("buffering", .playback, "缓冲等待",
                formatSeconds(today.bufferingSeconds),
                today.bufferingSeconds / 60, 0.5,
                graded(today.bufferingSeconds, warning: 24, critical: 45),
                "网络抖动或音源首包慢，缓冲期间播放链保持唤醒"),
            row("autoMixAnalysis", .playback, "AutoMix 分析",
                "\(today.autoMixAnalyses) 次 · \(formatSeconds(Double(today.autoMixAnalysisMs) / 1000))",
                Double(today.autoMixAnalyses) / 60, nil, .normal, nil),
            row("orderPicks", .playback, "智能顺序重排",
                "\(today.orderPicks) 次",
                Double(today.orderPicks) / 10, 0.2,
                graded(Double(today.orderPicks), warning: 3, critical: 5),
                "顺序反复调整会连带作废预取解析与封面预取"),
            row("prefetchDiscards", .playback, "预取作废",
                "\(today.prefetchDiscards) 次",
                Double(today.prefetchDiscards) / 20, nil, .normal, nil),
            row("lxResolutions", .playback, "解析 LX",
                resolutionText(count: today.lxResolutions, ms: today.lxResolutionMs),
                Double(today.lxResolutions) / 150, nil, .normal, nil),
            row("pluginResolutions", .playback, "解析插件",
                resolutionText(count: today.pluginResolutions, ms: today.pluginResolutionMs),
                Double(today.pluginResolutions) / 300, nil, .normal, nil),
            row("resolutionRetries", .playback, "解析失败重试",
                "\(today.resolutionRetries) 次",
                Double(today.resolutionRetries) / 16, 5.0 / 16,
                graded(Double(today.resolutionRetries), warning: 4, critical: 8),
                "解密失败换候选频繁，检查音源脚本质量"),
            // 后台与系统
            row("jsLX", .background, "JS 定时器 LX",
                "\(today.jsPeakPerMinuteLX)/分钟",
                Double(today.jsPeakPerMinuteLX) / 240, 0.5,
                graded(Double(today.jsPeakPerMinuteLX), warning: 60, critical: 120),
                "后台 1s 下限未生效或脚本在后台高频轮询"),
            row("jsPlugin", .background, "JS 定时器插件",
                "\(today.jsPeakPerMinutePlugin)/分钟",
                Double(today.jsPeakPerMinutePlugin) / 240, 0.5,
                graded(Double(today.jsPeakPerMinutePlugin), warning: 60, critical: 120),
                "后台 1s 下限未生效或插件在后台高频轮询"),
            row("tickRate", .background, "三环 tick/s",
                String(format: "%.2f/s", today.tickPeakPerSecond),
                today.tickPeakPerSecond / 2.4, 0.5,
                graded(today.tickPeakPerSecond, warning: 1.2, critical: 2.0),
                "三环未对齐 1s 网格，后台唤醒偏密"),
            row("bgTasks", .background, "BGTask",
                "\(today.bgTaskStarts) 次 · \(formatSeconds(today.bgTaskSeconds))",
                Double(today.bgTaskStarts) / 40, nil, .normal, nil),
            row("backgroundWakes", .background, "后台唤醒",
                "\(today.backgroundWakes) 次",
                Double(today.backgroundWakes) / 30, nil, .normal, nil),
            row("widgetRefreshes", .background, "小组件刷新",
                "\(today.widgetRefreshes) 次",
                Double(today.widgetRefreshes) / 400, 0.5,
                graded(Double(today.widgetRefreshes), warning: 160, critical: 300),
                "小组件 timeline 刷新过密，检查逐秒 entry 是否回归"),
            row("liveActivity", .background, "Live Activity 更新",
                "\(today.liveActivityPushes) 次",
                Double(today.liveActivityPushes) / 600, nil, .normal, nil),
            // 封面与歌词
            row("coverHits", .coverLyrics, "真动态命中·合成",
                "\(today.coverRealHits) · \(today.coverSynthetic)",
                Double(today.coverRealHits + today.coverSynthetic) / 200, nil, .normal, nil),
            row("coverCircuit", .coverLyrics, "熔断",
                "\(today.coverCircuitBreaks) 次",
                Double(today.coverCircuitBreaks) / 12, 0.25,
                graded(Double(today.coverCircuitBreaks), warning: 3, critical: 6),
                "封面处理多次超时，单曲预算或网络异常"),
            row("coverInconclusive", .coverLyrics, "未确证重试",
                "\(today.coverInconclusiveAttempts) 次 · \(today.coverInconclusiveTracksAtLimit) 曲达上限",
                today.coverInconclusiveTracksAtLimit >= 1 ? 1 : Double(today.coverInconclusiveAttempts) / 6,
                0.5, inconclusiveStatus,
                "有曲目今日未确证尝试达上限，QQ 查询持续失败"),
            row("coverWallRatio", .coverLyrics, "封面墙钟占比",
                coverRatio.map { String(format: "%.1f%%", $0) } ?? "—",
                (coverRatio ?? 0) / 12, 0.5, coverStatus,
                "动态封面补跑重试链在后台反复运行"),
            row("lyricFetches", .coverLyrics, "取词请求",
                "\(today.lyricFetches) 次",
                Double(today.lyricFetches) / 300, nil, .normal, nil),
            row("lyricAbnormal", .coverLyrics, "逐字渲染异常帧",
                lyricAbnormal.map { String(format: "%.1f%%", $0) } ?? "—",
                (lyricAbnormal ?? 0) / 4, 0.5,
                lyricAbnormal.map { graded($0, warning: 1.6, critical: 3) } ?? .normal,
                "逐字渲染掉帧偏多，歌词页负载或设备发热降频"),
            // 网络与存储
            row("networkRequests", .networkStorage, "请求",
                "\(formatCount(today.networkRequests)) 次",
                Double(today.networkRequests) / 3000, nil, .normal, nil),
            row("networkTraffic", .networkStorage, "流量",
                "↓\(formatMB(today.networkDownBytes)) ↑\(formatMB(today.networkUpBytes))",
                Double(today.networkDownBytes) / (500 * 1_048_576), nil, .normal, nil),
            row("networkRetries", .networkStorage, "失败重试",
                "\(today.networkRetries) 次",
                Double(today.networkRetries) / 20, nil, .normal, nil),
            row("downloads", .networkStorage, "下载",
                "\(today.downloadsCompleted) 个 · \(formatMB(today.downloadBytes))",
                Double(today.downloadBytes) / (1024 * 1_048_576), nil, .normal, nil),
            row("cacheMaintenance", .networkStorage, "缓存清扫·淘汰",
                "清扫 \(today.cacheSweepFiles) 文件 · 淘汰 \(formatMB(today.cacheEvictBytes))",
                Double(today.cacheEvictBytes) / (500 * 1_048_576), nil, .normal, nil),
            row("memoryPeak", .networkStorage, "内存峰值",
                today.memoryPeakMB > 0 ? "\(Int(today.memoryPeakMB.rounded()))MB" : "—",
                today.memoryPeakMB / 1200, 0.5,
                graded(today.memoryPeakMB, warning: 540, critical: 600),
                "内存峰值偏高，封面交付或分析缓存占用大"),
        ]
    }

    static func dailyValue(rowID: String, snapshot: BatteryDailySnapshot) -> Double {
        switch rowID {
        case "playDuration": return snapshot.totalPlaySeconds / 3600
        case "trackChanges": return Double(snapshot.trackChanges)
        case "buffering": return snapshot.bufferingSeconds
        case "autoMixAnalysis": return Double(snapshot.autoMixAnalyses)
        case "orderPicks": return Double(snapshot.orderPicks)
        case "prefetchDiscards": return Double(snapshot.prefetchDiscards)
        case "lxResolutions": return Double(snapshot.lxResolutions)
        case "pluginResolutions": return Double(snapshot.pluginResolutions)
        case "resolutionRetries": return Double(snapshot.resolutionRetries)
        case "jsLX": return Double(snapshot.jsPeakPerMinuteLX)
        case "jsPlugin": return Double(snapshot.jsPeakPerMinutePlugin)
        case "tickRate": return snapshot.tickPeakPerSecond
        case "bgTasks": return Double(snapshot.bgTaskStarts)
        case "backgroundWakes": return Double(snapshot.backgroundWakes)
        case "widgetRefreshes": return Double(snapshot.widgetRefreshes)
        case "liveActivity": return Double(snapshot.liveActivityPushes)
        case "coverHits": return Double(snapshot.coverRealHits + snapshot.coverSynthetic)
        case "coverCircuit": return Double(snapshot.coverCircuitBreaks)
        case "coverInconclusive": return Double(snapshot.coverInconclusiveAttempts)
        case "coverWallRatio": return snapshot.coverWallRatioPercent ?? 0
        case "lyricFetches": return Double(snapshot.lyricFetches)
        case "lyricAbnormal": return snapshot.lyricAbnormalPercent ?? 0
        case "networkRequests": return Double(snapshot.networkRequests)
        case "networkTraffic": return Double(snapshot.networkDownBytes) / 1_048_576
        case "networkRetries": return Double(snapshot.networkRetries)
        case "downloads": return Double(snapshot.downloadBytes) / 1_048_576
        case "cacheMaintenance": return Double(snapshot.cacheEvictBytes) / 1_048_576
        case "memoryPeak": return snapshot.memoryPeakMB
        default: return 0
        }
    }

    static func dailyPeakText(rowID: String, values: [Double]) -> String {
        let peak = values.max() ?? 0
        switch rowID {
        case "playDuration": return String(format: "近 7 天最高 %.1f 小时/日", peak)
        case "buffering": return "近 7 天最高 \(formatSeconds(peak))/日"
        case "jsLX", "jsPlugin": return "近 7 天最高 \(Int(peak))/分钟"
        case "tickRate": return String(format: "近 7 天最高 %.2f/s", peak)
        case "coverWallRatio", "lyricAbnormal": return String(format: "近 7 天最高 %.1f%%", peak)
        case "networkTraffic", "downloads", "cacheMaintenance":
            return String(format: "近 7 天最高 %.0fMB/日", peak)
        case "memoryPeak": return "近 7 天最高 \(Int(peak.rounded()))MB"
        default: return "近 7 天最高 \(Int(peak)) 次/日"
        }
    }

    static func estimateText(today: BatteryDailySnapshot, charging: Bool) -> String {
        if charging { return "充电中，估算暂停" }
        guard today.batteryPlaySecondsAtDrain >= 600, today.batteryDrainPercent > 0 else {
            return "数据不足"
        }
        let perHour = today.batteryDrainPercent / (today.batteryPlaySecondsAtDrain / 3600)
        return String(format: "约 %.1f%%/小时（估算）", perHour)
    }

    // MARK: - Export

    static func exportText(now: Date, today: BatteryDailySnapshot,
                           rows: [BatteryMetricRow], trend: [BatteryTrendDay],
                           estimate: String, overheadText: String) -> String {
        let stampFormatter = DateFormatter()
        stampFormatter.locale = Locale(identifier: "zh-Hans")
        stampFormatter.dateFormat = "yyyy-MM-dd HH:mm"
        func value(_ id: String) -> String {
            rows.first { $0.id == id }?.valueText ?? "—"
        }
        var lines: [String] = []
        lines.append("Cyanic 电池用量报告 · \(stampFormatter.string(from: now))")
        lines.append("今日播放 \(formatDuration(today.totalPlaySeconds))（前台 \(formatDuration(today.foregroundPlaySeconds)) · 后台 \(formatDuration(today.backgroundPlaySeconds))）· 每播放小时电量估算 \(estimate)")
        lines.append("播放链：播放时长 \(value("playDuration")) · 切歌 \(value("trackChanges")) · 缓冲等待 \(value("buffering")) · AutoMix 分析 \(value("autoMixAnalysis")) · 智能顺序重排 \(value("orderPicks")) · 预取作废 \(value("prefetchDiscards")) · 解析 LX \(value("lxResolutions")) · 解析插件 \(value("pluginResolutions"))（含宿主平台源）· 解析失败重试 \(value("resolutionRetries"))")
        lines.append("后台与系统：JS 定时器 LX \(value("jsLX")) · 插件 \(value("jsPlugin")) · 三环 \(value("tickRate")) · BGTask \(value("bgTasks")) · 后台唤醒 \(value("backgroundWakes")) · 小组件刷新 \(value("widgetRefreshes"))（解码 \(today.widgetDecodes)）· Live Activity \(value("liveActivity"))")
        lines.append("封面与歌词：真动态命中·合成 \(value("coverHits")) · 熔断 \(value("coverCircuit")) · 未确证重试 \(value("coverInconclusive")) · 封面墙钟占比 \(value("coverWallRatio")) · 取词请求 \(value("lyricFetches")) · 逐字异常帧 \(value("lyricAbnormal"))")
        lines.append("网络与存储：请求 \(value("networkRequests"))（失败 \(today.networkFailures)）· 流量 \(value("networkTraffic")) · 失败重试 \(value("networkRetries")) · 下载 \(value("downloads")) · 缓存清扫·淘汰 \(value("cacheMaintenance")) · 内存峰值 \(value("memoryPeak"))")
        let abnormal = rows.filter { $0.status == .critical }
        if abnormal.isEmpty {
            lines.append("超参考线项：无")
        } else {
            lines.append("超参考线项：")
            for row in abnormal {
                lines.append("· \(row.name) \(row.valueText)\(row.reason.map { " — \($0)" } ?? "")")
            }
        }
        let trendText = trend.map { day in
            "\(String(day.id.suffix(5))) \(String(format: "%.1f", day.backgroundHours))"
        }.joined(separator: " · ")
        lines.append("近 7 天后台播放（小时）：\(trendText)")
        lines.append(overheadText)
        lines.append("口径：JS/三环速率为后台峰值；封面墙钟占比 = 后台封面墙钟/后台播放；电量估算由系统电量变化采样折算，非系统全天占比。")
        return lines.joined(separator: "\n")
    }

    // MARK: - Self check

    private func runSelfCheck() {
        var abnormal = BatteryDailySnapshot()
        abnormal.backgroundPlaySeconds = 3600
        abnormal.coverWallMsBackground = 774_000
        abnormal.tickPeakPerSecond = 1.47
        abnormal.coverInconclusiveAttempts = 3
        abnormal.coverInconclusiveTracksAtLimit = 1
        let abnormalRows = Self.evaluate(today: abnormal, charging: false)
        let coverRow = abnormalRows.first { $0.id == "coverWallRatio" }
        let tickRow = abnormalRows.first { $0.id == "tickRate" }
        var normal = BatteryDailySnapshot()
        normal.backgroundPlaySeconds = 3600
        normal.coverWallMsBackground = 154_800
        let normalCover = Self.evaluate(today: normal, charging: false)
            .first { $0.id == "coverWallRatio" }
        let passed = coverRow?.status == .critical
            && (coverRow?.reason?.isEmpty == false)
            && tickRow?.status == .warning
            && normalCover?.status == .normal
        DiagnosticLogStore.shared.append(
            level: passed ? .info : .warning,
            category: "能耗计数",
            message: "电池用量自检\(passed ? "通过" : "未通过")",
            detail: "异常注入：封面占比 21.5% → \(coverRow?.status.label ?? "缺行")，三环 1.47/s → \(tickRow?.status.label ?? "缺行")；正常样本 4.3% → \(normalCover?.status.label ?? "缺行")",
            runCategory: .energy)
    }

    // MARK: - Internals

    private func kindLocked() -> SegmentKind {
        if !lastPlaying { return .idle }
        if lastRendering { return appInForeground ? .foregroundPlay : .backgroundPlay }
        return .buffering
    }

    private func settleSegmentLocked(to now: Date) {
        loadLockedIfNeeded()
        guard segmentKind != .idle else {
            segmentStart = now
            return
        }
        var cursor = segmentStart
        let calendar = Calendar.current
        while cursor < now {
            let key = Self.dayKey(for: cursor)
            let startOfDay = calendar.startOfDay(for: cursor)
            let nextMidnight = calendar.date(byAdding: .day, value: 1, to: startOfDay) ?? now
            let portionEnd = min(now, nextMidnight)
            let seconds = portionEnd.timeIntervalSince(cursor)
            if seconds > 0 {
                var snapshot = days[key] ?? BatteryDailySnapshot()
                switch segmentKind {
                case .foregroundPlay: snapshot.foregroundPlaySeconds += seconds
                case .backgroundPlay: snapshot.backgroundPlaySeconds += seconds
                case .buffering: snapshot.bufferingSeconds += seconds
                case .idle: break
                }
                days[key] = snapshot
                if segmentKind == .foregroundPlay || segmentKind == .backgroundPlay {
                    cumulativePlaySeconds += seconds
                }
                dirty = true
            }
            cursor = portionEnd
        }
        segmentStart = now
    }

    private func trailingTickRateLocked(nowSecond: Int) -> Double {
        let elapsed = max(1, nowSecond - backgroundEnteredSecond + 1)
        let window = min(60, elapsed)
        let floor = nowSecond - window
        var sum = 0
        for (second, count) in tickBuckets where second > floor && second <= nowSecond {
            sum += count
        }
        return Double(sum) / Double(window)
    }

    #if os(iOS)
    /// 小组件电池计数读取（fix204c）：KumoneCore 看不到扩展侧
    /// NowPlayingWidgetStore，按 HomeWidgetStatePublisher 的候选
    /// 组同口径读共享 defaults 最大值；键名须与
    /// NowPlayingWidgetShared 的 batteryRefreshKey/batteryDecodeKey 一致。
    private static func widgetBatteryCounters() -> (refresh: Int, decode: Int) {
        var refresh = 0
        var decode = 0
        for id in HomeWidgetStatePublisher.candidateGroupIDs {
            guard let defaults = UserDefaults(suiteName: id) else { continue }
            refresh = max(refresh, defaults.integer(forKey: "battery.widgetRefreshCount.v1"))
            decode = max(decode, defaults.integer(forKey: "battery.widgetDecodeCount.v1"))
        }
        return (refresh, decode)
    }
    #endif

    private func ingestWidgetCountersLocked() {
        #if os(iOS)
        let counters = Self.widgetBatteryCounters()
        let refreshDelta = counters.refresh >= widgetRefreshBaseline
            ? counters.refresh - widgetRefreshBaseline : counters.refresh
        let decodeDelta = counters.decode >= widgetDecodeBaseline
            ? counters.decode - widgetDecodeBaseline : counters.decode
        if refreshDelta > 0 || decodeDelta > 0 {
            withTodayLocked {
                $0.widgetRefreshes += refreshDelta
                $0.widgetDecodes += decodeDelta
            }
        }
        widgetRefreshBaseline = counters.refresh
        widgetDecodeBaseline = counters.decode
        #endif
    }

    private func withTodayLocked(_ mutate: (inout BatteryDailySnapshot) -> Void) {
        loadLockedIfNeeded()
        let key = Self.dayKey(for: Date())
        var snapshot = days[key] ?? BatteryDailySnapshot()
        mutate(&snapshot)
        days[key] = snapshot
        dirty = true
    }

    // MARK: - Persistence

    private struct PersistedState: Codable {
        var days: [String: BatteryDailySnapshot] = [:]
        var cumulativePlaySeconds: Double = 0
        var lastBatteryLevel: Double = -1
        var lastBatteryPlaySeconds: Double = 0
        var widgetRefreshBaseline = 0
        var widgetDecodeBaseline = 0
        var noteCallCount = 0
        var aggregationMsTotal: Double = 0
        var aggregationDayKey = ""
    }

    private static var storageURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("EchoMusic", isDirectory: true)
            .appendingPathComponent("battery-usage.json")
    }

    private func loadIfNeeded() {
        lock.lock()
        loadLockedIfNeeded()
        lock.unlock()
    }

    private func loadLockedIfNeeded() {
        if loaded { return }
        loaded = true
        if let url = Self.storageURL,
           let data = try? Data(contentsOf: url),
           let state = try? JSONDecoder().decode(PersistedState.self, from: data) {
            days = state.days
            cumulativePlaySeconds = state.cumulativePlaySeconds
            lastBatteryLevel = state.lastBatteryLevel
            lastBatteryPlaySeconds = state.lastBatteryPlaySeconds
            widgetRefreshBaseline = state.widgetRefreshBaseline
            widgetDecodeBaseline = state.widgetDecodeBaseline
            noteCallCount = state.noteCallCount
            aggregationMsTotal = state.aggregationMsTotal
            aggregationDayKey = state.aggregationDayKey
        }
        // 日快照保留 30 天。
        let cutoff = Self.dayKey(for: Date().addingTimeInterval(-30 * 86400))
        days = days.filter { $0.key >= cutoff }
        segmentStart = Date()
    }

    private func saveLocked(force: Bool) {
        guard dirty || force else { return }
        let state = PersistedState(
            days: days,
            cumulativePlaySeconds: cumulativePlaySeconds,
            lastBatteryLevel: lastBatteryLevel,
            lastBatteryPlaySeconds: lastBatteryPlaySeconds,
            widgetRefreshBaseline: widgetRefreshBaseline,
            widgetDecodeBaseline: widgetDecodeBaseline,
            noteCallCount: noteCallCount,
            aggregationMsTotal: aggregationMsTotal,
            aggregationDayKey: aggregationDayKey)
        guard let url = Self.storageURL,
              let data = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        dirty = false
        lastSaveAt = Date()
    }

    // MARK: - Formatting

    static func dayKey(for date: Date) -> String {
        let components = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d",
                      components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }

    static func lastSevenDayKeys(endingAt now: Date) -> [String] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        return (0..<7).reversed().map { offset in
            dayKey(for: calendar.date(byAdding: .day, value: -offset, to: today) ?? today)
        }
    }

    static func dayLabel(forKey key: String) -> String {
        let parts = key.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              let date = Calendar.current.date(from: DateComponents(year: year, month: month, day: day))
        else { return key }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh-Hans")
        formatter.dateFormat = "EEE"
        return formatter.string(from: date)
    }

    static func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    static func formatHoursMinutes(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", total / 3600, (total % 3600) / 60)
    }

    static func formatSeconds(_ seconds: Double) -> String {
        if seconds < 60 { return "\(Int(seconds.rounded()))s" }
        return formatDuration(seconds)
    }

    static func formatMB(_ bytes: Int64) -> String {
        let megabytes = Double(bytes) / 1_048_576
        if megabytes >= 100 { return String(format: "%.0fMB", megabytes) }
        return String(format: "%.1fMB", megabytes)
    }

    static func formatCount(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "zh-Hans")
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    static func resolutionText(count: Int, ms: Int64) -> String {
        guard count > 0 else { return "0 次" }
        let average = Double(ms) / Double(count) / 1000
        return String(format: "%d 次 · 均 %.1fs", count, average)
    }

    private static func physFootprintMB() -> Double {
        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let vmResult = withUnsafeMutablePointer(to: &vmInfo) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &vmCount)
            }
        }
        if vmResult == KERN_SUCCESS {
            return Double(vmInfo.phys_footprint) / 1_048_576
        }
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return -1 }
        return Double(info.resident_size) / 1_048_576
    }
}
