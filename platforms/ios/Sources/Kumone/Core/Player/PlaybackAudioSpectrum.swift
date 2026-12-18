// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import Foundation
import Synchronization

nonisolated struct PlaybackAudioSpectrumSnapshot:
    Equatable,
    Sendable
{
    static let zero = PlaybackAudioSpectrumSnapshot(
        low: 0,
        mid: 0,
        high: 0,
        overall: 0
    )

    let low: Float
    let mid: Float
    let high: Float
    let overall: Float
}

nonisolated final class SharedPlaybackAudioSpectrum: Sendable {
    private let revision = Atomic<UInt64>(0)
    private let lowAndMid = Atomic<UInt64>(0)
    private let highAndOverall = Atomic<UInt64>(0)
    private let enabled = Atomic<Bool>(false)
    /// Serializes publishers. The seqlock below tolerates any
    /// number of readers but only one writer at a time: the
    /// audio thread publishes envelope frames while the main
    /// actor publishes silence on disable, and interleaved
    /// revision bumps from two writers could let a reader
    /// accept a frame mixing both writers' values. Holders
    /// run four atomic stores, so the spin is bounded to a
    /// few nanoseconds and stays real-time safe.
    private let publishLock = Atomic<Bool>(false)

    var isEnabled: Bool {
        enabled.load(ordering: .relaxed)
    }

    func setEnabled(_ isEnabled: Bool) {
        let previous = enabled.exchange(isEnabled, ordering: .acquiringAndReleasing)
        if previous && !isEnabled {
            publish(.zero)
        }
    }

    func publish(_ snapshot: PlaybackAudioSpectrumSnapshot) {
        while publishLock.exchange(
            true,
            ordering: .acquiringAndReleasing
        ) {}
        revision.wrappingAdd(
            1,
            ordering: .acquiringAndReleasing
        )
        lowAndMid.store(
            Self.pack(snapshot.low, snapshot.mid),
            ordering: .relaxed
        )
        highAndOverall.store(
            Self.pack(snapshot.high, snapshot.overall),
            ordering: .relaxed
        )
        revision.wrappingAdd(1, ordering: .releasing)
        publishLock.store(false, ordering: .releasing)
    }

    func snapshot() -> PlaybackAudioSpectrumSnapshot {
        while true {
            let startingRevision = revision.load(ordering: .acquiring)
            guard startingRevision.isMultiple(of: 2) else { continue }

            let packedLowAndMid = lowAndMid.load(ordering: .relaxed)
            let packedHighAndOverall = highAndOverall.load(
                ordering: .relaxed
            )
            let endingRevision = revision.load(ordering: .acquiring)
            guard startingRevision == endingRevision else { continue }

            let lowAndMid = Self.unpack(packedLowAndMid)
            let highAndOverall = Self.unpack(packedHighAndOverall)
            return PlaybackAudioSpectrumSnapshot(
                low: lowAndMid.first,
                mid: lowAndMid.second,
                high: highAndOverall.first,
                overall: highAndOverall.second
            )
        }
    }

    private static func pack(_ first: Float, _ second: Float) -> UInt64 {
        UInt64(first.bitPattern)
            | UInt64(second.bitPattern) << 32
    }

    private static func unpack(
        _ packedValue: UInt64
    ) -> (first: Float, second: Float) {
        (
            Float(bitPattern: UInt32(truncatingIfNeeded: packedValue)),
            Float(bitPattern: UInt32(truncatingIfNeeded: packedValue >> 32))
        )
    }
}

/// A real-time-safe, three-band envelope follower matching the ranges and
/// temporal response used by Music's Backdrop renderer.
///
/// Threading: one analyzer is fed by the AVPlayer tap, the
/// engine tap, and whichever of those is still draining during
/// a track switch, while resets and format changes originate
/// on other threads. All mutable analysis state therefore
/// lives in fixed-capacity buffers allocated once in `init`
/// and is written only on the audio thread. Other threads
/// post requests through the atomics below; the audio thread
/// applies them at the top of `process`, so the real-time
/// path never allocates and never races a cross-thread write.
nonisolated final class PlaybackAudioSpectrumAnalyzer {
    /// Filter state is sized for at most 8 channels (7.1);
    /// wider layouts analyze their first 8 channels.
    private static let maxChannelCount = 8
    private static let delayCount = 10
    private static let historyCount = 4
    private static let historyWeights = SIMD4<Float>(0.1, 0.2, 0.3, 0.4)

    private let sharedSpectrum: SharedPlaybackAudioSpectrum

    // Cross-thread requests. These atomics are the only
    // analyzer state touched off the audio thread.
    private let resetRequested = Atomic<Bool>(false)
    private let formatChangeRequested = Atomic<Bool>(false)
    /// Packed pending format: low 32 bits hold the sample
    /// rate in whole hertz (hardware rates are integral),
    /// high 32 bits the channel count. One atomic load
    /// delivers the pair, so rate and channels can never be
    /// read as a torn mix of two successive requests.
    private let pendingFormat = Atomic<UInt64>(0)
    /// Single-writer guard for the analysis state. Taps
    /// normally feed the analyzer from one render thread,
    /// but a draining tap and its successor can overlap
    /// across a track or chain switch; the loser drops its
    /// buffer (one envelope frame) instead of racing the
    /// winner's writes or blocking a real-time thread.
    private let processLock = Atomic<Bool>(false)

    /// Decimation factor for the band analysis (heat
    /// fix H15): the IIR pair runs on 8-frame block
    /// means at sampleRate/8 instead of every sample
    /// at full rate (44.1k×2 per buffer). The backdrop
    /// envelope only needs band energies at buffer
    /// cadence (~43 Hz); block means are the boxcar
    /// anti-alias for the decimated filters, and the
    /// high band's energy comes from the full-rate
    /// block energy minus the lowpassed energy, so
    /// HF response survives the decimation.
    private static let decimationFactor = 8

    // Audio-thread-only state, applied and mutated solely
    // inside `process` and its helpers.
    private var sampleRate = 0.0
    private var channelCount = 0
    private var lowCoefficient: Float = 0
    private var midCoefficient: Float = 0
    private let lowFilterState: UnsafeMutablePointer<Float>
    private let midFilterState: UnsafeMutablePointer<Float>
    private let delayedBands: UnsafeMutablePointer<SIMD3<Float>>
    private let recentBands: UnsafeMutablePointer<SIMD3<Float>>
    private var delayIndex = 0
    private var recentIndex = 0
    private var target = SIMD3<Float>(repeating: 0)
    private var current = SIMD3<Float>(repeating: 0)

    init(sharedSpectrum: SharedPlaybackAudioSpectrum) {
        self.sharedSpectrum = sharedSpectrum
        lowFilterState = .allocate(capacity: Self.maxChannelCount)
        lowFilterState.initialize(
            repeating: 0,
            count: Self.maxChannelCount
        )
        midFilterState = .allocate(capacity: Self.maxChannelCount)
        midFilterState.initialize(
            repeating: 0,
            count: Self.maxChannelCount
        )
        delayedBands = .allocate(capacity: Self.delayCount)
        delayedBands.initialize(
            repeating: .zero,
            count: Self.delayCount
        )
        recentBands = .allocate(capacity: Self.historyCount)
        recentBands.initialize(
            repeating: .zero,
            count: Self.historyCount
        )
    }

    deinit {
        lowFilterState.deallocate()
        midFilterState.deallocate()
        delayedBands.deallocate()
        recentBands.deallocate()
    }

    /// Callable from any thread. Posts a reset that the
    /// audio thread applies at its next `process` entry;
    /// never touches analysis state directly.
    func requestReset() {
        resetRequested.store(true, ordering: .releasing)
    }

    /// Callable from any thread. Posts a format change
    /// that the audio thread applies at its next `process`
    /// entry. Applying writes only coefficients and the
    /// channel count into preallocated state — no
    /// allocation happens on either side of the handoff.
    func requestFormat(sampleRate: Double, channelCount: Int) {
        let roundedRate = sampleRate.isFinite
            ? sampleRate.rounded()
            : 0
        let rateHz = UInt32(
            clamping: Int(
                min(max(roundedRate, 0), Double(UInt32.max))
            )
        )
        let channels = UInt32(clamping: channelCount)
        pendingFormat.store(
            UInt64(rateHz) | UInt64(channels) << 32,
            ordering: .relaxed
        )
        formatChangeRequested.store(true, ordering: .releasing)
    }

    /// Audio thread only: applies posted format and reset
    /// requests. A format change zeroes the follower
    /// exactly as the former allocating `prepare` did, and
    /// either request publishes silence so the backdrop
    /// restarts from zero on the new track or format.
    private func consumePendingRequests() {
        var shouldPublishZero = false
        if formatChangeRequested.exchange(
            false,
            ordering: .acquiringAndReleasing
        ) {
            let packed = pendingFormat.load(ordering: .relaxed)
            applyFormat(
                sampleRate: Double(
                    UInt32(truncatingIfNeeded: packed)
                ),
                channelCount: Int(
                    UInt32(truncatingIfNeeded: packed >> 32)
                )
            )
            shouldPublishZero = true
        }
        if resetRequested.exchange(
            false,
            ordering: .acquiringAndReleasing
        ) {
            resetState()
            shouldPublishZero = true
        }
        if shouldPublishZero {
            sharedSpectrum.publish(.zero)
        }
    }

    /// Audio thread only: installs a format into the
    /// preallocated state. Channel counts above the fixed
    /// capacity clamp to it; per-channel analysis guards
    /// every index against the applied count.
    private func applyFormat(
        sampleRate: Double,
        channelCount: Int
    ) {
        self.sampleRate = sampleRate
        self.channelCount = min(
            max(channelCount, 1),
            Self.maxChannelCount
        )
        // Coefficients are for the decimated rate
        // (H15): the filters step once per 8-frame
        // block, so their time constants are computed
        // against sampleRate / decimationFactor.
        let decimatedRate = sampleRate / Double(Self.decimationFactor)
        lowCoefficient = Self.lowPassCoefficient(
            cutoff: 300,
            sampleRate: decimatedRate
        )
        midCoefficient = Self.lowPassCoefficient(
            cutoff: 3_500,
            sampleRate: decimatedRate
        )
        resetState()
    }

    /// Audio thread only: zeroes the follower in place.
    private func resetState() {
        for index in 0..<Self.maxChannelCount {
            lowFilterState[index] = 0
            midFilterState[index] = 0
        }
        for index in 0..<Self.delayCount {
            delayedBands[index] = .zero
        }
        for index in 0..<Self.historyCount {
            recentBands[index] = .zero
        }
        delayIndex = 0
        recentIndex = 0
        target = .zero
        current = .zero
    }

    func process(buffer: AVAudioPCMBuffer) {
        guard !processLock.exchange(
            true,
            ordering: .acquiringAndReleasing
        ) else {
            return
        }
        defer {
            processLock.store(false, ordering: .releasing)
        }
        consumePendingRequests()
        guard sharedSpectrum.isEnabled else { return }
        // The engine path can reach here without a posted
        // format (first buffer at the store's default rate,
        // or a channel-only change). Applying inline is
        // allocation-free now, so the render thread settles
        // the format itself instead of preparing state.
        let bufferRate = buffer.format.sampleRate
        let bufferChannels = Int(buffer.format.channelCount)
        let appliedChannels = min(
            max(bufferChannels, 1),
            Self.maxChannelCount
        )
        if sampleRate != bufferRate
            || channelCount != appliedChannels {
            applyFormat(
                sampleRate: bufferRate,
                channelCount: bufferChannels
            )
            sharedSpectrum.publish(.zero)
        }
        processBufferListLocked(
            buffer.mutableAudioBufferList,
            frameCount: Int(buffer.frameLength)
        )
    }

    func process(
        bufferList: UnsafeMutablePointer<AudioBufferList>,
        frameCount: Int
    ) {
        guard !processLock.exchange(
            true,
            ordering: .acquiringAndReleasing
        ) else {
            return
        }
        defer {
            processLock.store(false, ordering: .releasing)
        }
        processBufferListLocked(bufferList, frameCount: frameCount)
    }

    /// Buffer-list analysis with `processLock` held.
    private func processBufferListLocked(
        _ bufferList: UnsafeMutablePointer<AudioBufferList>,
        frameCount: Int
    ) {
        consumePendingRequests()
        // Gate on the shared switch here too, not only in
        // callers: a draining per-track store keeps its own
        // stale backdrop flag after observation ends, and
        // without this check its tap would keep analyzing
        // (and publishing) until the item is swapped out.
        guard sharedSpectrum.isEnabled,
              sampleRate > 0,
              frameCount > 0,
              channelCount > 0 else {
            return
        }

        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        var energy = SIMD3<Double>(repeating: 0)
        var analyzedBlockCount = 0
        var channelBase = 0

        for buffer in buffers {
            guard let data = buffer.mData else {
                channelBase += Int(buffer.mNumberChannels)
                continue
            }

            let channelsInBuffer = max(Int(buffer.mNumberChannels), 1)
            let availableSampleCount = Int(buffer.mDataByteSize)
                / MemoryLayout<Float>.stride
            let requestedSampleCount = frameCount * channelsInBuffer
            let sampleCount = min(availableSampleCount, requestedSampleCount)
            let samples = data.assumingMemoryBound(to: Float.self)

            if channelsInBuffer == 1 {
                analyzeBlocks(
                    samples: samples,
                    frameCount: sampleCount,
                    stride: 1,
                    channel: channelBase,
                    energy: &energy,
                    analyzedBlockCount: &analyzedBlockCount
                )
            } else {
                let framesInBuffer = sampleCount / channelsInBuffer
                for localChannel in 0..<channelsInBuffer {
                    analyzeBlocks(
                        samples: samples.advanced(by: localChannel),
                        frameCount: framesInBuffer,
                        stride: channelsInBuffer,
                        channel: channelBase + localChannel,
                        energy: &energy,
                        analyzedBlockCount: &analyzedBlockCount
                    )
                }
            }
            channelBase += channelsInBuffer
        }

        guard analyzedBlockCount > 0 else { return }
        let divisor = Double(analyzedBlockCount)
        let rawBands = SIMD3<Float>(
            Self.normalizedPower(sqrt(energy.x / divisor)),
            Self.normalizedPower(sqrt(energy.y / divisor)),
            Self.normalizedPower(sqrt(energy.z / divisor))
        )
        updateEnvelope(
            with: Self.smootherstep(rawBands),
            duration: Double(frameCount) / sampleRate
        )
    }

    /// Decimated band analysis for one channel (H15):
    /// each 8-frame block contributes its mean to the
    /// IIR pair (boxcar anti-alias at the decimated
    /// rate) and its full-rate mean square to the
    /// high band via energy subtraction. Per-sample
    /// work drops to two flops (sum + FMA); the
    /// filter state updates once per block.
    private func analyzeBlocks(
        samples: UnsafeMutablePointer<Float>,
        frameCount: Int,
        stride: Int,
        channel: Int,
        energy: inout SIMD3<Double>,
        analyzedBlockCount: inout Int
    ) {
        guard channel < channelCount, frameCount > 0 else { return }
        var low = lowFilterState[channel]
        var lowAndMid = midFilterState[channel]
        var frame = 0
        while frame < frameCount {
            let blockFrames = min(
                Self.decimationFactor, frameCount - frame)
            var sum: Float = 0
            var sumSquares: Float = 0
            for offset in 0..<blockFrames {
                let sample = samples[(frame + offset) * stride]
                let finiteSample = sample.isFinite ? sample : 0
                sum += finiteSample
                sumSquares += finiteSample * finiteSample
            }
            let mean = sum / Float(blockFrames)
            let blockMeanSquare = sumSquares / Float(blockFrames)
            low += lowCoefficient * (mean - low)
            lowAndMid += midCoefficient * (mean - lowAndMid)
            let mid = lowAndMid - low
            energy.x += Double(low * low)
            energy.y += Double(mid * mid)
            energy.z += max(
                Double(blockMeanSquare) - Double(lowAndMid * lowAndMid),
                0)
            analyzedBlockCount += 1
            frame += blockFrames
        }
        lowFilterState[channel] = low
        midFilterState[channel] = lowAndMid
    }

    private func updateEnvelope(
        with bands: SIMD3<Float>,
        duration: TimeInterval
    ) {
        let delayed = delayedBands[delayIndex]
        delayedBands[delayIndex] = bands
        delayIndex = (delayIndex + 1) % Self.delayCount

        recentBands[recentIndex] = delayed
        recentIndex = (recentIndex + 1) % Self.historyCount

        var weighted = SIMD3<Float>(repeating: 0)
        for offset in 0..<Self.historyCount {
            let index = (recentIndex + offset) % Self.historyCount
            weighted += recentBands[index]
                * Self.historyWeights[offset]
        }

        let equivalentFrames = Float(max(duration, 0) * 120)
        target.x *= pow(49.0 / 50.0, equivalentFrames)
        target.y *= pow(99.0 / 100.0, equivalentFrames)
        target.z *= pow(999.0 / 1_000.0, equivalentFrames)
        target = max(target, weighted)

        let retention = pow(0.5, equivalentFrames)
        current = target + (current - target) * retention
        let overall = max(current.x, max(current.y, current.z))
        sharedSpectrum.publish(
            PlaybackAudioSpectrumSnapshot(
                low: current.x,
                mid: current.y,
                high: current.z,
                overall: overall
            )
        )
    }

    private static func lowPassCoefficient(
        cutoff: Double,
        sampleRate: Double
    ) -> Float {
        guard sampleRate > 0 else { return 0 }
        let limitedCutoff = min(cutoff, sampleRate * 0.45)
        return Float(1 - exp(-2 * Double.pi * limitedCutoff / sampleRate))
    }

    private static func normalizedPower(_ rootMeanSquare: Double) -> Float {
        guard rootMeanSquare.isFinite, rootMeanSquare > 0 else { return 0 }
        let decibels = 20 * log10(rootMeanSquare)
        return Float(min(max((decibels + 55) / 47, 0), 1))
    }

    private static func smootherstep(_ value: SIMD3<Float>) -> SIMD3<Float> {
        value * value * value * (value * (value * 6 - 15) + 10)
    }
}
