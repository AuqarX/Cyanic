#if os(iOS)
import Combine
import Foundation
import UIKit

/// 累计听歌时长与播放次数（资料卡片「听歌时长」、心跳上报共用）。
@MainActor
final class ListeningStatsStore: ObservableObject {
    static let shared = ListeningStatsStore()

    private let durationKey = "beans.playback.listeningDuration.v1"
    private let defaults = UserDefaults.standard

    @Published private(set) var totalSeconds: Double
    private let playCountKey = "moumusic.listening.playCount.v1"
    @Published private(set) var totalPlayCount: Int

    private let dailyKey = "moumusic.listening.daily.v1"
    /// 每天的听歌秒数（yyyyMMdd → 秒），保留最近 60 天。
    @Published private(set) var daily: [String: Double] = [:]

    private var segmentStart: TimeInterval?
    private var bag = Set<AnyCancellable>()
    private var flushTimer: Timer?
    /// Seconds accumulated since the last defaults write +
    /// publish. Background flushes only accumulate; the write
    /// (and the @Published churn) happens at most once a
    /// minute in the background and always on pause.
    private var pendingSeconds: Double = 0
    private var lastPersistAt: TimeInterval = 0

    private init() {
        totalSeconds = UserDefaults.standard.double(forKey: durationKey)
        totalPlayCount = UserDefaults.standard.integer(forKey: "moumusic.listening.playCount.v1")
        if let data = UserDefaults.standard.data(forKey: "moumusic.listening.daily.v1"),
           let decoded = try? JSONDecoder().decode([String: Double].self, from: data) {
            daily = decoded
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
        if daily.count > 60 {
            for old in daily.keys.sorted().prefix(daily.count - 60) { daily[old] = nil }
        }
        if let data = try? JSONEncoder().encode(daily) {
            defaults.set(data, forKey: dailyKey)
        }
    }

    func minutes(on date: Date) -> Double {
        (daily[Self.dayKey(date)] ?? 0) / 60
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
        player.$isPlaying
            .removeDuplicates()
            .sink { [weak self] playing in self?.playingChanged(playing) }
            .store(in: &bag)
        player.$currentTrack
            .compactMap { $0?.playbackKey }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.countPlay() }
            .store(in: &bag)
        // 后台节流（#137 P5）：刷盘 Timer 间隔随场景
        // 切换——前台 15 秒、后台 60 秒，后台不再每
        // 15 秒唤醒主运行循环。进后台先强制落盘一
        // 次（防挂起/被杀丢累计），回前台立即落盘
        // 刷新卡片数字再恢复 15 秒。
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
    }

    private func sceneBackgrounded() {
        guard segmentStart != nil else { return }
        flush(continueSegment: true, forcePersist: true)
        scheduleFlushTimer(interval: 60)
    }

    private func sceneForegrounded() {
        guard segmentStart != nil else { return }
        flush(continueSegment: true, forcePersist: true)
        // willEnterForeground 时 applicationState 仍为
        // 后台态，间隔按目标场景显式给，不现读状态。
        scheduleFlushTimer(interval: 15)
    }

    /// 刷盘 Timer：前台 15 秒、后台 60 秒；容差为
    /// 间隔的 20%，允许系统合并唤醒。累计按
    /// segmentStart 时间差结算，间隔变化不影响
    /// 计时精度。
    private func scheduleFlushTimer(interval: TimeInterval? = nil) {
        flushTimer?.invalidate()
        let inBackground = UIApplication.shared.applicationState == .background
        let interval: TimeInterval = interval ?? (inBackground ? 60 : 15)
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.flush(continueSegment: true) }
        }
        timer.tolerance = interval * 0.2
        flushTimer = timer
    }

    private func countPlay() {
        totalPlayCount += 1
        defaults.set(totalPlayCount, forKey: playCountKey)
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
#endif
