#if os(iOS)
import Foundation

// 各平台自身的流源（Coda 中位于各平台目录的 `*AudioSource`）。
// 网易云 / QQ 只调用其既有公开解析接口（`NeteaseAPI`、
// `QQMusicAPI`），不改平台代码；酷狗 / 酷我沿用现有匿名直链接口
// （`KugouCatalogClient.playURL` / `KuwoCatalogClient.playURL`）。
// 跨平台提问先经 `AudioSourceTrackMatcher` 找到同一录音再取流，
// 绝不拿原平台 ID 去问另一平台。

/// NetEase's own stream source (account route).
struct NeteaseAudioSource: AudioSource {
    let id = AudioSourceID.netease

    func isAvailable() async -> Bool { true }

    func isSignedIn() async -> Bool {
        MeloXNeteaseDirectClient.shared.isLoggedIn
    }

    func resolve(_ query: AudioSourceQuery, quality: AudioQuality) async throws -> AudioSourceStream? {
        // Signed out, the official outer link still answers for
        // freely playable songs (Coda asks the official interface
        // in guest state too); the refusal reason names the
        // account when nothing plays.
        let track: Track
        if query.originCode == "wy" {
            track = query.track
        } else {
            guard let matched = await AudioSourceTrackMatcher.matchedTrack(query, on: "wy") else {
                throw AudioSourceMiss.noMatch
            }
            track = matched
        }
        guard track.id > 0 else { throw AudioSourceMiss.noMatch }
        await AccountStore.shared.ensureVIPInfo()
        let data: SongURLData?
        do {
            data = try await NeteaseAPI.officialPlaybackURL(for: track, quality: quality)
        } catch {
            throw CodaChainResolveError.classify(error, source: id)
        }
        guard let data, let rawURL = data.url, !rawURL.isEmpty,
              let url = URL(string: rawURL) else {
            throw AudioSourceMiss.noStream(
                NeteaseRefusal.describe(fee: data?.fee ?? track.fee, payed: data?.payed))
        }
        let served = NeteaseAPI.officialQuality(for: data)
        // Coda judges a preview by `freeTrialInfo` alone; a duration
        // heuristic would demote full streams whose metadata length
        // disagrees with the file.
        let isTrial = data.freeTrialInfo != nil
        return AudioSourceStream(
            url: NeteaseCDNHost.preferred(for: url),
            quality: served,
            qualityToken: served?.lxType,
            bitrate: data.br > 0 ? data.br : nil,
            title: served.map {
                SourceQualityOption.unifiedTitle(quality: $0, bitrate: data.br > 0 ? data.br : nil)
            },
            format: data.type,
            isTrial: isTrial)
    }

    func qualityOptions(_ query: AudioSourceQuery) async throws -> [SourceQualityOption] {
        let track: Track
        if query.originCode == "wy" {
            track = query.track
        } else {
            guard let matched = await AudioSourceTrackMatcher.matchedTrack(query, on: "wy") else {
                return []
            }
            track = matched
        }
        await AccountStore.shared.ensureVIPInfo()
        let allowPremium = await AccountStore.shared.hasActiveVIP
        let names = await NeteaseAPI.officialQualityNames(
            for: track.id, duration: track.duration,
            allowPremium: allowPremium,
            availability: track.audioAvailability)
        let playable = Set(names)
        let signedIn = await isSignedIn()
        // The song's own resource table names every tier it has
        // a file for; tiers this account cannot play stay listed
        // with their restriction instead of vanishing.
        var options: [SourceQualityOption] = []
        for tier in [AudioQuality.master, .atmos, .dolby, .surround,
                     .hires, .lossless, .exhigh, .standard] {
            let hasFile = track.audioAvailability.supports(
                neteaseLevel: tier.neteaseLevel)
            if hasFile == false { continue }
            if playable.contains(tier.lxType) {
                options.append(SourceQualityOption(
                    quality: tier, token: tier.lxType,
                    title: SourceQualityOption.unifiedTitle(
                        quality: tier, provider: "wy"),
                    sourceID: id))
            } else if hasFile == true {
                let restriction = signedIn
                    ? SourceQualityOption.noTierPermission
                    : "网易云账号未登录"
                options.append(SourceQualityOption(
                    quality: tier, token: tier.lxType,
                    title: SourceQualityOption.unifiedTitle(
                        quality: tier, provider: "wy"),
                    sourceID: id, available: false,
                    unavailableKind: .noPermission,
                    unavailableReason: restriction,
                    restriction: restriction))
            }
        }
        if options.isEmpty, !playable.isEmpty {
            options = playable.compactMap { token in
                AudioQuality(lxType: token).map {
                    SourceQualityOption(
                        quality: $0, token: token,
                        title: SourceQualityOption.unifiedTitle(
                            quality: $0, provider: "wy"),
                        sourceID: id)
                }
            }
        }
        if options.isEmpty {
            throw CodaChainResolveError.noPermission(
                source: id,
                reason: signedIn ? "当前账号没有这首歌的播放权限" : "网易云账号未登录")
        }
        return SourceQualityOption.unified(options)
    }
}

/// QQ Music's own stream source (account route).
struct QQAudioSource: AudioSource {
    let id = AudioSourceID.qq

    func isAvailable() async -> Bool { true }

    func isSignedIn() async -> Bool {
        await MainActor.run { QQMusicSessionStore.shared.isLoggedIn }
    }

    func resolve(_ query: AudioSourceQuery, quality: AudioQuality) async throws -> AudioSourceStream? {
        // Playback reads the same renewed cookie as account
        // reads; the stored cookie alone can carry a musickey
        // QQ has already rotated away.
        let cookie = await QQMusicSessionStore.shared.freshCookie()
        guard let cookie, await isAvailable() else {
            throw AudioSourceMiss.noPermission("QQ 音乐账号未登录")
        }
        let track: Track
        if query.originCode == "tx" {
            track = query.track
        } else {
            guard let matched = await AudioSourceTrackMatcher.matchedTrack(query, on: "tx") else {
                throw AudioSourceMiss.noMatch
            }
            track = matched
        }
        let songMid = track.sourceMetadata["songmid"] ?? String(track.id)
        let mediaMid = track.sourceMetadata["strMediaMid"]?.isEmpty == false
            ? track.sourceMetadata["strMediaMid"]
            : track.sourceMetadata["media_mid"]
        // Step down tier by tier from the requested tier; QQ's vkey
        // answer names the file it really served, so a downgraded
        // answer is labelled truthfully and the race judges it.
        // A tier refusal (no permission for that tier, a missing
        // file) steps down like any other miss — aborting on the
        // first refusal made a master request fail outright even
        // when lossless would have played, and blamed the login.
        var lastError: Error?
        var deniedTier: AudioQuality?
        var sawDeviceRestricted = false
        var refusedCode: Int?
        for token in Self.candidateTokens(startingAt: quality) {
            do {
                let resolved = try await QQMusicAPI.shared.musicURL(
                    songMid: songMid, mediaMid: mediaMid, quality: token, cookie: cookie)
                let served = AudioQuality(lxType: resolved.quality)
                return AudioSourceStream(
                    url: resolved.url,
                    quality: served,
                    qualityToken: resolved.quality,
                    title: served.map { SourceQualityOption.unifiedTitle(quality: $0) },
                    format: resolved.url.pathExtension.isEmpty ? nil : resolved.url.pathExtension)
            } catch {
                lastError = error
                guard let apiError = error as? QQMusicAPI.APIError else { continue }
                switch apiError {
                case .unavailable:
                    // QQ rejected the login itself (the cookie
                    // was already renewed above): no lower tier
                    // changes that answer.
                    throw AudioSourceMiss.noPermission("QQ 音乐登录已失效，请重新登录")
                case .noPermission:
                    if deniedTier == nil {
                        deniedTier = AudioQuality(lxType: token)
                    }
                case .deviceRestricted:
                    sawDeviceRestricted = true
                case .refused(let code):
                    if refusedCode == nil { refusedCode = code }
                case .fileUnavailable, .invalidResponse, .qrCodeUnavailable,
                     .oauthFailed, .serverMessage:
                    break
                }
            }
        }
        if let deniedTier {
            if deniedTier == quality {
                let name = SourceQualityOption.unifiedTitle(quality: deniedTier)
                throw AudioSourceMiss.noPermission("当前账号无「\(name)」音质的播放权限")
            }
            throw AudioSourceMiss.noPermission("当前账号没有这首歌的播放权限")
        }
        if sawDeviceRestricted {
            throw AudioSourceMiss.noPermission("QQ 音乐限制了当前设备的播放")
        }
        if let refusedCode {
            throw AudioSourceMiss.noStream("播放请求被拒绝（\(refusedCode)）")
        }
        if let lastError {
            throw CodaChainResolveError.classify(lastError, source: id)
        }
        throw AudioSourceMiss.noStream("没有返回播放地址")
    }

    func qualityOptions(_ query: AudioSourceQuery) async throws -> [SourceQualityOption] {
        let track: Track
        if query.originCode == "tx" {
            track = query.track
        } else {
            guard let matched = await AudioSourceTrackMatcher.matchedTrack(query, on: "tx") else {
                return []
            }
            track = matched
        }
        // The platform's own per-song file table is exact when it answers.
        if let tiers = await PlatformQualityInfo.shared.tiers(for: track), !tiers.isEmpty {
            let signedIn = await isSignedIn()
            let membership = await MainActor.run {
                (isVIP: QQMusicSessionStore.shared.isVIP,
                 label: QQMusicSessionStore.shared.vipLabel)
            }
            // The file table says which tiers exist, not which
            // ones this account may play: listing every tier as
            // available made the panel crown master as best for
            // accounts QQ then refuses. Tiers the membership
            // cannot play stay listed with their restriction,
            // the way the NetEase rows already read.
            return tiers.compactMap { token in
                guard let tier = AudioQuality(lxType: token) else { return nil }
                let restriction = Self.tierRestriction(
                    tier, signedIn: signedIn,
                    isVIP: membership.isVIP, vipLabel: membership.label)
                return SourceQualityOption(
                    quality: tier, token: token,
                    title: SourceQualityOption.unifiedTitle(quality: tier),
                    sourceID: id,
                    available: restriction == nil,
                    unavailableKind: restriction == nil ? nil : .noPermission,
                    unavailableReason: restriction,
                    restriction: restriction)
            }.sorted { AudioSourceTiers.rank($0.quality) > AudioSourceTiers.rank($1.quality) }
        }
        guard await isSignedIn() else {
            throw CodaChainResolveError.noPermission(
                source: id, reason: "QQ 音乐账号未登录")
        }
        return try await AudioSourceTiers.probe(
            self, AudioSourceQuery(track: track),
            [.master, .atmos, .dolby, .surround, .hires, .lossless, .exhigh, .standard])
    }

    /// Why this account may not play `tier`, or nil when it may.
    /// QQ gates the 臻品 tiers （母带 and the spatial mixes)
    /// behind the super membership （豪华绿钻） and the lossless
    /// tiers behind any membership （绿钻）. An unanswered
    /// membership lookup gates nothing: resolve steps down and
    /// reports QQ's own refusal instead of guessing here.
    static func tierRestriction(
        _ tier: AudioQuality, signedIn: Bool, isVIP: Bool?, vipLabel: String?
    ) -> String? {
        guard signedIn else { return "QQ 音乐账号未登录" }
        switch tier {
        case .master, .atmos, .dolby, .surround:
            if vipLabel == "豪华绿钻" || isVIP == nil { return nil }
            return SourceQualityOption.noTierPermission
        case .hires, .lossless:
            return isVIP == false ? SourceQualityOption.noTierPermission : nil
        case .exhigh, .higher, .standard:
            return nil
        }
    }

    /// LX tokens from the wanted tier down the ladder.
    static func candidateTokens(startingAt quality: AudioQuality) -> [String] {
        let ladder = ["jymaster", "atmos", "dolby", "surround", "flac24bit", "flac", "320k", "128k"]
        let wanted = quality.lxType
        guard let index = ladder.firstIndex(of: wanted) else { return [wanted] }
        return Array(ladder[index...])
    }
}

/// Kugou's anonymous stream source (search-source route).
struct KugouAudioSource: AudioSource {
    let id = AudioSourceID.kugou

    func isAvailable() async -> Bool { true }
    func isSignedIn() async -> Bool { false }

    func resolve(_ query: AudioSourceQuery, quality: AudioQuality) async throws -> AudioSourceStream? {
        let track: Track
        if query.originCode == "kg" {
            track = query.track
        } else {
            guard let matched = await AudioSourceTrackMatcher.matchedTrack(query, on: "kg") else {
                throw AudioSourceMiss.noMatch
            }
            track = matched
        }
        guard let direct = await KugouCatalogClient.playURL(
            hash: track.sourceMetadata["hash"] ?? "",
            albumID: track.sourceMetadata["albumId"],
            albumAudioID: track.sourceMetadata["albumAudioID"],
            hashFlac: track.sourceMetadata["hashflac"],
            quality: quality.lxType) else {
            throw AudioSourceMiss.noStream("酷狗没有返回可播放直链（可能为会员曲目）")
        }
        let served = AudioQuality(lxType: direct.quality)
        return AudioSourceStream(
            url: direct.url, quality: served, qualityToken: direct.quality,
            title: served.map { SourceQualityOption.unifiedTitle(quality: $0) },
            format: direct.url.pathExtension.isEmpty ? nil : direct.url.pathExtension)
    }

    func qualityOptions(_ query: AudioSourceQuery) async throws -> [SourceQualityOption] {
        try await AudioSourceTiers.probe(self, query, [.lossless, .exhigh, .standard])
    }
}

/// Kuwo's anonymous stream source (search-source route).
struct KuwoAudioSource: AudioSource {
    let id = AudioSourceID.kuwo

    func isAvailable() async -> Bool { true }
    func isSignedIn() async -> Bool { false }

    func resolve(_ query: AudioSourceQuery, quality: AudioQuality) async throws -> AudioSourceStream? {
        let track: Track
        if query.originCode == "kw" {
            track = query.track
        } else {
            guard let matched = await AudioSourceTrackMatcher.matchedTrack(query, on: "kw") else {
                throw AudioSourceMiss.noMatch
            }
            track = matched
        }
        guard let direct = await KuwoCatalogClient.playURL(
            rid: track.sourceMetadata["copyrightId"] ?? track.sourceMetadata["songmid"] ?? "",
            durationMS: track.durationMS) else {
            throw AudioSourceMiss.noStream("酷我没有返回可播放直链（可能为版权曲目）")
        }
        let served = AudioQuality(lxType: direct.quality)
        return AudioSourceStream(
            url: direct.url, quality: served, qualityToken: direct.quality,
            title: served.map { SourceQualityOption.unifiedTitle(quality: $0) },
            format: direct.url.pathExtension.isEmpty ? nil : direct.url.pathExtension)
    }

    func qualityOptions(_ query: AudioSourceQuery) async throws -> [SourceQualityOption] {
        try await AudioSourceTiers.probe(self, query, [.exhigh, .standard])
    }
}

/// A local copy: the downloaded file first, then the music cache.
/// Answered before any race — disk beats the network.
struct LocalAudioSource: AudioSource {
    let id = AudioSourceID.local

    func isAvailable() async -> Bool { true }
    func isSignedIn() async -> Bool { false }

    func resolve(_ query: AudioSourceQuery, quality: AudioQuality) async throws -> AudioSourceStream? {
        // A manual local pick lands the best copy on disk (download
        // first, then the best cached copy), whatever tier was named:
        // the picker rows already name the copy's own tier.
        let copies = await CodaChainCacheBridge.shared.localCopies(for: query.track)
        return copies.first?.stream
    }

    func qualityOptions(_ query: AudioSourceQuery) async throws -> [SourceQualityOption] {
        var options: [SourceQualityOption] = []
        for copy in await CodaChainCacheBridge.shared.localCopies(for: query.track) {
            guard let tier = copy.stream.quality else { continue }
            options.append(Self.localOption(copy: copy, tier: tier, track: query.track))
        }
        return options
    }

    private static func localOption(
        copy: CodaChainCacheBridge.LocalCopy, tier: AudioQuality, track: Track
    ) -> SourceQualityOption {
        let url = copy.stream.url
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            .map(Int64.init)
        let containerBitrate = CodaChainAudioQualityCheck.localBitrate(url: url)
        let estimated: Int? = {
            guard containerBitrate == nil, let size, track.duration > 0 else { return nil }
            return Int(Double(size) * 8 / track.duration)
        }()
        let format = copy.stream.format
            ?? (url.pathExtension.isEmpty ? nil : url.pathExtension)
        let label: String
        if copy.isDownload {
            label = "已下载" + (format.map { " · \($0.uppercased())" } ?? "")
        } else {
            label = "已缓存" + (copy.cachedFrom.map { " · \($0)" } ?? "")
        }
        return SourceQualityOption(
            quality: tier, token: copy.isDownload ? "local-download" : "local-cache",
            title: SourceQualityOption.unifiedLocal(
                quality: tier, bitrate: containerBitrate ?? estimated,
                estimated: containerBitrate == nil),
            sourceID: copy.isDownload ? .local : .cache,
            bitrate: containerBitrate ?? estimated,
            format: format,
            fileSizeBytes: size, detail: label,
            cachedFrom: copy.cachedFrom, cachedQuality: copy.cachedQuality)
    }
}

/// The user's imported LX custom sources, as one external source.
/// Resolution runs on the preloaded hosts (`LXHostCoordinator`)
/// over the scripts in `CodaChainCustomSourceStore`. A host
/// failure fails as the custom sources themselves (Coda
/// semantics): there is no second LX layer behind them.
struct LXCustomAudioSource: AudioSource {
    let id = AudioSourceID.custom

    func isAvailable() async -> Bool {
        await MainActor.run { CodaChainCustomSourceStore.shared.hasEnabledSources }
    }

    func isSignedIn() async -> Bool { false }

    func resolve(_ query: AudioSourceQuery, quality: AudioQuality) async throws -> AudioSourceStream? {
        let goal = await MainActor.run {
            let current = QualityRace.Goal.current
            // A tier named for this song (a panel pick, a
            // download) is judged strictly: picking master
            // means Hi-Res does not count as met and the race
            // waits for the master round. The slider's 最高
            // stop reaches here as the current goal itself
            // (wanted == quality) and stays non-strict.
            if current.wanted != quality {
                return QualityRace.Goal(
                    wanted: quality, strict: true,
                    spatial: QualityRace.Goal.spatialTiers.contains(quality))
            }
            return current
        }
        return try await resolve(query, goal: goal, within: nil)
    }

    func resolve(_ query: AudioSourceQuery, goal: QualityRace.Goal,
                 within deadline: QualityRace.Deadline?) async throws -> AudioSourceStream? {
        // 显式经 MainActor 进入（build-164 崩溃修复）：协调器
        // 为 @MainActor，从非隔离竞速上下文直调时执行器切换
        // 曾丢失、部分函数落在合作线程池触发执行器断言。
        try await MainActor.run {
            try await LXHostCoordinator.shared.customResolve(
                query: query, goal: goal, within: deadline,
                priority: CodaChainCustomSourcePriority.current)
        }
    }

    /// Custom tiers are listed by the search object on demand
    /// (Coda returns no options here either).
    func qualityOptions(_ query: AudioSourceQuery) async throws -> [SourceQualityOption] {
        []
    }
}
#endif
