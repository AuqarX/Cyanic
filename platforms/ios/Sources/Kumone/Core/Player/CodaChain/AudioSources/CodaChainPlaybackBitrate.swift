#if os(iOS)
import Foundation

// Ported from Coda 0.1.7 `PlaybackBitrate.swift` (Wow-CaiCai/Coda,
// AGPL-3.0; see COPYING in the Coda repository).

/// The average bitrate of the file that is playing, from its size and the
/// song's duration, as the 音源优选 page shows it: a local file is measured
/// on disk, a remote one by the size its server reports for a one-byte range.
enum CodaChainPlaybackBitrate {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 6
        return URLSession(configuration: configuration)
    }()

    /// Bits per second, or nil when the size or duration is unknown.
    static func measure(url: URL, durationSeconds: TimeInterval) async -> Int? {
        guard durationSeconds > 0, durationSeconds.isFinite,
              let bytes = await byteCount(of: url), bytes > 0 else { return nil }
        return Int((Double(bytes) * 8 / durationSeconds).rounded())
    }

    static func byteCount(of url: URL) async -> Int64? {
        if url.isFileURL {
            return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        }
        var request = URLRequest(url: CodaChainEncryptedAudio.remote(url))
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.setValue(LXQualityToken.lxUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (bytes, response) = try? await session.bytes(for: request) else { return nil }
        // Only the headers are wanted, even from a server that ignores the range.
        bytes.task.cancel()
        guard let http = response as? HTTPURLResponse else { return nil }
        if http.statusCode == 206, let total = http.value(forHTTPHeaderField: "Content-Range")?
            .split(separator: "/").last.flatMap({ Int64($0) }) {
            return total
        }
        return http.statusCode == 200 && http.expectedContentLength > 0 ? http.expectedContentLength : nil
    }

    /// "1411 kbps".
    static func title(bitrate: Int?) -> String? {
        guard let bitrate, bitrate > 0 else { return nil }
        return "\(Int((Double(bitrate) / 1000).rounded())) kbps"
    }
}
#endif
