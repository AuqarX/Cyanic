// CodaChain engine facade for Cyanic — the integration contract
// for the Coda 0.1.7 streaming chain port.
//
// Two surfaces, one deck pool:
//
// 1. The player surface (`load(url:headers:initialPosition:
//    extendedBuffer:...)`, transport, dual-deck preparation,
//    frame-level AutoMix injection, frame-filter and spectrum
//    hooks) that `PlayerService` integration drives directly.
// 2. `CodaChainEngineFacade` conformance (`makeDeck()`,
//    `setMasterLimiter(_:)`, `rebuildForRouteChange()`,
//    `fadeOutActiveDeck(...)`) that the AutoMix017 port drives.
//
// One engine instance owns one pool of at most two decks; exactly
// one driver (surface 1 or AutoMix017) should own an instance.
//
// Capability notes (what the underlying Coda chain really does):
// - Each deck owns a `CodaChainAudioPlayer` with its own
//   `AVAudioEngine` (Coda's shipped dual-engine design). The
//   master limiter therefore runs per deck: each deck's limiter
//   enforces the ceiling on its own signal, and the AutoMix
//   coordinator's headroom accounting keeps the *sum* honest
//   during overlaps. There is no shared post-sum limiter.
// - Frame filters are mixer-output taps: they observe audio
//   (spectrum, metering) and cannot alter it. Audible processing
//   (user EQ, vocal separation) goes through `effectNodeFactory`,
//   whose nodes are inserted after the rate node and before the
//   limiter on every deck load.
// - `load` returns once the first audio is playing (or paused at
//   the requested position); failures arrive as `false` plus an
//   `.failed` event carrying the deck's error. Decoder-class
//   failures (parser/codec) retry once through the whole-file
//   download, as Coda's player does; source-level retries (fresh
//   URL, next source) stay with the caller.

@preconcurrency import AVFoundation
import Foundation
#if os(iOS)
import UIKit
#endif

@MainActor
final class CodaChainEngine: CodaChainEngineFacade {

    // MARK: Events

    enum Event {
        case stateChanged(CodaChainDeckState)
        case buffering(Bool)
        case seekCompleted
        case ended
        case failed(Error)
        case incomingReady
        case incomingFailed(Error)
    }

    var onEvent: ((Event) -> Void)?

    enum DeckRole {
        case primary
        case incoming
    }

    /// One AutoMix automation tick: both decks' gains, tempo
    /// factors and transition EQ in a single call, applied in
    /// primary-then-incoming order.
    struct AutoMixFrame {
        var primaryGain: Float = 1
        var incomingGain: Float = 0
        var primaryTempoFactor: Float = 1
        var incomingTempoFactor: Float = 1
        var primaryEQ: (low: Float, mid: Float, high: Float) = (0, 0, 0)
        var incomingEQ: (low: Float, mid: Float, high: Float) = (0, 0, 0)
    }

    // MARK: State

    var settings: CodaChainEngineSettings {
        didSet {
            for deck in decks { deck.settings = settings }
            CodaChainStreamingLogger.isEnabled = settings.enableStreamingLogs
        }
    }

    private(set) var limiterSettings = AutoMix017LimiterSettings.shipped

    private var decks: [CodaChainPlaybackDeck] = []
    private var activeIndex = 0
    private var userVolume: Float = 1
    private var userRate: Float = 1
    private var transitionGains: [DeckRole: Float] = [.primary: 1, .incoming: 0]
    private var tempoFactors: [DeckRole: Float] = [.primary: 1, .incoming: 1]
    private var referenceDuration: TimeInterval = 0
    private var incomingReferenceDuration: TimeInterval = 0
    private var lastKnownPosition: TimeInterval = 0
    private var pendingSeekTarget: TimeInterval?
    private var loadGeneration = 0
    /// While a `load` is resolving, deck failures are held back:
    /// a parser-class failure that the whole-file retry then
    /// fixes must not reach the caller as a terminal `.failed`.
    private var loadInProgress = false
    private var heldFailure: Error?
    private var writers: [DeckRole: CodaChainStreamingAudioCacheWriter] = [:]
    private var fadeTask: Task<Void, Never>?
    private var fadeGeneration = 0
    private var rebuildTask: Task<Void, Never>?
    private var routeObserver: NSObjectProtocol?

    /// Spectrum/metering sink for the active deck. Setting it
    /// moves the feed immediately (the deck re-taps its live
    /// player); the standby deck never feeds it.
    var spectrumSink: ((AVAudioPCMBuffer) -> Void)? {
        didSet { applySpectrumSink() }
    }

    /// Builds fresh audible-effect nodes (user EQ, vocal
    /// separation AU) per deck load. Takes effect on each deck's
    /// next load; nodes are never shared across decks or loads.
    var effectNodeFactory: (() -> [AVAudioNode])? {
        didSet { for deck in decks { deck.effectNodeFactory = effectNodeFactory } }
    }

    init(settings: CodaChainEngineSettings = .default) {
        self.settings = settings
        CodaChainStreamingLogger.isEnabled = settings.enableStreamingLogs
        #if os(iOS)
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.rebuildForRouteChange() }
        }
        #endif
    }

    deinit {
        if let routeObserver {
            NotificationCenter.default.removeObserver(routeObserver)
        }
        fadeTask?.cancel()
        rebuildTask?.cancel()
    }

    // MARK: Deck pool (CodaChainEngineFacade)

    /// Vends a configured deck. The pool holds at most two; a
    /// third call returns the standby deck cleared, so a driver
    /// that asks twice per engine (the facade contract) and the
    /// player surface below share the same pair.
    func makeDeck() -> CodaChainDeck {
        if decks.count >= 2 {
            let standby = decks[1 - activeIndex]
            standby.clear()
            return standby
        }
        let deck = CodaChainPlaybackDeck()
        deck.settings = settings
        deck.limiterSettings = limiterSettings
        deck.effectNodeFactory = effectNodeFactory
        bind(deck)
        decks.append(deck)
        return deck
    }

    private var activeDeck: CodaChainPlaybackDeck {
        if decks.isEmpty { _ = makeDeck() }
        return decks[activeIndex]
    }

    private var standbyDeck: CodaChainPlaybackDeck {
        if decks.count < 2 { _ = makeDeck() }
        return decks[1 - activeIndex]
    }

    private func deck(for role: DeckRole) -> CodaChainPlaybackDeck {
        role == .primary ? activeDeck : standbyDeck
    }

    private func bind(_ deck: CodaChainPlaybackDeck) {
        deck.onStateChanged = { [weak self, weak deck] in
            guard let self, let deck, deck === self.activeDeck else { return }
            if let time = deck.currentPlaybackTime { self.lastKnownPosition = time }
            if deck.state != .loading { self.pendingSeekTarget = nil }
            self.onEvent?(.stateChanged(deck.state))
            self.onEvent?(.buffering(deck.state == .loading))
        }
        deck.onSeekCompleted = { [weak self, weak deck] in
            guard let self, let deck, deck === self.activeDeck else { return }
            self.pendingSeekTarget = nil
            if let time = deck.currentPlaybackTime { self.lastKnownPosition = time }
            self.onEvent?(.seekCompleted)
        }
        deck.onEnded = { [weak self, weak deck] in
            guard let self, let deck, deck === self.activeDeck else { return }
            self.onEvent?(.ended)
        }
        deck.onFailure = { [weak self, weak deck] error in
            guard let self, let deck else { return }
            if deck === self.activeDeck {
                if self.loadInProgress {
                    self.heldFailure = error
                } else {
                    self.onEvent?(.failed(error))
                }
            } else {
                self.onEvent?(.incomingFailed(error))
            }
        }
    }

    // MARK: Master limiter / route rebuild / fallback fade

    func setMasterLimiter(_ settings: AutoMix017LimiterSettings) {
        limiterSettings = settings
        for deck in decks { deck.limiterSettings = settings }
    }

    /// Single-flight: overlapping calls coalesce onto the rebuild
    /// already running. Each deck rebuilds its output graph in
    /// place and keeps its position; a deck whose output unit
    /// cannot restart fails its item (`.failed`) instead of
    /// stalling silently.
    func rebuildForRouteChange() async {
        if let rebuildTask {
            await rebuildTask.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            for deck in self.decks where deck.hasCurrentItem {
                _ = deck.rebuildOutputGraph()
            }
            CodaChainLog.info(category: CodaChainLog.engineCategory,
                              message: "音频路由变化，输出图已重建",
                              runCategory: .playback)
        }
        rebuildTask = task
        await task.value
        rebuildTask = nil
    }

    /// Ramps the active deck's gain to zero over `duration`
    /// following `curve` (20 ms steps), then calls `completion`.
    /// A new fade supersedes a running one.
    func fadeOutActiveDeck(duration: TimeInterval, curve: AutoMixFadeCurve,
                           completion: @escaping @MainActor () -> Void) {
        fadeGeneration += 1
        let generation = fadeGeneration
        fadeTask?.cancel()
        // The playing deck is the active one under either driver:
        // this engine's role swap, or the AutoMix017 controller's.
        let deck = decks.first { $0.state == .playing } ?? activeDeck
        let startGain = deck.volume
        guard duration > 0, startGain > 0 else {
            deck.volume = 0
            completion()
            return
        }
        fadeTask = Task { @MainActor [weak self, weak deck] in
            let steps = max(Int(duration / 0.02), 1)
            for step in 1...steps {
                try? await Task.sleep(nanoseconds: 20_000_000)
                guard let self, let deck, generation == self.fadeGeneration,
                      !Task.isCancelled else { return }
                let t = Double(step) / Double(steps)
                let remaining: Double
                switch curve {
                case .linear: remaining = 1 - t
                case .equalPower: remaining = cos(t * .pi / 2)
                case .smooth: remaining = 1 - (3 * t * t - 2 * t * t * t)
                }
                deck.volume = startGain * Float(remaining)
            }
            guard let self, generation == self.fadeGeneration else { return }
            deck?.volume = 0
            completion()
        }
    }

    // MARK: Load

    /// Loads `url` on the primary deck. Returns true once audio
    /// is playing (or paused at `initialPosition` when
    /// `autoplay` is false). `extendedBuffer` selects the long
    /// decoded-buffer target from settings. With `track` and
    /// `requestedQuality` set, streamed bytes mirror into the
    /// music cache. A parser/codec failure retries once through
    /// the whole-file download before reporting failure.
    @discardableResult
    func load(url: URL, headers: [String: String] = [:],
              initialPosition: TimeInterval = 0, extendedBuffer: Bool = false,
              track: Track? = nil, requestedQuality: AudioQuality? = nil,
              servedQuality: String? = nil, providerLabel: String? = nil,
              sourceLabel: String? = nil, platform: String? = nil,
              autoplay: Bool = true, referenceDuration: TimeInterval = 0) async -> Bool {
        loadGeneration += 1
        let generation = loadGeneration
        fadeGeneration += 1
        fadeTask?.cancel()
        loadInProgress = true
        heldFailure = nil
        defer {
            loadInProgress = false
            if let heldFailure {
                self.heldFailure = nil
                onEvent?(.failed(heldFailure))
            }
        }
        discardIncoming()
        self.referenceDuration = track?.duration ?? referenceDuration
        lastKnownPosition = initialPosition
        pendingSeekTarget = initialPosition > 0 ? initialPosition : nil

        let deck = activeDeck
        applyDeckPose(.primary)
        applySpectrumSink()
        await installWriter(role: .primary, track: track, url: url,
                            requestedQuality: requestedQuality, servedQuality: servedQuality,
                            providerLabel: providerLabel, sourceLabel: sourceLabel,
                            platform: platform)
        guard generation == loadGeneration else { return false }

        let buffer = extendedBuffer ? settings.extendedBufferDuration : settings.bufferDuration
        let identifier = track?.playbackKey
        var ok = await deck.load(url, identifier: identifier, headers: headers,
                                 startAt: initialPosition, autoplay: autoplay,
                                 bufferDuration: buffer, startTimeout: settings.startTimeout)
        guard generation == loadGeneration else { return false }

        if !ok, !url.isFileURL, Self.playsAsWholeFile(deck.error) {
            // The address answered but the streaming parser could
            // not read it: the whole file usually plays.
            CodaChainPlaybackDiagnostics.note(
                "load \(identifier ?? url.host ?? "stream") downloading whole file after: \(String(describing: deck.error))")
            if let file = try? await CodaChainWholeFileDownload.fetch(url, headers: headers, settings: settings),
               generation == loadGeneration {
                ok = await deck.load(file, identifier: identifier, headers: [:],
                                     startAt: initialPosition, autoplay: autoplay,
                                     bufferDuration: buffer, startTimeout: settings.startTimeout)
            }
        }
        if ok {
            heldFailure = nil
            applyDeckPose(.primary)
            if let time = deck.currentPlaybackTime { lastKnownPosition = time }
        }
        return ok
    }

    /// Whether a failed stream can still play once the whole file
    /// is downloaded (Coda `StreamAttempts.playsAsWholeFile`):
    /// the address answered, but the parser could not read it.
    /// Network failures and refusals are not: those move on to
    /// the next source.
    static func playsAsWholeFile(_ error: Error?) -> Bool {
        guard let error = error as? CodaChainAudioPlayerError else { return false }
        switch error {
        case .streamParseBytesFailure, .codecError: return true
        case .audioSystemError(let system):
            if case .fileStreamError = system { return true }
            return false
        case .dataNotFound, .networkError, .other: return false
        }
    }

    // MARK: Transport

    func play() { activeDeck.play() }

    func pause() { activeDeck.pause() }

    func seek(to seconds: TimeInterval) {
        pendingSeekTarget = max(seconds, 0)
        lastKnownPosition = max(seconds, 0)
        activeDeck.seek(to: seconds)
    }

    /// User playback rate (0.5...2 in practice). Applies to both
    /// decks so a mid-overlap change keeps their beat grids
    /// aligned; AutoMix tempo factors ride on top per deck.
    func setRate(_ rate: Float) {
        userRate = rate
        applyDeckPose(.primary)
        applyDeckPose(.incoming)
    }

    /// User volume 0...1. Deck gains (transition + loudness)
    /// multiply under it; see `setDeckGain`.
    func setVolume(_ volume: Float) {
        userVolume = min(max(volume, 0), 1)
        applyDeckPose(.primary)
        applyDeckPose(.incoming)
    }

    var volume: Float { userVolume }
    var rate: Float { userRate }

    /// Drops both decks and their cache writers; the engine
    /// returns to idle.
    func stop() {
        loadGeneration += 1
        fadeGeneration += 1
        fadeTask?.cancel()
        for role in [DeckRole.primary, .incoming] {
            writers[role]?.cancel()
            writers[role] = nil
            deck(for: role).httpDataSink = nil
            deck(for: role).clear()
        }
        pendingSeekTarget = nil
        lastKnownPosition = 0
        onEvent?(.stateChanged(.idle))
    }

    // MARK: Position / state

    var state: CodaChainDeckState { activeDeck.state }
    var isPlaying: Bool { activeDeck.state == .playing }
    var hasCurrentItem: Bool { activeDeck.hasCurrentItem }
    var currentError: Error? { activeDeck.error }

    /// Media position of the audible output. While a seek is in
    /// flight the deck reports no position; the seek target
    /// stands in, then the last settled position.
    var currentTime: TimeInterval {
        activeDeck.currentPlaybackTime ?? pendingSeekTarget ?? lastKnownPosition
    }

    var duration: TimeInterval {
        activeDeck.playbackDuration(referenceDuration: referenceDuration) ?? referenceDuration
    }

    // MARK: Dual deck (AutoMix preparation)

    /// Loads the incoming track on the standby deck, muted and
    /// paused at `startAt` once ready. Nothing is audible until
    /// `adoptIncoming()` (or the AutoMix017 controller drives the
    /// decks directly). Returns true when the incoming deck is
    /// ready to enter.
    @discardableResult
    func prepareIncoming(url: URL, headers: [String: String] = [:],
                         startAt: TimeInterval = 0,
                         track: Track? = nil, requestedQuality: AudioQuality? = nil,
                         servedQuality: String? = nil, providerLabel: String? = nil,
                         sourceLabel: String? = nil, platform: String? = nil,
                         referenceDuration: TimeInterval = 0) async -> Bool {
        let deck = standbyDeck
        incomingReferenceDuration = track?.duration ?? referenceDuration
        transitionGains[.incoming] = 0
        deck.volume = 0
        deck.setPlaybackRate(userRate * (tempoFactors[.incoming] ?? 1))
        deck.sampleSink = nil
        await installWriter(role: .incoming, track: track, url: url,
                            requestedQuality: requestedQuality, servedQuality: servedQuality,
                            providerLabel: providerLabel, sourceLabel: sourceLabel,
                            platform: platform)
        let ok = await deck.load(url, identifier: track?.playbackKey, headers: headers,
                                 startAt: startAt, autoplay: false,
                                 bufferDuration: settings.bufferDuration,
                                 startTimeout: settings.startTimeout)
        if ok {
            deck.volume = 0
            onEvent?(.incomingReady)
        }
        return ok
    }

    /// Hands playback to the prepared incoming deck: roles swap,
    /// the spectrum feed and user pose move with it, and the old
    /// primary becomes the (cleared) standby.
    func adoptIncoming() {
        let oldPrimary = activeDeck
        let wasPlaying = oldPrimary.state == .playing
        activeIndex = 1 - activeIndex
        let newPrimary = activeDeck
        // Transition poses swap with the decks: what was the
        // incoming gain/tempo is now the primary's.
        transitionGains = [.primary: transitionGains[.incoming] ?? 1,
                           .incoming: 0]
        tempoFactors = [.primary: tempoFactors[.incoming] ?? 1,
                        .incoming: 1]
        referenceDuration = incomingReferenceDuration
        // The incoming writer follows its deck into the primary
        // role; the old primary's writer is retired with its deck.
        writers[.primary]?.cancel()
        writers[.primary] = writers[.incoming]
        writers[.incoming] = nil
        oldPrimary.sampleSink = nil
        oldPrimary.httpDataSink = nil
        oldPrimary.clear()
        applyDeckPose(.primary)
        applySpectrumSink()
        if wasPlaying { newPrimary.play() }
        if let time = newPrimary.currentPlaybackTime { lastKnownPosition = time }
        onEvent?(.stateChanged(newPrimary.state))
    }

    func discardIncoming() {
        writers[.incoming]?.cancel()
        writers[.incoming] = nil
        if decks.count >= 2 {
            standbyDeck.httpDataSink = nil
            standbyDeck.clear()
        }
    }

    var incomingIsReady: Bool { decks.count >= 2 && standbyDeck.isReady }
    var incomingCurrentTime: TimeInterval? {
        decks.count >= 2 ? standbyDeck.currentPlaybackTime : nil
    }
    var incomingDuration: TimeInterval? {
        guard decks.count >= 2 else { return nil }
        return standbyDeck.playbackDuration(referenceDuration: incomingReferenceDuration)
            ?? (incomingReferenceDuration > 0 ? incomingReferenceDuration : nil)
    }

    // MARK: Frame-level AutoMix injection

    /// Transition gain for one deck (linear, 0...2 before the
    /// user volume multiplies under it). Safe to call on the
    /// automation tick: it writes mixer/EQ gains only.
    func setDeckGain(_ role: DeckRole, gain: Float) {
        transitionGains[role] = min(max(gain, 0), 2)
        applyDeckPose(role)
    }

    func deckGain(_ role: DeckRole) -> Float { transitionGains[role] ?? 1 }

    /// Tempo bend for one deck, multiplied over the user rate.
    func setDeckTempoFactor(_ role: DeckRole, factor: Float) {
        tempoFactors[role] = factor
        applyDeckPose(role)
    }

    /// Transition EQ (bass swap / exit / entry), gains in dB.
    func setDeckEQ(_ role: DeckRole, low: Float, mid: Float, high: Float) {
        deck(for: role).setAutoMixEqualizer(lowGain: low, midGain: mid, highGain: high)
    }

    func resetDeckEQ(_ role: DeckRole) {
        deck(for: role).resetAutoMixEqualizer()
    }

    /// Applies one automation tick to both decks.
    func applyAutoMixFrame(_ frame: AutoMixFrame) {
        setDeckGain(.primary, gain: frame.primaryGain)
        setDeckGain(.incoming, gain: frame.incomingGain)
        setDeckTempoFactor(.primary, factor: frame.primaryTempoFactor)
        setDeckTempoFactor(.incoming, factor: frame.incomingTempoFactor)
        setDeckEQ(.primary, low: frame.primaryEQ.low, mid: frame.primaryEQ.mid, high: frame.primaryEQ.high)
        setDeckEQ(.incoming, low: frame.incomingEQ.low, mid: frame.incomingEQ.mid, high: frame.incomingEQ.high)
    }

    /// Returns both decks to the transparent pose (unity gains
    /// and bends, flat EQ) after a transition settles.
    func resetAutoMixPose() {
        applyAutoMixFrame(AutoMixFrame())
    }

    // MARK: Frame filters / spectrum

    /// Mounts an observation tap (spectrum, metering) on both
    /// decks. Taps cannot alter audio; see `effectNodeFactory`
    /// for audible processing.
    func addFrameFilter(name: String, filter: @escaping CodaChainFilterCallback) {
        _ = activeDeck
        _ = standbyDeck
        for deck in decks { deck.addFrameFilter(name: name, filter: filter) }
    }

    func removeFrameFilter(name: String) {
        for deck in decks { deck.removeFrameFilter(name: name) }
    }

    /// Feeds Cyanic's spectrum analyzer from the active deck
    /// (`AudioSpectrum.makeEngineTapFeed`, the same feed the
    /// current engine chain installs as a tap).
    func attachCyanicSpectrumFeed() {
        spectrumSink = AudioSpectrum.shared.makeEngineTapFeed()
    }

    // MARK: Private

    private func applyDeckPose(_ role: DeckRole) {
        let deck = deck(for: role)
        deck.volume = userVolume * (transitionGains[role] ?? 1)
        deck.setPlaybackRate(userRate * (tempoFactors[role] ?? 1))
    }

    private func applySpectrumSink() {
        guard !decks.isEmpty else { return }
        activeDeck.sampleSink = spectrumSink
        if decks.count >= 2 { standbyDeck.sampleSink = nil }
    }

    private func installWriter(role: DeckRole, track: Track?, url: URL,
                               requestedQuality: AudioQuality?, servedQuality: String?,
                               providerLabel: String?, sourceLabel: String?,
                               platform: String?) async {
        writers[role]?.cancel()
        writers[role] = nil
        let deck = deck(for: role)
        deck.httpDataSink = nil
        guard let track, let requestedQuality else { return }
        let writer = await CodaChainStreamingAudioCacheWriter.make(
            track: track, url: url, requestedQuality: requestedQuality,
            servedQuality: servedQuality, providerLabel: providerLabel,
            sourceLabel: sourceLabel, platform: platform, settings: settings)
        guard let writer else { return }
        writers[role] = writer
        deck.httpDataSink = { chunk in writer.receive(chunk) }
    }
}
