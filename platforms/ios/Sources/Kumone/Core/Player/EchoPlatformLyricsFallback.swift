import Foundation

/// Echo platform lyric supply feeding the lyric engine when the
/// Cyanic pipeline's five sources find nothing: LX custom-source
/// scripts (through the CodaChain hosts), the track's own
/// platform catalogue lyrics (plugin-supplied through the
/// `LXCatalogService` funnel) and the NetEase catalogue match
/// for other platforms' tracks. QQ lyrics are no longer a leg
/// here (fix175): the pipeline carries its own QQ source
/// (plugin search + lyrics), so this fallback only runs after
/// that leg already settled empty.
/// All texts are parsed with the Cyanic `LyricParser`; LX
/// verbatim payloads (`[mm:ss.xxx]<offsetMs,durMs>word`) are
/// first converted to NetEase YRC so the syllable parser can
/// read them.
nonisolated enum EchoPlatformLyricsFallback {
    static func lines(for track: Track) async -> [LyricLine] {
        let sourceKey = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
        #if os(iOS)
        if !sourceKey.isEmpty,
           let lx = await LXHostCoordinator.shared.resolveLyrics(for: track) {
            let lines = parse(
                lyric: lx.lyric, tlyric: lx.tlyric, rlyric: lx.rlyric,
                lxlyric: lx.lxlyric, yrc: lx.yrc)
            if !lines.isEmpty { return lines }
        }
        // A QQ track skips this leg: the pipeline's QQ source
        // already asked the QQ plugin directly, and the
        // funnel's tx leg is the same plugin supply — asking
        // again would only repeat the plugin call.
        if !sourceKey.isEmpty, sourceKey != "tx",
           let native = try? await LXCatalogService.nativeLyrics(for: track) {
            let lines = parse(native: native)
            if !lines.isEmpty { return lines }
        }
        for platform in ["wy"] where platform != sourceKey {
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
}
