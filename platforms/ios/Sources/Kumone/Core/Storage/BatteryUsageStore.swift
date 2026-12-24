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
    // fix222 面 A：后台 tick 全天均值口径（后台 tick 总数 /
    // 后台墙钟秒数）与分桶计数。字段只增，旧快照缺失按 0。
    var backgroundTickCount = 0
    var backgroundTickSeconds: Double = 0
    // fix249：三环 per-kind 后台计数（位置/AutoMix
    // 时钟/歌词采样），与 backgroundTickCount 同口径
    // （只记后台），三者之和应等于总数；字段只增，
    // 旧快照缺失按 0。
    var backgroundTickPositionCount = 0
    var backgroundTickAutoMixClockCount = 0
    var backgroundTickLyricSampleCount = 0
    var bgTaskPlaybackStarts = 0
    var bgTaskPlaybackSeconds: Double = 0
    var bgTaskAnalysisStarts = 0
    var bgTaskAnalysisSeconds: Double = 0
    var bgTaskReportingStarts = 0
    var bgTaskReportingSeconds: Double = 0
    var bgTaskMaintenanceStarts = 0
    var bgTaskMaintenanceSeconds: Double = 0
    var networkBuckets: [String: NetworkBucketStats] = [:]
    // fix223 item X4: shared-resolve accounting per
    // asking path (preResolve / lxLadder / prefetcher /
    // autoMix), so the report can prove the four
    // resolve paths consult one answer cache instead of
    // racing the same track independently.
    var resolveSharedByPath: [String: ResolveSharedStats] = [:]
    // fix227 item 1: prefetch work stopped by the
    // metered-network gate, per gate face （预解析 /
    // 共查 / 预取下载 / 分析下载 / 预取窗口）.
    var meteredGateSkips: [String: Int] = [:]
    var lyricCacheHits = 0
    var lyricCacheMisses = 0
    var memoryPeakContextText = ""
    var batteryDrainSteps = 0
    // fix222 整合：低电量/热延迟计数与任务级 start/end
    // 配对计数（悬挂任务在电池报告可见）。
    var analysisDeferredLowPower = 0
    var analysisDeferredThermal = 0
    // fix241: head/tail seam analysis that fell back
    // to full-track windows, by trigger. Both triggers
    // can fire on one track, so the two counts may sum
    // above the fallback track count; the report row
    // shows both. Field-additive, old snapshots read 0.
    var analysisFullFallbackBPM = 0
    var analysisFullFallbackLowConfidence = 0
    var taskLifecycle: [String: TaskLifecycleStats] = [:]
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

    /// fix222：后台 tick 全天均值（后台 tick 总数 / 后台
    /// 墙钟秒数）。后台累计不足 60 秒样本太小，返回 nil。
    var backgroundTickAveragePerSecond: Double? {
        guard backgroundTickSeconds >= 60 else { return nil }
        return Double(backgroundTickCount) / backgroundTickSeconds
    }

    /// fix222：取词缓存命中率。无样本返回 nil。
    var lyricCacheHitPercent: Double? {
        let total = lyricCacheHits + lyricCacheMisses
        guard total > 0 else { return nil }
        return Double(lyricCacheHits) / Double(total) * 100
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
        backgroundTickCount = try container.decodeIfPresent(Int.self, forKey: .backgroundTickCount) ?? 0
        backgroundTickSeconds = try container.decodeIfPresent(Double.self, forKey: .backgroundTickSeconds) ?? 0
        backgroundTickPositionCount = try container.decodeIfPresent(Int.self, forKey: .backgroundTickPositionCount) ?? 0
        backgroundTickAutoMixClockCount = try container.decodeIfPresent(Int.self, forKey: .backgroundTickAutoMixClockCount) ?? 0
        backgroundTickLyricSampleCount = try container.decodeIfPresent(Int.self, forKey: .backgroundTickLyricSampleCount) ?? 0
        bgTaskPlaybackStarts = try container.decodeIfPresent(Int.self, forKey: .bgTaskPlaybackStarts) ?? 0
        bgTaskPlaybackSeconds = try container.decodeIfPresent(Double.self, forKey: .bgTaskPlaybackSeconds) ?? 0
        bgTaskAnalysisStarts = try container.decodeIfPresent(Int.self, forKey: .bgTaskAnalysisStarts) ?? 0
        bgTaskAnalysisSeconds = try container.decodeIfPresent(Double.self, forKey: .bgTaskAnalysisSeconds) ?? 0
        bgTaskReportingStarts = try container.decodeIfPresent(Int.self, forKey: .bgTaskReportingStarts) ?? 0
        bgTaskReportingSeconds = try container.decodeIfPresent(Double.self, forKey: .bgTaskReportingSeconds) ?? 0
        bgTaskMaintenanceStarts = try container.decodeIfPresent(Int.self, forKey: .bgTaskMaintenanceStarts) ?? 0
        bgTaskMaintenanceSeconds = try container.decodeIfPresent(Double.self, forKey: .bgTaskMaintenanceSeconds) ?? 0
        networkBuckets = try container.decodeIfPresent([String: NetworkBucketStats].self, forKey: .networkBuckets) ?? [:]
        resolveSharedByPath = try container.decodeIfPresent([String: ResolveSharedStats].self, forKey: .resolveSharedByPath) ?? [:]
        meteredGateSkips = try container.decodeIfPresent([String: Int].self, forKey: .meteredGateSkips) ?? [:]
        lyricCacheHits = try container.decodeIfPresent(Int.self, forKey: .lyricCacheHits) ?? 0
        lyricCacheMisses = try container.decodeIfPresent(Int.self, forKey: .lyricCacheMisses) ?? 0
        memoryPeakContextText = try container.decodeIfPresent(String.self, forKey: .memoryPeakContextText) ?? ""
        batteryDrainSteps = try container.decodeIfPresent(Int.self, forKey: .batteryDrainSteps) ?? 0
        analysisDeferredLowPower = try container.decodeIfPresent(Int.self, forKey: .analysisDeferredLowPower) ?? 0
        analysisDeferredThermal = try container.decodeIfPresent(Int.self, forKey: .analysisDeferredThermal) ?? 0
        analysisFullFallbackBPM = try container.decodeIfPresent(Int.self, forKey: .analysisFullFallbackBPM) ?? 0
        analysisFullFallbackLowConfidence = try container.decodeIfPresent(Int.self, forKey: .analysisFullFallbackLowConfidence) ?? 0
        taskLifecycle = try container.decodeIfPresent([String: TaskLifecycleStats].self, forKey: .taskLifecycle) ?? [:]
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

// MARK: - fix222 面 A 计数 API（面 B/C 按此签名调用）

/// BGTask 分用途桶（fix222 §3.1-7）：非播放后台 1:39 的
/// 构成定量。playback = 播放保活/衔接任务，analysis =
/// AutoMix 分析，reporting = NCBL/QQ 上报批次，
/// maintenance = 缓存清扫/维护类。
enum BGTaskBucket: String, CaseIterable, Sendable {
    case playback
    case analysis
    case reporting
    case maintenance

    var label: String {
        switch self {
        case .playback: return "播放"
        case .analysis: return "分析"
        case .reporting: return "上报"
        case .maintenance: return "维护"
        }
    }
}

/// 网络分桶（fix222 §3.1-5）：8GB 流量构成定量。
enum NetworkBucket: String, CaseIterable, Sendable {
    case streaming
    case analysisDownload
    case prefetch
    case cover
    case lyrics
    case plugin
    case reporting
    case other

    var label: String {
        switch self {
        case .streaming: return "流媒体"
        case .analysisDownload: return "分析下载"
        case .prefetch: return "预取"
        case .cover: return "封面"
        case .lyrics: return "歌词"
        case .plugin: return "插件"
        case .reporting: return "上报"
        case .other: return "其他"
        }
    }
}

/// 单个网络桶的当日累计（请求数/失败数/上下行字节）。
struct NetworkBucketStats: Codable, Sendable {
    var requests = 0
    var failures = 0
    var bytesIn: Int64 = 0
    var bytesOut: Int64 = 0
}

/// fix223 item X4: one resolve path's use of the shared
/// prefetch answer cache. `requests` counts asks,
/// `cacheHits` asks answered without a new race, and
/// `joins` asks that waited on another path's in-flight
/// race for the same track + quality + source scope.
struct ResolveSharedStats: Codable, Sendable {
    var requests = 0
    var cacheHits = 0
    var joins = 0
    // fix227 item 4: asks answered by the shared
    // negative cache (noMatch 10 min / noStream 60 s)
    // instead of a fresh race.
    var negativeHits = 0

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        requests = try container.decodeIfPresent(Int.self, forKey: .requests) ?? 0
        cacheHits = try container.decodeIfPresent(Int.self, forKey: .cacheHits) ?? 0
        joins = try container.decodeIfPresent(Int.self, forKey: .joins) ?? 0
        negativeHits = try container.decodeIfPresent(Int.self, forKey: .negativeHits) ?? 0
    }

    private enum CodingKeys: String, CodingKey {
        case requests, cacheHits, joins, negativeHits
    }
}

/// The four prefetch-purpose resolve paths that share
/// one answer cache (fix223 item X4).
enum ResolveSharedPath: String, CaseIterable, Sendable {
    case preResolve
    case lxLadder
    case prefetcher
    case autoMix

    var label: String {
        switch self {
        case .preResolve: return "预解析"
        case .lxLadder: return "LX阶梯"
        case .prefetcher: return "队列预取"
        case .autoMix: return "AutoMix"
        }
    }
}

/// fix222：单类后台任务的当日 start/end 配对计数。
/// began 与 ended 不配平即有任务悬挂或漏计，电池
/// 报告「任务生命周期」行逐类显示。
struct TaskLifecycleStats: Codable, Sendable {
    var began = 0
    var ended = 0
    var inFlight: Int { max(0, began - ended) }
}

/// fix222：任务生命周期事件（面 B TaskLifecycleLedger
/// 转发至 store 计数，电池报告可见悬挂任务）。
enum TaskLifecycleEvent: Sendable {
    case began
    case ended
}

/// 内存峰值上下文分类（fix222 §3.1-7）：峰值采样时由
/// 当前 MemoryContextFlags 归类，拼成上下文串存入当日
/// 峰值记录，电池页与导出同显。
enum MemoryPeakContext: String, Sendable {
    case foregroundIdle
    case foregroundAnalysis
    case foregroundLyrics
    case backgroundAnalysis
    case backgroundLyrics
    case backgroundIdle
    case mixed

    static func classify(_ flags: MemoryContextFlags) -> MemoryPeakContext {
        let analysis = flags.analysisActive
        let lyrics = flags.lyricsInFlight > 0
        if analysis && lyrics { return .mixed }
        if flags.isForeground {
            if analysis { return .foregroundAnalysis }
            if lyrics { return .foregroundLyrics }
            return .foregroundIdle
        }
        if analysis { return .backgroundAnalysis }
        if lyrics { return .backgroundLyrics }
        return .backgroundIdle
    }

    /// 上下文串：分类 + 原始标志，报告里可直接读。
    func summaryText(flags: MemoryContextFlags) -> String {
        var parts: [String] = [flags.isForeground ? "前台" : "后台"]
        if flags.analysisActive { parts.append("分析中") }
        if flags.lyricsInFlight > 0 {
            parts.append("取词并发 \(flags.lyricsInFlight)")
        }
        if parts.count == 1 { parts.append("无分析/取词") }
        return parts.joined(separator: "·")
    }
}

/// 内存峰值上下文标志（fix222）：面 B/C 在分析开始/结束、
/// 取词入飞/完成时更新；isForeground 由本 store 的
/// 前后台通知维护，调用方无需手动同步。线程安全。
struct MemoryContextFlags: Sendable {
    var analysisActive = false
    var lyricsInFlight = 0
    var isForeground = true
}

final class MemoryContextFlagsStore: @unchecked Sendable {
    private let lock = NSLock()
    private var flags = MemoryContextFlags()

    // fix222 整合：面 B/C 调用点使用属性语法
    // （analysisActive = true / lyricsInFlight += 1 /
    // 读取 analysisActive），与下方方法入口同锁同义。
    var analysisActive: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return flags.analysisActive
        }
        set { setAnalysisActive(newValue) }
    }

    var lyricsInFlight: Int {
        get {
            lock.lock()
            defer { lock.unlock() }
            return flags.lyricsInFlight
        }
        set { setLyricsInFlight(newValue) }
    }

    func setAnalysisActive(_ active: Bool) {
        lock.lock()
        flags.analysisActive = active
        lock.unlock()
    }

    func setLyricsInFlight(_ count: Int) {
        lock.lock()
        flags.lyricsInFlight = max(0, count)
        lock.unlock()
    }

    func adjustLyricsInFlight(by delta: Int) {
        lock.lock()
        flags.lyricsInFlight = max(0, flags.lyricsInFlight + delta)
        lock.unlock()
    }

    func setForeground(_ foreground: Bool) {
        lock.lock()
        flags.isForeground = foreground
        lock.unlock()
    }

    func snapshot() -> MemoryContextFlags {
        lock.lock()
        defer { lock.unlock() }
        return flags
    }
}

final class BatteryUsageStore: @unchecked Sendable {
    static let shared = BatteryUsageStore()

    /// fix222：内存峰值上下文标志的静态入口。面 B/C 调用
    /// `BatteryUsageStore.memoryContextFlags.setAnalysisActive(_:)`
    /// / `adjustLyricsInFlight(by:)` 更新；前台标志由本
    /// store 的生命周期通知同步。
    static let memoryContextFlags = MemoryContextFlagsStore()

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
    // fix222：后台墙钟段起点（均值分母）。进入后台时记，
    // 回前台/终止时结算进当日 backgroundTickSeconds，
    // 跨午夜按天切分；报告生成时把进行中段的今日部分
    // 临时并入快照副本，不落盘重复计。
    private var backgroundSpanStart: Date?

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
            if UIApplication.shared.applicationState == .background {
                self?.handleBackground()
            }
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
        settleBackgroundSpanLocked(to: Date())
        Self.memoryContextFlags.setForeground(true)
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
        Self.memoryContextFlags.setForeground(false)
        backgroundEnteredSecond = Int(ProcessInfo.processInfo.systemUptime)
        backgroundSpanStart = Date()
        segmentKind = kindLocked()
        saveLocked(force: true)
        lock.unlock()
    }

    private func handleTerminate() {
        lock.lock()
        settleSegmentLocked(to: Date())
        settleBackgroundSpanLocked(to: Date())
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
                $0.batteryDrainSteps += 1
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
            // fix222：峰值分母固定 60s，后台不足 60s 不计
            // 峰值（短窗爆发不再放大成假峰值）；全天均值
            // 另行累计后台 tick 总数。
            let rate = trailingTickRateLocked(nowSecond: second)
            withTodayLocked {
                $0.backgroundTickCount += 1
                // fix249：per-kind 分桶落盘，报告行
                // 「三环分环计数」直接读此三数定位哪环
                // 在后台密唤醒。
                switch kind {
                case .position: $0.backgroundTickPositionCount += 1
                case .autoMixClock: $0.backgroundTickAutoMixClockCount += 1
                case .lyricSample: $0.backgroundTickLyricSampleCount += 1
                }
                if rate > $0.tickPeakPerSecond { $0.tickPeakPerSecond = rate }
            }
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

    // MARK: - fix222 分桶计数 API（面 B/C 调用）

    /// BGTask 分用途计数（fix222 §3.1-7）：任务结束时以
    /// 实际时长调用一次（计 1 次 + 秒数）。同时并入旧
    /// 总计数 bgTaskStarts/bgTaskSeconds 保持总行连续；
    /// 已迁移到本 API 的站点不要再叠加
    /// noteBackgroundTaskBegan/Ended 的旧计数。
    func recordBGTask(bucket: BGTaskBucket, seconds: Double) {
        lock.lock()
        noteCallCount += 1
        let clamped = max(0, seconds)
        withTodayLocked {
            $0.bgTaskStarts += 1
            $0.bgTaskSeconds += clamped
            switch bucket {
            case .playback:
                $0.bgTaskPlaybackStarts += 1
                $0.bgTaskPlaybackSeconds += clamped
            case .analysis:
                $0.bgTaskAnalysisStarts += 1
                $0.bgTaskAnalysisSeconds += clamped
            case .reporting:
                $0.bgTaskReportingStarts += 1
                $0.bgTaskReportingSeconds += clamped
            case .maintenance:
                $0.bgTaskMaintenanceStarts += 1
                $0.bgTaskMaintenanceSeconds += clamped
            }
        }
        lock.unlock()
    }

    /// 网络分桶计数（fix222 §3.1-5）：一次请求完成时
    /// 调用（请求数 +1，failed 时失败数 +1，字节按
    /// 实际上下行）。同时并入旧总计数
    /// networkRequests/networkFailures/上下行字节保持
    /// 总行连续；已迁移站点不要再叠加旧
    /// noteNetworkRequest/noteNetworkBytes/noteNetworkFailure。
    func recordNetwork(bucket: NetworkBucket, bytesIn: Int64, bytesOut: Int64, failed: Bool) {
        lock.lock()
        noteCallCount += 1
        let down = max(0, bytesIn)
        let up = max(0, bytesOut)
        withTodayLocked {
            $0.networkRequests += 1
            if failed { $0.networkFailures += 1 }
            $0.networkDownBytes += down
            $0.networkUpBytes += up
            var stats = $0.networkBuckets[bucket.rawValue] ?? NetworkBucketStats()
            stats.requests += 1
            if failed { stats.failures += 1 }
            stats.bytesIn += down
            stats.bytesOut += up
            $0.networkBuckets[bucket.rawValue] = stats
        }
        lock.unlock()
    }

    /// 同曲解析共查计数（fix223 item X4）：四条预取
    /// 解析路径每次向共享答案缓存提问时调用。
    /// hit = 缓存直接答复；join = 等待另一路径在途
    /// 的同曲竞速；两者皆否 = 本路径发起新竞速。
    /// 同曲重复竞速消除后，命中+并入应占请求大头。
    func recordResolveShared(path: ResolveSharedPath, hit: Bool, join: Bool,
                             negative: Bool = false) {
        lock.lock()
        noteCallCount += 1
        withTodayLocked {
            var stats = $0.resolveSharedByPath[path.rawValue] ?? ResolveSharedStats()
            stats.requests += 1
            if hit { stats.cacheHits += 1 }
            if join { stats.joins += 1 }
            if negative { stats.negativeHits += 1 }
            $0.resolveSharedByPath[path.rawValue] = stats
        }
        lock.unlock()
    }

    /// 计量门控停预取计数（fix227 item 1）：预取/预解析/
    /// 分析下载因蜂窝计量或低数据模式被停时调用，
    /// gate 为停下的面（预解析/共查/预取下载/分析
    /// 下载/预取窗口）。当前播放不受门控、不计数。
    func recordMeteredGateSkip(gate: String) {
        lock.lock()
        noteCallCount += 1
        withTodayLocked {
            $0.meteredGateSkips[gate, default: 0] += 1
        }
        lock.unlock()
    }

    /// 取词缓存命中计数（fix222 §3.1-5 附带）：每次取词
    /// 查缓存时调用，命中 true / 未命中走网络 false。
    func recordLyricsCache(hit: Bool) {
        lock.lock()
        noteCallCount += 1
        withTodayLocked {
            if hit { $0.lyricCacheHits += 1 } else { $0.lyricCacheMisses += 1 }
        }
        lock.unlock()
    }

    /// 低电量/热延迟计数（fix222，用户 23:44 拍板）：
    /// 非必要分析因低电量模式或热状态 serious+ 被延迟
    /// 时调用（lowPower=true 为低电量、false 为纯热）。
    func recordAnalysisDeferred(lowPower: Bool) {
        lock.lock()
        noteCallCount += 1
        withTodayLocked {
            if lowPower {
                $0.analysisDeferredLowPower += 1
            } else {
                $0.analysisDeferredThermal += 1
            }
        }
        lock.unlock()
    }

    /// 分析全曲回退计数（fix241）：头尾窗 BPM 分歧
    /// >6% 或合并置信度 <0.42 时分析扩到全曲窗口，
    /// 成本回弹到旧口径；按触发原因分别计数（同曲
    /// 可双触发），复测分析时长超标时可归因回退率。
    func recordAnalysisFullFallback(bpmDisagrees: Bool,
                                    lowConfidence: Bool) {
        lock.lock()
        noteCallCount += 1
        withTodayLocked {
            if bpmDisagrees {
                $0.analysisFullFallbackBPM += 1
            }
            if lowConfidence {
                $0.analysisFullFallbackLowConfidence += 1
            }
        }
        lock.unlock()
    }

    /// 任务级 start/end 配对计数（fix222，用户 23:43
    /// 点名核查）：面 B TaskLifecycleLedger 的 begin/end
    /// 转发至此，电池报告「任务生命周期」行逐类显示
    /// 开始/结束/在飞，悬挂任务可见。
    func recordTaskLifecycle(name: String, event: TaskLifecycleEvent) {
        lock.lock()
        noteCallCount += 1
        withTodayLocked {
            var stats = $0.taskLifecycle[name] ?? TaskLifecycleStats()
            switch event {
            case .began: stats.began += 1
            case .ended: stats.ended += 1
            }
            $0.taskLifecycle[name] = stats
        }
        lock.unlock()
    }

    /// 当日任务生命周期快照（电池页/导出读取）。
    func taskLifecycleSnapshot() -> [String: TaskLifecycleStats] {
        lock.lock()
        defer { lock.unlock() }
        loadLockedIfNeeded()
        return days[Self.dayKey(for: Date())]?.taskLifecycle ?? [:]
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
        // fix222：峰值刷新时拼上下文串（分析中/取词并发/
        // 前后台）存入当日峰值记录，电池页与导出同显。
        let flags = Self.memoryContextFlags.snapshot()
        let context = MemoryPeakContext.classify(flags)
        let contextText = context.summaryText(flags: flags)
        lock.lock()
        withTodayLocked {
            if megabytes > $0.memoryPeakMB {
                $0.memoryPeakMB = megabytes
                $0.memoryPeakContextText = contextText
            }
        }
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
        var today = days[Self.dayKey(for: Date())] ?? BatteryDailySnapshot()
        today.backgroundTickSeconds += liveBackgroundSecondsLocked(
            todayKey: Self.dayKey(for: Date()), now: Date())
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
        var daysCopy = days
        let charging = batteryCharging
        let calls = noteCallCount
        let aggregationBefore = aggregationMsTotal
        // fix222：进行中后台段的今日部分并入副本，均值
        // 分母实时出数（不落盘，结算时再正式入账）。
        let liveBackgroundSeconds = liveBackgroundSecondsLocked(todayKey: todayKey, now: now)
        if liveBackgroundSeconds > 0 {
            var liveToday = daysCopy[todayKey] ?? BatteryDailySnapshot()
            liveToday.backgroundTickSeconds += liveBackgroundSeconds
            daysCopy[todayKey] = liveToday
        }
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
        // fix222：三环均值与分桶行的展示串。
        let tickAverage = today.backgroundTickAveragePerSecond
        // fix249：三环 per-kind 后台计数行。
        let tickKindsText = "位置 \(today.backgroundTickPositionCount) · AutoMix时钟 \(today.backgroundTickAutoMixClockCount) · 歌词采样 \(today.backgroundTickLyricSampleCount)"
        let tickKindsTotal = today.backgroundTickPositionCount
            + today.backgroundTickAutoMixClockCount
            + today.backgroundTickLyricSampleCount
        let bgTaskBucketText = [
            "播放 \(today.bgTaskPlaybackStarts) 次·\(formatSeconds(today.bgTaskPlaybackSeconds))",
            "分析 \(today.bgTaskAnalysisStarts) 次·\(formatSeconds(today.bgTaskAnalysisSeconds))",
            "上报 \(today.bgTaskReportingStarts) 次·\(formatSeconds(today.bgTaskReportingSeconds))",
            "维护 \(today.bgTaskMaintenanceStarts) 次·\(formatSeconds(today.bgTaskMaintenanceSeconds))",
        ].joined(separator: " / ")
        let networkBucketText: String = {
            let parts = NetworkBucket.allCases.compactMap { bucket -> String? in
                guard let stats = today.networkBuckets[bucket.rawValue],
                      stats.requests > 0 else { return nil }
                return "\(bucket.label) \(formatCount(stats.requests)) 次 ↓\(formatMB(stats.bytesIn)) ↑\(formatMB(stats.bytesOut))（失败 \(stats.failures)）"
            }
            return parts.isEmpty ? "—" : parts.joined(separator: " · ")
        }()
        let resolveSharedText: String = {
            let parts = ResolveSharedPath.allCases.compactMap { path -> String? in
                guard let stats = today.resolveSharedByPath[path.rawValue],
                      stats.requests > 0 else { return nil }
                let negative = stats.negativeHits > 0 ? "·负缓存 \(stats.negativeHits)" : ""
                return "\(path.label) \(stats.requests) 问·命中 \(stats.cacheHits)·并入 \(stats.joins)\(negative)"
            }
            return parts.isEmpty ? "—" : parts.joined(separator: " / ")
        }()
        let meteredGateText: String = {
            let parts = today.meteredGateSkips.keys.sorted().compactMap { gate -> String? in
                guard let count = today.meteredGateSkips[gate], count > 0 else { return nil }
                return "\(gate) \(count) 次"
            }
            return parts.isEmpty ? "—" : parts.joined(separator: " / ")
        }()
        // fix241: the output sample-rate cap is a
        // settings default with no override point, so
        // the report reads the same default the decks
        // load with — the cap stays visible beside the
        // analysis rows it trades against.
        let sampleRateCap = CodaChainEngineSettings.default.maximumOutputSampleRate
        let sampleRateCapText = sampleRateCap > 0
            ? "\(Int((sampleRateCap / 1_000).rounded()))kHz"
            : "不封顶"
        let lyricCacheText = today.lyricCacheHitPercent.map {
            String(format: "命中率 %.0f%%（命中 %d / 未命中 %d）", $0, today.lyricCacheHits, today.lyricCacheMisses)
        } ?? "—"
        // fix222 整合：任务生命周期行（逐类开始/结束/
        // 在飞）与低电量/热延迟行。
        let taskLifecycleInFlight = today.taskLifecycle.values.reduce(0) { $0 + $1.inFlight }
        let taskLifecycleText: String = {
            let parts = today.taskLifecycle.keys.sorted().compactMap { name -> String? in
                guard let stats = today.taskLifecycle[name], stats.began > 0 else { return nil }
                return "\(name) 开始 \(stats.began) / 结束 \(stats.ended) / 在飞 \(stats.inFlight)"
            }
            return parts.isEmpty ? "—" : parts.joined(separator: "；")
        }()
        let memoryPeakText: String = {
            guard today.memoryPeakMB > 0 else { return "—" }
            let base = "\(Int(today.memoryPeakMB.rounded()))MB"
            return today.memoryPeakContextText.isEmpty
                ? base
                : "\(base)（\(today.memoryPeakContextText)）"
        }()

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
            row("analysisFullFallback", .playback, "分析全曲回退",
                "BPM分歧 \(today.analysisFullFallbackBPM) 次 · 低置信 \(today.analysisFullFallbackLowConfidence) 次",
                Double(today.analysisFullFallbackBPM
                    + today.analysisFullFallbackLowConfidence) / 20,
                nil, .normal, nil),
            row("sampleRateCap", .playback, "输出采样率封顶",
                sampleRateCapText,
                sampleRateCap / 192_000, nil, .normal, nil),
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
            row("resolveShared", .playback, "同曲解析共查",
                resolveSharedText,
                Double(today.resolveSharedByPath.values.reduce(0) { $0 + $1.requests }) / 200,
                nil, .normal, nil),
            row("meteredGate", .playback, "计量门控停预取",
                meteredGateText,
                Double(today.meteredGateSkips.values.reduce(0, +)) / 20,
                nil, .normal, nil),
            row("resolutionRetries", .playback, "解析失败重试",
                "\(today.resolutionRetries) 次",
                Double(today.resolutionRetries) / 16, 5.0 / 16,
                graded(Double(today.resolutionRetries), warning: 4, critical: 8),
                "解密失败换候选频繁，检查音源脚本质量"),
            // 后台与系统
            row("jsLX", .background, "JS 定时器 LX",
                "\(today.jsPeakPerMinuteLX)/分钟",
                Double(today.jsPeakPerMinuteLX) / 120, 0.5,
                graded(Double(today.jsPeakPerMinuteLX), warning: 30, critical: 60),
                "后台下限（one-shot 5s / interval 15s）未生效，或解析期豁免窗口过长、脚本在后台高频轮询"),
            row("jsPlugin", .background, "JS 定时器插件",
                "\(today.jsPeakPerMinutePlugin)/分钟",
                Double(today.jsPeakPerMinutePlugin) / 120, 0.5,
                graded(Double(today.jsPeakPerMinutePlugin), warning: 30, critical: 60),
                "后台 5s 下限未生效，或解析期豁免窗口过长、插件在后台高频轮询"),
            // fix222：峰值为满 60s 窗口径，曲末 10s 快速道
            // 窗口设计内可超稳态参考线，故峰值行按快速道
            // 窗口单独定线（临界 2.8 / 超线 4.0）；稳态
            // 参考线（1.2 / 2.0）改由全天均值行判定。
            row("tickRate", .background, "三环 tick/s（峰值）",
                String(format: "%.2f/s", today.tickPeakPerSecond),
                today.tickPeakPerSecond / 5.6, 0.5,
                graded(today.tickPeakPerSecond, warning: 2.8, critical: 4.0),
                "满 60s 窗峰值超快速道窗口设计线，检查快速道是否被 seek/回退武装长期占用"),
            row("tickAverage", .background, "三环 tick/s（后台全天均值）",
                tickAverage.map { String(format: "%.2f/s", $0) } ?? "—",
                (tickAverage ?? 0) / 2.4, 0.5,
                tickAverage.map { graded($0, warning: 1.2, critical: 2.0) } ?? .normal,
                "后台全天均值超稳态参考线，三环未对齐 1s 网格或后台唤醒偏密"),
            row("tickKinds", .background, "三环分环计数（后台）",
                tickKindsText,
                Double(tickKindsTotal) / 10_000, nil, .normal, nil),
            row("bgTasks", .background, "BGTask",
                "\(today.bgTaskStarts) 次 · \(formatSeconds(today.bgTaskSeconds))",
                Double(today.bgTaskStarts) / 40, nil, .normal, nil),
            row("bgTaskBuckets", .background, "BGTask 分用途",
                bgTaskBucketText,
                Double(today.bgTaskPlaybackStarts + today.bgTaskAnalysisStarts
                    + today.bgTaskReportingStarts + today.bgTaskMaintenanceStarts) / 40,
                nil, .normal, nil),
            row("taskLifecycle", .background, "任务生命周期",
                taskLifecycleText,
                Double(taskLifecycleInFlight) / 4, 0.5,
                taskLifecycleInFlight > 0 ? .warning : .normal,
                "有后台任务在飞（播放中属正常；暂停 5 分钟后应归零，未归零即任务悬挂）"),
            row("analysisDeferred", .background, "低电量/热延迟",
                "低电量 \(today.analysisDeferredLowPower) 次 · 热状态 \(today.analysisDeferredThermal) 次",
                Double(today.analysisDeferredLowPower + today.analysisDeferredThermal) / 20,
                nil, .normal, nil),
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
            row("lyricCache", .coverLyrics, "取词缓存命中",
                lyricCacheText,
                (today.lyricCacheHitPercent ?? 0) / 100, nil, .normal, nil),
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
            row("networkBuckets", .networkStorage, "网络分桶",
                networkBucketText,
                Double(today.networkBuckets.values.reduce(0) { $0 + $1.requests }) / 3000,
                nil, .normal, nil),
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
                memoryPeakText,
                today.memoryPeakMB / 1200, 0.5,
                graded(today.memoryPeakMB, warning: 540, critical: 600),
                "内存峰值偏高，结合峰值上下文（分析中/取词并发/前后台）定位占用来源"),
        ]
    }

    static func dailyValue(rowID: String, snapshot: BatteryDailySnapshot) -> Double {
        switch rowID {
        case "playDuration": return snapshot.totalPlaySeconds / 3600
        case "trackChanges": return Double(snapshot.trackChanges)
        case "buffering": return snapshot.bufferingSeconds
        case "autoMixAnalysis": return Double(snapshot.autoMixAnalyses)
        case "analysisFullFallback":
            return Double(snapshot.analysisFullFallbackBPM
                + snapshot.analysisFullFallbackLowConfidence)
        case "sampleRateCap":
            return CodaChainEngineSettings.default.maximumOutputSampleRate / 1_000
        case "meteredGate":
            return Double(snapshot.meteredGateSkips.values.reduce(0, +))
        case "orderPicks": return Double(snapshot.orderPicks)
        case "prefetchDiscards": return Double(snapshot.prefetchDiscards)
        case "lxResolutions": return Double(snapshot.lxResolutions)
        case "pluginResolutions": return Double(snapshot.pluginResolutions)
        case "resolutionRetries": return Double(snapshot.resolutionRetries)
        case "resolveShared":
            return Double(snapshot.resolveSharedByPath.values.reduce(0) { $0 + $1.requests })
        case "jsLX": return Double(snapshot.jsPeakPerMinuteLX)
        case "jsPlugin": return Double(snapshot.jsPeakPerMinutePlugin)
        case "tickRate": return snapshot.tickPeakPerSecond
        case "tickAverage": return snapshot.backgroundTickAveragePerSecond ?? 0
        case "tickKinds":
            return Double(snapshot.backgroundTickPositionCount
                + snapshot.backgroundTickAutoMixClockCount
                + snapshot.backgroundTickLyricSampleCount)
        case "bgTasks": return Double(snapshot.bgTaskStarts)
        case "bgTaskBuckets":
            return Double(snapshot.bgTaskPlaybackStarts + snapshot.bgTaskAnalysisStarts
                + snapshot.bgTaskReportingStarts + snapshot.bgTaskMaintenanceStarts)
        case "backgroundWakes": return Double(snapshot.backgroundWakes)
        case "widgetRefreshes": return Double(snapshot.widgetRefreshes)
        case "liveActivity": return Double(snapshot.liveActivityPushes)
        case "coverHits": return Double(snapshot.coverRealHits + snapshot.coverSynthetic)
        case "coverCircuit": return Double(snapshot.coverCircuitBreaks)
        case "coverInconclusive": return Double(snapshot.coverInconclusiveAttempts)
        case "coverWallRatio": return snapshot.coverWallRatioPercent ?? 0
        case "lyricFetches": return Double(snapshot.lyricFetches)
        case "lyricCache": return snapshot.lyricCacheHitPercent ?? 0
        case "lyricAbnormal": return snapshot.lyricAbnormalPercent ?? 0
        case "networkRequests": return Double(snapshot.networkRequests)
        case "networkTraffic": return Double(snapshot.networkDownBytes) / 1_048_576
        case "networkBuckets":
            return Double(snapshot.networkBuckets.values.reduce(0) { $0 + $1.requests })
        case "networkRetries": return Double(snapshot.networkRetries)
        case "downloads": return Double(snapshot.downloadBytes) / 1_048_576
        case "cacheMaintenance": return Double(snapshot.cacheEvictBytes) / 1_048_576
        case "memoryPeak": return snapshot.memoryPeakMB
        case "taskLifecycle":
            return Double(snapshot.taskLifecycle.values.reduce(0) { $0 + $1.inFlight })
        case "analysisDeferred":
            return Double(snapshot.analysisDeferredLowPower + snapshot.analysisDeferredThermal)
        default: return 0
        }
    }

    static func dailyPeakText(rowID: String, values: [Double]) -> String {
        let peak = values.max() ?? 0
        switch rowID {
        case "playDuration": return String(format: "近 7 天最高 %.1f 小时/日", peak)
        case "buffering": return "近 7 天最高 \(formatSeconds(peak))/日"
        case "jsLX", "jsPlugin": return "近 7 天最高 \(Int(peak))/分钟"
        case "tickRate":
            return String(format: "近 7 天最高 %.2f/s · 满 60s 窗峰值，曲末 10s 快速道窗口设计内可超稳态参考线", peak)
        case "tickAverage":
            return String(format: "近 7 天最高 %.2f/s · 后台全天均值，按稳态参考线（1.2/2.0）判定", peak)
        case "sampleRateCap": return String(format: "当前封顶 %.0fkHz（设置默认值）", peak)
        case "lyricCache": return String(format: "近 7 天最高命中率 %.0f%%", peak)
        case "coverWallRatio", "lyricAbnormal": return String(format: "近 7 天最高 %.1f%%", peak)
        case "networkTraffic", "downloads", "cacheMaintenance":
            return String(format: "近 7 天最高 %.0fMB/日", peak)
        case "memoryPeak": return "近 7 天最高 \(Int(peak.rounded()))MB"
        default: return "近 7 天最高 \(Int(peak)) 次/日"
        }
    }

    static func estimateText(today: BatteryDailySnapshot, charging: Bool) -> String {
        if charging { return "充电中，估算暂停" }
        // fix222 §3.2-14：累计电量下降 <5% 时台阶归因
        // 误差过大，不出估算；估算行标注样本电量步数与
        // 累计下降，避免把粗台阶折算当绝对值读。
        guard today.batteryDrainPercent >= 5,
              today.batteryPlaySecondsAtDrain >= 600 else {
            return String(
                format: "样本不足（累计下降 %.1f%% · %d 步，需 ≥5%%）",
                today.batteryDrainPercent, today.batteryDrainSteps)
        }
        let perHour = today.batteryDrainPercent / (today.batteryPlaySecondsAtDrain / 3600)
        return String(
            format: "约 %.1f%%/小时（估算 · 样本 %d 步 · 累计下降 %.1f%%）",
            perHour, today.batteryDrainSteps, today.batteryDrainPercent)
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
        lines.append("后台与系统：JS 定时器 LX \(value("jsLX")) · 插件 \(value("jsPlugin")) · 三环峰值 \(value("tickRate")) · 三环后台全天均值 \(value("tickAverage")) · 三环分环 \(value("tickKinds")) · BGTask \(value("bgTasks")) · 后台唤醒 \(value("backgroundWakes")) · 小组件刷新 \(value("widgetRefreshes"))（解码 \(today.widgetDecodes)）· Live Activity \(value("liveActivity"))")
        lines.append("BGTask 分用途：\(value("bgTaskBuckets"))")
        lines.append("任务生命周期：\(value("taskLifecycle"))")
        lines.append("低电量/热延迟：\(value("analysisDeferred"))")
        lines.append("分析全曲回退：\(value("analysisFullFallback")) · 输出采样率封顶：\(value("sampleRateCap")) · 计量门控停预取：\(value("meteredGate"))")
        lines.append("封面与歌词：真动态命中·合成 \(value("coverHits")) · 熔断 \(value("coverCircuit")) · 未确证重试 \(value("coverInconclusive")) · 封面墙钟占比 \(value("coverWallRatio")) · 取词请求 \(value("lyricFetches")) · 取词缓存 \(value("lyricCache")) · 逐字异常帧 \(value("lyricAbnormal"))")
        lines.append("网络与存储：请求 \(value("networkRequests"))（失败 \(today.networkFailures)）· 流量 \(value("networkTraffic")) · 失败重试 \(value("networkRetries")) · 下载 \(value("downloads")) · 缓存清扫·淘汰 \(value("cacheMaintenance")) · 内存峰值 \(value("memoryPeak"))")
        lines.append("网络分桶：\(value("networkBuckets"))")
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
        lines.append("口径：JS 速率为后台峰值（非解析期下限 LX one-shot 5s / interval 15s、插件 5s）；三环峰值为满 60s 窗口径（后台不足 60s 不计峰值，曲末 10s 快速道窗口设计内可超稳态参考线），三环均值为后台全天 tick/后台时长并按稳态参考线判定；封面墙钟占比 = 后台封面墙钟/后台播放；电量估算由系统电量变化采样折算，累计下降 <5% 不出估算，非系统全天占比。")
        return lines.joined(separator: "\n")
    }

    // MARK: - Self check

    private func runSelfCheck() {
        var abnormal = BatteryDailySnapshot()
        abnormal.backgroundPlaySeconds = 3600
        abnormal.coverWallMsBackground = 774_000
        abnormal.tickPeakPerSecond = 3.2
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
            detail: "异常注入：封面占比 21.5% → \(coverRow?.status.label ?? "缺行")，三环峰值 3.2/s → \(tickRow?.status.label ?? "缺行")；正常样本 4.3% → \(normalCover?.status.label ?? "缺行")",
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

    /// fix222：滑窗分母固定 60s。进入后台不足 60s 时
    /// 返回 0（不计峰值），满 60s 后按 trailing 60s
    /// 桶和 / 60 计。
    private func trailingTickRateLocked(nowSecond: Int) -> Double {
        let elapsed = nowSecond - backgroundEnteredSecond + 1
        guard elapsed >= 60 else { return 0 }
        let floor = nowSecond - 60
        var sum = 0
        for (second, count) in tickBuckets where second > floor && second <= nowSecond {
            sum += count
        }
        return Double(sum) / 60
    }

    /// fix222：结算一段后台墙钟进各日 backgroundTickSeconds
    /// （均值分母），跨午夜按天切分，口径同段落会计。
    private func settleBackgroundSpanLocked(to now: Date) {
        guard let start = backgroundSpanStart else { return }
        backgroundSpanStart = nil
        loadLockedIfNeeded()
        var cursor = start
        let calendar = Calendar.current
        while cursor < now {
            let key = Self.dayKey(for: cursor)
            let startOfDay = calendar.startOfDay(for: cursor)
            let nextMidnight = calendar.date(byAdding: .day, value: 1, to: startOfDay) ?? now
            let portionEnd = min(now, nextMidnight)
            let seconds = portionEnd.timeIntervalSince(cursor)
            if seconds > 0 {
                var snapshot = days[key] ?? BatteryDailySnapshot()
                snapshot.backgroundTickSeconds += seconds
                days[key] = snapshot
                dirty = true
            }
            cursor = portionEnd
        }
    }

    /// fix222：报告用快照——把进行中后台段的今日部分
    /// 并入副本的 backgroundTickSeconds（不落盘），
    /// 使全天均值在后台打开报告时也出数。
    private func liveBackgroundSecondsLocked(todayKey: String, now: Date) -> Double {
        guard let start = backgroundSpanStart else { return 0 }
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: now)
        let effectiveStart = max(start, todayStart)
        guard Self.dayKey(for: now) == todayKey, now > effectiveStart else { return 0 }
        return now.timeIntervalSince(effectiveStart)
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
