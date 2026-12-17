import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 一次分享的全部内容：官方链接（可空）+ 富预览标题/封面 +
/// 无链接时的文本回退。分享出去的是链接本身；本地歌曲等没有
/// 官方链接的实体只分享「歌名 - 歌手」文本，不冒充链接。
struct OfficialShareContent: Equatable {
    let url: URL?
    let title: String
    let coverURL: URL?
    let fallbackText: String

    /// 「复制链接」复制的内容：有官方链接复制纯 URL，
    /// 没有则复制回退文本。
    var copyText: String { url?.absoluteString ?? fallbackText }
    var hasOfficialLink: Bool { url != nil }
}

/// 各音乐平台官方分享链接构建器。按被分享实体自身的平台与
/// 类型生成链接（不是当前选中 tab 的平台）。格式均已用真实
/// ID 实测（2026-12-15）：
/// - 网易云：music.163.com/{song|playlist|album|artist}?id=
///   （移动端 302 到 y.music.163.com/m/... 官方页）
/// - QQ：y.qq.com/n/ryqq/{songDetail|playlist|albumDetail|singer}/
///   （移动端 302 到 i.y.qq.com 官方分享页）
enum OfficialShareLinkBuilder {
    enum EntityKind {
        case track
        case playlist
        case album
        case artist
    }

    /// 平台 + 类型 + 实体 ID → 官方 URL；ID 不可用时返回 nil。
    /// `extra` 为附加参数预留（当前无平台使用）。
    static func url(platform: LXCatalogPlatform, kind: EntityKind,
                    id: String, extra: [String: String] = [:]) -> URL? {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "0" else { return nil }
        // LX 目录里的合成 ID（top:/feed:/search: 等榜单与聚合
        // 伪歌单）没有官方页面，诚实降级为文本。
        guard !trimmed.contains(":") else { return nil }
        switch platform {
        case .wy:
            guard let numeric = Int(trimmed), numeric > 0 else { return nil }
            let path: String
            switch kind {
            case .track: path = "song"
            case .playlist: path = "playlist"
            case .album: path = "album"
            case .artist: path = "artist"
            }
            return URL(string: "https://music.163.com/\(path)?id=\(numeric)")
        case .tx:
            // QQ 的 mid/tid 是字母数字串；纯数字的单曲 ID 不是
            // songmid（songDetail 只认 mid），缺 mid 时诚实降级。
            switch kind {
            case .track:
                guard trimmed.contains(where: \.isLetter) else { return nil }
                return URL(string: "https://y.qq.com/n/ryqq/songDetail/\(trimmed)")
            case .playlist:
                return URL(string: "https://y.qq.com/n/ryqq/playlist/\(trimmed)")
            case .album:
                guard trimmed.contains(where: \.isLetter) else { return nil }
                return URL(string: "https://y.qq.com/n/ryqq/albumDetail/\(trimmed)")
            case .artist:
                guard trimmed.contains(where: \.isLetter) else { return nil }
                return URL(string: "https://y.qq.com/n/ryqq/singer/\(trimmed)")
            }
        case .kg:
            // Kugou web pages (verified shapes): the track
            // page keys on the file hash, playlists on the
            // special id.
            switch kind {
            case .track:
                guard trimmed.count >= 16, trimmed.allSatisfy(\.isHexDigit) else { return nil }
                return URL(string: "https://www.kugou.com/song/#hash=\(trimmed.uppercased())")
            case .playlist:
                // Catalogue playlist ids arrive as
                // "id_12345"; the public page keys on the
                // bare numeric special id.
                let specialID = trimmed.hasPrefix("id_")
                    ? String(trimmed.dropFirst(3)) : trimmed
                guard !specialID.isEmpty else { return nil }
                return URL(string: "https://www.kugou.com/yy/special/single/\(specialID).html")
            case .album:
                return URL(string: "https://www.kugou.com/album/info/\(trimmed)")
            case .artist:
                return URL(string: "https://www.kugou.com/singer/info/\(trimmed)")
            }
        case .kw:
            // Trailing slash is load-bearing (verified
            // 2026-12-17 with real IDs): without it the
            // song/singer pages answer 500 from some
            // egresses; with it they 302 to the mobile
            // official pages (200, title present).
            switch kind {
            case .track:
                return URL(string: "https://www.kuwo.cn/play_detail/\(trimmed)/")
            case .playlist:
                return URL(string: "https://www.kuwo.cn/playlist_detail/\(trimmed)/")
            case .album:
                return URL(string: "https://www.kuwo.cn/album_detail/\(trimmed)/")
            case .artist:
                return URL(string: "https://www.kuwo.cn/singer_detail/\(trimmed)/")
            }
        case .am:
            // The catalogue source is the TW storefront;
            // share links point at the same storefront.
            guard let numeric = Int(trimmed), numeric > 0 else { return nil }
            let path: String
            switch kind {
            case .track: path = "song"
            case .playlist: return nil
            case .album: path = "album"
            case .artist: path = "artist"
            }
            return URL(string: "https://music.apple.com/tw/\(path)/\(numeric)")
        case .dz:
            guard let numeric = Int(trimmed), numeric > 0 else { return nil }
            let path: String
            switch kind {
            case .track: path = "track"
            case .playlist: path = "playlist"
            case .album: path = "album"
            case .artist: path = "artist"
            }
            return URL(string: "https://www.deezer.com/\(path)/\(numeric)")
        case .ytm:
            let path: String
            switch kind {
            case .track: path = "watch?v="
            case .playlist: path = "playlist?list="
            case .album: path = "browse/"
            case .artist: path = "channel/"
            }
            return URL(string: "https://music.youtube.com/\(path)\(trimmed)")
        case .aggregate:
            return nil
        }
    }

    /// 歌曲的官方链接：按歌曲自身平台与平台 ID 生成。
    /// LX 歌曲带 songmid/平台数字 ID 时同样成立；
    /// 本地文件等无平台 ID 的歌曲返回 nil。
    static func trackURL(_ track: Track) -> URL? {
        let normalized = track.normalizedForLXPlayback()
        let source = (normalized.source ?? "").lowercased()
        switch source {
        case "wy":
            return url(platform: .wy, kind: .track, id: String(track.id))
        case "tx":
            let mid = normalized.sourceMetadata["songmid"] ?? ""
            // songmid 与 strMediaMid 相同说明只有文件 ID、
            // 没有真正的 songmid，拼出的链接打不开，降级。
            if !mid.isEmpty, mid == normalized.sourceMetadata["strMediaMid"] {
                return nil
            }
            return url(platform: .tx, kind: .track, id: mid)
        case "kg":
            return url(platform: .kg, kind: .track,
                       id: normalized.sourceMetadata["hash"] ?? "")
        case "kw":
            return url(platform: .kw, kind: .track,
                       id: normalized.sourceMetadata["copyrightId"]
                           ?? normalized.sourceMetadata["songmid"] ?? "")
        case "am":
            return url(platform: .am, kind: .track,
                       id: normalized.sourceMetadata["appleTrackId"] ?? "")
        case "dz":
            return url(platform: .dz, kind: .track,
                       id: normalized.sourceMetadata["deezerTrackId"] ?? "")
        case "ytm":
            return url(platform: .ytm, kind: .track,
                       id: normalized.sourceMetadata["ytmVideoId"] ?? "")
        default:
            return nil
        }
    }

    static func trackContent(_ track: Track) -> OfficialShareContent {
        OfficialShareContent(
            url: trackURL(track),
            title: track.name,
            coverURL: track.album.picUrl?.resizedImageURL(512),
            fallbackText: "\(track.name) - \(track.artistNames)"
        )
    }

    static func playlistContent(platform: LXCatalogPlatform, id: String,
                                title: String, coverURL: URL?,
                                author: String? = nil) -> OfficialShareContent {
        let fallback = author.map { "\(title) - \($0)" } ?? "\(title) - \(platform.displayName)"
        return OfficialShareContent(
            url: url(platform: platform, kind: .playlist, id: id),
            title: title,
            coverURL: coverURL,
            fallbackText: fallback
        )
    }

    static func albumContent(platform: LXCatalogPlatform, id: String,
                             title: String, coverURL: URL?,
                             artistName: String? = nil) -> OfficialShareContent {
        let fallback = artistName.map { "\(title) - \($0)" } ?? "\(title) - \(platform.displayName)"
        return OfficialShareContent(
            url: url(platform: platform, kind: .album, id: id),
            title: title,
            coverURL: coverURL,
            fallbackText: fallback
        )
    }

    static func artistContent(platform: LXCatalogPlatform, id: String,
                              name: String, coverURL: URL?) -> OfficialShareContent {
        OfficialShareContent(
            url: url(platform: platform, kind: .artist, id: id),
            title: name,
            coverURL: coverURL,
            fallbackText: "\(name) - \(platform.displayName)"
        )
    }
}

/// 带官方链接与富预览的系统分享入口：有链接时以 URL 为分享项
/// （复制链接得到纯 URL），预览带标题与封面；无链接时分享
/// 回退文本。封面异步加载，失败不阻塞分享。
struct OfficialShareLink<Label: View>: View {
    let content: OfficialShareContent
    @ViewBuilder var label: () -> Label

    @State private var coverImage: Image?

    var body: some View {
        Group {
            if let url = content.url {
                ShareLink(item: url,
                          preview: SharePreview(content.title,
                                                image: coverImage ?? Image(systemName: "music.note"))) {
                    label()
                }
            } else {
                ShareLink(item: content.fallbackText) {
                    label()
                }
            }
        }
        .task(id: content.coverURL) {
            await loadCover()
        }
    }

    private func loadCover() async {
        guard let coverURL = content.coverURL else {
            coverImage = nil
            return
        }
        #if canImport(UIKit)
        guard let (data, _) = try? await URLSession.shared.data(from: coverURL),
              let uiImage = UIImage(data: data) else { return }
        coverImage = Image(uiImage: uiImage)
        #endif
    }
}

/// 歌曲「分享 + 复制链接」菜单项（播放页 ••• 菜单共用）：
/// 走官方链接构建器；无官方链接时分享/复制「歌名 - 歌手」。
struct TrackShareMenuItems: View {
    let track: Track

    var body: some View {
        let content = OfficialShareLinkBuilder.trackContent(track)
        OfficialShareLink(content: content) {
            Label("分享歌曲", systemImage: "square.and.arrow.up")
        }
        Button {
            Platform.copyToPasteboard(string: content.copyText)
            FeedbackCenter.shared.show(content.hasOfficialLink
                ? String(localized: "链接已复制")
                : String(localized: "歌曲信息已复制"), kind: .success)
        } label: {
            Label(content.hasOfficialLink ? "复制链接" : "复制歌曲信息", systemImage: "link")
        }
    }
}
