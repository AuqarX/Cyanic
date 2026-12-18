// SPDX-License-Identifier: GPL-3.0-only
// Ported from Coda 0.1.7 (commit 1e8deb6), Sources/Coda/Core/Player/AutoMix/AutoMixTransitionPlanner.swift
// Adapted for Cyanic's CodaChain playback chain: playbackKey identity,
// CodaChainEngine facade decks, Cyanic settings keys, build-145 parity
// additions (see AutoMix017ParityNotes in the integration report).
import Foundation

enum AutoMixTransitionKind: String, Sendable {
    case smart
    case fixed
    case fallback
}

struct AutoMixTransitionPlan: Equatable, Sendable {
    let kind: AutoMixTransitionKind
    let outgoingStartTime: TimeInterval
    let duration: TimeInterval
    let incomingStartTime: TimeInterval
    let outgoingEndPlaybackRate: Double
    let incomingStartPlaybackRate: Double
    let fadeCurve: AutoMixFadeCurve
    let confidence: Double?
}

enum AutoMixTransitionPlanner {
    private struct TempoRates {
        let alignedIncomingBPM: Double
        let outgoingEnd: Double
        let incomingStart: Double
    }

    static func makePlan(
        configuration: AutoMix017Configuration,
        outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval,
        analysis: AutoMix017PairAnalysis?
    ) -> AutoMixTransitionPlan? {
        let outgoingDuration =
            max(outgoingDuration, 0)
        let incomingDuration =
            max(incomingDuration, 0)
        guard outgoingDuration > 1,
              incomingDuration > 1 else {
            return nil
        }

        if configuration.mode == .fixed {
            return fixedPlan(
                kind: .fixed,
                duration:
                    configuration.fixedDuration,
                outgoingDuration:
                    outgoingDuration,
                incomingDuration:
                    incomingDuration,
                fadeCurve:
                    configuration.fadeCurve
            )
        }

        if let analysis,
           let smartPlan = smartPlan(
               configuration: configuration,
               outgoingDuration:
                   outgoingDuration,
               incomingDuration:
                   incomingDuration,
               analysis: analysis
           ) {
            // Item ⑦: the review runs *after* the settings
            // adjustments (tail cut, bar count, force overrides —
            // all folded into `configuration` by
            // `plannerReady`), so the aim the scorer chose and
            // the geometry the review judges are the same numbers.
            // A plan the review rejects degrades to the fallback
            // below with its reason journalled, never silently.
            if let rejection = review(
                plan: smartPlan,
                configuration: configuration,
                outgoingDuration: outgoingDuration,
                incomingDuration: incomingDuration,
                analysis: analysis) {
                PlaybackJournal.note(
                    "automix017 plan review rejected: \(rejection)")
            } else {
                return standDownIfClashing(
                    plan: smartPlan, analysis: analysis)
            }
        }

        switch configuration.fallbackBehavior {
        case .crossfade:
            return fixedPlan(
                kind: .fallback,
                duration:
                    configuration.fixedDuration,
                outgoingDuration:
                    outgoingDuration,
                incomingDuration:
                    incomingDuration,
                fadeCurve:
                    configuration.fadeCurve,
                outgoingEndOffset:
                    estimatedTailCutDuration(
                        bars:
                            configuration.tailCutBars
                    )
            )
        case .shortCrossfade:
            return fixedPlan(
                kind: .fallback,
                duration: 3,
                outgoingDuration:
                    outgoingDuration,
                incomingDuration:
                    incomingDuration,
                fadeCurve:
                    configuration.fadeCurve,
                outgoingEndOffset:
                    estimatedTailCutDuration(
                        bars:
                            configuration.tailCutBars
                    )
            )
        case .normal:
            return nil
        }
    }

    private static func smartPlan(
        configuration: AutoMix017Configuration,
        outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval,
        analysis: AutoMix017PairAnalysis
    ) -> AutoMixTransitionPlan? {
        let confidence = min(
            analysis.outgoing.confidence,
            analysis.incoming.confidence
        )
        guard confidence
                >= configuration
                    .minimumAnalysisConfidence,
              analysis.outgoing.bpm.isFinite,
              analysis.incoming.bpm.isFinite,
              analysis.outgoing.bpm > 0,
              analysis.incoming.bpm > 0,
              !analysis.outgoing.beats.isEmpty,
              !analysis.incoming.beats.isEmpty else {
            return nil
        }

        let tempoRates = tempoRates(
            outgoingBPM:
                analysis.outgoing.bpm,
            incomingBPM:
                analysis.incoming.bpm,
            configuration: configuration
        )
        let outgoingSecondsPerBeat =
            60 / analysis.outgoing.bpm
        let incomingSecondsPerBeat =
            60
                / tempoRates
                    .alignedIncomingBPM
        let secondsPerBar =
            outgoingSecondsPerBeat * 4
        let desiredOutgoingEnd = min(
            max(
                outgoingDuration
                    - Double(
                        configuration.tailCutBars
                    ) * secondsPerBar,
                1
            ),
            outgoingDuration
        )
        let requestedDuration =
            Double(
                configuration.transitionBars * 4
            )
                * (
                    outgoingSecondsPerBeat
                        + incomingSecondsPerBeat
                ) / 2
        let averageOutgoingRate =
            (
                1
                    + tempoRates.outgoingEnd
            ) / 2
        let averageIncomingRate =
            (
                tempoRates.incomingStart
                    + 1
            ) / 2
        let maximumDuration = min(
            max(
                (desiredOutgoingEnd - 0.5)
                    / max(
                        averageOutgoingRate,
                        0.01
                    ),
                0
            ),
            max(
                (incomingDuration - 0.5)
                    / max(
                        averageIncomingRate,
                        0.01
                    ),
                0
            ),
            32
        )
        let transitionDuration = min(
            max(requestedDuration, 3),
            maximumDuration
        )
        guard transitionDuration >= 1 else {
            return nil
        }

        guard let candidate =
                AutoMixTransitionScorer
                    .bestCandidate(
                        outgoing:
                            analysis.outgoing,
                        incoming:
                            analysis.incoming,
                        outgoingDuration:
                            outgoingDuration,
                        incomingDuration:
                            incomingDuration,
                        desiredOutgoingEnd:
                            desiredOutgoingEnd,
                        transitionDuration:
                            transitionDuration,
                        outgoingEndRate:
                            tempoRates.outgoingEnd,
                        incomingStartRate:
                            tempoRates.incomingStart,
                        skipsQuietOpening:
                            configuration
                                .skipsQuietOpening
                    ) else {
            return nil
        }

        return AutoMixTransitionPlan(
            kind: .smart,
            outgoingStartTime:
                candidate.outgoingStartTime,
            duration: transitionDuration,
            incomingStartTime:
                candidate.incomingStartTime,
            outgoingEndPlaybackRate:
                tempoRates.outgoingEnd,
            incomingStartPlaybackRate:
                tempoRates.incomingStart,
            fadeCurve:
                configuration.fadeCurve,
            confidence: confidence
        )
    }

    private static func tempoRates(
        outgoingBPM: Double,
        incomingBPM: Double,
        configuration: AutoMix017Configuration
    ) -> TempoRates {
        let alignedIncomingBPM = [
            incomingBPM / 2,
            incomingBPM,
            incomingBPM * 2,
        ].min {
            abs($0 - outgoingBPM)
                < abs($1 - outgoingBPM)
        } ?? incomingBPM
        guard configuration.tempoMatchingEnabled else {
            return TempoRates(
                alignedIncomingBPM:
                    alignedIncomingBPM,
                outgoingEnd: 1,
                incomingStart: 1
            )
        }

        let incomingStartRate =
            outgoingBPM / alignedIncomingBPM
        let adjustmentPercent =
            abs(incomingStartRate - 1) * 100
        guard adjustmentPercent
                <= configuration
                    .maximumTempoAdjustmentPercent else {
            return TempoRates(
                alignedIncomingBPM:
                    alignedIncomingBPM,
                outgoingEnd: 1,
                incomingStart: 1
            )
        }

        return TempoRates(
            alignedIncomingBPM:
                alignedIncomingBPM,
            outgoingEnd:
                min(
                    max(
                        alignedIncomingBPM
                            / outgoingBPM,
                        0.92
                    ),
                    1.08
                ),
            incomingStart:
                min(
                    max(
                        incomingStartRate,
                        0.92
                    ),
                    1.08
                )
        )
    }

    private static func fixedPlan(
        kind: AutoMixTransitionKind,
        duration requestedDuration:
            TimeInterval,
        outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval,
        fadeCurve: AutoMixFadeCurve,
        outgoingEndOffset:
            TimeInterval = 0
    ) -> AutoMixTransitionPlan? {
        let outgoingEndTime = min(
            max(
                outgoingDuration
                    - max(
                        outgoingEndOffset,
                        0
                    ),
                1
            ),
            outgoingDuration
        )
        let duration = min(
            max(requestedDuration, 1),
            outgoingEndTime,
            max(incomingDuration - 1, 1)
        )
        guard duration >= 1 else {
            return nil
        }
        return AutoMixTransitionPlan(
            kind: kind,
            outgoingStartTime:
                max(
                    outgoingEndTime - duration,
                    0
                ),
            duration: duration,
            incomingStartTime: 0,
            outgoingEndPlaybackRate: 1,
            incomingStartPlaybackRate: 1,
            fadeCurve: fadeCurve,
            confidence: nil
        )
    }

    /// Post-adjustment plan review (item ⑦). Returns a rejection
    /// reason, or nil when the plan is geometrically sound:
    /// the overlap must land inside both tracks under the
    /// plan's own tempo rates, respect the tail-cut end the
    /// scorer aimed at, and carry the confidence the settings
    /// demand.
    private static func review(
        plan: AutoMixTransitionPlan,
        configuration: AutoMix017Configuration,
        outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval,
        analysis: AutoMix017PairAnalysis
    ) -> String? {
        guard plan.duration >= 1 else { return "duration<1s" }
        guard plan.outgoingStartTime >= 0,
              plan.incomingStartTime >= 0 else { return "negative start" }
        let outgoingContent = AutoMixTempoEnvelope.contentDuration(
            wallClockDuration: plan.duration,
            startRate: 1, endRate: plan.outgoingEndPlaybackRate)
        let incomingContent = AutoMixTempoEnvelope.contentDuration(
            wallClockDuration: plan.duration,
            startRate: plan.incomingStartPlaybackRate, endRate: 1)
        if plan.outgoingStartTime + outgoingContent > outgoingDuration + 0.05 {
            return "outgoing overrun"
        }
        if plan.incomingStartTime + incomingContent > incomingDuration + 0.05 {
            return "incoming overrun"
        }
        let secondsPerBar = 240 / max(analysis.outgoing.bpm, 1)
        let desiredEnd = outgoingDuration
            - Double(configuration.tailCutBars) * secondsPerBar
        if plan.outgoingStartTime + outgoingContent > desiredEnd + secondsPerBar {
            return "aim missed tail-cut end by >1 bar"
        }
        if let confidence = plan.confidence,
           confidence < configuration.minimumAnalysisConfidence {
            return "confidence below threshold"
        }
        return nil
    }

    /// Intent stand-down (item ①'s intent equivalent): when both
    /// sides of the seam are at full energy — a loud outgoing
    /// tail meeting a loud incoming head — a long overlap stacks
    /// two climaxes. The shipped intent layer stood down to a
    /// shorter, restrained blend; here the overlap is halved
    /// (floor 3 s) and the incoming entry stays on its planned
    /// phrase point.
    private static func standDownIfClashing(
        plan: AutoMixTransitionPlan,
        analysis: AutoMix017PairAnalysis
    ) -> AutoMixTransitionPlan {
        let outTail = AutoMixTransitionSignalMetrics.meanEnergy(
            from: plan.outgoingStartTime,
            duration: plan.duration,
            analysis: analysis.outgoing)
        let inHead = AutoMixTransitionSignalMetrics.meanEnergy(
            from: plan.incomingStartTime,
            duration: plan.duration,
            analysis: analysis.incoming)
        guard outTail > 0.75, inHead > 0.75, plan.duration > 3 else {
            return plan
        }
        PlaybackJournal.note(
            "automix017 stand-down: seam energy clash, overlap halved")
        return AutoMixTransitionPlan(
            kind: plan.kind,
            outgoingStartTime: plan.outgoingStartTime + plan.duration / 2,
            duration: max(plan.duration / 2, 3),
            incomingStartTime: plan.incomingStartTime,
            outgoingEndPlaybackRate: plan.outgoingEndPlaybackRate,
            incomingStartPlaybackRate: plan.incomingStartPlaybackRate,
            fadeCurve: plan.fadeCurve,
            confidence: plan.confidence)
    }

    private static func estimatedTailCutDuration(
        bars: Int
    ) -> TimeInterval {
        Double(max(bars, 0))
            * 4
            * 0.5
    }
}
