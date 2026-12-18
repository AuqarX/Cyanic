import Accelerate
import AVFoundation
import Foundation
import MediaToolbox
import Synchronization

/// Real-time band levels pulled out of the playing audio.
///
/// `AVPlayer` exposes no metering, so we splice an `MTAudioProcessingTap` into
/// the player item's audio mix and run a small FFT on the PCM it hands us. The
/// tap runs on a real-time audio thread: everything it touches below is
/// preallocated, lock-free and allocation-free.
///
/// Not every track can be tapped — an audio mix needs a resolved `AVAssetTrack`,
/// and a source server that refuses byte-range requests never produces one. See
/// `tapState`, which callers use to decide between real levels, holding still,
/// and the decorative fallback.
@MainActor
final class AudioSpectrum {
    static let shared = AudioSpectrum()

    /// Number of frequency bands published to the UI. Read from the audio thread
    /// too, so it stays outside the actor's isolation.
    nonisolated static let bandCount = 4

    /// Replaced for each new item rather than cleared.
    ///
    /// The outgoing track's tap keeps running until its player item is actually
    /// swapped out, so clearing the store in place doesn't work: the old tap
    /// simply writes the old track's levels straight back, and the bars show the
    /// previous song for a moment as the new one starts. Handing the new item a
    /// fresh store leaves the old tap writing to one nobody reads, which it
    /// keeps alive on its own until it is finalized.
    private var store: SpectrumStore

    /// The store the engine feed writes to. Kept in a box so
    /// the feed closure installed once at chain setup follows
    /// the per-track store swaps in `beginPreparing` instead
    /// of writing to the store it captured — capturing the
    /// store directly froze the bars after the first track
    /// change, because every later track's samples landed in
    /// a store nobody read.
    private let feedBox = SpectrumFeedBox()
    /// Posted when the effective analysis state flips (foreground ×
    /// bars visibility), so the engine chain can install or remove
    /// its mixer tap to match.
    static let analysisStateDidChangeNotification =
        Notification.Name("AudioSpectrum.analysisStateDidChange")

    private var appInForeground = true
    private var animatingBarsCount = 0
    private var backdropObserverCount = 0
    /// Effective FFT state; mirrors the store's switch so a fresh
    /// store (created per track) inherits it.
    private var analysisEnabled = false
    /// FFT-only effective state (foreground × bars). Kept apart
    /// from `analysisEnabled` (which also covers backdrop
    /// observation) so the bars' FFT gating is unchanged by the
    /// backdrop: the FFT runs exactly when it ran before.
    private var fftAnalysisEnabled = false
    private var backdropAnalysisEnabled = false

    /// Backdrop spectrum pipeline (MeloX's three-band envelope
    /// follower). The analyzer outlives per-track stores, exactly
    /// like MeloX's deck-owned analyzer; stores only feed it.
    private let sharedSpectrum = SharedPlaybackAudioSpectrum()
    private let backdropAnalyzer: PlaybackAudioSpectrumAnalyzer

    private init() {
        backdropAnalyzer = PlaybackAudioSpectrumAnalyzer(
            sharedSpectrum: sharedSpectrum)
        store = SpectrumStore(
            fftEnabled: false,
            backdropEnabled: false,
            backdropAnalyzer: backdropAnalyzer)
        feedBox.set(store)
    }

    /// Read-only access to the backdrop spectrum for the player
    /// backdrop's per-frame reads.
    var backdropSpectrum: SharedPlaybackAudioSpectrum { sharedSpectrum }

    /// FFT gate, part one: the app must be in the foreground. The
    /// bars are invisible on the lock screen, so analysis stops
    /// entirely in the background (the EQ sharing the AVPlayer tap
    /// keeps processing; the engine tap is removed outright).
    func setAppInForeground(_ foreground: Bool) {
        appInForeground = foreground
        applyEffectiveAnalysisState()
    }

    /// FFT gate, part two: at least one spectrum-bars view must be
    /// animating. Bars live in track rows, so a foreground session
    /// spent on pages without the current row (or with the player
    /// closed on a page that has none) runs no FFT at all.
    func noteBarsAnimating(_ delta: Int) {
        animatingBarsCount = max(0, animatingBarsCount + delta)
        applyEffectiveAnalysisState()
    }

    /// Backdrop gate: the player backdrop's audio response needs
    /// spectrum data while it is on screen. Counted like the bars
    /// gate so overlapping observers compose.
    func beginBackdropObservation() {
        backdropObserverCount += 1
        applyEffectiveAnalysisState()
    }

    func endBackdropObservation() {
        backdropObserverCount = max(0, backdropObserverCount - 1)
        applyEffectiveAnalysisState()
    }

    private func applyEffectiveAnalysisState() {
        let fftEffective = appInForeground && animatingBarsCount > 0
        let backdropEffective =
            appInForeground && backdropObserverCount > 0
        let effective = fftEffective || backdropEffective

        // The store flags and the shared spectrum track their own
        // gates even when the combined state doesn't flip (bars
        // on, backdrop joins: no tap change, but the backdrop
        // feed must start).
        fftAnalysisEnabled = fftEffective
        backdropAnalysisEnabled = backdropEffective
        store.setAnalysisEnabled(fftEffective)
        store.setBackdropEnabled(backdropEffective)
        sharedSpectrum.setEnabled(backdropEffective)

        guard effective != analysisEnabled else { return }
        analysisEnabled = effective
        NotificationCenter.default.post(
            name: Self.analysisStateDidChangeNotification, object: self)
    }

    /// True while any analysis is actually running (foreground +
    /// bars visible or backdrop observing). The engine chain
    /// installs its mixer tap only while this holds, so the tap
    /// now also serves the backdrop's spectrum feed.
    var isAnalysisEnabled: Bool { analysisEnabled }

    /// True while the tap is actually delivering samples for the current track.
    var isLive: Bool { store.isLive }

    /// What is known about the current track's tap.
    ///
    /// Three states rather than a flag, because there is a stretch after the
    /// user hits play where the answer isn't known yet: the track's URL is still
    /// being resolved. Treating that as "untappable" flashes the decorative
    /// animation for a moment right as a song starts, and treating it as
    /// "tapped" would freeze the previous track's last frame under it.
    enum TapState {
        /// Nothing playing.
        case idle
        /// Resolving the source; it isn't known yet whether it can be tapped.
        case preparing
        /// A tap is attached. `isLive` says whether samples have arrived yet.
        case tapped
        /// This source can't be tapped — the decorative fallback belongs here.
        case untappable
    }

    private(set) var tapState: TapState = .idle

    /// Latest level for one band, already smoothed and normalized to `0...1`.
    /// A single pointer read — cheap enough to call per bar, per frame.
    func level(at index: Int) -> Float {
        store.level(at: index)
    }


    /// Builds the audio mix that feeds this analyzer.
    ///
    /// - Returns: `nil` when the track can't be tapped, in which case the caller
    ///   should play the item as-is and let the UI fall back.
    func makeAudioMix(for track: AVAssetTrack) -> AVAudioMix? {
        guard let tap = store.makeTap() else { return nil }
        let params = AVMutableAudioMixInputParameters(track: track)
        params.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        tapState = .tapped
        return mix
    }

    /// Call as soon as a track is chosen — before its URL is resolved — so the
    /// bars hold still instead of falling back while the answer is unknown.
    func beginPreparing() {
        tapState = .preparing
        // MeloX resets its analyzer on a deck switch so the new
        // track's backdrop starts from silence instead of the
        // previous track's envelope. The reset is posted, not
        // applied here: the outgoing tap may still be feeding
        // the analyzer on the audio thread, which applies the
        // reset itself at its next buffer.
        backdropAnalyzer.requestReset()
        store = SpectrumStore(
            fftEnabled: fftAnalysisEnabled,
            backdropEnabled: backdropAnalysisEnabled,
            backdropAnalyzer: backdropAnalyzer,
            backdropPreparedSampleRate: store.backdropPreparedSampleRate,
            backdropPreparedChannelCount:
                store.backdropPreparedChannelCount)
        feedBox.set(store)
    }

    /// The engine feed closure, built once and reused
    /// across tap install/remove cycles (heat fix H13):
    /// the chain installs it only while analysis is
    /// enabled and removes it (`sampleSink = nil`) when
    /// the gate closes, so the mixer tap truly uninstalls
    /// instead of waking the render thread ~43×/s to
    /// discover the gate is shut. The closure writes
    /// through `feedBox`, so reuse across cycles keeps
    /// following the per-track store swaps.
    private var cachedEngineFeed: (@Sendable (AVAudioPCMBuffer) -> Void)?

    func engineTapFeed() -> @Sendable (AVAudioPCMBuffer) -> Void {
        if let cachedEngineFeed { return cachedEngineFeed }
        let feed = makeEngineTapFeed()
        cachedEngineFeed = feed
        return feed
    }

    /// Engine-chain twin of `makeAudioMix`: hands the AVAudioEngine mixer
    /// tap a feed closure and marks the track tapped. The closure writes
    /// through `feedBox`, so it always lands in the current track's
    /// store even though the chain installs it once at setup and
    /// `beginPreparing` swaps stores per track.
    func makeEngineTapFeed() -> @Sendable (AVAudioPCMBuffer) -> Void {
        let fresh = SpectrumStore(
            fftEnabled: fftAnalysisEnabled,
            backdropEnabled: backdropAnalysisEnabled,
            backdropAnalyzer: backdropAnalyzer,
            backdropPreparedSampleRate: store.backdropPreparedSampleRate,
            backdropPreparedChannelCount:
                store.backdropPreparedChannelCount)
        store = fresh
        feedBox.set(fresh)
        tapState = .tapped
        return { [feedBox] buffer in feedBox.process(buffer) }
    }

    /// Call once it's settled that this source can't be tapped.
    func markUntappable() {
        tapState = .untappable
        store.reset()
    }

    /// Call when playback stops entirely.
    func markIdle() {
        tapState = .idle
        store.reset()
    }

    /// Silences the bands without forgetting that the current item is tapped —
    /// pausing shouldn't make a tapped track look untappable when it resumes.
    func reset() {
        store.reset()
    }
}

// MARK: - Lock-free store shared with the audio thread

/// Thread-safe holder for the store the engine feed currently
/// writes to. The feed runs on the render thread; the lock is
/// held only long enough to read the reference, and the store
/// itself stays allocation-free per buffer.
private final class SpectrumFeedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: SpectrumStore?

    func set(_ store: SpectrumStore) {
        lock.lock()
        current = store
        lock.unlock()
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let store = current
        lock.unlock()
        store?.processEngineBuffer(buffer)
    }
}

/// Backing storage for the tap. Held by `AudioSpectrum` on the main actor and by
/// the tap's `clientInfo` on the audio thread; every field it exposes is a plain
/// `Float` slot, so a torn read costs at most one slightly stale bar.
private final class SpectrumStore: @unchecked Sendable {
    /// FFT window. 512 samples ≈ 12ms at 44.1kHz — fast enough to feel reactive,
    /// long enough to resolve bass.
    private static let fftSize = 512
    private static let log2n = vDSP_Length(9)   // 2^9 == 512
    private static let binCount = fftSize / 2

    /// Published band levels, written by the audio thread, read by the UI.
    private let levels: UnsafeMutablePointer<Float>
    /// Whether the tap has produced audio recently.
    private let liveFlag: UnsafeMutablePointer<Int32>
    /// FFT analysis switch (1 = analyze). The app clears it in
    /// the background: the bars are invisible there, and running
    /// ~86 FFTs/s on the audio thread only heats the device.
    /// EQ processing runs ahead of analysis in the tap and is
    /// unaffected.
    private let analysisEnabledFlag: UnsafeMutablePointer<Int32>
    /// Backdrop spectrum switch (1 = feed the analyzer). Mirrors
    /// the shared spectrum's enabled state so the audio thread
    /// can skip the feed without touching the analyzer.
    private let backdropEnabledFlag: UnsafeMutablePointer<Int32>
    /// MeloX backdrop analyzer, shared across per-track stores.
    /// Its `process` paths only touch preallocated state (see
    /// PlaybackAudioSpectrumAnalyzer), so feeding it from the
    /// audio thread keeps the tap's no-allocation rule.
    private let backdropAnalyzer: PlaybackAudioSpectrumAnalyzer
    /// Format last posted to the shared analyzer, carried
    /// across per-track stores. Posting is allocation-free
    /// and the audio thread applies it, but a redundant post
    /// would still zero the follower mid-track, so posts
    /// happen only on a real format change — an
    /// unconditional post in `adopt` would reset the
    /// envelope while the outgoing track's tap is still
    /// draining into the same analyzer.
    ///
    /// Packed into one atomic (sample-rate bit pattern in
    /// the low 32 bits is not enough for a Double, so the
    /// rate rides as whole hertz like the analyzer's own
    /// pending format; channel count in the high bits):
    /// written on tap/render threads, read on the main
    /// actor when a fresh store inherits the format, and a
    /// torn pair would seed the new store with a mismatched
    /// format and post a redundant reset mid-track.
    private let backdropPreparedFormat: Atomic<UInt64>

    var backdropPreparedSampleRate: Double {
        Double(
            UInt32(
                truncatingIfNeeded:
                    backdropPreparedFormat.load(ordering: .acquiring)
            )
        )
    }

    var backdropPreparedChannelCount: Int {
        Int(
            UInt32(
                truncatingIfNeeded:
                    backdropPreparedFormat.load(ordering: .acquiring) >> 32
            )
        )
    }

    /// Scratch buffers — preallocated because the audio thread must not malloc.
    private let window: UnsafeMutablePointer<Float>
    private let mono: UnsafeMutablePointer<Float>
    private let ring: UnsafeMutablePointer<Float>
    private var ringFill = 0
    /// Frames seen since the last FFT ran (heat fix
    /// H14): analysis runs on the latest 512-sample
    /// block at most 30×/s instead of every block of
    /// every buffer (~86 FFT/s); the accumulated frame
    /// count feeds `analyze` as its elapsed time so the
    /// envelope/window time constants stay calibrated.
    private var framesSinceFFT = 0
    private let realp: UnsafeMutablePointer<Float>
    private let imagp: UnsafeMutablePointer<Float>
    private let magnitudes: UnsafeMutablePointer<Float>
    private let fftSetup: FFTSetup?

    /// Source format, learned in the tap's prepare callback.
    private var sampleRate: Double = 44_100
    private var channelCount = 2
    private var isInterleaved = true

    /// Band definitions resolved to bin indices for the current sample rate.
    private let binLo: UnsafeMutablePointer<Int32>
    private let binHi: UnsafeMutablePointer<Int32>
    /// Current window edges in dB, tracking the level this band is producing.
    private let windowHiDB: UnsafeMutablePointer<Float>
    private let windowLoDB: UnsafeMutablePointer<Float>

    init(
        fftEnabled: Bool,
        backdropEnabled: Bool,
        backdropAnalyzer: PlaybackAudioSpectrumAnalyzer,
        backdropPreparedSampleRate: Double = 0,
        backdropPreparedChannelCount: Int = 0
    ) {
        let n = Self.fftSize
        self.backdropAnalyzer = backdropAnalyzer
        self.backdropPreparedFormat = Atomic(
            Self.packPreparedFormat(
                sampleRate: backdropPreparedSampleRate,
                channelCount: backdropPreparedChannelCount
            )
        )
        levels = .allocate(capacity: AudioSpectrum.bandCount)
        levels.initialize(repeating: 0, count: AudioSpectrum.bandCount)
        liveFlag = .allocate(capacity: 1)
        liveFlag.initialize(to: 0)
        analysisEnabledFlag = .allocate(capacity: 1)
        analysisEnabledFlag.initialize(to: fftEnabled ? 1 : 0)
        backdropEnabledFlag = .allocate(capacity: 1)
        backdropEnabledFlag.initialize(to: backdropEnabled ? 1 : 0)
        window = .allocate(capacity: n)
        mono = .allocate(capacity: n)
        ring = .allocate(capacity: n)
        ring.initialize(repeating: 0, count: n)
        realp = .allocate(capacity: Self.binCount)
        imagp = .allocate(capacity: Self.binCount)
        magnitudes = .allocate(capacity: Self.binCount)
        binLo = .allocate(capacity: AudioSpectrum.bandCount)
        binHi = .allocate(capacity: AudioSpectrum.bandCount)
        windowHiDB = .allocate(capacity: AudioSpectrum.bandCount)
        windowLoDB = .allocate(capacity: AudioSpectrum.bandCount)
        fftSetup = vDSP_create_fftsetup(Self.log2n, FFTRadix(kFFTRadix2))
        vDSP_hann_window(window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        // Seeded for the common rate; `adopt(format:)` corrects it if the source
        // turns out to be 48kHz or Hi-Res.
        for i in 0..<AudioSpectrum.bandCount {
            let band = Self.bandEdges[i]
            let binWidth = Float(44_100) / Float(n)
            binLo[i] = Int32(max(1, Int(band.low / binWidth)))
            binHi[i] = Int32(min(Self.binCount - 1, Int(band.high / binWidth)))
            windowHiDB[i] = band.ceilingDB
            windowLoDB[i] = band.floorDB
        }
    }

    deinit {
        levels.deallocate()
        liveFlag.deallocate()
        analysisEnabledFlag.deallocate()
        backdropEnabledFlag.deallocate()
        window.deallocate()
        mono.deallocate()
        ring.deallocate()
        realp.deallocate()
        imagp.deallocate()
        magnitudes.deallocate()
        binLo.deallocate()
        binHi.deallocate()
        windowHiDB.deallocate()
        windowLoDB.deallocate()
        if let fftSetup { vDSP_destroy_fftsetup(fftSetup) }
    }

    var isLive: Bool { liveFlag.pointee != 0 }

    func setAnalysisEnabled(_ enabled: Bool) {
        analysisEnabledFlag.pointee = enabled ? 1 : 0
        if !enabled { liveFlag.pointee = 0 }
    }

    func setBackdropEnabled(_ enabled: Bool) {
        backdropEnabledFlag.pointee = enabled ? 1 : 0
    }

    private static func packPreparedFormat(
        sampleRate: Double,
        channelCount: Int
    ) -> UInt64 {
        let rateHz = UInt32(
            clamping: Int(
                min(
                    max(
                        sampleRate.isFinite
                            ? sampleRate.rounded()
                            : 0,
                        0
                    ),
                    Double(UInt32.max)
                )
            )
        )
        return UInt64(rateHz)
            | UInt64(UInt32(clamping: channelCount)) << 32
    }

    private func prepareBackdropAnalyzerIfNeeded(
        sampleRate newRate: Double, channelCount newChannelCount: Int
    ) {
        guard newRate != backdropPreparedSampleRate
            || newChannelCount != backdropPreparedChannelCount else {
            return
        }
        backdropPreparedFormat.store(
            Self.packPreparedFormat(
                sampleRate: newRate,
                channelCount: newChannelCount
            ),
            ordering: .releasing
        )
        backdropAnalyzer.requestFormat(
            sampleRate: newRate, channelCount: newChannelCount)
    }

    func level(at index: Int) -> Float {
        guard index >= 0, index < AudioSpectrum.bandCount else { return 0 }
        return levels[index]
    }

    func reset() {
        for i in 0..<AudioSpectrum.bandCount {
            levels[i] = 0
            // Start each track from the calibrated window rather than inheriting
            // the last one's loudness.
            let band = Self.bandEdges[i]
            windowHiDB[i] = band.ceilingDB
            windowLoDB[i] = band.floorDB
        }
        ringFill = 0
        framesSinceFFT = 0
        liveFlag.pointee = 0
    }

    // MARK: Tap plumbing

    func makeTap() -> MTAudioProcessingTap? {
        // The tap holds an unmanaged +1 reference; `finalize` gives it back.
        let retained = Unmanaged.passRetained(self)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: UnsafeMutableRawPointer(retained.toOpaque()),
            init: { _, clientInfo, storageOut in storageOut.pointee = clientInfo },
            finalize: { tap in
                Unmanaged<SpectrumStore>
                    .fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, format in
                let store = Unmanaged<SpectrumStore>
                    .fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                store.adopt(format: format.pointee)
                MoumusicEqualizer.shared.prepare(with: format.pointee)
            },
            // Deliberately no unprepare: on a track change the outgoing tap tears
            // down after the incoming one is already feeding us, so clearing here
            // would blank the new track's first frames. `PlayerService` resets
            // explicitly at the points where silence is actually correct.
            unprepare: nil,
            process: { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
                let status = MTAudioProcessingTapGetSourceAudio(
                    tap, numberFrames, bufferListInOut, flagsOut, nil, numberFramesOut)
                guard status == noErr else { return }
                // Beans-Music's ten-band equalizer is inserted into the same
                // processing tap as the spectrum meter. AVPlayer supports one
                // tap per track, so chaining it here keeps both features active
                // without replacing Moumusic's existing analyzer.
                MoumusicEqualizer.shared.process(
                    bufferList: bufferListInOut,
                    frameCount: Int(numberFramesOut.pointee)
                )
                let store = Unmanaged<SpectrumStore>
                    .fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                store.process(bufferListInOut, frames: Int(numberFramesOut.pointee))
            }
        )

        var tap: MTAudioProcessingTap?
        let err = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        guard err == noErr, let tap else {
            // `finalize:` will never run, so hand the retain back by hand.
            retained.release()
            return nil
        }
        return tap
    }

    private func adopt(format: AudioStreamBasicDescription) {
        sampleRate = format.mSampleRate > 0 ? format.mSampleRate : 44_100
        channelCount = max(1, Int(format.mChannelsPerFrame))
        isInterleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        // Posts the format to the analyzer; the audio thread
        // applies it at its next buffer, so this callback
        // never writes analyzer state while a draining tap
        // is still feeding it.
        prepareBackdropAnalyzerIfNeeded(
            sampleRate: sampleRate, channelCount: channelCount)

        // Resolve each band to bin indices once, here, so the process callback
        // touches nothing but plain buffers — iterating a Swift array of tuples
        // on a real-time thread risks retain traffic and lazy-init locks.
        let binWidth = Float(sampleRate) / Float(Self.fftSize)
        for i in 0..<AudioSpectrum.bandCount {
            let band = Self.bandEdges[i]
            binLo[i] = Int32(max(1, Int(band.low / binWidth)))
            binHi[i] = Int32(min(Self.binCount - 1, Int(band.high / binWidth)))
            windowHiDB[i] = band.ceilingDB
            windowLoDB[i] = band.floorDB
        }
    }

    // MARK: Audio-thread analysis

    /// Frequency bands, each with its own dB window.
    ///
    /// Music falls off steeply with frequency — measured across tracks, presence
    /// sits some 30dB under bass — so one shared window would peg the low bars and
    /// leave the high ones flat on the floor. The windows below were calibrated
    /// from real material so every bar spends its time in the visible middle.
    private static let bandEdges: [(low: Float, high: Float, floorDB: Float, ceilingDB: Float)] = [
        (60, 250, -44, -20),
        (250, 800, -46, -26),
        (800, 2_500, -62, -36),
        (2_500, 8_000, -72, -50),
    ]

    /// Envelope time constants in seconds: rise fast so transients register,
    /// fall slowly so the bars read as motion rather than flicker. A slow release
    /// smears beats together and the bars stop reading as movement at all.
    private static let attackSeconds: Float = 0.03
    private static let releaseSeconds: Float = 0.16

    /// Each band's window tracks both edges of the level it actually sees.
    ///
    /// A fixed window can't serve both a sparse acoustic mix and a dense,
    /// heavily-limited one. The loud mix doesn't merely sit higher — it barely
    /// moves, riding a few dB under its limiter, so any window wide enough for
    /// the acoustic track renders it as four motionless bars. Tracking both
    /// edges lets the window slide *and* close in, so a small dynamic range is
    /// spread across the full height instead of vanishing.
    ///
    /// How fast the window closes back in once the extremes stop arriving. Slow
    /// enough that the window describes the passage, not the current beat.
    private static let windowRelaxDBPerSecond: Float = 1.0

    /// How fast each edge reaches out to a new extreme. Snapping to the exact
    /// min/max instead lets one freak-quiet frame set the floor tens of dB below
    /// anything the music does, and the window then describes that outlier for
    /// the rest of the song. The lower edge is the more exposed of the two, so
    /// it moves more cautiously.
    private static let windowRiseSeconds: Float = 0.15
    private static let windowFallSeconds: Float = 0.5

    /// Never let the window close below this, or a quiet passage gets stretched
    /// until its noise floor looks like music.
    private static let minWindowDB: Float = 6

    /// Nor let it open wider than this. Without a cap, one outlier sets an edge
    /// that takes minutes to relax back, and everything in between reads flat.
    private static let maxWindowDB: Float = 42

    /// Frames below this carry no signal at all — digital silence lands near
    /// -180dB. They must not touch the window, or leading silence drags its
    /// floor to the numeric bottom and the whole track plays out against it.
    private static let noSignalDB: Float = -95

    /// A band whose upper edge sits below this reads as silence.
    private static let silenceDB: Float = -70


    /// Engine-chain analysis entry: the mixer tap delivers non-interleaved
    /// float buffers at the graph's sample rate. Mixes the first two
    /// channels to mono and runs the same FFT/envelope analysis as the
    /// MTAudioProcessingTap path. Runs on the render thread; like
    /// `process`, it touches only preallocated buffers.
    func processEngineBuffer(_ buffer: AVAudioPCMBuffer) {
        let fftEnabled = analysisEnabledFlag.pointee != 0
        let backdropEnabled = backdropEnabledFlag.pointee != 0
        guard fftEnabled || backdropEnabled else { return }
        guard buffer.frameLength > 0,
              let channels = buffer.floatChannelData else { return }
        let rate = buffer.format.sampleRate
        let bufferChannelCount = Int(buffer.format.channelCount)
        // Adopt on any format drift, including the first
        // buffer at this store's default rate (44.1 kHz
        // stereo matches the seeded values, so rate alone
        // would skip adoption and leave the analyzer
        // unformatted) and channel-only changes.
        if rate > 0,
           rate != sampleRate
               || bufferChannelCount != channelCount
               || backdropPreparedSampleRate != rate
               || backdropPreparedChannelCount
                   != max(bufferChannelCount, 1) {
            adoptEngineFormat(
                sampleRate: rate,
                channelCount: bufferChannelCount)
        }
        if backdropEnabled {
            backdropAnalyzer.process(buffer: buffer)
        }
        guard fftEnabled else { return }
        let available = Int(buffer.frameLength)
        let n = Self.fftSize
        // H14: analyze only the latest block, at most
        // 30×/s. The bars render at 30 fps, so per-block
        // FFTs (~86/s) bought nothing visible; the
        // envelope advances by the accumulated frames
        // instead, keeping its time constants exact.
        framesSinceFFT += available
        guard available >= n,
              framesSinceFFT >= fftFrameInterval else { return }
        let elapsedFrames = framesSinceFFT
        framesSinceFFT = 0
        let offset = available - n
        if buffer.format.isInterleaved, bufferChannelCount >= 2 {
            // Interleaved float has a single channel pointer; mix
            // the first two channels out of the stride.
            let base = channels[0].advanced(by: offset * bufferChannelCount)
            vDSP_vadd(base, vDSP_Stride(bufferChannelCount),
                      base.advanced(by: 1), vDSP_Stride(bufferChannelCount),
                      ring, 1, vDSP_Length(n))
            var half: Float = 0.5
            vDSP_vsmul(ring, 1, &half, ring, 1, vDSP_Length(n))
        } else if bufferChannelCount >= 2 {
            vDSP_vadd(channels[0].advanced(by: offset), 1,
                      channels[1].advanced(by: offset), 1,
                      ring, 1, vDSP_Length(n))
            var half: Float = 0.5
            vDSP_vsmul(ring, 1, &half, ring, 1, vDSP_Length(n))
        } else {
            memcpy(ring, channels[0].advanced(by: offset),
                   n * MemoryLayout<Float>.size)
        }
        analyze(blockFrames: elapsedFrames)
    }

    /// Frames between FFT runs at the current sample
    /// rate (30 FFT/s cap, H14).
    private var fftFrameInterval: Int {
        max(Int(sampleRate / 30), Self.fftSize)
    }

    /// Re-resolves band bins for the engine graph's sample rate (the tap
    /// path's `adopt(format:)` twin, without the ASBD channel bookkeeping
    /// the engine path does not need).
    private func adoptEngineFormat(
        sampleRate newRate: Double, channelCount newChannelCount: Int
    ) {
        sampleRate = newRate
        channelCount = max(newChannelCount, 1)
        // Runs once per graph format change, on the render
        // thread; posting the format is allocation-free and
        // the analyzer applies it inside `process(buffer:)`
        // below, never per buffer beyond the change itself.
        prepareBackdropAnalyzerIfNeeded(
            sampleRate: newRate,
            channelCount: max(newChannelCount, 1))
        let binWidth = Float(sampleRate) / Float(Self.fftSize)
        for i in 0..<AudioSpectrum.bandCount {
            let band = Self.bandEdges[i]
            binLo[i] = Int32(max(1, Int(band.low / binWidth)))
            binHi[i] = Int32(min(Self.binCount - 1, Int(band.high / binWidth)))
            windowHiDB[i] = band.ceilingDB
            windowLoDB[i] = band.floorDB
        }
    }

    fileprivate func process(_ bufferList: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        let fftEnabled = analysisEnabledFlag.pointee != 0
        let backdropEnabled = backdropEnabledFlag.pointee != 0
        guard fftEnabled || backdropEnabled else { return }
        guard frames > 0 else { return }
        if backdropEnabled {
            backdropAnalyzer.process(
                bufferList: bufferList, frameCount: frames)
        }
        guard fftEnabled else { return }
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        guard let first = abl.first, let raw = first.mData else { return }

        let n = Self.fftSize
        let src = raw.bindMemory(to: Float.self,
                                 capacity: Int(first.mDataByteSize) / MemoryLayout<Float>.size)
        let floatCount = Int(first.mDataByteSize) / MemoryLayout<Float>.size
        let available = isInterleaved && channelCount > 1
            ? min(frames, floatCount / channelCount)
            : min(frames, floatCount)
        guard available > 0 else { return }

        // H14: analyze only the latest block, at most
        // 30×/s (the bars render at 30 fps). The tap can
        // hand us far more than one window at a time;
        // analyzing only the first block would drop most
        // of the audio and stretch every time constant
        // by however many blocks went unread — so the
        // envelope instead advances by the accumulated
        // frame count, keeping its time constants exact
        // while the FFT itself runs on the freshest
        // samples.
        framesSinceFFT += available
        guard available >= n,
              framesSinceFFT >= fftFrameInterval else { return }
        let elapsedFrames = framesSinceFFT
        framesSinceFFT = 0
        let offset = available - n
        if isInterleaved, channelCount > 1 {
            let base = src.advanced(by: offset * channelCount)
            vDSP_vadd(base, vDSP_Stride(channelCount),
                      base.advanced(by: 1), vDSP_Stride(channelCount),
                      ring, 1, vDSP_Length(n))
            var half: Float = 0.5
            vDSP_vsmul(ring, 1, &half, ring, 1, vDSP_Length(n))
        } else {
            memcpy(ring, src.advanced(by: offset), n * MemoryLayout<Float>.size)
        }
        analyze(blockFrames: elapsedFrames)
    }

    /// One FFT over `ring`, folded into the published levels.
    private func analyze(blockFrames: Int) {
        guard let fftSetup else { return }
        let n = Self.fftSize
        let take = blockFrames

        vDSP_vmul(ring, 1, window, 1, mono, 1, vDSP_Length(n))

        var split = DSPSplitComplex(realp: realp, imagp: imagp)
        mono.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { ptr in
            vDSP_ctoz(ptr, 2, &split, 1, vDSP_Length(n / 2))
        }
        vDSP_fft_zrip(fftSetup, &split, 1, Self.log2n, FFTDirection(FFT_FORWARD))
        vDSP_zvabs(&split, 1, magnitudes, 1, vDSP_Length(Self.binCount))

        // vDSP's real FFT returns doubled magnitudes; scale back before dB.
        var scale: Float = 1.0 / Float(2 * n)
        vDSP_vsmul(magnitudes, 1, &scale, magnitudes, 1, vDSP_Length(Self.binCount))

        var sawSignal = false

        // Smoothing coefficients derived from elapsed time, so the envelope
        // behaves the same whatever buffer size the tap hands us.
        let dt = Float(take) / Float(sampleRate)
        let attackCoefficient = 1 - expf(-dt / Self.attackSeconds)
        let releaseCoefficient = 1 - expf(-dt / Self.releaseSeconds)
        let relax = Self.windowRelaxDBPerSecond * dt
        let riseCoefficient = 1 - expf(-dt / Self.windowRiseSeconds)
        let fallCoefficient = 1 - expf(-dt / Self.windowFallSeconds)

        for i in 0..<AudioSpectrum.bandCount {
            let lo = Int(binLo[i])
            let hi = Int(binHi[i])
            guard hi >= lo else { continue }

            var sum: Float = 0
            vDSP_sve(magnitudes.advanced(by: lo), 1, &sum, vDSP_Length(hi - lo + 1))
            let mean = sum / Float(hi - lo + 1)
            if mean > 1e-7 { sawSignal = true }

            let db = 20 * log10f(max(mean, 1e-9))

            // Move the window's edges toward what this band is actually doing:
            // snap out to a new extreme, creep back in otherwise.
            var hiDB = windowHiDB[i]
            var loDB = windowLoDB[i]
            // Reach out toward a new extreme, relax back when none arrives.
            // Silent frames are skipped entirely.
            if db > Self.noSignalDB {
                if db > hiDB { hiDB += (db - hiDB) * riseCoefficient } else { hiDB -= relax }
                if db < loDB { loDB += (db - loDB) * fallCoefficient } else { loDB += relax }
                if hiDB - loDB > Self.maxWindowDB {
                    loDB = hiDB - Self.maxWindowDB
                }
                if hiDB - loDB < Self.minWindowDB {
                    let mid = (hiDB + loDB) * 0.5
                    hiDB = mid + Self.minWindowDB * 0.5
                    loDB = mid - Self.minWindowDB * 0.5
                }
            }
            windowHiDB[i] = hiDB
            windowLoDB[i] = loDB

            var target: Float = 0
            // `reset()` rewrites the window edges from the
            // main actor while this runs on the audio thread;
            // a torn pair could collapse the window, so guard
            // the division and sanitize the result.
            if hiDB > Self.silenceDB, hiDB > loDB {
                target = (db - loDB) / (hiDB - loDB)
                target = min(max(target, 0), 1)
                if !target.isFinite { target = 0 }
            }

            let previous = levels[i]
            let coefficient = target > previous ? attackCoefficient : releaseCoefficient
            levels[i] = previous + (target - previous) * coefficient
        }

        if sawSignal { liveFlag.pointee = 1 }
    }
}
