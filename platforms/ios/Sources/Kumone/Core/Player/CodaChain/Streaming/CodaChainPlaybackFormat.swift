// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/AudioPlaybackFormat.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX a41ea0e1 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
@preconcurrency import AVFoundation

enum CodaChainPlaybackFormat {
    /// The deck output format for `url`: the source's own sample
    /// rate and channel count (so a 96/192 kHz FLAC decodes at its
    /// native rate and the converter resamples only at the engine
    /// output), capped at `maximumSampleRate` when one is set.
    /// Nil means "use the player's default stereo format" — the
    /// stream still plays; the converter downmixes/resamples.
    ///
    /// Cyanic port changes from Coda 0.1.7:
    /// - request `headers` ride on the probe asset (NetEase/QQ CDN
    ///   links refuse headerless probes);
    /// - a failed remote probe retries once on a *fresh* asset: the
    ///   probe opens its own connection, and a connection that idled
    ///   or dropped between resolution and load (the build-144/145
    ///   FLAC entry failure) must not decide the format;
    /// - Coda's QMC/Qishui header probes are replaced by the
    ///   decryptor provider: when one resolves the URL, its
    ///   decrypted head bytes go through `flacStreamInfo` exactly as
    ///   Coda's QMC probe did.
    static func load(from url: URL,
                     headers: [String: String] = [:],
                     maximumSampleRate: Double = 0,
                     decryptorProvider: (any CodaChainDecryptorProviding)? = nil) async -> AVAudioFormat? {
        if !url.isFileURL, let decryptorProvider {
            if let resolution = decryptorProvider.synchronousResolution(for: url),
               let info = await decryptedFormatInfo(resolution: resolution, headers: headers) {
                return outputFormat(sampleRate: info.sampleRate, channels: info.channels,
                                    maximumSampleRate: maximumSampleRate)
            }
            if decryptorProvider.requiresAsyncResolution(for: url),
               let resolution = await decryptorProvider.resolve(url),
               let info = await decryptedFormatInfo(resolution: resolution, headers: headers) {
                return outputFormat(sampleRate: info.sampleRate, channels: info.channels,
                                    maximumSampleRate: maximumSampleRate)
            }
        }
        let format: AVAudioFormat
        if url.isFileURL {
            guard let file = try? AVAudioFile(forReading: url) else { return nil }
            format = file.processingFormat
        } else {
            guard let probed = await probeRemoteFormat(url: url, headers: headers) else { return nil }
            format = probed
        }
        let sampleRate = capped(format.sampleRate, maximumSampleRate: maximumSampleRate)
        if let layout = format.channelLayout, sampleRate == format.sampleRate {
            return AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                interleaved: true,
                channelLayout: layout
            )
        }
        return AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: format.channelCount,
            interleaved: true
        )
    }

    /// Successful format reads by host+path (signed URLs for
    /// one file differ only in the query) and in-flight
    /// probes, so twin/standby decks and re-loads of one
    /// address probe it once (fix165).
    private static let formatCache = FormatCache()

    private final class FormatCache: @unchecked Sendable {
        private let lock = NSLock()
        private var formats: [String: AVAudioFormat] = [:]
        private var order: [String] = []
        private var flights: [String: Task<AVAudioFormat?, Never>] = [:]
        private static let capacity = 64

        func format(for key: String) -> AVAudioFormat? {
            lock.lock()
            defer { lock.unlock() }
            return formats[key]
        }

        func store(_ format: AVAudioFormat, for key: String) {
            lock.lock()
            defer { lock.unlock() }
            if formats[key] == nil { order.append(key) }
            formats[key] = format
            while order.count > Self.capacity {
                formats[order.removeFirst()] = nil
            }
        }

        func run(key: String, work: @escaping @Sendable () async -> AVAudioFormat?) async -> AVAudioFormat? {
            lock.lock()
            if let flight = flights[key] {
                lock.unlock()
                return await flight.value
            }
            let flight = Task { await work() }
            flights[key] = flight
            lock.unlock()
            let result = await flight.value
            lock.lock()
            flights[key] = nil
            lock.unlock()
            return result
        }
    }

    private static func cacheKey(for url: URL) -> String {
        "\(url.host?.lowercased() ?? "")\(url.path)"
    }

    /// One probe attempt, plus exactly one retry on a fresh asset
    /// (new connection) when the first attempt cannot read the
    /// track. A surround or rate-less description is a *result*,
    /// not a failure, and is not retried.
    private static func probeRemoteFormat(url: URL, headers: [String: String]) async -> AVAudioFormat? {
        let key = cacheKey(for: url)
        if let cached = formatCache.format(for: key) { return cached }
        return await formatCache.run(key: key) {
            await probeRemoteFormatOnce(url: url, headers: headers, key: key)
        }
    }

    private static func probeRemoteFormatOnce(url: URL, headers: [String: String],
                                              key: String) async -> AVAudioFormat? {
        // A cooling host gets one attempt, not two: the fresh
        // connection retry exists for a dropped idle
        // connection, not for a host that just failed twice.
        let attempts = CodaChainHostCooldown.shared.isCooling(host: url.host) ? 1 : 2
        for attempt in 0..<attempts {
            let asset = AVURLAsset(url: url, options: assetOptions(headers: headers))
            let loaded: (track: AVAssetTrack, description: CMFormatDescription)?
            do {
                if let track = try await asset.loadTracks(withMediaType: .audio).first,
                   let description = try await track.load(.formatDescriptions).first {
                    loaded = (track, description)
                } else {
                    loaded = nil
                }
            } catch {
                // Only transport failures arm the cooldown
                // (fix165 review): a cancelled load (track
                // switch) or an address-level refusal must
                // not count against a healthy host.
                if attempt == 0, attempts == 2, !Task.isCancelled,
                   CodaChainHostCooldown.isTransportFailure(error) {
                    CodaChainHostCooldown.shared.noteFailure(host: url.host)
                }
                loaded = nil
            }
            guard let loaded else {
                if attempt == 0, attempts == 2 {
                    BatteryUsageStore.shared.noteNetworkRetry()
                    CodaChainLog.warning(
                        category: CodaChainLog.networkCategory,
                        message: "格式探测失败，新建连接重试一次",
                        detail: url.host ?? "remote",
                        runCategory: .network)
                    continue
                }
                if attempts == 1 {
                    CodaChainLog.warning(
                        category: CodaChainLog.networkCategory,
                        message: "格式探测失败（主机冷却中，不再重试）",
                        detail: url.host ?? "remote",
                        runCategory: .network)
                }
                return nil
            }
            let description = loaded.description
            // Surround files (QQ Music and KuGou atmos tiers) crash the
            // conversion below; the player's default stereo output plays
            // them, downmixed by its converter.
            guard let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                  basic.mSampleRate > 0, (1...2).contains(basic.mChannelsPerFrame) else { return nil }
            let format = AVAudioFormat(cmAudioFormatDescription: description)
            CodaChainHostCooldown.shared.noteSuccess(host: url.host)
            formatCache.store(format, for: key)
            return format
        }
        return nil
    }

    private static func assetOptions(headers: [String: String]) -> [String: Any]? {
        guard !headers.isEmpty else { return nil }
        // AVFoundation reads this option by name; the SDK exports
        // no constant for it.
        return ["AVURLAssetHTTPHeaderFieldsKey": headers]
    }

    /// Sample rate / channels from an encrypted stream's decrypted
    /// head: the resolution's initial bytes when it carries them,
    /// otherwise a short ranged fetch of the clean URL, decrypted
    /// at offset 0. Only FLAC heads are read this way (Coda's QMC
    /// probe); anything else returns nil and the plain probe runs.
    private static func decryptedFormatInfo(
        resolution: CodaChainDecryptorResolution,
        headers: [String: String]
    ) async -> (sampleRate: Double, channels: UInt32)? {
        let head: Data
        if let initial = resolution.initialData, !initial.isEmpty {
            head = resolution.decryptor.decrypt(initial, offset: 0)
        } else {
            var request = URLRequest(url: resolution.cleanURL, timeoutInterval: 6)
            request.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
            for (field, value) in resolution.headers { request.setValue(value, forHTTPHeaderField: field) }
            for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
            let fetched: (Data, URLResponse)
            do {
                fetched = try await URLSession.shared.data(for: request)
            } catch {
                if CodaChainHostCooldown.isTransportFailure(error) {
                    CodaChainHostCooldown.shared.noteFailure(host: resolution.cleanURL.host)
                }
                return nil
            }
            let (data, response) = fetched
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode), !data.isEmpty else {
                // Address-level refusals (403/404…) do not arm
                // the host cooldown; 408/429/5xx do (fix165).
                if let http = response as? HTTPURLResponse,
                   http.statusCode == 408 || http.statusCode == 429 || http.statusCode >= 500 {
                    CodaChainHostCooldown.shared.noteFailure(host: resolution.cleanURL.host)
                }
                return nil
            }
            CodaChainHostCooldown.shared.noteSuccess(host: resolution.cleanURL.host)
            head = resolution.decryptor.decrypt(data, offset: 0)
        }
        guard let info = flacStreamInfo(from: head),
              info.sampleRate > 0, (1...2).contains(info.channels) else { return nil }
        return info
    }

    private static func capped(_ sampleRate: Double, maximumSampleRate: Double) -> Double {
        guard maximumSampleRate > 0, sampleRate > maximumSampleRate else { return sampleRate }
        return maximumSampleRate
    }

    private static func outputFormat(sampleRate: Double, channels: UInt32,
                                     maximumSampleRate: Double) -> AVAudioFormat? {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: capped(sampleRate, maximumSampleRate: maximumSampleRate),
            channels: channels,
            interleaved: true
        )
    }

    /// Reads sample rate and channel count from a decrypted FLAC header
    /// (looking past a leading ID3v2 tag if present).
    static func flacStreamInfo(from data: Data) -> (sampleRate: Double, channels: UInt32)? {
        var bytes = [UInt8](data)
        if let tagEnd = CodaChainAudioContainer.id3End(bytes) {
            guard bytes.count >= tagEnd + 42 else { return nil }
            bytes = Array(bytes[tagEnd...])
        }
        guard bytes.count >= 42,
              bytes[0] == 0x66, bytes[1] == 0x4C, bytes[2] == 0x61, bytes[3] == 0x43 else { return nil }
        var offset = 4
        while offset + 4 <= bytes.count {
            let header = bytes[offset]
            let isLast = (header & 0x80) != 0
            let type = header & 0x7F
            let length = (Int(bytes[offset + 1]) << 16) | (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
            offset += 4
            if type == 0, length >= 18, offset + 18 <= bytes.count {
                let b10 = UInt32(bytes[offset + 10])
                let b11 = UInt32(bytes[offset + 11])
                let b12 = UInt32(bytes[offset + 12])
                let sampleRate = (b10 << 12) | (b11 << 4) | (b12 >> 4)
                let channels = ((b12 >> 1) & 0x07) + 1
                guard sampleRate > 0 else { return nil }
                return (Double(sampleRate), channels)
            }
            offset += length
            if isLast { break }
        }
        return nil
    }
}

