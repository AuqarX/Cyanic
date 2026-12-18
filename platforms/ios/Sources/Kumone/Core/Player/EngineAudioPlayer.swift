#if os(iOS)
import AVFoundation
import Foundation
import Observation

/// AVAudioEngine decode-and-play chain used whenever realtime processing
/// (ten-band EQ, channel balance, vocal separation) is active, and for
/// every track while AutoMix is on (the transition needs two decks on
/// one render clock).
///
/// The AVPlayer + MTAudioProcessingTap chain cannot carry lossless,
/// hi-res or multichannel streams, which used to cap those tracks to
/// 320k while processing was on. This chain decodes the resolved stream
/// itself (`AVAssetReader` → `AVAudioConverter` → `AVAudioPlayerNode`),
/// so processing applies at whatever quality the source served:
///
///     deckA: player → EQ → TimePitch → deckMixer ─┐
///                                                   ├→ mainMixer → out
///     deckB: player → EQ → TimePitch → deckMixer ─┘
///
/// Two decks share the one engine graph and render clock. The primary
/// deck carries the audible track; the secondary deck pre-decodes the
/// incoming track into held buffers and starts sample-accurately at a
/// host-time aligned to the outgoing track's entry downbeat, so an
/// AutoMix overlap never switches sources mid-song (the old
/// two-player handoff could repeat or skip up to a few hundred
/// milliseconds at the seam). After the overlap the secondary deck is
/// adopted as primary by flipping a role index — no reload, no seek.
///
/// Vocal separation and balance gains run as buffer-level DSP before
/// scheduling (see `MoumusicEqualizer.applyEngineDSP`); the EQ itself is
/// the per-deck `AVAudioUnitEQ` node, kept in sync with
/// `MoumusicEqualizer` via observation tracking. The spectrum meter
/// taps the main mixer (the audible sum of both decks).
///
/// Concurrency: the class is main-actor isolated for graph/state work;
/// each deck's decode pump runs on its own serial queue and owns its
/// `PumpContext` exclusively (every field is touched only on that
/// queue). Schedule completions hop back to the pump queue; events hop
/// to the main actor.
@MainActor
final class EngineAudioPlayer {
    enum Event {
        /// The last scheduled buffer finished playing back.
        case ended
        /// Reader/engine/decode failure; the caller falls back to the
        /// AVPlayer compat chain for this track.
        case failed(String)
        /// Scheduled-ahead audio dropped below the starvation threshold
        /// (or recovered).
        case buffering(Bool)
        /// First buffer of a load/seek was scheduled (primary deck) or
        /// held ready for a timed start (secondary deck). The anchor
        /// is the media time of frame zero after first-sample
        /// trimming (the requested start, or the first sample's
        /// timestamp when the stream begins later).
        case firstAudio(anchor: TimeInterval)
    }

    /// Events from the primary deck (the audible track).
    var onEvent: ((Event) -> Void)?
    /// Events from the secondary deck (AutoMix incoming deck).
    var onSecondaryEvent: ((Event) -> Void)?

    /// Only the main engine player feeds the spectrum analyzer.
    var feedsSpectrum = true
    private var spectrumTapInstalled = false
    private var spectrumStateObserver: NSObjectProtocol?

    /// One deck: a full player→EQ→TimePitch→mixer chain plus its
    /// decode pump state. Two decks exist for the life of the player;
    /// `primaryIndex` decides which one is the audible track.
    /// `@unchecked Sendable`: deck state is main-actor confined;
    /// only the audio nodes (thread-safe AVFoundation objects)
    /// are touched from the ramp/pump queues.
    private final class Deck: @unchecked Sendable {
        let node = AVAudioPlayerNode()
        let eq = AVAudioUnitEQ(numberOfBands: MoumusicEqualizer.bandFrequencies.count)
        let timePitch = AVAudioUnitTimePitch()
        let mixer = AVAudioMixerNode()
        let queue: DispatchQueue
        let context = PumpContext()

        var asset: AVURLAsset?
        var track: AVAssetTrack?
        var duration: TimeInterval = 0
        var sourceRate: Double = 0
        var sourceChannels = 0
        var activeReader: AVAssetReader?
        var hasLoaded = false
        var isPlaying = false
        var generation = 0
        var anchor: TimeInterval = 0
        var timelineAnchored = false
        /// User playback rate (0.5...2) and the AutoMix tempo bend
        /// on top of it; the node rate is their product.
        var userRate: Float = 1
        var tempoFactor: Float = 1
        /// Keeps TimePitch unbypassed through a transition so the
        /// bypass latency step never lands on the entry point.
        var keepTimePitchActive = false
        /// Low-band sweep offset (dB, ≤ 0) applied over the user EQ
        /// during an AutoMix overlap (B-tier bass handover).
        var sweepLowDB: Float = 0
        var logLabel = ""

        init(label: String) {
            queue = DispatchQueue(label: "kumone.engine-audio-pump.\(label)", qos: .userInitiated)
            context.queue = queue
            context.node = node
            // Band shape is static; gains/globalGain/bypass sync live.
            // AVAudioUnitEQ bands default to bypassed — turn them on here.
            // Bandwidth 1.4 octaves matches the tap path's Q=1 peaking
            // biquads (1/Q = 2·sinh(ln2/2 · BW) → BW ≈ 1.39 for Q = 1).
            for (index, band) in eq.bands.enumerated() {
                band.filterType = .parametric
                band.frequency = Float(MoumusicEqualizer.bandFrequencies[index])
                band.bandwidth = 1.4
                band.gain = 0
                band.bypass = false
            }
            timePitch.pitch = 0
        }
    }

    private let engine = AVAudioEngine()
    private let decks: [Deck]
    private var primaryIndex = 0
    private var primary: Deck { decks[primaryIndex] }
    private var secondary: Deck { decks[1 - primaryIndex] }

    private var graphConfigured = false
    private var graphSampleRate: Double = 0
    private var processingFormat: AVAudioFormat?
    private var configurationObserver: NSObjectProtocol?

    /// Master fade gain at the main mixer (1 = unity; the system owns
    /// the actual output volume on iOS, exactly like the AVPlayer
    /// path). Deck gains live on the per-deck mixers.
    private(set) var gain: Float = 1

    /// Next track's asset metadata and pre-created reader, prepared
    /// during the current track's last seconds so a plain handoff
    /// switch only starts the pump. The reader is not started until
    /// the switch (an idle network connection would be dropped).
    private struct PreparedSource {
        let url: URL
        let asset: AVURLAsset
        let track: AVAssetTrack
        let duration: TimeInterval
        let sampleRate: Double
        let channels: Int
        let formatID: AudioFormatID
        var readerBundle: ReaderBundle?
    }
    private var preparedSource: PreparedSource?
    /// Bumped by every prepare/discard so a superseded prepare that
    /// resumes from its awaits cannot overwrite a newer one.
    private var prepareGeneration = 0

    var isEngineRunning: Bool { engine.isRunning }
    var isPlaying: Bool { primary.isPlaying }
    var hasLoadedTrack: Bool { primary.hasLoaded }
    var duration: TimeInterval { primary.duration }

    // Transition ramp state (5 ms timer on a dedicated queue).
    private let rampQueue = DispatchQueue(label: "kumone.engine-deck-ramp", qos: .userInitiated)

    private var rampTimer: DispatchSourceTimer?
    private var rampGeneration = 0
    private var tempoRestoreTimer: DispatchSourceTimer?

    init() {
        decks = [Deck(label: "a"), Deck(label: "b")]
        applyEQ()
        observeEqualizer()
        // The ObjC name is used verbatim so the raw value cannot drift
        // from the constant AVFoundation posts.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name(rawValue: "AVAudioEngineConfigurationChangeNotification"),
            object: engine, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in self?.handleConfigurationChange() }
        }
        observeSpectrumAnalysisState()
    }

    deinit {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        if let spectrumStateObserver {
            NotificationCenter.default.removeObserver(spectrumStateObserver)
        }
    }

    // MARK: - Position

    /// Media position of the primary deck's audible output: pump
    /// anchor plus the player timeline. `playerTime(forNodeTime:)`
    /// counts source frames, so the downstream time-pitch node does
    /// not skew it.
    var currentTime: TimeInterval { deckTime(primary) }

    /// Media position of the secondary (incoming) deck; its anchor
    /// (the baked-in start offset) until its timed start renders.
    var secondaryCurrentTime: TimeInterval { deckTime(secondary) }

    var secondaryHasLoaded: Bool { secondary.hasLoaded }
    var secondaryDuration: TimeInterval { secondary.duration }

    /// True once the secondary deck's timed start has rendered
    /// audio (its timeline is advancing past the anchor).
    var secondaryIsAudible: Bool {
        secondary.timelineAnchored && deckTime(secondary) > secondary.anchor + 0.01
    }

    private func deckTime(_ deck: Deck) -> TimeInterval {
        guard deck.timelineAnchored,
              let nodeTime = deck.node.lastRenderTime,
              let playerTime = deck.node.playerTime(forNodeTime: nodeTime),
              playerTime.sampleTime >= 0,
              let rate = processingFormat?.sampleRate, rate > 0 else {
            return deck.anchor
        }
        return deck.anchor + Double(playerTime.sampleTime) / rate
    }

    // MARK: - Load / transport (primary deck)

    /// Loads `url` on the primary deck and starts its decode pump at
    /// `startAt`. Failures are reported through `onEvent(.failed)`;
    /// this method itself only returns once the first audio is
    /// scheduled (or the load failed).
    func load(url: URL, logLabel: String, startAt: TimeInterval,
              rate: Float, autoplay: Bool) async {
        stopSecondary()
        await loadDeck(primary, url: url, logLabel: logLabel,
                       startAt: startAt, rate: rate, autoplay: autoplay,
                       configureGraphForSource: true)
    }

    /// Prepares `url` for a plain handoff switch: loads the asset
    /// metadata and pre-creates a reader that starts downloading at
    /// the switch. Failures are silent — `load` redoes the work and
    /// reports through the normal failure path.
    func prepare(url: URL, logLabel: String) async {
        if preparedSource?.url == url { return }
        discardPrepared()
        prepareGeneration += 1
        let generation = prepareGeneration
        let asset = AVURLAsset(url: url)
        do {
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard generation == prepareGeneration, let track = tracks.first else { return }
            let assetDuration = try await asset.load(.duration).seconds
            let descriptions = try await track.load(.formatDescriptions)
            guard generation == prepareGeneration,
                  let description = descriptions.first,
                  let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                  basic.mSampleRate > 0 else { return }
            let channels = max(Int(basic.mChannelsPerFrame), 1)
            var prepared = PreparedSource(
                url: url, asset: asset, track: track,
                duration: assetDuration.isFinite ? max(assetDuration, 0) : 0,
                sampleRate: basic.mSampleRate, channels: channels,
                formatID: basic.mFormatID, readerBundle: nil)
            prepared.readerBundle = makeReader(
                asset: asset, track: track, startAt: 0,
                channels: channels, sampleRate: basic.mSampleRate,
                startReading: false)
            preparedSource = prepared
            DiagnosticLogStore.shared.append(
                level: .info, category: "后台衔接",
                message: "引擎链已预备下一首：《\(logLabel)》",
                detail: "元数据已加载，解码器已预创建，曲末切换只剩起泵。")
        } catch {
            // Silent: load() retries fully and surfaces real failures.
        }
    }

    func discardPrepared() {
        prepareGeneration += 1
        preparedSource?.readerBundle?.reader.cancelReading()
        preparedSource = nil
    }

    /// Shared deck load. The primary deck may (re)configure the
    /// graph for its source rate; the secondary deck never does —
    /// reconfiguring would stop the engine and flush the audible
    /// deck. Its converter resamples to the graph format instead.
    /// Loads a deck; returns the load generation so callers
    /// resuming from the awaits can tell whether a newer
    /// load superseded this one.
    @discardableResult
    private func loadDeck(_ deck: Deck, url: URL, logLabel: String,
                          startAt: TimeInterval, rate: Float,
                          autoplay: Bool, configureGraphForSource: Bool) async -> Int {
        stopDeck(deck)
        deck.generation += 1
        let generation = deck.generation
        if deck === primary { deck.mixer.outputVolume = primaryHomeGain }
        deck.logLabel = logLabel
        deck.userRate = rate
        deck.tempoFactor = 1
        // A fresh load never inherits a transition's TimePitch
        // hold or bass sweep; loadSecondary re-arms the hold
        // after its load lands.
        deck.keepTimePitchActive = false
        deck.sweepLowDB = 0
        emit(deck, .buffering(true))

        // Handoff fast path (primary only): this URL was prepared
        // during the previous track's last seconds. Reuse its
        // metadata and (for a from-zero start) its reader.
        if deck === primary, let prepared = preparedSource {
            preparedSource = nil
            if prepared.url == url {
                do {
                    deck.asset = prepared.asset
                    deck.track = prepared.track
                    deck.duration = prepared.duration
                    deck.sourceRate = prepared.sampleRate
                    deck.sourceChannels = prepared.channels
                    let graphRate = min(max(deck.sourceRate, 8_000), 48_000)
                    try configureGraph(sampleRate: graphRate)
                    guard generation == deck.generation else { return generation }
                    installSpectrumTap()
                    applyDeckRate(deck)
                    engine.mainMixerNode.outputVolume = gain
                    logLoad(deck, formatID: prepared.formatID, graphRate: graphRate)
                    deck.hasLoaded = true
                    deck.anchor = startAt
                    deck.timelineAnchored = false
                    deck.isPlaying = autoplay
                    let bundle = startAt == 0 ? prepared.readerBundle : nil
                    if bundle == nil { prepared.readerBundle?.reader.cancelReading() }
                    guard startPump(deck, generation: generation, startAt: startAt,
                                    preparedBundle: bundle) else { return generation }
                    return generation
                } catch {
                    fail(deck, generation, error.localizedDescription)
                    return generation
                }
            }
            prepared.readerBundle?.reader.cancelReading()
        }

        let asset = AVURLAsset(url: url)
        do {
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard generation == deck.generation else { return generation }
            guard let track = tracks.first else {
                fail(deck, generation, "音源没有音频轨道")
                return generation
            }
            let assetDuration = try await asset.load(.duration).seconds
            let descriptions = try await track.load(.formatDescriptions)
            guard generation == deck.generation else { return generation }
            guard let description = descriptions.first,
                  let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                  basic.mSampleRate > 0 else {
                fail(deck, generation, "无法读取音频格式")
                return generation
            }
            deck.asset = asset
            deck.track = track
            deck.duration = assetDuration.isFinite ? max(assetDuration, 0) : 0
            deck.sourceRate = basic.mSampleRate
            deck.sourceChannels = max(Int(basic.mChannelsPerFrame), 1)
            // The graph runs at the source rate capped at 48 kHz:
            // the output hardware resamples to its own rate anyway,
            // and EQ/balance/vocal processing is inaudibly different
            // in the 48 kHz domain, while a 192 kHz graph renders
            // four times the frames for the whole track. The
            // converter resamples anything above the cap and
            // downmixes multichannel sources to stereo. Only the
            // primary deck may move the graph rate; the secondary
            // converts into whatever format the graph already runs.
            let graphRate: Double
            if configureGraphForSource {
                graphRate = min(max(deck.sourceRate, 8_000), 48_000)
                try configureGraph(sampleRate: graphRate)
            } else {
                guard graphConfigured, let format = processingFormat else {
                    fail(deck, generation, "引擎图未就绪")
                    return generation
                }
                graphRate = format.sampleRate
                ensureEngineRunning()
            }
            guard generation == deck.generation else { return generation }
            installSpectrumTap()
            applyDeckRate(deck)
            engine.mainMixerNode.outputVolume = gain
            logLoad(deck, formatID: basic.mFormatID, graphRate: graphRate)
            deck.hasLoaded = true
            deck.anchor = startAt
            deck.timelineAnchored = false
            deck.isPlaying = autoplay
            guard startPump(deck, generation: generation, startAt: startAt) else { return generation }
        } catch {
            fail(deck, generation, error.localizedDescription)
        }
        return generation
    }

    func play() {
        playDeck(primary)
    }

    private func playDeck(_ deck: Deck) {
        guard deck.hasLoaded else { return }
        engineStopTask?.cancel()
        engineStopTask = nil
        deck.isPlaying = true
        ensureEngineRunning()
        deck.node.play()
        let generation = deck.generation
        let node = deck.node
        deck.queue.async { [context = deck.context] in
            context.wantsPlayback = true
            Self.pump(context: context, generation: generation)
            // Queue-ordered re-play: a seek block enqueued before this
            // one stops the node, so the play must land after it.
            if context.generation == generation { node.play() }
        }
    }

    /// Delayed engine stop after pause: a running AVAudioEngine
    /// renders silence at the graph rate forever and keeps the
    /// app from ever suspending (processing-on pause in the
    /// background drained the battery). Stopping after a short
    /// grace keeps quick pause/resume instant; play() restarts
    /// the engine via ensureEngineRunning.
    private var engineStopTask: Task<Void, Never>?

    func pause() {
        pauseDeck(primary)
        // A scheduled secondary start cannot survive a pause (its
        // host-time target passes while frozen); PlayerService
        // cancels the transition on pause, this just freezes the
        // node so nothing renders in the meantime.
        if secondary.hasLoaded { secondary.node.pause() }
    }

    private func pauseDeck(_ deck: Deck) {
        deck.isPlaying = false
        deck.node.pause()
        let node = deck.node
        deck.queue.async { [context = deck.context] in
            context.wantsPlayback = false
            // Queue-ordered pause: a seek block enqueued before this
            // one replays the node, so the pause must land after it.
            node.pause()
        }
        engineStopTask?.cancel()
        engineStopTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self, !self.primary.isPlaying else { return }
            if self.engine.isRunning { self.engine.stop() }
        }
    }

    /// Stops playback and releases the readers. The graph stays
    /// configured (and the engine stopped) for the next load.
    func stop() {
        stopDeck(primary)
        stopDeck(secondary)
        cancelDeckRamp()
        cancelTempoRestore()
        if engine.isRunning { engine.stop() }
    }

    /// Restarts the primary pump at `seconds`: stop the node (flushes
    /// scheduled buffers and resets the player timeline), rebuild
    /// the reader with a new time range, and resume if playing. The
    /// completion runs on the main actor once the new position is
    /// anchored.
    /// - Parameter autoplay: the caller's play intent. Passed
    ///   explicitly because end-of-track handling seeks while this
    ///   player's own `isPlaying` has already flipped to false.
    func seek(to seconds: TimeInterval, autoplay: Bool,
              completion: @escaping @MainActor () -> Void) {
        seekDeck(primary, to: seconds, autoplay: autoplay, completion: completion)
    }

    private func seekDeck(_ deck: Deck, to seconds: TimeInterval, autoplay: Bool,
                          completion: @escaping @MainActor () -> Void) {
        guard deck.hasLoaded else {
            completion()
            return
        }
        deck.generation += 1
        let generation = deck.generation
        deck.anchor = seconds
        deck.timelineAnchored = false
        deck.isPlaying = autoplay
        deck.activeReader?.cancelReading()
        let shouldPlay = autoplay
        let reader = makeReader(deck, startAt: seconds)
        guard let reader else {
            fail(deck, generation, "seek 后无法重建解码器")
            completion()
            return
        }
        deck.activeReader = reader.reader
        let output = reader.output
        let format = processingFormat
        let node = deck.node
        let events = makeEventSink(deck, generation: generation)
        deck.queue.async { [context = deck.context] in
            context.generation = generation
            context.teardownReader()
            node.stop()
            context.resetForStart(at: seconds, format: format)
            context.reader = reader.reader
            context.output = output
            context.events = events
            context.wantsPlayback = shouldPlay
            // Anchor is set: report completion before the pump's
            // first fill, which can block on a stalled network and
            // would otherwise leave seekInFlight stuck true.
            Task { @MainActor in completion() }
            Self.pump(context: context, generation: generation)
            if shouldPlay { node.play() }
        }
    }

    func setRate(_ rate: Float) {
        cancelTempoRestore()
        // Cancelling a tempo restore mid-ramp must not strand
        // the bend: outside an active deck ramp, a rate change
        // lands the primary deck back at unity bend. During
        // the ramp the ramp task keeps writing the bend
        // absolutely, so it stays the owner.
        if rampTimer == nil {
            primary.tempoFactor = 1
            primary.keepTimePitchActive = false
        }
        primary.userRate = rate
        applyDeckRate(primary)
        // The secondary deck shares the user rate so a rate
        // change mid-overlap keeps both decks' beat grids
        // aligned (the tempo bend rides on top per deck).
        secondary.userRate = rate
        applyDeckRate(secondary)
    }

    func setGain(_ value: Float) {
        gain = min(max(value, 0), 1)
        engine.mainMixerNode.outputVolume = gain
    }

    /// Primary deck home gain (resident loudness gain,
    /// B tier): fresh primary loads land here instead of
    /// unity. PlayerService owns the value.
    var primaryHomeGain: Float = 1

    /// Per-deck mixer gain (transition ramp owns these during an
    /// overlap; the primary deck returns to its home gain after).
    func setPrimaryDeckGain(_ value: Float) {
        primary.mixer.outputVolume = min(max(value, 0), 1)
    }

    func setSecondaryDeckGain(_ value: Float) {
        secondary.mixer.outputVolume = min(max(value, 0), 1)
    }

    var primaryDeckGain: Float { primary.mixer.outputVolume }

    /// Clears any bass-sweep offset left on the primary deck
    /// (transition finish/settle after adoption: the sweep
    /// that was opening the incoming lows must not stay
    /// parked on the now-primary deck).
    func clearPrimarySweep() {
        guard primary.sweepLowDB != 0 else { return }
        primary.sweepLowDB = 0
        applyDeckEQ(primary)
    }

    /// Primary deck's asset/track for quality probing after a
    /// deck adoption (the probe reads the same asset the pump
    /// decodes; loading tracks on it is read-only).
    var primaryAsset: AVURLAsset? { primary.asset }
    var primaryAudioTrack: AVAssetTrack? { primary.track }

    // MARK: - Secondary deck (AutoMix incoming)

    /// Loads the incoming track on the secondary deck and pre-decodes
    /// it into held buffers at `startAt` (the baked-in entry offset).
    /// Nothing is scheduled yet; `scheduleSecondary` flushes the held
    /// buffers at a sample-accurate host time. The deck mixer stays
    /// at 0 until the transition ramp drives it. TimePitch starts
    /// unbypassed at unity so the tempo ramp-in has no bypass step.
    func loadSecondary(url: URL, logLabel: String, startAt: TimeInterval, rate: Float) async {
        let deck = secondary
        secondaryHeldReady = false
        deck.mixer.outputVolume = 0
        deck.tempoFactor = 1
        let generation = await loadDeck(deck, url: url, logLabel: logLabel,
                       startAt: startAt, rate: rate, autoplay: false,
                       configureGraphForSource: false)
        // A superseded load must not touch the deck again:
        // it may have been reloaded or adopted meanwhile.
        guard deck.generation == generation, deck === secondary else { return }
        // loadDeck's startPump runs the pump in hold mode for the
        // secondary deck (see startPump): buffers accumulate held
        // instead of scheduling. The TimePitch hold is armed
        // here, after the load's reset, so the tempo ramp-in
        // has no bypass step at the entry.
        deck.keepTimePitchActive = true
        deck.mixer.outputVolume = 0
        applyDeckRate(deck)
    }

    /// Set on the main actor when the secondary deck's pump reports
    /// its first held buffer (pump-queue state is never read
    /// cross-queue).
    private var secondaryHeldReady = false

    /// True when the secondary deck holds decoded audio ready to
    /// flush at a timed start.
    var secondaryIsReady: Bool {
        secondary.hasLoaded && secondaryHeldReady
    }

    /// Schedules the secondary deck's held buffers to start exactly
    /// when the primary deck's media position reaches `entry`
    /// (an outgoing downbeat), on the shared render clock. Returns
    /// false when the entry is too close (or already past) to land
    /// the start cleanly.
    func scheduleSecondary(atPrimaryMediaTime entry: TimeInterval) -> Bool {
        let deck = secondary
        guard deck.hasLoaded, secondaryHeldReady,
              let renderTime = primary.node.lastRenderTime,
              let playerTime = primary.node.playerTime(forNodeTime: renderTime),
              playerTime.sampleTime >= 0,
              let format = processingFormat, format.sampleRate > 0 else { return false }
        let mediaAtRender = primary.anchor + Double(playerTime.sampleTime) / format.sampleRate
        let primaryRate = max(Double(primary.userRate * primary.tempoFactor), 0.1)
        let deltaWall = (entry - mediaAtRender) / primaryRate
        guard deltaWall >= 0.2 else { return false }
        // The secondary deck's TimePitch runs unbypassed (the
        // primary's is bypassed at unity), so its algorithmic
        // latency would land the audible entry after the
        // downbeat; advance the timed start by the latency
        // difference so frame zero is heard on the grid.
        let secondaryLatency = deck.timePitch.bypass ? 0 : deck.timePitch.auAudioUnit.latency
        let primaryLatency = primary.timePitch.bypass ? 0 : primary.timePitch.auAudioUnit.latency
        let compensation = min(max(secondaryLatency - primaryLatency, 0), 0.5)
        // The compensated start must stay in the future; a
        // negative host-time offset would land the entry in
        // the past. Refusing lets the caller retry on the
        // next downbeat instead.
        guard deltaWall - compensation >= 0.05 else { return false }
        let targetHost = renderTime.hostTime
            + AVAudioTime.hostTime(forSeconds: deltaWall - compensation)
        let generation = deck.generation
        deck.timelineAnchored = true
        deck.isPlaying = true
        ensureEngineRunning()
        deck.queue.async { [context = deck.context] in
            guard context.generation == generation else { return }
            Self.flushHeld(context: context, generation: generation, atHostTime: targetHost)
        }
        return true
    }

    /// Promotes the secondary deck to primary (role flip only; both
    /// decks keep rendering). The old primary becomes the secondary
    /// and is stopped by `finishDeckRamp`/`stopSecondary` once its
    /// gain reaches zero.
    func adoptSecondary() {
        primaryIndex = 1 - primaryIndex
        primary.isPlaying = true
    }

    /// Tears the secondary deck down (transition cancel / ramp end).
    func stopSecondary() {
        secondaryHeldReady = false
        stopDeck(secondary)
        secondary.mixer.outputVolume = 0
        secondary.keepTimePitchActive = false
        secondary.tempoFactor = 1
        secondary.sweepLowDB = 0
    }

    /// Continuous deck-gain ramp for the overlap: outgoing deck
    /// 1→0 (×`outgoingGainFactor`), incoming deck 0→`incomingGain`,
    /// under the selected curve, stepped every 5 ms on a dedicated
    /// queue (the old 24-step ramp audibly stair-stepped). The
    /// incoming tempo bends from unity to `tempoMultiplier` over
    /// `tempoRampInSeconds`, and the low-band sweep (B tier) hands
    /// the bass over across the middle of the ramp. Completion runs
    /// on the main actor.
    func startDeckRamp(duration: TimeInterval,
                       curve: AutoMixSettingsStore.FadeCurve,
                       incomingGain: Float,
                       outgoingGainFactor: Float,
                       tempoMultiplier: Double,
                       tempoRampInSeconds: TimeInterval,
                       sweepDepth: Float,
                       onComplete: @escaping @MainActor () -> Void) {
        cancelDeckRamp()
        rampGeneration += 1
        let generation = rampGeneration
        let outgoing = primary
        let incoming = secondary
        // The incoming deck has been rendering since the entry
        // downbeat; adoption lags it by the poll + IO latency.
        // Start the ramp clock that far in so the entry
        // downbeat's attack is not swallowed by gain 0 and
        // the outgoing tail finishes fading on time.
        let preElapsed = max(deckTime(incoming) - incoming.anchor, 0)
            / max(Double(incoming.userRate), 0.1)
        let clock = ContinuousClock()
        let context = DeckRampContext(
            outgoingMixer: outgoing.mixer,
            incomingMixer: incoming.mixer,
            start: clock.now - .seconds(preElapsed),
            startOutgoingGain: outgoing.mixer.outputVolume)
        let timer = DispatchSource.makeTimerSource(queue: rampQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5))
        rampTimer = timer
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let elapsed = context.elapsedSeconds
            let fraction = duration > 0 ? min(elapsed / duration, 1) : 1
            let gains = TransitionPlanner.gains(fraction: fraction, curve: curve)
            // The outgoing factor interpolates from the
            // deck's current (home) gain to the plan's
            // factor, so an extra-attenuation plan never
            // steps the outgoing level at ramp start.
            let outgoingFactorNow = context.startOutgoingGain
                + (outgoingGainFactor - context.startOutgoingGain) * Float(fraction)
            context.outgoingMixer.outputVolume = gains.outgoing * outgoingFactorNow
            context.incomingMixer.outputVolume = gains.incoming * incomingGain
            // Tempo/EQ updates hop to the main actor at 20 ms
            // cadence; gains stay on the 5 ms timer.
            let slowIndex = Int(elapsed / 0.02)
            let slowTick = slowIndex != context.lastSlowIndex || fraction >= 1
            context.lastSlowIndex = slowIndex
            if tempoMultiplier != 1, slowTick {
                let tempoFraction = tempoRampInSeconds > 0
                    ? min(elapsed / tempoRampInSeconds, 1) : 1
                let factor = 1 + (tempoMultiplier - 1) * tempoFraction
                Task { @MainActor in
                    guard generation == self.rampGeneration else { return }
                    incoming.tempoFactor = Float(factor)
                    self.applyDeckRate(incoming)
                }
            }
            if sweepDepth > 0, slowTick {
                // Bass handover: outgoing lows cut across the
                // first 60%, incoming lows open across the last
                // 60%, so two bass lines never stack at full.
                let outCut = Float(min(fraction / 0.6, 1)) * -10 * sweepDepth
                let inCut = Float(1 - min(max((fraction - 0.4) / 0.6, 0), 1)) * -10 * sweepDepth
                Task { @MainActor in
                    guard generation == self.rampGeneration else { return }
                    outgoing.sweepLowDB = outCut
                    incoming.sweepLowDB = inCut
                    self.applyDeckEQ(outgoing)
                    self.applyDeckEQ(incoming)
                }
            }
            if fraction >= 1 {
                timer.cancel()
                Task { @MainActor in
                    guard generation == self.rampGeneration else { return }
                    self.rampTimer = nil
                    onComplete()
                }
            }
        }
        timer.resume()
    }

    func cancelDeckRamp() {
        rampGeneration += 1
        rampTimer?.cancel()
        rampTimer = nil
    }

    /// Ramps the primary deck's tempo bend back to unity over
    /// `duration` (post-transition), then re-bypasses TimePitch if
    /// the user rate is unity. A user rate change cancels it.
    func startTempoRestore(duration: TimeInterval) {
        cancelTempoRestore()
        let deck = primary
        guard deck.tempoFactor != 1 else {
            deck.keepTimePitchActive = false
            applyDeckRate(deck)
            return
        }
        let from = Double(deck.tempoFactor)
        let started = ContinuousClock().now
        let timer = DispatchSource.makeTimerSource(queue: rampQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(25))
        tempoRestoreTimer = timer
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let elapsedDuration = started.duration(to: ContinuousClock().now)
            let elapsed = TimeInterval(elapsedDuration.components.seconds)
                + TimeInterval(elapsedDuration.components.attoseconds) / 1e18
            let fraction = duration > 0
                ? min(elapsed / duration, 1) : 1
            let factor = from + (1 - from) * fraction
            Task { @MainActor in
                deck.tempoFactor = Float(factor)
                if fraction >= 1 {
                    deck.tempoFactor = 1
                    deck.keepTimePitchActive = false
                    self.tempoRestoreTimer?.cancel()
                    self.tempoRestoreTimer = nil
                }
                self.applyDeckRate(deck)
            }
            if fraction >= 1 { timer.cancel() }
        }
        timer.resume()
    }

    func cancelTempoRestore() {
        tempoRestoreTimer?.cancel()
        tempoRestoreTimer = nil
    }

    // MARK: - Graph

    private func configureGraph(sampleRate: Double) throws {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
            channels: 2, interleaved: false) else {
            throw EngineError.graphFormat
        }
        processingFormat = format
        if graphConfigured, graphSampleRate == sampleRate {
            if !engine.isRunning { try engine.start() }
            return
        }
        if engine.isRunning { engine.stop() }
        for deck in decks { deck.node.stop() }
        if graphConfigured {
            for deck in decks {
                engine.disconnectNodeOutput(deck.node)
                engine.disconnectNodeOutput(deck.eq)
                engine.disconnectNodeOutput(deck.timePitch)
                engine.disconnectNodeOutput(deck.mixer)
            }
            engine.disconnectNodeOutput(engine.mainMixerNode)
        } else {
            for deck in decks {
                engine.attach(deck.node)
                engine.attach(deck.eq)
                engine.attach(deck.timePitch)
                engine.attach(deck.mixer)
            }
        }
        for (index, deck) in decks.enumerated() {
            engine.connect(deck.node, to: deck.eq, format: format)
            engine.connect(deck.eq, to: deck.timePitch, format: format)
            engine.connect(deck.timePitch, to: deck.mixer, format: format)
            engine.connect(deck.mixer, to: engine.mainMixerNode,
                           fromBus: 0, toBus: index, format: format)
        }
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
        graphConfigured = true
        graphSampleRate = sampleRate
        engine.prepare()
        try engine.start()
    }

    private func installSpectrumTap() {
        guard feedsSpectrum, graphConfigured else { return }
        // The tap only exists while the FFT actually runs
        // (foreground + bars visible): an installed-but-idle tap
        // still wakes the render thread per buffer and pins the
        // mixer's rendering cadence.
        guard AudioSpectrum.shared.isAnalysisEnabled else {
            removeSpectrumTap()
            return
        }
        engine.mainMixerNode.removeTap(onBus: 0)
        let feed = AudioSpectrum.shared.makeEngineTapFeed()
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in
            feed(buffer)
        }
        spectrumTapInstalled = true
    }

    private func removeSpectrumTap() {
        guard spectrumTapInstalled else { return }
        engine.mainMixerNode.removeTap(onBus: 0)
        spectrumTapInstalled = false
    }

    /// Follows AudioSpectrum's effective analysis state: analysis
    /// turning on (re)installs the tap on a configured graph;
    /// turning off removes it so the mixer renders untapped.
    func observeSpectrumAnalysisState() {
        guard spectrumStateObserver == nil else { return }
        spectrumStateObserver = NotificationCenter.default.addObserver(
            forName: AudioSpectrum.analysisStateDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.feedsSpectrum else { return }
                if AudioSpectrum.shared.isAnalysisEnabled {
                    self.installSpectrumTap()
                } else {
                    self.removeSpectrumTap()
                }
            }
        }
    }

    /// MoumusicEqualizer 为 @Observable（#139）：旧三路
    /// $publisher sink 改 withObservationTracking 续订，
    /// 任一 EQ 输入将变时跳主线程 applyEQ（等价旧
    /// receive(on: .main) 的主线程落点）。
    private func observeEqualizer() {
        withObservationTracking {
            let equalizer = MoumusicEqualizer.shared
            _ = equalizer.bandGains
            _ = equalizer.preampGain
            _ = equalizer.isEnabled
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applyEQ()
                self.observeEqualizer()
            }
        }
    }

    private func applyEQ() {
        for deck in decks { applyDeckEQ(deck) }
    }

    private func applyDeckEQ(_ deck: Deck) {
        let equalizer = MoumusicEqualizer.shared
        // Flat curve = identity filter: bypass the node outright
        // instead of running ten biquads per sample for nothing.
        // A live bass sweep keeps the node active.
        deck.eq.bypass = (!equalizer.isEnabled || equalizer.isFlat) && deck.sweepLowDB == 0
        deck.eq.globalGain = Float(equalizer.preampGain)
        for (index, band) in deck.eq.bands.enumerated() where index < equalizer.bandGains.count {
            var gain = Float(equalizer.bandGains[index])
            if index < 2 { gain += deck.sweepLowDB }
            band.gain = gain
        }
    }

    private func applyDeckRate(_ deck: Deck) {
        // AVAudioUnitTimePitch rate range is 1/32…32; PlayerService
        // already clamps the user rate to 0.5…2.0. Bypass at unity
        // avoids its latency, except while a transition keeps the
        // node warm so the bypass step never lands mid-overlap.
        let rate = deck.userRate * deck.tempoFactor
        deck.timePitch.rate = rate
        deck.timePitch.bypass = rate == 1 && !deck.keepTimePitchActive
    }

    private func ensureEngineRunning() {
        guard graphConfigured, !engine.isRunning else { return }
        do {
            try engine.start()
        } catch {
            fail(primary, primary.generation, "音频引擎启动失败：\(error.localizedDescription)")
        }
    }

    /// Route/hardware changes stop the engine and can flush scheduled
    /// buffers; rebuild the graph and resume the pump at the position
    /// the listener had reached.
    private func handleConfigurationChange() {
        rebuildGraphAndResume(reason: "路由/配置变化")
    }

    /// The system stopped the engine under us (background pressure,
    /// route loss without a configuration notification, …) while
    /// the queue believes it is playing. Called from the position
    /// ticker; a running engine makes this a no-op.
    func recoverIfStopped() {
        guard primary.hasLoaded, primary.isPlaying, graphConfigured, !engine.isRunning else { return }
        rebuildGraphAndResume(reason: "引擎被系统停掉")
    }

    /// Interruption ended and playback should resume. A stopped
    /// engine may also have lost its scheduled buffers, so rebuild
    /// the pump at the frozen position instead of pressing play on
    /// a dead graph.
    func resumeAfterInterruption() {
        guard primary.hasLoaded else { return }
        primary.isPlaying = true
        if engine.isRunning {
            play()
        } else {
            rebuildGraphAndResume(reason: "中断结束后引擎未运行")
        }
    }

    /// Media services were reset: the graph's hardware side is
    /// invalid even if `isRunning` still claims otherwise.
    func recoverAfterMediaReset() {
        guard primary.hasLoaded else { return }
        rebuildGraphAndResume(reason: "媒体服务重置")
    }

    private func rebuildGraphAndResume(reason: String) {
        let deck = primary
        guard deck.hasLoaded, graphConfigured else { return }
        // A graph rebuild flushes both decks' scheduled buffers;
        // any in-flight transition is void. Only a loaded
        // secondary deck reports the failure — an idle deck
        // must not poison the caller's preparation state.
        cancelDeckRamp()
        cancelTempoRestore()
        let secondaryWasLoaded = secondary.hasLoaded
        stopSecondary()
        if secondaryWasLoaded {
            onSecondaryEvent?(.failed("引擎重建：\(reason)"))
        }
        let position = deckTime(deck)
        let wasPlaying = deck.isPlaying
        deck.generation += 1
        let generation = deck.generation
        graphSampleRate = 0  // force a full reconnect below
        deck.activeReader?.cancelReading()
        do {
            try configureGraph(sampleRate: min(max(deck.sourceRate, 8_000), 48_000))
        } catch {
            fail(deck, generation, "引擎重建失败（\(reason)）：\(error.localizedDescription)")
            return
        }
        installSpectrumTap()
        applyDeckRate(deck)
        engine.mainMixerNode.outputVolume = gain
        deck.anchor = position
        deck.timelineAnchored = false
        guard startPump(deck, generation: generation, startAt: position) else { return }
        deck.isPlaying = wasPlaying
        if wasPlaying { deck.node.play() }
        DiagnosticLogStore.shared.append(
            level: .info, category: "播放链",
            message: "引擎链已恢复：《\(deck.logLabel)》",
            detail: String(format: "原因：%@，恢复位置 %.1f 秒，%@播放", reason, position, wasPlaying ? "继续" : "保持暂停"))
    }

    // MARK: - Pump plumbing (main-actor side)

    private func stopDeck(_ deck: Deck) {
        deck.generation += 1
        let generation = deck.generation
        deck.isPlaying = false
        deck.hasLoaded = false
        deck.timelineAnchored = false
        deck.activeReader?.cancelReading()
        deck.activeReader = nil
        let node = deck.node
        deck.queue.async { [context = deck.context] in
            context.generation = generation
            context.teardownReader()
            context.wantsPlayback = false
            context.holdForTimedStart = false
            context.timedStartHostTime = nil
            context.heldBuffers = []
            context.heldFrames = 0
            node.stop()
        }
    }

    private struct ReaderBundle {
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
    }

    private func makeReader(_ deck: Deck, startAt: TimeInterval) -> ReaderBundle? {
        guard let asset = deck.asset, let track = deck.track else { return nil }
        return makeReader(asset: asset, track: track, startAt: startAt,
                          channels: deck.sourceChannels, sampleRate: deck.sourceRate)
    }

    private func makeReader(asset: AVURLAsset, track: AVAssetTrack,
                            startAt: TimeInterval, channels: Int,
                            sampleRate: Double,
                            startReading: Bool = true) -> ReaderBundle? {
        do {
            let reader = try AVAssetReader(asset: asset)
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: true,
                AVNumberOfChannelsKey: channels,
                AVSampleRateKey: sampleRate,
            ]
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { return nil }
            reader.add(output)
            reader.timeRange = CMTimeRange(
                start: CMTime(seconds: max(startAt, 0), preferredTimescale: 600),
                duration: .positiveInfinity)
            // A prepared reader waits unstarted until the handoff:
            // starting it at prepare time would hold an idle network
            // connection for the rest of the current track, which
            // some servers drop before the switch.
            if startReading {
                guard reader.startReading() else { return nil }
            }
            return ReaderBundle(reader: reader, output: output)
        } catch {
            return nil
        }
    }

    @discardableResult
    private func startPump(_ deck: Deck, generation: Int, startAt: TimeInterval,
                           preparedBundle: ReaderBundle? = nil) -> Bool {
        var bundle = preparedBundle
        if let prepared = bundle, prepared.reader.status == .unknown,
           !prepared.reader.startReading() {
            // The prepared reader refused to start; build a fresh one
            // instead of failing the track over a stale preparation.
            bundle = nil
        }
        guard let bundle = bundle ?? makeReader(deck, startAt: startAt) else {
            fail(deck, generation, "无法创建解码器")
            return false
        }
        deck.activeReader = bundle.reader
        let format = processingFormat
        let wantsPlayback = deck.isPlaying
        let holdForTimedStart = deck === secondary
        let events = makeEventSink(deck, generation: generation)
        deck.queue.async { [context = deck.context] in
            context.generation = generation
            context.teardownReader()
            context.resetForStart(at: startAt, format: format)
            context.holdForTimedStart = holdForTimedStart
            context.reader = bundle.reader
            context.output = bundle.output
            context.events = events
            context.wantsPlayback = wantsPlayback
            Self.pump(context: context, generation: generation)
        }
        return true
    }

    /// Bridges pump-queue events to the main actor. The generation
    /// check happens here so a superseded pump can never speak for a
    /// new load; routing follows the deck's current role, so after
    /// adoption the promoted deck's events drive playback and the
    /// fading deck's stay on the secondary channel.
    private func makeEventSink(_ deck: Deck, generation: Int) -> @Sendable (Event) -> Void {
        { [weak self, weak deck] event in
            Task { @MainActor in
                guard let self, let deck, generation == deck.generation else { return }
                switch event {
                case .firstAudio(let anchor):
                    deck.anchor = anchor
                    if deck === self.primary {
                        deck.timelineAnchored = true
                        if deck.isPlaying { deck.node.play() }
                    } else {
                        self.secondaryHeldReady = true
                    }
                case .ended:
                    deck.isPlaying = false
                case .failed:
                    deck.isPlaying = false
                    deck.hasLoaded = false
                    deck.node.stop()
                case .buffering:
                    break
                }
                if deck === self.primary {
                    self.onEvent?(event)
                } else {
                    self.onSecondaryEvent?(event)
                }
            }
        }
    }

    private func emit(_ deck: Deck, _ event: Event) {
        if deck === primary {
            onEvent?(event)
        } else {
            onSecondaryEvent?(event)
        }
    }

    private func fail(_ deck: Deck, _ generation: Int, _ reason: String) {
        guard generation == deck.generation else { return }
        deck.isPlaying = false
        deck.hasLoaded = false
        deck.activeReader?.cancelReading()
        deck.activeReader = nil
        let node = deck.node
        deck.queue.async { [context = deck.context] in
            context.teardownReader()
            context.wantsPlayback = false
            node.stop()
        }
        emit(deck, .failed(reason))
    }

    private func logLoad(_ deck: Deck, formatID: AudioFormatID, graphRate: Double) {
        func fourCC(_ value: UInt32) -> String {
            let bytes = [24, 16, 8, 0].map { UInt8((value >> UInt32($0)) & 0xFF) }
            let text = String(bytes: bytes, encoding: .ascii) ?? ""
            return text.trimmingCharacters(in: .whitespaces).isEmpty ? String(value) : text
        }
        let equalizer = MoumusicEqualizer.shared
        let gains = equalizer.bandGains.map { String(format: "%+.1f", $0) }.joined(separator: "/")
        var lines = [
            "歌曲：\(deck.logLabel)",
            "播放链：engine（AVAudioEngine 解码链）",
            "源格式：\(fourCC(formatID)) · \(Int(deck.sourceRate)) Hz · \(deck.sourceChannels) 声道",
            "处理格式：Float32 立体声 · \(Int(graphRate)) Hz",
        ]
        if deck.sourceChannels > 2 {
            lines.append("下混：\(deck.sourceChannels) 声道→立体声")
        } else if deck.sourceChannels == 1 {
            lines.append("单声道→立体声")
        }
        if graphRate != deck.sourceRate {
            lines.append("重采样：\(Int(deck.sourceRate)) Hz→\(Int(graphRate)) Hz")
        }
        lines.append("处理节点：EQ \(equalizer.isEnabled ? "开" : "关")（\(gains) dB，前级 \(String(format: "%+.1f", equalizer.preampGain)) dB）· 声道平衡 \(String(format: "%+.2f", equalizer.balance)) · 人声分离 \(equalizer.vocalSteps) 档")
        DiagnosticLogStore.shared.append(
            level: .info, category: "播放链",
            message: "引擎链加载：《\(deck.logLabel)》",
            detail: lines.joined(separator: "\n"))
    }

    private enum EngineError: Error {
        case graphFormat
    }
}
/// Ramp state touched only on the serial ramp queue. File
/// scope (like PumpContext) so the timer's @Sendable handler
/// never touches MainActor-isolated deck state: it writes
/// the two mixer gains directly and hops to the main actor
/// for tempo/EQ. Timing is a monotonic ContinuousClock so
/// wall-clock adjustments cannot jump the fraction.
private final class DeckRampContext: @unchecked Sendable {
    let outgoingMixer: AVAudioMixerNode
    let incomingMixer: AVAudioMixerNode
    let start: ContinuousClock.Instant
    /// Outgoing deck gain at ramp start (its home gain);
    /// the plan's outgoing factor interpolates from here.
    let startOutgoingGain: Float
    var lastSlowIndex = -1

    init(outgoingMixer: AVAudioMixerNode, incomingMixer: AVAudioMixerNode,
         start: ContinuousClock.Instant, startOutgoingGain: Float) {
        self.outgoingMixer = outgoingMixer
        self.incomingMixer = incomingMixer
        self.start = start
        self.startOutgoingGain = startOutgoingGain
    }

    var elapsedSeconds: TimeInterval {
        let duration = start.duration(to: ContinuousClock().now)
        return TimeInterval(duration.components.seconds)
            + TimeInterval(duration.components.attoseconds) / 1e18
    }
}

/// Pump state. Every field is touched only on the pump queue (schedule
/// completions hop back onto it), so no locking is needed; the class is
/// `@unchecked Sendable` solely so completions can capture it.
private final class PumpContext: @unchecked Sendable {
    var queue: DispatchQueue!
    var node: AVAudioPlayerNode?
    var generation = 0
    var reader: AVAssetReader?
    var output: AVAssetReaderTrackOutput?
    var converter: AVAudioConverter?
    var queuedSource: AVAudioPCMBuffer?
    var processingFormat: AVAudioFormat?
    var events: (@Sendable (EngineAudioPlayer.Event) -> Void)?
    var wantsPlayback = false
    var startAtSeconds: TimeInterval = 0
    var anchorSeconds: TimeInterval = 0
    var needsTrim = true
    var aheadFrames = 0
    var eofReached = false
    var endEventSent = false
    var firstAudioSent = false
    var failed = false
    var buffering = false
    var converterFailures = 0
    var zeroProgressSteps = 0
    var pending: AVAudioPCMBuffer?
    var pendingFrames = 0
    /// Timed-start hold (secondary deck): decoded buffers accumulate
    /// here instead of scheduling until the coordinator flushes
    /// them at a host-time entry point.
    var holdForTimedStart = false
    var heldBuffers: [AVAudioPCMBuffer] = []
    var heldFrames = 0
    var timedStartHostTime: UInt64?
    var totalScheduledFrames = 0
    var hpState: Float = 0
    var hpPrevious: Float = 0
    var sampleRate: Double = 48_000
    var chunkFrames = 8_192
    private var scratchStorage: UnsafeMutablePointer<Float>?
    private var scratchCapacity = 0

    func teardownReader() {
        reader?.cancelReading()
        reader = nil
        output = nil
        converter = nil
        queuedSource = nil
        heldBuffers = []
        heldFrames = 0
        timedStartHostTime = nil
    }

    func resetForStart(at seconds: TimeInterval, format: AVAudioFormat?) {
        startAtSeconds = seconds
        anchorSeconds = seconds
        needsTrim = true
        processingFormat = format
        sampleRate = format?.sampleRate ?? 48_000
        chunkFrames = max(Int(sampleRate / 4), 4_096)
        aheadFrames = 0
        eofReached = false
        endEventSent = false
        firstAudioSent = false
        failed = false
        buffering = true
        converterFailures = 0
        zeroProgressSteps = 0
        pending = nil
        pendingFrames = 0
        // A fresh start is never a timed-start hold: an
        // adopted deck seeking with the hold still set would
        // park every buffer forever (timedStartHostTime is
        // nil again here) and go silent. startPump re-arms
        // the hold explicitly for the secondary deck.
        holdForTimedStart = false
        heldBuffers = []
        heldFrames = 0
        timedStartHostTime = nil
        totalScheduledFrames = 0
        hpState = 0
        hpPrevious = 0
    }

    func ensureScratch(capacity: Int) -> UnsafeMutablePointer<Float>? {
        if scratchCapacity < capacity {
            scratchStorage?.deallocate()
            scratchStorage = .allocate(capacity: capacity)
            scratchCapacity = capacity
        }
        return scratchStorage
    }

    deinit { scratchStorage?.deallocate() }
}

extension EngineAudioPlayer {
    /// Fills the schedule-ahead window (~3 s) from the reader. Called on
    /// the pump queue at start and from every buffer-consumed completion.
    private nonisolated static func pump(context: PumpContext, generation: Int) {
        guard context.generation == generation, !context.failed else { return }
        updateBuffering(context: context)
        let targetAhead = Int(context.sampleRate * 3)
        while context.aheadFrames + context.heldFrames < targetAhead, !context.eofReached {
            guard context.generation == generation else { return }
            guard fillChunk(context: context, generation: generation) else { break }
        }
        updateBuffering(context: context)
        if context.eofReached, context.aheadFrames == 0, context.heldFrames == 0,
           context.pendingFrames == 0, !context.endEventSent {
            context.endEventSent = true
            context.events?(.ended)
        }
    }

    /// Converts and schedules one chunk. Returns false when no progress
    /// was made (failure or superseded generation).
    private nonisolated static func fillChunk(context: PumpContext, generation: Int) -> Bool {
        guard context.generation == generation else { return false }
        if context.pending == nil {
            guard let format = context.processingFormat,
                  let buffer = AVAudioPCMBuffer(
                    pcmFormat: format,
                    frameCapacity: AVAudioFrameCount(context.chunkFrames)) else {
                failPump(context: context, generation: generation, reason: "无法分配解码缓冲")
                return false
            }
            context.pending = buffer
            context.pendingFrames = 0
        }
        while context.pendingFrames < context.chunkFrames, !context.eofReached {
            guard context.generation == generation else { return false }
            guard convertStep(context: context, generation: generation) else { return false }
        }
        if context.pendingFrames > 0 {
            guard context.generation == generation else { return false }
            schedulePending(context: context, generation: generation)
            return true
        }
        return context.eofReached
    }

    /// One converter pass appending into the pending chunk.
    private nonisolated static func convertStep(context: PumpContext, generation: Int) -> Bool {
        guard let format = context.processingFormat,
              let pending = context.pending else { return false }
        let wanted = context.chunkFrames - context.pendingFrames
        guard wanted > 0 else { return true }

        if context.converter == nil {
            switch pullSource(context: context) {
            case .buffer(let first):
                guard let converter = AVAudioConverter(from: first.format, to: format) else {
                    failPump(context: context, generation: generation,
                             reason: "不支持的音频格式转换")
                    return false
                }
                context.converter = converter
                context.queuedSource = first
            case .eof:
                context.eofReached = true
                return true
            case .failed(let reason):
                failPump(context: context, generation: generation, reason: reason)
                return false
            }
        }
        guard let converter = context.converter,
              let out = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: AVAudioFrameCount(wanted)) else {
            failPump(context: context, generation: generation, reason: "无法分配转换缓冲")
            return false
        }

        var pullFailure: String?
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if let queued = context.queuedSource {
                context.queuedSource = nil
                inputStatus.pointee = .haveData
                return queued
            }
            switch pullSource(context: context) {
            case .buffer(let buffer):
                inputStatus.pointee = .haveData
                return buffer
            case .eof:
                inputStatus.pointee = .endOfStream
                return nil
            case .failed(let reason):
                pullFailure = reason
                inputStatus.pointee = .noDataNow
                return nil
            }
        }
        guard context.generation == generation else { return false }
        if let pullFailure {
            failPump(context: context, generation: generation, reason: pullFailure)
            return false
        }

        let produced = Int(out.frameLength)
        if produced > 0, let dst = pending.floatChannelData, let src = out.floatChannelData {
            let channels = min(Int(format.channelCount), Int(out.format.channelCount))
            for channel in 0..<channels {
                memcpy(dst[channel].advanced(by: context.pendingFrames),
                       src[channel],
                       produced * MemoryLayout<Float>.size)
            }
            context.pendingFrames += produced
            context.zeroProgressSteps = 0
        }

        switch status {
        case .endOfStream:
            context.eofReached = true
        case .error:
            context.converterFailures += 1
            if context.converterFailures > 3 {
                failPump(context: context, generation: generation,
                         reason: "解码转换持续失败：\(error?.localizedDescription ?? "未知错误")")
                return false
            }
        case .haveData, .inputRanDry:
            if produced == 0 {
                context.zeroProgressSteps += 1
                if context.zeroProgressSteps > 16 {
                    failPump(context: context, generation: generation, reason: "解码无进展")
                    return false
                }
            }
        @unknown default:
            break
        }
        return true
    }

    private enum SourcePull {
        case buffer(AVAudioPCMBuffer)
        case eof
        case failed(String)
    }

    /// Pulls the next decoded PCM buffer from the reader. Blocks on the
    /// pump queue while the network delivers data; a seek/stop cancels
    /// the reader, which makes the blocked call return nil.
    private nonisolated static func pullSource(context: PumpContext) -> SourcePull {
        // Iterative skip: a reader whose timeRange is imprecise can
        // deliver many whole buffers before the seek target; looping
        // keeps stack depth constant where recursion could overflow.
        while true {
        guard let output = context.output, let reader = context.reader else {
            return .failed("解码器已释放")
        }
        guard let sample = output.copyNextSampleBuffer() else {
            if reader.status == .failed {
                return .failed(reader.error?.localizedDescription ?? "解码读取失败")
            }
            return .eof
        }
        guard let buffer = pcmBuffer(from: sample) else {
            return .failed("解码样本格式不受支持")
        }
        if context.needsTrim {
            context.needsTrim = false
            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if pts.isFinite {
                if pts < context.startAtSeconds {
                    // The reader decoded from the preceding sync frame;
                    // drop the priming frames before the requested
                    // start so frame zero is the seek target.
                    let skip = Int(((context.startAtSeconds - pts)
                        * buffer.format.sampleRate).rounded())
                    if skip >= Int(buffer.frameLength) {
                        context.needsTrim = true
                        continue
                    }
                    if skip > 0, let channels = buffer.floatChannelData {
                        let kept = Int(buffer.frameLength) - skip
                        if buffer.format.isInterleaved {
                            let stride = Int(buffer.format.channelCount)
                            memmove(channels[0],
                                    channels[0].advanced(by: skip * stride),
                                    kept * stride * MemoryLayout<Float>.size)
                        } else {
                            for channel in 0..<Int(buffer.format.channelCount) {
                                memmove(channels[channel],
                                        channels[channel].advanced(by: skip),
                                        kept * MemoryLayout<Float>.size)
                            }
                        }
                        buffer.frameLength = AVAudioFrameCount(kept)
                    }
                    context.anchorSeconds = context.startAtSeconds
                } else {
                    context.anchorSeconds = pts
                }
            }
        }
        return .buffer(buffer)
        }
    }

    /// Copies a reader sample buffer (float32, interleaved or not) into
    /// an `AVAudioPCMBuffer` the converter can consume.
    private nonisolated static func pcmBuffer(from sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = CMSampleBufferGetFormatDescription(sample) else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard format.commonFormat == .pcmFormatFloat32 else { return nil }
        let frames = CMSampleBufferGetNumSamples(sample)
        // The reader is configured non-interleaved; if a stream ever
        // arrives interleaved, deinterleave into a layout-preserving
        // non-interleaved buffer (floatChannelData has a single valid
        // pointer for interleaved buffers, so per-channel writes into
        // an interleaved buffer would be invalid).
        let bufferFormat: AVAudioFormat
        if format.isInterleaved {
            // `channelLayout` is optional: formats whose stream
            // description carries no explicit layout (typical for
            // mono/stereo) report nil. Keep the source layout when one
            // exists so multichannel downmixing stays correct; without
            // one, the channel-count initializer supplies the standard
            // layout for the count.
            let deinterleaved: AVAudioFormat?
            if let layout = format.channelLayout {
                deinterleaved = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate,
                    interleaved: false, channelLayout: layout)
            } else {
                deinterleaved = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate,
                    channels: format.channelCount, interleaved: false)
            }
            guard let deinterleaved else { return nil }
            bufferFormat = deinterleaved
        } else {
            bufferFormat = format
        }
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(
                pcmFormat: bufferFormat, frameCapacity: AVAudioFrameCount(frames)),
              let channels = buffer.floatChannelData else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)

        let channelCount = Int(format.channelCount)
        let listSize = MemoryLayout<AudioBufferList>.size
            + max(channelCount - 1, 0) * MemoryLayout<AudioBuffer>.size
        let listRaw = UnsafeMutableRawPointer.allocate(
            byteCount: listSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { listRaw.deallocate() }
        let listPointer = listRaw.assumingMemoryBound(to: AudioBufferList.self)
        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sample,
            bufferListSizeNeededOut: nil,
            bufferListOut: listPointer,
            bufferListSize: listSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            blockBufferOut: &blockBuffer)
        guard status == noErr else { return nil }
        let abl = UnsafeMutableAudioBufferListPointer(listPointer)

        if format.isInterleaved {
            guard let raw = abl.first?.mData else { return nil }
            let src = raw.assumingMemoryBound(to: Float.self)
            for frame in 0..<frames {
                for channel in 0..<channelCount {
                    channels[channel][frame] = src[frame * channelCount + channel]
                }
            }
        } else {
            for channel in 0..<min(channelCount, abl.count) {
                guard let raw = abl[channel].mData else { return nil }
                let bytes = min(frames * MemoryLayout<Float>.size,
                                Int(abl[channel].mDataByteSize))
                memcpy(channels[channel], raw, bytes)
            }
        }
        return buffer
    }

    private nonisolated static func schedulePending(context: PumpContext, generation: Int) {
        guard let buffer = context.pending, context.node != nil else { return }
        buffer.frameLength = AVAudioFrameCount(context.pendingFrames)
        applyDSP(context: context, buffer: buffer)
        let frames = context.pendingFrames
        let isFinal = context.eofReached
        context.pending = nil
        context.pendingFrames = 0
        if context.holdForTimedStart, context.timedStartHostTime == nil {
            // Secondary deck pre-decode: hold the buffer until the
            // coordinator flushes it at the entry host time. The
            // first held buffer still reports firstAudio so the
            // coordinator knows the deck is ready to schedule.
            context.heldBuffers.append(buffer)
            context.heldFrames += frames
            if !context.firstAudioSent {
                context.firstAudioSent = true
                context.events?(.firstAudio(anchor: context.anchorSeconds))
            }
            updateBuffering(context: context)
            return
        }
        scheduleBuffer(context: context, buffer: buffer, frames: frames,
                       isFinal: isFinal, atHostTime: nil, generation: generation)
    }

    /// Flushes held buffers at a sample-accurate host time: the
    /// first buffer is scheduled `at:` the entry time and the node
    /// starts `play(at:)` the same instant, so the deck's frame
    /// zero lands exactly on the outgoing entry downbeat. Later
    /// buffers queue sequentially behind it.
    private nonisolated static func flushHeld(context: PumpContext, generation: Int, atHostTime: UInt64) {
        guard context.generation == generation, let node = context.node else { return }
        context.timedStartHostTime = atHostTime
        // From the timed start on this deck is a playing deck:
        // buffering events must fire for it like the primary's.
        context.wantsPlayback = true
        let startTime = AVAudioTime(hostTime: atHostTime)
        node.play(at: startTime)
        let held = context.heldBuffers
        context.heldBuffers = []
        context.heldFrames = 0
        for (index, buffer) in held.enumerated() {
            let frames = Int(buffer.frameLength)
            let isFinal = context.eofReached && index == held.count - 1
            scheduleBuffer(context: context, buffer: buffer, frames: frames,
                           isFinal: isFinal,
                           atHostTime: index == 0 ? startTime : nil,
                           generation: generation)
        }
        pump(context: context, generation: generation)
    }

    private nonisolated static func scheduleBuffer(context: PumpContext, buffer: AVAudioPCMBuffer,
                                                   frames: Int, isFinal: Bool,
                                                   atHostTime: AVAudioTime?,
                                                   generation: Int) {
        guard let node = context.node else { return }
        context.aheadFrames += frames
        context.totalScheduledFrames += frames
        let completion: AVAudioPlayerNodeCompletionHandler = { [context] _ in
            context.queue.async {
                guard context.generation == generation else { return }
                context.aheadFrames = max(context.aheadFrames - frames, 0)
                if isFinal {
                    if !context.endEventSent {
                        context.endEventSent = true
                        context.events?(.ended)
                    }
                } else {
                    pump(context: context, generation: generation)
                }
            }
        }
        if let atHostTime {
            node.scheduleBuffer(buffer, at: atHostTime, options: [],
                                completionCallbackType: isFinal ? .dataPlayedBack : .dataConsumed,
                                completionHandler: completion)
        } else {
            node.scheduleBuffer(buffer,
                                completionCallbackType: isFinal ? .dataPlayedBack : .dataConsumed,
                                completionHandler: completion)
        }
        if !context.firstAudioSent {
            context.firstAudioSent = true
            context.events?(.firstAudio(anchor: context.anchorSeconds))
            if context.wantsPlayback { node.play() }
        }
        updateBuffering(context: context)
    }

    private nonisolated static func applyDSP(context: PumpContext, buffer: AVAudioPCMBuffer) {
        let params = MoumusicEqualizer.shared.processingParameters()
        guard params.vocalSteps != 0 || abs(params.balance) > 0.001,
              buffer.format.channelCount >= 2,
              let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        guard let scratch = context.ensureScratch(capacity: frames * 2) else { return }
        MoumusicEqualizer.applyEngineDSP(
            left: channels[0], right: channels[1], frames: frames,
            balance: params.balance, vocalSteps: params.vocalSteps,
            hpCoefficient: MoumusicEqualizer.vocalHighPassCoefficient(
                sampleRate: context.sampleRate),
            hpState: &context.hpState,
            hpPreviousInput: &context.hpPrevious,
            scratch: scratch)
    }

    private nonisolated static func updateBuffering(context: PumpContext) {
        let aheadSeconds = Double(context.aheadFrames + context.heldFrames) / context.sampleRate
        let buffering = context.wantsPlayback && !context.eofReached && aheadSeconds < 0.35
        if buffering != context.buffering {
            context.buffering = buffering
            context.events?(.buffering(buffering))
        }
    }

    private nonisolated static func failPump(context: PumpContext, generation: Int, reason: String) {
        guard context.generation == generation, !context.failed else { return }
        context.failed = true
        context.teardownReader()
        context.events?(.failed(reason))
    }
}
#endif
