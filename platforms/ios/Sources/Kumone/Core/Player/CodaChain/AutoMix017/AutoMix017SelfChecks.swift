// SPDX-License-Identifier: GPL-3.0-only
// Build-145 parity addition for the Coda 0.1.7 AutoMix port:
// startup regression self-checks (item ⑮).
//
// Pure-function checks in the shape of Cyanic's
// `AutoMixSelfChecks`: the planner must offer a smart plan under
// default settings (the build-144 silent-dark regression), the
// fallback档 must behave, envelopes must hit their endpoints, the
// loudness/ride/seam arithmetic must respect its caps, and the
// prepare window must keep the slider's low档 distinguishable.
// Runs once at startup; the journal line carries the count.

import Foundation

enum AutoMix017SelfChecks {

    struct Result: Sendable {
        let passed: Int
        let total: Int
        let failures: [String]
    }

    static func runSelfChecks() -> Result {
        var passed = 0
        var total = 0
        var failures: [String] = []
        func check(_ name: String, _ condition: Bool) {
            total += 1
            if condition {
                passed += 1
            } else {
                failures.append(name)
            }
        }
        func near(_ a: Double, _ b: Double, _ tolerance: Double = 1e-6) -> Bool {
            abs(a - b) <= tolerance
        }

        // MARK: Planner under default settings (anti-dark check)

        let config = AutoMix017Configuration().plannerReady()
        let outAnalysis = makeAnalysis(bpm: 120, loudnessDB: -14)
        let inAnalysis = makeAnalysis(bpm: 124, loudnessDB: -9)
        let pair = AutoMix017PairAnalysis(outgoing: outAnalysis, incoming: inAnalysis)
        let plan = AutoMixTransitionPlanner.makePlan(
            configuration: config, outgoingDuration: 240,
            incomingDuration: 210, analysis: pair)
        check("planner.default.offersSmart", plan?.kind == .smart)
        check("planner.default.confidence", (plan?.confidence ?? 0) >= 0.42)
        if let plan {
            check("planner.default.geometry",
                  plan.outgoingStartTime + plan.duration <= 240 + 0.05
                  && plan.incomingStartTime >= 0
                  && plan.duration >= 1)
            check("planner.default.ratesBent",
                  plan.incomingStartPlaybackRate != 1 || plan.outgoingEndPlaybackRate != 1)
        } else {
            check("planner.default.geometry", false)
            check("planner.default.ratesBent", false)
        }

        // Coda alignment: plannerReady passes the
        // configuration through unchanged; scoreEnabled no
        // longer forces a fixed plan (Coda has no such
        // transform), so the smart plan stands.
        var darkConfig = AutoMix017Configuration()
        darkConfig.scoreEnabled = false
        let darkPlan = AutoMixTransitionPlanner.makePlan(
            configuration: darkConfig.plannerReady(), outgoingDuration: 240,
            incomingDuration: 210, analysis: pair)
        check("planner.scoreOff.aligned", darkPlan?.kind == .smart)

        // MARK: Fallback semantics (item ⑧)

        let lowConfidence = AutoMix017PairAnalysis(
            outgoing: makeAnalysis(bpm: 120, confidence: 0.3, loudnessDB: -14),
            incoming: makeAnalysis(bpm: 120, confidence: 0.3, loudnessDB: -12))
        let fallbackPlan = AutoMixTransitionPlanner.makePlan(
            configuration: config, outgoingDuration: 240,
            incomingDuration: 210, analysis: lowConfidence)
        check("fallback.crossfade", fallbackPlan?.kind == .fallback)

        var normalConfig = config
        normalConfig.fallbackBehavior = .normal
        let normalPlan = AutoMixTransitionPlanner.makePlan(
            configuration: normalConfig, outgoingDuration: 240,
            incomingDuration: 210, analysis: lowConfidence)
        check("fallback.normal.nil", normalPlan == nil)

        var shortConfig = config
        shortConfig.fallbackBehavior = .shortCrossfade
        let shortPlan = AutoMixTransitionPlanner.makePlan(
            configuration: shortConfig, outgoingDuration: 240,
            incomingDuration: 210, analysis: lowConfidence)
        check("fallback.short.3s", shortPlan?.kind == .fallback
              && near(shortPlan?.duration ?? 0, 3, 0.01))

        // No analysis at all still falls back, never crashes.
        let noAnalysisPlan = AutoMixTransitionPlanner.makePlan(
            configuration: config, outgoingDuration: 240,
            incomingDuration: 210, analysis: nil)
        check("fallback.noAnalysis", noAnalysisPlan?.kind == .fallback)

        // MARK: Review (item ⑦)

        var earlyEndConfig = config
        earlyEndConfig.tailCutBars = 8
        let earlyEndPlan = AutoMixTransitionPlanner.makePlan(
            configuration: earlyEndConfig.plannerReady(), outgoingDuration: 240,
            incomingDuration: 210, analysis: pair)
        check("review.earlyEnd8.stillPlans", earlyEndPlan != nil)
        if let earlyEndPlan {
            let secondsPerBar = 240.0 / 120
            let end = earlyEndPlan.outgoingStartTime
                + AutoMixTempoEnvelope.contentDuration(
                    wallClockDuration: earlyEndPlan.duration,
                    startRate: 1, endRate: earlyEndPlan.outgoingEndPlaybackRate)
            check("review.earlyEnd8.aimKept",
                  end <= 240 - 8 * secondsPerBar + secondsPerBar + 0.05)
        } else {
            check("review.earlyEnd8.aimKept", false)
        }

        // MARK: Envelopes

        let fadeStart = AutoMixFadeEnvelope.gains(at: 0, curve: .equalPower)
        let fadeEnd = AutoMixFadeEnvelope.gains(at: 1, curve: .equalPower)
        check("fade.endpoints",
              near(Double(fadeStart.outgoing), 1) && near(Double(fadeStart.incoming), 0)
              && near(Double(fadeEnd.outgoing), 0) && near(Double(fadeEnd.incoming), 1))
        let fadeMid = AutoMixFadeEnvelope.gains(at: 0.5, curve: .equalPower)
        check("fade.equalPowerMid",
              near(Double(fadeMid.outgoing * fadeMid.outgoing
                          + fadeMid.incoming * fadeMid.incoming), 1, 0.01))

        let tempoProgress = AutoMixTempoEnvelope.progress(
            forContentDuration: AutoMixTempoEnvelope.contentDuration(
                wallClockDuration: 16, startRate: 1.03, endRate: 1, through: 0.4),
            wallClockDuration: 16, startRate: 1.03, endRate: 1)
        check("tempo.progressInverse", near(tempoProgress, 0.4, 0.01))

        let eqStart = AutoMixEqualizerEnvelope.adjustments(at: 0)
        let eqEnd = AutoMixEqualizerEnvelope.adjustments(at: 1)
        check("eq.bassSwap",
              eqStart.incoming.low < -11 && eqEnd.outgoing.low < -11
              && near(Double(eqEnd.incoming.low), 0))

        // MARK: Loudness (items ①④)

        let loudTrim = AutoMix017Loudness.trimDB(for: inAnalysis)
        check("loudness.loudCut", loudTrim < 0 && loudTrim >= -12)
        let quietAnalysis = makeAnalysis(bpm: 120, loudnessDB: -20, peakDB: -12)
        let quietTrim = AutoMix017Loudness.trimDB(for: quietAnalysis)
        check("loudness.quietBoost", quietTrim > 0 && quietTrim <= 3)
        let hotPeakAnalysis = makeAnalysis(bpm: 120, loudnessDB: -20, peakDB: -0.5)
        let hotTrim = AutoMix017Loudness.trimDB(for: hotPeakAnalysis)
        check("loudness.hotPeakNoBoost", hotTrim <= 0.5)
        check("loudness.disabledZero",
              AutoMix017Loudness.trimDB(for: inAnalysis, enabled: false) == 0)

        if let plan {
            let staging = AutoMix017Loudness.staging(
                outgoing: outAnalysis, incoming: inAnalysis,
                plan: plan, loudnessEnabled: true)
            check("loudness.rideCaps",
                  staging.rideDB <= 1 && staging.rideDB >= -2)
            check("loudness.limiterShipped",
                  staging.limiter.ceilingDBFS == -1 && staging.limiter.makeupDB == 3)
        } else {
            check("loudness.rideCaps", false)
            check("loudness.limiterShipped", false)
        }

        // MARK: Seam learning (item ③)

        var calibration = AutoMix017SeamCalibration()
        calibration.foldHead(impliedMilliseconds: 24)
        check("seam.firstReplaces", calibration.headMilliseconds == 24 && calibration.headCount == 1)
        calibration.foldHead(impliedMilliseconds: 30)
        check("seam.ema", near(calibration.headMilliseconds, 24 + 0.3 * 6))
        var clamped = AutoMix017SeamCalibration()
        clamped.foldHead(impliedMilliseconds: 500)
        check("seam.clamped", clamped.headMilliseconds == 60)
        check("seam.impliedGate",
              AutoMix017SeamCalibrationStore.impliedLatencyMilliseconds(
                  appliedCompensationSeconds: 0.019, errorSeconds: 0.005,
                  planConfidence: 0.3) == nil)
        check("seam.impliedMath",
              near(AutoMix017SeamCalibrationStore.impliedLatencyMilliseconds(
                  appliedCompensationSeconds: 0.019, errorSeconds: -0.004,
                  planConfidence: 0.9) ?? 0, 23))

        // MARK: Prepare window — Coda 60 s floor

        let window30 = prepareWindow(dynamicBase: 40, lead: 30)
        let window65 = prepareWindow(dynamicBase: 40, lead: 65)
        check("window.low档Distinguishable", window30 < window65)
        check("window.planFloor",
              prepareWindow(dynamicBase: 40, lead: 30, triggerRemaining: 80) >= 92)

        // MARK: Smart order (item ⑨)

        let candidates = [
            AutoMix017QueueOrder.Candidate(
                trackKey: "far", analysis: makeAnalysis(bpm: 90, loudnessDB: -14)),
            AutoMix017QueueOrder.Candidate(
                trackKey: "near", analysis: makeAnalysis(bpm: 122, loudnessDB: -14)),
        ]
        let winner = AutoMix017QueueOrder.pick(outgoing: outAnalysis, candidates: candidates)
        check("order.picksNearTempo", winner?.trackKey == "near")
        check("order.noAnalysisNoPick",
              AutoMix017QueueOrder.pick(
                  outgoing: outAnalysis,
                  candidates: [AutoMix017QueueOrder.Candidate(trackKey: "x", analysis: nil)]) == nil)

        // MARK: Feedback bias (item ⑫)

        let badEntries = (0..<10).map { _ in
            AutoMix017Feedback.Entry(
                at: Date(), verdict: .bad, outgoingKey: "a", incomingKey: "b",
                planKind: "smart", outgoingStartTime: 0, incomingStartTime: 0,
                duration: 8, confidence: 0.9, path: "dualDeck",
                seamHeadMilliseconds: nil)
        }
        check("feedback.biasBounded",
              AutoMix017Feedback.confidenceBias(entries: badEntries) == 0.10)
        check("feedback.biasNeeds3",
              AutoMix017Feedback.confidenceBias(entries: Array(badEntries.prefix(2))) == 0)

        // MARK: Settings mapping defaults

        let defaults = AutoMix017Configuration()
        check("settings.defaults",
              defaults.minimumAnalysisConfidence == 0.42
              && defaults.preloadLeadTime == 90
              && defaults.maximumTempoAdjustmentPercent == 5
              && defaults.transitionsEnabled
              && defaults.scoreEnabled)
        check("settings.fallbackBridge",
              AutoMix017Preferences.fallbackBehavior(cyanicRawValue: "fixedCrossfade") == .crossfade
              && AutoMix017Preferences.fallbackBehavior(cyanicRawValue: "normalCut") == .normal
              && AutoMix017Preferences.cyanicFallbackRawValue(.crossfade) == "fixedCrossfade")
        var transitionsOff = AutoMix017Configuration()
        transitionsOff.transitionsEnabled = false
        check("settings.transitionsWanted",
              !transitionsOff.transitionsWanted(masterEnabled: true)
              && transitionsOff.analysisWanted(masterEnabled: true))

        // MARK: Force overrides (item ⑬)

        // Coda alignment: force overrides no longer widen
        // planner gates; plannerReady is a pass-through.
        var forced = AutoMix017Configuration()
        forced.forceBeatMatch = true
        let forcedReady = forced.plannerReady()
        check("overrides.forceBeatMatch.aligned",
              forcedReady.minimumAnalysisConfidence
                  == forced.minimumAnalysisConfidence
              && forcedReady.maximumTempoAdjustmentPercent
                  == forced.maximumTempoAdjustmentPercent)
        check("overrides.pinDefaultNil", AutoMix017Configuration().headLatencyPinMS == nil)

        return Result(passed: passed, total: total, failures: failures)
    }

    /// The prepare window formula the coordinator runs,
    /// mirrored here so the floor behaviour is checkable:
    /// Coda's 60 s floor under the user's lead, never
    /// narrower than the plan's trigger remaining plus
    /// the deck allowance.
    private static func prepareWindow(dynamicBase: TimeInterval,
                                      lead: TimeInterval,
                                      triggerRemaining: TimeInterval? = nil) -> TimeInterval {
        _ = dynamicBase
        return max(max(lead, 60), (triggerRemaining ?? 0) + 12)
    }

    // MARK: - Synthetic fixtures

    private static func makeAnalysis(bpm: Double,
                                     confidence: Double = 0.9,
                                     loudnessDB: Double,
                                     peakDB: Double? = nil) -> AutoMix017TrackAnalysis {
        let duration = 240.0
        let frameCount = Int(duration * 50)
        let beatInterval = 60 / bpm
        var beats: [TimeInterval] = []
        var t = 0.0
        while t < duration {
            beats.append(t)
            t += beatInterval
        }
        let downbeats = stride(from: 0, to: beats.count, by: 4).map { beats[$0] }
        var loudness = [Float](repeating: Float(loudnessDB), count: frameCount)
        if let peakDB {
            // A few hot frames: the peak estimate reads them, the
            // gated average barely notices.
            for i in stride(from: 0, to: frameCount, by: 500) {
                loudness[i] = Float(peakDB)
            }
        }
        let energy = [Float](repeating: 0.5, count: frameCount)
        return AutoMix017TrackAnalysis(
            bpm: bpm,
            confidence: confidence,
            beats: beats,
            downbeats: downbeats,
            regionStart: 0,
            normalizedEnergy: energy,
            loudnessDecibels: loudness,
            lowFrequencyRatios: [Float](repeating: 0.4, count: frameCount),
            midFrequencyRatios: [Float](repeating: 0.35, count: frameCount),
            highFrequencyRatios: [Float](repeating: 0.25, count: frameCount),
            spectralNovelty: [Float](repeating: 0.1, count: frameCount),
            modelBeatActivations: energy,
            modelDownbeatActivations: energy,
            featureStatistics: BeatNet017FeatureStatistics(values: [0.5]),
            finalAllZeroSegmentCount: 0,
            analyzedSegmentCount: 1)
    }
}
