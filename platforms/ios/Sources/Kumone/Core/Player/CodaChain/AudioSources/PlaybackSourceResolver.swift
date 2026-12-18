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

/// NetEase answers a refused song with a fee type (Cyanic's
/// `SongURLData` carries no business code, so the refusal is read
/// from fee / payed / playability).
enum NeteaseRefusal {
    static func describe(fee: Int, payed: Bool?) -> String {
        switch fee {
        case 1: return "VIP 专属，当前账号没有播放权限"
        case 4: return payed == true ? "没有返回播放地址" : "付费专辑，需要购买"
        default: return "没有返回播放地址"
        }
    }

    @MainActor
    static func describe(track: Track, fee: Int?, payed: Bool?) -> String {
        if let reason = track.playability(
            privilege: nil, isLoggedIn: AccountStore.shared.isLoggedIn,
            vipType: AccountStore.shared.vipType).reason {
            return reason
        }
        return describe(fee: fee ?? track.fee, payed: payed)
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
    }

    /// Once every platform has answered and the best falls short of
    /// the expected tier, how long the custom sources still have to
    /// beat it, rather than the rest of the race's window.
    static let catchUp: TimeInterval = 2.5

    // MARK: - Resolve merging (perf fix 6.1)

    /// The three pre-resolve paths (LX gate task, PlayerService
    /// direct resolve, queue prefetcher) used to race the same
    /// next track independently. Resolves now merge here: one
    /// in-flight race per merge key, and a successful full
    /// result is reused for a short TTL. Only duplicate asks
    /// disappear — the race itself, its result, and start
    /// latency are unchanged.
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
    }

    private static var inFlightResolves: [MergeKey: Task<Resolution, Never>] = [:]
    private static var recentResults: [MergeKey: (resolution: Resolution, validUntil: Date)] = [:]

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
            offline: SettingsManager.shared.isOffline)

        if let recent = recentResults[key], Date() < recent.validUntil {
            await recordBestOfferIfNeeded(
                track: track, purpose: purpose, excluded: excluded,
                wanted: wanted, resolution: recent.resolution)
            return recent.resolution
        }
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
        if let source = resolution.source, !source.isTrial {
            let validUntil = min(
                Date().addingTimeInterval(60),
                source.expiresAt?.addingTimeInterval(-10) ?? .distantFuture)
            if validUntil > Date() {
                recentResults[key] = (resolution, validUntil)
                pruneRecentResults()
            }
        }
        await recordBestOfferIfNeeded(
            track: track, purpose: purpose, excluded: excluded,
            wanted: wanted, resolution: resolution)
        return resolution
    }

    private static func pruneRecentResults() {
        let now = Date()
        recentResults = recentResults.filter { $0.value.validUntil > now }
    }

    /// A fresh full resolution records the best offer, so a
    /// local copy that good need not race next time. Only an
    /// unexcluded, full-length playback resolution counts.
    /// Applied per caller so a playback caller joining a
    /// prefetch-started race still records it.
    private static func recordBestOfferIfNeeded(
        track: Track, purpose: CodaChainResolvePurpose,
        excluded: Set<AudioSourceID>, wanted: QualityRace.Goal,
        resolution: Resolution) async {
        guard purpose == .playback, excluded.isEmpty,
              let source = resolution.source, !source.isTrial else { return }
        await BestOfferMemory.shared.record(
            playbackKey: track.playbackKey, goal: wanted,
            best: source.qualityToken ?? source.quality?.lxType)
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
                track: track, quality: quality, copies: localCopies) {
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
            copies: localCopies) {
            resolution.source = local.source
            resolution.attemptedSources = [local.source.sourceID]
            logEnd(track: track, chosen: "\(local.source.sourceID.rawValue) local",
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
            if let winner = custom.source {
                resolution.source = await CodaChainCacheBridge.shared.resolvedSource(
                    from: winner, track: track, requestedQuality: quality)
            }
            finish(&resolution, track: track, start: start)
            return resolution
        }

        // The race, with decrypt-failure retries: a winner
        // whose file cannot be made playable is set aside (its
        // pin, or its whole source) and the race runs again,
        // three times at most.
        var retryExcluded = raceExcluded
        for _ in 0...AudioSourceResolver.decryptRetryLimit {
            let raced = await resolveRace(
                track: track, query: query, goal: wanted,
                excluding: retryExcluded, purpose: purpose)
            resolution.failure.sources += raced.failure.sources
            resolution.failure.official = resolution.failure.official ?? raced.failure.official
            resolution.attemptedSources.formUnion(raced.attemptedSources)
            guard let winner = raced.source else { break }
            do {
                let playable = try await ResolvedAudioSource(
                    id: winner.sourceID,
                    stream: AudioSourceStream(
                        url: winner.url, quality: winner.quality,
                        qualityToken: winner.qualityToken, bitrate: winner.bitrate,
                        title: nil, format: winner.format, headers: winner.headers,
                        expiresAt: winner.expiresAt, isTrial: winner.isTrial,
                        pin: winner.pin)).playable()
                if playable.url != winner.url {
                    resolution.source = await CodaChainCacheBridge.shared.resolvedSource(
                        from: playable, track: track, requestedQuality: wanted.wanted)
                } else {
                    resolution.source = winner
                }
                break
            } catch {
                let classified = CodaChainResolveError.classify(error, source: winner.sourceID)
                resolution.failure.sources.append(.init(
                    source: winner.sourceID, kind: .decryptFailed,
                    reason: classified.errorDescription ?? "加密文件无法播放"))
                if let pin = winner.pin {
                    await CodaChainCustomSourceResults.shared.markUnplayable(query, pin)
                } else {
                    retryExcluded.insert(winner.sourceID)
                }
                if Task.isCancelled { break }
            }
        }

        // A local copy better than the race's best plays
        // instead (the race may have settled below it).
        if purpose != .qualityProbe,
           let better = await betterLocalCopy(
            track: track, quality: quality, than: resolution.source,
            copies: localCopies) {
            resolution.source = better
        }

        finish(&resolution, track: track, start: start)
        return resolution
    }

    // MARK: - Local answer

    private struct LocalAnswer {
        let source: ResolvedSource
    }

    private static func localAnswer(track: Track, quality: AudioQuality,
                                    goal: QualityRace.Goal,
                                    mode: PlaybackSourceMode,
                                    copies: [CodaChainCacheBridge.LocalCopy]) async -> LocalAnswer? {
        let bridge = CodaChainCacheBridge.shared
        guard let copy = copies.first(where: {
            Self.localPlays(copy: $0, goal: goal, floor: nil)
        }) ?? copies.first else { return nil }
        let floor = await BestOfferMemory.shared.floor(
            playbackKey: track.playbackKey, goal: goal)
        guard Self.localPlays(copy: copy, goal: goal, floor: floor) else { return nil }
        let sourceID: AudioSourceID = copy.isDownload ? .local : .cache
        return LocalAnswer(source: await bridge.resolvedSource(
            from: ResolvedAudioSource(id: sourceID, stream: copy.stream),
            track: track, requestedQuality: quality))
    }

    /// A local copy plays without a race when it meets the
    /// goal, or reaches the best-offer floor (Coda's local
    /// gate; the floor is nil when nothing recent is known).
    private static func localPlays(copy: CodaChainCacheBridge.LocalCopy,
                                   goal: QualityRace.Goal, floor: Int?) -> Bool {
        let tier = copy.stream.quality
        if let floor {
            return AudioSourceTiers.rank(tier ?? .standard) >= floor
        }
        return goal.meetsTier(tier)
    }

    /// Any local copy at all (the offline answer).
    private static func anyLocalAnswer(track: Track,
                                       quality: AudioQuality,
                                       copies: [CodaChainCacheBridge.LocalCopy]) async -> LocalAnswer? {
        let bridge = CodaChainCacheBridge.shared
        guard let copy = copies.first else { return nil }
        let sourceID: AudioSourceID = copy.isDownload ? .local : .cache
        return LocalAnswer(source: await bridge.resolvedSource(
            from: ResolvedAudioSource(id: sourceID, stream: copy.stream),
            track: track, requestedQuality: quality))
    }

    /// The best local copy when it outranks the race's answer
    /// (or the race found nothing).
    private static func betterLocalCopy(track: Track, quality: AudioQuality,
                                        than winner: ResolvedSource?,
                                        copies: [CodaChainCacheBridge.LocalCopy]) async -> ResolvedSource? {
        let bridge = CodaChainCacheBridge.shared
        guard let copy = copies.max(by: {
            AudioSourceTiers.rank($0.stream.quality ?? .standard)
                < AudioSourceTiers.rank($1.stream.quality ?? .standard)
        }) else { return nil }
        let localRank = AudioSourceTiers.rank(copy.stream.quality ?? .standard)
        if let winner,
           localRank <= AudioSourceTiers.rank(winner.quality ?? .standard) {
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

        /// An encrypted file plays only once downloaded whole; the
        /// custom race has already waited for a quick one.
        var isSlow: Bool {
            switch self {
            case .platform(_, let stream), .custom(let stream):
                // An encrypted file plays only once decrypted
                // whole (Cyanic has no streaming decrypt hook),
                // custom answers included.
                return CodaChainEncryptedAudio.isEncrypted(stream.url)
                    || PlaybackSourceResolver.isEncryptedContainer(stream)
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
    /// only when nothing has a full stream.
    private static func resolveRace(track: Track, query: AudioSourceQuery,
                                    goal: QualityRace.Goal,
                                    excluding excluded: Set<AudioSourceID>,
                                    purpose: CodaChainResolvePurpose) async -> Resolution {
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
        var trialBox = TrialBox()

        if asksOwn, let own, await own.isAvailable() {
            ids.append(own.id)
            entries.append {
                switch await AudioSourceResolver.attempt(
                    own, query: query, quality: wanted,
                    timeout: AudioSourceResolver.timeout(for: own.id)) {
                case .found(let stream) where !stream.isTrial:
                    return .found(.platform(own.id, stream), stream.quality)
                case .found(let stream):
                    await trialBox.keep(stream, source: own.id)
                    return .failed("仅提供试听片段", nil)
                case .failed(let failure):
                    return .failed(failure.reason, nil)
                }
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
                    return .failed("仅提供试听片段", nil)
                case .failed(let failure):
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
                        return .failed(AudioSourceMiss.noMatch.errorDescription ?? "", nil)
                    }
                    if stream.isTrial { return .failed("仅提供试听片段", nil) }
                    return .found(.custom(stream), stream.quality)
                } catch {
                    return .failed(PlaybackFailure.describe(error), nil)
                }
            }
        }
        let platformCount = entries.count - (usesCustom ? 1 : 0)
        guard !entries.isEmpty else {
            resolution.failure.reason = "没有可用的音源"
            resolution.error = .noSourceAvailable
            return resolution
        }

        let (winner, answers) = await QualityRace.run(
            entries, goal: goal, deadline: deadline,
            catchUp: platformCount > 0 ? (lead: platformCount, seconds: catchUp) : nil,
            isSlow: { $0.isSlow })

        var attempted = Set<AudioSourceID>()
        for (index, id) in ids.enumerated() {
            guard case .failed(let reason, _)? = answers[index] else { continue }
            attempted.insert(id)
            let kind = CodaChainResolveError.classify(
                AudioSourceMiss.noStream(reason), source: id).kind
            resolution.failure.sources.append(.init(source: id, kind: kind, reason: reason))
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
            resolution.source = await CodaChainCacheBridge.shared.resolvedSource(
                from: (try? await resolved.playable()) ?? resolved,
                track: track, requestedQuality: wanted)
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
    static func officialQualities(track: Track) async -> SectionResult {
        let query = AudioSourceQuery(track: track)
        guard let own = AudioSourceResolver.ownPlatformSource(query) else {
            return SectionResult(failure: "没有官方音源")
        }
        return await sectionResult(source: own, query: query)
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

    /// Containers Cyanic cannot play without decryption (QQ mflac /
    /// mgg, encrypted MP4). The official QQ route returns a playable
    /// purl, so this only fires on custom-source answers.
    nonisolated static func isEncryptedContainer(_ stream: AudioSourceStream) -> Bool {
        let ext = (stream.format ?? stream.url.pathExtension).lowercased()
        return ["mflac", "mgg", "qmc0", "qmc2", "qmc3", "qmcflac", "qmcogg"].contains(ext)
    }

    nonisolated static func isEncryptedContainer(_ source: ResolvedSource) -> Bool {
        let ext = (source.format ?? source.url.pathExtension).lowercased()
        return ["mflac", "mgg", "qmc0", "qmc2", "qmc3", "qmcflac", "qmcogg"].contains(ext)
    }

    private static func finish(_ resolution: inout Resolution, track: Track, start: Date) {
        if resolution.source == nil {
            if resolution.failure.sources.isEmpty {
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
        DiagnosticLogStore.shared.append(
            level: resolution.source == nil ? .warning : .info,
            category: "音源解析",
            message: "《\(track.name)》→ \(chosen)",
            detail: "耗时 \(String(format: "%.1f", Date().timeIntervalSince(start)))s"
                + " 尝试=\(resolution.attemptedSources.map(\.rawValue).sorted())"
                + (resolution.failure.lines.isEmpty ? "" : " 失败=\(resolution.failure.lines)"), runCategory: .source)
    }
}
#endif
