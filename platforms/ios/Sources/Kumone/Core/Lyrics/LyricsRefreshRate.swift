import SwiftUI

enum LyricsRefreshRate: Int, CaseIterable, Identifiable {
    case fps30 = 30
    case fps60 = 60
    case fps90 = 90
    case fps120 = 120

    /// 默认 60fps（fix223 F3）：逐字高亮是字级离散
    /// 事件（每秒数次），120Hz 时间线把「等下一个
    /// 字」变成每帧重算文本渲染器参数；60fps 下
    /// 逐字推进与弹簧插值观感无差，时间线开销减
    /// 半。fps120 仍可由用户在设置里显式选（其
    /// timelineMinimumInterval 为 nil、走原生
    /// ProMotion）。低电量模式仍降到 30。
    static let defaultValue = LyricsRefreshRate.fps60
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
    /// silently runs at the 60 FPS environment default.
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
    /// 调弹簧在此窗内仍在动，不判静止。
    static let settleInterval: TimeInterval = 0.45
    /// 剩余静止时长下限：短于此的间隙保持连
    /// 续帧，避免停启抖动。
    static let minimumStaticGap: TimeInterval = 0.5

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
}
