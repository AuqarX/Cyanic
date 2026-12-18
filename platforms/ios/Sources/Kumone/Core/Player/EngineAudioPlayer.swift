#if os(iOS)
import AVFoundation
import Foundation
import Observation

/// AVAudioEngine decode-and-play chain used whenever realtime processing
/// (ten-band EQ, channel balance, vocal separation) is active.
///
/// The AVPlayer + MTAudioProcessingTap chain cannot carry lossless,
/// hi-res or multichannel streams, which used to cap those tracks to
/// 320k while processing was on. This chain decodes the resolved stream
/// itself (`AVAssetReader` → `AVAudioConverter` → `AVAudioPlayerNode`),
/// so processing applies at whatever quality the source served:
///
///     playerNode → AVAudioUnitEQ → AVAudioUnitTimePitch → mainMixer → out
///
/// Vocal separation and balance gains run as buffer-level DSP before
/// scheduling (see `MoumusicEqualizer.applyEngineDSP`); the EQ itself is
/// the `AVAudioUnitEQ` node, kept in sync with `MoumusicEqualizer` via
/// observation tracking. The spectrum meter taps the main mixer.
///
/// Concurrency: the class is main-actor isolated for graph/state work;
/// the decode pump runs on a serial queue and owns `PumpContext`
/// exclusively (every field is touched only on that queue). Schedule
/// completions hop back to the pump queue; events hop to the main actor.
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
        /// First buffer of a load/seek was scheduled (audio is
        /// imminent). The anchor is the media time of frame zero after
        /// first-sample trimming (the requested start, or the first
        /// sample's timestamp when the stream begins later).
        case firstAudio(anchor: TimeInterval)
    }

    var onEvent: ((Event) -> Void)?

    /// Only the main engine player feeds the spectrum analyzer.
    /// Crossfade tail players must not: their tap feed would replace
    /// the analyzer's store and the bars would meter the outgoing
    /// track (and stay frozen after the fade, since the main feed
    /// writes to the superseded store).
    var feedsSpectrum = true
    private var spectrumTapInstalled = false
    private var spectrumStateObserver: NSObjectProtocol?

    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let eqNode = AVAudioUnitEQ(numberOfBands: MoumusicEqualizer.bandFrequencies.count)
    private let timePitchNode = AVAudioUnitTimePitch()
    private let pumpQueue = DispatchQueue(label: "kumone.engine-audio-pump", qos: .userInitiated)
    private let context = PumpContext()

    private var graphConfigured = false
    private var graphSampleRate: Double = 0
    private var processingFormat: AVAudioFormat?
    private var configurationObserver: NSObjectProtocol?

    private(set) var isPlaying = false
    private(set) var hasLoadedTrack = false
    private(set) var duration: TimeInterval = 0
    /// Fade gain applied at the mixer (1 = unity; the system owns the
    /// actual output volume on iOS, exactly like the AVPlayer path).
    private(set) var gain: Float = 1

    private var asset: AVURLAsset?
    private var audioTrack: AVAssetTrack?
    private var sourceSampleRate: Double = 0
    private var sourceChannels: Int = 0
    private var activeReader: AVAssetReader?

    /// Next track's asset metadata and pre-created reader, prepared
    /// during the current track's last seconds so the handoff switch
    /// only reconfigures the graph and starts the pump. The reader
    /// is already reading (network warm); it is independent of the
    /// playing pump and never touches the graph, so preparing can
    /// not disturb the audible track.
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
    private var loadGeneration = 0
    /// Media time at the current pump generation's frame zero.
    private var positionAnchor: TimeInterval = 0
    /// True once the player timeline belongs to the current generation
    /// (set on first scheduled audio); before that `currentTime` reports
    /// the anchor so a stale pre-seek timeline is never read.
    private var timelineAnchored = false
    private var currentRate: Float = 1
    private var logLabel = ""

    init() {
        context.queue = pumpQueue
        context.node = playerNode
        // Band shape is static; gains/globalGain/bypass sync live.
        // AVAudioUnitEQ bands default to bypassed — turn them on here.
        // Bandwidth 1.4 octaves matches the tap path's Q=1 peaking
        // biquads (1/Q = 2·sinh(ln2/2 · BW) → BW ≈ 1.39 for Q = 1).
        for (index, band) in eqNode.bands.enumerated() {
            band.filterType = .parametric
            band.frequency = Float(MoumusicEqualizer.bandFrequencies[index])
            band.bandwidth = 1.4
            band.gain = 0
            band.bypass = false
        }
        timePitchNode.pitch = 0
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

    /// Media position of the audible output: pump anchor plus the player
    /// timeline. `playerTime(forNodeTime:)` counts source frames, so the
    /// downstream time-pitch node does not skew it.
    var currentTime: TimeInterval {
        guard timelineAnchored,
              let nodeTime = playerNode.lastRenderTime,
              let playerTime = playerNode.playerTime(forNodeTime: nodeTime),
              playerTime.sampleTime >= 0,
              let rate = processingFormat?.sampleRate, rate > 0 else {
            return positionAnchor
        }
        return positionAnchor + Double(playerTime.sampleTime) / rate
    }

    // MARK: - Load / transport

    /// Loads `url` and starts the decode pump at `startAt`. Failures are
    /// reported through `onEvent(.failed)`; this method itself only
    /// returns once the first audio is scheduled (or the load failed).
    /// Prepares `url` for a handoff switch: loads the asset metadata
    /// and pre-creates a reader that starts downloading immediately.
    /// Failures are silent — `load` redoes the work and reports
    /// through the normal failure path.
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
                detail: "元数据已加载，解码器已预创建，曲末切换只剩图重构与起泵。")
        } catch {
            // Silent: load() retries fully and surfaces real failures.
        }
    }

    func discardPrepared() {
        prepareGeneration += 1
        preparedSource?.readerBundle?.reader.cancelReading()
        preparedSource = nil
    }

    func load(url: URL, logLabel: String, startAt: TimeInterval,
              rate: Float, autoplay: Bool) async {
        stopInternal()
        loadGeneration += 1
        let generation = loadGeneration
        self.logLabel = logLabel
        currentRate = rate
        emit(.buffering(true))

        // Handoff fast path: this URL was prepared during the
        // previous track's last seconds. Reuse its metadata and
        // (for a from-zero start) its already-reading decoder.
        if let prepared = preparedSource {
            preparedSource = nil
            if prepared.url == url {
                do {
                    asset = prepared.asset
                    audioTrack = prepared.track
                    duration = prepared.duration
                    sourceSampleRate = prepared.sampleRate
                    sourceChannels = prepared.channels
                    let graphRate = min(max(sourceSampleRate, 8_000), 48_000)
                    try configureGraph(sampleRate: graphRate)
                    guard generation == loadGeneration else { return }
                    installSpectrumTap()
                    applyRate()
                    engine.mainMixerNode.outputVolume = gain
                    logLoad(formatID: prepared.formatID, graphRate: graphRate)
                    hasLoadedTrack = true
                    positionAnchor = startAt
                    timelineAnchored = false
                    isPlaying = autoplay
                    let bundle = startAt == 0 ? prepared.readerBundle : nil
                    if bundle == nil { prepared.readerBundle?.reader.cancelReading() }
                    guard startPump(generation: generation, startAt: startAt,
                                    preparedBundle: bundle) else { return }
                    return
                } catch {
                    fail(generation, error.localizedDescription)
                    return
                }
            }
            prepared.readerBundle?.reader.cancelReading()
        }

        let asset = AVURLAsset(url: url)
        do {
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard generation == loadGeneration else { return }
            guard let track = tracks.first else {
                fail(generation, "音源没有音频轨道")
                return
            }
            let assetDuration = try await asset.load(.duration).seconds
            let descriptions = try await track.load(.formatDescriptions)
            guard generation == loadGeneration else { return }
            guard let description = descriptions.first,
                  let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                  basic.mSampleRate > 0 else {
                fail(generation, "无法读取音频格式")
                return
            }
            self.asset = asset
            audioTrack = track
            duration = assetDuration.isFinite ? max(assetDuration, 0) : 0
            sourceSampleRate = basic.mSampleRate
            sourceChannels = max(Int(basic.mChannelsPerFrame), 1)
            // The graph runs at the source rate capped at 48 kHz:
            // the output hardware resamples to its own rate anyway,
            // and EQ/balance/vocal processing is inaudibly different
            // in the 48 kHz domain, while a 192 kHz graph renders
            // four times the frames for the whole track. The
            // converter resamples anything above the cap and
            // downmixes multichannel sources to stereo.
            let graphRate = min(max(sourceSampleRate, 8_000), 48_000)
            try configureGraph(sampleRate: graphRate)
            guard generation == loadGeneration else { return }
            installSpectrumTap()
            applyRate()
            engine.mainMixerNode.outputVolume = gain
            logLoad(formatID: basic.mFormatID, graphRate: graphRate)
            hasLoadedTrack = true
            positionAnchor = startAt
            timelineAnchored = false
            isPlaying = autoplay
            guard startPump(generation: generation, startAt: startAt) else { return }
        } catch {
            fail(generation, error.localizedDescription)
        }
    }

    func play() {
        guard hasLoadedTrack else { return }
        engineStopTask?.cancel()
        engineStopTask = nil
        isPlaying = true
        ensureEngineRunning()
        playerNode.play()
        let generation = loadGeneration
        let node = playerNode
        pumpQueue.async { [context] in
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
        isPlaying = false
        playerNode.pause()
        let node = playerNode
        pumpQueue.async { [context] in
            context.wantsPlayback = false
            // Queue-ordered pause: a seek block enqueued before this
            // one replays the node, so the pause must land after it.
            node.pause()
        }
        engineStopTask?.cancel()
        engineStopTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self, !self.isPlaying else { return }
            if self.engine.isRunning { self.engine.stop() }
        }
    }

    /// Stops playback and releases the reader. The graph stays
    /// configured (and the engine stopped) for the next load.
    func stop() {
        stopInternal()
        if engine.isRunning { engine.stop() }
    }

    /// Restarts the pump at `seconds`: stop the node (flushes scheduled
    /// buffers and resets the player timeline), rebuild the reader with
    /// a new time range, and resume if playing. The completion runs on
    /// the main actor once the new position is anchored.
    /// - Parameter autoplay: the caller's play intent. Passed
    ///   explicitly because end-of-track handling seeks while this
    ///   player's own `isPlaying` has already flipped to false.
    func seek(to seconds: TimeInterval, autoplay: Bool,
              completion: @escaping @MainActor () -> Void) {
        guard hasLoadedTrack else {
            completion()
            return
        }
        loadGeneration += 1
        let generation = loadGeneration
        positionAnchor = seconds
        timelineAnchored = false
        isPlaying = autoplay
        activeReader?.cancelReading()
        let shouldPlay = autoplay
        let reader = makeReader(startAt: seconds)
        guard let reader else {
            fail(generation, "seek 后无法重建解码器")
            completion()
            return
        }
        activeReader = reader.reader
        let output = reader.output
        let format = processingFormat
        let node = playerNode
        let events = makeEventSink(generation: generation)
        pumpQueue.async { [context] in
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
        currentRate = rate
        applyRate()
    }

    func setGain(_ value: Float) {
        gain = min(max(value, 0), 1)
        engine.mainMixerNode.outputVolume = gain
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
        playerNode.stop()
        if graphConfigured {
            engine.disconnectNodeOutput(playerNode)
            engine.disconnectNodeOutput(eqNode)
            engine.disconnectNodeOutput(timePitchNode)
            engine.disconnectNodeOutput(engine.mainMixerNode)
        } else {
            engine.attach(playerNode)
            engine.attach(eqNode)
            engine.attach(timePitchNode)
        }
        engine.connect(playerNode, to: eqNode, format: format)
        engine.connect(eqNode, to: timePitchNode, format: format)
        engine.connect(timePitchNode, to: engine.mainMixerNode, format: format)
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
        let equalizer = MoumusicEqualizer.shared
        // Flat curve = identity filter: bypass the node outright
        // instead of running ten biquads per sample for nothing.
        eqNode.bypass = !equalizer.isEnabled || equalizer.isFlat
        eqNode.globalGain = Float(equalizer.preampGain)
        for (index, band) in eqNode.bands.enumerated() where index < equalizer.bandGains.count {
            band.gain = Float(equalizer.bandGains[index])
        }
    }

    private func applyRate() {
        // AVAudioUnitTimePitch rate range is 1/32…32; PlayerService
        // already clamps to 0.5…2.0. Bypass at unity avoids its latency.
        timePitchNode.rate = currentRate
        timePitchNode.bypass = currentRate == 1
    }

    private func ensureEngineRunning() {
        guard graphConfigured, !engine.isRunning else { return }
        do {
            try engine.start()
        } catch {
            fail(loadGeneration, "音频引擎启动失败：\(error.localizedDescription)")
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
        guard hasLoadedTrack, isPlaying, graphConfigured, !engine.isRunning else { return }
        rebuildGraphAndResume(reason: "引擎被系统停掉")
    }

    /// Interruption ended and playback should resume. A stopped
    /// engine may also have lost its scheduled buffers, so rebuild
    /// the pump at the frozen position instead of pressing play on
    /// a dead graph.
    func resumeAfterInterruption() {
        guard hasLoadedTrack else { return }
        isPlaying = true
        if engine.isRunning {
            play()
        } else {
            rebuildGraphAndResume(reason: "中断结束后引擎未运行")
        }
    }

    /// Media services were reset: the graph's hardware side is
    /// invalid even if `isRunning` still claims otherwise.
    func recoverAfterMediaReset() {
        guard hasLoadedTrack else { return }
        rebuildGraphAndResume(reason: "媒体服务重置")
    }

    private func rebuildGraphAndResume(reason: String) {
        guard hasLoadedTrack, graphConfigured else { return }
        let position = currentTime
        let wasPlaying = isPlaying
        loadGeneration += 1
        let generation = loadGeneration
        graphSampleRate = 0  // force a full reconnect below
        activeReader?.cancelReading()
        do {
            try configureGraph(sampleRate: min(max(sourceSampleRate, 8_000), 48_000))
        } catch {
            fail(generation, "引擎重建失败（\(reason)）：\(error.localizedDescription)")
            return
        }
        installSpectrumTap()
        applyRate()
        engine.mainMixerNode.outputVolume = gain
        positionAnchor = position
        timelineAnchored = false
        guard startPump(generation: generation, startAt: position) else { return }
        isPlaying = wasPlaying
        if wasPlaying { playerNode.play() }
        DiagnosticLogStore.shared.append(
            level: .info, category: "播放链",
            message: "引擎链已恢复：《\(logLabel)》",
            detail: String(format: "原因：%@，恢复位置 %.1f 秒，%@播放", reason, position, wasPlaying ? "继续" : "保持暂停"))
    }

    // MARK: - Pump plumbing (main-actor side)

    private func stopInternal() {
        loadGeneration += 1
        let generation = loadGeneration
        isPlaying = false
        hasLoadedTrack = false
        timelineAnchored = false
        activeReader?.cancelReading()
        activeReader = nil
        let node = playerNode
        pumpQueue.async { [context] in
            context.generation = generation
            context.teardownReader()
            context.wantsPlayback = false
            node.stop()
        }
    }

    private struct ReaderBundle {
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
    }

    private func makeReader(startAt: TimeInterval) -> ReaderBundle? {
        guard let asset, let audioTrack else { return nil }
        return makeReader(asset: asset, track: audioTrack, startAt: startAt,
                          channels: sourceChannels, sampleRate: sourceSampleRate)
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
    private func startPump(generation: Int, startAt: TimeInterval,
                           preparedBundle: ReaderBundle? = nil) -> Bool {
        var bundle = preparedBundle
        if let prepared = bundle, prepared.reader.status == .unknown,
           !prepared.reader.startReading() {
            // The prepared reader refused to start; build a fresh one
            // instead of failing the track over a stale preparation.
            bundle = nil
        }
        guard let bundle = bundle ?? makeReader(startAt: startAt) else {
            fail(generation, "无法创建解码器")
            return false
        }
        activeReader = bundle.reader
        let format = processingFormat
        let wantsPlayback = isPlaying
        let events = makeEventSink(generation: generation)
        pumpQueue.async { [context] in
            context.generation = generation
            context.teardownReader()
            context.resetForStart(at: startAt, format: format)
            context.reader = bundle.reader
            context.output = bundle.output
            context.events = events
            context.wantsPlayback = wantsPlayback
            Self.pump(context: context, generation: generation)
        }
        return true
    }

    /// Bridges pump-queue events to the main actor. The generation check
    /// happens here so a superseded pump can never speak for a new load.
    private func makeEventSink(generation: Int) -> @Sendable (Event) -> Void {
        { [weak self] event in
            Task { @MainActor in
                guard let self, generation == self.loadGeneration else { return }
                switch event {
                case .firstAudio(let anchor):
                    self.positionAnchor = anchor
                    self.timelineAnchored = true
                    if self.isPlaying { self.playerNode.play() }
                case .ended:
                    self.isPlaying = false
                case .failed:
                    self.isPlaying = false
                    self.hasLoadedTrack = false
                    self.playerNode.stop()
                case .buffering:
                    break
                }
                self.onEvent?(event)
            }
        }
    }

    private func emit(_ event: Event) {
        onEvent?(event)
    }

    private func fail(_ generation: Int, _ reason: String) {
        guard generation == loadGeneration else { return }
        isPlaying = false
        hasLoadedTrack = false
        activeReader?.cancelReading()
        activeReader = nil
        let node = playerNode
        pumpQueue.async { [context] in
            context.teardownReader()
            context.wantsPlayback = false
            node.stop()
        }
        emit(.failed(reason))
    }

    private func logLoad(formatID: AudioFormatID, graphRate: Double) {
        func fourCC(_ value: UInt32) -> String {
            let bytes = [24, 16, 8, 0].map { UInt8((value >> UInt32($0)) & 0xFF) }
            let text = String(bytes: bytes, encoding: .ascii) ?? ""
            return text.trimmingCharacters(in: .whitespaces).isEmpty ? String(value) : text
        }
        let equalizer = MoumusicEqualizer.shared
        let gains = equalizer.bandGains.map { String(format: "%+.1f", $0) }.joined(separator: "/")
        var lines = [
            "歌曲：\(logLabel)",
            "播放链：engine（AVAudioEngine 解码链）",
            "源格式：\(fourCC(formatID)) · \(Int(sourceSampleRate)) Hz · \(sourceChannels) 声道",
            "处理格式：Float32 立体声 · \(Int(graphRate)) Hz",
        ]
        if sourceChannels > 2 {
            lines.append("下混：\(sourceChannels) 声道→立体声")
        } else if sourceChannels == 1 {
            lines.append("单声道→立体声")
        }
        if graphRate != sourceSampleRate {
            lines.append("重采样：\(Int(sourceSampleRate)) Hz→\(Int(graphRate)) Hz")
        }
        lines.append("处理节点：EQ \(equalizer.isEnabled ? "开" : "关")（\(gains) dB，前级 \(String(format: "%+.1f", equalizer.preampGain)) dB）· 声道平衡 \(String(format: "%+.2f", equalizer.balance)) · 人声分离 \(equalizer.vocalSteps) 档")
        DiagnosticLogStore.shared.append(
            level: .info, category: "播放链",
            message: "引擎链加载：《\(logLabel)》",
            detail: lines.joined(separator: "\n"))
    }

    private enum EngineError: Error {
        case graphFormat
    }
}

// MARK: - Decode pump (pump-queue only)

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
        while context.aheadFrames < targetAhead, !context.eofReached {
            guard context.generation == generation else { return }
            guard fillChunk(context: context, generation: generation) else { break }
        }
        updateBuffering(context: context)
        if context.eofReached, context.aheadFrames == 0,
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
        guard let buffer = context.pending, let node = context.node else { return }
        buffer.frameLength = AVAudioFrameCount(context.pendingFrames)
        applyDSP(context: context, buffer: buffer)
        let frames = context.pendingFrames
        let isFinal = context.eofReached
        context.aheadFrames += frames
        context.pending = nil
        context.pendingFrames = 0
        node.scheduleBuffer(
            buffer,
            completionCallbackType: isFinal ? .dataPlayedBack : .dataConsumed
        ) { [context] _ in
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
        let aheadSeconds = Double(context.aheadFrames) / context.sampleRate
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
