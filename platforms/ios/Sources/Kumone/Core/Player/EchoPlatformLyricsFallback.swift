import Foundation

/// Echo platform lyric supply feeding the MeloX engine when MeloX's own
/// sources (NetEase / AMLL TTML / QQ Music / custom source) find nothing:
/// Bilibili subtitle tracks, LX user-API scripts, LX catalogues
/// (Kuwo / Kugou / QQ / Migu / Qishui) and cross-platform catalogue
/// matches. All texts are parsed with MeloX's `LyricParser`; LX verbatim
/// payloads (`[mm:ss.xxx]<offsetMs,durMs>word`) are first converted to
/// NetEase YRC so MeloX's syllable parser can read them.
nonisolated enum EchoPlatformLyricsFallback {
    static func lines(for track: Track) async -> [LyricLine] {
        let sourceKey = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
        #if os(iOS)
        if sourceKey == "bili" {
            let lines = await bilibiliLines(for: track)
            if !lines.isEmpty { return lines }
        }
        if !sourceKey.isEmpty,
           await LXSourceStore.shared.selectedSource != nil,
           let lx = try? await LXUserAPIService.shared.resolveLyrics(for: track) {
            let lines = parse(
                lyric: lx.lyric, tlyric: lx.tlyric, rlyric: lx.rlyric,
                lxlyric: lx.lxlyric, yrc: lx.yrc)
            if !lines.isEmpty { return lines }
        }
        if !sourceKey.isEmpty,
           let native = try? await LXCatalogService.nativeLyrics(for: track) {
            let lines = parse(native: native)
            if !lines.isEmpty { return lines }
        }
        for platform in ["tx", "wy", "kw", "kg", "mg"] where platform != sourceKey {
            guard let matched = await LXCatalogService.matchingTrack(track, on: platform),
                  let native = try? await LXCatalogService.nativeLyrics(for: matched) else {
                continue
            }
            let lines = parse(native: native)
            if !lines.isEmpty { return lines }
        }
        #endif
        return []
    }

    static func parse(native: LXCatalogService.NativeLyrics) -> [LyricLine] {
        parse(
            lyric: native.lyric, tlyric: native.tlyric,
            rlyric: native.rlyric, lxlyric: native.lxlyric, yrc: nil)
    }

    static func parse(
        lyric: String,
        tlyric: String?,
        rlyric: String?,
        lxlyric: String?,
        yrc: String?
    ) -> [LyricLine] {
        let yrcText = verbatimYRC(yrc: yrc, lxlyric: lxlyric, lyric: lyric)
        return LyricParser.parse(
            yrc: yrcText,
            lrc: lyric,
            translatedLRC: tlyric ?? "",
            romanizedLRC: rlyric ?? "")
    }

    /// Picks the best verbatim payload and normalizes it to YRC. LX
    /// payloads carry `<offsetMs,durMs>` tags; NetEase YRC carries
    /// `(startMs,durMs,0)` groups and passes through unchanged.
    private static func verbatimYRC(yrc: String?, lxlyric: String?, lyric: String) -> String {
        for candidate in [yrc, lxlyric, lyric] {
            guard let candidate, !candidate.isEmpty else { continue }
            if isLXVerbatim(candidate) {
                let converted = lxVerbatimToYRC(candidate)
                if !converted.isEmpty { return converted }
            } else if candidate.contains("](") {
                return candidate
            }
        }
        return ""
    }

    private static func isLXVerbatim(_ text: String) -> Bool {
        text.range(of: #"<\d+,\d+>"#, options: .regularExpression) != nil
    }

    /// `[mm:ss.xxx]<offsetMs,durMs>word…` → `[lineStartMs,lineDurMs](absStartMs,durMs,0)word…`.
    /// Lines without verbatim tags are dropped here; `LyricParser.parse`
    /// still receives the original LRC text, so a fully untagged payload
    /// degrades to line-synchronized lyrics instead of vanishing.
    static func lxVerbatimToYRC(_ source: String) -> String {
        var output: [String] = []
        for rawLine in source.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let stamp = String(line[line.index(after: line.startIndex)..<close])
            guard let lineStart = lxTimestampMilliseconds(stamp) else { continue }
            let rest = String(line[line.index(after: close)...])
            var words: [(start: Int, duration: Int, text: String)] = []
            var remainder = Substring(rest)
            while let lt = remainder.firstIndex(of: "<") {
                guard let gt = remainder[lt...].firstIndex(of: ">") else { break }
                let spec = remainder[remainder.index(after: lt)..<gt]
                let parts = spec.split(separator: ",")
                guard parts.count == 2,
                      let offset = Int(parts[0]),
                      let duration = Int(parts[1]) else { break }
                let after = remainder[remainder.index(after: gt)...]
                let nextLT = after.firstIndex(of: "<") ?? after.endIndex
                words.append((lineStart + offset, duration, String(after[..<nextLT])))
                remainder = after[nextLT...]
            }
            guard !words.isEmpty else { continue }
            let lineEnd = words.map { $0.start + $0.duration }.max() ?? lineStart
            let syllables = words
                .map { "(\($0.start),\($0.duration),0)\($0.text)" }
                .joined()
            output.append("[\(lineStart),\(max(lineEnd - lineStart, 0))]\(syllables)")
        }
        return output.joined(separator: "\n")
    }

    private static func lxTimestampMilliseconds(_ stamp: String) -> Int? {
        let parts = stamp.split(whereSeparator: { $0 == ":" || $0 == "." })
        guard parts.count >= 2,
              let minutes = Int(parts[0]),
              let seconds = Int(parts[1]) else { return nil }
        var milliseconds = (minutes * 60 + seconds) * 1000
        if parts.count >= 3 {
            let fraction = String(parts[2])
            let padded = (fraction + "000").prefix(3)
            milliseconds += Int(padded) ?? 0
        }
        return milliseconds
    }

    #if os(iOS)
    /// Bilibili videos: the video's own subtitle track becomes the lyric
    /// sheet (Chinese first, then AI, then translated), line-synchronized.
    private static func bilibiliLines(for track: Track) async -> [LyricLine] {
        let cookie = await BilibiliSessionStore.shared.cookie
        let bvid = track.sourceMetadata["bvid"] ?? track.sourceMetadata["songmid"] ?? ""
        guard let video = try? await BilibiliAPI.shared.videoDetail(bvid: bvid, cookie: cookie),
              let cid = video.cid else {
            await DiagnosticLogStore.shared.append(
                level: .warning, category: "哔哩哔哩播放",
                message: "听视频：读取视频详情失败，无法获取字幕", detail: bvid)
            return []
        }
        var tracks = video.subtitles
        if let extra = try? await BilibiliAPI.shared.subtitleTracks(
            bvid: video.bvid, aid: video.aid, cid: cid, cookie: cookie) {
            for item in extra where !tracks.contains(where: {
                $0.language == item.language
                    && $0.isAIGenerated == item.isAIGenerated
                    && $0.isTranslated == item.isTranslated
            }) { tracks.append(item) }
        }
        let ranked = tracks.sorted { lhs, rhs in
            func score(_ s: BilibiliAPI.Subtitle) -> Int {
                (s.language.lowercased().contains("zh") ? 0 : 4)
                    + (s.isAIGenerated ? 1 : 0)
                    + (s.isTranslated ? 2 : 0)
            }
            return score(lhs) < score(rhs)
        }
        if ranked.isEmpty {
            await DiagnosticLogStore.shared.append(
                level: .info, category: "哔哩哔哩播放",
                message: "听视频：该视频没有字幕",
                detail: video.bvid + (cookie == nil ? "（未登录，AI 字幕需要登录账号）" : ""))
        }
        for chosen in ranked {
            guard let cues = try? await BilibiliAPI.shared.subtitleCues(for: chosen, cookie: cookie),
                  !cues.isEmpty else { continue }
            let sorted = cues
                .map { (start: $0.start, text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
                .filter { !$0.text.isEmpty }
                .sorted { $0.start < $1.start }
            guard !sorted.isEmpty else { continue }
            return sorted.enumerated().map { index, cue in
                let nextStart = index + 1 < sorted.count ? sorted[index + 1].start : cue.start + 4
                return LyricLine(
                    id: "bili:\(index)",
                    time: cue.start,
                    duration: max(nextStart - cue.start, 0.1),
                    timingKind: .lineSynchronized,
                    text: cue.text)
            }
        }
        return []
    }
    #endif
}
