import Foundation

/// Per-host transport-failure cooldown shared by the quality
/// probe, the playback-format probe and deck start failures
/// (fix165): a host that just timed out or refused with
/// 408/429/5xx is not re-probed for a short window, so a dead
/// CDN address stops costing a probe (or two) on every
/// re-ask. The window doubles per consecutive failure
/// (20/40/80 s, capped at 120 s) and any success clears it.
/// Address-level refusals (403/404…) are not recorded: the
/// address died, not the host.
final class CodaChainHostCooldown: @unchecked Sendable {
    static let shared = CodaChainHostCooldown()

    private struct Entry {
        var failures: Int
        var until: Date
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private static let ladder: [TimeInterval] = [20, 40, 80, 120]
    private static let capacity = 64

    private init() {}

    private static func key(_ host: String?) -> String? {
        guard let host = host?.lowercased(), !host.isEmpty else { return nil }
        return host
    }

    func isCooling(host: String?) -> Bool {
        failureCount(host: host) > 0 && remaining(host: host) > 0
    }

    func failureCount(host: String?) -> Int {
        guard let key = Self.key(host) else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        // An expired window reads as zero: the candidate-drop
        // gate must not act on a stale count (fix165 review).
        guard let entry = entries[key], entry.until > Date() else { return 0 }
        return entry.failures
    }

    func remaining(host: String?) -> TimeInterval {
        guard let key = Self.key(host) else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key] else { return 0 }
        return max(entry.until.timeIntervalSinceNow, 0)
    }

    /// Records one transport failure; returns true when this
    /// failure (re)armed the cooldown, so callers can log the
    /// transition once instead of per attempt.
    @discardableResult
    func noteFailure(host: String?) -> Bool {
        guard let key = Self.key(host) else { return false }
        lock.lock()
        defer { lock.unlock() }
        let failures = (entries[key]?.failures ?? 0) + 1
        let ttl = Self.ladder[min(failures - 1, Self.ladder.count - 1)]
        entries[key] = Entry(failures: failures, until: Date().addingTimeInterval(ttl))
        if entries.count > Self.capacity {
            let now = Date()
            entries = entries.filter { $0.value.until > now }
        }
        return true
    }

    func noteSuccess(host: String?) {
        guard let key = Self.key(host) else { return }
        lock.lock()
        defer { lock.unlock() }
        entries[key] = nil
    }

    /// The HTTP status an error tree carries, when it has one
    /// (a status in userInfo, or an HTTP-shaped URLError).
    /// Local copy of `StreamAttempts.refusalStatus`'s
    /// extraction: that type is iOS-only, this cooldown is
    /// shared with the cross-platform format probe.
    private static func refusalStatus(_ error: Error?) -> Int? {
        guard let error else { return nil }
        var queue = [error as NSError]
        var visited = 0
        while !queue.isEmpty, visited < 16 {
            let current = queue.removeFirst()
            visited += 1
            for key in ["HTTPStatusCode", "statusCode", "StatusCode"] {
                if let status = current.userInfo[key] as? Int, (100...599).contains(status) {
                    return status
                }
            }
            if current.domain == NSURLErrorDomain {
                switch current.code {
                case NSURLErrorBadServerResponse: return 502
                case NSURLErrorUserAuthenticationRequired: return 401
                default: break
                }
            }
            if let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError {
                queue.append(underlying)
            }
            if let several = current.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] {
                queue.append(contentsOf: several)
            }
        }
        return nil
    }

    /// Whether an error is a host-transport failure worth a
    /// cooldown (timeout / unreachable / 408 / 429 / 5xx).
    static func isTransportFailure(_ error: Error?) -> Bool {
        if let status = refusalStatus(error) {
            return status == 408 || status == 429 || status >= 500
        }
        var queue = [error as NSError?].compactMap { $0 }
        var visited = 0
        while !queue.isEmpty, visited < 16 {
            let current = queue.removeFirst()
            visited += 1
            if current.domain == NSURLErrorDomain,
               [NSURLErrorTimedOut, NSURLErrorCannotConnectToHost,
                NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet,
                NSURLErrorDNSLookupFailed, NSURLErrorCannotFindHost].contains(current.code) {
                return true
            }
            if let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError {
                queue.append(underlying)
            }
            if let several = current.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] {
                queue.append(contentsOf: several)
            }
        }
        return false
    }
}

#if os(iOS)
import AudioToolbox

// CodaChain port for Cyanic — adapted from Coda 0.1.7
// (Wow-CaiCai/Coda, AGPL-3.0; see COPYING in the Coda
// repository). Sources: `Core/API/Shared/AudioQualityCheck.swift`
// and `Core/Player/AudioSources/CustomSource/CustomAudioSource.swift`
// (`labelled` / `checked` / `probe` / `audioFile` /
// `downloadProbe` / `qishuiHeader`). Top-level types carry the
// CodaChain prefix; tier names map to Cyanic's `AudioQuality`
// (Coda `.jymaster` → `.master`, Coda `.sky` → `.surround`,
// Coda `.jyeffect` → `.atmos`). Qishui MP4 headers are read
// through `CodaChainQishuiAudio` for their tier and channel
// count, as Coda reads them through `ContentDecryption`.

/// File-header quality checks: what a stream's first bytes say
/// the tier really is, so a server-named tier is never taken on
/// faith and a master ask is judged by the file, not the ask.
enum CodaChainAudioQualityCheck {

    /// A bitrate in bits per second (Coda `bitrateBPS`): values
    /// under 1000 are read as kilobits.
    static func bitrateBPS(_ value: Double) -> Double? {
        guard value.isFinite, value > 0 else { return nil }
        return value < 1000 ? value * 1000 : value
    }

    /// The tier a lossy bitrate serves (Coda `lossyTier`).
    static func lossyTier(bitrate: Double?, fallback: AudioQuality? = nil) -> AudioQuality? {
        if let bitrate {
            if bitrate <= 128_000 { return .standard }
            if bitrate <= 192_000 { return .higher }
            return .exhigh
        }
        if let fallback, [.standard, .higher, .exhigh].contains(fallback) { return fallback }
        return nil
    }

    static func isLossless(_ codec: String) -> Bool {
        ["flac", "alac", "wav", "wave", "pcm", "lpcm", "ape"].contains(codec.lowercased())
    }

    static func isLossy(_ codec: String) -> Bool {
        ["aac", "mp4a", "he-aac", "mp3", "mpeg", "opus", "vorbis", "ogg"].contains(codec.lowercased())
    }

    /// CD-class or better: above 48 kHz or above 16 bit is
    /// Hi-Res, everything else lossless (Coda `losslessTier`).
    static func losslessTier(sampleRate: Double, bitDepth: Int) -> AudioQuality {
        sampleRate > 48_000 || bitDepth > 16 ? .hires : .lossless
    }

    /// The tier a FLAC STREAMINFO header declares (Coda
    /// `flacTier`): the first 42 bytes carry sample rate and
    /// bit depth, so a 96 kHz master file reads Hi-Res here and
    /// `labelled` promotes it to master for a master ask.
    static func flacTier(header: Data) -> AudioQuality? {
        let bytes = Array(header.prefix(42))
        guard bytes.count == 42, bytes.prefix(4).elementsEqual("fLaC".utf8),
              bytes[4] & 0x7f == 0, bytes[5] == 0, bytes[6] == 0, bytes[7] == 34 else { return nil }
        let info = bytes[18..<26].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let sampleRate = info >> 44
        let bitDepth = ((info >> 36) & 31) + 1
        guard sampleRate > 0 else { return nil }
        return losslessTier(sampleRate: Double(sampleRate), bitDepth: Int(bitDepth))
    }

    /// The channel count a FLAC header declares: more than two
    /// is a surround (spatial) mix (Coda `flacChannels`).
    static func flacChannels(header: Data) -> Int? {
        let bytes = Array(header.prefix(42))
        guard bytes.count == 42, bytes.prefix(4).elementsEqual("fLaC".utf8), bytes[7] == 34 else { return nil }
        let info = bytes[18..<26].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return Int((info >> 41) & 7) + 1
    }

    static func remoteTier(url address: String, session: URLSession, bitrate: Double? = nil) async -> AudioQuality? {
        await remoteProbe(url: address, session: session, bitrate: bitrate)?.tier
    }

    /// The tier and, for FLAC, the channel count of a remote stream, from
    /// its first 42 bytes (Coda `remoteProbe`).
    static func remoteProbe(url address: String, session: URLSession,
                            bitrate: Double? = nil) async -> (tier: AudioQuality?, channels: Int?)? {
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("bytes=0-41", forHTTPHeaderField: "Range")
        guard let (bytes, response) = try? await session.bytes(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
        var header = Data()
        do {
            for try await byte in bytes {
                header.append(byte)
                if header.count == 42 { break }
            }
        } catch { return nil }
        return (tier(header: header, mimeType: http.mimeType, bitrate: bitrate), flacChannels(header: header))
    }

    /// Tier from the first bytes of a stream (at least 42 for FLAC), e.g. a
    /// Range probe that already fetched them (Coda `tier`).
    static func tier(header: Data, mimeType: String?, bitrate: Double? = nil) -> AudioQuality? {
        if let tier = flacTier(header: header) { return tier }
        let type = mimeType?.lowercased()
        let mp3 = type == "audio/mpeg" && header.starts(with: "ID3".utf8)
        let adts = type == "audio/aac" && header.count >= 2 && header[0] == 0xff && header[1] & 0xf6 == 0xf0
        return mp3 || adts ? (lossyTier(bitrate: bitrate) ?? .standard) : nil
    }

    /// The tier a file answers for the token asked (Coda
    /// `labelled`): a master request served at high resolution
    /// is the master tier, and a spatial request served as a
    /// surround FLAC or an MP4 (Dolby) is the spatial mix. A
    /// stereo FLAC for a spatial request is the script stepping
    /// down, and a 16-bit file for a master request stays
    /// lossless — the label is never inflated. Every spatial
    /// token answers with the one spatial tier (Coda `.sky`),
    /// never with the effect tier.
    /// - Parameter channels: the MP4's channel count, when its header was read.
    static func labelled(_ served: AudioQuality?, token: String?, header: Data, channels: Int? = nil) -> AudioQuality? {
        guard let served, let token else { return served }
        let named = LXQualityToken.named(token)
        if named?.kind == .spatial {
            if let channels = flacChannels(header: header) ?? channels { return channels > 2 ? .surround : served }
            return CodaChainAudioContainer.sniff(header) == .m4a ? .surround : served
        }
        if named?.canonical == "master", served == .hires { return .master }
        return served
    }

    /// The average bitrate a size and a length imply (Coda
    /// `AudioQualityOption.estimatedBitrate`).
    static func estimatedBitrate(byteCount: Double?, durationSeconds: Double?) -> Double? {
        guard let byteCount, let durationSeconds, byteCount.isFinite, durationSeconds.isFinite,
              byteCount > 0, durationSeconds > 0 else { return nil }
        let bitrate = byteCount * 8 / durationSeconds
        return bitrate.isFinite && bitrate > 0 ? bitrate : nil
    }

    /// The unified stream title (Coda `AudioQualityOption.unifiedTitle`
    /// with no provider): the one name every platform's tier is
    /// shown by, then the estimated bitrate. Spatial mixes read
    /// 全景声， the effect tier 高清臻音， the master tier 母带.
    static func unifiedTitle(quality: AudioQuality, byteCount: Double?, durationSeconds: Double?) -> String {
        let name: String
        switch quality {
        case .standard: name = "标准"
        case .higher: name = "较高"
        case .exhigh: name = "极高"
        case .lossless: name = "无损"
        case .hires: name = "Hi-Res"
        case .atmos: name = "高清臻音"
        case .dolby, .surround: name = "全景声"
        case .master: name = "母带"
        }
        guard let bitrate = estimatedBitrate(byteCount: byteCount, durationSeconds: durationSeconds) else { return name }
        let kbps = bitrate / 1000
        let rounded = String(format: "%.1f", kbps)
        let text = rounded.hasSuffix(".0") ? String(rounded.dropLast(2)) : rounded
        return "\(name) · 约\(text) kbps"
    }

    // MARK: - Stream check (Coda `checked` / `probe`)

    struct Checked: Sendable {
        /// The tier the file measured at; nil when the probe
        /// could not connect (the caller keeps the asked tier).
        let quality: AudioQuality?
        let bitrate: Int?
        let format: String?
        /// Whether the probe reached the file at all.
        let reached: Bool
        /// The file's total size, when the server named one.
        var byteCount: Int64? = nil
        /// The unified stream title (Coda's stream `title`):
        /// the tier's unified name with the estimated bitrate.
        var title: String? = nil
        /// The probed first bytes (decrypted, past any ID3 tag),
        /// for a download's own tiering (Coda `downloadProbe`).
        var header: Data = Data()
    }

    // MARK: - Local files (Coda `localLevel` / `localBitrate` / `localTier`)

    /// The tier a local file answers for a reported tier: a
    /// lossless or Hi-Res report is corrected by the file
    /// itself, every other report stands (Coda `localLevel`).
    static func localLevel(url: URL, reported: AudioQuality?) -> AudioQuality? {
        guard let reported, [.lossless, .hires].contains(reported) else { return reported }
        return localTier(url: url, bitrate: nil, fallback: reported) ?? reported
    }

    /// The container's own bitrate, when it reports one (Coda
    /// `localBitrate`, `kAudioFilePropertyBitRate`).
    static func localBitrate(url: URL) -> Int? {
        var file: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &file) == noErr, let file else { return nil }
        defer { AudioFileClose(file) }
        return bitrate(of: file)
    }

    private static func bitrate(of file: AudioFileID) -> Int? {
        var bitrate: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioFileGetProperty(file, kAudioFilePropertyBitRate, &size, &bitrate) == noErr, bitrate > 0 else { return nil }
        return Int(bitrate)
    }

    /// The tier a local file's own format declares (Coda
    /// `localTier`): FLAC/ALAC/PCM by sample rate and bit depth,
    /// lossy codecs by bitrate.
    static func localTier(url: URL, bitrate: Double?, fallback: AudioQuality) -> AudioQuality? {
        var file: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &file) == noErr, let file else { return nil }
        defer { AudioFileClose(file) }
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioFileGetProperty(file, kAudioFilePropertyDataFormat, &size, &format) == noErr else { return nil }
        switch format.mFormatID {
        case kAudioFormatFLAC, kAudioFormatAppleLossless, kAudioFormatLinearPCM:
            let flagDepths: [UInt32: Int] = [1: 16, 2: 20, 3: 24, 4: 32]
            let depth = format.mBitsPerChannel > 0 ? Int(format.mBitsPerChannel) : flagDepths[format.mFormatFlags] ?? 0
            return losslessTier(sampleRate: format.mSampleRate, bitDepth: depth)
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2,
             kAudioFormatMPEGLayer3, kAudioFormatOpus:
            let rate = Self.bitrate(of: file).map(Double.init) ?? bitrate
            return lossyTier(bitrate: rate, fallback: fallback) ?? .standard
        default: return nil
        }
    }

    private static let probeSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 6
        return URLSession(configuration: configuration)
    }()

    /// Reads the first bytes of the address to learn its tier,
    /// format and size, and drops previews: a short file over a
    /// full-length track reads as a very low bitrate. Only a
    /// definite refusal (HTTP 4xx, a non-audio body, a preview
    /// fragment) rejects the address; a probe that cannot
    /// connect or times out returns `reached == false` with no
    /// tier, and the caller plays the answer unchecked.
    static func checked(url: URL, durationMS: Int, token: String?,
                        decryptor: CodaChainQMCDecryptor? = nil) async throws -> Checked {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            throw AudioSourceMiss.noStream("返回的播放地址无效")
        }
        guard let (file, bitrate) = try await audioFile(
            at: url, durationMS: durationMS, decryptor: decryptor) else {
            return Checked(quality: nil, bitrate: nil, format: nil, reached: false)
        }
        let seconds = Double(durationMS) / 1000
        let qishui = await CodaChainEncryptedAudio.qishuiHeader(url)
        let headerTier = qishui.flatMap(CodaChainQishuiAudio.headerTier) ?? flacTier(header: file.header)
        let served = labelled(
            headerTier ?? lossyTier(bitrate: bitrate.map { $0 * 0.95 }),
            token: token, header: file.header,
            channels: qishui.flatMap(CodaChainQishuiAudio.channelCount))
        let title = served.map {
            unifiedTitle(quality: $0, byteCount: file.byteCount, durationSeconds: seconds)
        }
        return Checked(
            quality: served,
            bitrate: bitrate.map { Int($0) },
            format: CodaChainAudioContainer.sniff(file.header)?.rawValue,
            reached: true,
            byteCount: file.byteCount.map { Int64($0) },
            title: title,
            header: file.header)
    }

    /// The first bytes and total size of a resolved address, for a download
    /// that has to know both before the transfer starts (Coda
    /// `downloadProbe`): no tier is read here and no preview is
    /// dropped — the download tiers the file from its header,
    /// and completeness is judged after the transfer.
    static func downloadProbe(url: URL, decryptor: CodaChainQMCDecryptor? = nil) async throws -> Checked {
        var result = await probe(url, ranged: true, decryptor: decryptor)
        // A 408/429 refusal just armed the host cooldown:
        // the unranged retry would hit the same dead host.
        if case .refused = result, !CodaChainHostCooldown.shared.isCooling(host: url.host) {
            result = await probe(url, ranged: false, decryptor: decryptor)
        }
        switch result {
        case .file(let file):
            guard let size = file.byteCount, size > 0 else {
                throw AudioSourceMiss.noStream("音源未提供文件大小")
            }
            return Checked(
                quality: nil, bitrate: nil,
                format: CodaChainAudioContainer.sniff(file.header)?.rawValue,
                reached: true, byteCount: Int64(size), header: file.header)
        case .refused(let status):
            throw AudioSourceMiss.noStream("播放地址已失效（HTTP \(status)）")
        case .notAudio:
            throw AudioSourceMiss.noStream("返回的不是音频文件")
        case .unknown:
            throw URLError(.cannotConnectToHost)
        }
    }

    /// The probed file and its estimated bitrate, or nil when
    /// the probe could not connect.
    private static func audioFile(at url: URL, durationMS: Int,
                                  decryptor: CodaChainQMCDecryptor? = nil) async throws -> (file: Probe, bitrate: Double?)? {
        var result = await probe(url, ranged: true, decryptor: decryptor)
        // Some servers refuse a range but serve the file. A
        // 408/429 refusal just armed the host cooldown: the
        // unranged retry would hit the same dead host.
        if case .refused = result, !CodaChainHostCooldown.shared.isCooling(host: url.host) {
            result = await probe(url, ranged: false, decryptor: decryptor)
        }
        let file: Probe
        switch result {
        case .file(let found): file = found
        case .refused(let status):
            throw AudioSourceMiss.noStream("播放地址已失效（HTTP \(status)）")
        case .notAudio:
            throw AudioSourceMiss.noStream("返回的不是音频文件")
        case .unknown:
            return nil
        }
        let seconds = Double(durationMS) / 1000
        let bitrate = estimatedBitrate(byteCount: file.byteCount, durationSeconds: seconds)
        let minimum = file.isCompact ? LXQualityToken.minimumBitrate / 2 : LXQualityToken.minimumBitrate
        if let bitrate, bitrate < minimum {
            throw AudioSourceMiss.noStream("仅提供试听片段")
        }
        return (file, bitrate)
    }

    private enum ProbeResult: Sendable { case file(Probe), refused(Int), notAudio, unknown }

    private struct Probe: Sendable {
        let header: Data
        let byteCount: Double?
        /// AAC and Ogg sound full at rates where an MP3 could only be a preview.
        var isCompact: Bool { [.m4a, .aac, .ogg].contains(CodaChainAudioContainer.sniff(header)) }
    }

    /// In-flight probes by URL+ranged, so a race asking the
    /// same address from several pins probes it once.
    private static let probeFlights = ProbeFlights()

    private final class ProbeFlights: @unchecked Sendable {
        private let lock = NSLock()
        private var flights: [String: Task<ProbeResult, Never>] = [:]

        func run(key: String, work: @escaping @Sendable () async -> ProbeResult) async -> ProbeResult {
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

    private static func probe(_ url: URL, ranged: Bool,
                              decryptor: CodaChainQMCDecryptor? = nil) async -> ProbeResult {
        // A host in cooldown answers .unknown at once: the
        // caller keeps its unchecked-playback semantics, the
        // 8 s × 2 probe cost does not repeat (fix165).
        if CodaChainHostCooldown.shared.isCooling(host: url.host) { return .unknown }
        // Decrypted probes read different bytes per key; only
        // plain probes coalesce.
        guard decryptor == nil else {
            return await probeOnce(url, ranged: ranged, decryptor: decryptor)
        }
        return await probeFlights.run(key: "\(ranged)|\(url.absoluteString)") {
            await probeOnce(url, ranged: ranged, decryptor: nil)
        }
    }

    private static func probeOnce(_ url: URL, ranged: Bool,
                                  decryptor: CodaChainQMCDecryptor? = nil) async -> ProbeResult {
        // Some servers take several seconds to send the first
        // bytes of a large lossless file (8 s budget, as Coda).
        // An encrypted file is judged by its decrypted bytes:
        // the ID3 skip below runs on decrypted bytes too.
        var request = URLRequest(
            url: CodaChainEncryptedAudio.remote(url), timeoutInterval: 8)
        if ranged { request.setValue("bytes=0-41", forHTTPHeaderField: "Range") }
        request.setValue(LXQualityToken.lxUserAgent, forHTTPHeaderField: "User-Agent")
        let fetched: (URLSession.AsyncBytes, URLResponse)
        do {
            fetched = try await probeSession.bytes(for: request)
        } catch {
            if CodaChainHostCooldown.isTransportFailure(error) {
                CodaChainHostCooldown.shared.noteFailure(host: url.host)
            }
            return .unknown
        }
        let (bytes, response) = fetched
        guard let http = response as? HTTPURLResponse else { return .unknown }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 408 || http.statusCode == 429 || http.statusCode >= 500 {
                CodaChainHostCooldown.shared.noteFailure(host: url.host)
            }
            return (400...499).contains(http.statusCode) ? .refused(http.statusCode) : .unknown
        }
        let type = http.mimeType?.lowercased() ?? ""
        if type == "text/html" || type == "application/json" { return .notAudio }
        var header = Data()
        do {
            for try await byte in bytes {
                header.append(byte)
                if header.count == 42 { break }
            }
        } catch {
            // A stream that breaks mid-header is a transport
            // failure on this host (fix165); cancellation is
            // not (fix165 review).
            if CodaChainHostCooldown.isTransportFailure(error) {
                CodaChainHostCooldown.shared.noteFailure(host: url.host)
            }
            return .unknown
        }
        if let decryptor { header = decryptor.decrypt(header, offset: 0) }
        // An ID3 tag in front (QQ Music puts one on FLAC too)
        // hides the audio's own header: read the bytes past it.
        if ranged, let tagEnd = CodaChainAudioContainer.id3End([UInt8](header)),
           let inner = await audioBytes(of: url, from: tagEnd, decryptor: decryptor),
           CodaChainAudioContainer.sniff(inner) != nil {
            header = inner
        }
        // Judged by the bytes, as a browser's player would: the
        // type a server names can be wrong, and an error body
        // must not be taken for a song.
        guard CodaChainAudioContainer.sniff(header) != nil else {
            CodaChainPlaybackDiagnostics.note("    probe \(url.host ?? "?") .\(url.pathExtension) type=\(type) head=\(CodaChainAudioContainer.hex(header)): not audio")
            return .notAudio
        }
        let total: Double?
        if http.statusCode == 206,
           let range = http.value(forHTTPHeaderField: "Content-Range"),
           let size = range.split(separator: "/").last.flatMap({ Double($0) }) {
            total = size
        } else if http.statusCode == 200, http.expectedContentLength > 0 {
            total = Double(http.expectedContentLength)
        } else {
            total = nil
        }
        CodaChainHostCooldown.shared.noteSuccess(host: url.host)
        return .file(Probe(header: header, byteCount: total))
    }

    /// 42 bytes from `offset`, or nil when the server will not send them.
    private static func audioBytes(of url: URL, from offset: Int,
                                   decryptor: CodaChainQMCDecryptor? = nil) async -> Data? {
        var request = URLRequest(
            url: CodaChainEncryptedAudio.remote(url), timeoutInterval: 8)
        request.setValue("bytes=\(offset)-\(offset + 41)", forHTTPHeaderField: "Range")
        request.setValue(LXQualityToken.lxUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (bytes, response) = try? await probeSession.bytes(for: request),
              (response as? HTTPURLResponse)?.statusCode == 206 else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count == 42 { break }
            }
        } catch { return nil }
        if let decryptor { data = decryptor.decrypt(data, offset: offset) }
        return data
    }
}
#endif
