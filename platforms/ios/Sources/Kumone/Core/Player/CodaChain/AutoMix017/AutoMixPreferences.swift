// SPDX-License-Identifier: GPL-3.0-only
// Ported from Coda 0.1.7 (commit 1e8deb6), Sources/Coda/Core/Player/AutoMix/AutoMixPreferences.swift
// Adapted for Cyanic's CodaChain playback chain: playbackKey identity,
// CodaChainEngine facade decks, Cyanic settings keys, build-145 parity
// additions (see AutoMix017ParityNotes in the integration report).
//
// Cyanic adaptation: Coda persisted under `autoMix.*` keys; Cyanic's
// shipping settings live under `automix.*` (AutoMixSettingsStore).
// The 017 chain reads and writes the Cyanic keys so a user's
// settings survive the chain swap untouched — the key mapping is
// documented on `AutoMix017Preferences` below. The master on/off
// stays Cyanic's `automix.enabled` (the automatic-transition
// capsule toggles it), exactly as Coda kept it in SettingsManager.

import Combine
import Foundation

enum AutoMixMode: String, CaseIterable, Identifiable, Sendable {
    case smart
    case fixed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smart: String(localized: "智能混音")
        case .fixed: String(localized: "固定交叉淡化")
        }
    }

    var description: String {
        switch self {
        case .smart: String(localized: "在设备上分析整曲的节拍、段落变化、能量与频谱，联合选择前后两首的自然衔接位置。")
        case .fixed: String(localized: "不分析歌曲，按固定时长重叠播放前后两首歌曲。")
        }
    }
}

enum AutoMixTransitionBars: Int, CaseIterable, Identifiable, Sendable {
    case four = 4
    case eight = 8
    /// Cyanic's settings page offers 12 bars; Coda's enum did not.
    /// Kept so a stored Cyanic value survives the chain swap.
    case twelve = 12
    case sixteen = 16

    var id: Int { rawValue }
    var title: String { String(localized: "\(rawValue) 小节") }
}

enum AutoMixTailCutBars: Int, CaseIterable, Identifiable, Sendable {
    case none = 0
    case two = 2
    case four = 4
    case eight = 8

    var id: Int { rawValue }

    var title: String {
        rawValue == 0 ? String(localized: "播放到结尾") : String(localized: "提前 \(rawValue) 小节")
    }
}

enum AutoMixFadeCurve: String, CaseIterable, Identifiable, Sendable {
    case equalPower
    case smooth
    case linear

    var id: String { rawValue }

    var title: String {
        switch self {
        case .equalPower: String(localized: "等功率")
        case .smooth: String(localized: "平滑")
        case .linear: String(localized: "线性")
        }
    }

    var description: String {
        switch self {
        case .equalPower: String(localized: "让交叉淡化中段保持较稳定的听感响度，适合大多数歌曲。")
        case .smooth: String(localized: "开头和结尾变化更缓和，适合舒缓歌曲。")
        case .linear: String(localized: "音量按固定速度变化，效果直接。")
        }
    }
}

enum AutoMixFallbackBehavior: String, CaseIterable, Identifiable, Sendable {
    case crossfade
    case shortCrossfade
    case normal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .crossfade: String(localized: "固定交叉淡化")
        case .shortCrossfade: String(localized: "短交叉淡化")
        case .normal: String(localized: "普通切歌")
        }
    }

    var description: String {
        switch self {
        case .crossfade: String(localized: "分析失败或置信度不足时，仍按设定时长重叠播放，并遵守上一首的提前结束位置。")
        case .shortCrossfade: String(localized: "分析失败时只进行 3 秒重叠，并遵守上一首的提前结束位置。")
        case .normal: String(localized: "分析失败时等待当前歌曲结束，再开始下一首。")
        }
    }
}

/// The planner-facing configuration: Coda 0.1.7's
/// `AutoMixConfiguration` plus the Cyanic/build-145 fields the 017
/// chain needs (items ⑨⑬⑭ and the shipped loudness discipline).
/// A plain Sendable value; the coordinator snapshots it per seam.
struct AutoMix017Configuration: Equatable, Sendable {
    // Coda 0.1.7 fields.
    var mode: AutoMixMode = .smart
    var transitionBars = 8
    var tailCutBars = 4
    var fixedDuration: TimeInterval = 8
    var preloadLeadTime: TimeInterval = 90
    var fadeCurve: AutoMixFadeCurve = .equalPower
    var tempoMatchingEnabled = true
    var maximumTempoAdjustmentPercent = 5.0
    var skipsQuietOpening = true
    var minimumAnalysisConfidence = 0.42
    var analyzesStreamingTracks = true
    var fallbackBehavior: AutoMixFallbackBehavior = .crossfade

    // Cyanic fields with no 0.1.7 counterpart.
    /// Item ⑭: transitions sub-switch. Off = smart order and
    /// loudness trim still run, but no seam overlaps.
    var transitionsEnabled = true
    /// Item ⑨: smart queue order.
    var orderEnabled = true
    /// Items ①④: −11 LUFS trim + seam ride.
    var loudnessCompensationEnabled = true
    /// Album-order playback skips transitions (artist sequencing).
    var albumOrderNoTransition = true
    /// Shipped score layer toggle (item ①). Off forces fixed-mode
    /// planning even in smart mode — the honest "dark" state the
    /// self-checks guard against reaching by accident.
    var scoreEnabled = true

    // Debug overrides (item ⑬), Coda `AutoMixDebugOverrides` kin.
    /// Makes every admission gate non-binding (confidence floor
    /// lifted, tempo cap widened to ±8 %) while leaving the
    /// physical requirements — both sides analyzed, a confident
    /// grid, room for the overlap — exactly as they are.
    var forceBeatMatch = false
    /// A/B off-switch for the transition EQ envelope (build-145's
    /// `disableDominantDeckBlend` slot).
    var disableEQEnvelope = false
    /// A/B off-switch for tempo bending (build-145's
    /// `disableTwoClockExchange` slot): rates stay at unity.
    var disableTempoRamp = false
    /// Manual seam-latency pin in ms; nil = learned (item ③).
    var headLatencyPinMS: Double?

    /// Whether a seam may overlap at all (item ⑭): the master
    /// switch (passed in by the player) and the transitions
    /// sub-switch, nothing else.
    func transitionsWanted(masterEnabled: Bool) -> Bool {
        masterEnabled && transitionsEnabled
    }

    /// Whether a whole-track analysis is worth its decode: three
    /// consumers — transitions, smart order, loudness trim — and
    /// any one of them buys it.
    func analysisWanted(masterEnabled: Bool) -> Bool {
        masterEnabled && (transitionsEnabled || orderEnabled || loudnessCompensationEnabled)
    }

    /// The configuration the planner actually runs: settings
    /// adjustments folded in *before* planning, so the post-plan
    /// review (item ⑦) judges the same numbers the scorer aimed
    /// at. Force overrides widen admission gates here, in one
    /// place, rather than at every gate.
    func plannerReady(feedbackBias: Double = 0) -> AutoMix017Configuration {
        var config = self
        if !scoreEnabled { config.mode = .fixed }
        config.minimumAnalysisConfidence = AutoMix017Feedback
            .effectiveMinimumConfidence(base: minimumAnalysisConfidence, bias: feedbackBias)
        if forceBeatMatch {
            config.minimumAnalysisConfidence = 0
            if tempoMatchingEnabled {
                config.maximumTempoAdjustmentPercent = max(maximumTempoAdjustmentPercent, 8)
            }
        }
        if disableTempoRamp {
            config.tempoMatchingEnabled = false
        }
        return config
    }
}

/// The AutoMix options, persisted per key. An `ObservableObject`
/// rather than `@Observable` so the settings page keeps working on
/// iOS 16 (Coda's reasoning, kept). Whether AutoMix is on at all
/// stays the master switch (`automix.enabled`), which the
/// automatic-transition capsule toggles.
///
/// Key mapping (Coda 0.1.7 → Cyanic, integration reference):
///
/// | Coda key | Cyanic key | Notes |
/// |---|---|---|
/// | autoMix.mode | automix.mode | same raw values |
/// | autoMix.transitionBars | automix.transitionBars | Cyanic also allows 12 |
/// | autoMix.tailCutBars | automix.earlyEndBars | same values 0/2/4/8 |
/// | autoMix.fixedDuration | — | no Cyanic key; 017-only, default 8 s |
/// | autoMix.preloadLeadTime | automix.prepareLeadSeconds | range 30...180 both |
/// | autoMix.fadeCurve | automix.fadeCurve | same raw values |
/// | autoMix.tempoMatchingEnabled | automix.tempoMatch | |
/// | autoMix.maximumTempoAdjustmentPercent | automix.maxTempoAdjustPercent | |
/// | autoMix.skipsQuietOpening | automix.skipQuietIntro | |
/// | autoMix.minimumAnalysisConfidence | automix.minConfidencePercent | Cyanic stores percent (42), 017 stores fraction (0.42) |
/// | autoMix.analyzesStreamingTracks | automix.analyzeOnline | |
/// | autoMix.fallbackBehavior | automix.fallback | Cyanic: fixedCrossfade→crossfade, normalCut→normal; shortCrossfade has no Cyanic value yet |
/// | (SettingsManager.automixEnabled) | automix.enabled | master switch / capsule |
/// | — | automix.transitionsEnabled | item ⑭, Cyanic-only |
/// | — | automix.orderEnabled | item ⑨, Cyanic-only |
/// | — | automix.loudnessCompensationEnabled | items ①④, Cyanic-only |
/// | — | automix.albumOrderNoTransition | Cyanic-only |
/// | — | automix.scoreEnabled | item ①, Cyanic-only (intentEnabled has no 017 counterpart; see report) |
/// | — | automix.debug.forceBeatMatch | item ⑬ |
/// | — | automix.debug.disableDominantDeckBlend | item ⑬ → disableEQEnvelope |
/// | — | automix.debug.disableTwoClockExchange | item ⑬ → disableTempoRamp |
/// | — | automix.debug.headLatencyPinMS | items ③⑬ |
@MainActor
final class AutoMix017Preferences: ObservableObject {
    static let shared = AutoMix017Preferences()

    static let defaultMode: AutoMixMode = .smart
    static let defaultTransitionBars: AutoMixTransitionBars = .eight
    static let defaultTailCutBars: AutoMixTailCutBars = .four
    static let defaultFixedDuration = 8.0
    static let fixedDurationRange = 3.0...20.0
    static let defaultPreloadLeadTime = 90.0
    static let preloadLeadTimeRange = 30.0...180.0
    static let defaultFadeCurve: AutoMixFadeCurve = .equalPower
    static let defaultTempoMatchingEnabled = true
    static let defaultMaximumTempoAdjustmentPercent = 5.0
    static let maximumTempoAdjustmentPercentRange = 1.0...8.0
    static let defaultSkipsQuietOpening = true
    static let defaultMinimumAnalysisConfidence = 0.42
    static let minimumAnalysisConfidenceRange = 0.2...0.8
    static let defaultAnalyzesStreamingTracks = true
    nonisolated static let defaultFallbackBehavior: AutoMixFallbackBehavior = .crossfade

    /// Cyanic keys (see the mapping table above). The two 017-only
    /// keys live under `automix017.` so they cannot collide with
    /// the old chain's namespace.
    private enum Key {
        static let enabled = "automix.enabled"
        static let mode = "automix.mode"
        static let transitionBars = "automix.transitionBars"
        static let tailCutBars = "automix.earlyEndBars"
        static let fixedDuration = "automix017.fixedDuration"
        static let preloadLeadTime = "automix.prepareLeadSeconds"
        static let fadeCurve = "automix.fadeCurve"
        static let tempoMatchingEnabled = "automix.tempoMatch"
        static let maximumTempoAdjustmentPercent = "automix.maxTempoAdjustPercent"
        static let skipsQuietOpening = "automix.skipQuietIntro"
        static let minimumAnalysisConfidencePercent = "automix.minConfidencePercent"
        static let analyzesStreamingTracks = "automix.analyzeOnline"
        static let fallbackBehavior = "automix.fallback"
        static let transitionsEnabled = "automix.transitionsEnabled"
        static let orderEnabled = "automix.orderEnabled"
        static let loudnessCompensationEnabled = "automix.loudnessCompensationEnabled"
        static let albumOrderNoTransition = "automix.albumOrderNoTransition"
        static let scoreEnabled = "automix.scoreEnabled"
        static let forceBeatMatch = "automix.debug.forceBeatMatch"
        static let disableEQEnvelope = "automix.debug.disableDominantDeckBlend"
        static let disableTempoRamp = "automix.debug.disableTwoClockExchange"
        static let headLatencyPinMS = "automix.debug.headLatencyPinMS"
        static let engineTraceEnabled = "automix.debug.engineTraceEnabled"
    }

    /// Master switch. The automatic-transition capsule toggles
    /// this and nothing else (capsule semantics preserved).
    @Published var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Key.enabled) }
    }
    @Published var mode: AutoMixMode { didSet { defaults.set(mode.rawValue, forKey: Key.mode) } }
    @Published var transitionBars: AutoMixTransitionBars {
        didSet { defaults.set(transitionBars.rawValue, forKey: Key.transitionBars) }
    }
    @Published var tailCutBars: AutoMixTailCutBars {
        didSet { defaults.set(tailCutBars.rawValue, forKey: Key.tailCutBars) }
    }
    @Published var fixedDuration: Double {
        didSet { clamp(\.fixedDuration, to: Self.fixedDurationRange, key: Key.fixedDuration) }
    }
    @Published var preloadLeadTime: Double {
        didSet { clamp(\.preloadLeadTime, to: Self.preloadLeadTimeRange, key: Key.preloadLeadTime) }
    }
    @Published var fadeCurve: AutoMixFadeCurve { didSet { defaults.set(fadeCurve.rawValue, forKey: Key.fadeCurve) } }
    @Published var tempoMatchingEnabled: Bool {
        didSet { defaults.set(tempoMatchingEnabled, forKey: Key.tempoMatchingEnabled) }
    }
    @Published var maximumTempoAdjustmentPercent: Double {
        didSet {
            clamp(\.maximumTempoAdjustmentPercent, to: Self.maximumTempoAdjustmentPercentRange,
                  key: Key.maximumTempoAdjustmentPercent)
        }
    }
    @Published var skipsQuietOpening: Bool {
        didSet { defaults.set(skipsQuietOpening, forKey: Key.skipsQuietOpening) }
    }
    @Published var minimumAnalysisConfidence: Double {
        didSet {
            let clamped = Self.minimumAnalysisConfidenceRange.clamped(minimumAnalysisConfidence)
            guard clamped == minimumAnalysisConfidence else {
                minimumAnalysisConfidence = clamped
                return
            }
            // Cyanic stores percent.
            defaults.set(minimumAnalysisConfidence * 100, forKey: Key.minimumAnalysisConfidencePercent)
        }
    }
    @Published var analyzesStreamingTracks: Bool {
        didSet { defaults.set(analyzesStreamingTracks, forKey: Key.analyzesStreamingTracks) }
    }
    @Published var fallbackBehavior: AutoMixFallbackBehavior {
        didSet { defaults.set(Self.cyanicFallbackRawValue(fallbackBehavior), forKey: Key.fallbackBehavior) }
    }
    @Published var transitionsEnabled: Bool {
        didSet { defaults.set(transitionsEnabled, forKey: Key.transitionsEnabled) }
    }
    @Published var orderEnabled: Bool {
        didSet { defaults.set(orderEnabled, forKey: Key.orderEnabled) }
    }
    @Published var loudnessCompensationEnabled: Bool {
        didSet { defaults.set(loudnessCompensationEnabled, forKey: Key.loudnessCompensationEnabled) }
    }
    @Published var albumOrderNoTransition: Bool {
        didSet { defaults.set(albumOrderNoTransition, forKey: Key.albumOrderNoTransition) }
    }
    @Published var scoreEnabled: Bool {
        didSet { defaults.set(scoreEnabled, forKey: Key.scoreEnabled) }
    }
    @Published var forceBeatMatch: Bool {
        didSet { defaults.set(forceBeatMatch, forKey: Key.forceBeatMatch) }
    }
    @Published var disableEQEnvelope: Bool {
        didSet { defaults.set(disableEQEnvelope, forKey: Key.disableEQEnvelope) }
    }
    @Published var disableTempoRamp: Bool {
        didSet { defaults.set(disableTempoRamp, forKey: Key.disableTempoRamp) }
    }
    /// Cyanic-only debug switch (no 0.1.7 counterpart): record
    /// each transition's gain/rate writes to the diagnostic
    /// log. Persisted so the settings page toggle survives;
    /// the 017 chain has no separate trace recorder, so this
    /// gates the coordinator's diagnostic lines only.
    @Published var engineTraceEnabled: Bool {
        didSet { defaults.set(engineTraceEnabled, forKey: Key.engineTraceEnabled) }
    }
    @Published var headLatencyPinMS: Double? {
        didSet {
            if let headLatencyPinMS {
                defaults.set(headLatencyPinMS, forKey: Key.headLatencyPinMS)
            } else {
                defaults.removeObject(forKey: Key.headLatencyPinMS)
            }
        }
    }

    var configuration: AutoMix017Configuration {
        AutoMix017Configuration(
            mode: mode,
            transitionBars: transitionBars.rawValue,
            tailCutBars: tailCutBars.rawValue,
            fixedDuration: fixedDuration,
            preloadLeadTime: preloadLeadTime,
            fadeCurve: fadeCurve,
            tempoMatchingEnabled: tempoMatchingEnabled,
            maximumTempoAdjustmentPercent: maximumTempoAdjustmentPercent,
            skipsQuietOpening: skipsQuietOpening,
            minimumAnalysisConfidence: minimumAnalysisConfidence,
            analyzesStreamingTracks: analyzesStreamingTracks,
            fallbackBehavior: fallbackBehavior,
            transitionsEnabled: transitionsEnabled,
            orderEnabled: orderEnabled,
            loudnessCompensationEnabled: loudnessCompensationEnabled,
            albumOrderNoTransition: albumOrderNoTransition,
            scoreEnabled: scoreEnabled,
            forceBeatMatch: forceBeatMatch,
            disableEQEnvelope: disableEQEnvelope,
            disableTempoRamp: disableTempoRamp,
            headLatencyPinMS: headLatencyPinMS
        )
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isEnabled = defaults.object(forKey: Key.enabled) as? Bool ?? false
        mode = AutoMixMode(rawValue: defaults.string(forKey: Key.mode) ?? "") ?? Self.defaultMode
        transitionBars = AutoMixTransitionBars(rawValue: defaults.integer(forKey: Key.transitionBars))
            ?? Self.defaultTransitionBars
        tailCutBars = defaults.object(forKey: Key.tailCutBars) == nil
            ? Self.defaultTailCutBars
            : AutoMixTailCutBars(rawValue: defaults.integer(forKey: Key.tailCutBars)) ?? Self.defaultTailCutBars
        fixedDuration = Self.fixedDurationRange.clamped(
            defaults.object(forKey: Key.fixedDuration) as? Double ?? Self.defaultFixedDuration)
        preloadLeadTime = Self.preloadLeadTimeRange.clamped(
            defaults.object(forKey: Key.preloadLeadTime) as? Double ?? Self.defaultPreloadLeadTime)
        fadeCurve = AutoMixFadeCurve(rawValue: defaults.string(forKey: Key.fadeCurve) ?? "") ?? Self.defaultFadeCurve
        tempoMatchingEnabled = defaults.object(forKey: Key.tempoMatchingEnabled) as? Bool
            ?? Self.defaultTempoMatchingEnabled
        maximumTempoAdjustmentPercent = Self.maximumTempoAdjustmentPercentRange.clamped(
            defaults.object(forKey: Key.maximumTempoAdjustmentPercent) as? Double
                ?? Self.defaultMaximumTempoAdjustmentPercent)
        skipsQuietOpening = defaults.object(forKey: Key.skipsQuietOpening) as? Bool ?? Self.defaultSkipsQuietOpening
        minimumAnalysisConfidence = Self.minimumAnalysisConfidenceRange.clamped(
            (defaults.object(forKey: Key.minimumAnalysisConfidencePercent) as? Double
                ?? Self.defaultMinimumAnalysisConfidence * 100) / 100)
        analyzesStreamingTracks = defaults.object(forKey: Key.analyzesStreamingTracks) as? Bool
            ?? Self.defaultAnalyzesStreamingTracks
        fallbackBehavior = Self.fallbackBehavior(
            cyanicRawValue: defaults.string(forKey: Key.fallbackBehavior) ?? "")
        transitionsEnabled = defaults.object(forKey: Key.transitionsEnabled) as? Bool ?? true
        orderEnabled = defaults.object(forKey: Key.orderEnabled) as? Bool ?? true
        loudnessCompensationEnabled = defaults.object(forKey: Key.loudnessCompensationEnabled) as? Bool ?? true
        albumOrderNoTransition = defaults.object(forKey: Key.albumOrderNoTransition) as? Bool ?? true
        scoreEnabled = defaults.object(forKey: Key.scoreEnabled) as? Bool ?? true
        forceBeatMatch = defaults.object(forKey: Key.forceBeatMatch) as? Bool ?? false
        disableEQEnvelope = defaults.object(forKey: Key.disableEQEnvelope) as? Bool ?? false
        disableTempoRamp = defaults.object(forKey: Key.disableTempoRamp) as? Bool ?? false
        headLatencyPinMS = defaults.object(forKey: Key.headLatencyPinMS) as? Double
        engineTraceEnabled = defaults.object(forKey: Key.engineTraceEnabled) as? Bool ?? false
    }

    func reset() {
        mode = Self.defaultMode
        transitionBars = Self.defaultTransitionBars
        tailCutBars = Self.defaultTailCutBars
        fixedDuration = Self.defaultFixedDuration
        preloadLeadTime = Self.defaultPreloadLeadTime
        fadeCurve = Self.defaultFadeCurve
        tempoMatchingEnabled = Self.defaultTempoMatchingEnabled
        maximumTempoAdjustmentPercent = Self.defaultMaximumTempoAdjustmentPercent
        skipsQuietOpening = Self.defaultSkipsQuietOpening
        minimumAnalysisConfidence = Self.defaultMinimumAnalysisConfidence
        analyzesStreamingTracks = Self.defaultAnalyzesStreamingTracks
        fallbackBehavior = Self.defaultFallbackBehavior
        transitionsEnabled = true
        orderEnabled = true
        loudnessCompensationEnabled = true
        albumOrderNoTransition = true
        scoreEnabled = true
        forceBeatMatch = false
        disableEQEnvelope = false
        disableTempoRamp = false
        headLatencyPinMS = nil
        engineTraceEnabled = false
    }

    // MARK: - Cyanic fallback raw-value bridge

    /// Cyanic's `AutoMixSettingsStore.Fallback` raw values are
    /// `fixedCrossfade` / `normalCut`; 0.1.7's are `crossfade` /
    /// `shortCrossfade` / `normal`. Reads accept both spellings;
    /// writes use Cyanic's so the old chain (until retired) and
    /// the settings page keep reading the same value.
    nonisolated static func fallbackBehavior(cyanicRawValue raw: String) -> AutoMixFallbackBehavior {
        switch raw {
        case "fixedCrossfade", AutoMixFallbackBehavior.crossfade.rawValue:
            return .crossfade
        case "normalCut", AutoMixFallbackBehavior.normal.rawValue:
            return .normal
        case AutoMixFallbackBehavior.shortCrossfade.rawValue:
            return .shortCrossfade
        default:
            return defaultFallbackBehavior
        }
    }

    nonisolated static func cyanicFallbackRawValue(_ behavior: AutoMixFallbackBehavior) -> String {
        switch behavior {
        case .crossfade: return "fixedCrossfade"
        case .normal: return "normalCut"
        case .shortCrossfade: return AutoMixFallbackBehavior.shortCrossfade.rawValue
        }
    }

    private func clamp(_ keyPath: ReferenceWritableKeyPath<AutoMix017Preferences, Double>,
                       to range: ClosedRange<Double>, key: String) {
        let value = self[keyPath: keyPath]
        let clamped = range.clamped(value)
        guard clamped == value else { self[keyPath: keyPath] = clamped; return }
        defaults.set(value, forKey: key)
    }
}

private extension ClosedRange where Bound == Double {
    func clamped(_ value: Double) -> Double {
        Swift.min(Swift.max(value, lowerBound), upperBound)
    }
}
