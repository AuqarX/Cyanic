import Foundation

/// AutoMix transition planning (Coda borrow #9): pure
/// functions over the MeloX analysis layer's track analyses.
/// The planner decides when the overlap starts (bars before
/// the outgoing track's early-end point), where the incoming
/// track enters (past a quiet intro, on a downbeat), how far
/// its tempo may bend toward the outgoing tempo, and the
/// loudness compensation between the two decks. Playback
/// side effects live in PlayerService; everything here is
/// deterministic and self-checked at startup.
nonisolated enum TransitionPlanner {
    enum Kind: Sendable, Equatable {
        /// Beat-aligned dual-deck overlap.
        case smart
        /// Fixed-length dual-deck overlap (fixed mode or
        /// analysis fallback).
        case fixed
        /// Low-power / thermal fallback: fade the single
        /// deck out, advance, fade in.
        case singleDeckFade
        /// No overlap; the natural end advances.
        case hardCut
    }

    struct Plan: Sendable, Equatable {
        let kind: Kind
        /// Overlap length once both decks are audible.
        let overlapSeconds: TimeInterval
        /// Begin scheduling the transition when this much of
        /// the outgoing track remains (entry point plus the
        /// one-bar preparation lead).
        let triggerRemainingSeconds: TimeInterval
        /// Outgoing media time at which the incoming deck
        /// starts: the outgoing downbeat nearest the nominal
        /// trigger point (beat-phase alignment).
        let entryMediaTime: TimeInterval
        /// Where the incoming track starts playing.
        let incomingStartOffset: TimeInterval
        /// Incoming rate multiplier during the overlap
        /// (1 = untouched).
        let tempoMultiplier: Double
        /// Incoming deck peak gain for loudness matching
        /// (never boosts past unity; attenuation only).
        let incomingGain: Float
        let curve: AutoMixSettingsStore.FadeCurve
        let detail: String
    }

    /// Tempo residual ceiling for smart mixing: after the
    /// rate cap, a remaining beat mismatch above this
    /// degrades to a plain fade (Apple's "tempo
    /// incompatible" fallback).
    static let maxTempoResidual: Double = 0.02

    /// Internal fixed overlap for the analysis fallback
    /// (not a user setting; the old 1–12 s crossfade
    /// duration setting is deleted).
    static let fallbackOverlapSeconds: TimeInterval = 6
    static let singleDeckFadeSeconds: TimeInterval = 1.2

    static func plan(
        outgoing: AutoMixTrackAnalysis?,
        incoming: AutoMixTrackAnalysis?,
        outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval,
        settings: AutoMixSettingsStore.Values,
        energyConstrained: Bool
    ) -> Plan {
        if energyConstrained {
            return Plan(
                kind: .singleDeckFade,
                overlapSeconds: singleDeckFadeSeconds,
                triggerRemainingSeconds: singleDeckFadeSeconds,
                entryMediaTime: max(outgoingDuration - singleDeckFadeSeconds, 0),
                incomingStartOffset: 0,
                tempoMultiplier: 1,
                incomingGain: 1,
                curve: settings.fadeCurve,
                detail: "低电量或热降档：单 deck 淡化"
            )
        }

        let outgoingBar = barSeconds(analysis: outgoing)
        let earlyEnd = Double(settings.earlyEndBars) * outgoingBar

        if settings.mode == .fixed {
            let overlap = clampOverlap(
                Double(settings.transitionBars) * outgoingBar,
                outgoingDuration: outgoingDuration)
            let entry = entryPoint(
                outgoing: outgoing, outgoingDuration: outgoingDuration,
                nominalOverlap: overlap, earlyEnd: earlyEnd, bar: outgoingBar)
            return Plan(
                kind: .fixed,
                overlapSeconds: entry.overlap,
                triggerRemainingSeconds: entry.triggerRemaining,
                entryMediaTime: entry.mediaTime,
                incomingStartOffset: 0,
                tempoMultiplier: 1,
                incomingGain: 1,
                curve: settings.fadeCurve,
                detail: String(format: "固定淡化：%d 小节重叠 %.1f 秒", settings.transitionBars, entry.overlap)
            )
        }

        let confidenceOK = [outgoing, incoming].allSatisfy {
            guard let analysis = $0 else { return false }
            return analysis.bpm > 0
                && analysis.confidence * 100 >= settings.minConfidencePercent
        }
        guard confidenceOK, let outgoing, let incoming else {
            switch settings.fallback {
            case .normalCut:
                return Plan(
                    kind: .hardCut,
                    overlapSeconds: 0,
                    triggerRemainingSeconds: 0,
                    entryMediaTime: outgoingDuration,
                    incomingStartOffset: 0,
                    tempoMultiplier: 1,
                    incomingGain: 1,
                    curve: settings.fadeCurve,
                    detail: "分析不可用：普通切歌"
                )
            case .fixedCrossfade:
                let overlap = clampOverlap(
                    outgoing == nil ? fallbackOverlapSeconds
                        : Double(settings.transitionBars) * outgoingBar,
                    outgoingDuration: outgoingDuration)
                let entry = entryPoint(
                    outgoing: outgoing, outgoingDuration: outgoingDuration,
                    nominalOverlap: overlap, earlyEnd: earlyEnd, bar: outgoingBar)
                return Plan(
                    kind: .fixed,
                    overlapSeconds: entry.overlap,
                    triggerRemainingSeconds: entry.triggerRemaining,
                    entryMediaTime: entry.mediaTime,
                    incomingStartOffset: 0,
                    tempoMultiplier: 1,
                    incomingGain: 1,
                    curve: settings.fadeCurve,
                    detail: String(format: "分析不可用：固定交叉淡化 %.1f 秒", entry.overlap)
                )
            }
        }

        let nominalOverlap = clampOverlap(
            Double(settings.transitionBars) * outgoingBar,
            outgoingDuration: outgoingDuration)
        let entry = entryPoint(
            outgoing: outgoing, outgoingDuration: outgoingDuration,
            nominalOverlap: nominalOverlap, earlyEnd: earlyEnd, bar: outgoingBar)
        let overlap = entry.overlap
        let offset = settings.skipQuietIntro
            ? quietIntroSkipOffset(analysis: incoming, duration: incomingDuration)
            : 0
        let tempo: Double
        var residual: Double = 0
        if settings.tempoMatch, incoming.bpm > 0 {
            // Half/double-time matching: 120 vs 60 BPM mixes
            // cleanly at tempo 1 (every other beat aligns),
            // so try the ratio and its octave folds and keep
            // the candidate with the smallest post-cap
            // residual.
            let ratio = outgoing.bpm / incoming.bpm
            let cap = settings.maxTempoAdjustPercent / 100
            var bestTempo = min(max(ratio, 1 - cap), 1 + cap)
            var bestResidual = abs(ratio / bestTempo - 1)
            for candidate in [ratio * 2, ratio / 2] {
                let applied = min(max(candidate, 1 - cap), 1 + cap)
                let candidateResidual = abs(candidate / applied - 1)
                if candidateResidual < bestResidual {
                    bestResidual = candidateResidual
                    bestTempo = applied
                }
            }
            tempo = bestTempo
            residual = bestResidual
        } else {
            tempo = 1
            residual = incoming.bpm > 0 ? abs(outgoing.bpm / incoming.bpm - 1) : 0
        }
        let gain = loudnessCompensation(
            outgoing: outgoing, incoming: incoming,
            outgoingWindowStart: entry.mediaTime,
            incomingWindowStart: offset,
            windowSeconds: overlap)
        // Compatibility gate: a beat mismatch the cap cannot
        // close degrades to a plain dual-deck fade at the same
        // entry point (no tempo bend fighting the grid).
        if residual > maxTempoResidual {
            return Plan(
                kind: .fixed,
                overlapSeconds: overlap,
                triggerRemainingSeconds: entry.triggerRemaining,
                entryMediaTime: entry.mediaTime,
                incomingStartOffset: offset,
                tempoMultiplier: 1,
                incomingGain: gain,
                curve: settings.fadeCurve,
                detail: String(
                    format: "速度残差 %.1f%% 超限，降级淡化：重叠 %.1f 秒，入场 %.1f 秒",
                    residual * 100, overlap, offset)
            )
        }
        return Plan(
            kind: .smart,
            overlapSeconds: overlap,
            triggerRemainingSeconds: entry.triggerRemaining,
            entryMediaTime: entry.mediaTime,
            incomingStartOffset: offset,
            tempoMultiplier: tempo,
            incomingGain: gain,
            curve: settings.fadeCurve,
            detail: String(
                format: "智能混音：重叠 %.1f 秒（%d 小节），入场点 %.1f 秒，入场 %.1f 秒，速度 ×%.3f，响度补偿 %.2f",
                overlap, settings.transitionBars, entry.mediaTime, offset, tempo, Double(gain))
        )
    }

    // MARK: - Pieces

    /// Seconds per bar from the analysis tempo; beats per
    /// bar is inferred from downbeat spacing, defaulting to
    /// 4 (and to a 120 BPM bar when analysis is absent).
    static func barSeconds(analysis: AutoMixTrackAnalysis?) -> TimeInterval {
        guard let analysis, analysis.bpm > 0 else { return 2 }
        return 60 / analysis.bpm * Double(beatsPerBar(analysis: analysis))
    }

    static func beatsPerBar(analysis: AutoMixTrackAnalysis) -> Int {
        let beats = analysis.beats.sorted()
        let downbeats = analysis.downbeats.sorted()
        guard beats.count > 4, downbeats.count > 2 else { return 4 }
        var spacings: [Int] = []
        for index in 1..<downbeats.count {
            let count = beats.filter {
                $0 >= downbeats[index - 1] && $0 < downbeats[index]
            }.count
            if count >= 2, count <= 8 {
                spacings.append(count)
            }
        }
        guard !spacings.isEmpty else { return 4 }
        let sorted = spacings.sorted()
        return sorted[sorted.count / 2]
    }

    /// Beat-phase-aligned entry point: the outgoing downbeat
    /// nearest the nominal trigger point (effective end minus
    /// early-end minus overlap), searched within one bar on
    /// either side of it and never closer than 2 s to the
    /// end. The scheduling trigger adds a one-bar preparation
    /// lead so the incoming deck can be flushed
    /// sample-accurately at the entry. Without downbeats the
    /// nominal point stands.
    static func entryPoint(
        outgoing: AutoMixTrackAnalysis?,
        outgoingDuration: TimeInterval,
        nominalOverlap: TimeInterval,
        earlyEnd: TimeInterval,
        bar: TimeInterval
    ) -> (mediaTime: TimeInterval, overlap: TimeInterval, triggerRemaining: TimeInterval) {
        let nominal = max(outgoingDuration - earlyEnd - nominalOverlap, 0)
        var entry = nominal
        if let outgoing {
            let candidates = outgoing.downbeats.filter {
                $0 >= nominal - bar && $0 <= nominal + bar
                    && $0 <= outgoingDuration - 2
            }
            if let nearest = candidates.min(by: { abs($0 - nominal) < abs($1 - nominal) }) {
                entry = nearest
            }
        }
        entry = min(max(entry, 0), max(outgoingDuration - 2, 0))
        let overlap = min(nominalOverlap, max(outgoingDuration - entry, 0))
        let triggerRemaining = (outgoingDuration - entry) + bar
        return (entry, overlap, triggerRemaining)
    }

    private static func clampOverlap(
        _ overlap: TimeInterval,
        outgoingDuration: TimeInterval
    ) -> TimeInterval {
        var value = min(max(overlap, 2), 30)
        if outgoingDuration > 0 {
            value = min(value, max(outgoingDuration / 2, 1))
        }
        return value
    }

    /// First downbeat at or after the point where the
    /// incoming track's energy leaves its quiet opening
    /// (25% of the track's peak energy), searching only the
    /// first 45 seconds; 0 when the opening is already loud
    /// or no downbeat qualifies.
    static func quietIntroSkipOffset(
        analysis: AutoMixTrackAnalysis,
        duration: TimeInterval
    ) -> TimeInterval {
        let energies = analysis.normalizedEnergy
        guard !energies.isEmpty else { return 0 }
        let peak = energies.max() ?? 0
        guard peak > 0 else { return 0 }
        let searchLimit = min(duration > 0 ? duration : 45, 45)
        var loudAt: TimeInterval?
        for (index, energy) in energies.enumerated() {
            let time = analysis.regionStart + Double(index) / 50
            if time > searchLimit { break }
            if energy >= peak * 0.25 {
                loudAt = time
                break
            }
        }
        guard let loudAt, loudAt > 1 else { return 0 }
        // Snap to the nearest downbeat around the loud
        // point so the entry lands on the incoming grid,
        // not on a 50 fps frame boundary.
        let bar = barSeconds(analysis: analysis)
        let candidates = analysis.downbeats.filter {
            $0 >= loudAt - bar && $0 <= loudAt + 2 * bar
        }
        if let nearest = candidates.min(by: { abs($0 - loudAt) < abs($1 - loudAt) }) {
            return max(nearest, 0)
        }
        return loudAt
    }

    /// Attenuation-only loudness match: if the incoming
    /// window is louder than the outgoing window, scale it
    /// down toward parity (floor 0.5); never boost, so the
    /// post-transition restore to unity stays a gentle
    /// fade rather than a jump.
    static func loudnessCompensation(
        outgoing: AutoMixTrackAnalysis,
        incoming: AutoMixTrackAnalysis,
        outgoingWindowStart: TimeInterval,
        incomingWindowStart: TimeInterval,
        windowSeconds: TimeInterval
    ) -> Float {
        guard let outDB = meanLoudness(
                  analysis: outgoing, start: outgoingWindowStart, seconds: windowSeconds),
              let inDB = meanLoudness(
                  analysis: incoming, start: incomingWindowStart, seconds: windowSeconds),
              outDB.isFinite, inDB.isFinite else { return 1 }
        let ratio = pow(10, (outDB - inDB) / 20)
        return Float(min(max(ratio, 0.5), 1))
    }

    private static func meanLoudness(
        analysis: AutoMixTrackAnalysis,
        start: TimeInterval,
        seconds: TimeInterval
    ) -> Double? {
        let values = analysis.loudnessDecibels
        guard !values.isEmpty, seconds > 0 else { return nil }
        let first = max(Int(((start - analysis.regionStart) * 50).rounded()), 0)
        let last = min(first + Int((seconds * 50).rounded()), values.count)
        guard last > first else { return nil }
        let slice = values[first..<last].filter { $0.isFinite && $0 > -119 }
        guard !slice.isEmpty else { return nil }
        return slice.reduce(0.0) { $0 + Double($1) } / Double(slice.count)
    }

    /// Gain pair for a ramp fraction under the selected
    /// curve: (incoming, outgoing), both in 0...1 before
    /// loudness compensation.
    static func gains(
        fraction: Double,
        curve: AutoMixSettingsStore.FadeCurve
    ) -> (incoming: Float, outgoing: Float) {
        let f = min(max(fraction, 0), 1)
        switch curve {
        case .equalPower:
            return (Float(sin(f * .pi / 2)), Float(cos(f * .pi / 2)))
        case .linear:
            return (Float(f), Float(1 - f))
        case .smooth:
            let smooth = f * f * (3 - 2 * f)
            return (Float(smooth), Float(1 - smooth))
        }
    }

    // MARK: - Self checks

    /// Deterministic checks over synthetic analyses; the
    /// count is logged at startup like the queue plan's.
    static func runSelfChecks() -> (passed: Int, total: Int) {
        var passed = 0
        var total = 0
        func check(_ condition: Bool) {
            total += 1
            if condition { passed += 1 }
        }

        func synthetic(bpm: Double, confidence: Double,
                       loudness: Float, quietSeconds: Double) -> AutoMixTrackAnalysis {
            let frames = 50 * 240
            var energy = [Float](repeating: 0.9, count: frames)
            let quietFrames = Int(quietSeconds * 50)
            for index in 0..<min(quietFrames, frames) {
                energy[index] = 0.02
            }
            let beatInterval = 60 / bpm
            var beats: [TimeInterval] = []
            var downbeats: [TimeInterval] = []
            var time = 0.0
            var beatIndex = 0
            while time < 240 {
                beats.append(time)
                if beatIndex % 4 == 0 { downbeats.append(time) }
                time += beatInterval
                beatIndex += 1
            }
            return AutoMixTrackAnalysis(
                bpm: bpm,
                confidence: confidence,
                beats: beats,
                downbeats: downbeats,
                regionStart: 0,
                normalizedEnergy: energy,
                loudnessDecibels: [Float](repeating: loudness, count: frames),
                lowFrequencyRatios: [],
                midFrequencyRatios: [],
                highFrequencyRatios: [],
                spectralNovelty: [],
                modelBeatActivations: [],
                modelDownbeatActivations: [],
                featureStatistics: BeatNetFeatureStatistics(values: []),
                finalAllZeroSegmentCount: 0,
                analyzedSegmentCount: 1
            )
        }

        let settings = AutoMixSettingsStore.Values(
            enabled: true, mode: .smart, transitionBars: 8, earlyEndBars: 4,
            tempoMatch: true, maxTempoAdjustPercent: 5, skipQuietIntro: true,
            analyzeOnline: true, minConfidencePercent: 42,
            fallback: .fixedCrossfade, fadeCurve: .equalPower,
            prepareLeadSeconds: 90)

        let outgoing = synthetic(bpm: 120, confidence: 0.9, loudness: -12, quietSeconds: 0)
        let incoming = synthetic(bpm: 126, confidence: 0.9, loudness: -6, quietSeconds: 6)

        let smart = plan(outgoing: outgoing, incoming: incoming,
                         outgoingDuration: 240, incomingDuration: 240,
                         settings: settings, energyConstrained: false)
        check(smart.kind == .smart)
        // 120 BPM, 4 beats/bar -> 2 s/bar; 8 bars = 16 s.
        check(abs(smart.overlapSeconds - 16) < 0.01)
        // Nominal entry = 240 - 8 (early end) - 16 = 216, itself
        // a downbeat; trigger adds the one-bar lead: 24 + 2 = 26.
        check(abs(smart.entryMediaTime - 216) < 0.01)
        check(abs(smart.triggerRemainingSeconds - 26) < 0.01)
        // Tempo: 120/126 = 0.952, inside the 5% cap.
        check(abs(smart.tempoMultiplier - 120.0 / 126.0) < 0.001)
        // Incoming 6 dB louder -> gain ~0.5 (floor).
        check(abs(smart.incomingGain - 0.5) < 0.02)
        // Quiet intro 6 s: loudAt=6.0, downbeats at 126 BPM
        // every 4 beats (0, 1.905, 3.810, 5.714, 7.619);
        // first downbeat >= 5.5 is 5.714.
        check(smart.incomingStartOffset > 5.5 && smart.incomingStartOffset < 8)

        // Entry snap: a grid shifted by 0.7 s puts downbeats at
        // 214.7/216.7 around the nominal 216; the nearer (216.7
        // is 0.7 away, 214.7 is 1.3 away) wins.
        let shifted = synthetic(bpm: 120, confidence: 0.9, loudness: -12, quietSeconds: 0)
        let shiftedOutgoing = AutoMixTrackAnalysis(
            bpm: shifted.bpm, confidence: shifted.confidence,
            beats: shifted.beats.map { $0 + 0.7 },
            downbeats: shifted.downbeats.map { $0 + 0.7 },
            regionStart: shifted.regionStart,
            normalizedEnergy: shifted.normalizedEnergy,
            loudnessDecibels: shifted.loudnessDecibels,
            lowFrequencyRatios: [], midFrequencyRatios: [], highFrequencyRatios: [],
            spectralNovelty: [], modelBeatActivations: [], modelDownbeatActivations: [],
            featureStatistics: BeatNetFeatureStatistics(values: []),
            finalAllZeroSegmentCount: 0, analyzedSegmentCount: 1)
        let snapped = plan(outgoing: shiftedOutgoing, incoming: incoming,
                           outgoingDuration: 240, incomingDuration: 240,
                           settings: settings, energyConstrained: false)
        check(abs(snapped.entryMediaTime - 216.7) < 0.01)

        // Residual gate: 120 vs 160 BPM needs 0.75, the 5% cap
        // applies 0.95, residual ~21% > 2% -> plain fade.
        let capped = plan(outgoing: outgoing,
                          incoming: synthetic(bpm: 160, confidence: 0.9, loudness: -12, quietSeconds: 0),
                          outgoingDuration: 240, incomingDuration: 240,
                          settings: settings, energyConstrained: false)
        check(capped.kind == .fixed)
        check(capped.tempoMultiplier == 1)

        // Inside the cap with residual <= 2%: 120 vs 124 BPM
        // (ratio 0.968) stays smart.
        let nearTempo = plan(outgoing: outgoing,
                             incoming: synthetic(bpm: 124, confidence: 0.9, loudness: -12, quietSeconds: 0),
                             outgoingDuration: 240, incomingDuration: 240,
                             settings: settings, energyConstrained: false)
        check(nearTempo.kind == .smart)

        let lowConfidence = plan(
            outgoing: outgoing,
            incoming: synthetic(bpm: 120, confidence: 0.2, loudness: -12, quietSeconds: 0),
            outgoingDuration: 240, incomingDuration: 240,
            settings: settings, energyConstrained: false)
        check(lowConfidence.kind == .fixed)

        let normalCutSettings = AutoMixSettingsStore.Values(
            enabled: true, mode: .smart, transitionBars: 8, earlyEndBars: 4,
            tempoMatch: true, maxTempoAdjustPercent: 5, skipQuietIntro: true,
            analyzeOnline: true, minConfidencePercent: 42,
            fallback: .normalCut, fadeCurve: .equalPower,
            prepareLeadSeconds: 90)
        let hardCut = plan(outgoing: nil, incoming: nil,
                           outgoingDuration: 240, incomingDuration: 240,
                           settings: normalCutSettings, energyConstrained: false)
        check(hardCut.kind == .hardCut)

        let constrained = plan(outgoing: outgoing, incoming: incoming,
                               outgoingDuration: 240, incomingDuration: 240,
                               settings: settings, energyConstrained: true)
        check(constrained.kind == .singleDeckFade)

        let equalPower = gains(fraction: 0.5, curve: .equalPower)
        check(abs(equalPower.incoming - equalPower.outgoing) < 0.001)
        let linear = gains(fraction: 0.25, curve: .linear)
        check(abs(linear.incoming - 0.25) < 0.001 && abs(linear.outgoing - 0.75) < 0.001)
        let smoothEnds = gains(fraction: 1, curve: .smooth)
        check(smoothEnds.incoming == 1 && smoothEnds.outgoing == 0)

        check(beatsPerBar(analysis: outgoing) == 4)
        check(abs(barSeconds(analysis: outgoing) - 2) < 0.01)
        check(barSeconds(analysis: nil) == 2)

        // Half-time matching: 120 vs 60 BPM folds to tempo 1
        // with zero residual and stays smart.
        let halfTime = plan(
            outgoing: outgoing,
            incoming: synthetic(bpm: 60, confidence: 0.9, loudness: -12, quietSeconds: 0),
            outgoingDuration: 240, incomingDuration: 240,
            settings: settings, energyConstrained: false)
        check(halfTime.kind == .smart)
        check(abs(halfTime.tempoMultiplier - 1) < 0.001)

        // Residual boundary: 120 vs 127.4 BPM needs 0.942,
        // cap applies 0.95, residual ~0.85% <= 2% stays
        // smart; 120 vs 130 needs 0.923, residual ~2.9%
        // degrades.
        let insideGate = plan(
            outgoing: outgoing,
            incoming: synthetic(bpm: 127.4, confidence: 0.9, loudness: -12, quietSeconds: 0),
            outgoingDuration: 240, incomingDuration: 240,
            settings: settings, energyConstrained: false)
        check(insideGate.kind == .smart)
        let outsideGate = plan(
            outgoing: outgoing,
            incoming: synthetic(bpm: 130, confidence: 0.9, loudness: -12, quietSeconds: 0),
            outgoingDuration: 240, incomingDuration: 240,
            settings: settings, energyConstrained: false)
        check(outsideGate.kind == .fixed)

        // No downbeats: the nominal entry stands (216) and
        // the plan still computes.
        let noDownbeats = AutoMixTrackAnalysis(
            bpm: outgoing.bpm, confidence: outgoing.confidence,
            beats: outgoing.beats, downbeats: [],
            regionStart: 0,
            normalizedEnergy: outgoing.normalizedEnergy,
            loudnessDecibels: outgoing.loudnessDecibels,
            lowFrequencyRatios: [], midFrequencyRatios: [], highFrequencyRatios: [],
            spectralNovelty: [], modelBeatActivations: [], modelDownbeatActivations: [],
            featureStatistics: BeatNetFeatureStatistics(values: []),
            finalAllZeroSegmentCount: 0, analyzedSegmentCount: 1)
        let nominalEntry = plan(
            outgoing: noDownbeats, incoming: incoming,
            outgoingDuration: 240, incomingDuration: 240,
            settings: settings, energyConstrained: false)
        check(abs(nominalEntry.entryMediaTime - 216) < 0.01)

        // earlyEndBars = 0: entry = 240 - 16 = 224.
        let noEarlyEndSettings = AutoMixSettingsStore.Values(
            enabled: true, mode: .smart, transitionBars: 8, earlyEndBars: 0,
            tempoMatch: true, maxTempoAdjustPercent: 5, skipQuietIntro: true,
            analyzeOnline: true, minConfidencePercent: 42,
            fallback: .fixedCrossfade, fadeCurve: .equalPower,
            prepareLeadSeconds: 90)
        let noEarlyEnd = plan(
            outgoing: outgoing, incoming: incoming,
            outgoingDuration: 240, incomingDuration: 240,
            settings: noEarlyEndSettings, energyConstrained: false)
        check(abs(noEarlyEnd.entryMediaTime - 224) < 0.01)

        // Short outgoing (20 s): overlap clamps to half the
        // track and the entry stays inside it.
        let shortTrack = plan(
            outgoing: outgoing, incoming: incoming,
            outgoingDuration: 20, incomingDuration: 240,
            settings: settings, energyConstrained: false)
        check(shortTrack.entryMediaTime >= 0 && shortTrack.entryMediaTime <= 18)
        check(shortTrack.overlapSeconds <= 10.01)

        return (passed, total)
    }
}
