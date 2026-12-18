// SPDX-License-Identifier: GPL-3.0-only
// Ported from Coda 0.1.7 (commit 1e8deb6), Sources/Coda/Core/Player/AutoMix/AutoMixDeckTransitionController.swift
// Adapted for Cyanic's CodaChain playback chain: playbackKey identity,
// CodaChainEngine facade decks, Cyanic settings keys, build-145 parity
// additions (see AutoMix017ParityNotes in the integration report).
@preconcurrency import AVFoundation
import Foundation

enum AutoMixPreparationError: LocalizedError {
    case itemFailed(Error?)

    var errorDescription: String? {
        switch self {
        case .itemFailed(let error):
            error?.localizedDescription
                ?? String(localized: "下一首歌曲预载失败。")
        }
    }
}

@MainActor
final class AutoMixDeckTransitionController {
    var onTransitionBegan:
        ((String, AutoMixTransitionPlan) -> Void)?
    var onTransitionProgress: ((Double) -> Void)?
    var onPlaybackHandoff: ((String) -> Void)?
    var onTransitionCompleted: ((String) -> Void)?
    var onPreparationFailed:
        ((String, Error) -> Void)?
    var onActiveDeckChanged: (() -> Void)?
    /// Seam latency measurement (build-145 item ③).
    var onSeamMeasured: ((AutoMix017SeamMeasurement) -> Void)?

    let decks: [CodaChainDeck]
    private(set) var activeDeckIndex = 0

    private struct PreparedTransition {
        let identifier: String
        let deckIndex: Int
        let itemID: UUID
        let plan: AutoMixTransitionPlan
        let staging: AutoMix017GainStaging
        let seamCompensation: TimeInterval
        let eqEnabled: Bool
    }

    private final class ActiveTransition {
        let identifier: String
        let outgoingDeckIndex: Int
        let incomingDeckIndex: Int
        let plan: AutoMixTransitionPlan
        let outgoingStartPosition:
            TimeInterval
        let incomingStartPosition:
            TimeInterval
        let staging: AutoMix017GainStaging
        let seamCompensation: TimeInterval
        let eqEnabled: Bool
        var hasHandedOff = false
        /// Incoming position error samples (item ③): the last
        /// pre-hand-over sample is the head measurement.
        var headErrorSeconds: TimeInterval?
        var tailErrorSeconds: TimeInterval?
        var lastProgress = 0.0
        var lastPublishedProgress = 0.0
        /// Per-deck progress, tracked separately so one
        /// deck's position going missing (or freezing)
        /// cannot freeze the other's: completion is judged
        /// per deck (see `shouldFinish`), while the
        /// displayed progress stays the lesser of the two.
        var lastOutgoingProgress = 0.0
        var lastIncomingProgress = 0.0
        /// Wall-clock anchor (`systemUptime`) for the
        /// overrun arm of `shouldFinish`.
        let startedUptime: TimeInterval

        init(
            identifier: String,
            outgoingDeckIndex: Int,
            incomingDeckIndex: Int,
            plan: AutoMixTransitionPlan,
            outgoingStartPosition:
                TimeInterval,
            incomingStartPosition:
                TimeInterval,
            staging: AutoMix017GainStaging,
            seamCompensation: TimeInterval,
            eqEnabled: Bool,
            startedUptime: TimeInterval
        ) {
            self.identifier = identifier
            self.outgoingDeckIndex =
                outgoingDeckIndex
            self.incomingDeckIndex =
                incomingDeckIndex
            self.plan = plan
            self.outgoingStartPosition =
                outgoingStartPosition
            self.incomingStartPosition =
                incomingStartPosition
            self.staging = staging
            self.seamCompensation = seamCompensation
            self.eqEnabled = eqEnabled
            self.startedUptime = startedUptime
        }
    }

    private var preparationGeneration = 0
    private var baseVolume: Float = 1
    private var deckGains: [Float] = [1, 0]
    private var preparedTransition:
        PreparedTransition?
    private var activeTransition:
        ActiveTransition?
    private var envelopeTask:
        Task<Void, Never>?
    private var wantsPlayback = false
    /// Per-deck constant trim gains (item ④), linear. The active
    /// deck's trim is set at load time by the player through
    /// `setActiveDeckTrimDB`; the incoming deck's arrives with the
    /// prepared transition's staging.
    private var deckTrimGains: [Float] = [1, 1]
    /// Ride release after hand-over: the incoming deck keeps its
    /// seam ride briefly, then it decays to unity (the ride is a
    /// seam correction, not a whole-song gain).
    private var rideReleaseTask: Task<Void, Never>?
    private var activeRideGain: Float = 1

    var activeDeck: CodaChainDeck {
        decks[activeDeckIndex]
    }

    var isTransitionActive: Bool { activeTransition != nil }

    var hasPreparedTransition: Bool {
        preparedTransition != nil
            || activeTransition != nil
    }

    /// Track-seconds until the prepared transition's start
    /// point (plan start minus seam compensation), or nil
    /// when nothing is prepared. The engine clock sleeps
    /// until just before this instead of polling at 10 Hz
    /// for the whole song (heat fix H01).
    var secondsUntilPreparedStart: TimeInterval? {
        guard activeTransition == nil, let preparedTransition,
              let seconds = activeDeck.currentPlaybackTime else {
            return nil
        }
        return preparedTransition.plan.outgoingStartTime
            - preparedTransition.seamCompensation
            - seconds
    }

    private var standbyDeckIndex: Int {
        activeDeckIndex == 0 ? 1 : 0
    }

    /// The deck the next preparation will load, exposed so the
    /// player can install its streaming-cache mirror sink before
    /// `prepare` runs (the deck's player reads the sink at load).
    var standbyDeck: CodaChainDeck { decks[standbyDeckIndex] }

    init(facade: CodaChainEngineFacade) {
        decks = [facade.makeDeck(), facade.makeDeck()]
        applyOutputVolumes()
    }

    /// Sets the active deck's whole-song loudness trim (item ④).
    /// Called by the player at load time; the incoming deck's
    /// trim arrives with its transition staging.
    func setActiveDeckTrimDB(_ db: Double) {
        deckTrimGains[activeDeckIndex] = AutoMix017Loudness.gain(fromDB: db)
        applyOutputVolumes()
    }

    deinit {
        envelopeTask?.cancel()
    }

    func prepare(
        _ source: AutoMix017PlaybackSource,
        identifier: String,
        plan: AutoMixTransitionPlan,
        staging: AutoMix017GainStaging,
        seamCompensation: TimeInterval,
        eqEnabled: Bool
    ) async {
        guard plan.duration > 0 else { return }
        preparationGeneration += 1
        let generation = preparationGeneration
        clearStandbyDeck()
        let deckIndex = standbyDeckIndex
        let deck = decks[deckIndex]
        deckGains[deckIndex] = 0
        deckTrimGains[deckIndex] =
            AutoMix017Loudness.gain(fromDB: staging.incomingTrimDB)
        applyOutputVolumes()
        let ready = await deck.load(
            source.url, identifier: identifier, headers: source.headers,
            startAt: plan.incomingStartTime,
            autoplay: false,
            bufferDuration: source.bufferDuration,
            startTimeout: source.url.isFileURL ? nil : AutoMix017StreamTimeout.noData
        )
        guard generation == preparationGeneration,
              !Task.isCancelled, activeTransition == nil else { return }
        guard ready, let itemID = deck.itemID else {
            onPreparationFailed?(identifier, AutoMixPreparationError.itemFailed(deck.error))
            return
        }
        preparedTransition = PreparedTransition(
            identifier: identifier, deckIndex: deckIndex, itemID: itemID, plan: plan,
            staging: staging, seamCompensation: seamCompensation, eqEnabled: eqEnabled
        )
        startIfNeeded(wantsPlayback: wantsPlayback)
    }

    func cancel(wantsPlayback: Bool) {
        self.wantsPlayback = wantsPlayback
        preparationGeneration += 1
        envelopeTask?.cancel()
        envelopeTask = nil

        if let activeTransition {
            // Once the incoming deck owns playback, cancelling a fade must
            // retain it rather than returning to the previous song.
            let retainedIndex = activeTransition.hasHandedOff
                ? activeTransition.incomingDeckIndex
                : activeTransition.outgoingDeckIndex
            let discardedIndex = activeTransition.hasHandedOff
                ? activeTransition.outgoingDeckIndex
                : activeTransition.incomingDeckIndex
            activeDeckIndex = retainedIndex
            decks[discardedIndex].clear()
        } else if let preparedTransition {
            decks[
                preparedTransition.deckIndex
            ].clear()
        } else {
            clearStandbyDeck()
        }

        preparedTransition = nil
        activeTransition = nil
        rideReleaseTask?.cancel()
        rideReleaseTask = nil
        activeRideGain = 1
        resetAutoMixEqualizers()
        deckGains = activeDeckIndex == 0
            ? [1, 0]
            : [0, 1]
        activeDeck.rate =
            wantsPlayback ? 1 : 0
        applyOutputVolumes()
        onTransitionProgress?(0)
    }

    func reset() {
        cancel(wantsPlayback: false)
        for deck in decks {
            deck.clear()
        }
        activeDeckIndex = 0
        deckGains = [1, 0]
        applyOutputVolumes()
    }

    func setVolume(_ volume: Double) {
        baseVolume = Float(
            min(max(volume, 0), 1)
        )
        applyOutputVolumes()
    }

    func pauseAll() {
        wantsPlayback = false
        for deck in decks {
            deck.pause()
        }
    }

    func resumeIncomingIfNeeded() {
        wantsPlayback = true
        guard let activeTransition else {
            return
        }
        let progress = currentProgress(
            for: activeTransition
        )
        decks[
            activeTransition.outgoingDeckIndex
        ].rate = outgoingRate(
            for: activeTransition,
            progress: progress
        )
        decks[
            activeTransition.incomingDeckIndex
        ].play(
            atRate:
                incomingRate(
                    for: activeTransition,
                    progress: progress
                )
        )
    }

    func startIfNeeded(wantsPlayback: Bool) {
        self.wantsPlayback = wantsPlayback
        guard activeTransition == nil, let preparedTransition, wantsPlayback,
              decks[preparedTransition.deckIndex].isReady,
              decks[preparedTransition.deckIndex].itemID == preparedTransition.itemID,
              let seconds = activeDeck.currentPlaybackTime,
              seconds >= preparedTransition.plan.outgoingStartTime
                  - preparedTransition.seamCompensation else { return }
        start(preparedTransition)
    }

    func finishIfOutgoingEnded(at deckIndex: Int, wantsPlayback: Bool) -> Bool {
        self.wantsPlayback = wantsPlayback
        guard let activeTransition, activeTransition.outgoingDeckIndex == deckIndex else { return false }
        finish(activeTransition, wantsPlayback: wantsPlayback)
        return true
    }

    private func start(
        _ prepared: PreparedTransition
    ) {
        guard prepared.deckIndex
                == standbyDeckIndex,
              decks[prepared.deckIndex]
                .itemID
                == prepared.itemID else {
            return
        }
        let outgoingPosition =
            activeDeck.currentPlaybackTime
        let incomingPosition =
            decks[prepared.deckIndex]
                .currentPlaybackTime
        let transition = ActiveTransition(
            identifier: prepared.identifier,
            outgoingDeckIndex:
                activeDeckIndex,
            incomingDeckIndex:
                prepared.deckIndex,
            plan: prepared.plan,
            outgoingStartPosition:
                outgoingPosition
                    ?? prepared.plan
                        .outgoingStartTime,
            incomingStartPosition:
                incomingPosition
                    ?? prepared.plan
                        .incomingStartTime,
            staging: prepared.staging,
            seamCompensation: prepared.seamCompensation,
            eqEnabled: prepared.eqEnabled,
            startedUptime:
                ProcessInfo.processInfo.systemUptime
        )
        preparedTransition = nil
        activeTransition = transition
        deckGains[
            transition.outgoingDeckIndex
        ] = 1
        deckGains[
            transition.incomingDeckIndex
        ] = 0
        applyAutoMixEqualizer(
            progress: 0,
            transition: transition
        )
        applyOutputVolumes()
        decks[transition.incomingDeckIndex].play(
                atRate:
                    incomingRate(
                        for: transition,
                        progress: 0
                    )
            )
        onTransitionBegan?(
            transition.identifier,
            transition.plan
        )
        runEnvelope(transition)
    }

    private func runEnvelope(
        _ transition: ActiveTransition
    ) {
        envelopeTask?.cancel()
        envelopeTask = Task {
            @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled,
                  let current =
                    self.activeTransition,
                  current.identifier
                    == transition.identifier {
                let progress =
                    self.currentProgress(
                        for: current
                    )
                let gains =
                    AutoMixFadeEnvelope.gains(
                        at: progress,
                        curve:
                            current.plan.fadeCurve
                    )
                self.deckGains[
                    current.outgoingDeckIndex
                ] = gains.outgoing
                self.deckGains[
                    current.incomingDeckIndex
                ] = gains.incoming
                self.applyAutoMixEqualizer(
                    progress: progress,
                    transition: current
                )
                self.applyOutputVolumes()

                let outgoingPlayer =
                    self.decks[
                        current.outgoingDeckIndex
                    ]
                let incomingPlayer =
                    self.decks[
                        current.incomingDeckIndex
                    ]
                if self.wantsPlayback {
                    outgoingPlayer.rate =
                        self.outgoingRate(
                            for: current,
                            progress: progress
                        )
                    incomingPlayer.rate =
                        self.incomingRate(
                            for: current,
                            progress: progress
                        )
                } else {
                    if outgoingPlayer.rate != 0 {
                        outgoingPlayer.pause()
                    }
                    if incomingPlayer.rate != 0 {
                        incomingPlayer.pause()
                    }
                }
                self.sampleSeamError(current, progress: progress)
                self.publishProgressIfNeeded(
                    progress,
                    transition: current
                )
                self.handoffIfNeeded(current, progress: progress)
                guard self.activeTransition === current else { return }
                // The incoming deck died before taking over:
                // the seam cannot run, so degrade instead of
                // spinning the envelope on a dead deck (the
                // outgoing deck's own failure completes the
                // hand-over instead — see `shouldFinish`).
                if !current.hasHandedOff,
                   self.decks[current.incomingDeckIndex].state == .failed {
                    self.failActiveTransition(
                        current,
                        error: self.decks[current.incomingDeckIndex].error)
                    return
                }
                if self.shouldFinish(current, progress: progress) {
                    self.finish(
                        current,
                        wantsPlayback:
                            self.wantsPlayback
                    )
                    return
                }
                try? await Task.sleep(
                    for: .milliseconds(20)
                )
            }
        }
    }

    private func currentProgress(
        for transition: ActiveTransition
    ) -> Double {
        // Each deck's progress advances on its own clock:
        // a missing position (seek/load window, a deck
        // that stopped reporting) holds that deck's last
        // value instead of freezing both — the old
        // all-or-nothing guard froze the pair at whatever
        // percent the first missing position caught
        // (build-149's stuck 97%), with the envelope
        // spinning forever behind a song already handed
        // over. The displayed progress stays the lesser
        // of the two, so the fade shape is unchanged
        // while both decks report.
        if let outgoingPosition = decks[
            transition.outgoingDeckIndex
        ].currentPlaybackTime {
            transition.lastOutgoingProgress = max(
                transition.lastOutgoingProgress,
                AutoMixTempoEnvelope.progress(
                    forContentDuration:
                        max(
                            outgoingPosition
                                - transition
                                    .outgoingStartPosition,
                            0
                        ),
                    wallClockDuration:
                        transition.plan.duration,
                    startRate: 1,
                    endRate:
                        transition.plan
                            .outgoingEndPlaybackRate
                )
            )
        }
        if let incomingPosition = decks[
            transition.incomingDeckIndex
        ].currentPlaybackTime {
            transition.lastIncomingProgress = max(
                transition.lastIncomingProgress,
                AutoMixTempoEnvelope.progress(
                    forContentDuration:
                        max(
                            incomingPosition
                                - transition
                                    .incomingStartPosition,
                            0
                        ),
                    wallClockDuration:
                        transition.plan.duration,
                    startRate:
                        transition.plan
                            .incomingStartPlaybackRate,
                    endRate: 1
                )
            )
        }
        transition.lastProgress = max(
            transition.lastProgress,
            min(
                max(
                    min(
                        transition.lastOutgoingProgress,
                        transition.lastIncomingProgress
                    ),
                    0
                ),
                1
            )
        )
        return transition.lastProgress
    }

    /// Completion is judged by the hand-over, never by
    /// the displayed percent reaching 100. The displayed
    /// progress is the lesser deck's, and the outgoing
    /// deck is *meant* to stop: a late start (poll
    /// latency, negative seam compensation) or a stream
    /// shorter than its catalog duration leaves it short
    /// of its content end, and its EOF rescue
    /// (`finishIfOutgoingEnded`) depends on the deck's
    /// finish callback passing its entry/reason guards.
    /// Any miss froze the pair below 1 with the incoming
    /// song already playing as the main deck. So: the
    /// outgoing deck reaching a terminal state, or —
    /// once handed over — the incoming deck reaching
    /// its planned content end, completes the
    /// transition; the wall-clock arm bounds a pair
    /// whose decks both froze after the hand-over.
    private func shouldFinish(
        _ transition: ActiveTransition,
        progress: Double
    ) -> Bool {
        if progress >= 1 { return true }
        let outgoingState =
            decks[transition.outgoingDeckIndex].state
        if outgoingState == .ended
            || outgoingState == .failed
            || outgoingState == .idle {
            return true
        }
        guard transition.hasHandedOff else { return false }
        if transition.lastIncomingProgress >= 1 {
            return true
        }
        let elapsed =
            ProcessInfo.processInfo.systemUptime
            - transition.startedUptime
        return elapsed > transition.plan.duration + 2
    }

    /// The incoming deck failed before the hand-over:
    /// retain the outgoing deck (`cancel` keeps it while
    /// `hasHandedOff` is false) and report the
    /// preparation failure, so the coordinator degrades
    /// (fresh-URL retry, then the single-deck fallback)
    /// and the host clears its transition UI. The old
    /// path swallowed this failure entirely —
    /// `failPrepared` only knew prepared transitions —
    /// leaving the envelope spinning on a dead deck.
    private func failActiveTransition(
        _ transition: ActiveTransition,
        error: Error?
    ) {
        guard activeTransition === transition else { return }
        let identifier = transition.identifier
        cancel(wantsPlayback: wantsPlayback)
        onPreparationFailed?(
            identifier,
            AutoMixPreparationError.itemFailed(error)
        )
    }

    private func outgoingRate(
        for transition: ActiveTransition,
        progress: Double
    ) -> Float {
        AutoMixTempoEnvelope.playbackRate(
            at: progress,
            startRate: 1,
            endRate:
                transition.plan
                    .outgoingEndPlaybackRate
        )
    }

    private func incomingRate(
        for transition: ActiveTransition,
        progress: Double
    ) -> Float {
        AutoMixTempoEnvelope.playbackRate(
            at: progress,
            startRate:
                transition.plan
                    .incomingStartPlaybackRate,
            endRate: 1
        )
    }

    private func handoffIfNeeded(
        _ transition: ActiveTransition,
        progress: Double
    ) {
        guard activeTransition === transition,
              !transition.hasHandedOff,
              progress >= 0.5 else { return }
        transition.hasHandedOff = true
        activeDeckIndex = transition.incomingDeckIndex
        // Publish the new primary deck and its metadata in the same actor turn.
        onPlaybackHandoff?(transition.identifier)
    }

    private func finish(
        _ transition: ActiveTransition,
        wantsPlayback: Bool
    ) {
        guard activeTransition?.identifier
                == transition.identifier else {
            return
        }
        handoffIfNeeded(transition, progress: 1)
        guard activeTransition === transition else { return }
        envelopeTask?.cancel()
        envelopeTask = nil
        decks[
            transition.outgoingDeckIndex
        ].clear()
        activeDeckIndex =
            transition.incomingDeckIndex
        resetAutoMixEqualizers()
        activeDeck.rate =
            wantsPlayback ? 1 : 0
        deckGains = activeDeckIndex == 0
            ? [1, 0]
            : [0, 1]
        activeTransition = nil
        onSeamMeasured?(AutoMix017SeamMeasurement(
            headErrorSeconds: transition.headErrorSeconds,
            tailErrorSeconds: transition.tailErrorSeconds,
            appliedCompensationSeconds: transition.seamCompensation,
            planConfidence: transition.plan.confidence))
        // The incoming deck's trim becomes the active trim; its
        // seam ride releases to unity over the next seconds.
        deckTrimGains[transition.incomingDeckIndex] =
            AutoMix017Loudness.gain(fromDB: transition.staging.incomingTrimDB)
        startRideRelease(rideDB: transition.staging.rideDB)
        applyOutputVolumes()
        onActiveDeckChanged?()
        onTransitionProgress?(1)
        onTransitionCompleted?(
            transition.identifier
        )
    }

    func failPrepared(
        on deckIndex: Int,
        error: Error?
    ) {
        // A deck failure during a running transition
        // lands here too (the engine routes non-active
        // deck failures to this entry). The outgoing
        // deck failing completes the hand-over — the
        // incoming deck already carries (or is about to
        // carry) playback; the incoming deck failing
        // before the hand-over degrades the seam. The
        // old prepared-only guard swallowed both,
        // freezing progress below 1 forever.
        if let activeTransition {
            if deckIndex
                == activeTransition.outgoingDeckIndex {
                finish(
                    activeTransition,
                    wantsPlayback: wantsPlayback
                )
            } else if deckIndex
                == activeTransition.incomingDeckIndex,
                !activeTransition.hasHandedOff {
                failActiveTransition(
                    activeTransition,
                    error: error
                )
            }
            return
        }
        guard let preparedTransition,
              preparedTransition.deckIndex
                == deckIndex else {
            return
        }
        let identifier =
            preparedTransition.identifier
        decks[deckIndex].clear()
        self.preparedTransition = nil
        deckGains[deckIndex] = 0
        applyOutputVolumes()
        onPreparationFailed?(
            identifier,
            AutoMixPreparationError
                .itemFailed(error)
        )
    }

    private func clearStandbyDeck() {
        guard activeTransition == nil else {
            return
        }
        let index = standbyDeckIndex
        decks[index].clear()
        deckGains[index] = 0
        preparedTransition = nil
    }

    private func applyOutputVolumes() {
        for index in decks.indices {
            var gain = baseVolume * deckGains[index] * deckTrimGains[index]
            if let transition = activeTransition,
               index == transition.incomingDeckIndex {
                gain *= rideGain(for: transition)
            } else if index == activeDeckIndex, activeTransition == nil {
                gain *= activeRideGain
            }
            // Facade contract: linear gain 0...2. The master
            // limiter (item ⑩) holds the ceiling above this.
            decks[index].volume = min(max(gain, 0), 2)
        }
    }

    /// The seam ride as a linear gain at the transition's current
    /// progress: shaped in over the first half of the overlap so
    /// the level correction arrives with the incoming music, not
    /// before it.
    private func rideGain(for transition: ActiveTransition) -> Float {
        let ride = transition.staging.rideDB
        guard ride != 0 else { return 1 }
        let p = min(max(transition.lastProgress / 0.5, 0), 1)
        let shaped = p * p * (3 - 2 * p)
        return AutoMix017Loudness.gain(fromDB: ride * shaped)
    }

    /// Decays the post-hand-over ride to unity over ~4 s.
    private func startRideRelease(rideDB: Double) {
        rideReleaseTask?.cancel()
        guard rideDB != 0 else {
            activeRideGain = 1
            return
        }
        activeRideGain = AutoMix017Loudness.gain(fromDB: rideDB)
        rideReleaseTask = Task { @MainActor [weak self] in
            let steps = 40
            for step in 1...steps {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let self, !Task.isCancelled else { return }
                let remaining = 1 - Double(step) / Double(steps)
                self.activeRideGain =
                    AutoMix017Loudness.gain(fromDB: rideDB * remaining)
                self.applyOutputVolumes()
            }
            self?.activeRideGain = 1
            self?.applyOutputVolumes()
        }
    }

    /// Samples the incoming deck's position error against its
    /// tempo-envelope expectation (item ③). The expectation is
    /// anchored at the transition start: expected content =
    /// start + contentDuration(elapsed wall time). Elapsed wall
    /// time is derived from the outgoing deck's own progress
    /// clock, so no separate timer is needed.
    private func sampleSeamError(
        _ transition: ActiveTransition,
        progress: Double
    ) {
        guard let incomingPosition = decks[
                  transition.incomingDeckIndex
              ].currentPlaybackTime else { return }
        let expectedContent = AutoMixTempoEnvelope.contentDuration(
            wallClockDuration: transition.plan.duration,
            startRate: transition.plan.incomingStartPlaybackRate,
            endRate: 1,
            through: progress)
        let actualContent = max(
            incomingPosition - transition.incomingStartPosition, 0)
        let error = actualContent - expectedContent
        if progress < 0.5 {
            transition.headErrorSeconds = error
        } else {
            transition.tailErrorSeconds = error
        }
    }

    private func applyAutoMixEqualizer(
        progress: Double,
        transition: ActiveTransition
    ) {
        guard transition.eqEnabled else { return }
        let adjustments =
            AutoMixEqualizerEnvelope
                .adjustments(at: progress)
        decks[
            transition.outgoingDeckIndex
        ].setAutoMixEqualizer(
            lowGain:
                adjustments.outgoing.low,
            midGain:
                adjustments.outgoing.mid,
            highGain:
                adjustments.outgoing.high
        )
        decks[
            transition.incomingDeckIndex
        ].setAutoMixEqualizer(
            lowGain:
                adjustments.incoming.low,
            midGain:
                adjustments.incoming.mid,
            highGain:
                adjustments.incoming.high
        )
    }

    private func resetAutoMixEqualizers() {
        for deck in decks {
            deck.resetAutoMixEqualizer()
        }
    }

    private func publishProgressIfNeeded(
        _ progress: Double,
        transition: ActiveTransition
    ) {
        let minimumStep = max(
            0.004,
            0.08
                / max(
                    transition.plan.duration,
                    0.1
                )
        )
        guard progress >= 1
                || progress
                    - transition
                        .lastPublishedProgress
                    >= minimumStep else {
            return
        }
        transition.lastPublishedProgress =
            progress
        onTransitionProgress?(progress)
    }

}
