// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/AudioPlaybackDeck.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX a41ea0e1 and 8dc11423 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
@preconcurrency import AVFoundation
import AudioToolbox
import CoreMedia

enum CodaChainPlaybackState: Equatable { case idle, loading, paused, playing }

@MainActor
final class CodaChainPlaybackDeck: NSObject, @preconcurrency CodaChainAudioPlayerDelegate, CodaChainDeck {
    var onStateChanged: (() -> Void)?
    var onSeekCompleted: (() -> Void)?
    var onEnded: (() -> Void)?
    var onFailure: ((Error) -> Void)?

    /// Engine settings snapshot (decryptor provider, user agent,
    /// output-rate cap). Set by `CodaChainEngine.makeDeck()`.
    var settings = CodaChainEngineSettings.default

    private(set) var playbackState: CodaChainPlaybackState = .idle
    /// Load finished and the deck sits paused at its position —
    /// the `.ready` case of the facade-facing state.
    private var loadSettled = false
    private var endedFlag = false
    /// The `identifier` handed to `load` (a Cyanic `playbackKey`).
    private(set) var identifier: String?

    /// Facade-facing deck state (`CodaChainDeck` contract): Coda's
    /// four playback states plus the ended/failed/ready outcomes
    /// the transition controller distinguishes.
    var state: CodaChainDeckState {
        if error != nil { return .failed }
        if endedFlag { return .ended }
        switch playbackState {
        case .idle: return .idle
        case .loading: return .loading
        case .playing: return .playing
        case .paused: return loadSettled ? .ready : .paused
        }
    }
    private(set) var itemID: UUID?
    private(set) var error: Error?
    private(set) var channelCount: AVAudioChannelCount = 2
    private var player: CodaChainAudioPlayer?
    private var avPlayer: AVPlayer?
    private var avItemStatusObserver: NSKeyValueObservation?
    private var avTimeControlObserver: NSKeyValueObservation?
    private var avEndObserver: NSObjectProtocol?
    private var avFailObserver: NSObjectProtocol?
    private var avLoadContinuation: CheckedContinuation<Bool, Never>?
    private var loadContinuation: CheckedContinuation<Bool, Never>?
    /// The item still waiting for its first audio, while a start deadline runs.
    private var startingID: UUID?
    private var source: URL?
    private var finishedPosition: TimeInterval?
    private var currentEntryID: CodaChainAudioEntryId?
    private var initialSeek: TimeInterval?
    private var isSeeking = false
    private var wantsPlayback = false
    private var playbackRate: Float = 1
    /// Linear deck gain, 0...2 (facade contract). The part above
    /// unity rides on the AutoMix EQ's global gain, because the
    /// mixer clamps at 1 and the EQ does not.
    private var deckGain: Float = 1
    private var currentHeaders: [String: String] = [:]
    /// NetEase CDN twin-host retry bookkeeping: the twin URL the
    /// current load chain already retried on, so a twin failure
    /// cannot ping-pong back to the first host.
    private var cdnTwinSource: URL?
    /// Frame filters mounted on this deck (spectrum/metering taps).
    /// Re-applied to every player this deck creates; taps observe
    /// the mixer output and cannot alter it.
    private var frameFilterEntries: [(name: String, filter: CodaChainFilterCallback)] = []
    /// Master limiter settings applied to this deck's limiter node
    /// (build-145 item ⑩); re-applied on every load.
    var limiterSettings = AutoMix017LimiterSettings.shipped {
        didSet { applyLimiterSettings() }
    }
    private var limiterNode: AVAudioUnitEffect?
    var httpDataSink: ((CodaChainHTTPAudioDataChunk) -> Void)?
    /// Spectrum/metering sink. Unlike Coda's deck (sink read once
    /// at load), setting this applies to the live player too, so
    /// the facade can move the spectrum feed between decks at a
    /// hand-over without reloading.
    var sampleSink: ((AVAudioPCMBuffer) -> Void)? {
        didSet { applySampleSink() }
    }

    private func applySampleSink() {
        guard let player else { return }
        player.frameFiltering.remove(entry: "coda.spectrum")
        if let sampleSink {
            player.frameFiltering.add(entry: "coda.spectrum") { buffer, _ in sampleSink(buffer) }
        }
    }
    /// The three-band EQ AutoMix moves during a hand-over; flat otherwise.
    private let autoMixEqualizer = CodaChainAutoMixEqualizerProcessor()

    var hasCurrentItem: Bool { itemID != nil }
    var sourceURL: URL? { source }
    var isReady: Bool { playbackState == .playing || playbackState == .paused }
    var currentPlaybackTime: TimeInterval? {
        if let avPlayer {
            guard !isSeeking, initialSeek == nil, loadContinuation == nil else { return nil }
            let sec = CMTimeGetSeconds(avPlayer.currentTime())
            return finishedPosition ?? (sec.isFinite ? max(sec, 0) : 0)
        }
        guard let player, !isSeeking, initialSeek == nil, loadContinuation == nil else { return nil }
        return finishedPosition ?? max(player.progress, 0)
    }
    func playbackDuration(referenceDuration: TimeInterval) -> TimeInterval? {
        if let avItem = avPlayer?.currentItem {
            let sec = CMTimeGetSeconds(avItem.duration)
            return Self.validatedDuration(sec.isFinite && sec > 0 ? sec : nil, referenceDuration: referenceDuration)
        }
        return Self.validatedDuration(player?.exactDuration, referenceDuration: referenceDuration)
    }

    /// Some external streams contain bogus packet/frame counts. Even a parser's
    /// "exact" duration must agree with the catalog before replacing its clock.
    /// Shorter media remains valid (for example a 30-second preview).
    static func validatedDuration(_ duration: TimeInterval?, referenceDuration: TimeInterval) -> TimeInterval? {
        guard let duration, duration.isFinite, duration > 0 else { return nil }
        if referenceDuration.isFinite, referenceDuration > 0,
           duration > referenceDuration + max(30, referenceDuration * 0.2) {
            return nil
        }
        return duration
    }
    var rate: Float {
        get { playbackState == .playing ? playbackRate : 0 }
        set {
            if newValue == 0 { pause() }
            else {
                // fix191: dedupe at the source. The AutoMix
                // envelope writes both decks' rates every
                // 20ms; each write used to call play(), which
                // then counted itself redundant (177 log peak
                // 704 suppressed calls). When the deck and
                // player are both already playing, play()
                // would only set wantsPlayback/endedFlag to
                // the values they already hold and return —
                // so skip the call, and skip the player.rate
                // write when the value is unchanged. Any
                // non-playing state still goes through play()
                // exactly as before (start, resume, load-then-
                // play intents unchanged).
                let alreadyPlaying = playbackState == .playing
                    && (player?.state == .playing || avPlayer?.timeControlStatus == .playing)
                if playbackRate != newValue {
                    playbackRate = newValue
                    player?.rate = newValue
                    if avPlayer != nil, alreadyPlaying { avPlayer?.rate = newValue }
                } else if !alreadyPlaying {
                    player?.rate = newValue
                }
                if !alreadyPlaying {
                    play()
                }
            }
        }
    }
    /// Linear deck gain in 0...2. Applied immediately when the
    /// deck is ready; before that it lands when playback starts
    /// (the load path keeps the player muted until then).
    var volume: Float {
        get { deckGain }
        set {
            deckGain = min(max(newValue, 0), 2)
            if isReady { applyGainToPlayer() }
        }
    }

    /// Writes `deckGain` to the player: the mixer takes the part
    /// up to unity (times the limiter ceiling trim), the AutoMix
    /// EQ's global gain carries any excess above unity.
    private func applyGainToPlayer() {
        let trim: Float = limiterSettings.enabled
            ? Float(pow(10.0, limiterSettings.ceilingDBFS / 20.0)) : 1
        if let avPlayer {
            avPlayer.volume = min(deckGain, 1) * trim
            return
        }
        guard let player else { return }
        player.volume = min(deckGain, 1) * trim
        autoMixEqualizer.setGlobalGain(deckGain > 1 ? Float(20 * log10(Double(deckGain))) : 0)
    }

    /// Coda-shaped load (numeric identifier), kept for the
    /// Coda 0.1.7 engine surface.
    func load(_ source: URL, identifier: Int? = nil,
              startAt: TimeInterval = 0, autoplay: Bool = false, bufferDuration: TimeInterval = 8,
              startTimeout: TimeInterval? = nil) async -> Bool {
        await load(source, identifier: identifier.map(String.init), headers: [:], startAt: startAt,
                   autoplay: autoplay, bufferDuration: bufferDuration, startTimeout: startTimeout)
    }

    /// Full load: `headers` ride on both the format probe and the
    /// stream requests (Cyanic port; Coda's deck took none).
    func load(_ source: URL, identifier: String?, headers: [String: String],
              startAt: TimeInterval = 0, autoplay: Bool = false, bufferDuration: TimeInterval = 8,
              startTimeout: TimeInterval? = nil) async -> Bool {
        // A fresh (non-twin) load re-arms the CDN twin retry.
        if source != cdnTwinSource { cdnTwinSource = nil }
        clear()
        let id = UUID()
        itemID = id
        self.identifier = identifier
        currentHeaders = headers
        if let startTimeout {
            startingID = id
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(startTimeout * 1_000_000_000))
                guard let self, self.startingID == id, self.itemID == id else { return }
                self.failStart(URLError(.timedOut), stopsPlayer: true)
            }
        }
        self.source = source
        wantsPlayback = autoplay
        // Starting from 0 does not need an initial seek; forcing seek(to: 0)
        // tears down the freshly opened AudioFileStream and triggers a second
        // HTTP GET from byte 0 right after the first audio arrives.
        initialSeek = startAt > 0 ? startAt : nil
        isSeeking = startAt > 0
        transition(to: .loading)

        // 实验分支硬件硬解直通：全局省电开启且未开启 AutoMix、无加密解密器、
        // 无自定义请求头时，优先尝试系统 AVPlayer 硬件解码；失败则无缝回退到 CodaChainAudioPlayer。
        let canTryHardwareAVPlayer = PowerConstraintPolicy.appPowerSavingEnabled
            && !AutoMix017Preferences.shared.isEnabled
            && settings.decryptorProvider == nil
            && (headers.isEmpty || source.isFileURL)
        if canTryHardwareAVPlayer {
            let hwStarted = await tryLoadHardwareAVPlayer(
                source: source, id: id, startAt: startAt, autoplay: autoplay)
            if hwStarted {
                #if os(iOS)
                cdnTwinSource = nil
                NeteaseCDNHost.markReachable(source)
                DiagnosticLogStore.shared.append(
                    level: .info, category: "硬件硬解",
                    message: "AVPlayer 硬解直通生效",
                    detail: "非 AutoMix + 全局省电路径，跳过 AVAudioEngine 软解",
                    runCategory: .energy)
                #endif
                return true
            }
            // 若未成功（或被取消/超时），清理硬件播放器；若未被外部取消且非超时错误，回退到软解链
            cleanupHardwareAVPlayer()
            guard itemID == id, error == nil, !Task.isCancelled else { return false }
            transition(to: .loading)
        }

        let format = await CodaChainPlaybackFormat.load(
            from: source, headers: headers,
            maximumSampleRate: settings.maximumOutputSampleRate,
            decryptorProvider: settings.decryptorProvider)
        // The start deadline may have passed while the format was read.
        guard itemID == id, error == nil, !Task.isCancelled else { return false }
        // 低内存档回落（内存优化 B 组）：建缓冲处在
        // 现行 max(bufferDuration, 8) 之上叠加分档上限，
        // 覆盖全部调用方（含直传 30 秒的路径）；低档
        // 封顶 8 秒，中高档原样生效。回落记诊断日志，
        // 同模板在合并窗口内只计数。
        let requestedBuffer = max(bufferDuration, 8)
        let effectiveBuffer = DeviceMemoryTier.current.cappedBufferDuration(requestedBuffer)
        if effectiveBuffer < requestedBuffer {
            CodaChainLog.info(category: CodaChainLog.engineCategory,
                              message: "扩展缓冲低内存回落 8 秒",
                              runCategory: .energy)
        }
        let player = CodaChainAudioPlayer(
            configuration: CodaChainAudioPlayerConfiguration(
                bufferSizeInSeconds: effectiveBuffer,
                secondsRequiredToStartPlaying: 0.3, gracePeriodAfterSeekInSeconds: 0.1),
            outputFormat: format, httpDataSink: httpDataSink,
            decryptorProvider: settings.decryptorProvider,
            userAgent: settings.userAgent)
        self.player = player
        channelCount = format?.channelCount ?? 2
        player.volume = 0
        player.delegate = self
        // Node order after the rate node: AutoMix EQ (transition
        // bands + >1 gain excess), then the master limiter last.
        // No user effect nodes — the path is direct.
        autoMixEqualizer.attach(to: player)
        let limiter = Self.makeLimiter()
        limiterNode = limiter
        player.attach(nodes: [limiter])
        applyLimiterSettings()
        applySampleSink()
        for entry in frameFilterEntries {
            player.frameFiltering.add(entry: entry.name, filter: entry.filter)
        }
        let started = await withCheckedContinuation { continuation in
            loadContinuation = continuation
            player.play(url: source, headers: headers)
        }
#if os(iOS)
        // NetEase CDN host bookkeeping (Cyanic): a stream that
        // started proves its host reachable; a network-class
        // failure with a twin host available retries once on the
        // twin before the failure surfaces to the resolver loop.
        if started {
            cdnTwinSource = nil
            NeteaseCDNHost.markReachable(source)
        } else if cdnTwinSource == nil, itemID == id, !Task.isCancelled,
                  let failure = error,
                  let twin = NeteaseCDNHost.failover(from: source, after: failure),
                  twin != source {
            cdnTwinSource = twin
            return await load(twin, identifier: identifier, headers: headers,
                              startAt: startAt, autoplay: autoplay,
                              bufferDuration: bufferDuration, startTimeout: startTimeout)
        }
#endif
        return started
    }

    func play() {
        wantsPlayback = true
        endedFlag = false
        if let avPlayer {
            if playbackState == .playing, avPlayer.timeControlStatus == .playing {
                EnergyDiagnostics.shared.noteRedundantDeckPlay()
                return
            }
            avPlayer.play()
            if playbackRate != 1 { avPlayer.rate = playbackRate }
            applyGainToPlayer()
            transition(to: .playing)
            return
        }
        // 已在播放时 play() 是冗余调用（fix173 能耗）：
        // AutoMix 包络 20ms 一拍写两台 deck 的 rate，
        // rate setter 每次都走 play()，原实现每拍都
        // 打 trace 日志并 resume 一次（日志 16:25 每秒
        // 约 90 条 deck.play）。已播放态直接返回：
        // rate 已由 setter 写到 player，resume 无事可做。
        if playbackState == .playing, player?.state == .playing {
            EnergyDiagnostics.shared.noteRedundantDeckPlay()
            return
        }
        #if os(iOS)
        CodaChainLog.trace("deck.play playerState=\(String(describing: player?.state)) progress=\(String(describing: player?.progress))")
        #endif
        if player?.state == .stopped { seek(to: 0) }
        player?.resume()
        // resume() can fail while the system audio session is unavailable.
        // Only report playing once the underlying player accepted the resume.
        if isReady, let player, player.state != .paused { transition(to: .playing) }
    }

    func play(atRate rate: Float) { self.rate = rate }

    /// Sets the playback rate without touching play/pause (the
    /// AutoMix tempo bend rides through here; `rate`'s setter
    /// would start or pause the deck).
    func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        player?.rate = rate
        if let avPlayer, playbackState == .playing {
            avPlayer.rate = rate
        }
    }

    /// Mounts a frame filter (observation tap on the mixer
    /// output: spectrum, metering). Applies to the live player
    /// and to every player this deck creates later.
    func addFrameFilter(name: String, filter: @escaping CodaChainFilterCallback) {
        frameFilterEntries.removeAll { $0.name == name }
        frameFilterEntries.append((name: name, filter: filter))
        player?.frameFiltering.add(entry: name, filter: filter)
    }

    func removeFrameFilter(name: String) {
        frameFilterEntries.removeAll { $0.name == name }
        player?.frameFiltering.remove(entry: name)
    }

    /// Rebuilds this deck's output graph after a route change,
    /// keeping its position (facade requirement). False when the
    /// output unit could not restart; the deck then fails the
    /// item instead of stalling silently.
    @discardableResult
    func rebuildOutputGraph() -> Bool {
        guard let player else { return true }
        let rebuilt = player.rebuildOutputGraph()
        if rebuilt, wantsPlayback { player.resume() }
        if !rebuilt {
            failStart(CodaChainAudioPlayerError.audioSystemError(.playerStartError), stopsPlayer: true)
        }
        return rebuilt
    }

    private static func makeLimiter() -> AVAudioUnitEffect {
        let description = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_PeakLimiter,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        return AVAudioUnitEffect(audioComponentDescription: description)
    }

    /// Writes the limiter parameters: AUPeakLimiter limits to
    /// 0 dBFS with no ceiling parameter, so the ceiling is the
    /// matched pair PreGain (+1 dB half, plus makeup) in and the
    /// ceiling trim out (applied in `applyGainToPlayer`).
    /// Attack is the AU minimum (its look-ahead); decay 50 ms.
    private func applyLimiterSettings() {
        guard let limiterNode else { return }
        limiterNode.bypass = !limiterSettings.enabled
        let unit = limiterNode.auAudioUnit
        func setParameter(_ id: AudioUnitParameterID, _ value: Float) {
            // Best-effort: a refused parameter leaves the AU default
            // (still limiting, less exactly) rather than failing audio.
            // AUAudioUnit exposes no C AudioUnit handle in Swift; the
            // parameter tree bridges legacy AU parameter IDs.
            unit.parameterTree?.parameter(withAddress: AUParameterAddress(id))?.value = value
        }
        setParameter(kLimiterParam_AttackTime, 0.001)
        setParameter(kLimiterParam_DecayTime, 0.05)
        setParameter(kLimiterParam_PreGain,
                     Float(-limiterSettings.ceilingDBFS + limiterSettings.makeupDB))
        if isReady { applyGainToPlayer() }
    }

    func setAutoMixEqualizer(lowGain: Float, midGain: Float, highGain: Float) {
        autoMixEqualizer.setGains(low: lowGain, mid: midGain, high: highGain)
    }

    func resetAutoMixEqualizer() { setAutoMixEqualizer(lowGain: 0, midGain: 0, highGain: 0) }

    func pause() {
        wantsPlayback = false
        if let avPlayer {
            if !isSeeking, loadContinuation == nil {
                avPlayer.pause()
                if hasCurrentItem { transition(to: .paused) }
            }
            return
        }
        // A muted initial load or seek keeps decoding until it can settle at the requested sample.
        if !isSeeking, loadContinuation == nil {
            player?.pause()
            if hasCurrentItem { transition(to: .paused) }
        }
    }

    func seek(to seconds: TimeInterval) {
        if let avPlayer {
            isSeeking = true
            loadSettled = false
            endedFlag = false
            finishedPosition = nil
            transition(to: .loading)
            let targetTime = CMTime(seconds: max(seconds, 0), preferredTimescale: 1000)
            avPlayer.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.avPlayer === avPlayer else { return }
                    self.isSeeking = false
                    self.loadSettled = true
                    self.transition(to: self.wantsPlayback ? .playing : .paused)
                    if !self.wantsPlayback { avPlayer.pause() }
                    self.onSeekCompleted?()
                }
            }
            return
        }
        guard let player else { initialSeek = max(seconds, 0); return }
        isSeeking = true
        loadSettled = false
        endedFlag = false
        finishedPosition = nil
        player.volume = 0
        transition(to: .loading)
        if player.state == .stopped, let source {
            initialSeek = max(seconds, 0)
            currentEntryID = nil
            player.play(url: source, headers: currentHeaders)
            return
        }
        player.seek(to: max(seconds, 0))
        player.resume()
    }

    func clear() {
        itemID = nil
        identifier = nil
        source = nil
        loadSettled = false
        endedFlag = false
        limiterNode = nil
        finishedPosition = nil
        currentEntryID = nil
        cleanupHardwareAVPlayer()
        player?.delegate = nil
        player?.stop()
        player = nil
        initialSeek = nil
        isSeeking = false
        wantsPlayback = false
        playbackRate = 1
        error = nil
        startingID = nil
        resetAutoMixEqualizer()
        loadContinuation?.resume(returning: false)
        loadContinuation = nil
        transition(to: .idle)
    }

    // MARK: - Hardware AVPlayer Offload (Experimental)

    private func cleanupHardwareAVPlayer() {
        avItemStatusObserver?.invalidate()
        avItemStatusObserver = nil
        avTimeControlObserver?.invalidate()
        avTimeControlObserver = nil
        if let avEndObserver {
            NotificationCenter.default.removeObserver(avEndObserver)
            self.avEndObserver = nil
        }
        if let avFailObserver {
            NotificationCenter.default.removeObserver(avFailObserver)
            self.avFailObserver = nil
        }
        avLoadContinuation?.resume(returning: false)
        avLoadContinuation = nil
        avPlayer?.pause()
        avPlayer?.replaceCurrentItem(with: nil)
        avPlayer = nil
    }

    private func tryLoadHardwareAVPlayer(
        source: URL,
        id: UUID,
        startAt: TimeInterval,
        autoplay: Bool
    ) async -> Bool {
        let item = AVPlayerItem(url: source)
        let hwPlayer = AVPlayer(playerItem: item)
        hwPlayer.automaticallyWaitsToMinimizeStalling = true
        hwPlayer.volume = 0
        self.avPlayer = hwPlayer

        avEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.avPlayer === hwPlayer, self.itemID == id else { return }
                let sec = CMTimeGetSeconds(hwPlayer.currentTime())
                self.finishedPosition = sec.isFinite ? sec : nil
                self.isSeeking = false
                self.wantsPlayback = false
                self.endedFlag = true
                self.transition(to: .paused)
                self.onEnded?()
            }
        }

        avFailObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item, queue: .main
        ) { [weak self] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                ?? URLError(.cannotDecodeContentData)
            Task { @MainActor [weak self] in
                guard let self, self.avPlayer === hwPlayer, self.itemID == id else { return }
                self.failStart(err, stopsPlayer: false)
            }
        }

        let ready = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            self.avLoadContinuation = continuation
            avItemStatusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
                let status = observedItem.status
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard self.avPlayer === hwPlayer, self.itemID == id else {
                        self.avLoadContinuation?.resume(returning: false)
                        self.avLoadContinuation = nil
                        return
                    }
                    switch status {
                    case .readyToPlay:
                        self.avLoadContinuation?.resume(returning: true)
                        self.avLoadContinuation = nil
                    case .failed:
                        self.avLoadContinuation?.resume(returning: false)
                        self.avLoadContinuation = nil
                    case .unknown:
                        break
                    @unknown default:
                        break
                    }
                }
            }
        }

        guard ready, avPlayer === hwPlayer, itemID == id, error == nil, !Task.isCancelled else {
            return false
        }

        if startAt > 0 {
            let targetTime = CMTime(seconds: startAt, preferredTimescale: 1000)
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                hwPlayer.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                    cont.resume()
                }
            }
            guard avPlayer === hwPlayer, itemID == id, error == nil, !Task.isCancelled else {
                return false
            }
        }

        initialSeek = nil
        isSeeking = false
        startingID = nil
        loadSettled = true
        applyGainToPlayer()
        if wantsPlayback {
            hwPlayer.play()
            if playbackRate != 1 { hwPlayer.rate = playbackRate }
            transition(to: .playing)
        } else {
            hwPlayer.pause()
            transition(to: .paused)
        }

        avTimeControlObserver = hwPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self, self.avPlayer === hwPlayer, self.itemID == id, !self.isSeeking else { return }
                switch status {
                case .waitingToPlayAtSpecifiedRate:
                    if self.wantsPlayback { self.transition(to: .loading) }
                case .playing:
                    if self.wantsPlayback { self.transition(to: .playing) }
                case .paused:
                    if !self.wantsPlayback { self.transition(to: .paused) }
                @unknown default:
                    break
                }
            }
        }
        return true
    }

    private func transition(to newState: CodaChainPlaybackState) {
        guard playbackState != newState else { return }
        playbackState = newState
        onStateChanged?()
    }

    func audioPlayerDidStartPlaying(player: CodaChainAudioPlayer, with entryId: CodaChainAudioEntryId) {
        guard player === self.player else { return }
        currentEntryID = entryId
        guard let target = initialSeek else { return }
        initialSeek = nil
        player.seek(to: target)
    }

    func audioPlayerStateChanged(player: CodaChainAudioPlayer,
                                 with newState: CodaChainAudioPlayerState, previous: CodaChainAudioPlayerState) {
        guard player === self.player else { return }
        switch newState {
        case .playing:
            guard initialSeek == nil, !player.isSeeking, player.state == .playing else { return }
            let completedSeek = isSeeking
            isSeeking = false
            if !wantsPlayback { player.pause() }
            applyGainToPlayer()
            loadSettled = true
            transition(to: wantsPlayback ? .playing : .paused)
            startingID = nil
            loadContinuation?.resume(returning: true)
            loadContinuation = nil
            if completedSeek { onSeekCompleted?() }
        case .bufferring, .running:
            transition(to: .loading)
        case .paused:
            if !isSeeking { transition(to: .paused) }
        case .ready, .stopped, .error, .disposed:
            break
        }
    }

    func audioPlayerDidFinishPlaying(player: CodaChainAudioPlayer, entryId: CodaChainAudioEntryId,
                                     stopReason: CodaChainAudioPlayerStopReason, progress: Double, duration: Double) {
        #if os(iOS)
        CodaChainLog.trace("deck.didFinish reason=\(stopReason) progress=\(progress) duration=\(duration) same=\(player === self.player) entryMatch=\(currentEntryID == entryId)")
        #endif
        guard player === self.player, currentEntryID == entryId, stopReason == .eof else { return }
        finishedPosition = progress
        isSeeking = false
        wantsPlayback = false
        endedFlag = true
        loadContinuation?.resume(returning: false)
        loadContinuation = nil
        transition(to: .paused)
        onEnded?()
    }
    func audioPlayerUnexpectedError(player: CodaChainAudioPlayer, error: CodaChainAudioPlayerError) {
        guard player === self.player else { return }
        failStart(error, stopsPlayer: false)
    }

    /// The item cannot play: a player error, or no audio before the start deadline.
    private func failStart(_ error: Error, stopsPlayer: Bool) {
        startingID = nil
        if stopsPlayer {
            player?.delegate = nil
            player?.stop()
        }
        self.error = error
        isSeeking = false
        wantsPlayback = false
        loadSettled = false
        transition(to: .paused)
        loadContinuation?.resume(returning: false)
        loadContinuation = nil
        onFailure?(error)
    }
    func audioPlayerDidFinishBuffering(player: CodaChainAudioPlayer, with entryId: CodaChainAudioEntryId) {}
    func audioPlayerDidCancel(player: CodaChainAudioPlayer, queuedItems: [CodaChainAudioEntryId]) {}
    func audioPlayerDidReadMetadata(player: CodaChainAudioPlayer, metadata: [String: String]) {}
}


/// The deck's three-band hand-over EQ (MeloX `AudioEqualizerProcessor`,
/// without the user equalizer Coda does not offer).
@MainActor
final class CodaChainAutoMixEqualizerProcessor {
    private var equalizer: AVAudioUnitEQ?

    func attach(to player: CodaChainAudioPlayer) {
        let equalizer = AVAudioUnitEQ(numberOfBands: 3)
        for (band, frequency) in zip(equalizer.bands, [120.0, 1_500, 7_000]) {
            band.filterType = .parametric
            band.frequency = Float(frequency)
            band.bandwidth = 1.4
            band.gain = 0
            band.bypass = false
        }
        self.equalizer = equalizer
        player.attach(nodes: [equalizer])
    }

    func setGains(low: Float, mid: Float, high: Float) {
        guard let equalizer else { return }
        for (band, gain) in zip(equalizer.bands, [low, mid, high]) { band.gain = gain }
    }

    /// Overall gain in dB; carries the deck gain above unity
    /// (the mixer clamps at 1, the EQ does not).
    func setGlobalGain(_ db: Float) {
        equalizer?.globalGain = db
    }
}
