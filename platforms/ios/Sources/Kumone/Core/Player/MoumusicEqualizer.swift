import Accelerate
import Observation
import AVFoundation
import Combine
import Foundation
import MediaToolbox

/// Ten-band equalizer migrated from Beans-Music 1.8.1 and adapted to
/// Moumusic's existing AVPlayer processing tap.  The player remains an
/// AVPlayer; this object only changes PCM samples after the source has been
/// resolved and before AudioSpectrum analyses them.
enum MoumusicEqualizerPreset: String, CaseIterable, Identifiable, Equatable {
    case flat
    case bass
    case vocal
    case pop
    case rock
    case classical
    case jazz
    case electronic
    case custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .flat: return "默认"
        case .bass: return "低音增强"
        case .vocal: return "人声"
        case .pop: return "流行"
        case .rock: return "摇滚"
        case .classical: return "古典"
        case .jazz: return "爵士"
        case .electronic: return "电子"
        case .custom: return "自定义"
        }
    }

    var gains: [Double]? {
        switch self {
        case .flat: return [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        case .bass: return [6, 5, 3, 1, 0, 0, -1, -1, 0, 0]
        case .vocal: return [-2, -1, 0, 2, 4, 4, 3, 2, 0, -1]
        case .pop: return [2, 2, 1, 0, 2, 3, 2, 1, 2, 2]
        case .rock: return [5, 4, 2, -1, -2, 1, 3, 4, 5, 4]
        case .classical: return [3, 2, 1, 0, 0, 1, 2, 3, 4, 4]
        case .jazz: return [3, 2, 1, 2, -1, -1, 0, 2, 3, 3]
        case .electronic: return [5, 4, 1, -2, -1, 2, 4, 3, 5, 4]
        case .custom: return nil
        }
    }
}

struct MoumusicEqualizerCustomPreset: Identifiable, Codable, Hashable {
    let id: String
    var name: String
    var gains: [Double]
    var preampGain: Double

    init(id: String = UUID().uuidString, name: String, gains: [Double], preampGain: Double) {
        self.id = id
        self.name = name
        self.gains = gains
        self.preampGain = preampGain
    }
}

/// Persistent equalizer state and the real-time biquad processor used by the
/// shared AudioSpectrum tap.  All audio-thread state is guarded by one lock;
/// no SwiftUI view is involved in sample processing.
@Observable
final class MoumusicEqualizer {
    static let shared = MoumusicEqualizer()

    /// The live instance once something has actually created
    /// it. Lets launch code clear the persisted vocal steps
    /// without instantiating the equalizer (and its defaults
    /// reads + coefficient rebuild) on the startup path.
    private final class LiveInstanceBox: @unchecked Sendable {
        private let lock = NSLock()
        private weak var instance: MoumusicEqualizer?

        var live: MoumusicEqualizer? {
            lock.lock(); defer { lock.unlock() }
            return instance
        }

        func register(_ equalizer: MoumusicEqualizer) {
            lock.lock(); defer { lock.unlock() }
            instance = equalizer
        }
    }

    private static let liveInstanceBox = LiveInstanceBox()

    /// Zeroes the vocal-separation steps: on the live instance
    /// when one exists, otherwise directly in the persisted
    /// value the instance will read when it is created.
    static func clearVocalSteps() {
        if let live = liveInstanceBox.live {
            live.setVocalSteps(0)
        } else {
            UserDefaults.standard.set(0, forKey: vocalStepsKey)
        }
    }
    static let bandFrequencies: [Double] = [31, 62, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000]
    static let maximumGain: Double = 12

    /// Posted when the aggregate "audible processing" state flips (EQ on/off,
    /// balance leaving/returning to center, vocal steps leaving/returning to
    /// zero). `PlayerService` observes it to switch playback chains so the
    /// processing takes effect at full quality instead of capping the stream.
    static let processingStateDidChangeNotification =
        Notification.Name("MoumusicEqualizer.processingStateDidChange")

    /// Whether any processing would audibly change the samples right now.
    /// The vocal-separation feature toggle alone does not count: with the
    /// fader at zero `process` early-returns, so there is nothing to protect
    /// by routing playback through the processing chain.
    var isAudiblyProcessing: Bool {
        // EQ 开着但曲线平坦（全段 0dB、前级 0dB）时引擎链的
        // EQ 节点本就 bypass，听感与直通无异；不据此切到
        // 自解码引擎链，留在 AVPlayer 系统路径省电。任一
        // 增益离开 0 即翻转（postProcessingFlipIfNeeded 的
        // wasActive 在变更前捕获，翻转判定不受影响）。
        (isEnabled && !isFlat) || abs(balance) > 0.001 || vocalSteps != 0
    }

    private func postProcessingFlipIfNeeded(wasActive: Bool) {
        guard wasActive != isAudiblyProcessing else { return }
        NotificationCenter.default.post(
            name: Self.processingStateDidChangeNotification, object: self)
    }

    private(set) var isEnabled: Bool
    private(set) var bandGains: [Double]
    private(set) var selectedPreset: MoumusicEqualizerPreset
    private(set) var selectedCustomPresetName: String?
    private(set) var preampGain: Double
    /// -1 is full left, 0 is centered, 1 is full right. Independent of the EQ preset.
    private(set) var balance: Double
    /// 人声分离推子：0 = 原声，正数偏人声，负数偏伴奏。
    private(set) var vocalSteps: Int
    private(set) var customPresets: [MoumusicEqualizerCustomPreset]

    static let vocalStepMaximum = 3

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private let lock = NSLock()
    @ObservationIgnored private var processingEnabled = false
    @ObservationIgnored private var processingPreampLinear: Float = 1
    /// True while every band gain and the preamp sit at 0 dB: the
    /// biquad cascade is then an identity, and both chains skip it
    /// outright instead of filtering every sample for nothing.
    @ObservationIgnored private var processingFlat = true
    @ObservationIgnored private var processingBalance: Float = 0
    @ObservationIgnored private var processingVocalSteps: Int = 0
    @ObservationIgnored private var processingFormatIsFloat32 = false
    @ObservationIgnored private var sampleRate: Double = 44_100
    /// 伴奏模式用高通后的中置信号做抵消：保留低频鼓点，只压掉人声所在的频段。
    @ObservationIgnored private var vocalHPCoefficient: Float = 0.02
    @ObservationIgnored private var vocalHPState: Float = 0
    @ObservationIgnored private var vocalHPPreviousInput: Float = 0
    @ObservationIgnored private var coefficients: [MoumusicBiquad] = Array(repeating: .identity, count: 10)
    @ObservationIgnored private var filterStates: [MoumusicBiquadState] = Array(repeating: .zero, count: 80)
    @ObservationIgnored private var pendingPersistWorkItem: DispatchWorkItem?

    private static let enabledKey = "moumusic.equalizer.enabled"
    private static let gainsKey = "moumusic.equalizer.bandGains"
    private static let presetKey = "moumusic.equalizer.preset"
    private static let customPresetNameKey = "moumusic.equalizer.customPresetName"
    private static let customPresetsKey = "moumusic.equalizer.customPresets"
    private static let preampKey = "moumusic.equalizer.preampGain"
    private static let balanceKey = "moumusic.equalizer.balance"
    private static let vocalStepsKey = "moumusic.equalizer.vocalSteps"
    private static let maximumChannels = 8

    private init() {
        let storedGains = defaults.array(forKey: Self.gainsKey)?.compactMap { ($0 as? NSNumber)?.doubleValue }
        let normalizedGains = Self.normalizedGains(storedGains)
        let storedPreset = defaults.string(forKey: Self.presetKey)
            .flatMap(MoumusicEqualizerPreset.init(rawValue:)) ?? .flat
        let storedCustom = defaults.data(forKey: Self.customPresetsKey)
            .flatMap { try? JSONDecoder().decode([MoumusicEqualizerCustomPreset].self, from: $0) } ?? []

        isEnabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? false
        bandGains = normalizedGains
        selectedPreset = storedPreset
        selectedCustomPresetName = defaults.string(forKey: Self.customPresetNameKey)
        preampGain = Self.normalizedGain((defaults.object(forKey: Self.preampKey) as? NSNumber)?.doubleValue ?? 0)
        balance = min(1, max(-1, (defaults.object(forKey: Self.balanceKey) as? NSNumber)?.doubleValue ?? 0))
        let storedVocalSteps = min(Self.vocalStepMaximum, max(-Self.vocalStepMaximum,
            (defaults.object(forKey: Self.vocalStepsKey) as? NSNumber)?.intValue ?? 0))
        vocalSteps = storedVocalSteps
        processingVocalSteps = storedVocalSteps
        customPresets = storedCustom.compactMap { preset in
            let name = preset.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            return MoumusicEqualizerCustomPreset(
                id: preset.id,
                name: name,
                gains: Self.normalizedGains(preset.gains),
                preampGain: Self.normalizedGain(preset.preampGain)
            )
        }
        processingEnabled = isEnabled
        processingPreampLinear = Self.linearGain(for: preampGain)
        processingBalance = Float(balance)
        rebuildCoefficientsLocked(using: normalizedGains)
        Self.liveInstanceBox.register(self)
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        let wasActive = isAudiblyProcessing
        isEnabled = enabled
        lock.lock()
        processingEnabled = enabled
        lock.unlock()
        defaults.set(enabled, forKey: Self.enabledKey)
        postProcessingFlipIfNeeded(wasActive: wasActive)
    }

    func setBandGain(at index: Int, to gain: Double) {
        guard bandGains.indices.contains(index) else { return }
        let normalized = Self.normalizedGain(gain)
        guard bandGains[index] != normalized else { return }
        let wasActive = isAudiblyProcessing
        var updated = bandGains
        updated[index] = normalized
        bandGains = updated
        selectedPreset = .custom
        selectedCustomPresetName = nil
        lock.lock()
        rebuildCoefficientsLocked(using: updated)
        lock.unlock()
        schedulePersist()
        postProcessingFlipIfNeeded(wasActive: wasActive)
    }

    func setPreampGain(_ gain: Double) {
        let normalized = Self.normalizedGain(gain)
        guard preampGain != normalized else { return }
        let wasActive = isAudiblyProcessing
        preampGain = normalized
        selectedPreset = .custom
        selectedCustomPresetName = nil
        lock.lock()
        processingPreampLinear = Self.linearGain(for: normalized)
        processingFlat = bandGains.allSatisfy { $0 == 0 } && processingPreampLinear == 1
        lock.unlock()
        schedulePersist()
        postProcessingFlipIfNeeded(wasActive: wasActive)
    }

    func applyPreset(_ preset: MoumusicEqualizerPreset) {
        guard let gains = preset.gains else { return }
        let wasActive = isAudiblyProcessing
        let normalized = Self.normalizedGains(gains)
        bandGains = normalized
        selectedPreset = preset
        selectedCustomPresetName = nil
        preampGain = 0
        lock.lock()
        processingPreampLinear = 1
        rebuildCoefficientsLocked(using: normalized)
        lock.unlock()
        persistNow()
        postProcessingFlipIfNeeded(wasActive: wasActive)
    }

    func applyCustomPreset(_ preset: MoumusicEqualizerCustomPreset) {
        let wasActive = isAudiblyProcessing
        let normalized = Self.normalizedGains(preset.gains)
        bandGains = normalized
        selectedPreset = .custom
        selectedCustomPresetName = preset.name
        preampGain = Self.normalizedGain(preset.preampGain)
        lock.lock()
        processingPreampLinear = Self.linearGain(for: preampGain)
        rebuildCoefficientsLocked(using: normalized)
        lock.unlock()
        persistNow()
        postProcessingFlipIfNeeded(wasActive: wasActive)
    }

    @discardableResult
    func saveCustomPreset(name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let preset = MoumusicEqualizerCustomPreset(name: trimmed, gains: bandGains, preampGain: preampGain)
        if let index = customPresets.firstIndex(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            customPresets[index] = MoumusicEqualizerCustomPreset(id: customPresets[index].id, name: trimmed, gains: preset.gains, preampGain: preset.preampGain)
        } else {
            customPresets.append(preset)
        }
        selectedPreset = .custom
        selectedCustomPresetName = trimmed
        persistNow()
        return true
    }

    func deleteCustomPreset(_ preset: MoumusicEqualizerCustomPreset) {
        customPresets.removeAll { $0.id == preset.id }
        if selectedCustomPresetName == preset.name { selectedCustomPresetName = nil }
        persistNow()
    }

    func reset() { applyPreset(.flat) }

    // MARK: Audio tap hooks

    func prepare(with format: AudioStreamBasicDescription) {
        lock.lock()
        sampleRate = max(format.mSampleRate, 8_000)
        let highPassCutoff: Float = 150
        vocalHPCoefficient = 1 / (1 + 2 * .pi * highPassCutoff / Float(sampleRate))
        vocalHPState = 0
        vocalHPPreviousInput = 0
        processingFormatIsFloat32 = format.mFormatID == kAudioFormatLinearPCM
            && format.mBitsPerChannel == 32
            && (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        filterStates = Array(repeating: .zero, count: Self.maximumChannels * Self.bandFrequencies.count)
        rebuildCoefficientsLocked(using: bandGains)
        lock.unlock()
    }

    func setBalance(_ value: Double) {
        let clamped = min(1, max(-1, value))
        let snapped = abs(clamped) < 0.02 ? 0 : clamped
        guard abs(balance - snapped) > 0.0001 else { return }
        let wasActive = isAudiblyProcessing
        balance = snapped
        lock.lock()
        processingBalance = Float(snapped)
        lock.unlock()
        defaults.set(snapped, forKey: Self.balanceKey)
        postProcessingFlipIfNeeded(wasActive: wasActive)
    }

    private static func channelGain(_ channel: Int, balance: Float) -> Float {
        if channel == 0 { return balance > 0 ? 1 - balance : 1 }
        if channel == 1 { return balance < 0 ? 1 + balance : 1 }
        return 1
    }

    /// 人声分离推子：0 为原声；正数只保留中置声道（人声），负数削弱中置声道（伴奏）。
    func setVocalSteps(_ steps: Int) {
        let clamped = min(Self.vocalStepMaximum, max(-Self.vocalStepMaximum, steps))
        guard vocalSteps != clamped else { return }
        let wasActive = isAudiblyProcessing
        vocalSteps = clamped
        lock.lock()
        processingVocalSteps = clamped
        lock.unlock()
        defaults.set(clamped, forKey: Self.vocalStepsKey)
        postProcessingFlipIfNeeded(wasActive: wasActive)
    }

    // MARK: Engine-chain DSP (AVAudioEngine path)

    /// True while the EQ curve is an identity (all bands and the
    /// preamp at 0 dB). The engine chain bypasses its EQ node
    /// entirely in that state instead of filtering for nothing.
    var isFlat: Bool {
        bandGains.allSatisfy { $0 == 0 } && preampGain == 0
    }

    /// Lock-protected snapshot of the parameters the engine chain's buffer
    /// DSP needs. Read once per scheduled buffer so a fader move takes
    /// effect on the next buffer.
    func processingParameters() -> (balance: Float, vocalSteps: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (processingBalance, processingVocalSteps)
    }

    /// One-pole high-pass coefficient for the accompaniment mode, matching
    /// the 150 Hz cutoff the tap path derives in `prepare(with:)`.
    static func vocalHighPassCoefficient(sampleRate: Double) -> Float {
        1 / (1 + 2 * .pi * 150 / Float(max(sampleRate, 8_000)))
    }

    /// Buffer-level twin of the tap path's vocal separation + channel gains
    /// for the AVAudioEngine chain, where the EQ itself is an
    /// `AVAudioUnitEQ` node downstream. Same math as
    /// `applyVocalSeparationLocked` + `channelGain`, applied to
    /// non-interleaved stereo float channels: vocal separation first, then
    /// balance gains, then the same ±4 clamp (with non-finite samples
    /// zeroed, as the tap path does). The EQ biquads are linear, so running
    /// them after this stage instead of before the balance gain is
    /// audibly equivalent.
    ///
    /// - Parameter scratch: workspace of at least `2 * frames` floats
    ///   (mid signal + mixing temp). Owned by the caller so the pump does
    ///   not allocate per buffer.
    static func applyEngineDSP(left: UnsafeMutablePointer<Float>,
                               right: UnsafeMutablePointer<Float>,
                               frames: Int,
                               balance: Float,
                               vocalSteps: Int,
                               hpCoefficient: Float,
                               hpState: inout Float,
                               hpPreviousInput: inout Float,
                               scratch: UnsafeMutablePointer<Float>) {
        guard frames > 0 else { return }
        let n = vDSP_Length(frames)

        if vocalSteps != 0 {
            let strength = Float(abs(vocalSteps)) / Float(vocalStepMaximum)
            let mid = scratch
            let tmp = scratch.advanced(by: frames)
            // M = (L + R) / 2
            vDSP_vadd(left, 1, right, 1, mid, 1, n)
            var half: Float = 0.5
            vDSP_vsmul(mid, 1, &half, mid, 1, n)
            if vocalSteps > 0 {
                // 人声：L += (M - L) * s, R += (M - R) * s
                var s = strength
                vDSP_vsub(left, 1, mid, 1, tmp, 1, n)   // tmp = M - L
                vDSP_vsmul(tmp, 1, &s, tmp, 1, n)
                vDSP_vadd(left, 1, tmp, 1, left, 1, n)
                vDSP_vsub(right, 1, mid, 1, tmp, 1, n)  // tmp = M - R
                vDSP_vsmul(tmp, 1, &s, tmp, 1, n)
                vDSP_vadd(right, 1, tmp, 1, right, 1, n)
            } else {
                // 伴奏：150Hz 高通后的中置信号从左右声道减掉（IIR 递推，标量循环）。
                var state = hpState
                var previous = hpPreviousInput
                for frame in 0..<frames {
                    let m = mid[frame]
                    let filtered = hpCoefficient * (state + m - previous)
                    previous = m
                    state = filtered
                    left[frame] -= strength * filtered
                    right[frame] -= strength * filtered
                }
                hpState = state
                hpPreviousInput = previous
            }
        }

        let leftGain = channelGain(0, balance: balance)
        if leftGain != 1 {
            var gain = leftGain
            vDSP_vsmul(left, 1, &gain, left, 1, n)
        }
        let rightGain = channelGain(1, balance: balance)
        if rightGain != 1 {
            var gain = rightGain
            vDSP_vsmul(right, 1, &gain, right, 1, n)
        }

        // Same ±4 clamp as the tap path, with non-finite samples zeroed so
        // a bad decode cannot poison the downstream EQ node's IIR state.
        for frame in 0..<frames {
            let l = left[frame]
            left[frame] = l.isFinite ? min(max(l, -4), 4) : 0
            let r = right[frame]
            right[frame] = r.isFinite ? min(max(r, -4), 4) : 0
        }
    }

    func process(bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        guard frameCount > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        let balanceActive = abs(processingBalance) > 0.001
        let vocalActive = processingVocalSteps != 0
        let eqActive = processingEnabled && !processingFlat
        guard processingFormatIsFloat32, eqActive || balanceActive || vocalActive else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        if vocalActive {
            applyVocalSeparationLocked(buffers: buffers, frameCount: frameCount)
        }
        var firstChannelIndex = 0
        for buffer in buffers {
            let channelCount = max(Int(buffer.mNumberChannels), 1)
            defer { firstChannelIndex += channelCount }
            guard let rawData = buffer.mData else { continue }
            let samples = rawData.assumingMemoryBound(to: Float.self)
            let availableFrames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channelCount)
            let framesToProcess = min(frameCount, availableFrames)
            guard framesToProcess > 0 else { continue }

            for channelOffset in 0..<channelCount {
                let speaker = firstChannelIndex + channelOffset
                let channel = min(speaker, Self.maximumChannels - 1)
                let stateOffset = channel * Self.bandFrequencies.count
                let gain = Self.channelGain(speaker, balance: processingBalance)
                for frame in 0..<framesToProcess {
                    let sampleIndex = frame * channelCount + channelOffset
                    var sample = samples[sampleIndex]
                    if eqActive {
                        sample *= processingPreampLinear
                        for bandIndex in coefficients.indices {
                            let stateIndex = stateOffset + bandIndex
                            let coefficient = coefficients[bandIndex]
                            var state = filterStates[stateIndex]
                            let filtered = coefficient.b0 * sample + state.z1
                            state.z1 = coefficient.b1 * sample - coefficient.a1 * filtered + state.z2
                            state.z2 = coefficient.b2 * sample - coefficient.a2 * filtered
                            filterStates[stateIndex] = state
                            sample = filtered
                        }
                    }
                    if gain != 1 { sample *= gain }
                    samples[sampleIndex] = sample.isFinite ? min(max(sample, -4), 4) : 0
                }
            }
        }
    }

    /// 中置声道分离：M=(L+R)/2 偏人声，S=(L-R)/2 偏伴奏。
    /// 正数保留 M、衰减 S；负数衰减 M、保留 S。必须在持锁状态下调用。
    private func applyVocalSeparationLocked(buffers: UnsafeMutableAudioBufferListPointer,
                                            frameCount: Int) {
        let strength = Float(abs(processingVocalSteps)) / Float(Self.vocalStepMaximum)
        guard strength > 0 else { return }
        let vocalMode = processingVocalSteps > 0
        let coefficient = vocalHPCoefficient
        var hpState = vocalHPState
        var hpPrevious = vocalHPPreviousInput

        @inline(__always) func clamp(_ value: Float) -> Float {
            value.isFinite ? min(max(value, -4), 4) : 0
        }

        // 人声：把左右混合成中置，人声位于中间会被抬高；
        // 伴奏：对中置信号做 150Hz 高通后再从左右声道减掉，人声被抵消，低频鼓点保留。
        @inline(__always) func separate(_ l: Float, _ r: Float) -> (Float, Float) {
            let mid = (l + r) * 0.5
            if vocalMode {
                return (l + (mid - l) * strength, r + (mid - r) * strength)
            }
            let filtered = coefficient * (hpState + mid - hpPrevious)
            hpPrevious = mid
            hpState = filtered
            return (l - strength * filtered, r - strength * filtered)
        }

        // 非交错：每个 buffer 一个声道，前两个是左右。
        if buffers.count >= 2,
           buffers[0].mNumberChannels == 1, buffers[1].mNumberChannels == 1,
           let leftRaw = buffers[0].mData, let rightRaw = buffers[1].mData {
            let leftBytes = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
            let rightBytes = Int(buffers[1].mDataByteSize) / MemoryLayout<Float>.size
            let frames = min(frameCount, min(leftBytes, rightBytes))
            guard frames > 0 else { return }
            let left = leftRaw.assumingMemoryBound(to: Float.self)
            let right = rightRaw.assumingMemoryBound(to: Float.self)
            for frame in 0..<frames {
                let (outL, outR) = separate(left[frame], right[frame])
                left[frame] = clamp(outL)
                right[frame] = clamp(outR)
            }
            vocalHPState = hpState
            vocalHPPreviousInput = hpPrevious
            return
        }

        // 交错：单个 buffer 内前两个声道是左右。
        guard let raw = buffers.first?.mData, buffers[0].mNumberChannels >= 2 else { return }
        let channels = Int(buffers[0].mNumberChannels)
        let frames = min(frameCount,
                         Int(buffers[0].mDataByteSize) / (MemoryLayout<Float>.size * channels))
        guard frames > 0 else { return }
        let samples = raw.assumingMemoryBound(to: Float.self)
        for frame in 0..<frames {
            let base = frame * channels
            let (outL, outR) = separate(samples[base], samples[base + 1])
            samples[base] = clamp(outL)
            samples[base + 1] = clamp(outR)
        }
        vocalHPState = hpState
        vocalHPPreviousInput = hpPrevious
    }

    private func schedulePersist() {
        pendingPersistWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.persistNow() }
        pendingPersistWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func persistNow() {
        pendingPersistWorkItem?.cancel()
        pendingPersistWorkItem = nil
        defaults.set(bandGains, forKey: Self.gainsKey)
        defaults.set(selectedPreset.rawValue, forKey: Self.presetKey)
        if let selectedCustomPresetName { defaults.set(selectedCustomPresetName, forKey: Self.customPresetNameKey) }
        else { defaults.removeObject(forKey: Self.customPresetNameKey) }
        defaults.set(preampGain, forKey: Self.preampKey)
        if let data = try? JSONEncoder().encode(customPresets) { defaults.set(data, forKey: Self.customPresetsKey) }
    }

    private static func normalizedGains(_ values: [Double]?) -> [Double] {
        let values = values ?? []
        return bandFrequencies.indices.map { normalizedGain($0 < values.count ? values[$0] : 0) }
    }

    private static func normalizedGain(_ value: Double) -> Double {
        let clamped = min(max(value, -maximumGain), maximumGain)
        return (clamped * 2).rounded() / 2
    }

    private static func linearGain(for gain: Double) -> Float { Float(pow(10, gain / 20)) }

    private func rebuildCoefficientsLocked(using gains: [Double]) {
        coefficients = zip(Self.bandFrequencies, Self.normalizedGains(gains)).map {
            MoumusicBiquad.peaking(frequency: $0.0, gain: $0.1, sampleRate: sampleRate)
        }
        processingFlat = Self.normalizedGains(gains).allSatisfy { $0 == 0 }
            && processingPreampLinear == 1
    }
}

private struct MoumusicBiquad {
    let b0: Float
    let b1: Float
    let b2: Float
    let a1: Float
    let a2: Float

    static let identity = MoumusicBiquad(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)

    static func peaking(frequency: Double, gain: Double, sampleRate: Double) -> MoumusicBiquad {
        guard abs(gain) > 0.001 else { return .identity }
        let f = min(max(frequency, 20), sampleRate * 0.45)
        let amplitude = pow(10, gain / 40)
        let omega = 2 * Double.pi * f / sampleRate
        let alpha = sin(omega) / 2
        let cosine = cos(omega)
        let a0 = 1 + alpha / amplitude
        return MoumusicBiquad(
            b0: Float((1 + alpha * amplitude) / a0),
            b1: Float((-2 * cosine) / a0),
            b2: Float((1 - alpha * amplitude) / a0),
            a1: Float((-2 * cosine) / a0),
            a2: Float((1 - alpha / amplitude) / a0)
        )
    }
}

private struct MoumusicBiquadState {
    var z1: Float = 0
    var z2: Float = 0
    static let zero = MoumusicBiquadState()
}
