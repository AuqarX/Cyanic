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
    /// setting is the ceiling, Low Power Mode and a critical
    /// thermal state pull it to 30 FPS, a serious thermal
    /// state caps it at 60. Injected as
    /// `effectiveLyricsRefreshRate` by MeloXLyricsHost;
    /// without that injection every SwiftUI lyric timeline
    /// silently runs at the 60 FPS environment default.
    static func effective(
        user: LyricsRefreshRate,
        lowPower: Bool,
        thermalState: ProcessInfo.ThermalState
    ) -> LyricsRefreshRate {
        if lowPower || thermalState == .critical {
            return lowPowerValue
        }
        if thermalState == .serious {
            return user.capped(at: .fps60)
        }
        return user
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
