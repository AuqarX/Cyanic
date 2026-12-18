import Foundation

/// Startup regression checks for the AutoMix engine,
/// following `PlaybackQueuePlan.runSelfChecks`'s shape:
/// pure-function cases ported from Coda's test suites
/// (Planner degradation chain / ride caps / seam-level
/// discipline, Intent stand-down, Automation curve
/// continuity, Score compile landing, PlanOverride
/// geometry) plus the Cyanic-specific regressions the
/// build-144 incident demands — the default settings
/// must offer a score (or say why not), and turning the
/// score layer off must return the planner to
/// `Config.standard`'s dark state. Runs once at
/// startup; the journal line carries the count.
enum AutoMixSelfChecks {

    struct Result: Sendable {
        let passed: Int
        let total: Int
        let failures: [String]
    }

    @MainActor
    static func runSelfChecks() -> Result {
        var passed = 0
        var total = 0
        var failures: [String] = []
        func check(_ name: String, _ condition: Bool) {
            total += 1
            if condition {
                passed += 1
            } else {
                failures.append(name)
            }
        }
        func near(_ a: Double, _ b: Double, _ tolerance: Double = 1e-9) -> Bool {
            abs(a - b) <= tolerance
        }

        // MARK: Planner degradation chain (Coda
        // TransitionPlannerTests)

        let steadyOut = makeAnalysis(bpm: 120)
        let steadyIn = makeAnalysis(bpm: 124, introEnd: 2)
        let matched = TransitionPlanner.plan(outgoing: steadyOut, incoming: steadyIn)
        if case .beatMatched(let plan) = matched.plan {
            check("planner.beatMatched.rates",
                  near(Double(plan.outgoingRate), 122.8 / 120, 1e-4)
                      && near(Double(plan.incomingRate), 122.8 / 124, 1e-4)
                      && abs(Double(plan.incomingRate) - 1) < abs(Double(plan.outgoingRate) - 1))
            check("planner.beatMatched.8bars", plan.overlapBars == 8 && plan.outPoint == 150)
            check("planner.beatMatched.overlap",
                  near(plan.overlapDuration, 8 * 4 * 60 / 122.8, 1e-9))
        } else {
            check("planner.beatMatched", false)
        }
        check("planner.stemsNone", matched.style.stemTechnique == nil)

        let far = TransitionPlanner.plan(
            outgoing: makeAnalysis(bpm: 120), incoming: makeAnalysis(bpm: 100, introEnd: 3))
        if case .crossfade(let duration, let outPoint, let inPoint) = far.plan {
            check("planner.farBPM.crossfade",
                  duration == 8 && outPoint == 150 && inPoint == 3)
        } else {
            check("planner.farBPM.crossfade", false)
        }

        let lowConfidence = TransitionPlanner.plan(
            outgoing: makeAnalysis(bpm: 120, confidence: 0.5),
            incoming: makeAnalysis(bpm: 120))
        if case .crossfade = lowConfidence.plan {
            check("planner.lowConfidence.crossfade", true)
        } else {
            check("planner.lowConfidence.crossfade", false)
        }

        check("planner.nilOutgoing.gapless",
              isGapless(TransitionPlanner.plan(outgoing: nil, incoming: steadyIn).plan))
        check("planner.nilIncoming.gapless",
              isGapless(TransitionPlanner.plan(outgoing: steadyOut, incoming: nil).plan))
        check("planner.shortTrack.gapless",
              isGapless(TransitionPlanner.plan(
                  outgoing: makeAnalysis(bpm: 120, duration: 10),
                  incoming: makeAnalysis(bpm: 120, duration: 10)).plan))

        // MARK: Ride caps and seam-level discipline

        let standard = TransitionPlanner.Config.standard
        let roomy = makeAnalysis(peakDBFS: -30)
        check("ride.cutCap",
              TransitionPlanner.rideDB(forTrimmedGapDB: -20, incoming: roomy,
                                       incomingTrimDB: 0, config: standard)
                  == -standard.rideMaxCutDB)
        check("ride.boostCap",
              TransitionPlanner.rideDB(forTrimmedGapDB: 20, incoming: roomy,
                                       incomingTrimDB: 0, config: standard)
                  == standard.rideMaxDB)
        check("ride.peakGuard",
              near(TransitionPlanner.rideDB(
                  forTrimmedGapDB: 20, incoming: makeAnalysis(peakDBFS: -6),
                  incomingTrimDB: 0, config: standard), 2))
        check("ride.unknownPeakNoBoost",
              TransitionPlanner.rideDB(
                  forTrimmedGapDB: 20, incoming: makeAnalysis(peakDBFS: nil),
                  incomingTrimDB: 0, config: standard) == 0)
        check("ride.smallGapExact",
              near(TransitionPlanner.rideDB(
                  forTrimmedGapDB: -1.5, incoming: roomy,
                  incomingTrimDB: 0, config: standard), -1.5))

        let shipped = defaultValues().plannerConfig(outgoingBPM: 120)
        check("shipped.overrides",
              shipped.scoreEnabled && shipped.intentEnabled
                  && shipped.loudnessTargetLUFS == -11
                  && shipped.rideMaxDB == 1 && shipped.rideMaxCutDB == 2)
        check("seamLevel.cutHeld",
              TransitionPlanner.rideDB(forTrimmedGapDB: -6, incoming: roomy,
                                       incomingTrimDB: 0, config: shipped) == -2)
        check("seamLevel.liftHeld",
              TransitionPlanner.rideDB(forTrimmedGapDB: 2.26, incoming: roomy,
                                       incomingTrimDB: 0, config: shipped) == 1)
        check("seamLevel.smallGapExact",
              near(TransitionPlanner.rideDB(
                  forTrimmedGapDB: 0.4, incoming: roomy,
                  incomingTrimDB: 0, config: shipped), 0.4))

        // MARK: Intent stand-down

        let albumContext = TransitionPlanner.PlanContext(
            sameAlbum: true, listedAdjacent: true)
        let stoodDown = TransitionPlanner.plan(
            outgoing: steadyOut, incoming: steadyIn,
            config: shipped, context: albumContext)
        check("intent.albumSequential.standDown",
              isGapless(stoodDown.plan) && stoodDown.style.intent?.class == .standDown)
        let intentOff = TransitionPlanner.plan(
            outgoing: steadyOut, incoming: steadyIn,
            config: .standard, context: albumContext)
        check("intent.off.noAnnotation",
              intentOff.style.intent == nil && !isGapless(intentOff.plan))

        // MARK: Automation curves

        let crossfadePlan = TransitionPlan.crossfade(duration: 8, outPoint: 150, inPoint: 3)
        var equalPower = true
        for step in 0...32 {
            let frame = TransitionAutomation.frame(
                plan: crossfadePlan, style: .plain, elapsed: Double(step) * 0.25)
            let power = Double(frame.outgoing.fader * frame.outgoing.fader
                + frame.incoming.fader * frame.incoming.fader)
            if abs(power - 1) > 0.02 { equalPower = false }
        }
        check("automation.equalPower", equalPower)

        let startFrame = TransitionAutomation.frame(
            plan: crossfadePlan, style: .plain, elapsed: 0)
        let endFrame = TransitionAutomation.frame(
            plan: crossfadePlan, style: .plain, elapsed: 8)
        check("automation.endpoints",
              startFrame.incoming.fader == 0 && startFrame.outgoing.fader == 1
                  && endFrame.isComplete && endFrame.outgoing.fader == 0
                  && endFrame.incoming.fader == 1)

        var continuous = true
        var previous: TransitionAutomation.Frame?
        for step in 0...320 {
            let frame = TransitionAutomation.frame(
                plan: matched.plan, style: matched.style, elapsed: Double(step) * 0.05)
            if let previous {
                if abs(frame.outgoing.fader - previous.outgoing.fader) > 0.05
                    || abs(frame.incoming.fader - previous.incoming.fader) > 0.05
                    || abs(frame.outgoing.rate - previous.outgoing.rate) > 0.01
                    || abs(frame.incoming.rate - previous.incoming.rate) > 0.01 {
                    continuous = false
                }
            }
            previous = frame
        }
        check("automation.continuous", continuous)

        // A score is a marker until compiled: carrying
        // one must not move a single automated parameter.
        var scoredStyle = matched.style
        scoredStyle.score = .cutOnOne(throwingEcho: true)
        var scoreNeutral = true
        for step in 0...64 {
            let elapsed = Double(step) * 0.25
            let without = TransitionAutomation.frame(
                plan: matched.plan, style: matched.style, elapsed: elapsed)
            let with = TransitionAutomation.frame(
                plan: matched.plan, style: scoredStyle, elapsed: elapsed)
            if without != with { scoreNeutral = false }
        }
        check("automation.scoreIsMarker", scoreNeutral)

        // MARK: Score offering and compile landing

        let clubOut = clubAnalysis()
        let clubIn = clubAnalysis()
        let clubPlanned = TransitionPlanner.plan(
            outgoing: clubOut, incoming: clubIn, config: shipped)
        check("score.defaultOffersOrRefuses",
              clubPlanned.style.score != nil || clubPlanned.style.aimDetail != nil)
        check("score.family.cutCulture",
              TransitionPlanner.scoreFamily(
                  outgoing: clubOut, incoming: clubIn,
                  intent: TransitionIntent(.cutCulture, reasons: []),
                  config: shipped) == .cutCulture)
        check("score.family.darkWhenOff",
              TransitionPlanner.scoreFamily(
                  outgoing: clubOut, incoming: clubIn, config: .standard) == nil)

        if let score = clubPlanned.style.score,
           case .beatMatched(let beatPlan) = clubPlanned.plan {
            let compiled = ScoreCompiler.compile(
                score, planned: clubPlanned, outgoing: clubOut,
                incoming: clubIn, outgoingURL: nil)
            check("score.compile.lands", compiled.didCompile)
            if compiled.didCompile {
                let nearestDownbeat = clubOut.downbeats
                    .map { abs($0 - compiled.seamOutgoing) }.min() ?? .infinity
                check("score.compile.onDownbeat", nearestDownbeat < 0.06)
                check("score.compile.clocksAgree",
                      near(compiled.seamOutgoing,
                           beatPlan.outPoint + compiled.seamOffset,
                           compiled.seamSnapSeconds + 0.05)
                          && near(compiled.seamIncoming,
                                  beatPlan.inPoint + compiled.seamOffset, 0.6))
                // Early-end re-vet regression: shifting the
                // out point 8 bars earlier must move the
                // compiled seam with it — the verdict is
                // about the adjusted geometry.
                var adjustedPlan = BeatMatchedPlan(
                    outPoint: beatPlan.outPoint - 16, inPoint: beatPlan.inPoint,
                    overlapBars: beatPlan.overlapBars,
                    outgoingRate: beatPlan.outgoingRate,
                    incomingRate: beatPlan.incomingRate,
                    bassSwapOffset: beatPlan.bassSwapOffset,
                    overlapDuration: beatPlan.overlapDuration)
                adjustedPlan.rampLeadSeconds = beatPlan.rampLeadSeconds
                adjustedPlan.rampReleaseSeconds = beatPlan.rampReleaseSeconds
                adjustedPlan.rampGlideBackFromSwap = beatPlan.rampGlideBackFromSwap
                let adjusted = PlannedTransition(
                    plan: .beatMatched(adjustedPlan), style: clubPlanned.style,
                    rideDB: clubPlanned.rideDB)
                let recompiled = ScoreCompiler.compile(
                    score, planned: adjusted, outgoing: clubOut,
                    incoming: clubIn, outgoingURL: nil)
                check("score.earlyEnd.revetMovesSeam",
                      recompiled.didCompile
                          && near(recompiled.seamOutgoing,
                                  compiled.seamOutgoing - 16, 0.15))
            }
        } else {
            check("score.compile.lands", false)
        }

        let darkConfig = values(scoreEnabled: false, intentEnabled: false)
            .plannerConfig(outgoingBPM: 120)
        check("score.off.returnsToStandard",
              !darkConfig.scoreEnabled && !darkConfig.intentEnabled
                  && darkConfig.scoreEnabled == standard.scoreEnabled
                  && darkConfig.intentEnabled == standard.intentEnabled)
        let darkPlanned = TransitionPlanner.plan(
            outgoing: clubOut, incoming: clubIn, config: darkConfig)
        check("score.off.noScoreOffered", darkPlanned.style.score == nil)

        // MARK: PlanOverride geometry

        let override = Audition.PlanOverride(outPoint: 100, inPoint: 4, overlap: 12)
        let resolved = try? override.resolve(
            baseOutPoint: 150, baseInPoint: 2, baseOverlap: 8,
            outgoingDuration: 200, incomingDuration: 200)
        check("override.resolve",
              resolved?.outPoint == 100 && resolved?.inPoint == 4 && resolved?.overlap == 12)
        check("override.overlapTooLong",
              (try? Audition.PlanOverride(overlap: 60).resolve(
                  baseOutPoint: 150, baseInPoint: 2, baseOverlap: 8,
                  outgoingDuration: 200, incomingDuration: 200)) == nil)
        check("override.pastEnd",
              (try? Audition.PlanOverride(outPoint: 250).resolve(
                  baseOutPoint: 150, baseInPoint: 2, baseOverlap: 8,
                  outgoingDuration: 200, incomingDuration: 200)) == nil)
        check("override.tailTooShort",
              (try? Audition.PlanOverride(outPoint: 195, overlap: 12).resolve(
                  baseOutPoint: 150, baseInPoint: 2, baseOverlap: 8,
                  outgoingDuration: 200, incomingDuration: 200)) == nil)
        check("override.secondsParse",
              Audition.PlanOverride.seconds(from: "3:19.5") == 199.5
                  && Audition.PlanOverride.seconds(from: "3:75") == nil
                  && Audition.PlanOverride.seconds(from: "-5") == nil)

        // MARK: Settings gates and prepare window

        typealias Values = AutoMixSettingsStore.Values
        check("analysisWanted.masterNecessary",
              !Values.analysisWanted(master: false, transitions: true, order: true, loudness: true))
        check("analysisWanted.anyConsumer",
              Values.analysisWanted(master: true, transitions: true, order: false, loudness: false)
                  && Values.analysisWanted(master: true, transitions: false, order: true, loudness: false)
                  && Values.analysisWanted(master: true, transitions: false, order: false, loudness: true))
        check("analysisWanted.nothingToSpend",
              !Values.analysisWanted(master: true, transitions: false, order: false, loudness: false))
        check("transitionsWanted",
              defaultValues().transitionsWanted
                  && !values(transitionsEnabled: false).transitionsWanted
                  && values(transitionsEnabled: false).analysisWanted)

        let window30 = AutoMixPrepareWindow.seconds(
            dynamicBase: 40, prepareLead: 30, triggerRemaining: nil,
            deckBAllowance: 15, tailAllowance: 0)
        let window65 = AutoMixPrepareWindow.seconds(
            dynamicBase: 40, prepareLead: 65, triggerRemaining: nil,
            deckBAllowance: 15, tailAllowance: 0)
        check("prepareWindow.low档可辨", window30 == 40 && window65 == 65)
        check("prepareWindow.planFloor",
              AutoMixPrepareWindow.seconds(
                  dynamicBase: 40, prepareLead: 30, triggerRemaining: 50,
                  deckBAllowance: 15, tailAllowance: 5) == 70)

        check("handoffBudget.seedAndClamp",
              AutoMixHandoffBudget.resolveBudget(samples: [])
                  == AutoMixHandoffBudget.resolveSeed
                  && AutoMixHandoffBudget.resolveBudget(samples: [1, 2, 3])
                      == AutoMixHandoffBudget.resolveFloor
                  && AutoMixHandoffBudget.resolveBudget(samples: [60, 90])
                      == AutoMixHandoffBudget.resolveCeiling)
        check("handoffBudget.p95",
              AutoMixHandoffBudget.p95((1...20).map { Double($0) }) == 19)
        check("handoffBudget.leadCoversSum",
              AutoMixHandoffBudget.leadSeconds(
                  prepareWindow: 40, resolveBudget: 15,
                  analysisBudget: AutoMixHandoffBudget.analysisBudget,
                  deckBAllowance: 12, tailAllowance: 8) == 80
                  && AutoMixHandoffBudget.leadSeconds(
                      prepareWindow: 120, resolveBudget: 15,
                      analysisBudget: AutoMixHandoffBudget.analysisBudget,
                      deckBAllowance: 12, tailAllowance: 8) == 120)
        check("handoffBudget.readinessDeadline",
              AutoMixHandoffBudget.readinessDeadline(deckBAllowance: 12) == 27
                  && AutoMixHandoffBudget.readinessDeadline(deckBAllowance: 2) == 20)

        let forced = values(forceBeatMatch: true).plannerConfig(outgoingBPM: 120)
        check("forceBeatMatch.gatesPushed",
              forced.neutralLoudnessDB == 240 && forced.clashTimbreDistance == 2
                  && forced.keyConfidenceThreshold == 2 && forced.maxBPMDeltaRatio == 0.25
                  && forced.maxRateDeviation == 0.08)
        let forcedNoTempo = values(forceBeatMatch: true, tempoMatch: false)
            .plannerConfig(outgoingBPM: 120)
        check("forceBeatMatch.tempoSwitchWins",
              forcedNoTempo.maxRateDeviation == 0 && !forcedNoTempo.tempoRampEnabled)
        check("forceBeatMatch.noAnalysisNoFabrication",
              isGapless(TransitionPlanner.plan(
                  outgoing: nil, incoming: clubIn, config: forced).plan))
        check("debugOverrides.disableSwitches",
              !values(disableDominantDeckBlend: true).plannerConfig(outgoingBPM: 120).dominantDeckBlend
                  && !values(disableTwoClockExchange: true).plannerConfig(outgoingBPM: 120).twoClockExchange)
        check("debugOverrides.defaultsShipped",
              defaultValues().transitionsEnabled && !defaultValues().forceBeatMatch
                  && defaultValues().headLatencyPinMS == nil
                  && !defaultValues().engineTraceEnabled)

        // Timbre-clash pair: demoted without the override,
        // beat-matched with it.
        let clashIn = makeAnalysis(bpm: 120, melProfile: profile(distance: 0.5))
        let clashPlain = TransitionPlanner.plan(outgoing: steadyOut, incoming: clashIn)
        let clashForced = TransitionPlanner.plan(
            outgoing: steadyOut, incoming: clashIn, config: forced)
        if case .crossfade = clashPlain.plan, case .beatMatched = clashForced.plan {
            check("forceBeatMatch.clashPair", true)
        } else {
            check("forceBeatMatch.clashPair", false)
        }

        // MARK: Fade curve remap

        let linearMid = AutoMixSettingsStore.FadeCurve.linear.remap(
            Float(sin(Double.pi / 4)), incoming: true, progress: 0.5)
        check("fadeCurve.linearMidpoint", near(Double(linearMid), 0.5, 0.01))
        check("fadeCurve.endpoints",
              AutoMixSettingsStore.FadeCurve.smooth.remap(0, incoming: true, progress: 0) == 0
                  && AutoMixSettingsStore.FadeCurve.smooth.remap(1, incoming: true, progress: 1) == 1
                  && AutoMixSettingsStore.FadeCurve.equalPower.remap(0.3, incoming: false, progress: 0.4) == 0.3)

        // MARK: Engine trace

        check("trace.coalesce",
              !EngineTraceCoalesce.shouldRecord(
                  value: 0.5, reason: .overlapAutomation,
                  lastValue: 0.5, lastReason: .overlapAutomation)
                  && EngineTraceCoalesce.shouldRecord(
                      value: 0.5, reason: .homeGain,
                      lastValue: 0.5, lastReason: .overlapAutomation)
                  && EngineTraceCoalesce.shouldRecord(
                      value: 0.6, reason: .overlapAutomation,
                      lastValue: 0.5, lastReason: .overlapAutomation))
        let levels = EngineTrace.levels(of: [0.5, -0.5, 0.5, -0.5])
        check("trace.levels", near(levels.rms, 0.5) && near(levels.peak, 0.5)
              && EngineTrace.levels(of: []).rms == 0)
        let ring = EngineTraceRing()
        ring.isEnabled = true
        for index in 0..<2050 {
            ring.record(.fader, .primary, .overlapAutomation,
                        Double(index) * 0.001, 0, 0)
        }
        check("trace.ringWrap",
              ring.snapshot().count == EngineTraceRing.capacity && ring.total == 2050)
        let rendered = EngineTrace.render(ring.snapshot(), reason: "selfcheck", total: ring.total)
        check("trace.render",
              rendered.contains("reason=selfcheck") && rendered.contains("rolled over"))
        ring.noteRenderUnderrun(lateMilliseconds: 30)
        check("trace.underrunSentinel", ring.underrunCount == 1)

#if os(iOS)
        // MARK: Rebuild gate

        var gate = EngineAudioPlayer.RebuildGate()
        check("rebuildGate.admits", gate.request(now: 100, engineRunning: true))
        check("rebuildGate.singleFlight",
              !gate.request(now: 100.1, engineRunning: true) && gate.finish())
        check("rebuildGate.suppression",
              !gate.request(now: 100.5, engineRunning: true))
        check("rebuildGate.suppressionPending",
              gate.pending && gate.consumePendingForReevaluation() && !gate.pending)
        check("rebuildGate.stoppedBypasses",
              gate.request(now: 100.6, engineRunning: false))

        // MARK: Prefetch window

        let limits = AutoMixPrefetchLimits()
        let longTracks = (0..<6).map { makeTrack(id: $0, durationSeconds: 300) }
        check("prefetch.windowBySeconds", limits.window(longTracks).count == 4)
        let shortTracks = (0..<10).map { makeTrack(id: $0, durationSeconds: 60) }
        check("prefetch.windowByCount", limits.window(shortTracks).count == 5)
        check("prefetch.permits",
              QueuePrefetcher.permits(connected: true, expensive: false, constrained: false,
                                      lowPower: false, inBackground: true)
                  && !QueuePrefetcher.permits(connected: true, expensive: false, constrained: false,
                                              lowPower: true, inBackground: false)
                  && !QueuePrefetcher.permits(connected: true, expensive: true, constrained: false,
                                              lowPower: false, inBackground: true)
                  && QueuePrefetcher.permits(connected: true, expensive: true, constrained: false,
                                             lowPower: false, inBackground: false)
                  && !QueuePrefetcher.permits(connected: false, expensive: false, constrained: false,
                                              lowPower: false, inBackground: false))
#endif

        // MARK: Lyrics sidecar round trip

        let sidecarOK = sidecarRoundTrip()
        check("sidecar.roundTrip", sidecarOK)

        return Result(passed: passed, total: total, failures: failures)
    }

    // MARK: - Fixtures

    private static func isGapless(_ plan: TransitionPlan) -> Bool {
        if case .gapless = plan { return true }
        return false
    }

    private static func defaultValues() -> AutoMixSettingsStore.Values {
        values()
    }

    private static func values(
        transitionsEnabled: Bool = true,
        scoreEnabled: Bool = true,
        intentEnabled: Bool = true,
        tempoMatch: Bool = true,
        forceBeatMatch: Bool = false,
        disableDominantDeckBlend: Bool = false,
        disableTwoClockExchange: Bool = false
    ) -> AutoMixSettingsStore.Values {
        AutoMixSettingsStore.Values(
            enabled: true, mode: .smart, transitionBars: 8, earlyEndBars: 4,
            tempoMatch: tempoMatch, maxTempoAdjustPercent: 5,
            skipQuietIntro: true, analyzeOnline: true, minConfidencePercent: 42,
            fallback: .fixedCrossfade, fadeCurve: .equalPower,
            prepareLeadSeconds: 90, albumOrderNoTransition: true,
            orderEnabled: true, loudnessCompensationEnabled: true,
            scoreEnabled: scoreEnabled, intentEnabled: intentEnabled,
            transitionsEnabled: transitionsEnabled,
            forceBeatMatch: forceBeatMatch,
            disableDominantDeckBlend: disableDominantDeckBlend,
            disableTwoClockExchange: disableTwoClockExchange,
            headLatencyPinMS: nil, engineTraceEnabled: false)
    }

    /// Zero-sum, unit-norm 40-band shape (the invariants
    /// of a real timbre profile).
    private static func unit(_ v: [Float]) -> [Float] {
        let mean = v.reduce(0, +) / Float(v.count)
        let centered = v.map { $0 - mean }
        let norm = centered.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
        return centered.map { $0 / norm }
    }

    private static let defaultProfile: [Float] = unit((0..<40).map { Float($0) })

    private static let contrastProfile: [Float] = {
        let smile = (0..<40).map { b -> Float in
            let x = (Float(b) - 19.5) / 19.5
            return x * x
        }
        let base = defaultProfile
        let dot = zip(smile, base).reduce(Float(0)) { $0 + $1.0 * $1.1 }
        return unit(zip(smile, base).map { $0 - dot * $1 })
    }()

    /// A profile sitting exactly `distance` (cosine
    /// distance) away from `defaultProfile`.
    private static func profile(distance: Float) -> [Float] {
        let cosine = 1 - distance
        let sine = (1 - cosine * cosine).squareRoot()
        return zip(defaultProfile, contrastProfile).map { cosine * $0 + sine * $1 }
    }

    private static func makeAnalysis(
        bpm: Double = 120,
        confidence: Double = 0.9,
        duration: TimeInterval = 200,
        introEnd: TimeInterval = 2,
        melProfile: [Float]? = nil,
        peakDBFS: Double? = -6
    ) -> TrackAnalysis {
        let barLength = 4 * 60 / bpm
        let downbeats = stride(from: 0.4, to: duration, by: barLength).map { $0 }
        let beats = stride(from: 0.4, to: duration, by: 60 / bpm).map { $0 }
        return TrackAnalysis(
            version: TrackAnalysis.currentVersion,
            bpm: bpm, bpmConfidence: confidence,
            beats: beats, downbeats: downbeats,
            phraseBoundaries: [150, 90, 30].filter { $0 < duration },
            rmsEnvelope: [Float](repeating: 0.5, count: Int(duration)),
            outroFadeStart: nil, introEnd: introEnd, duration: duration,
            melProfile: melProfile ?? defaultProfile,
            keyPitchClass: nil, keyIsMinor: false, keyConfidence: 0,
            vocalActivity: [], referenceLoudness: nil, peakDBFS: peakDBFS)
    }

    /// A club pair: exact 120 BPM grid from 0, confident,
    /// instrumental edges (vocals only mid-track) — the
    /// pair the intent layer calls cutCulture.
    private static func clubAnalysis() -> TrackAnalysis {
        let duration: TimeInterval = 240
        let beats = stride(from: 0.0, to: duration, by: 0.5).map { $0 }
        let downbeats = stride(from: 0, to: beats.count, by: 4).map { beats[$0] }
        var vocal = [Float](repeating: 0, count: Int(duration))
        for index in 40..<200 { vocal[index] = 0.8 }
        return TrackAnalysis(
            version: TrackAnalysis.currentVersion,
            bpm: 120, bpmConfidence: 0.99,
            beats: beats, downbeats: downbeats,
            phraseBoundaries: downbeats,
            rmsEnvelope: [Float](repeating: 0.5, count: Int(duration)),
            outroFadeStart: nil, introEnd: 0, duration: duration,
            melProfile: [], keyPitchClass: nil, keyIsMinor: false,
            keyConfidence: 0, vocalActivity: vocal,
            referenceLoudness: nil, peakDBFS: -6)
    }

#if os(iOS)
    private static func makeTrack(id: Int, durationSeconds: Int) -> Track {
        let json = "{\"id\":\(id),\"name\":\"t\(id)\",\"dt\":\(durationSeconds * 1000)}"
        return try! JSONDecoder().decode(Track.self, from: Data(json.utf8))
    }
#endif

    private static func sidecarRoundTrip() -> Bool {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("automix-selfcheck-\(ProcessInfo.processInfo.processIdentifier)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = dir.appendingPathComponent("song.mp3")
        guard FileManager.default.createFile(atPath: audio.path, contents: Data([0])) else {
            return false
        }
        let lines = [
            LyricLine(time: 1.5, text: "第一行"),
            LyricLine(time: 5.25, text: "第二行"),
            LyricLine(time: 9.0, text: "第三行"),
        ]
        guard LyricsSidecar.write(lines: lines, for: audio),
              let loaded = Audition.Lyrics.load(for: audio),
              loaded.count == 3,
              abs(loaded[1].time - 5.25) < 0.01 else { return false }
        // An instrumental marker body is worth no file.
        let instrumental = dir.appendingPathComponent("inst.mp3")
        _ = FileManager.default.createFile(atPath: instrumental.path, contents: Data([0]))
        return !LyricsSidecar.write("[00:01.00]纯音乐，请欣赏", for: instrumental)
    }
}
