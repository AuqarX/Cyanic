// SPDX-License-Identifier: GPL-3.0-only
// Ported from Coda 0.1.7 (commit 1e8deb6), Sources/Coda/Core/Player/AutoMix/AudioPlaybackEngine.swift
// Adapted for Cyanic's CodaChain playback chain: playbackKey identity,
// CodaChainEngine facade decks, Cyanic settings keys, build-145 parity
// additions (see AutoMix017ParityNotes in the integration report).
//
// Cyanic adaptation: Coda's `AudioPlaybackEngine` owned two concrete
// `AudioPlaybackDeck`s. Here the same engine surface sits on the
// `CodaChainEngineFacade` contract (see CodaChainEngineFacade.swift):
// decks come from the facade, identifiers are Cyanic `playbackKey`
// strings, and the Coda-specific stream-cache/spectrum sinks are
// gone — caching and spectrum tapping are facade responsibilities
// in the CodaChain, so `prepareAutoMix` no longer takes sinks.

@preconcurrency import AVFoundation
import Foundation

/// Shared 1-second wake grid (fix203): in the background
/// the position ticker, the AutoMix hand-over clock and
/// lyric sampling sleep to whole-second boundaries of the
/// monotonic uptime clock, so their wakeups coalesce into
/// one per second instead of three unrelated phases
/// (~1.8 wakes/s combined before). Boundaries are
/// absolute, so any phase slip self-corrects on the next
/// sleep.
enum WakeBeatGrid {
    /// Seconds until the next whole-second uptime
    /// boundary, in (0, 1].
    static func delayToNextBeat() -> TimeInterval {
        let now = ProcessInfo.processInfo.systemUptime
        let fraction = now - now.rounded(.down)
        return max(fraction == 0 ? 1 : 1 - fraction, 0.02)
    }

    /// Seconds until the next `interval`-second uptime
    /// boundary, in (0, interval] (fix249: the AutoMix
    /// hand-over clock sleeps on a 5 s grid while
    /// backgrounded with nothing prepared / not
    /// playing; 5 s boundaries are also 1 s beat
    /// boundaries, so the wake still coalesces with
    /// the position ticker).
    static func delayToNextBeat(multipleOf interval: TimeInterval) -> TimeInterval {
        let now = ProcessInfo.processInfo.systemUptime
        let remainder = now.truncatingRemainder(dividingBy: interval)
        return max(remainder == 0 ? interval : interval - remainder, 0.02)
    }

    /// `delay` rounded up so the wake lands on a beat
    /// boundary: never earlier than requested, at most
    /// one second later.
    static func ceilToBeat(_ delay: TimeInterval) -> TimeInterval {
        let now = ProcessInfo.processInfo.systemUptime
        let boundary = (now + delay).rounded(.up)
        return max(boundary - now, 0.05)
    }
}

/// Two `CodaChainDeck`s behind an `AutoMixDeckTransitionController`.
/// Everything the player does to "the deck" goes to whichever deck
/// is active; AutoMix loads the other one and hands playback over
/// to it.
///
/// The active deck's callbacks are the player's. The standby deck
/// reports only to the transition controller, so a song being
/// prepared can neither end nor fail the song that is playing.
@MainActor
final class AutoMix017Engine {
    // MARK: Active-deck callbacks (the player's)

    var onStateChanged: (() -> Void)?
    var onSeekCompleted: (() -> Void)?
    var onEnded: (() -> Void)?
    var onFailure: ((Error) -> Void)?

    // MARK: AutoMix callbacks

    var onAutoMixTransitionBegan: ((String, AutoMixTransitionPlan) -> Void)?
    var onAutoMixTransitionProgress: ((Double) -> Void)?
    /// The incoming deck now carries playback (transition midpoint).
    var onAutoMixPlaybackHandoff: ((String) -> Void)?
    var onAutoMixTransitionCompleted: ((String) -> Void)?
    var onAutoMixPreparationFailed: ((String, Error) -> Void)?

    /// The facade this engine drives (route rebuilds, single-deck
    /// fallback fades and the master limiter live there).
    let facade: CodaChainEngineFacade

    private let controller: AutoMixDeckTransitionController
    private var wantsPlayback = false
    private var clockTask: Task<Void, Never>?
    private var outputVolume: Float = 1
    /// fix203: background beat-grid alignment for the
    /// hand-over clock, driven by PlayerService's
    /// lifecycle observers. Foreground timing is
    /// unchanged; fix249 restarts the clock on a flip
    /// so no in-flight sleep keeps a stale deadline.
    private var backgroundBeatAligned = false

    func setBackgroundBeatAligned(_ aligned: Bool) {
        guard aligned != backgroundBeatAligned else { return }
        backgroundBeatAligned = aligned
        // fix249: a lifecycle flip must not leave the
        // clock in a stale sleep — backgrounded it may
        // be mid 1 s beat when it should drop to the
        // 5 s idle grid, foregrounded it may be mid
        // 5 s grid when the 1 s cadence resumes.
        // Restarting ticks once immediately (the tick's
        // startIfNeeded only fires a transition that
        // is actually due) and re-derives the sleep
        // from the new alignment; the seam sleep math
        // is unchanged.
        if clockTask != nil { restartClock() }
    }

    private var decks: [CodaChainDeck] { controller.decks }
    private var activeDeck: CodaChainDeck { controller.activeDeck }

    init(facade: CodaChainEngineFacade) {
        self.facade = facade
        controller = AutoMixDeckTransitionController(facade: facade)
        facade.setMasterLimiter(.shipped)
        bindDecks()
        bindController()
    }

    deinit { clockTask?.cancel() }

    // MARK: Active deck

    var state: CodaChainDeckState { activeDeck.state }
    var itemID: UUID? { activeDeck.itemID }
    var identifier: String? { activeDeck.identifier }
    var error: Error? { activeDeck.error }
    var hasCurrentItem: Bool { activeDeck.hasCurrentItem }
    var isReady: Bool { activeDeck.isReady }
    var sourceURL: URL? { activeDeck.sourceURL }
    var channelCount: AVAudioChannelCount { activeDeck.channelCount }
    var currentPlaybackTime: TimeInterval? { activeDeck.currentPlaybackTime }

    func playbackDuration(referenceDuration: TimeInterval) -> TimeInterval? {
        activeDeck.playbackDuration(referenceDuration: referenceDuration)
    }

    var rate: Float {
        get { activeDeck.rate }
        set {
            if newValue == 0 {
                pause()
            } else {
                wantsPlayback = true
                activeDeck.rate = newValue
                startClock()
            }
        }
    }

    var volume: Float {
        get { outputVolume }
        set {
            outputVolume = newValue
            controller.setVolume(Double(newValue))
        }
    }

    func load(_ source: URL, identifier: String? = nil, headers: [String: String] = [:],
              startAt: TimeInterval = 0, autoplay: Bool = false, bufferDuration: TimeInterval = 8,
              startTimeout: TimeInterval? = nil) async -> Bool {
        controller.cancel(wantsPlayback: false)
        applySampleSink()
        wantsPlayback = autoplay
        startClock()
        return await activeDeck.load(source, identifier: identifier, headers: headers,
                                     startAt: startAt, autoplay: autoplay,
                                     bufferDuration: bufferDuration, startTimeout: startTimeout)
    }

    // MARK: Sinks and gain staging

    /// Spectrum/metering sink, kept on whichever deck is active:
    /// assigned to the active deck now and moved at hand-over, so
    /// the feed never doubles during an overlap.
    var sampleSink: ((AVAudioPCMBuffer) -> Void)? {
        didSet { applySampleSink() }
    }

    private func applySampleSink() {
        for deck in decks {
            deck.sampleSink = deck === activeDeck ? sampleSink : nil
        }
    }

    /// Installs the streaming-cache mirror sink on the active
    /// deck. The deck's player reads it at load time, so call
    /// before `load`.
    func installActiveHTTPSink(_ sink: ((CodaChainHTTPAudioDataChunk) -> Void)?) {
        activeDeck.httpDataSink = sink
    }

    /// Installs the streaming-cache mirror sink on the standby
    /// deck, ahead of `prepareAutoMix` loading the incoming song.
    func installStandbyHTTPSink(_ sink: ((CodaChainHTTPAudioDataChunk) -> Void)?) {
        controller.standbyDeck.httpDataSink = sink
    }

    /// Whole-song loudness trim for the active deck (dB toward
    /// the house level; positive boosts, negative cuts). The
    /// transition staging carries its own trims for the overlap.
    func setActiveDeckTrimDB(_ db: Double) {
        controller.setActiveDeckTrimDB(db)
    }

    func play() {
        wantsPlayback = true
        activeDeck.play()
        controller.resumeIncomingIfNeeded()
        startClock()
    }

    func pause() {
        wantsPlayback = false
        controller.pauseAll()
        // Paused: the hand-over clock has nothing to poll
        // (heat fix H01). play()/load() restart it.
        stopClock()
    }

    func seek(to seconds: TimeInterval) {
        cancelAutoMix()
        activeDeck.seek(to: seconds)
    }

    /// Seeks the active deck *without* dropping a prepared
    /// transition — the audition path (item ⑫) re-arms preparation
    /// itself after the seek lands.
    func seekPreservingAutoMix(to seconds: TimeInterval) {
        activeDeck.seek(to: seconds)
    }

    /// Drops both decks; the next load starts on a clean engine.
    func clear() {
        wantsPlayback = false
        controller.reset()
        stopClock()
    }

    // MARK: AutoMix

    var hasPreparedAutoMix: Bool { controller.hasPreparedTransition }
    var isTransitionActive: Bool { controller.isTransitionActive }

    func prepareAutoMix(_ source: AutoMix017PlaybackSource, identifier: String,
                        plan: AutoMixTransitionPlan,
                        staging: AutoMix017GainStaging,
                        seamCompensation: TimeInterval,
                        eqEnabled: Bool) async {
        await controller.prepare(source, identifier: identifier, plan: plan,
                                 staging: staging,
                                 seamCompensation: seamCompensation,
                                 eqEnabled: eqEnabled)
        // A transition is now prepared: wake the
        // hand-over clock to fire it (H01; fix249:
        // restart rather than start — the clock may
        // be asleep on the 5 s background idle grid,
        // and a seam inside that window must not wait
        // it out).
        restartClock()
        controller.startIfNeeded(wantsPlayback: wantsPlayback)
    }

    func cancelAutoMix() { controller.cancel(wantsPlayback: wantsPlayback) }

    /// Single-deck fallback fade (item ⑤), delegated to the facade.
    func fadeOutActiveDeck(duration: TimeInterval, curve: AutoMixFadeCurve,
                           completion: @escaping @MainActor () -> Void) {
        facade.fadeOutActiveDeck(duration: duration, curve: curve, completion: completion)
    }

    /// Route-change rebuild (item ⑪), delegated to the facade.
    func rebuildForRouteChange() async {
        await facade.rebuildForRouteChange()
    }

    func setMasterLimiter(_ settings: AutoMix017LimiterSettings) {
        facade.setMasterLimiter(settings)
    }

    // MARK: Wiring

    /// Polls the hand-over start the way MeloX's engine clock does: the
    /// transition begins on the first tick past the plan's start time.
    ///
    /// Heat fix H01: the loop used to wake the main actor
    /// every 100 ms for the whole song, paused and in the
    /// background included. It now stops outright when
    /// playback is not running (pause()/clear() cancel it;
    /// play()/load() restart it) and, while playing with
    /// no transition prepared, sleeps in 1 s steps
    /// (fix249: 5 s grid in the background, woken by
    /// prepare / deck-playing restarts); with
    /// a transition prepared it sleeps until just before
    /// the plan's start point, then polls tightly so the
    /// seam still lands on the first tick past it.
    private func startClock() {
        guard clockTask == nil else { return }
        clockTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                EnergyDiagnostics.shared.noteAutoMixClockTick()
                switch self.activeDeck.state {
                case .playing:
                    self.controller.startIfNeeded(
                        wantsPlayback: self.wantsPlayback)
                case .loading, .ready:
                    break
                case .idle, .paused, .ended, .failed:
                    // A load with autoplay intent passes
                    // through these states before it plays;
                    // only stop when playback is not wanted
                    // (pause/end/failure clear wantsPlayback
                    // and also stop the clock directly).
                    guard !self.wantsPlayback else { break }
                    self.clockTask = nil
                    return
                }
                let delay = self.clockDelay()
                do {
                    try await Task.sleep(
                        nanoseconds: UInt64(delay * 1_000_000_000))
                } catch { return }
            }
        }
    }

    private func stopClock() {
        clockTask?.cancel()
        clockTask = nil
    }

    /// fix249: cancel any in-flight clock sleep and
    /// tick immediately. Main-actor confined like the
    /// clock itself, so the cancelled task can only be
    /// suspended in its sleep (which then throws) —
    /// it cannot run another tick body after the
    /// restart, and its catch path does not clear the
    /// new task reference.
    private func restartClock() {
        stopClock()
        startClock()
    }

    /// Sleep until the next clock check is due. The 1 s
    /// cap bounds drift from rate changes and seeks
    /// (a seek cancels the prepared transition anyway);
    /// the tight 20 ms poll only covers the last
    /// fraction of a second before the seam, matching
    /// the old loop's start accuracy there.
    ///
    /// fix203 background grid: steady-state sleeps land
    /// on the shared 1 s beat (`WakeBeatGrid`) so this
    /// clock wakes together with the position ticker
    /// and lyric sampling. The seam path is untouched:
    /// a grid sleep never extends past (seam − 0.1 s),
    /// so the 20 ms tight poll still owns the last
    /// fraction and the transition starts on the same
    /// tick as before — dual-deck seam timing error
    /// stays at the old ≤ 20 ms, not the ≤ 1 s the
    /// grid would otherwise allow. The loading recheck
    /// rides the 5 s grid in the background (fix249):
    /// `load` cancels any prepared transition,
    /// `prepareAutoMix` restarts the clock and calls
    /// `startIfNeeded` immediately, and the deck
    /// reporting `.playing` restarts it too, so the
    /// longer recheck cannot miss a seam (a prepared
    /// start is position-based and cannot pass while
    /// the deck is not playing).
    private func clockDelay() -> TimeInterval {
        guard activeDeck.state == .playing else {
            // fix223 item X2: not playing (loading, or a
            // deck-side stall with playback still wanted)
            // — recheck at 1 s, not 0.25 s. Nothing can
            // be due while the deck is not playing (a
            // prepared start is position-based), and the
            // state-change binding restarts the clock the
            // moment the deck reports `.playing`, so the
            // recheck never delays a seam. A plain
            // pause stops the clock outright in
            // `pause()`; this branch only covers the
            // wanted-but-not-yet-playing window.
            // fix249: backgrounded, that recheck drops
            // to the 5 s grid — the deck-playing restart
            // is the wake path, not the poll.
            return backgroundBeatAligned
                ? WakeBeatGrid.delayToNextBeat(multipleOf: 5)
                : 1.0
        }
        guard let until = controller.secondsUntilPreparedStart else {
            // fix249: playing with nothing prepared —
            // backgrounded, sleep on the 5 s grid;
            // prepareAutoMix restarts the clock the
            // moment a transition exists, so no seam
            // waits out the grid. An active transition
            // (or a prepared one whose position is not
            // readable yet) also lands here via the nil
            // above: hasPreparedTransition keeps those
            // on the old 1 s beat, seam path untouched.
            if backgroundBeatAligned, !controller.hasPreparedTransition {
                return WakeBeatGrid.delayToNextBeat(multipleOf: 5)
            }
            return backgroundBeatAligned ? WakeBeatGrid.delayToNextBeat() : 1.0
        }
        if until <= 0 { return 0.02 }
        let rate = Double(activeDeck.rate)
        let wallUntil = rate > 0 ? until / rate : until
        if wallUntil <= 0.25 { return 0.02 }
        let seamSleep = min(max(wallUntil - 0.1, 0.05), 1.0)
        guard backgroundBeatAligned else { return seamSleep }
        return min(WakeBeatGrid.delayToNextBeat(), seamSleep)
    }

    private func isActive(_ deck: CodaChainDeck) -> Bool { deck === activeDeck }

    private func bindDecks() {
        for (index, deck) in decks.enumerated() {
            deck.onStateChanged = { [weak self, weak deck] in
                guard let self, let deck, self.isActive(deck) else { return }
                // fix223 item X2: a deck that reaches
                // `.playing` without a play()/load() call
                // (stall recovery, rate restore) revives
                // the hand-over clock immediately instead
                // of waiting out the not-playing recheck.
                // fix249: restart rather than start — the
                // clock may be asleep on the 5 s
                // background idle grid (not-playing or
                // nothing-prepared), and the first
                // playing tick must re-derive the seam
                // sleep now; the tight 20 ms seam poll
                // then takes over, so seam timing is
                // unchanged. State transitions into
                // `.playing` fire once per entry, so the
                // restart cannot spin.
                if deck.state == .playing, self.wantsPlayback {
                    self.restartClock()
                    self.controller.startIfNeeded(
                        wantsPlayback: self.wantsPlayback)
                }
                self.onStateChanged?()
            }
            deck.onSeekCompleted = { [weak self, weak deck] in
                guard let self, let deck, self.isActive(deck) else { return }
                self.onSeekCompleted?()
            }
            deck.onEnded = { [weak self, weak deck] in
                guard let self, let deck else { return }
                if self.controller.finishIfOutgoingEnded(at: index, wantsPlayback: self.wantsPlayback) { return }
                guard self.isActive(deck) else { return }
                self.wantsPlayback = false
                self.stopClock()
                self.onEnded?()
            }
            deck.onFailure = { [weak self, weak deck] error in
                guard let self, let deck else { return }
                if self.isActive(deck) {
                    self.wantsPlayback = false
                    self.controller.pauseAll()
                    self.stopClock()
                    self.onFailure?(error)
                } else {
                    self.controller.failPrepared(on: index, error: error)
                }
            }
        }
    }

    private func bindController() {
        controller.onTransitionBegan = { [weak self] identifier, plan in
            self?.onAutoMixTransitionBegan?(identifier, plan)
        }
        controller.onTransitionProgress = { [weak self] in self?.onAutoMixTransitionProgress?($0) }
        controller.onPlaybackHandoff = { [weak self] identifier in
            guard let self else { return }
            // The spectrum feed follows the deck that now carries
            // playback.
            self.applySampleSink()
            self.onAutoMixPlaybackHandoff?(identifier)
            self.onStateChanged?()
        }
        controller.onTransitionCompleted = { [weak self] identifier in
            guard let self else { return }
            self.onAutoMixTransitionCompleted?(identifier)
            self.onStateChanged?()
        }
        controller.onPreparationFailed = { [weak self] identifier, error in
            self?.onAutoMixPreparationFailed?(identifier, error)
        }
        controller.onSeamMeasured = { [weak self] measurement in
            self?.onSeamMeasured?(measurement)
        }
    }

    /// Seam latency measurement from the last transition (item ③);
    /// the coordinator folds it into the calibration store.
    var onSeamMeasured: ((AutoMix017SeamMeasurement) -> Void)?
}

/// One transition's seam measurement: the incoming deck's position
/// error against its tempo-envelope expectation, sampled before
/// hand-over (head) and at completion (tail).
struct AutoMix017SeamMeasurement: Sendable {
    var headErrorSeconds: TimeInterval?
    var tailErrorSeconds: TimeInterval?
    var appliedCompensationSeconds: TimeInterval
    var planConfidence: Double?
}
