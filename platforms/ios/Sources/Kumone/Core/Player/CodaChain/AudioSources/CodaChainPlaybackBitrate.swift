#if os(iOS)
import Foundation

// Ported from Coda 0.1.7 `PlaybackBitrate.swift` (Wow-CaiCai/Coda,
// AGPL-3.0; see COPYING in the Coda repository), adapted to
// Cyanic's duration-in-seconds call sites.

/// The playing file's measured bitrate, for the source picker's
/// header line and its checked-against-playback warning: a local
/// file by its size over the song's duration, a remote one by a
/// one-byte range request's total size.
enum CodaChainPlaybackBitrate {
    /// Bits per second, or nil when the size cannot be learned.
    static func measure(url: URL, durationSeconds: TimeInterval) async -> Int? {
        guard durationSeconds > 0, durationSeconds.isFinite else { return nil }
        let byteCount: Int64?
        if url.isFileURL {
            byteCount = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
                .map(Int64.init)
        } else {
            byteCount = await remoteByteCount(url)
        }
        guard let byteCount, byteCount > 0 else { return nil }
        return Int(Double(byteCount) * 8 / durationSeconds)
    }

    /// `1411 kbps`-style title (integer kbps, as Coda titles it).
    static func title(bitrate: Int?) -> String? {
        guard let bitrate, bitrate > 0 else { return nil }
        return "\(bitrate / 1000) kbps"
    }

    private static func remoteByteCount(_ url: URL) async -> Int64? {
        var request = URLRequest(
            url: CodaChainEncryptedAudio.remote(url), timeoutInterval: 6)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.setValue(LXQualityToken.lxUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else { return nil }
        if http.statusCode == 206,
           let range = http.value(forHTTPHeaderField: "Content-Range"),
           let size = range.split(separator: "/").last.flatMap({ Int64($0) }) {
            return size
        }
        if http.statusCode == 200, http.expectedContentLength > 0 {
            return http.expectedContentLength
        }
        return nil
    }
}
#endif
