#if os(iOS)
import Foundation

// 平台流源（Coda 中位于各平台目录的 `*AudioSource`）：酷狗 /
// 酷我匿名直链（`KugouCatalogClient.playURL` /
// `KuwoCatalogClient.playURL`）+ 本地 + LX 自定义。网易云 / QQ
// 的流由插件源供给（见 `AudioSourceResolver.platformSources`
// 的 `PluginPlatformSource`），宿主不再持有两平台的内置流源。
// 跨平台提问先经 `AudioSourceTrackMatcher` 找到同一录音再取流，
// 绝不拿原平台 ID 去问另一平台。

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
        // 协调器为 @MainActor，其异步隔离方法被 await 时
        // 自动切换到主执行器（与同步隔离方法不同，异步调用
        // 的执行器切换不会丢失）；build-164 首编修复去掉
        // MainActor.run 包裹，与下载路径同一写法。
        try await LXHostCoordinator.shared.customResolve(
            query: query, goal: goal, within: deadline,
            priority: CodaChainCustomSourcePriority.current)
    }

    /// Custom tiers are listed by the search object on demand
    /// (Coda returns no options here either).
    func qualityOptions(_ query: AudioSourceQuery) async throws -> [SourceQualityOption] {
        []
    }
}
#endif
