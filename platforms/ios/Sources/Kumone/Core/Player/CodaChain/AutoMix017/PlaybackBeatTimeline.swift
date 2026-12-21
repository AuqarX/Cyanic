// Ported verbatim from MeloX/Core/Playback/Analysis/PlaybackBeatTimeline.swift
// (GPL-3.0-only; see ThirdPartyNotices/MeloX.md). BeatNet model attribution:
// BeatNet-NOTICE.md at Sources/Kumone root; model notice in BeatNet/NOTICE.txt.
import Foundation

nonisolated struct PlaybackBeatTimeline:
    Equatable,
    Sendable
{
    private static let framesPerSecond = 50.0
    private static let modelFrameCount =
        BeatNet017FeatureExtractor.frameCount
    static let modelVignetteTriggerThreshold =
        0.40
    static let onsetVignetteTriggerThreshold =
        0.40
    static let downbeatVignetteAccentThreshold =
        0.60
    static let vignetteModelTolerance =
        0.020
    static let vignetteMinimumRetriggerInterval =
        0.220
    private static let vignetteAttackDuration =
        0.055
    private static let regularVignetteStrength:
        Float = 0.88
    private static let accentedVignetteStrength:
        Float = 1

    let bpm: Double
    let confidence: Double

    private let regionStart: TimeInterval
    private let vignetteTriggerActivations:
        [Float]

    init?(analysis: AutoMix017TrackAnalysis) {
        guard analysis.bpm.isFinite,
              analysis.bpm > 0,
              !analysis.normalizedEnergy.isEmpty else {
            return nil
        }

        bpm = analysis.bpm
        confidence = min(
            max(analysis.confidence, 0),
            1
        )
        regionStart = analysis.regionStart
        let beatActivations =
            analysis.modelBeatActivations
        let downbeatActivations =
            analysis.modelDownbeatActivations
        let onsetActivations =
            Self.onsetActivations(
                from: analysis.normalizedEnergy
            )
        var triggers =
            PlaybackVignetteTriggerDecoder
                .activations(
                beats: beatActivations,
                downbeats:
                    downbeatActivations,
                onsets: onsetActivations,
                configuration:
                    .init(
                        framesPerSecond:
                            Self.framesPerSecond,
                        modelThreshold:
                            Self
                                .modelVignetteTriggerThreshold,
                        onsetThreshold:
                            Self
                                .onsetVignetteTriggerThreshold,
                        modelTolerance:
                            Self
                                .vignetteModelTolerance,
                        minimumRetriggerInterval:
                            Self
                                .vignetteMinimumRetriggerInterval,
                        downbeatAccentThreshold:
                            Self
                                .downbeatVignetteAccentThreshold,
                        regularStrength:
                            Self
                                .regularVignetteStrength,
                        accentedStrength:
                            Self
                                .accentedVignetteStrength
                    )
                )
        // fix222 item 11: seam analyses leave the middle
        // undecoded, so the onset-based decoder finds no
        // pulses there. The analysis carries a tempo grid
        // across the gap; overlay its beats as estimated
        // triggers so the vignette keeps pulsing (phase
        // may drift on tempo-moving tracks, which the
        // head/tail disagreement fallback re-analyzes in
        // full).
        if !analysis.analyzedRanges.isEmpty {
            let downbeatSet = Set(analysis.downbeats)
            for beat in analysis.beats where !analysis.covers(beat) {
                let frame = Int(
                    ((beat - regionStart) * Self.framesPerSecond)
                        .rounded())
                guard triggers.indices.contains(frame),
                      triggers[frame] == 0 else { continue }
                triggers[frame] = downbeatSet.contains(beat)
                    ? Self.accentedVignetteStrength
                    : Self.regularVignetteStrength
            }
        }
        vignetteTriggerActivations = triggers
    }

    func vignettePulse(
        at playbackTime: TimeInterval
    ) -> Double {
        guard playbackTime.isFinite else {
            return 0
        }
        return vignetteActivationPulse(
            triggers:
                vignetteTriggerActivations,
            at: playbackTime,
            duration: 0.32,
            exponent: 1.55
        )
    }

    private func vignetteActivationPulse(
        triggers: [Float],
        at playbackTime: TimeInterval,
        duration: TimeInterval,
        exponent: Double
    ) -> Double {
        let relativeTime =
            playbackTime - regionStart
        guard relativeTime >= 0,
              duration > 0,
              !triggers.isEmpty else {
            return 0
        }

        let exactFrame =
            relativeTime
                * Self.framesPerSecond
        let currentFrame = Int(
            floor(exactFrame)
        )
        let subframeAge =
            (
                exactFrame
                    - Double(currentFrame)
            ) / Self.framesPerSecond
        let lookbackFrames = max(
            Int(
                ceil(
                    duration
                        * Self.framesPerSecond
                )
            ),
            1
        )
        var strongest = 0.0
        for offset in 0...lookbackFrames {
            let frame = currentFrame - offset
            guard triggers.indices.contains(
                frame
            ) else {
                continue
            }
            let age =
                subframeAge
                    + Double(offset)
                        / Self.framesPerSecond
            guard age <= duration else {
                continue
            }
            let envelope: Double
            if age
                < Self.vignetteAttackDuration {
                let progress = min(
                    max(
                        age
                            / Self
                                .vignetteAttackDuration,
                        0
                    ),
                    1
                )
                envelope =
                    progress
                        * progress
                        * (3 - 2 * progress)
            } else {
                let decayDuration = max(
                    duration
                        - Self
                            .vignetteAttackDuration,
                    0.01
                )
                let decayProgress =
                    (
                        age
                            - Self
                                .vignetteAttackDuration
                    ) / decayDuration
                envelope = pow(
                    max(1 - decayProgress, 0),
                    exponent
                )
            }
            let response = min(
                max(
                    Double(triggers[frame]),
                    0
                ),
                1
            )
            strongest = max(
                strongest,
                response * envelope
            )
        }
        return min(strongest, 1)
    }

    private static func onsetActivations(
        from energy: [Float]
    ) -> [Float] {
        guard energy.count >= 2 else {
            return Array(
                repeating: 0,
                count: energy.count
            )
        }

        var rawOnsets = Array(
            repeating: Float.zero,
            count: energy.count
        )
        for index in 1..<energy.count {
            let segmentStart =
                (index / Self.modelFrameCount)
                    * Self.modelFrameCount
            guard index > segmentStart else {
                continue
            }
            let lowerBound = max(
                index - 10,
                segmentStart
            )
            let baselineSlice =
                energy[lowerBound..<index]
            let baseline =
                baselineSlice.reduce(0, +)
                    / Float(
                        max(
                            baselineSlice.count,
                            1
                        )
                    )
            let current = energy[index]
            let previous = energy[index - 1]
            let slope = max(
                current - previous,
                0
            )
            let contrast = max(
                current - baseline,
                0
            )
            rawOnsets[index] = sqrt(
                slope * contrast
            )
        }

        guard let maximum = rawOnsets.max(),
              maximum > 0 else {
            return rawOnsets
        }
        let sortedOnsets = rawOnsets.sorted()
        let peakIndex = min(
            Int(
                Double(sortedOnsets.count - 1)
                    * 0.985
            ),
            sortedOnsets.count - 1
        )
        let scale = max(
            sortedOnsets[peakIndex],
            maximum * 0.12,
            Float.leastNonzeroMagnitude
        )

        return rawOnsets.map { value in
            let linear = min(
                max(value / scale, 0),
                1
            )
            return linear * linear * (3 - 2 * linear)
        }
    }
}
