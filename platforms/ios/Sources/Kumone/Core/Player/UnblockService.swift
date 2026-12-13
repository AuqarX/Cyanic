import CryptoKit
#if os(macOS)
import Foundation
import os.log

/// Native reimplementation of UnblockNeteaseMusic's core providers.
/// When NetEase refuses to serve a track (no copyright / delisted / paid),
/// resolve an alternative stream from third-party sources.
///
/// Provider order mirrors UnblockNeteaseMusic/server:
/// 1. pyncmd — GD Studio API, resolves by the ORIGINAL NetEase id (best fidelity)
/// 2. kugou  — fuzzy search + duration match, tracker URL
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
        if let url = await kugou(track) {
            return Resolved(url: url, source: String(localized: "酷狗音乐"))
        }
        return nil
    }

    private static func keyword(for track: Track) -> String {
        "\(track.name) \(track.artists.first?.name ?? "")"
            .trimmingCharacters(in: .whitespaces)
    }

    /// UNM's `select`: first of the top 5 within ±5 s of the target duration, else the first.
    private static func selectMatch<T>(_ list: [T], durationMS: Int,
                                       duration: (T) -> Int) -> T? {
        if let match = list.prefix(5).first(where: {
            duration($0) > 0 && abs(duration($0) - durationMS) < 5000
        }) {
            return match
        }
        return list.first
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

    // MARK: - kugou

    private static func kugou(_ track: Track) async -> URL? {
        let query = keyword(for: track)
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let searchURL = "http://mobilecdn.kugou.com/api/v3/search/song?format=json&keyword=\(query)&page=1&pagesize=10"
        guard let data = await get(searchURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = obj["data"] as? [String: Any],
              let info = dataObj["info"] as? [[String: Any]], !info.isEmpty
        else { return nil }

        struct KugouSong {
            let hash: String
            let albumID: String
            let durationMS: Int
        }
        let songs: [KugouSong] = info.compactMap { item in
            guard let hash = item["hash"] as? String else { return nil }
            let albumID = (item["album_id"] as? String) ?? String(item["album_id"] as? Int ?? 0)
            let duration = item["duration"] as? Int ?? 0
            return KugouSong(hash: hash, albumID: albumID, durationMS: duration * 1000)
        }
        guard let match = selectMatch(songs, durationMS: track.durationMS, duration: \.durationMS)
        else { return nil }

        let key = Insecure.MD5.hash(data: Data("\(match.hash)kgcloudv2".utf8))
            .map { String(format: "%02x", $0) }.joined()
        let trackURL = "https://trackercdn.kugou.com/i/v2/?key=\(key)&hash=\(match.hash)"
            + "&appid=1005&pid=2&cmd=25&behavior=play&album_id=\(match.albumID)"
        guard let body = await get(trackURL),
              let obj2 = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let urls = obj2["url"] as? [String],
              let first = urls.first, let url = URL(string: first)
        else { return nil }
        return url
    }
}
#endif
