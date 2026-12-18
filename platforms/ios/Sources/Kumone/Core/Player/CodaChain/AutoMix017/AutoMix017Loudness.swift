// SPDX-License-Identifier: GPL-3.0-only
// Build-145 parity additions for the Coda 0.1.7 AutoMix port:
// shipped loudness discipline (items ①④⑩).
//
// Coda 0.1.7's AutoMix has no loudness compensation, no seam ride
// and no limiter accounting — its deck gains are the fade envelope
// alone. The build-145 shipped configuration (Coda's older AutoMix
// Release overrides, baked into Cyanic's `plannerConfig`) is:
// house level −11 LUFS, seam ride caps +1/−2 dB, master limiter
// ceiling −1 dBFS with +3 dB makeup. This file carries that
// arithmetic onto 0.1.7's analysis type; the deck controller
// applies it, the engine facade owns the limiter DSP.

import Foundation

enum AutoMix017Loudness {

    struct Config: Sendable, Equatable {
        /// House level (shipped override, build-145 item ①).
        var targetLUFS = -11.0
        /// A quiet master may be lifted at most this far.
        var maxBoostDB = 3.0
        /// A loud master may be pulled down at most this far.
        var maxCutDB = 12.0
        /// A boost must leave the track's peak under this.
        var peakCeilingDBFS = -1.0
        /// Allowance charged against headroom for the analyzer's
        /// frame-level (mono/RMS) peak reading sitting below the
        /// true stereo sample peak, plus inter-sample overshoot.
        var peakAllowanceDB = 3.0
        /// Seam ride caps (shipped override): the incoming deck may
        /// be ridden up at most +1 dB and down at most −2 dB toward
        /// the outgoing seam level.
        var rideMaxBoostDB = 1.0
        var rideMaxCutDB = 2.0

        static let shipped = Config()
    }

    // MARK: - Measurements from a 0.1.7 analysis

    /// Integrated loudness estimate from the analyzer's 50 fps
    /// loudness frames: energy-average of frames above a −70 dB
    /// absolute gate (the BS.1770 absolute gate). The frames are
    /// unweighted RMS dB, not K-weighted LUFS, so the number runs
    /// a couple of dB off a true LUFS meter on bass-heavy material;
    /// trims are *relative to the same estimator on both sides of
    /// every seam*, which is what cross-track consistency needs.
    /// Nil when the analysis carries no usable frames.
    static func integratedLoudnessDB(_ analysis: AutoMix017TrackAnalysis?) -> Double? {
        guard let analysis else { return nil }
        var energySum = 0.0
        var count = 0
        for frame in analysis.loudnessDecibels where frame.isFinite && frame > -70 {
            energySum += pow(10.0, Double(frame) / 10.0)
            count += 1
        }
        guard count > 0 else { return nil }
        return 10 * log10(energySum / Double(count))
    }

    /// Peak estimate: the loudest analysis frame. Frame RMS sits
    /// below the sample peak, which `peakAllowanceDB` pays for.
    static func peakEstimateDBFS(_ analysis: AutoMix017TrackAnalysis?) -> Double? {
        guard let analysis else { return nil }
        let peak = analysis.loudnessDecibels.filter(\.isFinite).max()
        return peak.map(Double.init)
    }

    /// Seam-level loudness: gated energy-average over a window
    /// ending/starting at the seam, for the ride computation.
    static func windowLoudnessDB(_ analysis: AutoMix017TrackAnalysis,
                                 from start: TimeInterval,
                                 to end: TimeInterval) -> Double? {
        let lo = max(start, 0)
        let hi = max(end, lo)
        var energySum = 0.0
        var count = 0
        var t = lo
        while t <= hi {
            let frame = analysis.loudness(at: t)
            if frame.isFinite && frame > -70 {
                energySum += pow(10.0, Double(frame) / 10.0)
                count += 1
            }
            t += 0.02
        }
        guard count > 0 else { return nil }
        return 10 * log10(energySum / Double(count))
    }

    // MARK: - Trim (whole-song constant)

    /// The playback trim, in dB, for a track about to be loaded:
    /// `target − integrated`, cuts free, boosts capped at
    /// `maxBoostDB` *and* by the headroom the track's own peak
    /// leaves under the ceiling (item ④: the boost's positive half
    /// is real gain above unity, carried by the facade's linear
    /// deck gain, never clamped away at 1.0). Zero when disabled
    /// or unmeasured — unity gain, byte-identical to no
    /// compensation.
    static func trimDB(for analysis: AutoMix017TrackAnalysis?,
                       enabled: Bool = true,
                       config: Config = .shipped) -> Double {
        guard enabled, let loudness = integratedLoudnessDB(analysis) else { return 0 }
        let wanted = config.targetLUFS - loudness
        var trim = min(config.maxBoostDB, max(-config.maxCutDB, wanted))
        if trim > 0 {
            trim = min(trim, boostHeadroomDB(for: analysis, afterTrimDB: 0, config: config))
        }
        return trim
    }

    /// How much further a track already at `trimDB` may be pushed
    /// up before its (allowance-charged) peak crosses the ceiling.
    /// Zero when the peak is unknown: no boost on faith.
    static func boostHeadroomDB(for analysis: AutoMix017TrackAnalysis?,
                                afterTrimDB trimDB: Double,
                                config: Config = .shipped) -> Double {
        guard let peak = peakEstimateDBFS(analysis) else { return 0 }
        return max(0, config.peakCeilingDBFS - (peak + config.peakAllowanceDB + trimDB))
    }

    // MARK: - Ride (seam level correction)

    /// The seam ride for the incoming deck: the level difference
    /// between the outgoing tail and the incoming head *after*
    /// both trims, capped +1/−2 dB (shipped override) and, on the
    /// boost side, by the incoming track's remaining headroom.
    /// Applied progressively across the first half of the overlap
    /// and released after the hand-over (deck controller).
    static func rideDB(outgoing: AutoMix017TrackAnalysis?,
                       incoming: AutoMix017TrackAnalysis?,
                       outgoingTrimDB: Double,
                       incomingTrimDB: Double,
                       outgoingSeamStart: TimeInterval,
                       outgoingSeamEnd: TimeInterval,
                       incomingSeamStart: TimeInterval,
                       incomingSeamEnd: TimeInterval,
                       config: Config = .shipped) -> Double {
        guard let outgoing, let incoming,
              let outLevel = windowLoudnessDB(outgoing, from: outgoingSeamStart, to: outgoingSeamEnd),
              let inLevel = windowLoudnessDB(incoming, from: incomingSeamStart, to: incomingSeamEnd)
        else { return 0 }
        let wanted = (outLevel + outgoingTrimDB) - (inLevel + incomingTrimDB)
        var ride = min(config.rideMaxBoostDB, max(-config.rideMaxCutDB, wanted))
        if ride > 0 {
            ride = min(ride, boostHeadroomDB(for: incoming, afterTrimDB: incomingTrimDB, config: config))
        }
        return ride
    }

    // MARK: - Gain staging assembly

    /// Builds the per-transition staging the deck controller
    /// applies. With loudness compensation off this is unity trims
    /// and no ride; the limiter settings ride along either way so
    /// the engine's master stage is configured from one place.
    static func staging(outgoing: AutoMix017TrackAnalysis?,
                        incoming: AutoMix017TrackAnalysis?,
                        plan: AutoMixTransitionPlan,
                        loudnessEnabled: Bool,
                        config: Config = .shipped) -> AutoMix017GainStaging {
        guard loudnessEnabled else { return .unity }
        let outTrim = trimDB(for: outgoing, config: config)
        let inTrim = trimDB(for: incoming, config: config)
        let ride = rideDB(
            outgoing: outgoing, incoming: incoming,
            outgoingTrimDB: outTrim, incomingTrimDB: inTrim,
            outgoingSeamStart: plan.outgoingStartTime,
            outgoingSeamEnd: plan.outgoingStartTime + plan.duration,
            incomingSeamStart: plan.incomingStartTime,
            incomingSeamEnd: plan.incomingStartTime + plan.duration,
            config: config)
        return AutoMix017GainStaging(
            outgoingTrimDB: outTrim, incomingTrimDB: inTrim,
            rideDB: ride, limiter: .shipped)
    }

    /// dB → linear gain.
    static func gain(fromDB db: Double) -> Float {
        Float(pow(10.0, db / 20.0))
    }
}
