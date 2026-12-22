import SwiftUI

enum LyricsRefreshRate: Int, CaseIterable, Identifiable {
    case fps30 = 30
    case fps60 = 60
    case fps90 = 90
    case fps120 = 120

    /// 默认 120fps（fix254 恢复 ProMotion 默认）：
    /// fix223 F3 曾把默认降到 60 省电，但逐字前沿
    /// 推进与行切换弹簧在 60 下步进感明显（真机
    /// 判定），故常态稳态帧率恢复 120
    /// （timelineMinimumInterval 为 nil、走原生
    /// ProMotion 节拍）。发热收益面保留：受限档
    /// （低电量 / serious 热 / 应用内省电）仍封
    /// 30，静止门控与长间奏降帧不变；用户仍可
    /// 在设置里显式选 30/60/90。
    static let defaultValue = LyricsRefreshRate.fps120
    static let lowPowerValue = LyricsRefreshRate.fps30

    var id: Int { rawValue }

    var title: String {
        "\(rawValue) FPS"
    }

    var minimumInterval: TimeInterval {
        1.0 / Double(rawValue)
    }

    /// Vsync-safe interval for `TimelineView(.animation(minimumInterval:))`.
    /// Passing an exact `1 / fps` causes SwiftUI to skip display beats whenever
    /// actual frame timestamps arrive microseconds early (turning 60Hz into
    /// juddery 30–40fps and 120Hz into 60–80fps). `nil` locks 120 FPS to the
    /// display's native ProMotion cadence, while lower caps leave enough
    /// headroom to hit exact integer divisors of 60/120Hz without beat-skipping.
    var timelineMinimumInterval: TimeInterval? {
        switch self {
        case .fps120:
            nil
        case .fps90:
            0.9 / Double(rawValue)
        case .fps60, .fps30:
            0.85 / Double(rawValue)
        }
    }

    func capped(at cap: LyricsRefreshRate) -> LyricsRefreshRate {
        rawValue <= cap.rawValue ? self : cap
    }

    /// The rate lyric timelines actually run at: the user's
    /// setting is the ceiling, and the unified power
    /// constraint (fix227-B: system Low Power Mode, a
    /// serious-or-worse thermal state, or the in-app
    /// power-saving switch — `PowerConstraintPolicy`)
    /// caps it at 30 FPS. Injected as
    /// `effectiveLyricsRefreshRate` by MeloXLyricsHost;
    /// without that injection every SwiftUI lyric timeline
    /// silently runs at the 120 FPS environment default.
    /// The Melisma surface derives its fpsCap from this
    /// same effective rate, so both lyric surfaces degrade
    /// together; the fix225 static-frame skip overlays on
    /// top (static spans stop the display link, active
    /// spans run at this rate).
    static func effective(
        user: LyricsRefreshRate,
        constrained: Bool
    ) -> LyricsRefreshRate {
        constrained ? user.capped(at: lowPowerValue) : user
    }
}

private struct EffectiveLyricsRefreshRateKey: EnvironmentKey {
    static let defaultValue = LyricsRefreshRate.defaultValue
}

extension EnvironmentValues {
    var effectiveLyricsRefreshRate: LyricsRefreshRate {
        get { self[EffectiveLyricsRefreshRateKey.self] }
        set { self[EffectiveLyricsRefreshRateKey.self] = newValue }
    }
}

/// 歌词静止帧跳过门控（fix225）：逐字歌词的视觉
/// 变化是字级离散事件——音节内揭示连续推进，
/// 音节之间、行与行之间的空白段画面静止。本门
/// 控按歌词事件表判定当前时刻是否处于「已落定
/// 的静止段」，是则宿主把渲染 cadence 降到事件
/// 驱动（下一事件时刻唤醒），事件时刻零延迟恢
/// 复连续帧，逐字同步精度不变。
///
/// 静止判定（保守口径）：
/// - 当前时刻不在任何音节内部（主唱与背景和声
///   皆算）：音节内揭示/长音强调连续变化；
/// - 距上一事件（音节起止、行起止、背景和声
///   起止）已过落定窗 `settleInterval`：行切换
///   弹簧与字强调弹簧落定后才算静止；
/// - 距下一事件的剩余静止时长大于
///   `minimumStaticGap`：短间隙不值得停启。
enum LyricsStaticFrameGate {
    /// 事件后弹簧落定窗：行切换滚动弹簧与字强
    /// 调弹簧在此窗内仍在动，不判静止。fix251
    /// 由 0.45 放宽至 0.9：fix241 事件预排让
    /// 旧窗被确定性命中，行切换弹簧未落定即
    /// 停链冻结（录屏观感为帧率被调低），落定
    /// 窗须覆盖弹簧全程。
    static let settleInterval: TimeInterval = 0.9
    /// 剩余静止时长下限：短于此的间隙保持连
    /// 续帧，避免停启抖动。fix251 由 0.5 放
    /// 宽至 1.0，与落定窗合计仅 >1.9s 的间
    /// 隙才停链，常规字间/行间间隙恒连续帧。
    static let minimumStaticGap: TimeInterval = 1.0

    /// 若 `time` 处于已落定的静止段，返回静止
    /// 段终点（下一视觉事件的歌词时刻）；否则
    /// 返回 nil。`lines` 为当前文档全部行时，
    /// 跨行间隙与前奏/尾奏一并判定；只传单行
    /// 时判定限于该行内部与行尾之后（行尾之后
    /// 下一事件未知时以行尾后 `minimumStaticGap`
    /// 外的保底唤醒由调用方安排，见
    /// `staticUntil(line:time:)`）。
    static func staticUntil(
        lines: [LyricLine],
        time: TimeInterval
    ) -> TimeInterval? {
        var lastEvent: TimeInterval?
        var nextEvent: TimeInterval?
        for line in lines {
            for event in events(of: line) {
                if event <= time {
                    if lastEvent == nil || event > lastEvent! {
                        lastEvent = event
                    }
                } else if nextEvent == nil || event < nextEvent! {
                    nextEvent = event
                }
            }
            if isInsideSyllable(line: line, time: time) {
                return nil
            }
        }
        guard let lastEvent, let nextEvent else { return nil }
        guard time >= lastEvent + settleInterval else { return nil }
        guard nextEvent - time > minimumStaticGap else { return nil }
        return nextEvent
    }

    /// 单行口径（SwiftUI 逐行视图用）：事件只取
    /// 本行。行尾唱完之后下一事件在行外未知，
    /// 返回行尾后一个保底唤醒时刻（调用方到时
    /// 重估，行已切换则时间线自然暂停）。
    static func staticUntil(
        line: LyricLine,
        time: TimeInterval
    ) -> TimeInterval? {
        guard line.isSyllableSynced else { return nil }
        if isInsideSyllable(line: line, time: time) { return nil }
        var lastEvent: TimeInterval?
        var nextEvent: TimeInterval?
        for event in events(of: line) {
            if event <= time {
                if lastEvent == nil || event > lastEvent! {
                    lastEvent = event
                }
            } else if nextEvent == nil || event < nextEvent! {
                nextEvent = event
            }
        }
        guard let lastEvent else { return nil }
        guard time >= lastEvent + settleInterval else { return nil }
        if let nextEvent {
            guard nextEvent - time > minimumStaticGap else { return nil }
            return nextEvent
        }
        // 行尾之后：静止成立，保底 1 秒后唤醒重估。
        return time + 1.0
    }

    /// 一行的全部视觉事件时刻：行起、音节起止、
    /// 行尾（末音节结束或行时长结束）、背景和
    /// 声起与音节起止。
    private static func events(of line: LyricLine) -> [TimeInterval] {
        var result: [TimeInterval] = [line.time]
        for syllable in line.syllables {
            result.append(syllable.startTime)
            result.append(syllable.endTime)
        }
        for syllable in line.romanizationSyllables {
            result.append(syllable.startTime)
            result.append(syllable.endTime)
        }
        if let end = lineEnd(of: line) {
            result.append(end)
        }
        if let background = line.backgroundVocal {
            result.append(background.time)
            for syllable in background.syllables {
                result.append(syllable.startTime)
                result.append(syllable.endTime)
            }
            if let backgroundEnd = background.syllables.last?.endTime
                ?? background.duration.map({ background.time + $0 }) {
                result.append(backgroundEnd)
            }
        }
        return result
    }

    private static func lineEnd(of line: LyricLine) -> TimeInterval? {
        line.syllables.last?.endTime
            ?? line.duration.map { line.time + $0 }
    }

    /// 时刻是否落在某音节内部（揭示连续推进
    /// 中）：主唱与背景和声皆算。音节结束时刻
    /// 本身不算内部（揭示已完成）。
    private static func isInsideSyllable(
        line: LyricLine,
        time: TimeInterval
    ) -> Bool {
        for syllable in line.syllables
        where syllable.startTime <= time && time < syllable.endTime {
            return true
        }
        for syllable in line.romanizationSyllables
        where syllable.startTime <= time && time < syllable.endTime {
            return true
        }
        if let background = line.backgroundVocal {
            for syllable in background.syllables
            where syllable.startTime <= time && time < syllable.endTime {
                return true
            }
        }
        return false
    }

    /// 事件预排计划（fix241）：fix225 的静止判定
    /// 原先只在视图重估时执行，而重估节拍被
    /// fix227-C 的 2Hz 进度发布节流——判定窗口
    /// [上一事件+落定窗, 下一事件-最小间隙) 长
    /// 度为间隙减两窗之和，短间隙靠 2Hz tick
    /// 相位运气、逐字歌词字间静止大半漏检。
    /// 本计划把判定改事件预排：当前已静止时给
    /// 出停链路终点；当前未静止时预先算出下一
    /// 个「落定后可静止」的时刻，宿主在该时刻
    /// 定时主动重估，不等 2Hz tick，合格间隙
    /// 确定性命中。fix251 两窗放宽后（落定
    /// 0.9s + 最小间隙 1.0s）仅 >1.9s 间隙停
    /// 链，行切换弹簧落定前恒连续帧。
    struct Plan: Equatable {
        /// 当前处于已落定静止段：停渲染链路至
        /// 此歌词时刻（下一视觉事件）。
        var holdUntil: TimeInterval?
        /// 当前未静止：下一落定时刻（某事件+
        /// 落定窗，且该时刻不在音节内、其后剩
        /// 余间隙大于最小静止间隙），宿主到时
        /// 主动重估即进入静止段。
        var reevaluateAt: TimeInterval?
    }

    /// 预排地平线：只预排未来 15s 内的落定时
    /// 刻（长音/长间奏内不挂长睡任务）；地平线
    /// 外的静止段随 2Hz 重估进入地平线后再预
    /// 排，命中不丢、只是晚挂任务。
    static let reevaluateHorizon: TimeInterval = 15

    /// 全文档口径预排（Melisma 面用），与
    /// `staticUntil(lines:time:)` 同事件表。
    static func plan(
        lines: [LyricLine],
        time: TimeInterval
    ) -> Plan {
        plan(
            events: lines.flatMap { events(of: $0) },
            intervals: lines.flatMap { syllableIntervals(of: $0) },
            time: time,
            allowsOpenEndedHold: false
        )
    }

    /// 单行口径预排（SwiftUI 逐行视图用），与
    /// `staticUntil(line:time:)` 同口径：行尾之
    /// 后下一事件未知，静止成立时保底 1 秒后
    /// 唤醒重估。
    static func plan(
        line: LyricLine,
        time: TimeInterval
    ) -> Plan {
        guard line.isSyllableSynced else { return Plan() }
        return plan(
            events: events(of: line),
            intervals: syllableIntervals(of: line),
            time: time,
            allowsOpenEndedHold: true
        )
    }

    private static func plan(
        events rawEvents: [TimeInterval],
        intervals: [(start: TimeInterval, end: TimeInterval)],
        time: TimeInterval,
        allowsOpenEndedHold: Bool
    ) -> Plan {
        let events = rawEvents.sorted()
        func insideSyllable(at moment: TimeInterval) -> Bool {
            intervals.contains {
                $0.start <= moment && moment < $0.end
            }
        }
        func lastEvent(atOrBefore moment: TimeInterval) -> TimeInterval? {
            events.last { $0 <= moment }
        }
        func nextEvent(after moment: TimeInterval) -> TimeInterval? {
            events.first { $0 > moment }
        }
        // 当前已静止：与 staticUntil 同判定。
        if !insideSyllable(at: time),
           let last = lastEvent(atOrBefore: time),
           time >= last + settleInterval {
            if let next = nextEvent(after: time) {
                if next - time > minimumStaticGap {
                    return Plan(holdUntil: next, reevaluateAt: nil)
                }
            } else if allowsOpenEndedHold {
                return Plan(holdUntil: time + 1.0, reevaluateAt: nil)
            }
        }
        // 当前未静止：逐个未来落定时刻预检——该
        // 时刻不在音节内、其前最近事件已落定
        // （候选事件与落定时刻之间无更新事件）、
        // 其后剩余间隙足够，才值得挂定时重估；
        // 第一个合格者即预排时刻（更晚的静止段
        // 由那次重估再预排，链式推进）。
        for event in events {
            let candidate = event + settleInterval
            guard candidate > time else { continue }
            guard candidate <= time + reevaluateHorizon else { break }
            if insideSyllable(at: candidate) { continue }
            guard let last = lastEvent(atOrBefore: candidate),
                  candidate >= last + settleInterval else { continue }
            if let next = nextEvent(after: candidate) {
                guard next - candidate > minimumStaticGap else { continue }
            } else if !allowsOpenEndedHold {
                continue
            }
            return Plan(holdUntil: nil, reevaluateAt: candidate)
        }
        return Plan()
    }

    /// 一行的全部音节区间（主唱、罗马音、背景
    /// 和声），与 `isInsideSyllable` 同来源。
    private static func syllableIntervals(
        of line: LyricLine
    ) -> [(start: TimeInterval, end: TimeInterval)] {
        var result: [(start: TimeInterval, end: TimeInterval)] = []
        for syllable in line.syllables {
            result.append((syllable.startTime, syllable.endTime))
        }
        for syllable in line.romanizationSyllables {
            result.append((syllable.startTime, syllable.endTime))
        }
        if let background = line.backgroundVocal {
            for syllable in background.syllables {
                result.append((syllable.startTime, syllable.endTime))
            }
        }
        return result
    }

}
