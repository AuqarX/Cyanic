#if os(iOS)
import Foundation

// Ported from Coda 0.1.7 `CustomSourceDownload.swift` (Wow-CaiCai/Coda,
// AGPL-3.0): downloads come only from the custom sources. A pin is
// answered from the results cache first, a known answer that fails
// its download probe is set aside and asked again, and every
// resource is probed for its size and format before it downloads.
// The tier a download answers for is read from the file's own
// header (a Qishui MP4 from its clear header), never from the
// playback check's 0.95-discounted estimate.

enum CodaChainCustomSourceDownload {
    /// One downloadable file, probed and labelled.
    struct Resource: Sendable {
        let url: URL
        let format: String
        let servedQuality: AudioQuality
        let byteCount: Int64
        let pin: CustomSourcePin?
        let headers: [String: String]
        /// The decryption for the address's scheme, applied as
        /// the file lands (Coda decrypts in the transfer).
        let lock: CodaChainEncryptedAudio.Lock?
    }

    enum Failure: Error, LocalizedError {
        case noCustomSource
        case unsupportedFormat
        case invalidURL

        var errorDescription: String? {
            switch self {
            case .noCustomSource: "请先添加并启用一个自定义音源"
            case .unsupportedFormat: "音源返回的音频格式不支持下载"
            case .invalidURL: "音源返回的下载地址无效"
            }
        }
    }

    /// The best resource for a wanted tier: the full custom
    /// race at that tier, then the probe.
    @MainActor
    static func resource(track: Track, quality: AudioQuality) async throws -> Resource {
        guard CodaChainCustomSourceStore.shared.hasEnabledSources else {
            throw Failure.noCustomSource
        }
        guard track.id != 0, track.durationMS > 0 else {
            throw AudioSourceMiss.noStream("这首歌没有可下载的音源信息")
        }
        let goal = QualityRace.Goal(
            wanted: quality, strict: quality != .master, spatial: false)
        // 本函数已是 @MainActor，直接 await 协调器的异步隔离
        // 方法即在主执行器上执行（build-164 首编修复：此前
        // MainActor.run 同步闭包内写 try await 触发
        // "'async' call in a function that does not support
        // concurrency" 与作用域误报）。
        guard let stream = try await LXHostCoordinator.shared.customResolve(
            query: AudioSourceQuery(track: track), goal: goal, within: nil,
            priority: .user) else {
            throw AudioSourceMiss.noStream("自定义音源没有返回可下载的地址")
        }
        try Task.checkCancellation()
        return try await resource(
            url: stream.url, durationMS: track.durationMS, pin: stream.pin,
            reported: stream.quality, wanted: quality)
    }

    /// The resource for one named pin: a known answer first; a
    /// known answer that fails its probe is set aside and the
    /// pin is asked again.
    @MainActor
    static func resource(track: Track, pin: CustomSourcePin) async throws -> Resource {
        guard track.id != 0, track.durationMS > 0 else {
            throw AudioSourceMiss.noStream("这首歌没有可下载的音源信息")
        }
        guard CodaChainCustomSourceStore.shared.sources.contains(where: { $0.id == pin.sourceID }) else {
            throw AudioSourceMiss.noStream("音源「\(pin.sourceName)」已被删除")
        }
        let query = AudioSourceQuery(track: track)
        let wanted = CustomSourcePin.quality(token: pin.token)
        let results = CodaChainCustomSourceResults.shared
        // The address the source list just showed, while it is fresh; one
        // that no longer answers is asked for again.
        if let known = results.found(query, pin), known.reached {
            do {
                return try await resource(
                    url: known.stream.url, durationMS: track.durationMS, pin: pin,
                    reported: nil, wanted: wanted)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                results.invalidate(query, pin)
            }
        }
        let stream = try await LXHostCoordinator.shared.resolvePin(query: query, pin: pin)
        try Task.checkCancellation()
        return try await resource(
            url: stream.url, durationMS: track.durationMS, pin: pin,
            reported: nil, wanted: wanted)
    }

    /// Probes one address into a downloadable resource: the
    /// key is found, the size must be known, and the format
    /// must be one a download can keep.
    static func resource(url: URL, durationMS: Int, pin: CustomSourcePin?,
                         reported: AudioQuality?, wanted: AudioQuality) async throws -> Resource {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            throw Failure.invalidURL
        }
        // An encrypted file keeps its key with the address; the transfer
        // decrypts it as it lands.
        let keyed = try await CodaChainEncryptedAudio.keyed(url)
        let probeURL = keyed?.url ?? url
        let probe = try await CodaChainAudioQualityCheck.downloadProbe(
            url: probeURL, decryptor: keyed?.decryptor)
        guard let format = probe.format,
              ["flac", "m4a", "mp3", "aac", "ogg", "wav"].contains(format) else {
            throw Failure.unsupportedFormat
        }
        guard let byteCount = probe.byteCount, byteCount > 0, byteCount <= 2_000_000_000 else {
            throw AudioSourceMiss.noStream("音源未提供文件大小")
        }
        let qishui = await CodaChainEncryptedAudio.qishuiHeader(probeURL)
        let measured = qishui.flatMap(CodaChainQishuiAudio.headerTier)
            ?? servedQuality(header: probe.header, format: format, byteCount: byteCount,
                             durationSeconds: Double(durationMS) / 1000)
        let served = reported
            ?? CodaChainAudioQualityCheck.labelled(
                measured, token: pin?.token, header: probe.header,
                channels: qishui.flatMap(CodaChainQishuiAudio.channelCount))
            ?? wanted
        var headers = CodaChainEncryptedAudio.downloadHeaders(for: probeURL)
        headers["User-Agent"] = LXQualityToken.lxUserAgent
        return Resource(
            url: probeURL, format: format, servedQuality: served,
            byteCount: byteCount, pin: pin,
            headers: headers,
            lock: try CodaChainEncryptedAudio.fileLock(for: probeURL))
    }

    /// The tier a file holds, read from its header or estimated from its size.
    static func servedQuality(header: Data, format: String, byteCount: Int64, durationSeconds: TimeInterval) -> AudioQuality? {
        CodaChainAudioQualityCheck.flacTier(header: header)
            ?? (["flac", "wav"].contains(format) ? .lossless : CodaChainAudioQualityCheck.lossyTier(
                bitrate: CodaChainAudioQualityCheck.estimatedBitrate(
                    byteCount: Double(byteCount), durationSeconds: durationSeconds)))
    }
}
#endif
