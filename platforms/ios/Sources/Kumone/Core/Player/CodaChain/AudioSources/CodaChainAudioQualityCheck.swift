#if os(iOS)
import AudioToolbox
import Foundation

// CodaChain port for Cyanic — adapted from Coda 0.1.7
// (Wow-CaiCai/Coda, AGPL-3.0; see COPYING in the Coda
// repository). Sources: `Core/API/Shared/AudioQualityCheck.swift`
// (`flacTier` / `lossyTier` / `losslessTier` / `flacChannels`)
// and `Core/Player/AudioSources/CustomSource/CustomAudioSource.swift`
// (`labelled` / `checked` / `probe` / `audioFile`). Top-level
// types carry the CodaChain prefix; tier names map to Cyanic's
// `AudioQuality` (Coda `.jymaster` → `.master`, Coda `.sky` →
// the spatial token's own tier). Qishui decryption paths are
// not ported: Cyanic has no ContentDecryption layer.

/// File-header quality checks: what a stream's first bytes say
/// the tier really is, so a server-named tier is never taken on
/// faith and a master ask is judged by the file, not the ask.
enum CodaChainAudioQualityCheck {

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

    /// The tier a file answers for the token asked (Coda
    /// `labelled`): a master request served at high resolution
    /// is the master tier, and a spatial request served as a
    /// surround FLAC or an MP4 (Dolby) is the spatial mix. A
    /// stereo FLAC for a spatial request is the script stepping
    /// down, and a 16-bit file for a master request stays
    /// lossless — the label is never inflated.
    static func labelled(_ served: AudioQuality?, token: String?, header: Data) -> AudioQuality? {
        guard let served, let token else { return served }
        let named = LXQualityToken.named(token)
        if let named, named.kind == .spatial {
            if let channels = flacChannels(header: header) {
                return channels > 2 ? named.tier : served
            }
            return CodaChainAudioContainer.sniff(header) == .m4a ? named.tier : served
        }
        if named?.canonical == "master", served == .hires { return .master }
        return served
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
    }

    // MARK: - Local files (Coda `localLevel` / `localBitrate` / `localTier`)

    /// The tier a local file answers for a reported tier: a
    /// lossless-class report is corrected by the file itself, a
    /// lossy report stands (Coda `localLevel`).
    static func localLevel(url: URL, reported: AudioQuality?) -> AudioQuality? {
        guard let reported else { return localTier(url: url) }
        if AudioSourceTiers.rank(reported) >= AudioSourceTiers.rank(.lossless),
           let measured = localTier(url: url) {
            return measured
        }
        return reported
    }

    /// The container's own bitrate, when it reports one (Coda
    /// `localBitrate`, `kAudioFilePropertyBitRate`).
    static func localBitrate(url: URL) -> Int? {
        var file: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &file) == noErr,
              let file else { return nil }
        defer { AudioFileClose(file) }
        var bitRate: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioFileGetProperty(
            file, kAudioFilePropertyBitRate, &size, &bitRate) == noErr,
            bitRate > 0 else { return nil }
        return Int(bitRate)
    }

    /// The tier a local file's own format declares (Coda
    /// `localTier`): FLAC/ALAC/PCM by sample rate and bit depth,
    /// lossy codecs by bitrate.
    static func localTier(url: URL) -> AudioQuality? {
        var file: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &file) == noErr,
              let file else { return nil }
        defer { AudioFileClose(file) }
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioFileGetProperty(
            file, kAudioFilePropertyDataFormat, &size, &format) == noErr
        else { return nil }
        let depths: [UInt32: Int] = [1: 16, 2: 20, 3: 24, 4: 32]
        switch format.mFormatID {
        case kAudioFormatFLAC, kAudioFormatAppleLossless, kAudioFormatLinearPCM:
            let depth = depths[format.mFormatFlags & 0xFF] ?? Int(format.mBitsPerChannel)
            return losslessTier(
                sampleRate: format.mSampleRate, bitDepth: depth > 0 ? depth : 16)
        case kAudioFormatMPEG4AAC, kAudioFormatMPEGLayer3, kAudioFormatOpus:
            return lossyTier(bitrate: localBitrate(url: url).map(Double.init))
        default:
            return lossyTier(bitrate: localBitrate(url: url).map(Double.init))
        }
    }

    private static let probeSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 8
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
            return Checked(quality: nil, bitrate: nil, format: nil, reached: false)
        }
        guard let (file, bitrate) = try await audioFile(
            at: url, durationMS: durationMS, decryptor: decryptor) else {
            return Checked(quality: nil, bitrate: nil, format: nil, reached: false)
        }
        let served = labelled(
            flacTier(header: file.header)
                ?? lossyTier(bitrate: bitrate.map { $0 * 0.95 }),
            token: token, header: file.header)
        return Checked(
            quality: served,
            bitrate: bitrate.map { Int($0) },
            format: CodaChainAudioContainer.sniff(file.header)?.rawValue,
            reached: true,
            byteCount: file.byteCount.map { Int64($0) })
    }

    /// The download check (Coda `downloadProbe`): like `checked`,
    /// but a file whose size the server will not name cannot be
    /// downloaded — its completeness could never be verified.
    static func downloadProbe(url: URL, durationMS: Int, token: String?,
                              decryptor: CodaChainQMCDecryptor? = nil) async throws -> Checked {
        let found = try await checked(
            url: url, durationMS: durationMS, token: token, decryptor: decryptor)
        guard found.reached, found.byteCount != nil else {
            throw AudioSourceMiss.noStream("音源未提供文件大小")
        }
        return found
    }

    /// The probed file and its estimated bitrate, or nil when
    /// the probe could not connect.
    private static func audioFile(at url: URL, durationMS: Int,
                                  decryptor: CodaChainQMCDecryptor? = nil) async throws -> (file: Probe, bitrate: Double?)? {
        var result = await probe(url, ranged: true, decryptor: decryptor)
        // Some servers refuse a range but serve the file.
        if case .refused = result { result = await probe(url, ranged: false, decryptor: decryptor) }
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
        let bitrate: Double? = file.byteCount.flatMap { size in
            seconds > 0 && size > 0 ? size * 8 / seconds : nil
        }
        let minimum = file.isCompact ? LXQualityToken.minimumBitrate / 2 : LXQualityToken.minimumBitrate
        if let bitrate, bitrate < minimum {
            throw AudioSourceMiss.noStream("仅提供试听片段")
        }
        return (file, bitrate)
    }

    private enum ProbeResult { case file(Probe), refused(Int), notAudio, unknown }

    private struct Probe {
        let header: Data
        let byteCount: Double?
        /// AAC and Ogg sound full at rates where an MP3 could only be a preview.
        var isCompact: Bool { [.m4a, .aac, .ogg].contains(CodaChainAudioContainer.sniff(header)) }
    }

    private static func probe(_ url: URL, ranged: Bool,
                              decryptor: CodaChainQMCDecryptor? = nil) async -> ProbeResult {
        // Some servers take several seconds to send the first
        // bytes of a large lossless file (8 s budget, as Coda).
        // An encrypted file is judged by its decrypted bytes:
        // the ID3 skip below runs on decrypted bytes too.
        var request = URLRequest(
            url: CodaChainEncryptedAudio.remote(url), timeoutInterval: 8)
        request.setValue(LXQualityToken.lxUserAgent, forHTTPHeaderField: "User-Agent")
        for (field, value) in CodaChainEncryptedAudio.downloadHeaders(for: url) {
            request.setValue(value, forHTTPHeaderField: field)
        }
        if ranged { request.setValue("bytes=0-41", forHTTPHeaderField: "Range") }
        guard let (bytes, response) = try? await probeSession.bytes(for: request),
              let http = response as? HTTPURLResponse else { return .unknown }
        guard (200...299).contains(http.statusCode) else {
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
        } catch { return .unknown }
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
        guard CodaChainAudioContainer.sniff(header) != nil else { return .notAudio }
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
        return .file(Probe(header: header, byteCount: total))
    }

    /// 42 bytes from `offset`, or nil when the server will not send them.
    private static func audioBytes(of url: URL, from offset: Int,
                                   decryptor: CodaChainQMCDecryptor? = nil) async -> Data? {
        var request = URLRequest(
            url: CodaChainEncryptedAudio.remote(url), timeoutInterval: 8)
        request.setValue("bytes=\(offset)-\(offset + 41)", forHTTPHeaderField: "Range")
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
