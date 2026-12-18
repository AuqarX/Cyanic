import Foundation

nonisolated enum CustomLyricsClient {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 12
        return URLSession(configuration: configuration)
    }()

    static func load(_ source: CustomLyricsSource, for song: LyricsSongMetadata) async throws -> ResolvedLyrics {
        let url = try source.url(for: song)
        let (data, response) = try await session.data(from: url)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count <= 4_194_304 else { throw LyricSourceError.invalidResponse }
        return try parse(
            data,
            titleHint: song.title,
            artistHint: song.artist
        )
    }

    static func parse(
        _ data: Data,
        titleHint: String? = nil,
        artistHint: String? = nil
    ) throws -> ResolvedLyrics {
        guard var text = String(data: data, encoding: .utf8) else { throw LyricSourceError.invalidResponse }
        var translation = ""
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            guard let content = json["syncedLyrics"] as? String ?? json["lrc"] as? String
                    ?? json["ttml"] as? String ?? json["text"] as? String
                    ?? ((json["lrc"] as? [String: Any])?["lyric"] as? String) else { throw LyricSourceError.noLyrics }
            text = content
            translation = json["translation"] as? String ?? ((json["tlyric"] as? [String: Any])?["lyric"] as? String) ?? ""
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
        // MelismaFormats 八格式解析优先（2026-12-18 全量
        // 接入）：TTML/LRC/LRC-A2/YRC/QRC/LYS/LYL/LQE 自动
        // 识别并修复；不可识别时回退现行 TTML/LRC 路径。
        // 独立翻译轨仍走现行合并（Melisma 解析只处理主轨
        // 文本，翻译由 LyricParser 按时间轴挂接）。
        let lines: [LyricLine]
        if translation.isEmpty,
           MelismaFormatsBridge.repairEnabledPreference,
           let parsed = MelismaFormatsBridge.parseAnyFormat(
               text,
               stripCreditLines: MelismaFormatsBridge
                   .stripCreditLinesPreference,
               titleHint: titleHint,
               artistHint: artistHint
           ) {
            lines = parsed
        } else {
            lines = text.hasPrefix("<") ? TTMLLyricParser.parse(text)
                : LyricParser.parse(yrc: "", lrc: text, translatedLRC: translation)
        }
        guard !lines.isEmpty else { throw LyricSourceError.noLyrics }
        return ResolvedLyrics(source: .custom, quality: .customSynchronized, lines: lines, isPureMusic: false)
    }
}
