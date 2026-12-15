import Foundation

struct LyricSharePresentation: Identifiable, Hashable {
    let song: Song
    let lyrics: [LyricLine]
    let initialLyricID: LyricLine.ID
    /// Echo seam: 歌曲所在平台的官方链接（OfficialShareLinkBuilder
    /// 按当前 Track 生成）；无官方链接时为 nil，海报只分享歌词文本。
    var officialURL: URL? = nil

    var id: String {
        "\(song.id)-\(initialLyricID)"
    }
}

struct LyricSharePayload: Identifiable {
    let id = UUID()
    let song: Song
    let lyrics: [LyricLine]
    var officialURL: URL? = nil

    var songURL: URL? {
        // Echo seam: MeloX routes this through NeteaseShareResource (social
        // sharing models, not ported). Echo 按歌曲自身平台生成官方
        // 链接（网易云/QQ/酷狗/汽水），无链接时不冒充。
        officialURL
    }

    var originalLyricsText: String {
        lyrics
            .map(\.text)
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var subject: String {
        L10n.joined(
            [song.name, song.artistText],
            separatorKey: "ui.common.title_detail_separator"
        )
    }
}
