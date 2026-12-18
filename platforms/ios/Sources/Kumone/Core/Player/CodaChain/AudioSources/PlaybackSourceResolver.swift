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
    struct Resolution {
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

    static func resolve(_ track: Track, quality: AudioQuality,
                        purpose: CodaChainResolvePurpose = .playback,
                        excluding excluded: Set<AudioSourceID> = []) async -> Resolution {
        let start = Date()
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
        let query = AudioSourceQuery(track: track)
        var resolution = Resolution()
        resolution.failure.platform = query.origin?.displayName

        // 1) Local copies first: download, then cache. A cached copy
        // at or above the best-offer floor plays without a race.
        if purpose != .qualityProbe,
           let local = await localAnswer(track: track, quality: quality, goal: wanted, mode: mode) {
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

        let raced = await resolveRace(
            track: track, query: query, goal: wanted,
            excluding: raceExcluded, purpose: purpose)
        resolution = raced

        // 3) An encrypted winner Cyanic cannot play is set aside and
        // the race runs again without it (custom: without that pin).
        if let winner = resolution.source, Self.isEncryptedContainer(winner) {
            let reason = "返回的是加密文件（\(winner.format ?? winner.url.pathExtension)），当前链路无法解密播放"
            resolution.failure.sources.append(.init(
                source: winner.sourceID, kind: .decryptFailed, reason: reason))
            if let pin = winner.pin {
                await CodaChainCustomSourceResults.shared.markUnplayable(query, pin)
            }
            var retryExcluded = raceExcluded
            if winner.sourceID != .custom { retryExcluded.insert(winner.sourceID) }
            let retry = await resolveRace(
                track: track, query: query, goal: wanted,
                excluding: retryExcluded, purpose: purpose)
            resolution.failure.sources += retry.failure.sources
            resolution.attemptedSources.formUnion(retry.attemptedSources)
            resolution.source = retry.source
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
                                    mode: PlaybackSourceMode) async -> LocalAnswer? {
        let bridge = CodaChainCacheBridge.shared
        // Downloads always win: the user asked for the file.
        if let downloaded = await bridge.downloadedSource(for: track) {
            return LocalAnswer(source: await bridge.resolvedSource(
                from: ResolvedAudioSource(id: .local, stream: downloaded),
                track: track, requestedQuality: quality))
        }
        guard let cached = await bridge.cachedEntry(for: track, requestedQuality: quality) else {
            return nil
        }
        // 账号模式只命中官方来源的缓存，不静默播三方源缓存文件
        // （沿用 PlayerService 现行规则）。
        if mode == .official, !(cached.sourceLabel?.contains("官方") ?? false) {
            return nil
        }
        let cachedRank = AudioSourceTiers.rank(token: cached.servedQuality)
            ?? AudioQuality(rawValue: cached.quality).map(AudioSourceTiers.rank)
            ?? 0
        // Best-offer floor: a local copy at least as good as anything
        // the sources had plays without asking again. Without a
        // recent offer, a copy meeting the goal also plays at once;
        // a short copy still races (the sources may have better now).
        let floor = await BestOfferMemory.shared.floor(
            playbackKey: track.playbackKey, goal: goal)
        let meetsGoal = goal.meetsTier(
            AudioQuality(lxType: cached.servedQuality ?? "")
                ?? AudioQuality(rawValue: cached.quality))
        guard floor.map({ cachedRank >= $0 }) ?? meetsGoal else { return nil }
        guard let stream = await bridge.cachedSource(for: track, requestedQuality: quality) else {
            return nil
        }
        return LocalAnswer(source: await bridge.resolvedSource(
            from: ResolvedAudioSource(id: .cache, stream: stream),
            track: track, requestedQuality: quality))
    }

    // MARK: - Race

    private enum Candidate: @unchecked Sendable {
        case platform(AudioSourceID, AudioSourceStream)
        case custom(AudioSourceStream)

        /// An encrypted file plays only once downloaded whole; the
        /// custom race has already waited for a quick one.
        var isSlow: Bool {
            switch self {
            case .platform(_, let stream):
                return PlaybackSourceResolver.isEncryptedContainer(stream)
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
            // A full resolution records the best offer, so a local
            // copy that good need not race next time.
            await BestOfferMemory.shared.record(
                playbackKey: track.playbackKey, goal: goal,
                best: stream.qualityToken ?? stream.quality?.lxType)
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

    /// Every tier the sources serve for this song: the own
    /// platform's official tiers first (per-song), then the other
    /// platforms', then the local files. A source that refuses
    /// contributes greyed rows with the reason instead of vanishing.
    ///
    /// Custom (LX script) sources are *not* probed here: script
    /// probes are slow and can hang, so the picker asks for them
    /// separately (`customQualities`) only when the user taps
    /// 「查询其余」.
    ///
    /// `forPicker` is the 音源优选 panel's scope (user,
    /// 2026-12-18): the panel shows no 酷狗/酷我 sections, so it
    /// neither lists nor probes them. The playback race builds
    /// its candidates separately (`platformCandidates` with the
    /// mode's exclusion set) and is untouched by this flag.
    static func availableQualities(track: Track, forPicker: Bool = false) async -> [SourceQualityOption] {
        let query = AudioSourceQuery(track: track)
        let panelExcluded: Set<AudioSourceID> = forPicker ? [.kugou, .kuwo] : []
        var options: [SourceQualityOption] = []
        var seen = Set<String>()
        func add(_ new: [SourceQualityOption]) {
            for option in new where seen.insert(option.id).inserted {
                options.append(option)
            }
        }
        if let own = AudioSourceResolver.ownPlatformSource(query),
           !panelExcluded.contains(own.id) {
            add(await optionsOrGreyed(source: own, query: query))
        }
        for source in await AudioSourceResolver.platformCandidates(query, excluding: panelExcluded) {
            add(await optionsOrGreyed(source: source, query: query))
        }
        add((try? await LocalAudioSource().qualityOptions(query)) ?? [])
        return sortedOptions(options, origin: query.origin)
    }

    /// The custom (LX script) sources' tiers for this song,
    /// probed on demand. Empty when no custom source is enabled.
    static func customQualities(track: Track) async -> [SourceQualityOption] {
        let query = AudioSourceQuery(track: track)
        guard await LXCustomAudioSource().isAvailable() else { return [] }
        return await optionsOrGreyed(source: LXCustomAudioSource(), query: query)
    }

    private static func sortedOptions(_ options: [SourceQualityOption],
                                      origin: AudioSourceID?) -> [SourceQualityOption] {
        options.sorted {
            let left = $0.sourceID == origin ? 0 : 1
            let right = $1.sourceID == origin ? 0 : 1
            if left != right { return left < right }
            return AudioSourceTiers.rank($0.quality) > AudioSourceTiers.rank($1.quality)
        }
    }

    private static func optionsOrGreyed(source: any AudioSource,
                                        query: AudioSourceQuery) async -> [SourceQualityOption] {
        do {
            return try await source.qualityOptions(query)
        } catch let error as CodaChainResolveError {
            // The platform refuses this account: grey the tiers the
            // song's resource table says exist, with the reason.
            return AudioQuality.tiersLowToHigh.reversed().map { tier in
                SourceQualityOption(
                    quality: tier, token: tier.lxType,
                    title: SourceQualityOption.unifiedTitle(quality: tier),
                    sourceID: source.id, available: false,
                    unavailableKind: error.kind,
                    unavailableReason: error.errorDescription)
            }
        } catch {
            return []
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
                + (resolution.failure.lines.isEmpty ? "" : " 失败=\(resolution.failure.lines)"))
    }
}
#endif
