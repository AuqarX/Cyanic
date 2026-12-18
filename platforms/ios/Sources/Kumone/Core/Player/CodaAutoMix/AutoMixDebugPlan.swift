// SPDX-License-Identifier: AGPL-3.0-or-later
// Ported from Coda (https://github.com/GJY1026/Coda, HEAD 6bcc56c)
// AutoMix implementation, adapted for Cyanic's iOS playback pipeline.
// Original file: Sources/Coda/Core/Player/AutoMixDebugModel.swift
// Only the plan record and its formatting helpers are ported: the debug
// panel model itself stays in Coda, but AutoMixFeedbackLog flattens an
// AutoMixDebugPlan into its corpus entries, so the record type (and the
// pure mapping that builds it) travels with the port.

import Foundation

/// The "Plan (armed)" group: the hand-over PlayerService has handed the engine.
///
/// Everything here is derived from a `PlannedTransition` plus the two analyses
/// it was planned from — a pure mapping, so it can be built and asserted on
/// without a player.
struct AutoMixDebugPlan: Equatable, Sendable {
    var kind = "gapless"
    var outPoint: TimeInterval?
    var inPoint: TimeInterval?
    var overlap: TimeInterval = 0
    var overlapBars: Int?
    var outgoingRate: Float?
    var incomingRate: Float?
    var outroEffect = "fade"
    var stagedEQ = false
    var stemTechnique: String?
    /// The transition score the plan carries, named the way the predev names
    /// it ("cutOnOne+echoThrow"). Nil on every shipped seam — a score only
    /// appears with the panel's own toggle on.
    var score: String?
    /// **What the seam was aimed at** (P2, predev §2.3) — `drop@84.00s`, or
    /// `aim=none` with the reason. Nil whenever the plan carries no score,
    /// because aiming only runs under one.
    var aim: String?
    /// **What this hand-over was for** (P3, predev §2.4) — the intent class and
    /// the sentences that chose it. Nil whenever the intent layer did not run,
    /// which is every shipped seam.
    var intent: String?
    /// Just the class, for a badge and for bucketing feedback lines later.
    var intentClass: String?
    var rideDB: Double = 0
    /// Which structural section the out point falls in, when the outgoing
    /// analysis has sections at all (it usually does not — see `TrackAnalysis`).
    var outSection: String?
    /// Where the in point looks like it came from, read back off the incoming
    /// analysis. The planner does not record its reasoning, so this is a
    /// best-effort match against the landmarks it chooses between.
    var inPointSource: String?
}

enum AutoMixDebugFormat {

    static let pitchNames = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]

    static func key(_ analysis: TrackAnalysis) -> String? {
        guard let pitch = analysis.keyPitchClass, (0..<12).contains(pitch) else { return nil }
        return String(format: "%@ %@ (%.2f)", pitchNames[pitch],
                      analysis.keyIsMinor ? "min" : "maj", analysis.keyConfidence)
    }

    static func hasLyricSidecar(_ audio: URL) -> Bool {
        FileManager.default.fileExists(atPath: Audition.Lyrics.sidecarURL(for: audio).path)
    }

    static func planKind(_ plan: TransitionPlan) -> String {
        switch plan {
        case .beatMatched: return "beatMatched"
        case .crossfade: return "crossfade"
        case .gapless: return "gapless"
        }
    }

    static func overlap(_ plan: TransitionPlan) -> TimeInterval {
        switch plan {
        case .beatMatched(let p): return p.overlapDuration
        case .crossfade(let duration, _, _): return duration
        case .gapless: return 0
        }
    }

    static func inPoint(_ plan: TransitionPlan) -> TimeInterval? {
        switch plan {
        case .beatMatched(let p): return p.inPoint
        case .crossfade(_, _, let point): return point
        case .gapless: return nil
        }
    }

    static func outroEffect(_ effect: TransitionStyle.OutroEffect) -> String {
        switch effect {
        case .fade: return "fade"
        case .filterSweep: return "filterSweep"
        case .echoOut: return "echoOut"
        }
    }

    /// mm:ss, or "—" for a value that is not a time yet.
    static func clock(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite else { return "—" }
        let total = Int(seconds.rounded(.down))
        return String(format: "%d:%02d", total / 60, abs(total % 60))
    }

    /// The structural section a cue point falls in, named the way the panel
    /// prints it. Nil when the analysis has no sections (the common case) or
    /// the point is outside them.
    static func section(at time: TimeInterval, in analysis: TrackAnalysis?) -> String? {
        guard let analysis, !analysis.sections.isEmpty else { return nil }
        guard let hit = analysis.sections.first(where: { time >= $0.start && time < $0.end })
        else { return nil }
        return String(format: "%@ %@–%@ ×%d", hit.kind.rawValue,
                      clock(hit.start), clock(hit.end), hit.repetition)
    }

    /// Best-effort provenance for an in point: match it against the landmarks
    /// the planner picks between. Matching, not recording — the planner is a
    /// pure function that keeps no trace of which one it used.
    static func inPointSource(_ inPoint: TimeInterval, incoming: TrackAnalysis?) -> String? {
        guard let incoming else { return nil }
        let slack: TimeInterval = 0.05
        if inPoint < slack { return "track start" }
        if abs(inPoint - incoming.introEnd) < slack { return "introEnd" }
        if let hit = incoming.sections.first(where: { abs($0.start - inPoint) < slack }) {
            return "section start (\(hit.kind.rawValue))"
        }
        if incoming.phraseBoundaries.contains(where: { abs($0 - inPoint) < slack }) {
            return "phrase boundary"
        }
        if incoming.downbeats.contains(where: { abs($0 - inPoint) < slack }) {
            return "downbeat"
        }
        return "free"
    }

    /// How the engine's executed plan differs from the armed one, or nil when
    /// it ran exactly what it was handed. This is the fallback the engine takes
    /// when a seek (or a late arm) has put the out point behind the playhead —
    /// see `PlaybackEngine.resolvePlanLocked`.
    static func fallback(planned: AutoMixDebugPlan?, executed: TransitionPlan) -> String? {
        guard let planned else { return nil }
        let kind = planKind(executed)
        let overlap = overlap(executed)
        if planned.kind != kind {
            return "\(planned.kind) → \(kind) (out point unreachable)"
        }
        guard abs(planned.overlap - overlap) > 0.01
                || abs((planned.outPoint ?? 0) - (executed.outPoint ?? 0)) > 0.01
        else { return nil }
        return String(format: "re-anchored: overlap %.2fs → %.2fs, out %@ → %@",
                      planned.overlap, overlap,
                      clock(planned.outPoint), clock(executed.outPoint))
    }
}

extension AutoMixDebugPlan {
    /// Flatten a planned hand-over plus the analyses it was planned from into
    /// what the panel prints.
    init(planned: PlannedTransition, outgoing: TrackAnalysis?, incoming: TrackAnalysis?) {
        self.init()
        kind = AutoMixDebugFormat.planKind(planned.plan)
        outPoint = planned.plan.outPoint
        inPoint = AutoMixDebugFormat.inPoint(planned.plan)
        overlap = AutoMixDebugFormat.overlap(planned.plan)
        if case .beatMatched(let p) = planned.plan {
            overlapBars = p.overlapBars
            outgoingRate = p.outgoingRate
            incomingRate = p.incomingRate
        }
        outroEffect = AutoMixDebugFormat.outroEffect(planned.style.outroEffect)
        stagedEQ = planned.style.stagedEQ
        stemTechnique = planned.style.stemTechnique?.label
        score = planned.style.score?.label
        // Shown whenever the aiming layer ran — which is whenever it left a
        // sentence behind — rather than only when a score survived to arming.
        // A seam whose score was refused still has an aimed entry, and that is
        // exactly the seam whose row must not go blank.
        aim = planned.style.aimDetail.map {
            TransitionAim.report(planned.style.aim, reason: $0)
        }
        intent = planned.style.intent?.label
        intentClass = planned.style.intent?.class.rawValue
        rideDB = planned.rideDB
        outSection = outPoint.flatMap { AutoMixDebugFormat.section(at: $0, in: outgoing) }
        inPointSource = inPoint.flatMap {
            AutoMixDebugFormat.inPointSource($0, incoming: incoming)
        }
    }
}
