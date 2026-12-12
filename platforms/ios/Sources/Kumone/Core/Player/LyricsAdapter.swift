// Adapted from AuqarX/Coda, AGPL-3.0-or-later.
// Echo supply adapter: translates every raw lyric shape Echo's providers
// produce (NetEase LyricResponse, LX tuples, QQ QRC plaintext, Kugou KRC
// plaintext, Bilibili subtitle cues, Qishui lrc/yrc) into the Coda kernel's
// inputs. KRC conversion is ported from Coda's AlternativeLyricsAPI, itself
// adapted from WXRIW/Lyricify-Lyrics-Helper (Apache-2.0); see
// ThirdPartyNotices/Lyricify-Lyrics-Helper.md.
import Foundation

enum LyricsSupplyAdapter {
    // MARK: - Response construction

    static func makeResponse(lrc: String? = nil, tlyric: String? = nil,
                             romalrc: String? = nil, yrc: String? = nil,
                             ytlrc: String? = nil, yromalrc: String? = nil,
                             pureMusic: Bool? = nil) -> LyricResponse {
        func body(_ value: String?) -> LyricResponse.LyricBody? {
            guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return LyricResponse.LyricBody(lyric: value)
        }
        return LyricResponse(
            lrc: body(lrc), tlyric: body(tlyric), romalrc: body(romalrc),
            yrc: body(yrc), ytlrc: body(ytlrc), yromalrc: body(yromalrc),
            lyricUser: nil, transUser: nil, nolyric: nil, uncollected: nil,
            pureMusic: pureMusic)
    }

    /// LX source scripts are not completely consistent: some return escaped
    /// newlines or a BOM instead of a clean body. Normalize those forms
    /// before parsing so the UI never silently receives empty lyrics.
    static func normalizedBody(_ body: String) -> String {
        body
            .replacingOccurrences(of: "\\r\\n", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\r", with: "\n")
            .replacingOccurrences(of: "\\uFEFF", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
    }

    // MARK: - Verbatim format classification

    enum VerbatimFormat {
        case yrc        // [startMs,durMs](startMs,durMs,0)text…
        case qrc        // [startMs,durMs]text(startMs,durMs)…
        case lxVerbatim // [mm:ss.xxx]<offsetMs,durMs>text…
        case krc        // [startMs,durMs]<offsetMs,durMs,0>text…
        case none
    }

    static func classifyVerbatim(_ body: String) -> VerbatimFormat {
        var sawYRC = false, sawQRC = false, sawLX = false, sawKRC = false
        for raw in body.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("[") else { continue }
            if line.range(of: #"^\[\d+,\d+\]"#, options: .regularExpression) != nil {
                if line.contains("<") { sawKRC = true }
                else if line.range(of: #"\(\d+,\d+,\d+\)"#, options: .regularExpression) != nil { sawYRC = true }
                else if line.range(of: #"\(\d+,\d+\)"#, options: .regularExpression) != nil { sawQRC = true }
            } else if line.range(of: #"^\[\d+:\d+"#, options: .regularExpression) != nil,
                      line.range(of: #"<\d+,\d+>"#, options: .regularExpression) != nil {
                sawLX = true
            }
        }
        if sawKRC { return .krc }
        if sawYRC { return .yrc }
        if sawQRC { return .qrc }
        if sawLX { return .lxVerbatim }
        return .none
    }

    /// Converts LX Music's native verbatim layout
    /// `[00:12.340]<0,120>word<120,80>word…` (offsets relative to the line
    /// start) into NetEase-style YRC with absolute word timestamps.
    static func convertLXVerbatimToYRC(_ body: String) -> String? {
        let lineTag = #/^\[(\d+):(\d+)(?:[.:](\d+))?\]/#
        let wordTag = #/<(\d+),(\d+)>/#
        var converted: [String] = []
        for raw in LyricsParser.shiftingLRCOffset(body).components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let head = line.firstMatch(of: lineTag) else { continue }
            let minutes = Double(head.output.1) ?? 0
            let seconds = Double(head.output.2) ?? 0
            let fraction = head.output.3.map { (Double($0) ?? 0) / pow(10, Double($0.count)) } ?? 0
            let lineStartMS = Int(((minutes * 60 + seconds + fraction) * 1000).rounded())
            let content = line[head.range.upperBound...]
            let matches = content.matches(of: wordTag)
            guard !matches.isEmpty else { continue }
            var words: [String] = []
            var lineEndMS = lineStartMS
            for (offset, match) in matches.enumerated() {
                let startMS = lineStartMS + (Int(match.output.1) ?? 0)
                let durationMS = Int(match.output.2) ?? 0
                let pieceEnd = offset + 1 < matches.count
                    ? matches[offset + 1].range.lowerBound
                    : content.endIndex
                let piece = String(content[match.range.upperBound..<pieceEnd])
                guard !piece.isEmpty else { continue }
                words.append("(\(startMS),\(durationMS),0)\(piece)")
                lineEndMS = max(lineEndMS, startMS + durationMS)
            }
            guard !words.isEmpty else { continue }
            converted.append("[\(lineStartMS),\(max(lineEndMS - lineStartMS, 0))]\(words.joined())")
        }
        return converted.isEmpty ? nil : converted.joined(separator: "\n")
    }

    /// Kugou KRC plaintext → unified response. Word offsets are relative to
    /// the line start; translations in the `[language:]` block align by
    /// lyric-line index, including empty/`//` placeholders, which must never
    /// be compacted before matching.
    static func krcResponse(_ text: String) -> LyricResponse? {
        let translations = krcTranslations(text)
        var lrc: [String] = [], yrc: [String] = [], translatedLRC: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\u{feff}", with: "")
            guard let head = line.firstMatch(of: #/^\[(\d+),(\d+)\]/#), let start = Int(head.output.1) else { continue }
            let words = line.matches(of: #/<(\d+),(\d+),\d+>(.*?)(?=<\d+,\d+,\d+>|$)/#)
            guard !words.isEmpty else { continue }
            let plain = words.map { String($0.output.3) }.joined()
            guard !plain.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let timestamp = String(format: "[%02d:%02d.%03d]", start / 60000, start / 1000 % 60, start % 1000)
            let lineIndex = lrc.count
            if lineIndex < translations.count,
               let translation = translations[lineIndex], !translation.isEmpty, translation != "//" {
                translatedLRC.append(timestamp + translation)
            }
            lrc.append(timestamp + plain)
            let timed = words.compactMap { word -> String? in
                guard let offset = Int(word.output.1), offset <= Int.max - start else { return nil }
                return "(\(start + offset),\(word.output.2),0)\(word.output.3)"
            }
            guard timed.count == words.count else { continue }
            yrc.append("[\(start),\(head.output.2)]\(timed.joined())")
        }
        guard !lrc.isEmpty else { return nil }
        return makeResponse(lrc: lrc.joined(separator: "\n"),
                            tlyric: translatedLRC.isEmpty ? nil : translatedLRC.joined(separator: "\n"),
                            yrc: yrc.isEmpty ? nil : yrc.joined(separator: "\n"))
    }

    private static func krcTranslations(_ text: String) -> [String?] {
        guard let tag = text.range(of: "[language:"),
              let end = text[tag.upperBound...].firstIndex(of: "]"),
              let data = Data(base64Encoded: String(text[tag.upperBound..<end])),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]],
              // Type 0 contains pronunciation; type 1 contains translations.
              let translation = content.first(where: { ($0["type"] as? Int) == 1 }),
              let rows = translation["lyricContent"] as? [Any] else { return [] }
        return rows.map { row in
            ((row as? [Any])?.first as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// QQ QRC plaintext (already decrypted and entity-decoded) → unified
    /// response: QRC word layout normalized to YRC, plus an LRC generated
    /// from the same lines so duet/secondary alignment has a line source.
    static func qrcResponse(_ plaintext: String) -> LyricResponse? {
        let lines = plaintext.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if lines.count <= 10,
           lines.contains(where: { $0.contains("没有填词的纯音乐") || $0.contains("纯音乐，请欣赏") }) {
            return makeResponse(lrc: "[00:00.00]纯音乐，请欣赏", pureMusic: true)
        }
        let yrc = QRCLyricNormalizer.normalize(plaintext)
        guard !yrc.isEmpty else { return nil }
        let parsedLines = LyricsParser.parseYRC(yrc)
        guard parsedLines.contains(where: { $0.words?.isEmpty == false }) else { return nil }
        return makeResponse(lrc: generatedLRC(from: parsedLines), yrc: yrc)
    }

    static func generatedLRC(from lines: [LyricLine]) -> String {
        lines.map { line in
            let milliseconds = Int((line.time * 1000).rounded())
            return String(format: "[%02d:%02d.%03d]%@",
                          milliseconds / 60000, milliseconds / 1000 % 60,
                          milliseconds % 1000, line.text)
        }.joined(separator: "\n")
    }

    static func generatedLRC(fromYRC yrc: String) -> String? {
        let lines = LyricsParser.parseYRC(yrc)
        return lines.isEmpty ? nil : generatedLRC(from: lines)
    }

    // MARK: - Plain-text and subtitle-cue degradation

    /// Untimestamped lyric bodies (some LX scripts) still render as static
    /// lines at synthetic 10 ms steps, matching Echo's previous behavior.
    /// JSON credit lines and LRC metadata are dropped, not displayed.
    static func plainTextLyrics(_ body: String) -> ParsedLyrics {
        let texts = normalizedBody(body).components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("{") }
            .filter { !($0.hasPrefix("[") && $0.contains("]")) }
        var result = ParsedLyrics()
        result.timeline = texts.enumerated().map { index, text in
            TimedLyricLine(id: "plain:\(index)", time: Double(index) * 0.01,
                           timingKind: .lineSynchronized, text: text)
        }
        result.lines = texts.enumerated().map { index, text in
            LyricLine(id: index, time: Double(index) * 0.01, text: text)
        }
        return result
    }

    /// Bilibili subtitle cues become line-synchronized lyrics directly;
    /// cue starts are authoritative, durations run to the next cue.
    static func parsedLyrics(fromCues cues: [(start: TimeInterval, text: String)]) -> ParsedLyrics {
        var seen = Set<String>()
        let cleaned = cues
            .map { (start: max($0.start, 0), text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { $0.start.isFinite && !$0.text.isEmpty }
            .sorted { $0.start < $1.start }
            .filter { seen.insert("\($0.start)|\($0.text)").inserted }
        var result = ParsedLyrics()
        result.timeline = cleaned.enumerated().map { index, cue in
            let duration = index + 1 < cleaned.count
                ? max(cleaned[index + 1].start - cue.start, 0.1)
                : nil
            return TimedLyricLine(id: "bili:\(index)", time: cue.start, duration: duration,
                                  timingKind: .lineSynchronized, text: cue.text)
        }
        result.lines = cleaned.enumerated().map { index, cue in
            LyricLine(id: index, time: cue.start, text: cue.text)
        }
        return result
    }
}

extension LyricsParser {
    /// Parses the common LX lyric payload (catalogue adapters and user
    /// source scripts) by translating it into a `LyricResponse` for the
    /// Coda kernel: verbatim payloads are classified (YRC/QRC/LX/KRC) and
    /// converted to YRC, the main body stays LRC, and translation/romaji
    /// ride along for the kernel's secondary alignment.
    static func parseLX(lyric: String, tlyric: String? = nil,
                        rlyric: String? = nil, lxlyric: String? = nil,
                        yrc: String? = nil, track: Track? = nil) -> ParsedLyrics {
        let mainLyric = LyricsSupplyAdapter.normalizedBody(lyric)
        let candidates: [(body: String?, isMainLyric: Bool)] = [
            (yrc, false), (lxlyric, false), (mainLyric, true),
        ]
        var verbatimYRC: String?
        var verbatimFromMainLyric = false
        for candidate in candidates {
            guard let body = candidate.body.map(LyricsSupplyAdapter.normalizedBody),
                  !body.isEmpty else { continue }
            switch LyricsSupplyAdapter.classifyVerbatim(body) {
            case .krc:
                if let response = LyricsSupplyAdapter.krcResponse(body) {
                    // KRC carries its own translation; an explicit LX
                    // translation/romaji still wins when present.
                    var merged = response
                    if let tlyric, !tlyric.isEmpty {
                        merged = LyricsSupplyAdapter.makeResponse(
                            lrc: merged.lrc?.lyric, tlyric: tlyric,
                            romalrc: rlyric, yrc: merged.yrc?.lyric,
                            pureMusic: merged.pureMusic)
                    } else if let rlyric, !rlyric.isEmpty {
                        merged = LyricsSupplyAdapter.makeResponse(
                            lrc: merged.lrc?.lyric, tlyric: merged.tlyric?.lyric,
                            romalrc: rlyric, yrc: merged.yrc?.lyric,
                            pureMusic: merged.pureMusic)
                    }
                    return parse(merged, track: track)
                }
            case .yrc:
                verbatimYRC = body
                verbatimFromMainLyric = candidate.isMainLyric
            case .qrc:
                verbatimYRC = QRCLyricNormalizer.normalize(body)
                verbatimFromMainLyric = candidate.isMainLyric
            case .lxVerbatim:
                verbatimYRC = LyricsSupplyAdapter.convertLXVerbatimToYRC(body)
                verbatimFromMainLyric = candidate.isMainLyric
            case .none:
                continue
            }
            if verbatimYRC != nil { break }
        }

        let timedMain = TimedLyricParser.parseLRC(shiftingLRCOffset(mainLyric))
            .filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        var lrc = mainLyric
        if verbatimFromMainLyric || timedMain.isEmpty {
            if let verbatimYRC, let generated = LyricsSupplyAdapter.generatedLRC(fromYRC: verbatimYRC) {
                lrc = generated
            } else if timedMain.isEmpty {
                return LyricsSupplyAdapter.plainTextLyrics(mainLyric)
            }
        }
        let response = LyricsSupplyAdapter.makeResponse(
            lrc: lrc, tlyric: tlyric, romalrc: rlyric, yrc: verbatimYRC)
        return parse(response, track: track)
    }

    /// Cross-platform verbatim alignment, kept from Echo's previous parser
    /// (the Coda kernel has no equivalent): when a verbatim payload comes
    /// from another catalogue whose cut starts at a different offset, shift
    /// the whole timeline by the median delta of uniquely matching lines.
    /// Requires at least three anchors agreeing within 0.35 s.
    static func alignVerbatim(_ candidate: ParsedLyrics, to reference: ParsedLyrics) -> ParsedLyrics? {
        func key(_ text: String) -> String {
            String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        }
        let referenceGroups = Dictionary(grouping: reference.lines, by: { key($0.text) })
        let candidateGroups = Dictionary(grouping: candidate.lines, by: { key($0.text) })
        let shifts = candidate.lines.compactMap { line -> TimeInterval? in
            let text = key(line.text)
            guard text.count >= 4, candidateGroups[text]?.count == 1,
                  let matches = referenceGroups[text], matches.count == 1 else { return nil }
            return matches[0].time - line.time
        }.sorted()
        guard shifts.count >= 3 else { return nil }
        let shift = shifts[shifts.count / 2]
        guard shifts.allSatisfy({ abs($0 - shift) <= 0.35 }) else { return nil }
        var aligned = candidate
        aligned.lines = candidate.lines.map { line in
            LyricLine(id: line.id, time: line.time + shift, text: line.text,
                      translation: line.translation, romaji: line.romaji,
                      furigana: line.furigana,
                      words: line.words?.map {
                          LyricWord(text: $0.text, start: $0.start + shift, duration: $0.duration)
                      })
        }
        aligned.timeline = candidate.synchronizedLines.enumerated().map { index, line in
            func shifted(_ syllables: [LyricSyllable]) -> [LyricSyllable] {
                syllables.map {
                    LyricSyllable(text: $0.text, startTime: $0.startTime + shift,
                                  endTime: $0.endTime + shift)
                }
            }
            let background = line.backgroundVocal.map { vocal in
                LyricBackgroundVocal(time: vocal.time + shift, duration: vocal.duration,
                                     text: vocal.text, syllables: shifted(vocal.syllables),
                                     translation: vocal.translation, position: vocal.position)
            }
            return TimedLyricLine(id: "aligned:\(index)", time: line.time + shift,
                                  duration: line.duration, timingKind: line.timingKind,
                                  text: line.text, syllables: shifted(line.syllables),
                                  romanization: line.romanization,
                                  romanizationSyllables: shifted(line.romanizationSyllables),
                                  translation: line.translation, agent: line.agent,
                                  backgroundVocal: background)
        }
        return aligned
    }
}

extension ParsedLyrics {
    /// Writes a translation into both the view lines and the kernel
    /// timeline so the two never disagree (used by translation enrichment).
    mutating func setTranslation(_ value: String?, at index: Int) {
        guard lines.indices.contains(index) else { return }
        lines[index].translation = value
        if var timeline, timeline.indices.contains(index) {
            timeline[index] = timeline[index].attachingTranslation(value)
            self.timeline = timeline
        }
    }
}
