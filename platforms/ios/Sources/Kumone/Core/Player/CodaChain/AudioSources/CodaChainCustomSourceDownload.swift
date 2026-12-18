#if os(iOS)
import Foundation

// Ported from Coda 0.1.7 `CustomSourceDownload.swift` (Wow-CaiCai/Coda,
// AGPL-3.0): downloads come only from the custom sources. A pin is
// answered from the results cache first, a known answer that fails
// its download probe is set aside and asked again, and every
// resource is probed for its size and format before it downloads.

enum CodaChainCustomSourceDownload {
    /// One downloadable file, probed and labelled.
    struct Resource: Sendable {
        let url: URL
        let format: String
        let servedQuality: AudioQuality
        let byteCount: Int64
        let pin: CustomSourcePin?
        let headers: [String: String]
        /// The decryption to apply after the download, when the
        /// file is encrypted.
        let decryptor: CodaChainQMCDecryptor?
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
        let goal = QualityRace.Goal(
            wanted: quality, strict: quality != .master, spatial: false)
        guard let stream = try await LXHostCoordinator.shared.customResolve(
            query: AudioSourceQuery(track: track), goal: goal, within: nil,
            priority: .user) else {
            throw AudioSourceMiss.noStream("自定义音源没有返回可下载的地址")
        }
        return try await resource(
            url: stream.url, durationMS: track.durationMS, pin: stream.pin)
    }

    /// The resource for one named pin: a known answer first; a
    /// known answer that fails its probe is set aside and the
    /// pin is asked again.
    @MainActor
    static func resource(track: Track, pin: CustomSourcePin) async throws -> Resource {
        let query = AudioSourceQuery(track: track)
        let results = CodaChainCustomSourceResults.shared
        if let found = results.found(query, pin) {
            do {
                return try await resource(
                    url: found.stream.url, durationMS: track.durationMS, pin: pin)
            } catch {
                results.invalidate(query, pin)
            }
        }
        let stream = try await LXHostCoordinator.shared.resolvePin(query: query, pin: pin)
        return try await resource(
            url: stream.url, durationMS: track.durationMS, pin: pin)
    }

    /// Probes one address into a downloadable resource: the
    /// key is found, the size must be known, and the format
    /// must be one a download can keep.
    static func resource(url: URL, durationMS: Int,
                         pin: CustomSourcePin?) async throws -> Resource {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host != nil else {
            throw Failure.invalidURL
        }
        let keyed = try await CodaChainEncryptedAudio.keyed(url)
        let probeURL = keyed?.url ?? url
        let probe = try await CodaChainAudioQualityCheck.downloadProbe(
            url: probeURL, durationMS: durationMS, token: pin?.token,
            decryptor: keyed?.decryptor)
        guard let format = probe.format,
              ["flac", "m4a", "mp3", "aac", "ogg", "wav"].contains(format) else {
            throw Failure.unsupportedFormat
        }
        guard let byteCount = probe.byteCount, byteCount > 0 else {
            throw AudioSourceMiss.noStream("音源未提供文件大小")
        }
        let served = probe.quality
            ?? (["flac", "wav"].contains(format) ? AudioQuality.lossless : .exhigh)
        return Resource(
            url: probeURL, format: format, servedQuality: served,
            byteCount: byteCount, pin: pin,
            headers: CodaChainEncryptedAudio.downloadHeaders(for: url),
            decryptor: keyed?.decryptor)
    }
}
#endif
