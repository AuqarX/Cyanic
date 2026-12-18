import Foundation
import Observation

/// AutoMix settings (Coda borrow #9), mirroring the Coda
/// settings page the user specified: master switch, mix
/// mode, transition length in bars, early end in bars,
/// tempo matching with a capped adjustment, quiet-intro
/// skip, online analysis, minimum confidence, failure
/// fallback, fade curve, and preparation lead time.
///
/// This store replaces the deleted crossfade settings
/// (`player.crossfade` / `player.crossfadeDuration`): the
/// playback-page capsule and this page's master switch are
/// two views of `enabled`.
@MainActor
@Observable
final class AutoMixSettingsStore {
    static let shared = AutoMixSettingsStore()

    enum Mode: String, CaseIterable, Identifiable, Sendable {
        case smart
        case fixed

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .smart: return "智能混音"
            case .fixed: return "固定淡化"
            }
        }

        var detail: String {
            switch self {
            case .smart:
                return "在设备上分析整曲的节拍、能量与响度，联合选择前后两首的自然衔接位置。"
            case .fixed:
                return "不分析歌曲，按过渡长度与提前结束位置重叠播放前后两首歌曲。"
            }
        }
    }

    enum Fallback: String, CaseIterable, Identifiable, Sendable {
        case fixedCrossfade
        case normalCut

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .fixedCrossfade: return "固定交叉淡化"
            case .normalCut: return "普通切歌"
            }
        }

        var detail: String {
            switch self {
            case .fixedCrossfade:
                return "分析失败或置信度不足时，仍按固定时长重叠播放，并遵守上一首的提前结束位置。"
            case .normalCut:
                return "分析失败时等待当前歌曲结束，再开始下一首。"
            }
        }
    }

    enum FadeCurve: String, CaseIterable, Identifiable, Sendable {
        case equalPower
        case linear
        case smooth

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .equalPower: return "等功率"
            case .linear: return "线性"
            case .smooth: return "平滑"
            }
        }

        var detail: String {
            switch self {
            case .equalPower:
                return "让过渡中段保持较稳定的听感响度，适合大多数歌曲。"
            case .linear:
                return "音量按固定速度变化，效果直接。"
            case .smooth:
                return "开头和结尾变化更缓和，适合舒缓歌曲。"
            }
        }
    }

    private enum Key {
        static let enabled = "automix.enabled"
        static let mode = "automix.mode"
        static let transitionBars = "automix.transitionBars"
        static let earlyEndBars = "automix.earlyEndBars"
        static let tempoMatch = "automix.tempoMatch"
        static let maxTempoAdjustPercent = "automix.maxTempoAdjustPercent"
        static let skipQuietIntro = "automix.skipQuietIntro"
        static let analyzeOnline = "automix.analyzeOnline"
        static let minConfidencePercent = "automix.minConfidencePercent"
        static let fallback = "automix.fallback"
        static let fadeCurve = "automix.fadeCurve"
        static let prepareLeadSeconds = "automix.prepareLeadSeconds"
        static let albumOrderNoTransition = "automix.albumOrderNoTransition"
    }

    static let transitionBarOptions = [4, 8, 12, 16]
    static let earlyEndBarOptions = [0, 2, 4, 8]

    var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: Key.enabled) }
    }
    var mode: Mode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: Key.mode) }
    }
    var transitionBars: Int {
        didSet { UserDefaults.standard.set(transitionBars, forKey: Key.transitionBars) }
    }
    var earlyEndBars: Int {
        didSet { UserDefaults.standard.set(earlyEndBars, forKey: Key.earlyEndBars) }
    }
    var tempoMatch: Bool {
        didSet { UserDefaults.standard.set(tempoMatch, forKey: Key.tempoMatch) }
    }
    var maxTempoAdjustPercent: Double {
        didSet {
            UserDefaults.standard.set(maxTempoAdjustPercent, forKey: Key.maxTempoAdjustPercent)
        }
    }
    var skipQuietIntro: Bool {
        didSet { UserDefaults.standard.set(skipQuietIntro, forKey: Key.skipQuietIntro) }
    }
    var analyzeOnline: Bool {
        didSet { UserDefaults.standard.set(analyzeOnline, forKey: Key.analyzeOnline) }
    }
    var minConfidencePercent: Double {
        didSet {
            UserDefaults.standard.set(minConfidencePercent, forKey: Key.minConfidencePercent)
        }
    }
    var fallback: Fallback {
        didSet { UserDefaults.standard.set(fallback.rawValue, forKey: Key.fallback) }
    }
    var fadeCurve: FadeCurve {
        didSet { UserDefaults.standard.set(fadeCurve.rawValue, forKey: Key.fadeCurve) }
    }
    var prepareLeadSeconds: Double {
        didSet {
            UserDefaults.standard.set(prepareLeadSeconds, forKey: Key.prepareLeadSeconds)
        }
    }
    /// Album-order playback skips transitions entirely
    /// (the artist's sequencing wins).
    var albumOrderNoTransition: Bool {
        didSet {
            UserDefaults.standard.set(
                albumOrderNoTransition, forKey: Key.albumOrderNoTransition)
        }
    }

    private init() {
        let defaults = UserDefaults.standard
        enabled = defaults.object(forKey: Key.enabled) as? Bool ?? true
        mode = Mode(rawValue: defaults.string(forKey: Key.mode) ?? "") ?? .smart
        transitionBars = Self.clampedBars(
            defaults.object(forKey: Key.transitionBars) as? Int ?? 8,
            options: Self.transitionBarOptions, fallback: 8)
        earlyEndBars = Self.clampedBars(
            defaults.object(forKey: Key.earlyEndBars) as? Int ?? 4,
            options: Self.earlyEndBarOptions, fallback: 4)
        tempoMatch = defaults.object(forKey: Key.tempoMatch) as? Bool ?? true
        maxTempoAdjustPercent = min(max(
            defaults.object(forKey: Key.maxTempoAdjustPercent) as? Double ?? 5, 0), 10)
        skipQuietIntro = defaults.object(forKey: Key.skipQuietIntro) as? Bool ?? true
        analyzeOnline = defaults.object(forKey: Key.analyzeOnline) as? Bool ?? true
        minConfidencePercent = min(max(
            defaults.object(forKey: Key.minConfidencePercent) as? Double ?? 42, 0), 100)
        fallback = Fallback(rawValue: defaults.string(forKey: Key.fallback) ?? "")
            ?? .fixedCrossfade
        fadeCurve = FadeCurve(rawValue: defaults.string(forKey: Key.fadeCurve) ?? "")
            ?? .equalPower
        prepareLeadSeconds = min(max(
            defaults.object(forKey: Key.prepareLeadSeconds) as? Double ?? 90, 30), 180)
        albumOrderNoTransition = defaults.object(
            forKey: Key.albumOrderNoTransition) as? Bool ?? true
    }

    private static func clampedBars(_ value: Int, options: [Int], fallback: Int) -> Int {
        options.contains(value) ? value : fallback
    }

    func resetToDefaults() {
        enabled = true
        mode = .smart
        transitionBars = 8
        earlyEndBars = 4
        tempoMatch = true
        maxTempoAdjustPercent = 5
        skipQuietIntro = true
        analyzeOnline = true
        minConfidencePercent = 42
        fallback = .fixedCrossfade
        fadeCurve = .equalPower
        prepareLeadSeconds = 90
        albumOrderNoTransition = true
    }

    /// Plain value snapshot for the planner (Sendable, no
    /// store reference crosses isolation).
    struct Values: Sendable {
        let enabled: Bool
        let mode: Mode
        let transitionBars: Int
        let earlyEndBars: Int
        let tempoMatch: Bool
        let maxTempoAdjustPercent: Double
        let skipQuietIntro: Bool
        let analyzeOnline: Bool
        let minConfidencePercent: Double
        let fallback: Fallback
        let fadeCurve: FadeCurve
        let prepareLeadSeconds: Double
        let albumOrderNoTransition: Bool
    }

    var values: Values {
        Values(
            enabled: enabled,
            mode: mode,
            transitionBars: transitionBars,
            earlyEndBars: earlyEndBars,
            tempoMatch: tempoMatch,
            maxTempoAdjustPercent: maxTempoAdjustPercent,
            skipQuietIntro: skipQuietIntro,
            analyzeOnline: analyzeOnline,
            minConfidencePercent: minConfidencePercent,
            fallback: fallback,
            fadeCurve: fadeCurve,
            prepareLeadSeconds: prepareLeadSeconds,
            albumOrderNoTransition: albumOrderNoTransition
        )
    }
}
