import Foundation
import Observation

/// AutoMix settings. The engine underneath is Coda's AutoMix
/// (ported whole: `TransitionPlanner`, `TransitionAutomation`,
/// `TrackAnalyzer`, queue-order scoring); this store keeps
/// Cyanic's settings page — the 13 items the user specified
/// from the Coda screenshot — and maps them onto Coda's
/// planner config and execution switches:
///
/// - `enabled` — Coda `automixEnabled` (the playback-page
///   capsule is the same switch).
/// - `mode` — smart runs Coda's planner; fixed skips analysis
///   and overlaps by bars, as before.
/// - `transitionBars` — caps the planner's overlap
///   (`Config.maxOverlap`) at that many bars of the outgoing
///   track's tempo.
/// - `earlyEndBars` — pulls the plan's out point that many
///   bars earlier.
/// - `tempoMatch` / `maxTempoAdjustPercent` — Coda's tempo
///   ramp and rate-deviation caps.
/// - `skipQuietIntro` — off pins the incoming entry to 0.
/// - `analyzeOnline` — gates downloading audio just to analyze
///   it (Coda analyzes local files only).
/// - `minConfidencePercent` — `Config.bpmConfidenceThreshold`.
/// - `fallback` — no analysis: Coda's plain crossfade, or a
///   plain cut (gapless).
/// - `fadeCurve` — remaps the fader law only; Coda's EQ,
///   delay and rate timing is untouched.
/// - `prepareLeadSeconds` — the preparation window and the
///   segment pre-render lead.
/// - `albumOrderNoTransition` — album-sequential hand-overs
///   stand down to gapless (Coda's intent stand-down).
/// - `orderEnabled` — Coda's smart queue order
///   (`QueueOrderSelector`).
/// - `loudnessCompensationEnabled` — Coda's per-track
///   loudness trim (`LoudnessCompensation`).
/// - `scoreEnabled` / `intentEnabled` — Coda's score and
///   intent layers. Coda's shipped Release turns both on
///   through its debug-model overrides (with the −11 LUFS
///   body level, the +1/−2 dB seam ride caps and the
///   master limiter); Cyanic bakes that shipped set into
///   `plannerConfig` below and keeps these two switches
///   so the layers can still be turned off.
/// - `transitionsEnabled` — Coda's independent transitions
///   switch (`automixTransitionsEnabled`): master on +
///   transitions off keeps smart order and loudness but
///   never overlaps (Coda's `analysisWanted` three-
///   consumer split).
/// - `forceBeatMatch` / `disableDominantDeckBlend` /
///   `disableTwoClockExchange` / `headLatencyPinMS` —
///   Coda's debug-override data layer
///   (`AutoMixDebugModel`), surfaced under 高级. All
///   default off / nil, so the shipped player is
///   unchanged until one is flipped.
/// - `engineTraceEnabled` — Coda's `verboseEngineTrace`:
///   the knob-write flight recorder, off by default as
///   in Coda's shipped Release.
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
                return "在设备上分析整曲的节拍、调性与响度，按 Coda 的规划器选择自然衔接位置与过渡手法。"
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

        /// Warps a Coda fader value onto this curve by
        /// remapping the frame's progress, not by inverting
        /// the fader: staged/dominant-deck frames are not
        /// sin/cos in the fader, so inversion would distort
        /// their plateau. The fader is scaled by the ratio
        /// of shaped to equal-power gain at the warped
        /// progress, which preserves the frame's own law
        /// shape while retiming it. Endpoints are exact.
        func remap(_ fader: Float, incoming: Bool, progress: Float) -> Float {
            switch self {
            case .equalPower:
                return fader
            case .linear, .smooth:
                let p = Double(min(max(progress, 0), 1))
                let base = incoming
                    ? sin(Double.pi / 2 * p) : cos(Double.pi / 2 * p)
                let shaped: Double
                switch self {
                case .linear:
                    // The linear law itself, not an identity
                    // warp of the equal-power law.
                    shaped = incoming ? p : 1 - p
                case .smooth:
                    let warped = p * p * (3 - 2 * p)
                    shaped = incoming
                        ? sin(Double.pi / 2 * warped) : cos(Double.pi / 2 * warped)
                case .equalPower:
                    shaped = base
                }
                guard base > 0.001 else { return fader }
                return min(max(fader * Float(shaped / base), 0), 1)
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
        static let orderEnabled = "automix.orderEnabled"
        static let loudnessCompensationEnabled = "automix.loudnessCompensationEnabled"
        static let scoreEnabled = "automix.scoreEnabled"
        static let intentEnabled = "automix.intentEnabled"
        static let transitionsEnabled = "automix.transitionsEnabled"
        static let forceBeatMatch = "automix.debug.forceBeatMatch"
        static let disableDominantDeckBlend = "automix.debug.disableDominantDeckBlend"
        static let disableTwoClockExchange = "automix.debug.disableTwoClockExchange"
        static let headLatencyPinMS = "automix.debug.headLatencyPinMS"
        static let engineTraceEnabled = "automix.debug.engineTraceEnabled"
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
    /// Coda's smart queue order: upcoming tracks are re-picked
    /// by transition compatibility (`QueueOrderSelector`).
    var orderEnabled: Bool {
        didSet { UserDefaults.standard.set(orderEnabled, forKey: Key.orderEnabled) }
    }
    /// Coda's per-track loudness trim toward the house level.
    var loudnessCompensationEnabled: Bool {
        didSet {
            UserDefaults.standard.set(
                loudnessCompensationEnabled, forKey: Key.loudnessCompensationEnabled)
        }
    }
    /// Coda's transition-score layer (gestures performed
    /// through the pre-rendered segment). On by default,
    /// as in Coda's shipped Release overrides.
    var scoreEnabled: Bool {
        didSet {
            UserDefaults.standard.set(scoreEnabled, forKey: Key.scoreEnabled)
        }
    }
    /// Coda's intent layer (material semantics pick the
    /// transition family). On by default, as shipped.
    var intentEnabled: Bool {
        didSet {
            UserDefaults.standard.set(intentEnabled, forKey: Key.intentEnabled)
        }
    }
    /// Coda's independent transitions switch: off keeps
    /// smart order + loudness, seams go gapless.
    var transitionsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(transitionsEnabled, forKey: Key.transitionsEnabled)
        }
    }
    /// Debug override: push every beat-match admission
    /// gate out of reach (Coda `forceBeatMatch`). The
    /// physical requirements — both sides analyzed, a
    /// confident grid, room for the overlap — still
    /// apply; a pair without analysis still degrades
    /// honestly instead of being "forced".
    var forceBeatMatch: Bool {
        didSet {
            UserDefaults.standard.set(forceBeatMatch, forKey: Key.forceBeatMatch)
        }
    }
    /// Debug override: turn the dominant-deck fader law
    /// off for an A/B (Coda `disableDominantDeckBlend`).
    var disableDominantDeckBlend: Bool {
        didSet {
            UserDefaults.standard.set(
                disableDominantDeckBlend, forKey: Key.disableDominantDeckBlend)
        }
    }
    /// Debug override: turn the two-clock vocal exchange
    /// off for an A/B (Coda `disableTwoClockExchange`).
    var disableTwoClockExchange: Bool {
        didSet {
            UserDefaults.standard.set(
                disableTwoClockExchange, forKey: Key.disableTwoClockExchange)
        }
    }
    /// Debug override: pin the splice head's latency
    /// compensation (ms). Nil = the learned estimate,
    /// as shipped.
    var headLatencyPinMS: Double? {
        didSet {
            if let headLatencyPinMS {
                UserDefaults.standard.set(headLatencyPinMS, forKey: Key.headLatencyPinMS)
            } else {
                UserDefaults.standard.removeObject(forKey: Key.headLatencyPinMS)
            }
        }
    }
    /// Debug override: record every knob write into the
    /// engine trace ring and dump it per seam (Coda
    /// `verboseEngineTrace`). Off as shipped.
    var engineTraceEnabled: Bool {
        didSet {
            UserDefaults.standard.set(engineTraceEnabled, forKey: Key.engineTraceEnabled)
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
        orderEnabled = defaults.object(forKey: Key.orderEnabled) as? Bool ?? true
        loudnessCompensationEnabled = defaults.object(
            forKey: Key.loudnessCompensationEnabled) as? Bool ?? true
        scoreEnabled = defaults.object(forKey: Key.scoreEnabled) as? Bool ?? true
        intentEnabled = defaults.object(forKey: Key.intentEnabled) as? Bool ?? true
        transitionsEnabled = defaults.object(forKey: Key.transitionsEnabled) as? Bool ?? true
        forceBeatMatch = defaults.object(forKey: Key.forceBeatMatch) as? Bool ?? false
        disableDominantDeckBlend = defaults.object(
            forKey: Key.disableDominantDeckBlend) as? Bool ?? false
        disableTwoClockExchange = defaults.object(
            forKey: Key.disableTwoClockExchange) as? Bool ?? false
        headLatencyPinMS = defaults.object(forKey: Key.headLatencyPinMS) as? Double
        engineTraceEnabled = defaults.object(forKey: Key.engineTraceEnabled) as? Bool ?? false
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
        orderEnabled = true
        loudnessCompensationEnabled = true
        scoreEnabled = true
        intentEnabled = true
        transitionsEnabled = true
        forceBeatMatch = false
        disableDominantDeckBlend = false
        disableTwoClockExchange = false
        headLatencyPinMS = nil
        engineTraceEnabled = false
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
        let orderEnabled: Bool
        let loudnessCompensationEnabled: Bool
        let scoreEnabled: Bool
        let intentEnabled: Bool
        let transitionsEnabled: Bool
        let forceBeatMatch: Bool
        let disableDominantDeckBlend: Bool
        let disableTwoClockExchange: Bool
        let headLatencyPinMS: Double?
        let engineTraceEnabled: Bool

        /// Whether a seam may overlap at all (Coda
        /// `transitionsWanted`): the master switch and
        /// the transitions sub-switch, nothing else.
        var transitionsWanted: Bool { enabled && transitionsEnabled }

        /// Whether a whole-track analysis is worth its
        /// decode (Coda `analysisWanted`): three
        /// consumers — transitions, smart order, loudness
        /// trim — and any one of them buys it.
        var analysisWanted: Bool {
            Self.analysisWanted(
                master: enabled, transitions: transitionsEnabled,
                order: orderEnabled, loudness: loudnessCompensationEnabled)
        }

        static func analysisWanted(master: Bool, transitions: Bool,
                                   order: Bool, loudness: Bool) -> Bool {
            master && (transitions || order || loudness)
        }

        /// Seconds per bar at `bpm` (4/4 assumed, as in Coda's
        /// planner); falls back to a 120 BPM bar.
        func barSeconds(bpm: Double?) -> TimeInterval {
            guard let bpm, bpm > 20, bpm < 400 else { return 2 }
            return 240 / bpm
        }

        /// Coda planner config for one hand-over, with this
        /// page's settings folded in. Everything not named
        /// here stays at Coda's shipped `Config.standard`,
        /// plus the five overrides Coda's shipped Release
        /// applies through its debug model
        /// (`AutoMixDebugModel.restoredOverrides`, Release
        /// branch): score on, intent on, body level
        /// (−11 LUFS house target), seam level (ride caps
        /// +1/−2 dB) and the master limiter (engine-side,
        /// wired in `EngineAudioPlayer`). Without the
        /// first two the score/segment path is unreachable.
        func plannerConfig(outgoingBPM: Double?) -> TransitionPlanner.Config {
            var config = TransitionPlanner.Config.standard
            config.bpmConfidenceThreshold = minConfidencePercent / 100
            if tempoMatch {
                let cap = maxTempoAdjustPercent / 100
                config.maxRateDeviation = cap
                config.rampMaxRateDeviation = cap
                config.tempoRampEnabled = true
            } else {
                config.maxRateDeviation = 0
                config.rampMaxRateDeviation = 0
                config.tempoRampEnabled = false
            }
            config.maxOverlap = Double(transitionBars) * barSeconds(bpm: outgoingBPM)
            config.loudnessCompensation = loudnessCompensationEnabled
            // Shipped-Release overrides, baked in.
            config.scoreEnabled = scoreEnabled
            config.intentEnabled = intentEnabled
            config.loudnessTargetLUFS = -11
            config.rideMaxDB = 1
            config.rideMaxCutDB = 2
            // Debug overrides (Coda
            // `AutoMixDebugOverrides.plannerConfig`): the
            // force block makes every *admission* gate
            // non-binding and widens the beat-match
            // window, but leaves the physical requirements
            // — both sides analyzed, a confident grid, a
            // downbeat to enter on, room for the overlap —
            // exactly as they are. A pair without analysis
            // still degrades honestly; nothing here
            // fabricates an analysis.
            if forceBeatMatch {
                config.neutralLoudnessDB = 240
                config.clashLoudnessDB = 240
                config.neutralTimbreDistance = 2
                config.clashTimbreDistance = 2
                config.clashTempoRatio = 1
                config.keyConfidenceThreshold = 2
                config.vocalClashRatio = 1000
                config.maxBPMDeltaRatio = 0.25
                config.rampMaxBPMDeltaRatio = 0.25
                // The bend stays capped at ±8 % (past that
                // a bend stops sounding like a tempo), and
                // the user's tempo-match switch still wins:
                // with it off the caps stay at zero.
                if tempoMatch {
                    config.maxRateDeviation = 0.08
                    config.rampMaxRateDeviation = 0.08
                }
            }
            if disableDominantDeckBlend { config.dominantDeckBlend = false }
            if disableTwoClockExchange { config.twoClockExchange = false }
            return config
        }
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
            albumOrderNoTransition: albumOrderNoTransition,
            orderEnabled: orderEnabled,
            loudnessCompensationEnabled: loudnessCompensationEnabled,
            scoreEnabled: scoreEnabled,
            intentEnabled: intentEnabled,
            transitionsEnabled: transitionsEnabled,
            forceBeatMatch: forceBeatMatch,
            disableDominantDeckBlend: disableDominantDeckBlend,
            disableTwoClockExchange: disableTwoClockExchange,
            headLatencyPinMS: headLatencyPinMS,
            engineTraceEnabled: engineTraceEnabled
        )
    }
}

/// The AutoMix preparation window, as a pure function
/// so the slider's low档 behaviour is checkable: the
/// window is the wider of the dynamic base (the last
/// preparation's measured cost) and the user's
/// `prepareLeadSeconds`, but never narrower than what
/// the locked plan needs — its trigger remaining plus
/// the deck-B preparation allowance — so a short track
/// or an early out point cannot starve the seam. The
/// old fixed 65 s floor made the slider's 30–64档
/// indistinguishable from 65; the dynamic base (≥40 s)
/// keeps 30档 visibly narrower than 65档 while the
/// plan floor protects short tracks.
enum AutoMixPrepareWindow {
    static func seconds(dynamicBase: TimeInterval,
                        prepareLead: TimeInterval,
                        triggerRemaining: TimeInterval?,
                        deckBAllowance: TimeInterval,
                        tailAllowance: TimeInterval) -> TimeInterval {
        let base = max(dynamicBase, prepareLead)
        let floor = (triggerRemaining ?? 0) + deckBAllowance
        return max(base, floor) + tailAllowance
    }
}

/// The handoff time budget, as pure functions so the
/// allocation is checkable: stream resolution, analysis
/// and deck-B preparation share one lead time instead
/// of each starting on its own clock. The resolve
/// budget is the P95 of recent measured pre-resolve
/// durations (seeded at the foreground resolve budget
/// plus headroom, clamped), the analysis budget covers
/// staging + computing on a slow link, and the deck-B
/// allowance is the measured preparation cost. The
/// lead is the wider of the user's prepare window and
/// the summed budget, so the incoming direct link is
/// in hand before the arm point — the transition
/// window itself never waits on a resolve.
enum AutoMixHandoffBudget {
    /// Staging a streamed FLAC plus the analysis pass.
    static let analysisBudget: TimeInterval = 45
    /// Before any sample exists: foreground budget (12 s)
    /// plus headroom for one slow slot retry.
    static let resolveSeed: TimeInterval = 15
    static let resolveFloor: TimeInterval = 8
    static let resolveCeiling: TimeInterval = 30

    static func p95(_ samples: [TimeInterval]) -> TimeInterval {
        guard !samples.isEmpty else { return resolveSeed }
        let sorted = samples.sorted()
        let rank = Int((0.95 * Double(sorted.count)).rounded(.up))
        let index = min(max(rank - 1, 0), sorted.count - 1)
        return sorted[index]
    }

    static func resolveBudget(samples: [TimeInterval]) -> TimeInterval {
        min(max(p95(samples), resolveFloor), resolveCeiling)
    }

    static func leadSeconds(prepareWindow: TimeInterval,
                            resolveBudget: TimeInterval,
                            analysisBudget: TimeInterval,
                            deckBAllowance: TimeInterval,
                            tailAllowance: TimeInterval) -> TimeInterval {
        max(prepareWindow,
            resolveBudget + analysisBudget + deckBAllowance + tailAllowance)
    }

    /// The last remaining-time at which an unresolved
    /// incoming track still gets to wait: past it the
    /// plan locks its fallback fade instead of hoping
    /// the stream lands inside the transition window.
    static func readinessDeadline(deckBAllowance: TimeInterval) -> TimeInterval {
        max(20, deckBAllowance + 15)
    }
}
