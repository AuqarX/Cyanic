// SPDX-License-Identifier: GPL-3.0-only
// Ported from Coda 0.1.7 (commit 1e8deb6), Sources/Coda/Core/Player/AutoMix/BeatNetFeatureExtractor.swift
// Adapted for Cyanic's CodaChain playback chain: playbackKey identity,
// CodaChainEngine facade decks, Cyanic settings keys, build-145 parity
// additions (see AutoMix017ParityNotes in the integration report).
import Accelerate
import Foundation

nonisolated struct BeatNet017Features: Sendable {
    let values: [Float]
    let normalizedEnergy: [Float]
    let loudnessDecibels: [Float]
    let lowFrequencyRatios: [Float]
    let midFrequencyRatios: [Float]
    let highFrequencyRatios: [Float]
    let spectralNovelty: [Float]
}

nonisolated enum BeatNet017FeatureExtractorError: Error {
    case unableToCreateFFT
}

nonisolated final class BeatNet017FeatureExtractor {
    static let sampleRate = 22_050
    static let frameCount = 1_600
    static let featureCount = 272
    static let windowDuration: TimeInterval = 32

    private static let frameSize = 1_411
    private static let hopSize = 441
    private static let fftSize = 2_048
    private static let fftBinCount = fftSize / 2
    private static let bandCount = featureCount / 2

    private struct WeightedBin {
        let index: Int
        let weight: Float
    }

    /// One filter as a run of consecutive bins and their weights in
    /// `filterWeights`, so each band is a single dot product.
    private struct FilterSpan {
        let bin: Int
        let weight: Int
        let count: Int
    }

    private let fftSetup: FFTSetup
    private let window: [Float]
    private let filterSpans: [FilterSpan]
    private let filterWeights: [Float]
    /// Bands below 250 Hz, then up to 4 kHz; the rest are high. The centres
    /// rise with the band index, so each group is a run of bands.
    private let filterGroups: (low: Int, mid: Int)

    init() throws {
        let log2Size = vDSP_Length(log2(Float(Self.fftSize)))
        guard let fftSetup = vDSP_create_fftsetup(
            log2Size,
            FFTRadix(kFFTRadix2)
        ) else {
            throw BeatNet017FeatureExtractorError.unableToCreateFFT
        }
        self.fftSetup = fftSetup
        window = vDSP.window(
            ofType: Float.self,
            usingSequence: .hanningDenormalized,
            count: Self.frameSize,
            isHalfWindow: false
        )
        let filterBank = Self.makeFilters()
        var spans: [FilterSpan] = []
        var weights: [Float] = []
        for filter in filterBank.filters {
            // Each filter covers consecutive bins (`makeFilters`).
            for (offset, bin) in filter.enumerated() where offset > 0 {
                precondition(bin.index == filter[offset - 1].index + 1)
            }
            spans.append(FilterSpan(bin: filter.first?.index ?? 0, weight: weights.count, count: filter.count))
            weights += filter.map(\.weight)
        }
        filterSpans = spans
        filterWeights = weights
        let centers = filterBank.centerFrequencies
        precondition(zip(centers, centers.dropFirst()).allSatisfy { $0 < $1 })
        let low = centers.filter { $0 < 250 }.count
        filterGroups = (low, centers.filter { $0 >= 250 && $0 < 4_000 }.count)
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    /// Per-frame working state shared by the batch and
    /// streaming extraction paths (fix222 item 13).
    private final class FrameState {
        var featureValues = [Float](
            repeating: 0,
            count: BeatNet017FeatureExtractor.frameCount
                * BeatNet017FeatureExtractor.featureCount
        )
        var rawEnergy = [Float](
            repeating: 0,
            count: BeatNet017FeatureExtractor.frameCount
        )
        var lowFrequencyRatios = [Float](
            repeating: 0,
            count: BeatNet017FeatureExtractor.frameCount
        )
        var midFrequencyRatios = [Float](
            repeating: 0,
            count: BeatNet017FeatureExtractor.frameCount
        )
        var highFrequencyRatios = [Float](
            repeating: 0,
            count: BeatNet017FeatureExtractor.frameCount
        )
        var rawSpectralFlux = [Float](
            repeating: 0,
            count: BeatNet017FeatureExtractor.frameCount
        )
        var previousBands = [Float](
            repeating: 0,
            count: BeatNet017FeatureExtractor.bandCount
        )
        var fftInput = [Float](
            repeating: 0,
            count: BeatNet017FeatureExtractor.fftSize
        )
        var real = [Float](
            repeating: 0,
            count: BeatNet017FeatureExtractor.fftBinCount
        )
        var imaginary = [Float](
            repeating: 0,
            count: BeatNet017FeatureExtractor.fftBinCount
        )
        var magnitudes = [Float](
            repeating: 0,
            count: BeatNet017FeatureExtractor.fftBinCount
        )
        var bandMagnitudes = [Float](
            repeating: 0,
            count: BeatNet017FeatureExtractor.bandCount
        )
        var bandDeltas = [Float](
            repeating: 0,
            count: BeatNet017FeatureExtractor.bandCount
        )
    }

    /// Streaming feature extraction (fix222 item 13):
    /// samples arrive in decode-sized chunks and each
    /// 50 fps frame is computed as soon as its
    /// 1411-sample window is covered, so PCM residency
    /// stays at one chunk plus one frame window instead
    /// of a whole 32 s window (705 600 floats, doubled
    /// by the old batch path's padding copy). Frame math
    /// is identical to the batch path: samples outside
    /// the received range read as silence, input past
    /// the window length is ignored, and `finish()`
    /// zero-pads the tail exactly like the batch
    /// padding did.
    final class StreamingSession {
        private let extractor: BeatNet017FeatureExtractor
        private var pending: [Float] = []
        private var pendingStart = 0
        private var received = 0
        private var nextFrame = 0
        private var state = FrameState()

        init(extractor: BeatNet017FeatureExtractor) {
            self.extractor = extractor
        }

        func append(_ chunk: [Float]) {
            append(chunk[...])
        }

        func append(_ buffer: UnsafeBufferPointer<Float>) {
            let required =
                BeatNet017FeatureExtractor.sampleRate
                * Int(BeatNet017FeatureExtractor.windowDuration)
            guard received < required, !buffer.isEmpty else { return }
            let accepted = min(buffer.count, required - received)
            pending.append(contentsOf: buffer.prefix(accepted))
            received += accepted
            emitReadyFrames(final: false)
        }

        func append(_ chunk: ArraySlice<Float>) {
            let required =
                BeatNet017FeatureExtractor.sampleRate
                * Int(BeatNet017FeatureExtractor.windowDuration)
            guard received < required, !chunk.isEmpty else { return }
            let accepted = min(chunk.count, required - received)
            pending.append(contentsOf: chunk.prefix(accepted))
            received += accepted
            emitReadyFrames(final: false)
        }

        func finish() -> BeatNet017Features {
            emitReadyFrames(final: true)
            return extractor.makeFeatures(state: state)
        }

        private func emitReadyFrames(final: Bool) {
            while nextFrame < BeatNet017FeatureExtractor.frameCount {
                let frameStart =
                    nextFrame * BeatNet017FeatureExtractor.hopSize
                    - BeatNet017FeatureExtractor.frameSize / 2
                let frameEnd =
                    frameStart + BeatNet017FeatureExtractor.frameSize
                guard final || received >= frameEnd else { break }
                extractor.processFrame(
                    nextFrame, samples: pending,
                    sampleBase: pendingStart, state: state)
                nextFrame += 1
                // Drop samples no future frame can read.
                let nextStart =
                    nextFrame * BeatNet017FeatureExtractor.hopSize
                    - BeatNet017FeatureExtractor.frameSize / 2
                let drop = min(
                    max(nextStart - pendingStart, 0), pending.count)
                if drop > 0 {
                    pending.removeFirst(drop)
                    pendingStart += drop
                }
            }
        }
    }

    func makeStreamingSession() -> StreamingSession {
        StreamingSession(extractor: self)
    }

    func extract(from inputSamples: [Float]) -> BeatNet017Features {
        let session = StreamingSession(extractor: self)
        session.append(inputSamples)
        return session.finish()
    }

    private func makeFeatures(state: FrameState) -> BeatNet017Features {
        let normalizedEnergy =
            Self.normalizeEnergy(state.rawEnergy)
        return BeatNet017Features(
            values: state.featureValues,
            normalizedEnergy: normalizedEnergy,
            loudnessDecibels:
                state.rawEnergy.map(Self.decibels),
            lowFrequencyRatios:
                state.lowFrequencyRatios,
            midFrequencyRatios:
                state.midFrequencyRatios,
            highFrequencyRatios:
                state.highFrequencyRatios,
            spectralNovelty:
                Self.makeSpectralNovelty(
                    spectralFlux:
                        state.rawSpectralFlux,
                    normalizedEnergy:
                        normalizedEnergy
                )
        )
    }

    /// Computes one 50 fps frame. `samples` holds the
    /// received PCM starting at absolute sample index
    /// `sampleBase`; indices outside the received range
    /// read as silence, exactly like the batch path's
    /// zero padding.
    private func processFrame(
        _ frameIndex: Int,
        samples: [Float],
        sampleBase: Int,
        state: FrameState
    ) {
        let bandCount = Self.bandCount
        let bandLength = vDSP_Length(bandCount)
        let lowBands = filterGroups.low
        let midBands = filterGroups.mid
        let highBands = bandCount - lowBands - midBands
        let referenceSample = frameIndex * Self.hopSize
        let startSample =
            referenceSample - Self.frameSize / 2
        // The part of the frame that lies inside the samples; the rest
        // stays zero, as samples outside the window read as silence.
        let first = max(startSample, 0)
        let last = min(startSample + Self.frameSize, sampleBase + samples.count)
        var energy: Float = 0
        state.fftInput.withUnsafeMutableBufferPointer { input in
            vDSP_vclr(input.baseAddress!, 1, vDSP_Length(input.count))
            guard last > first else { return }
            let count = vDSP_Length(last - first)
            samples.withUnsafeBufferPointer { source in
                window.withUnsafeBufferPointer { window in
                    vDSP_vmul(source.baseAddress! + (first - sampleBase), 1,
                              window.baseAddress! + (first - startSample), 1,
                              input.baseAddress! + (first - startSample), 1, count)
                    vDSP_svesq(source.baseAddress! + (first - sampleBase), 1, &energy, count)
                }
            }
        }
        state.rawEnergy[frameIndex] =
            sqrt(energy / Float(Self.frameSize))

        transform(
            input: &state.fftInput,
            real: &state.real,
            imaginary: &state.imaginary,
            magnitudes: &state.magnitudes
        )

        let featureOffset =
            frameIndex * Self.featureCount
        var spectralFlux: Float = 0
        var lowMagnitude: Float = 0
        var midMagnitude: Float = 0
        var highMagnitude: Float = 0
        state.magnitudes.withUnsafeBufferPointer { magnitudes in
            filterWeights.withUnsafeBufferPointer { weights in
                state.bandMagnitudes.withUnsafeMutableBufferPointer { bands in
                    filterSpans.withUnsafeBufferPointer { spans in
                        for band in 0..<bandCount {
                            let span = spans[band]
                            var value: Float = 0
                            if span.count > 0 {
                                vDSP_dotpr(magnitudes.baseAddress! + span.bin, 1,
                                           weights.baseAddress! + span.weight, 1,
                                           &value, vDSP_Length(span.count))
                            }
                            bands[band] = value + 1
                        }
                    }
                }
            }
        }
        state.featureValues.withUnsafeMutableBufferPointer { features in
            state.bandMagnitudes.withUnsafeMutableBufferPointer { bands in
                state.bandDeltas.withUnsafeMutableBufferPointer { deltas in
                    state.previousBands.withUnsafeMutableBufferPointer { previous in
                        let logarithms = features.baseAddress! + featureOffset
                        let positive = logarithms + bandCount
                        var count = Int32(bandCount)
                        vvlog10f(logarithms, bands.baseAddress!, &count)
                        // max(log - previous, 0)
                        vDSP_vsub(previous.baseAddress!, 1, logarithms, 1,
                                  deltas.baseAddress!, 1, bandLength)
                        var zero: Float = 0
                        vDSP_vthres(deltas.baseAddress!, 1, &zero, positive, 1, bandLength)
                        vDSP_sve(positive, 1, &spectralFlux, bandLength)
                        previous.baseAddress!.update(from: logarithms, count: bandCount)
                        if lowBands > 0 {
                            vDSP_sve(logarithms, 1, &lowMagnitude, vDSP_Length(lowBands))
                        }
                        if midBands > 0 {
                            vDSP_sve(logarithms + lowBands, 1, &midMagnitude, vDSP_Length(midBands))
                        }
                        if highBands > 0 {
                            vDSP_sve(logarithms + lowBands + midBands, 1, &highMagnitude,
                                     vDSP_Length(highBands))
                        }
                    }
                }
            }
        }

        let lowAverage =
            lowMagnitude
                / Float(max(lowBands, 1))
        let midAverage =
            midMagnitude
                / Float(max(midBands, 1))
        let highAverage =
            highMagnitude
                / Float(max(highBands, 1))
        let spectralTotal = max(
            lowAverage + midAverage + highAverage,
            .leastNonzeroMagnitude
        )
        state.lowFrequencyRatios[frameIndex] =
            lowAverage / spectralTotal
        state.midFrequencyRatios[frameIndex] =
            midAverage / spectralTotal
        state.highFrequencyRatios[frameIndex] =
            highAverage / spectralTotal
        state.rawSpectralFlux[frameIndex] =
            frameIndex == 0
            ? 0
            : spectralFlux
    }

    private func transform(
        input: inout [Float],
        real: inout [Float],
        imaginary: inout [Float],
        magnitudes: inout [Float]
    ) {
        let log2Size = vDSP_Length(log2(Float(Self.fftSize)))
        input.withUnsafeMutableBufferPointer { inputBuffer in
            real.withUnsafeMutableBufferPointer { realBuffer in
                imaginary.withUnsafeMutableBufferPointer {
                    imaginaryBuffer in
                    guard let inputBase = inputBuffer.baseAddress,
                          let realBase = realBuffer.baseAddress,
                          let imaginaryBase =
                              imaginaryBuffer.baseAddress else {
                        return
                    }
                    var split = DSPSplitComplex(
                        realp: realBase,
                        imagp: imaginaryBase
                    )
                    inputBase.withMemoryRebound(
                        to: DSPComplex.self,
                        capacity: Self.fftBinCount
                    ) { complexInput in
                        vDSP_ctoz(
                            complexInput,
                            2,
                            &split,
                            1,
                            vDSP_Length(Self.fftBinCount)
                        )
                    }
                    vDSP_fft_zrip(
                        fftSetup,
                        &split,
                        1,
                        log2Size,
                        FFTDirection(FFT_FORWARD)
                    )
                    vDSP_zvabs(
                        &split,
                        1,
                        &magnitudes,
                        1,
                        vDSP_Length(Self.fftBinCount)
                    )
                }
            }
        }

        var scale: Float = 0.5
        vDSP_vsmul(
            magnitudes,
            1,
            &scale,
            &magnitudes,
            1,
            vDSP_Length(magnitudes.count)
        )
        magnitudes[0] = abs(real[0]) * scale
    }

    private static func makeFilters() -> (
        filters: [[WeightedBin]],
        centerFrequencies: [Double]
    ) {
        let originalBinCount = 705
        let originalFFTSize = originalBinCount * 2
        let originalBinSpacing =
            Double(sampleRate) / Double(originalFFTSize)
        let left = Int(
            floor(log2(30.0 / 440.0) * 24)
        )
        let right = Int(
            ceil(log2(17_000.0 / 440.0) * 24)
        )
        let centerFrequencies = (left..<right)
            .map { exponent in
                440 * pow(
                    2,
                    Double(exponent) / 24
                )
            }
            .filter { $0 >= 30 && $0 <= 17_000 }
        var originalBins: [Int] = []
        for frequency in centerFrequencies {
            let bin = min(
                max(
                    Int(
                        (frequency / originalBinSpacing)
                            .rounded()
                    ),
                    1
                ),
                originalBinCount - 1
            )
            if originalBins.last != bin {
                originalBins.append(bin)
            }
        }

        let fftBinSpacing =
            Double(sampleRate) / Double(fftSize)
        var filters: [[WeightedBin]] = []
        var filterCenterFrequencies: [Double] = []
        for index in 0..<(originalBins.count - 2) {
            let originalStart = originalBins[index]
            let originalCenter = originalBins[index + 1]
            let originalStop = originalBins[index + 2]
            let start = Int(
                (
                    Double(originalStart)
                        * originalBinSpacing
                        / fftBinSpacing
                ).rounded()
            )
            let center = Int(
                (
                    Double(originalCenter)
                        * originalBinSpacing
                        / fftBinSpacing
                ).rounded()
            )
            let stop = Int(
                (
                    Double(originalStop)
                        * originalBinSpacing
                        / fftBinSpacing
                ).rounded()
            )
            var weights: [WeightedBin] = []
            for bin in start..<stop where bin < fftBinCount {
                let value: Float
                if bin < center {
                    value = Float(bin - start)
                        / Float(max(center - start, 1))
                } else {
                    value = Float(stop - bin)
                        / Float(max(stop - center, 1))
                }
                if value > 0 {
                    weights.append(
                        WeightedBin(
                            index: bin,
                            weight: value
                        )
                    )
                }
            }
            let weightSum = weights.reduce(0) {
                $0 + $1.weight
            }
            filters.append(
                weights.map {
                    WeightedBin(
                        index: $0.index,
                        weight: $0.weight
                            / max(weightSum, .leastNonzeroMagnitude)
                    )
                }
            )
            filterCenterFrequencies.append(
                Double(originalCenter)
                    * originalBinSpacing
            )
        }
        precondition(filters.count == bandCount)
        precondition(
            filterCenterFrequencies.count
                == bandCount
        )
        return (
            filters,
            filterCenterFrequencies
        )
    }

    private static func makeSpectralNovelty(
        spectralFlux: [Float],
        normalizedEnergy: [Float]
    ) -> [Float] {
        let normalizedFlux =
            normalizeEnergy(spectralFlux)
        let smoothedEnergy = movingAverage(
            normalizedEnergy,
            radius: 10
        )
        let comparisonOffset = 25
        let combined = normalizedFlux.indices.map {
            index in
            let previousIndex = max(
                index - comparisonOffset,
                0
            )
            let energyChange = abs(
                smoothedEnergy[index]
                    - smoothedEnergy[previousIndex]
            )
            return normalizedFlux[index] * 0.72
                + energyChange * 0.28
        }
        return normalizeEnergy(combined)
    }

    private static func movingAverage(
        _ values: [Float],
        radius: Int
    ) -> [Float] {
        guard !values.isEmpty else { return [] }
        var prefix = [Float](
            repeating: 0,
            count: values.count + 1
        )
        for index in values.indices {
            prefix[index + 1] =
                prefix[index] + values[index]
        }
        return values.indices.map { index in
            let lowerBound = max(index - radius, 0)
            let upperBound = min(
                index + radius + 1,
                values.count
            )
            return (
                prefix[upperBound]
                    - prefix[lowerBound]
            ) / Float(
                max(upperBound - lowerBound, 1)
            )
        }
    }

    private static func decibels(
        _ rootMeanSquare: Float
    ) -> Float {
        max(
            20
                * log10f(
                    max(
                        rootMeanSquare,
                        0.000_001
                    )
                ),
            -120
        )
    }

    private static func normalizeEnergy(
        _ values: [Float]
    ) -> [Float] {
        let sorted = values.sorted()
        guard let maximum = sorted.last, maximum > 0 else {
            return values
        }
        let highIndex = min(
            Int(Double(sorted.count - 1) * 0.9),
            sorted.count - 1
        )
        let reference = max(
            sorted[highIndex],
            maximum * 0.25,
            .leastNonzeroMagnitude
        )
        return values.map {
            min(max($0 / reference, 0), 1)
        }
    }
}
