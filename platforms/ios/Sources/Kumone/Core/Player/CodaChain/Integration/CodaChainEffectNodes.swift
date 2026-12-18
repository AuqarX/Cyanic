@preconcurrency import AVFoundation
import AudioToolbox
import Foundation

// Cyanic's user audio processing on the CodaChain: the 10-band
// equalizer, left/right balance and vocal separation that used to
// ride the retired EngineAudioPlayer chain, re-hosted as engine
// nodes the decks insert between the rate node and the master
// limiter (`CodaChainEngine.effectNodeFactory`). The DSP math is
// unchanged — `MoumusicEqualizer.applyEngineDSP` — only the host
// moved from scheduled-buffer preprocessing to a render-time
// in-process audio unit, so processing follows every deck
// (including the AutoMix standby deck) with no chain switch.

/// Builds fresh effect nodes per deck player and keeps the live
/// EQ nodes in sync with `MoumusicEqualizer.shared`.
@MainActor
final class CodaChainEffectNodeFactory {
    static let shared = CodaChainEffectNodeFactory()

    private var liveEqualizers: [WeakEqualizer] = []
    private var observing = false

    private final class WeakEqualizer {
        weak var node: AVAudioUnitEQ?
        init(_ node: AVAudioUnitEQ) { self.node = node }
    }

    /// Nodes for one deck player, in signal order: vocal/balance
    /// first (as the old chain applied it before the EQ node),
    /// then the user EQ. The vocal unit is always present — it
    /// passes audio through untouched at neutral settings — so
    /// balance/vocal changes take effect live with no reload.
    func makeNodes() -> [AVAudioNode] {
        let vocal = CyanicVocalBalanceAudioUnit.makeNode()
        let equalizer = AVAudioUnitEQ(
            numberOfBands: MoumusicEqualizer.bandFrequencies.count)
        for (index, band) in equalizer.bands.enumerated() {
            band.filterType = .parametric
            band.frequency = Float(MoumusicEqualizer.bandFrequencies[index])
            band.bandwidth = 1.4
            band.gain = 0
            band.bypass = false
        }
        liveEqualizers.append(WeakEqualizer(equalizer))
        liveEqualizers.removeAll { $0.node == nil }
        applyEqualizerState(to: equalizer)
        beginObservingIfNeeded()
        return [vocal, equalizer]
    }

    /// Re-applies the current EQ state to every live node. Called
    /// by the observation loop and by the player's processing
    /// refresh hook.
    func syncEqualizers() {
        liveEqualizers.removeAll { $0.node == nil }
        for entry in liveEqualizers {
            if let node = entry.node { applyEqualizerState(to: node) }
        }
    }

    private func applyEqualizerState(to node: AVAudioUnitEQ) {
        let equalizer = MoumusicEqualizer.shared
        node.bypass = !equalizer.isEnabled || equalizer.isFlat
        node.globalGain = Float(equalizer.preampGain)
        for (index, band) in node.bands.enumerated()
        where index < equalizer.bandGains.count {
            band.gain = Float(equalizer.bandGains[index])
        }
    }

    private func beginObservingIfNeeded() {
        guard !observing else { return }
        observing = true
        observeEqualizer()
    }

    private func observeEqualizer() {
        withObservationTracking {
            let equalizer = MoumusicEqualizer.shared
            _ = equalizer.isEnabled
            _ = equalizer.bandGains
            _ = equalizer.preampGain
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncEqualizers()
                self.observeEqualizer()
            }
        }
    }
}

/// In-process effect unit wrapping `MoumusicEqualizer`'s
/// balance/vocal DSP. Parameters are read per render block from
/// the equalizer's lock-protected snapshot, so slider moves are
/// audible immediately; at neutral settings the unit is a
/// straight copy.
final class CyanicVocalBalanceAudioUnit: AUAudioUnit {
    private static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: 0x6379_7663, // 'cyvc'
        componentManufacturer: 0x6379_6E65, // 'cyne'
        componentFlags: 0,
        componentFlagsMask: 0)

    private static var registered = false

    @MainActor
    static func makeNode() -> AVAudioUnitEffect {
        if !registered {
            AUAudioUnit.registerSubclass(
                CyanicVocalBalanceAudioUnit.self,
                as: componentDescription,
                name: "Cyanic Vocal Balance",
                version: 1)
            registered = true
        }
        return AVAudioUnitEffect(audioComponentDescription: componentDescription)
    }

    private var inputBus: AUAudioUnitBus
    private var outputBus: AUAudioUnitBus
    private var _inputBusses: AUAudioUnitBusArray!
    private var _outputBusses: AUAudioUnitBusArray!

    // Render-thread state, sized in allocateRenderResources.
    private var scratch: UnsafeMutablePointer<Float>?
    private var scratchCapacity = 0
    private var hpState: Float = 0
    private var hpPreviousInput: Float = 0
    private var hpCoefficient: Float = 0

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        inputBus = try AUAudioUnitBus(format: format)
        outputBus = try AUAudioUnitBus(format: format)
        try super.init(componentDescription: componentDescription, options: options)
        _inputBusses = AUAudioUnitBusArray(
            audioUnit: self, busType: .input, busses: [inputBus])
        _outputBusses = AUAudioUnitBusArray(
            audioUnit: self, busType: .output, busses: [outputBus])
    }

    deinit { scratch?.deallocate() }

    override var inputBusses: AUAudioUnitBusArray { _inputBusses }
    override var outputBusses: AUAudioUnitBusArray { _outputBusses }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        let frames = max(Int(maximumFramesToRender), 4096)
        if scratchCapacity < frames * 2 {
            scratch?.deallocate()
            scratch = .allocate(capacity: frames * 2)
            scratchCapacity = frames * 2
        }
        hpState = 0
        hpPreviousInput = 0
        hpCoefficient = MoumusicEqualizer.vocalHighPassCoefficient(
            sampleRate: outputBus.format.sampleRate)
    }

    override func deallocateRenderResources() {
        super.deallocateRenderResources()
        scratch?.deallocate()
        scratch = nil
        scratchCapacity = 0
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        { [weak self] _, timestamp, frameCount, _, outputData, _, pullInputBlock in
            guard let self, let pullInputBlock else {
                return kAudioUnitErr_NoConnection
            }
            var pullFlags: AudioUnitRenderActionFlags = []
            let status = pullInputBlock(
                &pullFlags, timestamp, 0, frameCount, outputData)
            guard status == noErr else { return status }

            let parameters = MoumusicEqualizer.shared.processingParameters()
            guard parameters.vocalSteps != 0 || parameters.balance != 0 else {
                return noErr
            }
            let buffers = UnsafeMutableAudioBufferListPointer(outputData)
            guard buffers.count >= 2,
                  let leftRaw = buffers[0].mData,
                  let rightRaw = buffers[1].mData,
                  let scratch = self.scratch else { return noErr }
            let frames = Int(frameCount)
            guard frames * 2 <= self.scratchCapacity else { return noErr }
            var hpState = self.hpState
            var hpPreviousInput = self.hpPreviousInput
            MoumusicEqualizer.applyEngineDSP(
                left: leftRaw.assumingMemoryBound(to: Float.self),
                right: rightRaw.assumingMemoryBound(to: Float.self),
                frames: frames,
                balance: parameters.balance,
                vocalSteps: parameters.vocalSteps,
                hpCoefficient: self.hpCoefficient,
                hpState: &hpState,
                hpPreviousInput: &hpPreviousInput,
                scratch: scratch)
            self.hpState = hpState
            self.hpPreviousInput = hpPreviousInput
            return noErr
        }
    }
}
