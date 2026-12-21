#if os(iOS)
import Foundation

// 移植自 Coda 0.1.7 `PlaybackSourceResolver.swift`。适配点：
// - 模式口径用 Cyanic `PlaybackSourceMode`（automatic / official /
//   thirdParty），对应 Coda 的 auto / official / custom。
// - 本地优先：下载文件 → 音乐缓存（账号模式只命中官方来源缓存，
//   沿用 PlayerService 现行规则）→ 最佳报价门控（本地档位不低于
//   报价地板时免竞速）→ 多源竞速 → 试听片段兜底。
// - Cyanic 无 ContentDecryption：加密容器（mflac/mgg 等）判
//   decryptFailed 并换候选，不整文件下载解密。

/// Why a track cannot play, in words the listener can act on.
struct PlaybackFailure: Equatable, Sendable {
    /// The track's own platform, named in front of its answer.
    var platform: String?
    /// What the track's own platform answered.
    var official: String?
    /// Why nothing was asked, or what happened when no source answered.
    var reason: String?
    var sources: [AudioSourceResolver.Failure] = []

    /// The song and each thing that was tried, one per line.
    func message(for track: Track) -> String {
        (["《\(track.name)》无法播放"] + lines).joined(separator: "\n")
    }

    var lines: [String] {
        var lines: [String] = []
        if let official { lines.append(platform.map { Self.line($0, official) } ?? official) }
        if let reason { lines.append(reason) }
        if let custom = sources.first(where: { $0.source.isImported }) {
            lines.append(Self.line(custom.source.displayName, custom.reason))
        }
        // Platforms that failed the same way share a line.
        var grouped: [(reason: String, names: [String])] = []
        for failure in sources where !failure.source.isImported {
            if let index = grouped.firstIndex(where: { $0.reason == failure.reason }) {
                grouped[index].names.append(failure.source.displayName)
            } else {
                grouped.append((failure.reason, [failure.source.displayName]))
            }
        }
        lines += grouped.map { Self.line($0.names.joined(separator: "、"), $0.reason) }
        return lines
    }

    private static func line(_ name: String, _ reason: String) -> String {
        // Platform errors often open with the platform's own name.
        reason.hasPrefix(name) ? reason : "\(name)：\(reason)"
    }

    static func describe(_ error: Error) -> String {
        if error is CancellationError { return "请求被取消" }
        if let chain = error as? CodaChainResolveError {
            return chain.errorDescription ?? "解析失败"
        }
        let value = error as NSError
        guard value.domain == NSURLErrorDomain else { return error.localizedDescription }
        switch value.code {
        case NSURLErrorTimedOut: return "连接超时"
        case NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed,
             NSURLErrorInternationalRoamingOff:
            return "没有网络连接"
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            return "找不到服务器（域名解析失败）"
        case NSURLErrorCannotConnectToHost: return "无法连接服务器"
        case NSURLErrorNetworkConnectionLost: return "网络连接中断"
        case NSURLErrorCancelled: return "请求被取消"
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid:
            return "服务器证书无效"
        case NSURLErrorBadServerResponse: return "服务器响应异常"
        default: return value.localizedDescription
        }
    }
}

/// The one way every platform's track turns into something playable.
/// `PlaybackSourceMode` decides who is asked: the platforms (the
/// track's own among them), the LX custom sources, or all of them
/// in one race, each asked for the expected tier. Local copies and
/// the best-offer floor answer before the race; the platform's
/// preview comes last. Every source that fails leaves a reason.
@MainActor
enum PlaybackSourceResolver {
    struct Resolution: Sendable {
        var source: ResolvedSource?
        var attemptedSources: Set<AudioSourceID> = []
        var failure = PlaybackFailure()
        /// The contract error when `source` is nil.
        var error: CodaChainResolveError = .noSourceAvailable
        /// Set by `resolveRace` when the winner's file could not be
        /// made playable: the pin to set aside (custom winners), or
        /// the source that failed decryption. The caller retries the
        /// way Coda does (custom alone, or a re-race without the own
        /// platform) instead of re-racing everyone.
        var decryptRetryPin: CustomSourcePin?
        var decryptRetrySource: AudioSourceID?
    }

    /// Once every platform has answered and the best falls short of
    /// the expected tier, how long the custom sources still have to
    /// beat it, rather than the rest of the race's window.
    static let catchUp: TimeInterval = 2.5

    // MARK: - Resolve merging (perf fix 6.1)

    /// The three pre-resolve paths (LX gate task, PlayerService
    /// direct resolve, queue prefetcher) used to race the same
    /// next track independently. Identical in-flight asks merge
    /// here (one race per merge key, priority included); a
    /// finished resolution is never reused — the next ask races
    /// again, as in Coda.
    private struct MergeKey: Hashable {
        let playbackKey: String
        let menuTier: String
        let mode: String
        /// playback and prefetch share the "playable" class
        /// (their races are identical; the best-offer record
        /// is applied per caller after the shared result).
        /// download and qualityProbe keep their own classes.
        let purposeClass: String
        let excluded: String
        let goal: String
        let offline: Bool
        /// A playback ask never joins a prefetch-started race: the
        /// two run at different custom-source staging (Coda keeps
        /// their resolutions apart the same way).
        let priority: Int
    }

    private static var inFlightResolves: [MergeKey: Task<Resolution, Never>] = [:]

    static func resolve(_ track: Track, quality: AudioQuality,
                        purpose: CodaChainResolvePurpose = .playback,
                        excluding excluded: Set<AudioSourceID> = []) async -> Resolution {
        let goal = QualityRace.Goal.current
        // A tier named for this song (a panel pick) is judged
        // strictly — picking master waits for the master round
        // instead of settling for Hi-Res. The slider's 最高
        // stop arrives as the current goal itself and stays
        // non-strict.
        let wanted = goal.wanted == quality ? goal : QualityRace.Goal(
            wanted: quality, strict: true,
            spatial: QualityRace.Goal.spatialTiers.contains(quality))
        let mode = SettingsManager.shared.playbackSourceMode
        let purposeClass: String
        switch purpose {
        case .playback, .prefetch: purposeClass = "playable"
        case .download: purposeClass = "download"
        case .qualityProbe: purposeClass = "probe"
        }
        let key = MergeKey(
            playbackKey: track.playbackKey,
            menuTier: quality.menuTier.rawValue,
            mode: mode.rawValue,
            purposeClass: purposeClass,
            excluded: excluded.map(\.rawValue).sorted().joined(separator: ","),
            goal: "\(wanted.wanted.rawValue)|\(wanted.strict)|\(wanted.spatial)",
            offline: SettingsManager.shared.isOffline,
            priority: CodaChainCustomSourcePriority.current.rawValue)

        if let running = inFlightResolves[key] {
            let resolution = await running.value
            await recordBestOfferIfNeeded(
                track: track, purpose: purpose, excluded: excluded,
                wanted: wanted, resolution: resolution)
            return resolution
        }
        let task = Task {
            await resolveUnmerged(
                track, quality: quality, purpose: purpose,
                excluding: excluded, wanted: wanted, mode: mode)
        }
        inFlightResolves[key] = task
        let resolution = await task.value
        inFlightResolves[key] = nil
        await recordBestOfferIfNeeded(
            track: track, purpose: purpose, excluded: excluded,
            wanted: wanted, resolution: resolution)
        return resolution
    }

    /// A fresh full resolution records the best offer, so a
    /// local copy that good need not race next time. Only an
    /// unexcluded, full-length resolution counts. Applied
    /// per caller so a playback caller joining a
    /// prefetch-started race still records it.
    private static func recordBestOfferIfNeeded(
        track: Track, purpose: CodaChainResolvePurpose,
        excluded: Set<AudioSourceID>, wanted: QualityRace.Goal,
        resolution: Resolution) async {
        // Only a race winner counts: a local copy that answered
        // first says nothing about what the sources had (Coda
        // records in its race-opening path only). fix227 item
        // 3: a prefetch race is a full resolution too, so it
        // records as well — that is what lets the next
        // pre-resolve lock instead of laddering. An official
        // fallback winner in third-party mode does not
        // record: it says the custom sources had nothing,
        // not that the official tier is the best offer.
        guard purpose == .playback || purpose == .prefetch,
              excluded.isEmpty,
              let source = resolution.source, !source.isTrial,
              !source.officialFallback,
              source.sourceID != .local, source.sourceID != .cache else { return }
        await BestOfferMemory.shared.record(
            playbackKey: track.playbackKey, goal: wanted,
            best: source.qualityToken ?? source.quality?.lxType,
            sourceRaw: source.sourceID.rawValue, pin: source.pin)
    }

    /// Best-offer lock (fix227 item 3): resolves at
    /// the remembered tier from the remembered
    /// source. Returns nil — and the caller runs the
    /// full ladder, whose result re-records the
    /// memory — when the memory is absent, expired,
    /// mode-incompatible, or the direct resolve fails
    /// or serves below the remembered rank. The lock
    /// therefore never lands below what the last full
    /// resolution found; the automatic-highest-tier
    /// behaviour is preserved by the fallback, not
    /// by re-racing every time.
    private static func bestOfferLock(
        track: Track, quality: AudioQuality, goal: QualityRace.Goal,
        mode: PlaybackSourceMode, query: AudioSourceQuery
    ) async -> ResolvedSource? {
        guard let offer = await BestOfferMemory.shared.lockOffer(
            playbackKey: track.playbackKey, goal: goal),
              let sourceRaw = offer.sourceRaw else { return nil }
        let sourceID = AudioSourceID(rawValue: sourceRaw)
        // A custom winner cannot lock an official-mode
        // resolve; an official winner cannot lock
        // third-party mode, where custom sources go
        // first and the official answer is only the
        // fallback.
        if mode == .official, offer.pin != nil { return nil }
        if mode == .thirdParty, offer.pin == nil { return nil }
        let resolved: ResolvedAudioSource
        do {
            if let pin = offer.pin {
                let stream = try await LXHostCoordinator.shared.resolvePin(
                    query: query, pin: pin)
                resolved = try await ResolvedAudioSource(
                    id: .custom, stream: stream).playable()
            } else {
                let tierQuality = offer.best.flatMap { AudioQuality(lxType: $0) } ?? quality
                let single = await AudioSourceResolver.resolve(
                    track, source: sourceID, quality: tierQuality)
                guard let winner = single.source else {
                    logBestOfferFallback(
                        track: track, offer: offer, reason: "记忆源无结果")
                    return nil
                }
                resolved = try await winner.playable()
            }
        } catch {
            logBestOfferFallback(
                track: track, offer: offer,
                reason: PlaybackFailure.describe(error))
            return nil
        }
        let servedRank = AudioSourceTiers.rank(
            token: resolved.qualityToken ?? resolved.quality?.lxType)
        let rememberedRank = AudioSourceTiers.rank(token: offer.best)
        guard resolved.quality != nil, !resolved.isTrial,
              let servedRank, let rememberedRank,
              servedRank >= rememberedRank else {
            logBestOfferFallback(
                track: track, offer: offer, reason: "实供档低于记忆档")
            return nil
        }
        DiagnosticLogStore.shared.append(
            level: .info, category: "音源解析",
            message: "最优档记忆命中",
            detail: "《\(track.name)》\(resolved.displayName) \(offer.best ?? "?")，跳过阶梯预解析",
            runCategory: .source)
        return await CodaChainCacheBridge.shared.resolvedSource(
            from: resolved, track: track, requestedQuality: quality)
    }

    private static func logBestOfferFallback(
        track: Track, offer: BestOfferMemory.Offer, reason: String
    ) {
        DiagnosticLogStore.shared.append(
            level: .info, category: "音源解析",
            message: "最优档记忆失效回落",
            detail: "《\(track.name)》记忆档 \(offer.best ?? "?")：\(reason)，回全量阶梯",
            runCategory: .source)
    }

    private static func resolveUnmerged(
        _ track: Track, quality: AudioQuality,
        purpose: CodaChainResolvePurpose,
        excluding excluded: Set<AudioSourceID>,
        wanted: QualityRace.Goal, mode: PlaybackSourceMode) async -> Resolution {
        let start = Date()
        let query = AudioSourceQuery(track: track)
        var resolution = Resolution()
        resolution.failure.platform = query.origin?.displayName

        // Local copies are judged once per resolve and handed
        // down (perf fix 1.5): the offline answer, the local
        // gate and the post-race better-copy check used to
        // re-scan the cache three times.
        let localCopies = purpose == .qualityProbe
            ? []
            : await CodaChainCacheBridge.shared.localCopies(for: track)

        // Offline: a local copy at any tier, else the network
        // reason — no race is started without a network.
        if SettingsManager.shared.isOffline, purpose != .qualityProbe {
            if let local = await anyLocalAnswer(
                track: track, quality: quality, copies: localCopies,
                excluding: excluded) {
                resolution.source = local.source
                resolution.attemptedSources = [local.source.sourceID]
                logEnd(track: track, chosen: "\(local.source.sourceID.rawValue) local",
                       start: start, resolution: resolution)
                return resolution
            }
            resolution.failure.reason = "没有网络连接"
            resolution.error = .networkFailure(reason: "没有网络连接")
            logEnd(track: track, chosen: "none", start: start, resolution: resolution)
            return resolution
        }

        // 1) Local copies first: a copy meeting the goal (or the
        // best-offer floor) plays without a race.
        if purpose != .qualityProbe,
           let local = await localAnswer(
            track: track, quality: quality, goal: wanted, mode: mode,
            copies: localCopies, excluding: excluded) {
            resolution.source = local.source
            resolution.attemptedSources = [local.source.sourceID]
            logEnd(track: track, chosen: "\(local.source.sourceID.rawValue) local",
                   start: start, resolution: resolution)
            return resolution
        }

        // 1.5) Best-offer lock (fix227 item 3): a
        // fresh memory of the last full resolution
        // resolves straight at the remembered tier
        // and source, skipping the ladder. Prefetch
        // purpose only — a playback resolve keeps the
        // full race, so the automatic-highest-tier
        // bottom line at playback start is unchanged;
        // the locked answer reaches playback through
        // the shared prefetch cache.
        if purpose == .prefetch, excluded.isEmpty,
           let locked = await bestOfferLock(
            track: track, quality: quality, goal: wanted,
            mode: mode, query: query) {
            resolution.source = locked
            resolution.attemptedSources = [locked.sourceID]
            logEnd(track: track, chosen: "\(locked.sourceID.rawValue) best-offer",
                   start: start, resolution: resolution)
            return resolution
        }

        // 2) The race, shaped by the source mode.
        var raceExcluded = excluded
        switch mode {
        case .thirdParty:
            raceExcluded.formUnion([.netease, .qq, .kugou, .kuwo])
        case .official:
            raceExcluded.insert(.custom)
        case .automatic:
            break
        }
        if purpose == .download {
            // Downloads follow the imported LX sources only (Cyanic's
            // existing download rule); the custom race answers alone.
            let custom = await AudioSourceResolver.resolve(track, quality: quality, excluding: excluded)
            resolution.attemptedSources = custom.attemptedSources
            resolution.failure.sources = custom.failures
            if custom.source == nil, custom.attemptedSources.isEmpty, custom.failures.isEmpty {
                // Nothing was asked: no custom source is enabled
                // (fix166 guidance, same as the playback race).
                resolution.failure.sources = [.init(
                    source: .custom, kind: .other, reason: "没有启用的自定义音源")]
                resolution.error = .noCustomSourceEnabled
            }
            if let winner = custom.source {
                resolution.source = await CodaChainCacheBridge.shared.resolvedSource(
                    from: winner, track: track, requestedQuality: quality)
            }
            finish(&resolution, track: track, start: start)
            return resolution
        }

        // The race. A winner whose file cannot be made playable
        // is retried the way Coda retries it: a custom winner's
        // pin is set aside and the custom sources are asked alone
        // (`AudioSourceResolver.resolve` loops the decrypt limit
        // itself); the own platform's decrypt failure re-races
        // once without it; another platform's failure stands and
        // the local fallback below decides. The own platform's
        // answer is reused across these passes (Coda's known
        // official answer), never re-asked.
        // Third-party priority at the 最高 stop judges the
        // custom race strictly (fix166): the Hi-Res floor
        // no longer counts as met there, so the custom
        // sources' master tier is what automatic playback
        // lands on. The official fallback below keeps the
        // slider's own goal.
        let raceGoal = mode == .thirdParty && !wanted.strict && wanted.wanted == .master
            ? QualityRace.Goal(wanted: .master, strict: true, spatial: wanted.spatial)
            : wanted
        let ownMemo = OwnAnswerBox()
        let raced = await resolveRace(
            track: track, query: query, goal: raceGoal,
            excluding: raceExcluded, purpose: purpose, ownMemo: ownMemo,
            holdForCustom: mode == .automatic && !wanted.strict)
        resolution.failure.sources += raced.failure.sources
        resolution.failure.official = resolution.failure.official ?? raced.failure.official
        resolution.attemptedSources.formUnion(raced.attemptedSources)
        if case .noCustomSourceEnabled = raced.error {
            resolution.error = .noCustomSourceEnabled
        }
        if let winner = raced.source {
            resolution.source = winner
        } else if let pin = raced.decryptRetryPin, !Task.isCancelled {
            await customDecryptRetry(
                pin: pin, track: track, quality: quality, query: query,
                excluding: raceExcluded, resolution: &resolution)
        } else if let failedSource = raced.decryptRetrySource,
                  failedSource == query.origin, !Task.isCancelled {
            BatteryUsageStore.shared.noteResolutionRetry()
            var nextExcluded = raceExcluded
            nextExcluded.insert(failedSource)
            let retry = await resolveRace(
                track: track, query: query, goal: wanted,
                excluding: nextExcluded, purpose: purpose, ownMemo: ownMemo)
            resolution.failure.sources += retry.failure.sources
            resolution.attemptedSources.formUnion(retry.attemptedSources)
            if let winner = retry.source {
                resolution.source = winner
            } else if let pin = retry.decryptRetryPin, !Task.isCancelled {
                await customDecryptRetry(
                    pin: pin, track: track, quality: quality, query: query,
                    excluding: nextExcluded, resolution: &resolution)
            }
        }

        // Third-party priority (fix166, user定版): the
        // custom sources answer first, at their best tier;
        // the official platforms are asked only when the
        // custom sources gave nothing playable at all, and
        // the fallback is named as such. A custom source
        // that was never asked (none enabled) keeps the
        // guidance outcome instead of silently falling back.
        var officialFallback = false
        // The gate is whether custom sources are enabled
        // at all (fix166 review M2): with none enabled the
        // guidance outcome stands and no official fallback
        // runs; with some enabled, a first pass that gave
        // nothing playable — asked and failed, excluded by
        // stream attempts, or hung to the window — falls
        // back.
        let customEnabled = CodaChainCustomSourceStore.shared.hasEnabledSources
        if resolution.source == nil, mode == .thirdParty,
           purpose == .playback || purpose == .prefetch,
           !Task.isCancelled, customEnabled,
           !isGuidanceError(resolution.error) {
            var fallbackExcluded = excluded
            fallbackExcluded.insert(.custom)
            let fallback = await resolveRace(
                track: track, query: query, goal: wanted,
                excluding: fallbackExcluded, purpose: purpose, ownMemo: ownMemo)
            resolution.failure.sources += fallback.failure.sources
            resolution.failure.official = resolution.failure.official ?? fallback.failure.official
            resolution.attemptedSources.formUnion(fallback.attemptedSources)
            if let winner = fallback.source {
                var winner = winner
                winner.officialFallback = true
                resolution.source = winner
                officialFallback = true
                DiagnosticLogStore.shared.append(
                    level: .info, category: "音源解析",
                    message: "第三方优先：自定义源无可播结果，已用官方音源兜底",
                    detail: "《\(track.name)》来源：\(winner.sourceID.displayName) \(winner.qualityToken ?? winner.quality?.lxType ?? "")",
                    runCategory: .source)
            } else if let failedSource = fallback.decryptRetrySource,
                      failedSource == query.origin, !Task.isCancelled {
                var nextExcluded = fallbackExcluded
                nextExcluded.insert(failedSource)
                let retry = await resolveRace(
                    track: track, query: query, goal: wanted,
                    excluding: nextExcluded, purpose: purpose, ownMemo: ownMemo)
                resolution.failure.sources += retry.failure.sources
                resolution.attemptedSources.formUnion(retry.attemptedSources)
                if let winner = retry.source {
                    var winner = winner
                    winner.officialFallback = true
                    resolution.source = winner
                    officialFallback = true
                    DiagnosticLogStore.shared.append(
                        level: .info, category: "音源解析",
                        message: "第三方优先：自定义源无可播结果，已用官方音源兜底",
                        detail: "《\(track.name)》来源：\(winner.sourceID.displayName) \(winner.qualityToken ?? winner.quality?.lxType ?? "")",
                        runCategory: .source)
                }
            }
        }

        // A local copy better than the race's best plays
        // instead (the race may have settled below it). Once
        // the official fallback ran, official copies count
        // too (fix166): the fallback already left strict
        // third-party territory.
        if purpose != .qualityProbe,
           let better = await betterLocalCopy(
            track: track, quality: quality, than: resolution.source,
            mode: officialFallback ? .automatic : mode,
            copies: localCopies, excluding: excluded) {
            resolution.source = better
        }

        finish(&resolution, track: track, start: start)
        return resolution
    }

    /// Coda's custom decrypt retry: the pin is set aside and the
    /// custom sources are asked alone; their resolver loops the
    /// decrypt limit itself, so no platform is re-asked.
    private static func customDecryptRetry(
        pin: CustomSourcePin, track: Track, quality: AudioQuality,
        query: AudioSourceQuery, excluding excluded: Set<AudioSourceID>,
        resolution: inout Resolution) async {
        BatteryUsageStore.shared.noteResolutionRetry()
        await CodaChainCustomSourceResults.shared.markUnplayable(query, pin)
        let custom = await AudioSourceResolver.resolve(
            track, quality: quality, excluding: excluded)
        resolution.failure.sources += custom.failures
        resolution.attemptedSources.formUnion(custom.attemptedSources)
        if let winner = custom.source {
            resolution.source = await CodaChainCacheBridge.shared.resolvedSource(
                from: winner, track: track, requestedQuality: quality)
        }
    }

    /// The own platform's answer, reused across the decrypt
    /// retries of one resolve (Coda passes its known official
    /// answer from pass to pass instead of asking twice).
    private actor OwnAnswerBox {
        enum Outcome {
            case found(AudioSourceStream)
            case trial(AudioSourceStream)
            case failed(AudioSourceResolver.Failure)
        }
        private(set) var outcome: Outcome?
        func store(_ outcome: Outcome) { self.outcome = outcome }
    }

    /// Classified failures by source, so the race's failure
    /// sheet keeps each source's real kind (timeout, no
    /// permission, …) instead of re-deriving it from wording.
    private actor FailureBox {
        private(set) var failures: [AudioSourceID: AudioSourceResolver.Failure] = [:]
        func store(_ failure: AudioSourceResolver.Failure) {
            if failures[failure.source] == nil { failures[failure.source] = failure }
        }
    }

    // MARK: - Local answer

    private struct LocalAnswer {
        let source: ResolvedSource
    }

    private static func localAnswer(track: Track, quality: AudioQuality,
                                    goal: QualityRace.Goal,
                                    mode: PlaybackSourceMode,
                                    copies: [CodaChainCacheBridge.LocalCopy],
                                    excluding excluded: Set<AudioSourceID>) async -> LocalAnswer? {
        let bridge = CodaChainCacheBridge.shared
        let floor = await BestOfferMemory.shared.floor(
            playbackKey: track.playbackKey, goal: goal)
        // Copies are judged in order (download first, then the
        // best cache copy), each against the goal and the floor;
        // a copy whose source just failed is set aside (Coda's
        // `skipsLocalCopies`). A cached copy answers only in a
        // mode its origin belongs to: an official-sourced cache
        // file playing in third-party mode is the official
        // source by another name.
        guard let copy = copies.first(where: { copy in
            let id: AudioSourceID = copy.isDownload ? .local : .cache
            return !excluded.contains(id)
                && Self.copyPlaysInMode(copy, mode: mode)
                && Self.localPlays(copy: copy, goal: goal, floor: floor)
        }) else { return nil }
        let sourceID: AudioSourceID = copy.isDownload ? .local : .cache
        return LocalAnswer(source: await bridge.resolvedSource(
            from: ResolvedAudioSource(id: sourceID, stream: copy.stream),
            track: track, requestedQuality: quality))
    }

    /// Whether a local copy may answer in `mode`. Downloads
    /// are the listener's own files and answer in every mode.
    /// A cached copy carries its origin: official mode hits
    /// official-sourced cache only, third-party mode hits
    /// custom-sourced cache only, automatic hits both. A copy
    /// with no recorded origin predates origin labels and is
    /// read as official-sourced.
    private static func copyPlaysInMode(
        _ copy: CodaChainCacheBridge.LocalCopy, mode: PlaybackSourceMode
    ) -> Bool {
        if copy.isDownload { return true }
        switch mode {
        case .automatic:
            return true
        case .official:
            return !isCustomOrigin(copy)
        case .thirdParty:
            return isCustomOrigin(copy)
        }
    }

    /// Custom-sourced cache: the entry names its pin
    /// (provider label), or its source label is a pin's
    /// "source · platform" rather than a platform's own name.
    private static func isCustomOrigin(_ copy: CodaChainCacheBridge.LocalCopy) -> Bool {
        if copy.entry?.providerLabel != nil { return true }
        guard let label = copy.cachedFrom else { return false }
        let officialLabels: Set<String> = [
            AudioSourceID.netease.displayName,
            AudioSourceID.qq.displayName,
            AudioSourceID.kugou.displayName,
            AudioSourceID.kuwo.displayName,
        ]
        return !officialLabels.contains(label)
    }

    /// A local copy plays without a race when it meets the
    /// goal's tier, or reaches the best-offer floor (Coda's
    /// local gate: `meetsTier` or `rank >= floor`; an unknown
    /// tier ranks -1, as `AudioCache.rank`).
    private static func localPlays(copy: CodaChainCacheBridge.LocalCopy,
                                   goal: QualityRace.Goal, floor: Int?) -> Bool {
        if goal.meetsTier(copy.stream.quality) { return true }
        guard let floor else { return false }
        return (copy.stream.quality.map(AudioSourceTiers.rank) ?? -1) >= floor
    }

    /// Any local copy at all (the offline answer).
    private static func anyLocalAnswer(track: Track,
                                       quality: AudioQuality,
                                       copies: [CodaChainCacheBridge.LocalCopy],
                                       excluding excluded: Set<AudioSourceID>) async -> LocalAnswer? {
        let bridge = CodaChainCacheBridge.shared
        guard let copy = copies.first(where: { copy in
            !excluded.contains(copy.isDownload ? .local : .cache)
        }) else { return nil }
        let sourceID: AudioSourceID = copy.isDownload ? .local : .cache
        return LocalAnswer(source: await bridge.resolvedSource(
            from: ResolvedAudioSource(id: sourceID, stream: copy.stream),
            track: track, requestedQuality: quality))
    }

    /// The best local copy when it outranks the race's answer
    /// (or the race found nothing).
    private static func betterLocalCopy(track: Track, quality: AudioQuality,
                                        than winner: ResolvedSource?,
                                        mode: PlaybackSourceMode,
                                        copies: [CodaChainCacheBridge.LocalCopy],
                                        excluding excluded: Set<AudioSourceID>) async -> ResolvedSource? {
        let bridge = CodaChainCacheBridge.shared
        // The mode's origin rule applies here too: on a tie
        // the local copy stays, so an official-sourced cache
        // file would otherwise replace a custom winner at the
        // same tier in third-party mode.
        let usable = copies.filter { copy in
            !excluded.contains(copy.isDownload ? .local : .cache)
                && Self.copyPlaysInMode(copy, mode: mode)
        }
        guard let copy = usable.max(by: {
            ($0.stream.quality.map(AudioSourceTiers.rank) ?? -1)
                < ($1.stream.quality.map(AudioSourceTiers.rank) ?? -1)
        }) else { return nil }
        // At least as good as the race's answer plays instead
        // (Coda `playBetterLocalCopy`: `>=`, ties stay local).
        let localRank = copy.stream.quality.map(AudioSourceTiers.rank) ?? -1
        if let winner,
           localRank < (winner.quality.map(AudioSourceTiers.rank) ?? -1) {
            return nil
        }
        let sourceID: AudioSourceID = copy.isDownload ? .local : .cache
        return await bridge.resolvedSource(
            from: ResolvedAudioSource(id: sourceID, stream: copy.stream),
            track: track, requestedQuality: quality)
    }

    // MARK: - Race

    private enum Candidate: @unchecked Sendable {
        case platform(AudioSourceID, AudioSourceStream)
        case custom(AudioSourceStream)

        /// An encrypted stream decrypts inline while it plays
        /// (the streaming decryptor is installed), so a platform
        /// answer waits `slowGrace` only when its file must land
        /// whole before it can play — never, with streaming
        /// decryption (Coda `requiresWholeFileDecryption`). A
        /// custom answer is never slow here: the custom race
        /// has already waited for a quick one (Coda).
        var isSlow: Bool {
            switch self {
            case .platform(_, let stream):
                return CodaChainEncryptedAudio.requiresWholeFileDecryption(stream.url)
            case .custom:
                return false
            }
        }

        var sourceID: AudioSourceID {
            switch self {
            case .platform(let id, _): return id
            case .custom: return .custom
            }
        }
    }

    /// Every enabled platform (the track's own among them) and,
    /// unless excluded, the custom sources in one race, all started
    /// at once, each asked for the expected tier: the first answer
    /// serving it plays; failing that, the best answer once all
    /// have answered or the deadline passed. The custom sources
    /// share the deadline so their best arrives before it ends;
    /// once every platform answered short of the tier, the rest
    /// have `catchUp` seconds to beat them. A trial fragment plays
    /// only when nothing has a full stream. The winner is made
    /// playable before it is mapped (and cached): a file that
    /// cannot be decrypted never reaches the cache fill, and the
    /// caller retries it Coda's way via the decrypt markers.
    private static func resolveRace(track: Track, query: AudioSourceQuery,
                                    goal: QualityRace.Goal,
                                    excluding excluded: Set<AudioSourceID>,
                                    purpose: CodaChainResolvePurpose,
                                    ownMemo: OwnAnswerBox,
                                    holdForCustom: Bool = false) async -> Resolution {
        var resolution = Resolution()
        resolution.failure.platform = query.origin?.displayName
        let wanted = goal.wanted
        let racePurpose: AudioSourceResolver.Purpose = purpose == .prefetch ? .prefetch : .playback

        let others = await AudioSourceResolver.platformCandidates(
            query, excluding: excluded, purpose: racePurpose)
        let own = AudioSourceResolver.ownPlatformSource(query)
        let asksOwn = own.map { !excluded.contains($0.id) } ?? false

        var entries: [@Sendable () async -> QualityRace.Answer<Candidate>] = []
        var ids: [AudioSourceID] = []
        let trialBox = TrialBox()
        let failureBox = FailureBox()

        if asksOwn, let own, await own.isAvailable() {
            ids.append(own.id)
            entries.append {
                await Self.ownEntry(
                    own: own, query: query, goal: goal,
                    memo: ownMemo, trialBox: trialBox, failureBox: failureBox)
            }
        }
        for source in others {
            ids.append(source.id)
            entries.append {
                switch await AudioSourceResolver.attempt(
                    source, query: query, quality: wanted,
                    timeout: AudioSourceResolver.timeout(for: source.id)) {
                case .found(let stream) where !stream.isTrial:
                    return .found(.platform(source.id, stream), stream.quality)
                case .found:
                    await failureBox.store(.init(
                        source: source.id, kind: .noStream, reason: "仅提供试听片段"))
                    return .failed("仅提供试听片段", nil)
                case .failed(let failure):
                    await failureBox.store(failure)
                    return .failed(failure.reason, nil)
                }
            }
        }
        let deadline = QualityRace.Deadline(
            after: goal.spatial ? QualityRace.spatialWindow : QualityRace.window)
        let custom = LXCustomAudioSource()
        let customAvailable = await custom.isAvailable()
        let usesCustom = !excluded.contains(.custom) && customAvailable
        if usesCustom {
            ids.append(.custom)
            entries.append {
                do {
                    let stream = try await AudioSourceResolver.withTimeout(
                        AudioSourceResolver.importedTimeout) {
                        try await custom.resolve(query, goal: goal, within: deadline)
                    }
                    guard let stream else {
                        await failureBox.store(.init(
                            source: .custom, kind: .noMatch,
                            reason: AudioSourceMiss.noMatch.errorDescription ?? ""))
                        return .failed(AudioSourceMiss.noMatch.errorDescription ?? "", nil)
                    }
                    if stream.isTrial {
                        await failureBox.store(.init(
                            source: .custom, kind: .noStream, reason: "仅提供试听片段"))
                        return .failed("仅提供试听片段", nil)
                    }
                    return .found(.custom(stream), stream.quality)
                } catch {
                    let classified = CodaChainResolveError.classify(error, source: .custom)
                    let reason = classified.errorDescription ?? PlaybackFailure.describe(error)
                    await failureBox.store(.init(
                        source: .custom, kind: classified.kind, reason: reason))
                    return .failed(reason, nil)
                }
            }
        }
        let platformCount = entries.count - (usesCustom ? 1 : 0)
        guard !entries.isEmpty else {
            resolution.failure.reason = "没有可用的音源"
            // Third-party mode with no custom source to ask still
            // names the custom sources as the failure (Coda), and
            // the error is the guidance case (fix166): the player
            // presents it as an import / mode-switch prompt, not
            // as a resolve failure.
            if excluded.isSuperset(of: [.netease, .qq, .kugou, .kuwo]), !customAvailable {
                resolution.failure.sources = [.init(
                    source: .custom, kind: .other, reason: "没有启用的自定义音源")]
                resolution.error = .noCustomSourceEnabled
            } else {
                resolution.error = .noSourceAvailable
            }
            return resolution
        }

        // Automatic mode at the 最高 stop (fix166): an
        // official answer meeting only the Hi-Res floor is
        // held while the custom sources are still resolving,
        // so their master tier is not cut off by a fast
        // official answer; the hold releases the moment the
        // custom entry answers or the window ends.
        let customIndex = usesCustom ? ids.firstIndex(of: .custom) : nil
        let (winner, answers) = await QualityRace.run(
            entries, goal: goal, deadline: deadline,
            catchUp: platformCount > 0 ? (lead: platformCount, seconds: catchUp) : nil,
            isSlow: { $0.isSlow },
            holdIndex: holdForCustom ? customIndex : nil,
            holdBelowRank: holdForCustom ? AudioSourceTiers.fineRank(goal.wanted) : nil)

        var attempted = Set<AudioSourceID>()
        let boxedFailures = await failureBox.failures
        for (index, id) in ids.enumerated() {
            guard case .failed(let reason, _)? = answers[index] else { continue }
            attempted.insert(id)
            let failure = boxedFailures[id] ?? .init(
                source: id,
                kind: CodaChainResolveError.classify(
                    AudioSourceMiss.noStream(reason), source: id).kind,
                reason: reason)
            resolution.failure.sources.append(failure)
            if id == query.origin { resolution.failure.official = reason }
        }
        resolution.attemptedSources = attempted

        if let winner, case .found(let candidate, _)? = answers[winner] {
            attempted.insert(candidate.sourceID)
            resolution.attemptedSources = attempted
            let stream: AudioSourceStream
            switch candidate {
            case .platform(_, let found): stream = found
            case .custom(let found): stream = found
            }
            let resolved = ResolvedAudioSource(id: candidate.sourceID, stream: stream)
            do {
                let playable = try await resolved.playable()
                resolution.source = await CodaChainCacheBridge.shared.resolvedSource(
                    from: playable, track: track, requestedQuality: wanted)
            } catch {
                let classified = CodaChainResolveError.classify(error, source: candidate.sourceID)
                let reason = classified.errorDescription ?? "加密文件无法播放"
                resolution.failure.sources.append(.init(
                    source: candidate.sourceID, kind: .decryptFailed, reason: reason))
                resolution.decryptRetryPin = candidate.sourceID == .custom ? stream.pin : nil
                resolution.decryptRetrySource = candidate.sourceID
                if candidate.sourceID == query.origin {
                    resolution.failure.official = reason
                }
            }
            return resolution
        }

        // None has a full stream: the platform's preview, if it gave one.
        if let trial = await trialBox.stream {
            let resolved = ResolvedAudioSource(id: trial.source, stream: trial.stream)
            resolution.source = await CodaChainCacheBridge.shared.resolvedSource(
                from: resolved, track: track, requestedQuality: wanted)
            return resolution
        }
        // The platform preview is an official answer: in
        // third-party mode it must not slip in as a cross-mode
        // fallback.
        if !excluded.contains(query.origin ?? .custom),
           let rawPreview = track.sourceMetadata["previewURL"],
           let url = URL(string: rawPreview) {
            let stream = AudioSourceStream(url: url, quality: .standard,
                                           qualityToken: "preview", isTrial: true)
            let resolved = ResolvedAudioSource(id: query.origin ?? .custom, stream: stream)
            resolution.source = await CodaChainCacheBridge.shared.resolvedSource(
                from: resolved, track: track, requestedQuality: wanted)
            return resolution
        }
        return resolution
    }

    /// The own platform's race entry. The spatial mix is asked
    /// for alone first (Coda's official probe): a platform
    /// without it answers lower, which the wanted-tier ask then
    /// decides. The probe calls the source directly, outside
    /// `attempt`, so a missing spatial file never benches the
    /// source in the failure memory. The outcome is memoized
    /// for the resolve's decrypt retries.
    private static func ownEntry(
        own: any AudioSource, query: AudioSourceQuery, goal: QualityRace.Goal,
        memo: OwnAnswerBox, trialBox: TrialBox,
        failureBox: FailureBox) async -> QualityRace.Answer<Candidate> {
        if let outcome = await memo.outcome {
            switch outcome {
            case .found(let stream):
                return .found(.platform(own.id, stream), stream.quality)
            case .trial(let stream):
                await trialBox.keep(stream, source: own.id)
                await failureBox.store(.init(
                    source: own.id, kind: .noStream, reason: "仅提供试听片段"))
                return .failed("仅提供试听片段", nil)
            case .failed(let failure):
                await failureBox.store(failure)
                return .failed(failure.reason, nil)
            }
        }
        if goal.spatial, !QualityRace.Goal.spatialTiers.contains(goal.wanted) {
            let probed: AudioSourceStream?
            do {
                probed = try await AudioSourceResolver.withTimeout(
                    AudioSourceResolver.timeout(for: own.id)) {
                    // Coda asks its own platform for `.sky` here;
                    // Cyanic's `.surround` is the same level
                    // (`.atmos` is the effect tier, not spatial).
                    try await own.resolve(query, quality: .surround)
                }
            } catch {
                probed = nil
            }
            if let probed, !probed.isTrial,
               QualityRace.Goal.spatialTiers.contains(probed.quality ?? .standard) {
                await memo.store(.found(probed))
                return .found(.platform(own.id, probed), probed.quality)
            }
        }
        switch await AudioSourceResolver.attempt(
            own, query: query, quality: goal.wanted,
            timeout: AudioSourceResolver.timeout(for: own.id)) {
        case .found(let stream) where !stream.isTrial:
            await memo.store(.found(stream))
            return .found(.platform(own.id, stream), stream.quality)
        case .found(let stream):
            await memo.store(.trial(stream))
            await trialBox.keep(stream, source: own.id)
            await failureBox.store(.init(
                source: own.id, kind: .noStream, reason: "仅提供试听片段"))
            return .failed("仅提供试听片段", nil)
        case .failed(let failure):
            await memo.store(.failed(failure))
            await failureBox.store(failure)
            return .failed(failure.reason, nil)
        }
    }

    private actor TrialBox {
        private(set) var stream: (source: AudioSourceID, stream: AudioSourceStream)?
        func keep(_ stream: AudioSourceStream, source: AudioSourceID) {
            if self.stream == nil { self.stream = (source, stream) }
        }
    }

    // MARK: - Quality options (source picker)

    /// One source's picker section: its rows, or the refusal
    /// that restricts the whole section.
    struct SectionResult {
        var options: [SourceQualityOption] = []
        var failure: String?
        var isRestricted = false
    }

    /// The track's own platform's official tiers (per-song).
    /// A missing own source names the plugin state (stage 4):
    /// the platform plugin is not enabled, or it is enabled but
    /// declares no stream source.
    static func officialQualities(track: Track) async -> SectionResult {
        let query = AudioSourceQuery(track: track)
        guard let own = AudioSourceResolver.ownPlatformSource(query) else {
            return SectionResult(failure: query.origin.map { missingOwnSourceReason($0) } ?? "没有官方音源")
        }
        return await sectionResult(source: own, query: query)
    }

    /// Why a track's own platform has no stream source to ask.
    @MainActor
    private static func missingOwnSourceReason(_ origin: AudioSourceID) -> String {
        guard let provider = MusicProvider(rawValue: origin.rawValue) else {
            return "没有官方音源"
        }
        if PluginManager.shared.platform(for: provider) == nil {
            return "\(origin.displayName)插件未启用"
        }
        return "\(origin.displayName)插件未提供音源"
    }

    /// One other account platform's tiers.
    static func platformQualities(track: Track, source id: AudioSourceID) async -> SectionResult {
        let query = AudioSourceQuery(track: track)
        guard let source = AudioSourceResolver.platformSource(id) else {
            return SectionResult(failure: "没有找到这首歌或暂无可播放音质")
        }
        return await sectionResult(source: source, query: query)
    }

    /// The local copies' rows.
    static func localQualities(track: Track) async -> [SourceQualityOption] {
        let query = AudioSourceQuery(track: track)
        return (try? await LocalAudioSource().qualityOptions(query)) ?? []
    }

    /// Marks platform rows whose tier is already in the music
    /// cache (Coda's 已缓存 mark on platform rows).
    static func markingCached(_ options: [SourceQualityOption],
                              track: Track) async -> [SourceQualityOption] {
        let copies = await CodaChainCacheBridge.shared.localCopies(for: track)
        guard let cached = copies.first(where: { !$0.isDownload }) else { return options }
        return options.map { option in
            var copy = option
            if option.effectiveQuality == cached.cachedQuality {
                copy.cachedFrom = cached.cachedFrom
                copy.cachedQuality = cached.cachedQuality
            }
            return copy
        }
    }

    private static func sectionResult(source: any AudioSource,
                                      query: AudioSourceQuery) async -> SectionResult {
        do {
            let options = try await source.qualityOptions(query)
            if options.isEmpty {
                return SectionResult(failure: "没有找到这首歌或暂无可播放音质")
            }
            let restricted = !options.contains(where: \.available)
            return SectionResult(
                options: await markingCached(
                    SourceQualityOption.unified(options), track: query.track),
                failure: restricted
                    ? (options.first?.restriction ?? options.first?.unavailableReason)
                    : nil,
                isRestricted: restricted)
        } catch let error as CodaChainResolveError where error.kind == .noPermission {
            return SectionResult(
                failure: error.errorDescription, isRestricted: true)
        } catch {
            return SectionResult(failure: PlaybackFailure.describe(error))
        }
    }

    // MARK: - Helpers

    private static func isGuidanceError(_ error: CodaChainResolveError) -> Bool {
        if case .noCustomSourceEnabled = error { return true }
        return false
    }

    private static func finish(_ resolution: inout Resolution, track: Track, start: Date) {
        // One line per source platform, custom first
        // (fix166): the own platform and its match source
        // used to repeat the same refusal (QQ 无权限 twice
        // in one failure list), and the custom sources'
        // reason — the one the user can act on — was buried
        // behind official refusals. Official no-permission
        // lines stay as supporting detail after it.
        var seen = Set<String>()
        resolution.failure.sources = resolution.failure.sources.filter {
            seen.insert("\($0.source.displayName)|\($0.reason)").inserted
        }
        resolution.failure.sources.sort {
            ($0.source == .custom ? 0 : 1) < ($1.source == .custom ? 0 : 1)
        }
        if resolution.source == nil {
            if case .noCustomSourceEnabled = resolution.error {
                // The guidance case keeps its identity (fix166):
                // folding it into `allSourcesFailed` is what
                // turned a fixable setup state into an ERROR.
            } else if resolution.failure.sources.isEmpty {
                resolution.error = .noSourceAvailable
            } else {
                resolution.error = .allSourcesFailed(resolution.failure.sources.map {
                    .init(source: $0.source, kind: $0.kind, reason: $0.reason)
                })
            }
        }
        let chosen = resolution.source.map {
            "\($0.sourceID.rawValue) \($0.qualityToken ?? $0.quality?.lxType ?? "?")"
        } ?? "none"
        logEnd(track: track, chosen: chosen, start: start, resolution: resolution)
    }

    private static func logEnd(track: Track, chosen: String, start: Date, resolution: Resolution) {
        // The no-custom-source guidance state is not a failure
        // (fix166): it logs at info, so prefetch rounds do not
        // fill the log with warnings for a setup state.
        let guidance: Bool = {
            if case .noCustomSourceEnabled = resolution.error { return true }
            return false
        }()
        DiagnosticLogStore.shared.append(
            level: resolution.source == nil && !guidance ? .warning : .info,
            category: "音源解析",
            message: "《\(track.name)》→ \(chosen)",
            detail: "耗时 \(String(format: "%.1f", Date().timeIntervalSince(start)))s"
                + " 尝试=\(resolution.attemptedSources.map(\.rawValue).sorted())"
                + (resolution.failure.lines.isEmpty ? "" : " 失败=\(resolution.failure.lines)"), runCategory: .source)
    }
}
#endif
