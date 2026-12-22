// SPDX-License-Identifier: GPL-3.0-only
// Ported from Coda 0.1.7 (commit 1e8deb6), Sources/Coda/Core/Player/AutoMix/AutoMixPlaybackCoordinator.swift
// Adapted for Cyanic's CodaChain playback chain: playbackKey identity,
// CodaChainEngine facade decks, Cyanic settings keys, build-145 parity
// additions (see AutoMix017ParityNotes in the integration report).
//
// Cyanic adaptations beyond identity: the incoming source carries
// Cyanic resolution results instead of Coda's cache/lease types
// (the CodaChain facade owns caching); preparation gains the
// build-145 behaviours — decoder-failure fresh-URL retry (②),
// single-deck fallback that keeps the plan's entry point (⑤),
// dynamic prepare window with early analysis warm-up (⑥),
// settings-change re-arm (⑬), transitions sub-switch (⑭),
// route-change re-arm (⑪), seam audition/feedback (⑫) and the
// smart-order pick (⑨).

@preconcurrency import AVFoundation
import Foundation

/// The next song, resolved for a hand-over, with everything the
/// player takes over when it adopts it. Built and released by the
/// player (Cyanic `PlayerService` in the integration stage).
@MainActor
final class AutoMix017IncomingSource {
    let source: AutoMix017PlaybackSource
    /// A downloaded or cached file rather than a stream.
    let isLocal: Bool
    let servedQuality: String?
    let durationMS: Int?

    init(source: AutoMix017PlaybackSource, isLocal: Bool,
         servedQuality: String?, durationMS: Int?) {
        self.source = source
        self.isLocal = isLocal
        self.servedQuality = servedQuality
        self.durationMS = durationMS
    }
}

struct PreparedAutoMix017Context {
    let outgoingKey: String
    let incoming: Track
    let source: AutoMix017IncomingSource
    let plan: AutoMixTransitionPlan
    let staging: AutoMix017GainStaging
}

/// AutoMix preparation: when the current song nears its end (or at
/// track start, via `warmUp`), resolve the next one, analyze both
/// (smart mode), plan the seam and load the next song on the
/// standby deck. The engine then runs the hand-over on its own.
@MainActor
final class AutoMix017PlaybackCoordinator {
    var onTransitionBegan: ((PreparedAutoMix017Context, AutoMixTransitionPlan) -> Void)?
    var onTransitionProgress: ((Double) -> Void)?
    var onPlaybackHandoff: ((PreparedAutoMix017Context) -> Void)?
    var onTransitionCompleted: ((PreparedAutoMix017Context) -> Void)?
    /// A begun transition ended without completing (cancelled
    /// by a skip/pause/seek, or its completion was dropped).
    /// The host must clear any "transition in progress" UI —
    /// without this, the quality capsule stayed replaced by
    /// the mix pill forever after a mid-transition skip.
    var onTransitionEnded: (() -> Void)?
    /// Item ⑤: dual-deck preparation failed but a plan exists —
    /// the player fades the active deck and advances with the
    /// plan's `incomingStartTime` as the start offset.
    var onSingleDeckFallback: ((PreparedAutoMix017Context) -> Void)?

    private struct Attempt: Equatable {
        let outgoingKey: String
        let incomingKey: String
    }

    private struct PlannedTransition {
        let attempt: Attempt
        let context: PreparedAutoMix017Context
        let staging: AutoMix017GainStaging
        let outgoingDuration: TimeInterval
        let preparedAt: Date
    }

    private let engine: AutoMix017Engine
    private let analyzer: AutoMix017AudioAnalyzer
    private let resolve: @MainActor (Track) async throws -> AutoMix017IncomingSource
    private let discard: @MainActor (AutoMix017IncomingSource) -> Void
    private let routeMonitor = AutoMix017RouteMonitor()

    private var planningTask: Task<Void, Never>?
    private var deckPreparationTask: Task<Void, Never>?
    private var preparationGeneration = 0
    private var attempt: Attempt?
    private var plannedTransition: PlannedTransition?
    private var preparedContext: PreparedAutoMix017Context?
    private var transitionHasBegun = false
    private var hasHandedOff = false
    private var latestRemainingTime = TimeInterval.infinity
    private var latestPreloadLeadTime: TimeInterval = 0
    /// Item ②: one fresh-URL retry per attempt on decoder-class
    /// preparation failures.
    private var decodeRetryUsed = false
    /// The last seam that ran (or is armed), for feedback marks.
    private(set) var lastSeam: AutoMix017Feedback.SeamRecord?
    /// Feedback bias, refreshed when a mark lands (item ⑫).
    private var feedbackBias = 0.0
    /// Smart-order aging (item ⑨).
    private var orderLostRounds: [String: Int] = [:]
    /// fix222 item 10: at most one pick per outgoing
    /// track. A repeat call for the same outgoing track
    /// returns the cached winner without re-aging the
    /// losers; a manual queue reorder re-arms one pick.
    private var lastPickOutgoingKey: String?
    private var lastPickWinnerKey: String?
    private var pickRearmedByManualReorder = false

    /// The listener reordered the queue by hand: the
    /// next pick for the current outgoing track is a
    /// fresh decision (fix222 item 10 exception).
    func noteManualReorder() {
        pickRearmedByManualReorder = true
    }
    private var lastConfiguration: AutoMix017Configuration?

    init(engine: AutoMix017Engine, analyzer: AutoMix017AudioAnalyzer,
         resolve: @escaping @MainActor (Track) async throws -> AutoMix017IncomingSource,
         discard: @escaping @MainActor (AutoMix017IncomingSource) -> Void) {
        self.engine = engine
        self.analyzer = analyzer
        self.resolve = resolve
        self.discard = discard
        bindEngine()
        routeMonitor.onRouteChanged = { [weak self] signature, _ in
            self?.handleRouteChange(signature: signature)
        }
        feedbackBias = AutoMix017Feedback.confidenceBias(
            entries: AutoMix017Feedback.loadEntries())
    }

    /// A hand-over is under way or ready; the player must not advance alone.
    var isEngaged: Bool { transitionHasBegun || preparedContext != nil }

    /// fix249 面B⑤：已规划（plan 已成、incoming 源已
    /// 解析持有）或已备 deck 的 incoming 身份。宿主
    /// 据此跳过同曲的重复预解析（LX ladder 与衔接
    /// 预备），规划被取消后此值回 nil、预解析下个
    /// tick 自动恢复。仅 planning 在途不算已规划：
    /// 规划失败/无 plan 时 attempt 会留置，算进去会
    /// 把该曲预解析永久堵死。
    var plannedIncomingKey: String? {
        preparedContext?.incoming.playbackKey
            ?? plannedTransition?.attempt.incomingKey
    }

    // MARK: - Preparation

    func prepareIfNeeded(
        isEnabled: Bool,
        isPlaying: Bool,
        repeatsCurrentSong: Bool,
        isAlbumOrderContinuation: Bool,
        outgoing: Track?,
        outgoingSource: AutoMix017PlaybackSource?,
        outgoingSourceIsLocal: Bool,
        outgoingDuration: TimeInterval,
        outgoingProgress: TimeInterval,
        incoming: Track?,
        configuration: AutoMix017Configuration
    ) {
        // Coda 0.1.7 alignment (2026-12-19): the prepare
        // entry is gated by the master switch only, as in
        // Coda, and album-order playback transitions like
        // any other sequence. The former transitionsEnabled
        // gate and album-order short-circuit suppressed
        // seams Coda would have prepared.
        guard isEnabled,
              isPlaying, !repeatsCurrentSong, !transitionHasBegun,
              let outgoing, let outgoingSource, let incoming,
              incoming.playbackKey != outgoing.playbackKey else {
            return
        }
        let configuration = configuration.plannerReady(feedbackBias: feedbackBias)
        lastConfiguration = configuration
        let nextAttempt = Attempt(outgoingKey: outgoing.playbackKey,
                                  incomingKey: incoming.playbackKey)
        let outgoingDuration = max(outgoingDuration, outgoing.duration)
        let remaining = max(outgoingDuration - outgoingProgress, 0)

        if let attempt, attempt != nextAttempt { cancel() }
        latestRemainingTime = remaining
        latestPreloadLeadTime = configuration.preloadLeadTime

        if plannedTransition?.attempt == nextAttempt {
            prepareDeckIfNeeded()
            return
        }

        guard planningTask == nil, deckPreparationTask == nil, preparedContext == nil,
              !engine.hasPreparedAutoMix, attempt != nextAttempt else { return }

        // Coda 0.1.7 alignment (2026-12-19): smart mode
        // keeps Coda's 60 s prepare-window floor so analysis
        // always has the same budget Coda gives it.
        let leadTime = configuration.mode == .smart
            ? max(configuration.preloadLeadTime, 60)
            : configuration.preloadLeadTime
        if remaining > leadTime { return }

        startPlanning(attempt: nextAttempt, outgoing: outgoing,
                      outgoingSource: outgoingSource,
                      outgoingSourceIsLocal: outgoingSourceIsLocal,
                      outgoingDuration: outgoingDuration,
                      incoming: incoming, configuration: configuration)
    }

    /// Item ⑥, early half: called when a track starts playing.
    /// Resolves and analyzes the pair immediately (disk cache
    /// makes repeats free), so the plan exists long before the
    /// seam window opens and short tracks are planned with the
    /// same evidence as long ones. Deck preparation still waits
    /// for the window.
    func warmUp(
        isEnabled: Bool,
        outgoing: Track,
        outgoingSource: AutoMix017PlaybackSource,
        outgoingSourceIsLocal: Bool,
        outgoingDuration: TimeInterval,
        incoming: Track?,
        configuration: AutoMix017Configuration
    ) {
        guard isEnabled,
              configuration.analysisWanted(masterEnabled: isEnabled),
              let incoming, incoming.playbackKey != outgoing.playbackKey,
              planningTask == nil, preparedContext == nil,
              !engine.hasPreparedAutoMix else { return }
        let configuration = configuration.plannerReady(feedbackBias: feedbackBias)
        lastConfiguration = configuration
        let nextAttempt = Attempt(outgoingKey: outgoing.playbackKey,
                                  incomingKey: incoming.playbackKey)
        if let attempt, attempt != nextAttempt { cancel() }
        guard attempt != nextAttempt else { return }
        latestRemainingTime = .infinity
        latestPreloadLeadTime = configuration.preloadLeadTime
        startPlanning(attempt: nextAttempt, outgoing: outgoing,
                      outgoingSource: outgoingSource,
                      outgoingSourceIsLocal: outgoingSourceIsLocal,
                      outgoingDuration: max(outgoingDuration, outgoing.duration),
                      incoming: incoming, configuration: configuration)
    }

    private func startPlanning(
        attempt nextAttempt: Attempt,
        outgoing: Track,
        outgoingSource: AutoMix017PlaybackSource,
        outgoingSourceIsLocal: Bool,
        outgoingDuration: TimeInterval,
        incoming: Track,
        configuration: AutoMix017Configuration
    ) {
        attempt = nextAttempt
        decodeRetryUsed = false
        preparationGeneration += 1
        let generation = preparationGeneration
        TaskLifecycleLedger.shared.begin("automixPlanning")
        planningTask = Task(priority: .utility) { @MainActor [weak self] in
            defer {
                TaskLifecycleLedger.shared.end("automixPlanning")
                if let self, generation == self.preparationGeneration {
                    self.planningTask = nil
                }
            }
            guard let self else { return }
            var resolved: AutoMix017IncomingSource?
            do {
                let incomingSource = try await self.resolve(incoming)
                resolved = incomingSource
                try Task.checkCancellation()
                guard generation == self.preparationGeneration else {
                    self.discard(incomingSource)
                    return
                }

                let analysis = await self.analysis(
                    configuration: configuration,
                    outgoing: outgoing, outgoingSource: outgoingSource,
                    outgoingSourceIsLocal: outgoingSourceIsLocal, outgoingDuration: outgoingDuration,
                    incoming: incoming, incomingSource: incomingSource)
                try Task.checkCancellation()

                guard generation == self.preparationGeneration,
                      let plan = AutoMixTransitionPlanner.makePlan(
                          configuration: configuration,
                          outgoingDuration: outgoingDuration,
                          incomingDuration: Self.duration(of: incoming, source: incomingSource),
                          analysis: analysis) else {
                    // Item ⑧: no plan (fallback .normal, or too
                    // short to overlap) — the song plays out and
                    // advances normally. Distinct from a failure.
                    PlaybackJournal.note(
                        "automix017 no plan \(outgoing.playbackKey)->\(incoming.playbackKey): normal advance")
                    self.discard(incomingSource)
                    return
                }
                // Coda 0.1.7 alignment (2026-12-19): no
                // loudness trim/ride staging reaches the
                // decks; Coda applies base volume x deck
                // gains only (staging returns .unity, so the
                // journal line reports neutral trims).
                let staging = AutoMix017Loudness.staging(
                    outgoing: analysis?.outgoing, incoming: analysis?.incoming,
                    plan: plan,
                    loudnessEnabled: false)
                PlaybackJournal.note(
                    "automix017 plan \(outgoing.playbackKey)->\(incoming.playbackKey) \(plan.kind.rawValue) "
                    + "out=\(Int(plan.outgoingStartTime)) in=\(Int(plan.incomingStartTime)) "
                    + "len=\(String(format: "%.1f", plan.duration)) "
                    + "conf=\(plan.confidence.map { String(format: "%.2f", $0) } ?? "-") "
                    + "trim=\(String(format: "%+.1f/%+.1f", staging.outgoingTrimDB, staging.incomingTrimDB))dB "
                    + "ride=\(String(format: "%+.1f", staging.rideDB))dB")
                self.plannedTransition = PlannedTransition(
                    attempt: nextAttempt,
                    context: PreparedAutoMix017Context(
                        outgoingKey: outgoing.playbackKey, incoming: incoming,
                        source: incomingSource, plan: plan, staging: staging),
                    staging: staging,
                    outgoingDuration: outgoingDuration,
                    preparedAt: Date())
                self.lastSeam = AutoMix017Feedback.SeamRecord(
                    outgoingKey: outgoing.playbackKey,
                    incomingKey: incoming.playbackKey,
                    plan: plan, path: "dualDeck",
                    seamHeadMilliseconds: AutoMix017SeamCalibrationStore.shared
                        .calibration(forRoute: self.routeMonitor.currentSignature)
                        .headMilliseconds)
                self.prepareDeckIfNeeded()
            } catch {
                if let resolved { self.discard(resolved) }
                if !(error is CancellationError), generation == self.preparationGeneration {
                    // Item ⑧: resolve failure — normal advance at
                    // track end, journalled distinctly from the
                    // analysis-fallback path.
                    PlaybackJournal.note(
                        "automix017 resolve \(incoming.playbackKey) failed: \(AutoMix017Failure.describe(error))")
                    // Leave `attempt` set: the same pair is not retried every tick.
                }
            }
        }
    }

    private func prepareDeckIfNeeded() {
        guard deckPreparationTask == nil, preparedContext == nil, !engine.hasPreparedAutoMix,
              !transitionHasBegun, let plannedTransition, plannedTransition.attempt == attempt else { return }
        // Item ⑥: the deck-prep lead is the wider of the plan's
        // own need (trigger remaining + 12 s deck allowance) and
        // the user's lead — the plan floor protects short tracks
        // and early out-points from starving the seam.
        let transitionLeadTime = max(
            plannedTransition.outgoingDuration - plannedTransition.context.plan.outgoingStartTime + 12,
            latestPreloadLeadTime)
        guard latestRemainingTime <= transitionLeadTime else { return }

        self.plannedTransition = nil
        preparedContext = plannedTransition.context
        let generation = preparationGeneration
        let incoming = plannedTransition.context.source
        // Coda 0.1.7 alignment (2026-12-19): the seam
        // starts exactly at plan.outgoingStartTime, as in
        // Coda; the learned route compensation no longer
        // shifts the start point. Calibration recording
        // continues for the journal.
        let seamCompensation: TimeInterval = 0
        TaskLifecycleLedger.shared.begin("automixDeckPrep")
        deckPreparationTask = Task { @MainActor [weak self] in
            defer {
                TaskLifecycleLedger.shared.end("automixDeckPrep")
                if let self, generation == self.preparationGeneration {
                    self.deckPreparationTask = nil
                }
            }
            guard let self else { return }
            await self.engine.prepareAutoMix(
                incoming.source,
                identifier: plannedTransition.context.incoming.playbackKey,
                plan: plannedTransition.context.plan,
                staging: plannedTransition.staging,
                seamCompensation: seamCompensation,
                eqEnabled: true)
            if Task.isCancelled { return }
            guard generation == self.preparationGeneration else { return }
            if !self.engine.hasPreparedAutoMix, !self.transitionHasBegun {
                self.preparedContext = nil
                self.discard(incoming)
            }
        }
    }

    // MARK: - Cancellation / re-arm

    /// Drops a preparation that has not started its hand-over.
    func cancelPreparation() {
        guard !transitionHasBegun, attempt != nil || preparedContext != nil || plannedTransition != nil else { return }
        cancel()
    }

    /// Drops any preparation. A hand-over that already gave playback to the
    /// incoming song keeps it (the engine retains that deck); the player has
    /// adopted the song's resources by then, so nothing is released here.
    func cancel() {
        let wasTransitioning = transitionHasBegun
        preparationGeneration += 1
        planningTask?.cancel()
        planningTask = nil
        deckPreparationTask?.cancel()
        deckPreparationTask = nil
        if let context = preparedContext ?? plannedTransition?.context, !hasHandedOff {
            // fix249 面B⑤：仅 preparedContext（deck 已备、
            // 字节已预取）cancel 计预取作废；plannedTransition
            // 只是 plan+已解析地址，取消是重排/改设置的
            // 正常 churn，不计作废（源释放照旧）。
            if preparedContext != nil {
                BatteryUsageStore.shared.notePrefetchDiscarded()
            }
            discard(context.source)
        }
        attempt = nil
        plannedTransition = nil
        preparedContext = nil
        transitionHasBegun = false
        hasHandedOff = false
        decodeRetryUsed = false
        latestRemainingTime = .infinity
        latestPreloadLeadTime = 0
        engine.cancelAutoMix()
        // The engine tears the transition down without firing
        // its completion; tell the host the transition is over
        // so progress UI (the mix pill) clears.
        if wasTransitioning {
            onTransitionEnded?()
        }
    }

    /// Item ⑬: settings changed while a seam is armed — drop the
    /// preparation and let the next tick replan under the new
    /// configuration (the journal line makes the re-render
    /// observable). A transition already under way finishes as
    /// planned; the new settings govern the next seam.
    func configurationDidChange() {
        guard !transitionHasBegun else { return }
        guard attempt != nil || plannedTransition != nil || preparedContext != nil else { return }
        PlaybackJournal.note("automix017 settings changed: re-arming seam")
        cancel()
    }

    /// Item ⑪: the output route changed. The facade rebuilds its
    /// graph (single-flight); an armed-but-not-started seam is
    /// re-prepared so its start latency is measured on the new
    /// route's calibration bucket. A transition under way is left
    /// to finish — rebuilding mid-fade is how double audio and
    /// silence happen.
    func handleRouteChange(signature: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.engine.rebuildForRouteChange()
            guard !self.transitionHasBegun else { return }
            if self.preparedContext != nil || self.plannedTransition != nil {
                PlaybackJournal.note(
                    "automix017 route \(signature): re-preparing seam")
                self.cancel()
            }
        }
    }

    // MARK: - Audition & feedback (item ⑫)

    /// Jumps the outgoing deck to just before the armed seam so
    /// the listener can hear the hand-over. The plan is kept; the
    /// deck preparation is re-armed after the seek.
    func auditionNextSeam() {
        guard let plan = plannedTransition?.context.plan ?? preparedContext?.plan,
              !transitionHasBegun else { return }
        let runway = max(plan.outgoingStartTime - 6, 0)
        PlaybackJournal.note("automix017 audition: seek to seam-6s")
        engine.seekPreservingAutoMix(to: runway)
        if preparedContext != nil {
            // The standby deck is still loaded; the engine clock
            // will start the transition when the outgoing position
            // crosses the (compensated) start time again.
            latestRemainingTime = plan.outgoingStartTime - runway
        }
    }

    /// Records the listener's verdict on the last seam and
    /// refreshes the learning bias.
    func markLastSeam(verdict: AutoMix017Feedback.Verdict) {
        guard let seam = lastSeam else { return }
        AutoMix017Feedback.append(AutoMix017Feedback.Entry(
            at: Date(), verdict: verdict,
            outgoingKey: seam.outgoingKey, incomingKey: seam.incomingKey,
            planKind: seam.plan.kind.rawValue,
            outgoingStartTime: seam.plan.outgoingStartTime,
            incomingStartTime: seam.plan.incomingStartTime,
            duration: seam.plan.duration,
            confidence: seam.plan.confidence,
            path: seam.path,
            seamHeadMilliseconds: seam.seamHeadMilliseconds))
        feedbackBias = AutoMix017Feedback.confidenceBias(
            entries: AutoMix017Feedback.loadEntries())
        PlaybackJournal.note(
            "automix017 feedback \(verdict.rawValue) bias=\(String(format: "%+.2f", feedbackBias))")
    }

    // MARK: - Smart order & loudness (items ⑨①④, transitions off included)

    /// Picks the best next track from `candidates` by transition
    /// compatibility with the outgoing track. Analyses come from
    /// the disk cache first; the caller warms misses through the
    /// analyzer. Returns the winning key, or nil to keep list
    /// order. Losers age by one round.
    func pickNextTrack(
        outgoing: Track,
        outgoingAnalysis: AutoMix017TrackAnalysis?,
        candidates: [Track],
        configuration: AutoMix017Configuration
    ) async -> String? {
        guard configuration.orderEnabled, let outgoingAnalysis,
              candidates.count > 1 else { return nil }
        if lastPickOutgoingKey == outgoing.playbackKey,
           !pickRearmedByManualReorder {
            return lastPickWinnerKey
        }
        pickRearmedByManualReorder = false
        let keys = Set(candidates.map(\.playbackKey))
        let stored = await AutoMix017AnalysisDiskStore.shared.analyses(forTrackKeys: keys)
        let pool = candidates.map { track in
            AutoMix017QueueOrder.Candidate(
                trackKey: track.playbackKey,
                analysis: stored[track.playbackKey],
                lostRounds: orderLostRounds[track.playbackKey] ?? 0)
        }
        guard let winner = AutoMix017QueueOrder.pick(
            outgoing: outgoingAnalysis, candidates: pool) else {
            lastPickOutgoingKey = outgoing.playbackKey
            lastPickWinnerKey = nil
            return nil
        }
        lastPickOutgoingKey = outgoing.playbackKey
        lastPickWinnerKey = winner.trackKey
        for candidate in pool where candidate.trackKey != winner.trackKey {
            orderLostRounds[candidate.trackKey, default: 0] += 1
        }
        orderLostRounds[winner.trackKey] = 0
        if winner.trackKey != candidates.first?.playbackKey {
            PlaybackJournal.note(
                "automix017 order lookahead applied: next=\(winner.trackKey) cost=\(String(format: "%.2f", winner.cost))")
        }
        return winner.trackKey
    }

    /// The whole-song loudness trim for a track about to load
    /// (item ④) — available with transitions off (item ⑭).
    func loudnessTrimDB(for analysis: AutoMix017TrackAnalysis?,
                        configuration: AutoMix017Configuration) -> Double {
        // Coda 0.1.7 alignment (2026-12-19): whole-track
        // loudness trim stays neutral; Coda deck gain is
        // base volume x fade gains only.
        AutoMix017Loudness.trimDB(
            for: analysis, enabled: false)
    }

    /// Analysis for one track (disk cache → analyzer), for the
    /// player's trim/order consumers.
    /// Cache-only analysis for the beat timeline
    /// (fix223 item X3): nil when neither the analyzer
    /// memory cache nor the disk store holds this track,
    /// in which case the caller falls back to the full
    /// `analysis(for:...)` path (which itself joins any
    /// in-flight AutoMix analysis for the same track).
    func cachedAnalysis(for track: Track) async -> AutoMix017TrackAnalysis? {
        await analyzer.cachedAnalysis(forTrackKey: track.playbackKey)
    }

    func analysis(for track: Track, source: AutoMix017PlaybackSource,
                  isLocal: Bool, duration: TimeInterval,
                  level: String) async -> AutoMix017TrackAnalysis? {
        try? await analyzer.analyzeFullTrack(AutoMix017AnalysisRequest(
            trackKey: track.playbackKey, level: level, source: source,
            duration: duration, isDownloaded: isLocal))
    }

    // MARK: - Analysis

    private func analysis(configuration: AutoMix017Configuration, outgoing: Track, outgoingSource: AutoMix017PlaybackSource,
                          outgoingSourceIsLocal: Bool, outgoingDuration: TimeInterval,
                          incoming: Track, incomingSource: AutoMix017IncomingSource) async -> AutoMix017PairAnalysis? {
        guard configuration.mode == .smart,
              configuration.analyzesStreamingTracks || (outgoingSourceIsLocal && incomingSource.isLocal) else {
            return nil
        }
        do {
            return try await analyzer.analyzePair(
                outgoing: AutoMix017AnalysisRequest(trackKey: outgoing.playbackKey,
                                                 level: "", source: outgoingSource,
                                                 duration: outgoingDuration, isDownloaded: outgoingSourceIsLocal),
                incoming: AutoMix017AnalysisRequest(trackKey: incoming.playbackKey,
                                                 level: incomingSource.servedQuality ?? "",
                                                 source: incomingSource.source,
                                                 duration: Self.duration(of: incoming, source: incomingSource),
                                                 isDownloaded: incomingSource.isLocal))
        } catch {
            if !(error is CancellationError) {
                // Item ⑧: analysis failure → the planner's
                // fallback档 decides (fixed overlap or normal
                // advance); the transition is not cancelled here.
                PlaybackJournal.note("automix017 analysis failed: \(AutoMix017Failure.describe(error))")
            }
            return nil
        }
    }

    // MARK: - Engine binding

    private func bindEngine() {
        engine.onAutoMixTransitionBegan = { [weak self] identifier, plan in
            guard let self, let context = self.preparedContext, context.incoming.playbackKey == identifier else { return }
            self.transitionHasBegun = true
            self.onTransitionBegan?(context, plan)
        }
        engine.onAutoMixTransitionProgress = { [weak self] progress in
            guard let self, self.transitionHasBegun else { return }
            self.onTransitionProgress?(min(max(progress, 0), 1))
        }
        engine.onAutoMixPlaybackHandoff = { [weak self] identifier in
            guard let self, let context = self.preparedContext, self.transitionHasBegun,
                  context.incoming.playbackKey == identifier else { return }
            // The player adopts the song and its resources here; preparation
            // stays blocked until the outgoing fade has finished.
            self.hasHandedOff = true
            self.onPlaybackHandoff?(context)
        }
        engine.onAutoMixTransitionCompleted = { [weak self] identifier in
            guard let self, let context = self.preparedContext, context.incoming.playbackKey == identifier else {
                // A completion we cannot match (context already
                // dropped by a cancel, or an identifier drift)
                // must still clear the host's transition UI.
                // Fire the ended signal unconditionally: the
                // host guards on its pill being active, so a
                // duplicate ended is harmless, while gating
                // on our own `transitionHasBegun` strands the
                // pill whenever the two flags desync.
                if let self {
                    PlaybackJournal.note(
                        "automix017 unmatched completion \(identifier): clearing transition UI")
                    self.transitionHasBegun = false
                    self.hasHandedOff = false
                    self.onTransitionEnded?()
                }
                return
            }
            self.planningTask = nil
            self.deckPreparationTask = nil
            self.attempt = nil
            self.plannedTransition = nil
            self.preparedContext = nil
            self.transitionHasBegun = false
            self.hasHandedOff = false
            self.decodeRetryUsed = false
            self.latestRemainingTime = .infinity
            self.latestPreloadLeadTime = 0
            self.onTransitionCompleted?(context)
        }
        engine.onAutoMixPreparationFailed = { [weak self] identifier, error in
            guard let self, let context = self.preparedContext, context.incoming.playbackKey == identifier else { return }
            PlaybackJournal.note("automix017 preload \(identifier) failed: \(AutoMix017Failure.describe(error))")
            self.preparedContext = nil
            // Preparation precedes the transition begin, so this
            // is normally already false; fire the ended signal
            // anyway if a begun transition somehow lands here.
            if self.transitionHasBegun {
                self.transitionHasBegun = false
                self.onTransitionEnded?()
            }
            // Item ②: a decoder-class failure earns one fresh-URL
            // retry — re-resolve and re-prepare under the same
            // plan — before the seam degrades. (Build-144's FLAC
            // decoder failure cancelled the transition outright.)
            if AutoMix017Failure.isDecoderFailure(error), !self.decodeRetryUsed,
               let attempt = self.attempt {
                self.decodeRetryUsed = true
                PlaybackJournal.note("automix017 decoder failure: fresh-URL retry")
                self.discard(context.source)
                self.plannedTransition = PlannedTransition(
                    attempt: attempt, context: context,
                    staging: context.staging,
                    outgoingDuration: self.latestRemainingTime + context.plan.outgoingStartTime,
                    preparedAt: Date())
                self.retryPreparation(context: context, attempt: attempt)
                return
            }
            self.discard(context.source)
            // Item ⑤: the plan survives the deck failure — fade
            // the active deck and advance at the plan's entry
            // point instead of a hard cut at 0 s.
            if self.lastConfiguration != nil {
                PlaybackJournal.note("automix017 single-deck fallback: inPoint=\(Int(context.plan.incomingStartTime))")
                if var seam = self.lastSeam { seam.path = "singleDeckFade"; self.lastSeam = seam }
                self.onSingleDeckFallback?(context)
            }
            // `attempt` stays: the song plays normally when this one ends.
        }
        engine.onSeamMeasured = { [weak self] measurement in
            guard let self else { return }
            let store = AutoMix017SeamCalibrationStore.shared
            let route = self.routeMonitor.currentSignature
            if let headError = measurement.headErrorSeconds,
               let implied = AutoMix017SeamCalibrationStore.impliedLatencyMilliseconds(
                   appliedCompensationSeconds: measurement.appliedCompensationSeconds,
                   errorSeconds: headError,
                   planConfidence: measurement.planConfidence) {
                let calibration = store.foldHead(impliedMilliseconds: implied, forRoute: route)
                PlaybackJournal.note(
                    "automix017 seam latency learned: head=\(String(format: "%.1f", calibration.headMilliseconds))ms n=\(calibration.headCount) route=\(route)")
            }
            if let tailError = measurement.tailErrorSeconds {
                store.foldTail(
                    impliedMilliseconds: measurement.appliedCompensationSeconds * 1000 - tailError * 1000,
                    forRoute: route)
            }
        }
    }

    /// Item ② retry: re-resolve the incoming track (fresh URL)
    /// and re-prepare the deck under the existing plan.
    private func retryPreparation(context: PreparedAutoMix017Context, attempt: Attempt) {
        let generation = preparationGeneration
        TaskLifecycleLedger.shared.begin("automixDeckPrep")
        deckPreparationTask = Task { @MainActor [weak self] in
            defer {
                TaskLifecycleLedger.shared.end("automixDeckPrep")
                if let self, generation == self.preparationGeneration {
                    self.deckPreparationTask = nil
                }
            }
            guard let self else { return }
            do {
                let fresh = try await self.resolve(context.incoming)
                try Task.checkCancellation()
                guard generation == self.preparationGeneration, self.attempt == attempt else {
                    self.discard(fresh)
                    return
                }
                let freshContext = PreparedAutoMix017Context(
                    outgoingKey: context.outgoingKey, incoming: context.incoming,
                    source: fresh, plan: context.plan, staging: context.staging)
                self.preparedContext = freshContext
                self.plannedTransition = nil
                // Coda alignment: retry path also starts the
                // seam exactly at the plan point (compensation 0).
                let seamCompensation: TimeInterval = 0
                await self.engine.prepareAutoMix(
                    fresh.source, identifier: context.incoming.playbackKey,
                    plan: context.plan,
                    staging: context.staging,
                    seamCompensation: seamCompensation,
                    eqEnabled: true)
                if !self.engine.hasPreparedAutoMix, !self.transitionHasBegun {
                    self.preparedContext = nil
                    self.discard(fresh)
                    PlaybackJournal.note("automix017 retry failed: single-deck fallback")
                    self.onSingleDeckFallback?(freshContext)
                }
            } catch {
                if !(error is CancellationError), generation == self.preparationGeneration {
                    PlaybackJournal.note(
                        "automix017 retry resolve failed: \(AutoMix017Failure.describe(error))")
                    self.onSingleDeckFallback?(context)
                }
            }
        }
    }

    private static func duration(of track: Track, source: AutoMix017IncomingSource) -> TimeInterval {
        if let ms = source.durationMS, ms > 0 { return TimeInterval(ms) / 1000 }
        return track.duration
    }
}
