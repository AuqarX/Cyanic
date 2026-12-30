#if os(iOS)
import Combine
import Foundation
import Observation
import UIKit

/// 累计听歌时长与播放次数（资料卡片「听歌时长」、心跳上报共用）。
@MainActor
@Observable
final class ListeningStatsStore {
    static let shared = ListeningStatsStore()

    @ObservationIgnored private let durationKey = "beans.playback.listeningDuration.v1"
    @ObservationIgnored private let defaults = UserDefaults.standard

    private(set) var totalSeconds: Double
    @ObservationIgnored private let playCountKey = "moumusic.listening.playCount.v1"
    private(set) var totalPlayCount: Int

    @ObservationIgnored private let dailyKey = "moumusic.listening.daily.v1"
    /// 每天的听歌秒数（yyyyMMdd → 秒），保留最近 400 天
    /// （听歌报告「今年」范围与去年同期环比需要跨年
    /// 数据；旧 60 天口径下已淘汰的历史无法补回）。
    private(set) var daily: [String: Double] = [:]

    @ObservationIgnored private let eventsKey = "moumusic.listening.events.v1"
    /// 逐曲播放事件（听歌报告歌手/歌曲/时段/平台统计
    /// 的数据源）：与播放计数同口径落账（首曲基线
    /// 不计、重复 key 不重计），秒数随段结算累加到
    /// 当前事件。保留最近 400 天且至多 4000 条。
    private(set) var events: [ListeningEvent] = []

    @ObservationIgnored private let dayCoversKey = "moumusic.listening.dayCovers.v1"
    /// 按天补齐的代表封面（yyyyMMdd → picUrl，fix209）：
    /// 逐曲事件日志 2026-12-19 才引入，此前天数只有
    /// daily 秒数、无事件，月历格无封面可取；补图从
    /// 平台最近播放（带 playedAt）按天回填并落盘，
    /// 事件被 4000 条上限淘汰的旧天同样靠它兜底。
    private(set) var backfilledDayCovers: [String: String] = [:]

    /// 当前播放事件的 id（flush 时把结算秒数归到它）。
    @ObservationIgnored private var currentEventID: UUID?

    @ObservationIgnored private var segmentStart: TimeInterval?
    @ObservationIgnored private var bag = Set<AnyCancellable>()
    /// 播放器观察跟踪代际（#139）：attach 重挂时递增，作废
    /// 重挂前未落地的旧 onChange 跳线程回调，避免双链续订。
    @ObservationIgnored private var trackingGeneration = 0
    /// isPlaying 去重基线（等价旧 sink 的 removeDuplicates）。
    @ObservationIgnored private var lastPlaying: Bool?
    /// currentTrack 计数状态机（等价旧 sink 的
    /// compactMap + removeDuplicates + dropFirst，见 observeTrackKey）。
    @ObservationIgnored private var didDropFirstKey = false
    @ObservationIgnored private var lastCountedKey: String?
    @ObservationIgnored private var flushTimer: Timer?
    /// Seconds accumulated since the last defaults write +
    /// publish. Flushes only accumulate between persists;
    /// the write (and the publish churn) happens at most
    /// once a minute and always on pause (H04).
    @ObservationIgnored private var pendingSeconds: Double = 0
    @ObservationIgnored private var lastPersistAt: TimeInterval = 0

    private init() {
        totalSeconds = UserDefaults.standard.double(forKey: durationKey)
        totalPlayCount = UserDefaults.standard.integer(forKey: "moumusic.listening.playCount.v1")
        if let data = UserDefaults.standard.data(forKey: "moumusic.listening.daily.v1"),
           let decoded = try? JSONDecoder().decode([String: Double].self, from: data) {
            daily = decoded
        }
        if let data = UserDefaults.standard.data(forKey: "moumusic.listening.events.v1"),
           let decoded = try? JSONDecoder().decode([ListeningEvent].self, from: data) {
            events = decoded
        }
        if let data = UserDefaults.standard.data(forKey: "moumusic.listening.dayCovers.v1"),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            backfilledDayCovers = decoded
        }
    }

    private static func dayKey(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private func addToday(_ seconds: Double) {
        guard seconds > 0 else { return }
        let key = Self.dayKey(Date())
        daily[key, default: 0] += seconds
        let cutoffKey = Self.dayKey(Date().addingTimeInterval(-400 * 86400))
        for old in daily.keys where old < cutoffKey { daily[old] = nil }
        if let data = try? JSONEncoder().encode(daily) {
            defaults.set(data, forKey: dailyKey)
        }
    }

    func minutes(on date: Date) -> Double {
        (daily[Self.dayKey(date)] ?? 0) / 60
    }

    /// 区间总秒数（按天粒度，[start, end) 内每天的
    /// daily 秒数求和）：听歌报告环比与区间总时长用。
    func seconds(from start: Date, to end: Date) -> Double {
        let cal = Calendar.current
        var total = 0.0
        var day = cal.startOfDay(for: start)
        let limit = cal.startOfDay(for: end)
        while day < limit {
            total += daily[Self.dayKey(day)] ?? 0
            guard let next = cal.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return total
    }

    /// 区间内播放事件（按 startedAt 落入 [start, end)）。
    func events(from start: Date, to end: Date) -> [ListeningEvent] {
        events.filter { $0.startedAt >= start && $0.startedAt < end }
    }

    /// 某天补齐的代表封面（无补图返回 nil）。
    func backfilledCover(on date: Date) -> URL? {
        backfilledDayCovers[Self.dayKey(date)].flatMap { URL(string: $0) }
    }

    /// 合并按天补图（fix209）：同日先到先得、不覆盖
    /// 已有补图（代表封面保持稳定），有新增才落盘。
    /// 返回实际新增天数。
    @discardableResult
    func mergeBackfilledDayCovers(_ entries: [(day: Date, picUrl: String)]) -> Int {
        var added = 0
        for entry in entries where !entry.picUrl.isEmpty {
            let key = Self.dayKey(entry.day)
            guard backfilledDayCovers[key] == nil else { continue }
            backfilledDayCovers[key] = entry.picUrl
            added += 1
        }
        guard added > 0 else { return 0 }
        if let data = try? JSONEncoder().encode(backfilledDayCovers) {
            defaults.set(data, forKey: dayCoversKey)
        }
        return added
    }

    /// 合并备份导入的按天补图（fix210）：键为 yyyyMMdd
    /// 字符串，与落盘格式一致；同日已有补图不覆盖，
    /// 键形不合法（非 8 位数字）或 URL 不可解析的条目
    /// 跳过。有新增才落盘，返回实际新增天数。
    @discardableResult
    func mergeImportedDayCovers(_ entries: [String: String]) -> Int {
        var added = 0
        for (key, picUrl) in entries {
            guard key.count == 8, key.allSatisfy({ $0.isNumber }),
                  !picUrl.isEmpty, URL(string: picUrl) != nil,
                  backfilledDayCovers[key] == nil else { continue }
            backfilledDayCovers[key] = picUrl
            added += 1
        }
        guard added > 0 else { return 0 }
        if let data = try? JSONEncoder().encode(backfilledDayCovers) {
            defaults.set(data, forKey: dayCoversKey)
        }
        return added
    }

    /// 最近 7 天（含今天）的听歌分钟数与星期标签，旧 → 新。
    func lastSevenDays() -> [(label: String, minutes: Double)] {
        let cal = Calendar.current
        let symbols = ["日", "一", "二", "三", "四", "五", "六"]
        return (0..<7).reversed().map { offset in
            let date = cal.date(byAdding: .day, value: -offset, to: Date()) ?? Date()
            let weekday = cal.component(.weekday, from: date) - 1
            return (symbols[weekday], (daily[Self.dayKey(date)] ?? 0) / 60)
        }
    }

    /// 连续听歌天数（今天没听则从昨天往回算）。
    var streakDays: Int {
        let cal = Calendar.current
        var count = 0
        var day = Date()
        if (daily[Self.dayKey(day)] ?? 0) < 60 { day = cal.date(byAdding: .day, value: -1, to: day) ?? day }
        while (daily[Self.dayKey(day)] ?? 0) >= 60 {
            count += 1
            day = cal.date(byAdding: .day, value: -1, to: day) ?? day
        }
        return count
    }

    func attach(_ player: PlayerService) {
        bag.removeAll()
        // PlayerService 为 @Observable（#139）：isPlaying/currentTrack
        // 改 withObservationTracking 续订（见 trackPlayer）。先以当前
        // 曲目 key 做基线观察（等价旧订阅的即时发射加 dropFirst），
        // 再挂跟踪；isPlaying 基线在下方 playingChanged 后落定。
        trackingGeneration += 1
        currentEventID = nil
        lastPlaying = nil
        didDropFirstKey = false
        lastCountedKey = nil
        observeTrackKey(player.currentTrack)
        trackPlayer(player, generation: trackingGeneration)
        // 刷盘 Timer 间隔随场景切换（#137 P5 +
        // 发热治理 H04）：前台 60 秒、后台 60 秒
        // （前台原 15 秒，每次都编码 daily JSON 写
        // defaults 并发布 @Observable）。进后台先
        // 强制落盘一次（防挂起/被杀丢累计），回
        // 前台立即落盘刷新卡片数字再恢复 60 秒；
        // 暂停落盘仍即时，卡片数字至多滞后 60 秒。
        NotificationCenter.default.publisher(
            for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                Task { @MainActor in self?.sceneBackgrounded() }
            }
            .store(in: &bag)
        NotificationCenter.default.publisher(
            for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in
                Task { @MainActor in self?.sceneForegrounded() }
            }
            .store(in: &bag)
        playingChanged(player.isPlaying)
        lastPlaying = player.isPlaying
    }

    /// 观察 isPlaying 与 currentTrack（#139）：任一将变时跳主
    /// 线程按去重/计数状态机处理并续订。onChange 在属性将变
    /// 时触发，跳线程后读到新值；本类与播放器同为 @MainActor，
    /// 处理与续订同段完成不丢变化。统计语义与旧 Combine sink
    /// 逐项等价（见 observeTrackKey 与 lastPlaying 守卫）。
    private func trackPlayer(_ player: PlayerService, generation: Int) {
        withObservationTracking {
            _ = player.isPlaying
            _ = player.currentTrack
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.trackingGeneration == generation else { return }
                if self.lastPlaying != player.isPlaying {
                    self.lastPlaying = player.isPlaying
                    self.playingChanged(player.isPlaying)
                }
                self.observeTrackKey(player.currentTrack)
                self.trackPlayer(player, generation: generation)
            }
        }
    }

    /// 等价于旧 $currentTrack.compactMap{playbackKey}
    /// .removeDuplicates().dropFirst()：nil 忽略（compactMap）；
    /// 首个非 nil key 只作基线不计数（dropFirst，含 attach 时
    /// 已在播曲目与 attach 后首播曲目两种旧语义）；其后与上
    /// 一个已见 key 不同才计数（removeDuplicates，中间的 nil
    /// 不重置基线）。
    private func observeTrackKey(_ track: Track?) {
        guard let track else { return }
        let key = track.playbackKey
        guard didDropFirstKey else {
            didDropFirstKey = true
            lastCountedKey = key
            return
        }
        guard key != lastCountedKey else { return }
        lastCountedKey = key
        countPlay(track)
    }

    private func sceneBackgrounded() {
        if segmentStart != nil {
            flush(continueSegment: true, forcePersist: true)
            scheduleFlushTimer(interval: 60)
        }
        // 进后台强制落事件盘（防节流窗内被杀丢增量）。
        persistEvents(force: true)
    }

    private func sceneForegrounded() {
        guard segmentStart != nil else { return }
        flush(continueSegment: true, forcePersist: true)
        // willEnterForeground 时 applicationState 仍为
        // 后台态，间隔按目标场景显式给，不现读状态。
        scheduleFlushTimer(interval: 60)
    }

    /// 刷盘 Timer：前台 60 秒、后台 60 秒（H04）；
    /// 容差为间隔的 20%，允许系统合并唤醒。累计按
    /// segmentStart 时间差结算，间隔变化不影响
    /// 计时精度。
    private func scheduleFlushTimer(interval: TimeInterval? = nil) {
        flushTimer?.invalidate()
        let interval: TimeInterval = interval ?? 60
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.flush(continueSegment: true) }
        }
        timer.tolerance = interval * 0.2
        flushTimer = timer
    }

    private func countPlay(_ track: Track) {
        // 切歌先把上一首未结算的段秒数落到旧事件，
        // 再开新事件，避免跨曲串账（段结算口径与
        // 暂停/定时 flush 一致）。
        flush(continueSegment: segmentStart != nil, forcePersist: true)
        totalPlayCount += 1
        defaults.set(totalPlayCount, forKey: playCountKey)
        let event = ListeningEvent(track: track, startedAt: Date())
        events.append(event)
        currentEventID = event.id
        pruneEvents()
        persistEvents()
        // 当日代表封面种子（fix209）：本曲封面 URL 落
        // 补图表（先到先得），事件日后被淘汰时月历
        // 仍有封面；本曲无封面 URL 时从同曲历史事件
        // 继承，避免无图曲目把当天封面带空。
        let ownPic = track.album.picUrl.flatMap { $0.isEmpty ? nil : $0 }
        let inheritedPic = ownPic ?? events.last {
            $0.track.playbackKey == track.playbackKey
                && !($0.track.album.picUrl ?? "").isEmpty
        }?.track.album.picUrl
        if let inheritedPic {
            mergeBackfilledDayCovers([(day: Date(), picUrl: inheritedPic)])
        }
        // 落账诊断（fix170）：平台归属键随事件一起
        // 记录，报告平台分布缺某平台时可从日志直接
        // 核对事件是否落账、归属是否正确。
        DiagnosticLogStore.shared.append(
            level: .info, category: "听歌统计",
            message: "逐曲事件已落账",
            detail: "平台=\(event.platformKey) 歌曲=\(track.name) 事件总数=\(events.count)",
            runCategory: .playback)
    }

    /// 事件保留窗：最近 400 天且至多 4000 条，超限
    /// 从最旧淘汰（与 daily 400 天口径对齐）。
    private func pruneEvents() {
        let cutoff = Date().addingTimeInterval(-400 * 86400)
        events.removeAll { $0.startedAt < cutoff }
        if events.count > 4000 {
            events.removeFirst(events.count - 4000)
        }
        if let currentEventID, !events.contains(where: { $0.id == currentEventID }) {
            self.currentEventID = nil
        }
    }

    @ObservationIgnored private var lastEventsPersistAt: TimeInterval = 0
    @ObservationIgnored private let persistQueue = DispatchQueue(
        label: "com.cyanic.listening-stats.persist", qos: .utility)

    /// 事件落盘节流：主线程只做 O(1) 写时复制快照，
    /// JSON 编码与 UserDefaults 写盘移至后台 utility 队列；
    /// 后台连续播放时延长至 180 秒一写（暂停/切歌/前后台
    /// 切换仍立即 force 落盘，不丢增量）。
    private func persistEvents(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        let minInterval: TimeInterval =
            UIApplication.shared.applicationState == .background ? 180 : 10
        guard force || now - lastEventsPersistAt >= minInterval else { return }
        lastEventsPersistAt = now
        let snapshot = events
        let key = eventsKey
        persistQueue.async {
            if let data = try? JSONEncoder().encode(snapshot) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
    }

    private func playingChanged(_ playing: Bool) {
        if playing {
            guard segmentStart == nil else { return }
            segmentStart = ProcessInfo.processInfo.systemUptime
            scheduleFlushTimer()
        } else {
            flush(continueSegment: false)
            flushTimer?.invalidate()
            flushTimer = nil
        }
    }

    private func flush(continueSegment: Bool, forcePersist: Bool = false) {
        guard let start = segmentStart else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let delta = max(0, now - start)
        segmentStart = continueSegment ? now : nil
        pendingSeconds += delta
        // Background: accumulate silently and persist at most
        // once a minute (240 → 60 main-runloop writes an hour,
        // no @Published churn while nobody can see the card).
        // Pause, foreground and scene-transition flushes
        // persist immediately.
        let inBackground = UIApplication.shared.applicationState == .background
        if continueSegment, inBackground, !forcePersist, now - lastPersistAt < 60 {
            return
        }
        lastPersistAt = now
        let accumulated = pendingSeconds
        pendingSeconds = 0
        totalSeconds += accumulated
        addToday(accumulated)
        defaults.set(totalSeconds, forKey: durationKey)
        if accumulated > 0, let currentEventID,
           let index = events.firstIndex(where: { $0.id == currentEventID }) {
            events[index].seconds += accumulated
            persistEvents()
        }
    }

    /// 例如「12小时34分」「45分钟」「30秒」
    var formattedDuration: String {
        let s = Int(totalSeconds)
        let h = s / 3600
        let m = (s % 3600) / 60
        if h > 0 { return "\(h)小时\(m)分" }
        if m > 0 { return "\(m)分钟" }
        return "\(s)秒"
    }
}

/// 一次播放的逐曲记录：起播时刻 + 实际收听秒数
/// （随段结算累加，暂停不计）。曲目本体整存，
/// 报告页的封面/歌手/点播队列直接复用，不再
/// 回查目录。平台归属按曲目 source 判定。
struct ListeningEvent: Codable, Identifiable, Sendable {
    var id: UUID
    var track: Track
    var startedAt: Date
    var seconds: Double

    init(track: Track, startedAt: Date) {
        self.id = UUID()
        self.track = track
        self.startedAt = startedAt
        self.seconds = 0
    }

    /// 平台桶键：曲目 source（缺省网易云），归一到
    /// 目录码（wy/tx/kg/kw）。source 缺失时依次看
    /// metadata 的 source 与 plugin_source（插件身份
    /// 键 qq/netease 映射回目录码），避免插件曲目
    /// 因身份键形态落进网易云桶（fix170）。
    var platformKey: String {
        let raw = track.source
            ?? track.sourceMetadata["source"]
            ?? track.sourceMetadata["plugin_source"]
            ?? "wy"
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "wy", "163", "netease", "neteasecloudmusic", "netease-cloud-music", "cloudmusic":
            return "wy"
        case "tx", "qq", "qqmusic", "qq-music":
            return "tx"
        case "qs", "qishui", "qishui-music", "soda":
            return "qs"
        case "kg", "kugou":
            return "kg"
        case "kw", "kuwo":
            return "kw"
        case let other:
            return other
        }
    }
}
#endif
