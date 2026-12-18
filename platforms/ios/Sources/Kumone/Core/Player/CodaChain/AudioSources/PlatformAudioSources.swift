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

    func isAvailable() async -> Bool {
        MeloXNeteaseDirectClient.shared.isLoggedIn
    }

    func isSignedIn() async -> Bool { await isAvailable() }

    func resolve(_ query: AudioSourceQuery, quality: AudioQuality) async throws -> AudioSourceStream? {
        guard await isAvailable() else {
            throw AudioSourceMiss.noPermission("网易云账号未登录")
        }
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
        let isTrial = data.freeTrialInfo != nil
            || (data.time > 0 && track.duration > 0
                && TimeInterval(data.time) / 1000 < max(45, track.duration * 0.65))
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
        guard await isAvailable() else { return [] }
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
        return names.compactMap { token in
            guard let tier = AudioQuality(lxType: token) else { return nil }
            return SourceQualityOption(
                quality: tier, token: token,
                title: SourceQualityOption.unifiedTitle(quality: tier),
                sourceID: id)
        }
    }
}

/// QQ Music's own stream source (account route).
struct QQAudioSource: AudioSource {
    let id = AudioSourceID.qq

    func isAvailable() async -> Bool {
        await MainActor.run { QQMusicSessionStore.shared.isLoggedIn }
    }

    func isSignedIn() async -> Bool { await isAvailable() }

    func resolve(_ query: AudioSourceQuery, quality: AudioQuality) async throws -> AudioSourceStream? {
        let cookie = await MainActor.run { QQMusicSessionStore.shared.cookie }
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
        var lastError: Error?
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
                if let apiError = error as? QQMusicAPI.APIError, case .unavailable = apiError {
                    throw AudioSourceMiss.noPermission("QQ 音乐登录已失效或当前账号无播放权限")
                }
            }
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
            return tiers.compactMap { token in
                guard let tier = AudioQuality(lxType: token) else { return nil }
                return SourceQualityOption(
                    quality: tier, token: token,
                    title: SourceQualityOption.unifiedTitle(quality: tier),
                    sourceID: id)
            }.sorted { AudioSourceTiers.rank($0.quality) > AudioSourceTiers.rank($1.quality) }
        }
        guard await isAvailable() else { return [] }
        return try await AudioSourceTiers.probe(
            self, AudioSourceQuery(track: track),
            [.master, .atmos, .dolby, .surround, .hires, .lossless, .exhigh, .standard])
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
        if let local = await CodaChainCacheBridge.shared.downloadedSource(for: query.track) {
            return local
        }
        if let cached = await CodaChainCacheBridge.shared.cachedSource(
            for: query.track, requestedQuality: quality) {
            return cached
        }
        return nil
    }

    func qualityOptions(_ query: AudioSourceQuery) async throws -> [SourceQualityOption] {
        var options: [SourceQualityOption] = []
        if let local = await CodaChainCacheBridge.shared.downloadedSource(for: query.track),
           let tier = local.quality {
            options.append(Self.localOption(
                stream: local, tier: tier, token: "local-download",
                label: "已下载", track: query.track))
        }
        // The cached copy, at whatever tier it was stored: the
        // panel's local section lists it beside the download so
        // either can be picked for offline continuation.
        for tier in AudioQuality.tiersLowToHigh.reversed() {
            if let cached = await CodaChainCacheBridge.shared.cachedSource(
                for: query.track, requestedQuality: tier),
               let cachedTier = cached.quality {
                options.append(Self.localOption(
                    stream: cached, tier: cachedTier, token: "local-cache",
                    label: "已缓存", track: query.track))
                break
            }
        }
        return options
    }

    private static func localOption(
        stream: AudioSourceStream, tier: AudioQuality, token: String, label: String, track: Track
    ) -> SourceQualityOption {
        let size = (try? FileManager.default.attributesOfItem(atPath: stream.url.path))?[.size] as? Int64
        let bitrate: Int? = {
            guard let size, track.duration > 0 else { return nil }
            return Int(Double(size) * 8 / track.duration)
        }()
        return SourceQualityOption(
            quality: tier, token: token,
            title: SourceQualityOption.unifiedTitle(quality: tier, bitrate: bitrate),
            sourceID: .local, bitrate: bitrate,
            format: stream.format ?? (stream.url.pathExtension.isEmpty ? nil : stream.url.pathExtension),
            fileSizeBytes: size, detail: label)
    }
}

/// The user's imported LX custom sources, as one external source.
/// Resolution runs on the preloaded hosts (`LXHostCoordinator`);
/// when no host is ready in budget it falls back to Cyanic's
/// existing LX layer (`LXUserAPIService`), whose resident engines
/// share the same user scripts and configuration format.
struct LXCustomAudioSource: AudioSource {
    let id = AudioSourceID.custom

    func isAvailable() async -> Bool {
        await MainActor.run { !LXSourceStore.shared.playbackSources.isEmpty }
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
        do {
            if let stream = try await LXHostCoordinator.shared.customResolve(
                query: query, goal: goal, within: deadline) {
                return stream
            }
        } catch let error as CodaChainResolveError where error.isCancelled {
            throw error
        } catch {
            // Hosts not ready / script failure: the existing LX layer
            // (same scripts, resident engines) is the fallback, so a
            // cold host never makes the song unplayable.
            await MainActor.run {
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "音源解析",
                    message: "LX 宿主未就绪，回退现有 LX 解析层",
                    detail: "《\(query.title)》：\(error.localizedDescription)")
            }
        }
        guard !Task.isCancelled else { throw CancellationError() }
        // The legacy layer speaks `AudioQuality.rawValue`
        // (`master`), not LX tokens (`jymaster`): passing the
        // token used to fall through to 320k and cap the
        // fallback below master.
        let resolved = try await LXUserAPIService.shared.resolveMusicURL(
            for: query.track, quality: goal.wanted.rawValue, forceThirdParty: true)
        let served = AudioQuality(lxType: resolved.quality)
        return AudioSourceStream(
            url: resolved.url, quality: served, qualityToken: resolved.quality,
            title: served.map { SourceQualityOption.unifiedTitle(quality: $0) },
            format: resolved.url.pathExtension.isEmpty ? nil : resolved.url.pathExtension,
            isTrial: resolved.quality == "preview")
    }

    func qualityOptions(_ query: AudioSourceQuery) async throws -> [SourceQualityOption] {
        try await LXHostCoordinator.shared.probeOptions(query: query)
    }
}
#endif
