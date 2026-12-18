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
///     deckA: player → EQ → TimePitch → AutoMix EQ → delay → deckMixer ─┐
///                                                   ├→ mainMixer → out
///     deckB: player → EQ → TimePitch → AutoMix EQ → delay → deckMixer ─┘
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
        /// Coda AutoMix chain (DeckChain): the 4-band automation EQ
        /// and the echo-out delay sit after the user EQ/TimePitch,
        /// so user processing and transition automation never fight
        /// over the same bands. Both are transparent at rest.
        let automixEQ = DeckChain.makeEQ()
        let delay = AVAudioUnitDelay()
        let mixer = AVAudioMixerNode()
        let queue: DispatchQueue
        let context = PumpContext()

        var asset: AVURLAsset?
        /// The URL this deck was loaded from. A reader
        /// failure discards the asset and retries once
        /// from a fresh `AVURLAsset` built on this URL —
        /// the old asset's loader state is exactly what
        /// failed (build144: prepared reader refused to
        /// start, and a second reader on the same asset
        /// failed identically).
        var url: URL?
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
        /// User playback rate (0.5...2) and the Coda AutoMix tempo
        /// bend on top of it; the node rate is their product. The
        /// automation driver writes `tempoFactor` from
        /// `TransitionAutomation` frames; bypass follows Coda's
        /// exact-unity rule (`DeckChain.shouldBypassTimePitch`).
        var userRate: Float = 1
        var tempoFactor: Float = 1
        var logLabel = ""
        /// Last automation EQ global gain written to this
        /// deck (the frame's own value), and the part of
        /// the deck gain that overflowed the mixer's 0…1
        /// range into the EQ as positive dB. Deck gains
        /// above unity (loudness boost half, ride) are
        /// split mixer ≤1 + EQ excess so they stay
        /// audible instead of clamping at the mixer.
        var automixEQGlobalBase: Float = 0
        var gainExcessDB: Float = 0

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
            DeckChain.configureDelay(delay)
        }
    }

    private let engine = AVAudioEngine()
    private let decks: [Deck]
    private var primaryIndex = 0
    private var primary: Deck { decks[primaryIndex] }
    private var secondary: Deck { decks[1 - primaryIndex] }

    private var graphConfigured = false
    private var graphSampleRate: Double = 0
    /// Hardware output format captured when the graph
    /// was (re)connected: a route change moves the
    /// output rate/channels while the internal graph
    /// rate stays, so the pending-rebuild re-evaluation
    /// compares against this baseline instead of the
    /// graph rate (which legitimately differs from the
    /// hardware rate — the master chain resamples).
    private var graphOutputSampleRate: Double = 0
    private var graphOutputChannelCount: AVAudioChannelCount = 0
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

    // Coda AutoMix automation state (5 ms timer on a dedicated
    // queue). The driver steps `TransitionAutomation` frames over
    // the two decks — and, when a pre-rendered segment is armed,
    // splices it in place of the live overlap.
    private let rampQueue = DispatchQueue(label: "kumone.engine-deck-ramp", qos: .userInitiated)

    private var automationTimer: DispatchSourceTimer?
    private var automationGeneration = 0
    /// The armed automation's driver context, held so a
    /// mid-overlap user-rate change can reach the ramp
    /// queue's wall-clock accumulation (the context's
    /// mutable fields are ramp-queue-owned after arming).
    private var activeAutoMixContext: AutoMixDriverContext?

    /// Pre-rendered segment splice chain: segmentNode →
    /// segmentMixer → mainMixer (bus 2). The segment buffer is at
    /// `DeckChain.format`; the mixer converts into the graph rate.
    private let segmentNode = AVAudioPlayerNode()
    private let segmentMixer = AVAudioMixerNode()

    /// Master path (Coda's shipped limiter regime):
    /// mainMixer → peak limiter → masterMixer → output.
    /// The limiter sees the deck sum at unity
    /// (`mainMixerNode.outputVolume` pinned at 1); the
    /// user/fade gain and the ceiling's −1 dB half live
    /// on `masterMixer`, behind it. Decks reserve +3 dB
    /// of loudness headroom (PlayerService home gains);
    /// `masterMakeupDB` folds that 3 dB back into the
    /// limiter's PreGain so bodies keep their level
    /// while the −1 dBFS ceiling holds for deck sums
    /// and time-pitch overshoot alike.
    private let masterLimiter = DeckChain.makeMasterLimiter()
    private let masterMixer = AVAudioMixerNode()
    private(set) var masterMakeupDB: Float = 0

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
                  basic.mSampleRate > 0 else {
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "后台衔接",
                    message: "引擎链预备未完成：《\(logLabel)》",
                    detail: "格式描述不可用（descriptions \(descriptions.count) 条），曲末切换时将现读现解。")
                return
            }
            let channels = max(Int(basic.mChannelsPerFrame), 1)
            var prepared = PreparedSource(
                url: url, asset: asset, track: track,
                duration: assetDuration.isFinite ? max(assetDuration, 0) : 0,
                sampleRate: basic.mSampleRate, channels: channels,
                formatID: basic.mFormatID, readerBundle: nil)
            let readerAttempt = makeReader(
                asset: asset, track: track, startAt: 0,
                channels: channels, sampleRate: basic.mSampleRate,
                startReading: false)
            prepared.readerBundle = readerAttempt.bundle
            preparedSource = prepared
            DiagnosticLogStore.shared.append(
                level: .info, category: "后台衔接",
                message: "引擎链已预备下一首：《\(logLabel)》",
                detail: readerAttempt.bundle != nil
                    ? "元数据已加载，解码器已预创建，曲末切换只剩起泵。"
                    : "元数据已加载，解码器预创建失败（\(readerAttempt.detail)），曲末切换时新建资产重试。")
        } catch {
            // load() retries fully and surfaces real
            // failures; the journal still records why the
            // fast path will not be there.
            DiagnosticLogStore.shared.append(
                level: .warning, category: "后台衔接",
                message: "引擎链预备失败：《\(logLabel)》",
                detail: "预备加载失败：\(error.localizedDescription)，曲末切换时现读现解。")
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
        deck.url = url
        deck.generation += 1
        let generation = deck.generation
        if deck === primary { writeDeckGain(deck, primaryHomeGain) }
        deck.logLabel = logLabel
        deck.userRate = rate
        deck.tempoFactor = 1
        // A fresh load never inherits a transition's automation
        // pose: the Coda chain returns to transparent.
        resetAutoMixChain(deck)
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
                    applyMasterVolume()
                    logLoad(deck, formatID: prepared.formatID, graphRate: graphRate)
                    deck.hasLoaded = true
                    deck.anchor = startAt
                    deck.timelineAnchored = false
                    deck.isPlaying = autoplay
                    let bundle = startAt == 0 ? prepared.readerBundle : nil
                    if bundle == nil { prepared.readerBundle?.reader.cancelReading() }
                    guard await startPump(deck, generation: generation, startAt: startAt,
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
                let probe = descriptions.first.flatMap {
                    CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee
                }
                fail(deck, generation, "无法读取音频格式（descriptions \(descriptions.count) 条，ASBD 采样率 \(probe.map { Int($0.mSampleRate) } ?? -1)，声道 \(probe.map { Int($0.mChannelsPerFrame) } ?? -1)）")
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
            applyMasterVolume()
            logLoad(deck, formatID: basic.mFormatID, graphRate: graphRate)
            deck.hasLoaded = true
            deck.anchor = startAt
            deck.timelineAnchored = false
            deck.isPlaying = autoplay
            guard await startPump(deck, generation: generation, startAt: startAt) else { return generation }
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
        cancelAutoMixAutomation()
        stopSegment()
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
        // Reader rebuild may need the fresh-asset retry
        // (async track reload); the completion fires on
        // every path so the caller's seek bookkeeping
        // can never wedge on a superseded seek.
        Task { [weak self] in
            guard let self else {
                completion()
                return
            }
            let attempt = await self.makeReaderWithRetry(
                deck, startAt: seconds, preparedBundle: nil)
            guard generation == deck.generation else {
                completion()
                return
            }
            guard let reader = attempt.bundle else {
                self.fail(deck, generation, "seek 后无法重建解码器：\(attempt.detail)")
                completion()
                return
            }
            deck.activeReader = reader.reader
            let output = reader.output
            let format = self.processingFormat
            let node = deck.node
            let events = self.makeEventSink(deck, generation: generation)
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
    }

    func setRate(_ rate: Float) {
        // Outside an active automation run, a rate change lands
        // the primary deck back at unity bend. During a run the
        // driver keeps writing the bend absolutely, so it stays
        // the owner.
        if automationTimer == nil {
            primary.tempoFactor = 1
        }
        primary.userRate = rate
        applyDeckRate(primary)
        // The secondary deck shares the user rate so a rate
        // change mid-overlap keeps both decks' beat grids
        // aligned (the tempo bend rides on top per deck).
        secondary.userRate = rate
        applyDeckRate(secondary)
        // The automation driver converts source deltas to
        // wall time with the user rate it captured at arm
        // time; a mid-overlap change must reach it or the
        // midpoint/completion drift by the rate ratio.
        if let context = activeAutoMixContext {
            rampQueue.async { context.outgoingUserRate = rate }
        }
    }

    func setGain(_ value: Float) {
        gain = min(max(value, 0), 1)
        applyMasterVolume()
    }

    /// The user/fade gain behind the limiter, with the
    /// ceiling's −1 dB half folded in. The main mixer
    /// stays at unity so limiting is a property of the
    /// mix, not of the listening level.
    private func applyMasterVolume() {
        engine.mainMixerNode.outputVolume = 1
        masterMixer.outputVolume = min(max(gain, 0), 1)
            * DeckChain.masterCeilingTrimGain
    }

    /// Loudness headroom make-up: decks sit 3 dB down
    /// (reserved headroom); this returns the 3 dB at the
    /// limiter input so bodies play at their trimmed
    /// level and only peaks above the ceiling are taken.
    func setMasterMakeupDB(_ db: Float) {
        masterMakeupDB = min(max(db, 0), 6)
        DeckChain.setMasterLimiterPreGain(
            masterLimiter,
            db: Float(-DeckChain.masterCeilingDBFS) + masterMakeupDB)
    }

    /// Writes a deck gain, splitting any part above
    /// unity into the automation EQ's global gain (the
    /// mixer clamps at 1; the EQ does not), so the
    /// loudness boost half and the transition ride stay
    /// audible. The frame's own EQ global gain is kept
    /// as the base the excess stacks on.
    private func writeDeckGain(_ deck: Deck, _ value: Float) {
        deck.mixer.outputVolume = min(max(value, 0), 1)
        deck.gainExcessDB = value > 1
            ? Float(20 * log10(Double(value))) : 0
        deck.automixEQ.globalGain = deck.automixEQGlobalBase + deck.gainExcessDB
        engineTrace.record(.fader, traceDeck(of: deck),
                           activeAutoMixContext != nil ? .overlapAutomation : .homeGain,
                           Double(value), Double(deck.mixer.outputVolume),
                           Double(deck.gainExcessDB))
    }

    /// Primary deck home gain (resident loudness gain,
    /// B tier): fresh primary loads land here instead of
    /// unity. PlayerService owns the value.
    var primaryHomeGain: Float = 1

    /// Per-deck mixer gain (transition ramp owns these during an
    /// overlap; the primary deck returns to its home gain after).
    func setPrimaryDeckGain(_ value: Float) {
        engineTrace.isEnabled = AutoMixSettingsStore.shared.values.engineTraceEnabled
        writeDeckGain(primary, value)
    }

    func setSecondaryDeckGain(_ value: Float) {
        writeDeckGain(secondary, value)
    }

    /// Effective primary deck gain, including any part
    /// living in the EQ excess.
    var primaryDeckGain: Float {
        primary.mixer.outputVolume
            * Float(pow(10.0, Double(primary.gainExcessDB) / 20.0))
    }

    /// Returns a deck's Coda automation chain to its transparent
    /// pose (neutral EQ, delay dry, unity bend). Called on fresh
    /// loads and transition teardown so a finished seam's pose
    /// never parks on the surviving deck.
    private func resetAutoMixChain(_ deck: Deck) {
        applyAutoMixParameters(TransitionAutomation.DeckParameters(), to: deck, homeGain: nil)
    }

    /// Primary-deck convenience for transition settle paths.
    func resetPrimaryAutoMixChain() {
        resetAutoMixChain(primary)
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
        writeDeckGain(deck, 0)
        deck.tempoFactor = 1
        let generation = await loadDeck(deck, url: url, logLabel: logLabel,
                       startAt: startAt, rate: rate, autoplay: false,
                       configureGraphForSource: false)
        // A superseded load must not touch the deck again:
        // it may have been reloaded or adopted meanwhile.
        guard deck.generation == generation, deck === secondary else { return }
        // loadDeck's startPump runs the pump in hold mode for the
        // secondary deck (see startPump): buffers accumulate held
        // instead of scheduling. The automation driver engages
        // the deck's bend before the entry, so no bypass step
        // lands on the entry downbeat.
        writeDeckGain(deck, 0)
        applyDeckRate(deck)
    }

    /// Set on the main actor when the secondary deck's pump reports
    /// its first held buffer (pump-queue state is never read
    /// cross-queue).
    private var secondaryHeldReady = false
    /// Host time the secondary deck was last scheduled
    /// to start at (seam tail measurement anchor).
    private var secondaryStartHostTime: UInt64?
    /// Seam measurement capture and the nodes its taps
    /// sit on (removed by identity — deck roles flip at
    /// adoption, the nodes do not).
    private var seamCapture: SeamCapture?
    private var seamTapNodes: [AVAudioNode] = []
    /// The capture whose tail measurement is sleeping
    /// off its delay: automation cancellation (the
    /// settle does this right after completion) must
    /// not tear its taps down before it reads.
    private var seamTailPendingCapture: SeamCapture?
    /// Knob-write flight recorder (Coda `EngineTrace`):
    /// off unless the 高级 trace switch is on.
    private let engineTrace = EngineTraceRing()
    /// Single-flight gate for graph rebuilds: route and
    /// configuration changes arrive in bursts, and a
    /// rebuild triggered by our own graph work must not
    /// rebuild again (Coda's own-change suppression
    /// window, as a pure time-window rule).
    private var rebuildGate = RebuildGate()
    /// Delayed re-evaluation for a request refused
    /// inside the suppression window: fires once the
    /// window has passed and rebuilds only if the
    /// graph is no longer valid (see `graphNeedsRebuild`).
    private var pendingRebuildTask: Task<Void, Never>?

    /// Pure rebuild-admission rule: a rebuild is
    /// admitted when none is in flight and the last one
    /// started at least `suppressionWindow` ago (or the
    /// engine is stopped, when waiting would leave
    /// silence). A refused request — in flight or
    /// inside the suppression window — is remembered
    /// as pending and re-evaluated (flight landing, or
    /// the window expiring) against the graph's
    /// current validity instead of being dropped: the
    /// echo of our own rebuild re-evaluates to a valid
    /// graph and costs nothing, while a real route or
    /// rate change that landed inside the window still
    /// gets its rebuild.
    struct RebuildGate: Equatable {
        static let suppressionWindow: TimeInterval = 1.5
        var inFlight = false
        var pending = false
        var lastStartedAt: TimeInterval = -.infinity

        mutating func request(now: TimeInterval, engineRunning: Bool) -> Bool {
            if inFlight {
                pending = true
                return false
            }
            // Own-change suppression: inside the window
            // with the engine running, a rebuild request
            // is usually the echo of the rebuild we just
            // did — but a route change can also land
            // here with the engine still running on a
            // stale graph, so remember it as pending and
            // let the post-window re-evaluation decide
            // from the graph's validity. A route change
            // that actually stops the engine re-enters
            // through the stopped-engine path, which
            // bypasses the window.
            if engineRunning, now - lastStartedAt < Self.suppressionWindow {
                pending = true
                return false
            }
            inFlight = true
            pending = false
            lastStartedAt = now
            return true
        }

        /// The flight landed; returns whether a pending
        /// request should be re-evaluated now.
        mutating func finish() -> Bool {
            inFlight = false
            let again = pending
            pending = false
            return again
        }

        /// The suppression window expired with no flight
        /// to land: consume the pending request for
        /// re-evaluation. Returns false while a flight
        /// is in progress — its landing owns the
        /// pending request then.
        mutating func consumePendingForReevaluation() -> Bool {
            guard !inFlight else { return false }
            let again = pending
            pending = false
            return again
        }

        /// Seconds until the suppression window passes
        /// (0 once it has), for scheduling the pending
        /// re-evaluation.
        func suppressionRemaining(now: TimeInterval) -> TimeInterval {
            max(Self.suppressionWindow - (now - lastStartedAt), 0)
        }
    }

    /// Spells the trace ring out to a seamtraces file
    /// (no-op while the trace switch is off) and
    /// journals the file name. Only the snapshot (a
    /// bounded copy of Sendable entries) happens on
    /// the main actor; rendering, writing and pruning
    /// run detached so a dump can never stall the
    /// actor the watchdog watches — the journal line
    /// lands when the file does.
    func dumpEngineTrace(reason: String) {
        engineTrace.isEnabled = AutoMixSettingsStore.shared.values.engineTraceEnabled
        guard engineTrace.isEnabled else { return }
        let entries = engineTrace.snapshot()
        let total = engineTrace.total
        Task.detached(priority: .utility) {
            guard let file = EngineTrace.write(entries, reason: reason, total: total) else { return }
            await MainActor.run {
                DiagnosticLogStore.shared.append(
                    level: .info, category: "自动过渡",
                    message: "引擎轨迹已落盘",
                    detail: "seamtraces/\(file)（\(reason)）")
            }
        }
    }

    private func traceDeck(of deck: Deck) -> TraceDeck {
        deck === primary ? .primary : .secondary
    }

    /// True when the secondary deck holds decoded audio ready to
    /// flush at a timed start.
    var secondaryIsReady: Bool {
        secondary.hasLoaded && secondaryHeldReady
    }

    /// Engages the secondary deck's tempo bend ahead of
    /// scheduling, so `scheduleSecondary`'s latency compensation
    /// reads the bypass state the entry will actually render
    /// with.
    func setSecondaryTempoFactor(_ factor: Float) {
        secondary.tempoFactor = factor
        applyDeckRate(secondary)
    }

    /// Schedules the secondary deck's held buffers to start exactly
    /// when the primary deck's media position reaches `entry`
    /// (an outgoing downbeat), on the shared render clock. Returns
    /// false when the entry is too close (or already past) to land
    /// the start cleanly.
    func scheduleSecondary(atPrimaryMediaTime entry: TimeInterval,
                           outgoingRamp: TransitionAutomation.TempoRamp? = nil,
                           extraWallDelay: TimeInterval = 0,
                           primaryBentAtEntry: Bool = false,
                           referenceIsSegment: Bool = false) -> Bool {
        let deck = secondary
        guard deck.hasLoaded, secondaryHeldReady,
              let renderTime = primary.node.lastRenderTime,
              let playerTime = primary.node.playerTime(forNodeTime: renderTime),
              playerTime.sampleTime >= 0,
              let format = processingFormat, format.sampleRate > 0 else { return false }
        let mediaAtRender = primary.anchor + Double(playerTime.sampleTime) / format.sampleRate
        // The entry is crossed through the tempo ramp, so
        // the source→wall conversion must integrate the
        // ramp (∫ds/r(s)) instead of dividing by the
        // instantaneous rate at schedule time — at the arm
        // point the ramp has not started and the naive
        // conversion misplaces the entry by up to half a
        // second at full bend. `extraWallDelay` carries
        // wall-clock offsets that are not source positions
        // (the segment tail window).
        let userRate = max(Double(primary.userRate), 0.1)
        var deltaWall: TimeInterval
        if let outgoingRamp {
            deltaWall = outgoingRamp.wallSeconds(from: mediaAtRender, to: entry) / userRate
        } else {
            let primaryRate = max(Double(primary.userRate * primary.tempoFactor), 0.1)
            deltaWall = (entry - mediaAtRender) / primaryRate
        }
        deltaWall += extraWallDelay
        guard deltaWall >= 0.2 else { return false }
        // Segment mode measures the tail distance, so the
        // guard above cannot see a splice point already
        // past: refuse a late arm and let the caller fall
        // back to live automation instead of splicing
        // misaligned material.
        if referenceIsSegment {
            guard mediaAtRender <= entry + 0.05 else { return false }
        }
        // The secondary deck's TimePitch runs unbypassed (the
        // primary's is bypassed at unity), so its algorithmic
        // latency would land the audible entry after the
        // downbeat; advance the timed start by the latency
        // difference so frame zero is heard on the grid.
        let secondaryLatency = deck.timePitch.bypass ? 0 : deck.timePitch.auAudioUnit.latency
        // The primary is still bypassed at schedule time
        // but renders the entry bent (unbypassed); count
        // its TimePitch latency then, or the entry lands
        // that much early.
        // In segment mode the reference is the segment
        // chain (no TimePitch): the seam calibration
        // already aligns the segment to the primary's
        // audible timeline, so the incoming deck advances
        // by its own latency only — subtracting the
        // primary's again would land it a TimePitch
        // latency late against the tail window.
        let primaryLatency = referenceIsSegment
            ? 0
            : ((primary.timePitch.bypass && !primaryBentAtEntry)
                ? 0 : primary.timePitch.auAudioUnit.latency)
        let compensation = min(max(secondaryLatency - primaryLatency, -0.5), 0.5)
        // The compensated start must stay in the future; a
        // negative host-time offset would land the entry in
        // the past. Refusing lets the caller retry on the
        // next downbeat instead.
        guard deltaWall - compensation >= 0.05 else { return false }
        let targetHost = renderTime.hostTime
            + AVAudioTime.hostTime(forSeconds: deltaWall - compensation)
        secondaryStartHostTime = targetHost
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

    /// Tears the secondary deck down (transition cancel / seam end).
    func stopSecondary() {
        secondaryHeldReady = false
        secondaryStartHostTime = nil
        stopDeck(secondary)
        writeDeckGain(secondary, 0)
        secondary.tempoFactor = 1
        resetAutoMixChain(secondary)
    }

    // MARK: - Coda AutoMix automation driver

    /// Applies one `DeckParameters` pose to a deck: fader (× home
    /// gain when given), tempo bend, the 4-band automation EQ and
    /// the echo delay. Main-actor; the 5 ms driver hops here for
    /// every write so deck state stays single-owner.
    private func applyAutoMixParameters(_ params: TransitionAutomation.DeckParameters,
                                to deck: Deck, homeGain: Float?) {
        deck.automixEQGlobalBase = params.eqGlobalGain
        if let homeGain {
            writeDeckGain(deck, params.fader * homeGain)
        } else {
            deck.automixEQ.globalGain = params.eqGlobalGain + deck.gainExcessDB
        }
        if deck.tempoFactor != params.rate {
            engineTrace.record(.rate, traceDeck(of: deck), .overlapAutomation,
                               Double(deck.tempoFactor), Double(params.rate), 0)
            deck.tempoFactor = params.rate
            applyDeckRate(deck)
        }
        let eq = deck.automixEQ
        eq.bands[DeckChain.Band.low.rawValue].gain = params.lowGain
        eq.bands[DeckChain.Band.mid.rawValue].gain = params.midGain
        eq.bands[DeckChain.Band.high.rawValue].gain = params.highGain
        let highPass = eq.bands[DeckChain.Band.highPass.rawValue]
        highPass.bypass = params.highPassBypassed
        highPass.frequency = params.highPassFrequency
        deck.delay.wetDryMix = params.delayWetDryMix
        deck.delay.feedback = params.delayFeedback
        deck.delay.delayTime = params.delayTime
    }

    /// Starts the Coda automation for an armed hand-over. The
    /// secondary deck must already be scheduled (or, with a
    /// segment, loaded for the tail resume). The driver reads the
    /// outgoing deck's media position each tick:
    ///
    /// - before the entry (`outPoint`), it walks the outgoing
    ///   tempo ramp and holds the incoming deck at its bent rate;
    /// - across the overlap it applies `TransitionAutomation`
    ///   frames (faders × home gains, ride on the incoming side);
    /// - with a segment armed, it splices the segment at
    ///   `spliceStart`, crossfades the decks out/in over the
    ///   segment's head/tail windows, and resumes the incoming
    ///   deck at `incomingResume`.
    ///
    /// `onMidpoint` fires once at the audible hand-over (where
    /// the caller advances queue identity); `onComplete` fires
    /// when the overlap is over. Both run on the main actor.
    func startAutoMixAutomation(planned: PlannedTransition,
                                segment: TransitionSegment?,
                                outgoingHomeGain: Float,
                                incomingHomeGain: Float,
                                fadeCurve: AutoMixSettingsStore.FadeCurve,
                                seamOutgoingFileURL: URL? = nil,
                                seamIncomingFileURL: URL? = nil,
                                onMidpoint: @escaping @MainActor () -> Void,
                                onComplete: @escaping @MainActor () -> Void) {
        cancelAutoMixAutomation()
        automationGeneration += 1
        let generation = automationGeneration
        let outgoing = primary
        let incoming = secondary
        let settings = AutoMixSettingsStore.shared.values
        engineTrace.isEnabled = settings.engineTraceEnabled
        let context = AutoMixDriverContext(
            planned: planned,
            segment: segment,
            outgoingHomeGain: outgoingHomeGain,
            incomingHomeGain: incomingHomeGain,
            fadeCurve: fadeCurve,
            sampleRate: processingFormat?.sampleRate ?? 0,
            outgoingNode: outgoing.node,
            outgoingAnchor: outgoing.anchor,
            outgoingUserRate: outgoing.userRate)
        context.headLatencyPinMS = settings.headLatencyPinMS
        engineTrace.record(.play, .primary, .overlapAutomation,
                           context.entryMediaTime, Double(generation), 0)
        if segment != nil {
            engineTrace.record(.scheduleSegment, .segment, .spliceHead,
                               segment?.spliceStart ?? 0, 0, 0)
            context.segmentNode = segmentNode
            segmentMixer.outputVolume = 0
            segmentNode.stop()
            // Seam latency learning: tap each source at
            // its mixer so the head/tail offsets can be
            // measured against the source files after the
            // splice plays (Coda's output-tap measurement,
            // per-source lanes).
            let capture = SeamCapture()
            context.seamCapture = capture
            context.seamOutgoingFileURL = seamOutgoingFileURL
            context.seamIncomingFileURL = seamIncomingFileURL
            context.incomingStartHostTime = secondaryStartHostTime
            seamCapture = capture
            seamTapNodes = [outgoing.mixer, segmentMixer, incoming.mixer]
            installSeamTap(on: outgoing.mixer, lane: 0, capture: capture)
            installSeamTap(on: segmentMixer, lane: 1, capture: capture)
            installSeamTap(on: incoming.mixer, lane: 2, capture: capture)
        } else if engineTrace.isEnabled {
            // Live path with the trace on: capture both
            // decks so the seam's level line (RMS/peak per
            // side) can be journalled at completion. The
            // taps come down with the automation, exactly
            // like the segment capture's.
            let capture = SeamCapture()
            context.seamCapture = capture
            seamCapture = capture
            seamTapNodes = [outgoing.mixer, incoming.mixer]
            installSeamTap(on: outgoing.mixer, lane: 0, capture: capture)
            installSeamTap(on: incoming.mixer, lane: 2, capture: capture)
        }
        activeAutoMixContext = context
        // The incoming deck's bend is engaged before its entry so
        // the TimePitch latency step never lands on the downbeat.
        incoming.tempoFactor = context.incomingBentRate
        applyDeckRate(incoming)
        let timer = DispatchSource.makeTimerSource(queue: rampQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5))
        automationTimer = timer
        // Completion first journals the seam's captured
        // levels and dumps the trace ring, then hands
        // over to the caller's settle (which tears the
        // capture down).
        let wrappedComplete: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.journalSeamLevels(context: context)
            self.dumpEngineTrace(reason: context.segment != nil ? "segment-seam" : "live-seam")
            onComplete()
        }
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.stepAutoMixAutomation(context: context, generation: generation,
                                       outgoing: outgoing, incoming: incoming,
                                       timer: timer,
                                       onMidpoint: onMidpoint, onComplete: wrappedComplete)
        }
        timer.resume()
    }

    /// Journals the seam capture's per-lane levels
    /// (RMS/peak) at completion — the line that answers
    /// "how loud was each side of that seam" without
    /// guesswork. Segment seams read three lanes
    /// (outgoing / segment / incoming), live seams two.
    private func journalSeamLevels(context: AutoMixDriverContext) {
        guard let capture = context.seamCapture else { return }
        var parts: [String] = []
        let lanes: [(Int, String, TraceDeck)] = context.segment != nil
            ? [(0, "出场", .primary), (1, "片段", .segment), (2, "入场", .secondary)]
            : [(0, "出场", .primary), (2, "入场", .secondary)]
        for (lane, name, deck) in lanes {
            guard let levels = capture.laneLevels(lane) else { continue }
            engineTrace.record(.level, deck, .seamLevels, levels.rms, levels.peak, 0)
            parts.append(String(
                format: "%@ rms %.3f peak %.3f", name, levels.rms, levels.peak))
        }
        guard !parts.isEmpty else { return }
        DiagnosticLogStore.shared.append(
            level: .info, category: "自动过渡",
            message: "seam 电平",
            detail: parts.joined(separator: "；")
                + String(format: "；render 欠载累计 %d 次", engineTrace.underrunCount))
    }

    /// One driver tick (ramp queue). Reads the outgoing playhead,
    /// decides the pose, and hops to the main actor to apply it.
    /// Segment scheduling happens here because host-time math
    /// wants the render clock, not the main actor's schedule.
    private nonisolated func stepAutoMixAutomation(context: AutoMixDriverContext,
                                       generation: Int,
                                       outgoing: Deck, incoming: Deck,
                                       timer: DispatchSourceTimer,
                                       onMidpoint: @escaping @MainActor () -> Void,
                                       onComplete: @escaping @MainActor () -> Void) {
        // Render-underrun sentinel (iOS stand-in for
        // Coda's macOS overload sentinel): the 5 ms
        // driver arriving ≥25 ms late means the render
        // cadence slipped under load.
        if let hostTime = context.outgoingNode.lastRenderTime?.hostTime {
            if let last = context.lastTickHostTime, hostTime > last {
                let gapMS = SeamCapture.seconds(hostTime - last) * 1000
                if gapMS >= 25 {
                    Task { @MainActor in
                        guard generation == self.automationGeneration else { return }
                        self.engineTrace.noteRenderUnderrun(lateMilliseconds: gapMS)
                    }
                }
            }
            context.lastTickHostTime = hostTime
        }
        guard let mediaTime = Self.deckMediaTime(context: context) else { return }
        let entry = context.entryMediaTime
        let elapsed = mediaTime - entry

        if let segment = context.segment {
            stepSegmentSplice(context: context, segment: segment,
                              mediaTime: mediaTime, generation: generation,
                              outgoing: outgoing, incoming: incoming,
                              timer: timer, onMidpoint: onMidpoint, onComplete: onComplete)
            return
        }

        if elapsed < 0 {
            // Pre-entry: outgoing tempo ramp + incoming held bent.
            let rate = context.tempoRamp?.rate(at: mediaTime) ?? 1
            context.lastMediaTime = mediaTime
            context.lastOutgoingRate = rate
            Task { @MainActor in
                guard generation == self.automationGeneration else { return }
                if outgoing.tempoFactor != rate {
                    outgoing.tempoFactor = rate
                    self.applyDeckRate(outgoing)
                }
            }
            return
        }

        // Frame elapsed is wall-clock seconds since the entry
        // (Coda's overlapDuration is blended-tempo wall time),
        // while the playhead advances in source seconds at
        // userRate × tempo bend. Accumulate Δsource / rate so
        // the swap lands on the beat grid under any bend.
        let userRate = max(Double(context.outgoingUserRate), 0.1)
        if let last = context.lastMediaTime, last >= entry {
            context.wallElapsed += max(0, mediaTime - last)
                / (userRate * Double(max(context.lastOutgoingRate, 0.1)))
        } else {
            let entryRate = context.tempoRamp?.rate(at: entry)
                ?? context.lastOutgoingRate
            context.wallElapsed = elapsed
                / (userRate * Double(max(entryRate, 0.1)))
        }
        context.lastMediaTime = mediaTime
        let frame = TransitionAutomation.frame(
            plan: context.planned.plan, style: context.planned.style,
            elapsed: context.wallElapsed, geometry: context.geometry)
        context.lastOutgoingRate = frame.outgoing.rate
        let rideGain = Float(pow(10.0, context.planned.rideDB / 20.0))
        var outgoingParams = frame.outgoing
        var incomingParams = frame.incoming
        // Cyanic's fade-curve setting remaps the fader law only;
        // EQ/delay/rate timing stays Coda's. Remap runs on the
        // unit fader before the ride gain is folded in.
        outgoingParams.fader = context.fadeCurve.remap(
            outgoingParams.fader, incoming: false, progress: frame.progress)
        incomingParams.fader = context.fadeCurve.remap(
            incomingParams.fader, incoming: true, progress: frame.progress)
        incomingParams.fader *= rideGain
        let fireMidpoint = frame.midpointReached && !context.midpointFired
        if fireMidpoint { context.midpointFired = true }
        // Fire completion once on the ramp queue: the
        // timer cancel lands on the main actor, and extra
        // ticks in between must not re-fire onComplete.
        let complete = frame.isComplete && !context.completedFired
        if complete { context.completedFired = true }
        Task { @MainActor in
            guard generation == self.automationGeneration else { return }
            self.applyAutoMixParameters(outgoingParams, to: outgoing,
                                        homeGain: context.outgoingHomeGain)
            self.applyAutoMixParameters(incomingParams, to: incoming,
                                        homeGain: context.incomingHomeGain)
            if fireMidpoint { onMidpoint() }
            if complete {
                timer.setEventHandler {}
                timer.cancel()
                self.automationTimer = nil
                self.activeAutoMixContext = nil
                onComplete()
            }
        }
    }

    /// Segment splice stepping. Timeline (outgoing media time):
    /// at `spliceStart` the segment buffer starts (host-time
    /// scheduled), the outgoing deck crossfades out over
    /// `handoffIn`, the segment carries the overlap, and at
    /// `handoffOutStart` the incoming deck — cued at
    /// `incomingResume` — crossfades in over `handoffOut`.
    private nonisolated func stepSegmentSplice(context: AutoMixDriverContext,
                                   segment: TransitionSegment,
                                   mediaTime: TimeInterval,
                                   generation: Int,
                                   outgoing: Deck, incoming: Deck,
                                   timer: DispatchSourceTimer,
                                   onMidpoint: @escaping @MainActor () -> Void,
                                   onComplete: @escaping @MainActor () -> Void) {
        if !context.segmentStarted {
            guard mediaTime >= segment.spliceStart - 0.25 else {
                // Still pre-splice: walk the outgoing tempo ramp.
                let rate = context.tempoRamp?.rate(at: mediaTime) ?? 1
                Task { @MainActor in
                    guard generation == self.automationGeneration else { return }
                    if outgoing.tempoFactor != rate {
                        outgoing.tempoFactor = rate
                        self.applyDeckRate(outgoing)
                    }
                }
                return
            }
            context.segmentStarted = true
            // Segment progress is wall-clock driven (see the
            // accumulation below): the rendered outgoing
            // timeline freezes once the overlap ends, so it
            // cannot pace the settle/post-roll tail. The
            // offset starts negative by the release lead —
            // the buffer is host-scheduled that far ahead.
            context.segmentWallOffset = 0
            context.segmentLastHostTime = context.outgoingNode.lastRenderTime?.hostTime
            // Host-time the buffer so its first sample lands on
            // the splice point of the outgoing deck's clock.
            var startTime: AVAudioTime?
            if let renderTime = context.outgoingNode.lastRenderTime,
               context.sampleRate > 0 {
                // A step plan (no ramp) is still at unity
                // at the splice — its bend lands at the
                // out point, half a second later.
                let bentRate = context.tempoRamp?.rate(at: segment.spliceStart)
                    ?? 1
                let rate = max(Double(context.outgoingUserRate * bentRate), 0.1)
                // Coda's seam-latency calibration: the splice
                // is advanced by the learned head compensation
                // so the rendered head lands on the deck's
                // audible timeline, not its render timeline.
                let compensation = SeamLatencyStore.shared
                    .headCompensationSeconds(pin: context.headLatencyPinMS)
                // Coda's SeamRelease: the live deck's audio
                // emerges `compensation` after its player
                // clock, so the segment (no such delay) is
                // held back by that amount, not advanced.
                let deltaWall = SeamRelease.lead(
                    rawLead: segment.spliceStart - mediaTime,
                    deckRate: rate, compensation: compensation)
                context.segmentWallOffset = -deltaWall
                context.segmentLastHostTime = renderTime.hostTime
                // A start time only milliseconds out would
                // expire during a main-actor hop; schedule
                // here on the ramp queue, and treat a
                // sub-10ms lead as "now" rather than a
                // host time already in the past.
                startTime = deltaWall >= 0.01
                    ? AVAudioTime(hostTime: renderTime.hostTime
                        + AVAudioTime.hostTime(forSeconds: deltaWall))
                    : nil
                SeamLatencyStore.shared.noteArmed(
                    milliseconds: compensation * 1000,
                    pinned: context.headLatencyPinMS != nil)
                // Measurement anchors: when the segment
                // actually starts, when the deck's clock
                // crosses the splice (no compensation —
                // the compensation is what the measurement
                // judges), and what was applied.
                context.segmentStartHostTime = startTime?.hostTime ?? renderTime.hostTime
                context.deckSpliceHostTime = renderTime.hostTime
                    + AVAudioTime.hostTime(
                        forSeconds: max(segment.spliceStart - mediaTime, 0) / rate)
                context.appliedCompensationMS = compensation * 1000
            }
            // Schedule on this queue (player-node scheduling
            // is thread-safe): the main-actor hop could
            // outlast the release lead and land the head
            // crossfade late. The node was captured at arm
            // time; the mixer was silenced there too.
            if !context.cancelled, let node = context.segmentNode {
                node.stop()
                node.scheduleBuffer(segment.buffer, at: startTime, options: [])
                node.play()
            }
            return
        }

        // Wall-clock segment progress: accumulate render
        // host-time deltas. The buffer plays at rendered
        // (wall) speed, so host time paces it exactly —
        // including through the frozen-source settle/
        // post-roll tail, after the outgoing source ends,
        // and under any user rate or bend.
        if let hostTime = context.outgoingNode.lastRenderTime?.hostTime {
            if let last = context.segmentLastHostTime, hostTime >= last {
                context.segmentWallOffset += Double(hostTime - last)
                    / Double(AVAudioTime.hostTime(forSeconds: 1))
            }
            context.segmentLastHostTime = hostTime
        }
        let segmentOffset = context.segmentWallOffset
        let headProgress = segment.handoffIn > 0
            ? min(max(segmentOffset / segment.handoffIn, 0), 1) : 1
        let tailStart = segment.handoffOutStart
        let tailProgress = segment.handoffOut > 0
            ? min(max((segmentOffset - tailStart) / segment.handoffOut, 0), 1) : 0
        let fireMidpoint = segmentOffset >= segment.midpointOffset && !context.midpointFired
        if fireMidpoint { context.midpointFired = true }
        let complete = segmentOffset >= segment.duration && !context.completedFired
        if complete { context.completedFired = true }
        // Seam latency learning triggers. Head: once the
        // segment has played solo past the head window.
        // Tail: at completion, measured after a short
        // delay so the incoming deck's solo window past
        // the tail is captured too.
        if !context.headMeasured, segmentOffset >= segment.handoffIn + 0.9 {
            context.headMeasured = true
            let capture = context.seamCapture
            let segmentStart = context.segmentStartHostTime
            let deckSplice = context.deckSpliceHostTime
            let applied = context.appliedCompensationMS
            let outgoingFile = context.seamOutgoingFileURL
            let deckRate = Double(context.outgoingUserRate)
                * Double(context.tempoRamp?.rate(at: segment.spliceStart) ?? 1)
            Task { @MainActor in
                self.measureSeamHead(
                    segment: segment, capture: capture,
                    segmentStartHostTime: segmentStart,
                    deckSpliceHostTime: deckSplice,
                    appliedCompensationMS: applied,
                    outgoingFile: outgoingFile, deckRate: deckRate)
            }
        }
        if complete, !context.tailMeasured {
            context.tailMeasured = true
            let capture = context.seamCapture
            let segmentStart = context.segmentStartHostTime
            let incomingStart = context.incomingStartHostTime
            let incomingFile = context.seamIncomingFileURL
            let incomingDeckRate = Double(context.outgoingUserRate)
                * Double(context.incomingBentRate)
            Task { @MainActor in
                self.seamTailPendingCapture = capture
                try? await Task.sleep(nanoseconds: 700_000_000)
                self.measureSeamTail(
                    segment: segment, capture: capture,
                    segmentStartHostTime: segmentStart,
                    incomingStartHostTime: incomingStart,
                    incomingFile: incomingFile,
                    incomingDeckRate: incomingDeckRate)
            }
        }
        Task { @MainActor in
            guard generation == self.automationGeneration else { return }
            self.writeDeckGain(outgoing, Float(1 - headProgress) * context.outgoingHomeGain)
            self.segmentMixer.outputVolume = Float(headProgress) * Float(1 - tailProgress)
            if tailProgress > 0 {
                self.writeDeckGain(incoming, Float(tailProgress) * context.incomingHomeGain)
            }
            if fireMidpoint { onMidpoint() }
            if complete {
                timer.setEventHandler {}
                timer.cancel()
                self.automationTimer = nil
                self.activeAutoMixContext = nil
                self.stopSegment()
                onComplete()
            }
        }
    }

    /// Post-overlap settling: walks the surviving deck's rate
    /// back to unity and releases the gain ride, per
    /// `TransitionAutomation.settleFrame`, and rings out an
    /// echo-out tail on the outgoing deck when one was thrown.
    /// Runs on the primary deck (post-adoption); `outgoing` is
    /// the deck that just handed over, or nil when it is gone.
    func startAutoMixSettle(planned: PlannedTransition,
                            homeGain: Float,
                            onDone: @escaping @MainActor () -> Void) {
        cancelAutoMixAutomation()
        automationGeneration += 1
        let generation = automationGeneration
        let deck = primary
        let geometry = TransitionAutomation.Geometry(plan: planned.plan)
        let echoRinging = planned.style.outroEffect == .echoOut
        let started = ContinuousClock().now
        var doneFired = false
        let timer = DispatchSource.makeTimerSource(queue: rampQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(25))
        automationTimer = timer
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let elapsedDuration = started.duration(to: ContinuousClock().now)
            let elapsed = TimeInterval(elapsedDuration.components.seconds)
                + TimeInterval(elapsedDuration.components.attoseconds) / 1e18
            let settle = TransitionAutomation.settleFrame(
                plan: planned.plan, restoringRate: true,
                echoTailRinging: echoRinging, elapsed: elapsed, geometry: geometry)
            let ride = TransitionAutomation.rideDB(planned.rideDB, secondsAfterOverlap: elapsed)
            let rideGain = Float(pow(10.0, ride / 20.0))
            let done = settle.rateRestoreDone && settle.echoTailDone && ride == 0 && !doneFired
            if done { doneFired = true }
            Task { @MainActor in
                guard generation == self.automationGeneration else { return }
                if deck.tempoFactor != settle.incomingRate {
                    deck.tempoFactor = settle.incomingRate
                    self.applyDeckRate(deck)
                }
                self.writeDeckGain(deck, homeGain * rideGain)
                if echoRinging {
                    // Post-adoption the outgoing deck is the
                    // secondary; its delay tail rings out here.
                    self.secondary.delay.wetDryMix = settle.outgoingDelayWetDryMix
                    self.secondary.delay.feedback = settle.outgoingDelayFeedback
                }
                if done {
                    timer.setEventHandler {}
                    timer.cancel()
                    self.automationTimer = nil
                    deck.tempoFactor = 1
                    self.applyDeckRate(deck)
                    self.writeDeckGain(deck, homeGain)
                    onDone()
                }
            }
        }
        timer.resume()
    }

    func cancelAutoMixAutomation() {
        automationGeneration += 1
        if let context = activeAutoMixContext {
            rampQueue.async { context.cancelled = true }
        }
        // Clear the handler before cancelling: the handler
        // strongly captures its timer, and a cancelled
        // source that keeps its handler retains the whole
        // driver context (segment buffer included) forever.
        automationTimer?.setEventHandler {}
        automationTimer?.cancel()
        automationTimer = nil
        activeAutoMixContext = nil
        if seamTailPendingCapture == nil
            || seamTailPendingCapture !== seamCapture {
            endSeamCapture()
        }
    }

    /// True while an automation or settle run owns deck
    /// parameters (transition teardown must cancel it even
    /// after the seam state itself has been cleared).
    var autoMixAutomationActive: Bool { automationTimer != nil }

    /// Stops the segment splice chain and silences it.
    func stopSegment() {
        segmentNode.stop()
        segmentMixer.outputVolume = 0
    }

    // MARK: - Seam latency measurement

    private func installSeamTap(on node: AVAudioNode, lane: Int,
                                capture: SeamCapture) {
        node.removeTap(onBus: 0)
        node.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, when in
            capture.append(lane: lane, buffer: buffer, when: when)
        }
    }

    private func endSeamCapture() {
        guard seamCapture != nil else { return }
        seamCapture = nil
        for node in seamTapNodes { node.removeTap(onBus: 0) }
        seamTapNodes = []
    }

    private func noteSeamUnmeasured(head: Bool, reason: String) {
        let current = SeamLatencyStore.shared.current.calibration.headMilliseconds
        if head {
            SeamLatencyStore.shared.noteHead("unmeasured(\(reason))")
            DiagnosticLogStore.shared.append(
                level: .info, category: "自动过渡",
                message: "seam 延迟未学习",
                detail: String(
                    format: "头部测量不可用（%@），保留当前补偿 %.1fms", reason, current))
        } else {
            SeamLatencyStore.shared.noteTail("unmeasured(\(reason))")
            DiagnosticLogStore.shared.append(
                level: .info, category: "自动过渡",
                message: "seam 尾部测量不可用",
                detail: "尾部测量不可用（\(reason)），仅观察项无影响")
        }
    }

    /// Head measurement (Coda's `headWindows`): the
    /// outgoing deck solo before the splice vs the
    /// segment solo after the head window, both matched
    /// against the outgoing file. The offset difference
    /// folds into the learned compensation.
    private func measureSeamHead(segment: TransitionSegment,
                                 capture: SeamCapture?,
                                 segmentStartHostTime: UInt64?,
                                 deckSpliceHostTime: UInt64?,
                                 appliedCompensationMS: Double,
                                 outgoingFile: URL?,
                                 deckRate: Double) {
        guard let capture, let segmentStartHostTime, let deckSpliceHostTime else {
            noteSeamUnmeasured(head: true, reason: "capture")
            return
        }
        guard let outgoingFile else {
            noteSeamUnmeasured(head: true, reason: "stream")
            return
        }
        guard let deckOrigin = capture.laneOrigin(0) else {
            noteSeamUnmeasured(head: true, reason: "capture")
            return
        }
        // Before: deck solo ending 20 ms before the splice.
        let beforeEnd = deckSpliceHostTime - AVAudioTime.hostTime(forSeconds: 0.02)
        let earliest = deckOrigin + AVAudioTime.hostTime(forSeconds: 0.01)
        guard beforeEnd > earliest else {
            noteSeamUnmeasured(head: true, reason: "short")
            return
        }
        let beforeDuration = min(0.30, SeamCapture.seconds(beforeEnd - earliest))
        guard beforeDuration >= SeamOffsetMeter.minimumWindow else {
            noteSeamUnmeasured(head: true, reason: "short")
            return
        }
        let beforeStart = beforeEnd - AVAudioTime.hostTime(forSeconds: beforeDuration)
        let beforeExpected = segment.spliceStart - deckRate * (0.02 + beforeDuration)
        guard beforeExpected > 1,
              let beforeProbe = capture.window(
                lane: 0, fromHostTime: beforeStart, duration: beforeDuration)
        else {
            noteSeamUnmeasured(head: true, reason: "edge")
            return
        }
        // After: segment solo from handoffIn + 0.30.
        let afterOffset = segment.handoffIn + 0.30
        let afterStart = segmentStartHostTime + AVAudioTime.hostTime(forSeconds: afterOffset)
        let afterExpected = segment.outgoingTime(at: afterOffset)
        let afterRate = TransitionSegment.sourceRate(in: segment.outgoing, at: afterOffset)
        guard afterExpected > 1, afterRate > 0,
              let afterProbe = capture.window(
                lane: 1, fromHostTime: afterStart, duration: 0.30)
        else {
            noteSeamUnmeasured(head: true, reason: "edge")
            return
        }
        let captureRate = capture.laneRate(1)
        Task.detached(priority: .utility) { [weak self] in
            let measurement = Self.seamMeasurement(
                beforeProbe: beforeProbe, beforeExpected: beforeExpected,
                beforeRate: deckRate, beforeDuration: beforeDuration,
                afterProbe: afterProbe, afterExpected: afterExpected,
                afterRate: afterRate, afterDuration: 0.30,
                captureRate: captureRate, source: outgoingFile)
            await MainActor.run {
                self?.applySeamMeasurement(
                    measurement, head: true,
                    appliedCompensationMS: appliedCompensationMS)
            }
        }
    }

    /// Tail measurement (Coda's `tailWindows`, observation
    /// only): the segment solo before the tail window vs
    /// the incoming deck solo after it, both matched
    /// against the incoming file.
    private func measureSeamTail(segment: TransitionSegment,
                                 capture: SeamCapture?,
                                 segmentStartHostTime: UInt64?,
                                 incomingStartHostTime: UInt64?,
                                 incomingFile: URL?,
                                 incomingDeckRate: Double) {
        defer {
            if seamTailPendingCapture === capture {
                seamTailPendingCapture = nil
            }
            if let capture, seamCapture === capture {
                endSeamCapture()
            }
        }
        guard let capture, let segmentStartHostTime else {
            noteSeamUnmeasured(head: false, reason: "capture")
            return
        }
        guard let incomingFile else {
            noteSeamUnmeasured(head: false, reason: "stream")
            return
        }
        // Before: segment solo ending 150 ms before the
        // tail window opens.
        let beforeEndOffset = segment.handoffOutStart - 0.15
        let beforeDuration = min(0.30, beforeEndOffset - 0.01)
        guard beforeDuration >= SeamOffsetMeter.minimumWindow else {
            noteSeamUnmeasured(head: false, reason: "short")
            return
        }
        let beforeStartOffset = beforeEndOffset - beforeDuration
        let beforeStart = segmentStartHostTime
            + AVAudioTime.hostTime(forSeconds: beforeStartOffset)
        let beforeExpected = segment.incomingTime(at: beforeStartOffset)
        let beforeRate = TransitionSegment.sourceRate(
            in: segment.incoming, at: beforeStartOffset)
        guard beforeExpected > 1, beforeRate > 0,
              let beforeProbe = capture.window(
                lane: 1, fromHostTime: beforeStart, duration: beforeDuration)
        else {
            noteSeamUnmeasured(head: false, reason: "edge")
            return
        }
        // After: incoming deck solo from 200 ms past the
        // tail window's close.
        let tailHost = segmentStartHostTime
            + AVAudioTime.hostTime(forSeconds: segment.handoffOutStart)
        let afterStart = tailHost
            + AVAudioTime.hostTime(forSeconds: segment.handoffOut + 0.20)
        let deckStart = incomingStartHostTime ?? tailHost
        guard afterStart > deckStart else {
            noteSeamUnmeasured(head: false, reason: "capture")
            return
        }
        let afterExpected = segment.incomingResume
            + SeamCapture.seconds(afterStart - deckStart) * incomingDeckRate
        guard afterExpected > 1,
              let afterProbe = capture.window(
                lane: 2, fromHostTime: afterStart, duration: 0.30)
        else {
            noteSeamUnmeasured(head: false, reason: "edge")
            return
        }
        let captureRate = capture.laneRate(2)
        Task.detached(priority: .utility) { [weak self] in
            let measurement = Self.seamMeasurement(
                beforeProbe: beforeProbe, beforeExpected: beforeExpected,
                beforeRate: beforeRate, beforeDuration: beforeDuration,
                afterProbe: afterProbe, afterExpected: afterExpected,
                afterRate: incomingDeckRate, afterDuration: 0.30,
                captureRate: captureRate, source: incomingFile)
            await MainActor.run {
                self?.applySeamMeasurement(
                    measurement, head: false, appliedCompensationMS: 0)
            }
        }
    }

    /// Both windows against their source file; the offset
    /// is the difference of the two residuals (Coda's
    /// `SeamOffsetMeter.measure`, with the capture side
    /// in memory instead of a tap file).
    private nonisolated static func seamMeasurement(
        beforeProbe: [Float], beforeExpected: TimeInterval,
        beforeRate: Double, beforeDuration: TimeInterval,
        afterProbe: [Float], afterExpected: TimeInterval,
        afterRate: Double, afterDuration: TimeInterval,
        captureRate: Double, source: URL
    ) -> SeamOffsetMeasurement? {
        guard let first = seamWindowMatch(
                probe: beforeProbe, captureRate: captureRate, source: source,
                expectedSource: beforeExpected, sourceRate: beforeRate,
                duration: beforeDuration),
              let second = seamWindowMatch(
                probe: afterProbe, captureRate: captureRate, source: source,
                expectedSource: afterExpected, sourceRate: afterRate,
                duration: afterDuration)
        else { return nil }
        return SeamOffsetMeasurement(
            offsetMilliseconds: (second.offsetSeconds - first.offsetSeconds) * 1000,
            beforeCorrelation: first.correlation,
            afterCorrelation: second.correlation)
    }

    private nonisolated static func seamWindowMatch(
        probe: [Float], captureRate: Double, source: URL,
        expectedSource: TimeInterval, sourceRate: Double,
        duration: TimeInterval
    ) -> SeamAlignment.Match? {
        let radius = SeamOffsetMeter.searchRadius
        guard duration >= SeamOffsetMeter.minimumWindow,
              sourceRate > 0, captureRate > 0,
              let sourceFile = try? AVAudioFile(forReading: source) else { return nil }
        let sourceFileRate = sourceFile.processingFormat.sampleRate
        guard sourceFileRate > 0 else { return nil }
        let referenceStart = expectedSource - radius * sourceRate
        let referenceSpan = duration * sourceRate + 2 * radius * sourceRate
        guard referenceStart >= 0,
              let referenceRaw = SeamOffsetMeter.mono(
                of: sourceFile, from: referenceStart,
                duration: referenceSpan + 2 / sourceFileRate)
        else { return nil }
        let referenceRate = captureRate / sourceRate
        let reference = SeamAlignment.preEmphasised(
            SeamAlignment.resampled(referenceRaw, from: sourceFileRate, to: referenceRate))
        let probeEmphasised = SeamAlignment.preEmphasised(probe)
        let actualStart = (referenceStart * sourceFileRate).rounded() / sourceFileRate
        let expectedIndex = Int(((expectedSource - actualStart) * referenceRate).rounded())
        return SeamAlignment.match(
            probe: probeEmphasised, reference: reference,
            expectedIndex: expectedIndex,
            radiusSamples: Int((radius * captureRate).rounded()),
            sampleRate: captureRate)
    }

    private func applySeamMeasurement(_ measurement: SeamOffsetMeasurement?,
                                      head: Bool,
                                      appliedCompensationMS: Double) {
        guard let measurement else {
            noteSeamUnmeasured(head: head, reason: "nomatch")
            return
        }
        if head {
            if measurement.isTrusted {
                let implied = appliedCompensationMS + measurement.offsetMilliseconds
                let calibration = SeamLatencyStore.shared.foldHead(
                    impliedMilliseconds: implied)
                SeamLatencyStore.shared.noteHead("measured \(measurement.summary)")
                DiagnosticLogStore.shared.append(
                    level: .info, category: "自动过渡",
                    message: "seam 延迟学习",
                    detail: String(
                        format: "头部测量 %@，补偿更新为 %.1fms（第 %d 次学习）",
                        measurement.summary, calibration.headMilliseconds,
                        calibration.headCount))
            } else {
                SeamLatencyStore.shared.noteHead("untrusted \(measurement.summary)")
                DiagnosticLogStore.shared.append(
                    level: .info, category: "自动过渡",
                    message: "seam 延迟未学习",
                    detail: String(
                        format: "头部测量置信度不足（%@），保留当前补偿 %.1fms",
                        measurement.summary,
                        SeamLatencyStore.shared.current.calibration.headMilliseconds))
            }
        } else {
            if measurement.isTrusted {
                SeamLatencyStore.shared.foldTail(
                    impliedMilliseconds: measurement.offsetMilliseconds)
                SeamLatencyStore.shared.noteTail("measured \(measurement.summary)")
            } else {
                SeamLatencyStore.shared.noteTail("untrusted \(measurement.summary)")
            }
            DiagnosticLogStore.shared.append(
                level: .info, category: "自动过渡",
                message: "seam 尾部测量（仅观察）",
                detail: measurement.summary
                    + (measurement.isTrusted ? "" : "，置信度不足未记入"))
        }
    }

    /// Outgoing deck media position on the render clock, or nil
    /// before the deck's timeline is anchored. Mirrors the math
    /// in `scheduleSecondary`. Nonisolated for the ramp queue:
    /// it reads only the render clock and the anchor captured
    /// when the automation was armed (the anchor cannot move
    /// while a seam is armed — a seek cancels the seam).
    private nonisolated static func deckMediaTime(context: AutoMixDriverContext) -> TimeInterval? {
        guard let renderTime = context.outgoingNode.lastRenderTime,
              let playerTime = context.outgoingNode.playerTime(forNodeTime: renderTime),
              playerTime.sampleTime >= 0,
              context.sampleRate > 0 else { return nil }
        return context.outgoingAnchor + Double(playerTime.sampleTime) / context.sampleRate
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
            // Baseline only when never captured: refreshing
            // it on a same-rate load would mask a route
            // change the pending-rebuild re-evaluation is
            // supposed to catch.
            if graphOutputSampleRate == 0 { captureGraphOutputFormat() }
            return
        }
        if engine.isRunning { engine.stop() }
        for deck in decks { deck.node.stop() }
        if graphConfigured {
            for deck in decks {
                engine.disconnectNodeOutput(deck.node)
                engine.disconnectNodeOutput(deck.eq)
                engine.disconnectNodeOutput(deck.timePitch)
                engine.disconnectNodeOutput(deck.automixEQ)
                engine.disconnectNodeOutput(deck.delay)
                engine.disconnectNodeOutput(deck.mixer)
            }
            engine.disconnectNodeOutput(segmentNode)
            engine.disconnectNodeOutput(segmentMixer)
            engine.disconnectNodeOutput(engine.mainMixerNode)
            engine.disconnectNodeOutput(masterLimiter)
            engine.disconnectNodeOutput(masterMixer)
        } else {
            for deck in decks {
                engine.attach(deck.node)
                engine.attach(deck.eq)
                engine.attach(deck.timePitch)
                engine.attach(deck.automixEQ)
                engine.attach(deck.delay)
                engine.attach(deck.mixer)
            }
            engine.attach(segmentNode)
            engine.attach(segmentMixer)
            engine.attach(masterLimiter)
            engine.attach(masterMixer)
        }
        for (index, deck) in decks.enumerated() {
            engine.connect(deck.node, to: deck.eq, format: format)
            engine.connect(deck.eq, to: deck.timePitch, format: format)
            engine.connect(deck.timePitch, to: deck.automixEQ, format: format)
            engine.connect(deck.automixEQ, to: deck.delay, format: format)
            engine.connect(deck.delay, to: deck.mixer, format: format)
            engine.connect(deck.mixer, to: engine.mainMixerNode,
                           fromBus: 0, toBus: index, format: format)
        }
        // Segment splice chain (bus 2): the buffer is rendered at
        // DeckChain.format; the segment mixer converts into the
        // graph rate on its way to the main mixer.
        engine.connect(segmentNode, to: segmentMixer, format: DeckChain.format)
        engine.connect(segmentMixer, to: engine.mainMixerNode,
                       fromBus: 0, toBus: 2, format: DeckChain.format)
        segmentMixer.outputVolume = 0
        // Master chain: the limiter sees the deck sum at
        // unity; the fade gain and the ceiling's −1 dB
        // half sit behind it on masterMixer. Connected
        // with nil formats so the sum keeps rendering at
        // the output device's format, as before.
        engine.connect(engine.mainMixerNode, to: masterLimiter, format: nil)
        engine.connect(masterLimiter, to: masterMixer, format: nil)
        engine.connect(masterMixer, to: engine.outputNode, format: nil)
        applyMasterVolume()
        setMasterMakeupDB(masterMakeupDB)
        graphConfigured = true
        graphSampleRate = sampleRate
        engine.prepare()
        try engine.start()
        captureGraphOutputFormat()
        let readback = DeckChain.masterLimiterReadback(masterLimiter)
        DiagnosticLogStore.shared.append(
            level: .info, category: "播放链",
            message: "母带限幅已接入",
            detail: String(
                format: "峰值上限 %.0f dBFS，attack %.1fms，decay %.0fms，PreGain %+.1f dB（含响度余量补回 %+.1f dB），限幅延迟 %.2fms",
                DeckChain.masterCeilingDBFS,
                readback.attack * 1000, readback.decay * 1000,
                readback.preGain, masterMakeupDB,
                masterLimiter.auAudioUnit.latency * 1000))
    }

    /// Records the hardware output format the graph was
    /// just connected against, as the baseline for
    /// `graphNeedsRebuild`'s route check.
    private func captureGraphOutputFormat() {
        let format = engine.outputNode.outputFormat(forBus: 0)
        graphOutputSampleRate = format.sampleRate
        graphOutputChannelCount = format.channelCount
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
        deck.eq.bypass = !equalizer.isEnabled || equalizer.isFlat
        deck.eq.globalGain = Float(equalizer.preampGain)
        for (index, band) in deck.eq.bands.enumerated() where index < equalizer.bandGains.count {
            band.gain = Float(equalizer.bandGains[index])
        }
    }

    private func applyDeckRate(_ deck: Deck) {
        // AVAudioUnitTimePitch rate range is 1/32…32; PlayerService
        // already clamps the user rate to 0.5…2.0. Bypass at unity
        // avoids its latency, except while a transition keeps the
        // node warm so the bypass step never lands mid-overlap.
        let rate = deck.userRate * deck.tempoFactor
        deck.timePitch.rate = rate
        // Coda's exact-unity bypass rule: engaged the instant the
        // product leaves 1, bypassed the instant it returns — the
        // fast-path desync fix (see DeckChain.syncBypass).
        deck.timePitch.bypass = DeckChain.shouldBypassTimePitch(rate: rate, pitch: deck.timePitch.pitch)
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
        // Single-flight: bursts of route/configuration
        // notifications collapse into one rebuild; a
        // request during the flight is remembered and
        // re-evaluated when it lands.
        guard rebuildGate.request(now: EngineTraceRing.now(),
                                  engineRunning: engine.isRunning) else {
            DiagnosticLogStore.shared.append(
                level: .info, category: "播放链",
                message: "引擎重建请求已合并",
                detail: "原因：\(reason)；已有重建在途或处于自触发抑制窗内，已记为待复查")
            // Refused inside the suppression window with
            // no flight in progress: nothing would ever
            // re-evaluate the pending request, so schedule
            // the re-evaluation for when the window
            // passes. (Refused during a flight is
            // re-evaluated by `finishRebuildGate`.)
            if rebuildGate.pending, !rebuildGate.inFlight {
                schedulePendingRebuildReevaluation()
            }
            return
        }
        pendingRebuildTask?.cancel()
        pendingRebuildTask = nil
        engineTrace.record(.alarm, .output, .graphRebuild, 0, 0, 0)
        // A graph rebuild flushes both decks' scheduled buffers;
        // any in-flight transition is void. Only a loaded
        // secondary deck reports the failure — an idle deck
        // must not poison the caller's preparation state.
        cancelAutoMixAutomation()
        stopSegment()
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
            finishRebuildGate()
            fail(deck, generation, "引擎重建失败（\(reason)）：\(error.localizedDescription)")
            return
        }
        installSpectrumTap()
        applyDeckRate(deck)
        applyMasterVolume()
        deck.anchor = position
        deck.timelineAnchored = false
        // The pump start may run the fresh-asset retry;
        // resume bookkeeping lands when it does.
        Task { [weak self] in
            guard let self, generation == deck.generation else {
                self?.finishRebuildGate()
                return
            }
            guard await self.startPump(deck, generation: generation,
                                       startAt: position) else {
                self.finishRebuildGate()
                return
            }
            guard generation == deck.generation else {
                self.finishRebuildGate()
                return
            }
            deck.isPlaying = wasPlaying
            if wasPlaying { deck.node.play() }
            DiagnosticLogStore.shared.append(
                level: .info, category: "播放链",
                message: "引擎链已恢复：《\(deck.logLabel)》",
                detail: String(format: "原因：%@，恢复位置 %.1f 秒，%@播放", reason, position, wasPlaying ? "继续" : "保持暂停"))
            self.finishRebuildGate()
        }
    }

    /// The rebuild flight landed: a request that arrived
    /// during it is re-evaluated against the graph's
    /// current validity — it rebuilds again only if the
    /// graph no longer matches the engine's reality
    /// (stopped, or the sample rate / route moved).
    private func finishRebuildGate() {
        guard rebuildGate.finish() else { return }
        reevaluatePendingRebuild()
    }

    /// Re-evaluates a consumed pending rebuild request:
    /// rebuilds only when the graph is actually stale.
    /// The echo of our own rebuild finds a valid graph
    /// and ends here; a route/rate change that arrived
    /// during the flight or inside the suppression
    /// window gets its rebuild now. A rebuild refused
    /// again by the window re-enters through
    /// `schedulePendingRebuildReevaluation`, so this
    /// converges instead of looping.
    private func reevaluatePendingRebuild() {
        guard graphNeedsRebuild() else { return }
        rebuildGraphAndResume(reason: "重建排队重试")
    }

    /// Schedules the post-suppression-window
    /// re-evaluation of a pending rebuild request.
    private func schedulePendingRebuildReevaluation() {
        guard pendingRebuildTask == nil else { return }
        let delay = rebuildGate.suppressionRemaining(now: EngineTraceRing.now()) + 0.05
        pendingRebuildTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.pendingRebuildTask = nil
            guard self.rebuildGate.consumePendingForReevaluation() else { return }
            self.reevaluatePendingRebuild()
        }
    }

    /// Whether the configured graph still matches the
    /// engine's reality: engine running, internal
    /// format consistent with the configured rate, the
    /// primary source's graph rate unchanged, and the
    /// hardware output format (rate/channels) still the
    /// one captured at connect time. The output check
    /// compares against the captured baseline, never
    /// the graph rate — the master chain legitimately
    /// resamples between the two.
    private func graphNeedsRebuild() -> Bool {
        guard primary.hasLoaded, graphConfigured else { return false }
        if !engine.isRunning { return true }
        guard let format = processingFormat, format.sampleRate > 0,
              format.sampleRate == graphSampleRate else { return true }
        if primary.sourceRate > 0 {
            let desiredRate = min(max(primary.sourceRate, 8_000), 48_000)
            if desiredRate != graphSampleRate { return true }
        }
        let output = engine.outputNode.outputFormat(forBus: 0)
        if output.sampleRate > 0, graphOutputSampleRate > 0,
           output.sampleRate != graphOutputSampleRate { return true }
        if output.channelCount > 0, graphOutputChannelCount > 0,
           output.channelCount != graphOutputChannelCount { return true }
        return false
    }

    // MARK: - Pump plumbing (main-actor side)

    private func stopDeck(_ deck: Deck) {
        deck.generation += 1
        let generation = deck.generation
        deck.url = nil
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

    /// Diagnosable reader-failure text: the stage that
    /// failed plus the reader's status and error, so a
    /// field log says *why* the decoder died instead of
    /// only that it did.
    private static func readerFailureDetail(_ reader: AVAssetReader?,
                                            stage: String) -> String {
        guard let reader else { return "\(stage)：无 reader" }
        let statusText: String
        switch reader.status {
        case .unknown: statusText = "unknown"
        case .reading: statusText = "reading"
        case .completed: statusText = "completed"
        case .failed: statusText = "failed"
        case .cancelled: statusText = "cancelled"
        @unknown default: statusText = "status(\(reader.status.rawValue))"
        }
        return "\(stage)：status=\(statusText)，error=\(reader.error?.localizedDescription ?? "无")"
    }

    private func makeReader(asset: AVURLAsset, track: AVAssetTrack,
                            startAt: TimeInterval, channels: Int,
                            sampleRate: Double,
                            startReading: Bool = true) -> (bundle: ReaderBundle?, detail: String) {
        // The output settings deliberately do NOT pin
        // AVSampleRateKey / AVNumberOfChannelsKey: the
        // reader then emits the source's native rate and
        // channel count as float32 PCM, and the pump's
        // converter aligns it to the deck format. Pinning
        // the format description's rate/channels made
        // canAdd the arbiter of whether those numbers
        // were exact — for FLAC (and any source whose
        // ASBD rounds or omits a field) a rejected pin
        // killed the whole decode for a conversion the
        // pump already performs.
        let formatContext = "源 \(Int(sampleRate))Hz/\(channels)ch，startAt \(String(format: "%.1f", startAt))s"
        do {
            let reader = try AVAssetReader(asset: asset)
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: true,
            ]
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else {
                return (nil, Self.readerFailureDetail(reader, stage: "reader canAdd 拒绝输出")
                    + "（\(formatContext)）")
            }
            reader.add(output)
            reader.timeRange = CMTimeRange(
                start: CMTime(seconds: max(startAt, 0), preferredTimescale: 600),
                duration: .positiveInfinity)
            // A prepared reader waits unstarted until the handoff:
            // starting it at prepare time would hold an idle network
            // connection for the rest of the current track, which
            // some servers drop before the switch.
            if startReading {
                guard reader.startReading() else {
                    return (nil, Self.readerFailureDetail(reader, stage: "startReading 失败")
                        + "（\(formatContext)）")
                }
            }
            return (ReaderBundle(reader: reader, output: output), "")
        } catch {
            return (nil, "AVAssetReader 初始化失败：\(error.localizedDescription)（\(formatContext)）")
        }
    }

    /// Builds a reader for `deck`, retrying once from a
    /// fresh `AVURLAsset` when the first attempt fails
    /// (build144): a prepared bundle whose `startReading`
    /// refuses marks its whole asset bad — the retry
    /// never re-readers the same asset, it reloads
    /// tracks and format descriptions from a new asset
    /// on the deck's URL and rebuilds the reader there.
    /// Only a second failure is reported, with both
    /// attempts' details.
    private func makeReaderWithRetry(_ deck: Deck, startAt: TimeInterval,
                                     preparedBundle: ReaderBundle?) async -> (bundle: ReaderBundle?, detail: String) {
        if let prepared = preparedBundle {
            if prepared.reader.status == .reading {
                return (prepared, "")
            }
            if prepared.reader.status == .unknown,
               prepared.reader.startReading() {
                return (prepared, "")
            }
            let detail = Self.readerFailureDetail(
                prepared.reader, stage: "预备 reader startReading 失败")
            prepared.reader.cancelReading()
            let fresh = await freshAssetReader(deck, startAt: startAt, firstDetail: detail)
            if fresh.bundle != nil || startAt <= 0 { return fresh }
            return await seekFallbackReader(deck, startAt: startAt, detail: fresh.detail)
        }
        var firstDetail = "deck 无资产"
        if let asset = deck.asset, let track = deck.track {
            let attempt = makeReader(asset: asset, track: track, startAt: startAt,
                                     channels: deck.sourceChannels,
                                     sampleRate: deck.sourceRate)
            if let bundle = attempt.bundle { return (bundle, "") }
            firstDetail = attempt.detail
        }
        let fresh = await freshAssetReader(deck, startAt: startAt, firstDetail: firstDetail)
        if fresh.bundle != nil || startAt <= 0 { return fresh }
        return await seekFallbackReader(deck, startAt: startAt, detail: fresh.detail)
    }

    /// Seek fallback: a reader asked to start mid-file
    /// can refuse on sources whose seek support is thin
    /// (FLAC without a seek table is the field case).
    /// Read from zero instead and let the pump's PTS
    /// trim discard up to the target — frame zero is
    /// still the seek target.
    private func seekFallbackReader(_ deck: Deck, startAt: TimeInterval,
                                    detail: String) async -> (bundle: ReaderBundle?, detail: String) {
        let fromZero = await freshAssetReader(
            deck, startAt: 0,
            firstDetail: "\(detail)；改从 0 秒读取由泵按 PTS 裁剪")
        if fromZero.bundle != nil {
            DiagnosticLogStore.shared.append(
                level: .info, category: "播放链",
                message: "解码器 seek 回退成功：《\(deck.logLabel)》",
                detail: "中途起读失败（\(detail)），已改从 0 秒读取，泵按 PTS 裁剪到目标位置。")
        }
        return fromZero
    }

    private func freshAssetReader(_ deck: Deck, startAt: TimeInterval,
                                  firstDetail: String) async -> (bundle: ReaderBundle?, detail: String) {
        guard let url = deck.url else {
            return (nil, "\(firstDetail)；无 URL 可新建资产重试")
        }
        let generation = deck.generation
        let asset = AVURLAsset(url: url)
        do {
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard generation == deck.generation else {
                return (nil, "已被新加载取代")
            }
            guard let track = tracks.first else {
                return (nil, "\(firstDetail)；新建资产重试：无音频轨道")
            }
            let descriptions = try await track.load(.formatDescriptions)
            guard generation == deck.generation else {
                return (nil, "已被新加载取代")
            }
            guard let description = descriptions.first,
                  let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                  basic.mSampleRate > 0 else {
                let probe = descriptions.first.flatMap {
                    CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee
                }
                return (nil, "\(firstDetail)；新建资产重试：无法读取音频格式（descriptions \(descriptions.count) 条，ASBD 采样率 \(probe.map { Int($0.mSampleRate) } ?? -1)，声道 \(probe.map { Int($0.mChannelsPerFrame) } ?? -1)）")
            }
            let assetDuration = try? await asset.load(.duration).seconds
            guard generation == deck.generation else {
                return (nil, "已被新加载取代")
            }
            deck.asset = asset
            deck.track = track
            deck.sourceRate = basic.mSampleRate
            deck.sourceChannels = max(Int(basic.mChannelsPerFrame), 1)
            if let assetDuration, assetDuration.isFinite {
                deck.duration = max(assetDuration, 0)
            }
            // Same URL, same format in practice; if the
            // fresh asset somehow reports another rate,
            // move the graph before pumping into it.
            if deck === primary {
                let graphRate = min(max(deck.sourceRate, 8_000), 48_000)
                if graphRate != graphSampleRate {
                    do {
                        try configureGraph(sampleRate: graphRate)
                    } catch {
                        return (nil, "\(firstDetail)；新建资产重试：图重配失败：\(error.localizedDescription)")
                    }
                }
            }
            let attempt = makeReader(asset: asset, track: track, startAt: startAt,
                                     channels: deck.sourceChannels,
                                     sampleRate: deck.sourceRate)
            if let bundle = attempt.bundle {
                DiagnosticLogStore.shared.append(
                    level: .info, category: "播放链",
                    message: "解码器新建资产重试成功：《\(deck.logLabel)》",
                    detail: "首试失败：\(firstDetail)\n已丢弃旧资产，用同一 URL 新建 AVURLAsset 重载轨道与格式后重试成功。")
                return (bundle, "")
            }
            return (nil, "\(firstDetail)；新建资产重试仍失败：\(attempt.detail)")
        } catch {
            return (nil, "\(firstDetail)；新建资产重试加载失败：\(error.localizedDescription)")
        }
    }

    @discardableResult
    private func startPump(_ deck: Deck, generation: Int, startAt: TimeInterval,
                           preparedBundle: ReaderBundle? = nil) async -> Bool {
        let attempt = await makeReaderWithRetry(deck, startAt: startAt,
                                                preparedBundle: preparedBundle)
        guard generation == deck.generation else { return false }
        guard let bundle = attempt.bundle else {
            fail(deck, generation, "无法创建解码器：\(attempt.detail)")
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
/// Automation driver state touched only on the serial ramp
/// queue. File scope (like PumpContext) so the timer's handler
/// never touches MainActor-isolated deck state directly: it
/// computes poses from the outgoing playhead and hops to the
/// main actor to apply them.
private final class AutoMixDriverContext: @unchecked Sendable {
    let planned: PlannedTransition
    let segment: TransitionSegment?
    let outgoingHomeGain: Float
    let incomingHomeGain: Float
    let fadeCurve: AutoMixSettingsStore.FadeCurve
    let sampleRate: Double
    /// Render-clock inputs captured on the main actor at arm
    /// time, so the ramp queue never reads deck state.
    let outgoingNode: AVAudioPlayerNode
    let outgoingAnchor: TimeInterval
    /// User playback rate, captured at arm time and updated
    /// on the ramp queue when `setRate` lands mid-overlap.
    var outgoingUserRate: Float
    let geometry: TransitionAutomation.Geometry
    let tempoRamp: TransitionAutomation.TempoRamp?
    /// Outgoing media time where the overlap begins (the plan's
    /// out point; the incoming deck is scheduled to start there).
    let entryMediaTime: TimeInterval
    /// The incoming deck's bent rate during the overlap.
    let incomingBentRate: Float
    /// The outgoing deck's bent rate during the overlap.
    let outgoingBentRate: Float
    var midpointFired = false
    /// Completion fired (ramp queue only): the timer
    /// cancel lands on the main actor, so extra ticks
    /// must not re-fire onComplete meanwhile.
    var completedFired = false
    /// Set on the ramp queue by cancelAutoMixAutomation
    /// so an in-flight splice step cannot start the
    /// segment after cancellation.
    var cancelled = false
    /// Segment player node captured at arm time so the
    /// splice can schedule on the ramp queue.
    var segmentNode: AVAudioPlayerNode?
    /// Wall-clock accumulation for frame elapsed (ramp queue
    /// only): last source position seen, wall seconds since
    /// the entry, and the outgoing bend last applied.
    var lastMediaTime: TimeInterval?
    var wallElapsed: TimeInterval = 0
    var lastOutgoingRate: Float = 1
    var segmentStarted = false
    /// Wall-clock segment progress (ramp queue only):
    /// seconds into the segment buffer, negative until its
    /// host-scheduled start, plus the last source position
    /// the accumulation consumed.
    var segmentWallOffset: TimeInterval = 0
    /// Last render host time the segment accumulation
    /// consumed (ramp queue only).
    var segmentLastHostTime: UInt64?
    /// Seam latency measurement inputs (ramp queue
    /// writes, main actor reads at the trigger hops):
    /// the three-lane capture, the source files the
    /// segment was rendered from, and the host times the
    /// windows are anchored to.
    var seamCapture: SeamCapture?
    var seamOutgoingFileURL: URL?
    var seamIncomingFileURL: URL?
    /// Manual head-latency pin captured at arm time
    /// (debug override); nil = the learned estimate.
    var headLatencyPinMS: Double?
    /// Last driver tick's host time, for the render-
    /// underrun sentinel (ramp queue only).
    var lastTickHostTime: UInt64?
    var segmentStartHostTime: UInt64?
    var deckSpliceHostTime: UInt64?
    var incomingStartHostTime: UInt64?
    var appliedCompensationMS: Double = 0
    var headMeasured = false
    var tailMeasured = false

    init(planned: PlannedTransition, segment: TransitionSegment?,
         outgoingHomeGain: Float, incomingHomeGain: Float,
         fadeCurve: AutoMixSettingsStore.FadeCurve, sampleRate: Double,
         outgoingNode: AVAudioPlayerNode, outgoingAnchor: TimeInterval,
         outgoingUserRate: Float) {
        self.planned = planned
        self.segment = segment
        self.outgoingHomeGain = outgoingHomeGain
        self.incomingHomeGain = incomingHomeGain
        self.fadeCurve = fadeCurve
        self.sampleRate = sampleRate
        self.outgoingNode = outgoingNode
        self.outgoingAnchor = outgoingAnchor
        self.outgoingUserRate = outgoingUserRate
        geometry = TransitionAutomation.Geometry(plan: planned.plan)
        tempoRamp = TransitionAutomation.tempoRamp(for: planned.plan)
        switch planned.plan {
        case .beatMatched(let p):
            entryMediaTime = p.outPoint
            incomingBentRate = p.incomingRate
            outgoingBentRate = p.outgoingRate
        case .crossfade(_, let outPoint, _):
            entryMediaTime = outPoint
            incomingBentRate = 1
            outgoingBentRate = 1
        case .gapless:
            entryMediaTime = 0
            incomingBentRate = 1
            outgoingBentRate = 1
        }
    }
}

/// In-memory equivalent of Coda's output-tap capture
/// files for the seam latency measurement: three mono
/// lanes (0 = outgoing deck, 1 = segment, 2 = incoming
/// deck) tapped at each source's mixer, timestamped by
/// the render host time of their first buffer. Coda
/// taps the single output and separates the sides by
/// time; Cyanic taps each source, which keeps the same
/// differential measurement (each window is still
/// matched against its source file, and the offset is
/// the difference of the two residuals) without a file
/// round-trip or a fight over the main mixer's tap.
/// Tap callbacks run on the render thread; the lock is
/// held only for the append.
private final class SeamCapture: @unchecked Sendable {
    struct Lane {
        var samples: [Float] = []
        var firstHostTime: UInt64?
        var rate: Double = 0
    }

    private let lock = NSLock()
    private var lanes: [Int: Lane] = [:]

    func append(lane: Int, buffer: AVAudioPCMBuffer, when: AVAudioTime) {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard channels > 0 else { return }
        var mono = [Float](repeating: 0, count: frames)
        for channel in 0..<channels {
            let source = data[channel]
            for index in 0..<frames { mono[index] += source[index] }
        }
        if channels > 1 {
            let scale = 1 / Float(channels)
            for index in 0..<frames { mono[index] *= scale }
        }
        lock.lock()
        defer { lock.unlock() }
        var state = lanes[lane] ?? Lane()
        if state.firstHostTime == nil {
            state.firstHostTime = when.hostTime
            state.rate = buffer.format.sampleRate
        }
        state.samples.append(contentsOf: mono)
        // Six seconds is more than any seam window needs;
        // older audio drops off the front and the origin
        // advances with it.
        let maxFrames = Int(state.rate * 6)
        if maxFrames > 0, state.samples.count > maxFrames {
            let drop = state.samples.count - maxFrames
            state.samples.removeFirst(drop)
            if let first = state.firstHostTime {
                state.firstHostTime = first
                    + AVAudioTime.hostTime(forSeconds: Double(drop) / state.rate)
            }
        }
        lanes[lane] = state
    }

    func laneOrigin(_ lane: Int) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return lanes[lane]?.firstHostTime
    }

    func laneRate(_ lane: Int) -> Double {
        lock.lock()
        defer { lock.unlock() }
        return lanes[lane]?.rate ?? 0
    }

    /// Mono samples starting at a host time, or nil when
    /// the lane does not cover the whole window yet.
    func window(lane: Int, fromHostTime: UInt64, duration: TimeInterval) -> [Float]? {
        lock.lock()
        defer { lock.unlock() }
        guard let state = lanes[lane], let first = state.firstHostTime,
              state.rate > 0, fromHostTime >= first else { return nil }
        let start = Int((Self.seconds(fromHostTime - first) * state.rate).rounded())
        let count = Int((duration * state.rate).rounded())
        guard start >= 0, count > 0, start + count <= state.samples.count else { return nil }
        return Array(state.samples[start..<(start + count)])
    }

    static func seconds(_ hostDelta: UInt64) -> TimeInterval {
        Double(hostDelta) / Double(AVAudioTime.hostTime(forSeconds: 1))
    }

    /// RMS/peak over the lane's retained samples (the
    /// last six seconds), for the seam level line. Nil
    /// when the lane captured nothing.
    func laneLevels(_ lane: Int) -> (rms: Double, peak: Double)? {
        lock.lock()
        defer { lock.unlock() }
        guard let state = lanes[lane], !state.samples.isEmpty else { return nil }
        return EngineTrace.levels(of: state.samples)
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
        var formatChangedBuffer: AVAudioPCMBuffer?
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if let queued = context.queuedSource {
                context.queuedSource = nil
                inputStatus.pointee = .haveData
                return queued
            }
            switch pullSource(context: context) {
            case .buffer(let buffer):
                // A source whose format changes mid-stream
                // (spliced LX encodes, a re-resolved link
                // landing on another encode) must rebuild
                // the converter, not feed it buffers in a
                // format it was not built for.
                if buffer.format != converter.inputFormat {
                    formatChangedBuffer = buffer
                    inputStatus.pointee = .noDataNow
                    return nil
                }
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

        if let changed = formatChangedBuffer {
            guard let rebuilt = AVAudioConverter(from: changed.format, to: format) else {
                failPump(context: context, generation: generation,
                         reason: "不支持的音频格式转换")
                return false
            }
            context.converter = rebuilt
            context.queuedSource = changed
            return true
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
