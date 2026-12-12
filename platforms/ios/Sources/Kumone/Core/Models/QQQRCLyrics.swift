import Foundation

/// QQ Music word-by-word (QRC) lyrics supply: fetch the encrypted payload
/// and hand the decrypted plaintext to the Coda kernel
/// (`QQMusicLyricDecoder` + `QRCLyricNormalizer` via
/// `LyricsSupplyAdapter.qrcResponse`). The fetch segment is Echo's; the
/// previous hand-rolled QRC parser is retired.
enum QQQRCLyrics {
    static func lyricResponse(musicID: String) async -> LyricResponse? {
        guard let url = URL(string: "https://c.y.qq.com/qqmusic/fcgi-bin/lyric_download.fcg") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("version=15&miniversion=82&lrctype=4&musicid=\(musicID)".utf8)
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let body = String(data: data, encoding: .utf8),
              let hex = firstCapture(#"<content[^>]*>\s*<!\[CDATA\[([0-9A-Fa-f]+)\]\]>"#, in: body),
              let plaintext = QQMusicLyricDecoder.decode(hex) else { return nil }
        return LyricsSupplyAdapter.qrcResponse(plaintext)
    }

    private static func firstCapture(_ pattern: String, in text: String) -> String? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}
