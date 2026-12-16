#if os(macOS)
import Foundation
import os.log

/// Native reimplementation of UnblockNeteaseMusic's core providers.
/// When NetEase refuses to serve a track (no copyright / delisted / paid),
/// resolve an alternative stream from third-party sources.
///
/// Provider: pyncmd — GD Studio API, resolves by the ORIGINAL
/// NetEase id (best fidelity).
enum UnblockService {
    private static let log = Logger(subsystem: "im.missuo.kumone", category: "unblock")

    struct Resolved {
        let url: URL
        let source: String
    }

    static func resolve(_ track: Track) async -> Resolved? {
        if let url = await pyncmd(track) {
            return Resolved(url: url, source: "pyncmd")
        }
        return nil
    }

    private static func get(_ urlString: String, userAgent: String = "Mozilla/5.0") async -> Data? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false
        else { return nil }
        return data
    }

    // MARK: - pyncmd

    private static func pyncmd(_ track: Track) async -> URL? {
        let urlString = "https://music-api.gdstudio.xyz/api.php?types=url&source=netease&id=\(track.id)&br=320"
        guard let data = await get(urlString),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let br = obj["br"] as? Int, br > 0,
              let urlValue = obj["url"] as? String,
              let url = URL(string: urlValue.replacingOccurrences(of: "http://", with: "https://"))
        else { return nil }
        return url
    }
}
#endif
