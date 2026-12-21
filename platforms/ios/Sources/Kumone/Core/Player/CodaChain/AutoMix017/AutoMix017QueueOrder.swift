// SPDX-License-Identifier: GPL-3.0-only
// Build-145 parity addition for the Coda 0.1.7 AutoMix port:
// smart queue order (item ⑨).
//
// Coda 0.1.7's AutoMix directory has no queue-order layer; the
// build-145 chain re-picked the next track by transition
// compatibility (`QueueOrderSelector`/`QueueOrderScoring`). This
// is that behaviour re-aimed at 0.1.7's analysis type: candidates
// are scored against the outgoing track on octave-folded tempo
// distance, spectral-profile distance, energy continuity and
// post-trim loudness delta; the best candidate wins, with an
// aging term so a candidate that keeps losing eventually plays.
// Candidates without an analysis are not scored (the coordinator
// warms analyses from the disk cache / analyzer first) — an
// unscored candidate keeps its listed place rather than being
// promoted on no evidence.

import Foundation

enum AutoMix017QueueOrder {

    struct Candidate: Sendable {
        let trackKey: String
        let analysis: AutoMix017TrackAnalysis?
        /// Rounds this candidate has been passed over (aging).
        var lostRounds = 0
    }

    struct ScoredCandidate: Sendable {
        let trackKey: String
        /// Lower is better.
        let cost: Double
        let tempoCost: Double
        let spectralCost: Double
        let energyCost: Double
        let loudnessCost: Double
    }

    struct Config: Sendable, Equatable {
        var tempoWeight = 1.0
        var spectralWeight = 0.6
        var energyWeight = 0.4
        var loudnessWeight = 0.3
        /// Cost subtracted per lost round, so no candidate is
        /// starved forever by a marginally better rival.
        var agingPerRound = 0.05

        static let standard = Config()
    }

    /// Scores every candidate that has an analysis, best first.
    /// Candidates without one are omitted.
    static func score(outgoing: AutoMix017TrackAnalysis,
                      candidates: [Candidate],
                      config: Config = .standard) -> [ScoredCandidate] {
        let outgoingTrim = AutoMix017Loudness.trimDB(for: outgoing)
        let outgoingLoudness = AutoMix017Loudness.integratedLoudnessDB(outgoing)
        let outgoingProfile = meanProfile(outgoing)
        let outgoingTailEnergy = tailEnergy(outgoing)

        var scored: [ScoredCandidate] = []
        for candidate in candidates {
            guard let analysis = candidate.analysis else { continue }
            let tempo = tempoCost(outgoingBPM: outgoing.bpm, incomingBPM: analysis.bpm)
            let spectral = spectralCost(outgoingProfile, meanProfile(analysis))
            let energy = abs(Double(headEnergy(analysis) - outgoingTailEnergy))
            var loudness = 0.0
            if let outgoingLoudness,
               let incomingLoudness = AutoMix017Loudness.integratedLoudnessDB(analysis) {
                let delta = abs((outgoingLoudness + outgoingTrim)
                    - (incomingLoudness + AutoMix017Loudness.trimDB(for: analysis)))
                loudness = min(delta / 6, 1)
            }
            let aging = config.agingPerRound * Double(candidate.lostRounds)
            let cost = max(0,
                config.tempoWeight * tempo
                + config.spectralWeight * spectral
                + config.energyWeight * energy
                + config.loudnessWeight * loudness
                - aging)
            scored.append(ScoredCandidate(
                trackKey: candidate.trackKey, cost: cost,
                tempoCost: tempo, spectralCost: spectral,
                energyCost: energy, loudnessCost: loudness))
        }
        return scored.sorted { $0.cost < $1.cost }
    }

    /// The winning candidate key, or nil when nothing could be
    /// scored (the listed next track plays, item ⑨'s off state).
    static func pick(outgoing: AutoMix017TrackAnalysis,
                     candidates: [Candidate],
                     config: Config = .standard) -> ScoredCandidate? {
        score(outgoing: outgoing, candidates: candidates, config: config).first
    }

    // MARK: - Cost terms

    /// Octave-folded tempo distance: 0 at equal (or double/half)
    /// tempo, approaching 1 as the ratio leaves the ±8 % bend
    /// window the planner can actually correct.
    static func tempoCost(outgoingBPM: Double, incomingBPM: Double) -> Double {
        guard outgoingBPM > 0, incomingBPM > 0 else { return 1 }
        let folded = [incomingBPM / 2, incomingBPM, incomingBPM * 2]
            .map { abs(log2($0 / outgoingBPM)) }
            .min() ?? 1
        // log2(1.08) ≈ 0.111 is the bendable edge.
        return min(folded / 0.111, 1) * 0.7 + min(folded, 0.5) * 0.6
    }

    private static func meanProfile(_ analysis: AutoMix017TrackAnalysis)
        -> (low: Double, mid: Double, high: Double) {
        // fix222 item 11: seam analyses interpolate the
        // unanalyzed middle; the spectral mean must read
        // decoded frames only, or the interpolation drags
        // every candidate's profile toward its edge
        // values. Empty ranges mean full coverage.
        let frameRanges: [Range<Int>]
        if analysis.analyzedRanges.isEmpty {
            frameRanges = [0..<analysis.lowFrequencyRatios.count]
        } else {
            frameRanges = analysis.analyzedRanges.compactMap { range in
                let lower = max(
                    Int(((range.start - analysis.regionStart) * 50).rounded()), 0)
                let upper = min(
                    Int(((range.end - analysis.regionStart) * 50).rounded()),
                    analysis.lowFrequencyRatios.count)
                return upper > lower ? lower..<upper : nil
            }
        }
        func mean(_ values: [Float]) -> Double {
            var sum = 0.0
            var count = 0
            for range in frameRanges {
                for index in range where values.indices.contains(index) {
                    sum += Double(values[index])
                    count += 1
                }
            }
            guard count > 0 else { return 0 }
            return sum / Double(count)
        }
        return (mean(analysis.lowFrequencyRatios),
                mean(analysis.midFrequencyRatios),
                mean(analysis.highFrequencyRatios))
    }

    private static func spectralCost(_ a: (low: Double, mid: Double, high: Double),
                                     _ b: (low: Double, mid: Double, high: Double)) -> Double {
        let d = sqrt(pow(a.low - b.low, 2) + pow(a.mid - b.mid, 2) + pow(a.high - b.high, 2))
        return min(d / 0.5, 1)
    }

    private static func headEnergy(_ analysis: AutoMix017TrackAnalysis) -> Float {
        // First 10 s of normalized energy (50 fps frames).
        let frames = analysis.normalizedEnergy.prefix(500)
        guard !frames.isEmpty else { return 0 }
        return frames.reduce(0, +) / Float(frames.count)
    }

    private static func tailEnergy(_ analysis: AutoMix017TrackAnalysis) -> Float {
        let frames = analysis.normalizedEnergy.suffix(500)
        guard !frames.isEmpty else { return 0 }
        return frames.reduce(0, +) / Float(frames.count)
    }
}
