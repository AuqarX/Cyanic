import Foundation

/// Kugou lyric payload (build131): KRC word timings
/// converted to YRC text, plus the plain line LRC.
nonisolated struct KugouLyricPayload: Sendable {
    let wordLyric: String?
    let lineLyric: String?
}

nonisolated struct LyricSourceCollection: Sendable {
    var amllTTML: String?
    /// AMLL raw-fallback word timings as YRC text (build131).
    var amllYRC: String?
    var netease: NeteaseLyricPayload?
    var qqMusic: QQLyricPayload?
    /// Built-in aggregate sources (build131).
    var kugou: KugouLyricPayload?
    var kuwoLine: String?
    var lrclibSynced: String?
    /// YouTube Music plain-text lyrics (build131): no
    /// timestamps exist upstream, so this only ever
    /// resolves as the unsynchronized fallback tier.
    var ytmPlainText: String?
    /// Pure-music verdict gate (build130): the service sets
    /// this only after every attempted source has settled
    /// without lyrics and none of them hard-failed (network /
    /// decode). Early or partial resolutions keep it false so
    /// a transient source failure can never surface as
    /// 「纯音乐，请欣赏」.
    var pureMusicVerdictAllowed = false
}

nonisolated enum LyricSourceMerger {
    static func resolve(
        _ sources: LyricSourceCollection,
        preference: LyricSourcePreference = .automatic
    ) -> ResolvedLyrics? {
        switch preference {
        case .custom:
            return nil
        case .automatic:
            return resolveAutomatic(sources)
        case .amll:
            return resolveAMLL(sources) ?? resolvePureMusic(sources)
        case .netease:
            return resolveNetease(sources, requiresTranslationForYRC: false)
                ?? resolvePureMusic(sources)
        case .qqMusic:
            return resolveQQMusic(sources) ?? resolvePureMusic(sources)
        }
    }

    private static func resolveAutomatic(
        _ sources: LyricSourceCollection
    ) -> ResolvedLyrics? {
        if let resolved = resolveAMLL(sources) {
            return resolved
        }

        if let netease = sources.netease,
           let yrc = normalized(netease.yrc),
           normalized(netease.translatedYRC) != nil
            || normalized(netease.translatedLRC) != nil {
            let lines = LyricParser.parse(
                yrc: yrc,
                lrc: netease.lrc ?? "",
                translatedYRC: netease.translatedYRC ?? "",
                translatedLRC: netease.translatedLRC ?? "",
                romanizedYRC: netease.romanizedYRC ?? "",
                romanizedLRC: netease.romanizedLRC ?? ""
            )
            if hasSubstantiveLines(lines) {
                return ResolvedLyrics(
                    source: .netease,
                    quality: .neteaseVerbatim,
                    lines: lines,
                    isPureMusic: netease.isPureMusic
                )
            }
        }

        if let resolved = resolveQQMusicVerbatim(sources) {
            return resolved
        }

        // YRC without any translation track: the verbatim
        // branch above requires a translation so QQ verbatim
        // can win first, but a YRC-only NetEase payload must
        // still surface (word timings beat line timings)
        // before line-synced fallbacks and any pure-music
        // verdict (build130: lrc empty + yrc present was
        // judged empty).
        if let resolved = resolveNeteaseYRCUntranslated(sources) {
            return resolved
        }

        if let resolved = resolveKugouVerbatim(sources) {
            return resolved
        }

        if let netease = sources.netease,
           let lrc = normalized(netease.lrc) {
            let lines = LyricParser.parse(
                yrc: "",
                lrc: lrc,
                translatedLRC: netease.translatedLRC ?? "",
                romanizedLRC: netease.romanizedLRC ?? ""
            )
            if hasSubstantiveLines(lines) {
                return ResolvedLyrics(
                    source: .netease,
                    quality: .neteaseLineSynchronized,
                    lines: lines,
                    isPureMusic: netease.isPureMusic
                )
            }
        }

        if let resolved = resolveQQMusicLineSynchronized(sources) {
            return resolved
        }

        if let resolved = resolveKugouLine(sources) {
            return resolved
        }

        if let resolved = resolveKuwoLine(sources) {
            return resolved
        }

        if let resolved = resolveLRCLIB(sources) {
            return resolved
        }

        if let resolved = resolveYTMPlainText(sources) {
            return resolved
        }

        return resolvePureMusic(sources)
    }

    /// YTM plain text (build131): real lyrics without
    /// timings. Surfaced through ResolvedLyrics.plainText
    /// (the panels render it unsynchronized); never
    /// fabricated into timed lines.
    private static func resolveYTMPlainText(
        _ sources: LyricSourceCollection
    ) -> ResolvedLyrics? {
        guard let text = normalized(sources.ytmPlainText) else { return nil }
        return ResolvedLyrics(
            source: .ytm,
            quality: .fallback,
            lines: [],
            isPureMusic: false,
            plainText: text
        )
    }

    private static func resolveAMLL(
        _ sources: LyricSourceCollection
    ) -> ResolvedLyrics? {
        if let ttml = normalized(sources.amllTTML) {
            let lines = TTMLLyricParser.parse(ttml)
            if hasSubstantiveLines(lines) {
                return ResolvedLyrics(
                    source: .amll,
                    quality: .amllTTML,
                    lines: lines,
                    isPureMusic: sources.netease?.isPureMusic == true
                )
            }
        }
        // Raw-fallback word timings (repository .lys
        // converted to YRC): same word-timed tier, verified
        // to carry syllables before it may claim verbatim.
        guard let yrc = normalized(sources.amllYRC) else { return nil }
        let lines = LyricParser.parse(yrc: yrc, lrc: "")
        guard hasSubstantiveLines(lines), hasVerbatimSyllables(lines) else { return nil }
        return ResolvedLyrics(
            source: .amll,
            quality: .amllTTML,
            lines: lines,
            isPureMusic: sources.netease?.isPureMusic == true
        )
    }

    /// Kugou KRC word timings (build131). The payload only
    /// counts as verbatim when the parsed lines really
    /// carry syllable timings — a line-shaped KRC must not
    /// outrank genuine word-timed sources.
    private static func resolveKugouVerbatim(
        _ sources: LyricSourceCollection
    ) -> ResolvedLyrics? {
        guard let word = normalized(sources.kugou?.wordLyric) else { return nil }
        let lines = LyricParser.parse(
            yrc: word,
            lrc: sources.kugou?.lineLyric ?? ""
        )
        guard hasSubstantiveLines(lines), hasVerbatimSyllables(lines) else { return nil }
        return ResolvedLyrics(
            source: .kugou,
            quality: .kugouVerbatim,
            lines: lines,
            isPureMusic: sources.netease?.isPureMusic == true
        )
    }

    private static func resolveKugouLine(
        _ sources: LyricSourceCollection
    ) -> ResolvedLyrics? {
        guard let lrc = normalized(sources.kugou?.lineLyric) else { return nil }
        let lines = LyricParser.parse(yrc: "", lrc: lrc)
        guard hasSubstantiveLines(lines) else { return nil }
        return ResolvedLyrics(
            source: .kugou,
            quality: .kuwoLineSynchronized,
            lines: lines,
            isPureMusic: sources.netease?.isPureMusic == true
        )
    }

    private static func resolveKuwoLine(
        _ sources: LyricSourceCollection
    ) -> ResolvedLyrics? {
        guard let lrc = normalized(sources.kuwoLine) else { return nil }
        let lines = LyricParser.parse(yrc: "", lrc: lrc)
        guard hasSubstantiveLines(lines) else { return nil }
        return ResolvedLyrics(
            source: .kuwo,
            quality: .kuwoLineSynchronized,
            lines: lines,
            isPureMusic: sources.netease?.isPureMusic == true
        )
    }

    private static func resolveLRCLIB(
        _ sources: LyricSourceCollection
    ) -> ResolvedLyrics? {
        guard let lrc = normalized(sources.lrclibSynced) else { return nil }
        let lines = LyricParser.parse(yrc: "", lrc: lrc)
        guard hasSubstantiveLines(lines) else { return nil }
        return ResolvedLyrics(
            source: .lrclib,
            quality: .lrclibLineSynchronized,
            lines: lines,
            isPureMusic: sources.netease?.isPureMusic == true
        )
    }

    /// True word-timing evidence: at least one substantive
    /// line carries syllable timings (build131真逐字判定;
    /// placeholder/credit lines never count).
    private static func hasVerbatimSyllables(_ lines: [LyricLine]) -> Bool {
        lines.contains { line in
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !isPlaceholderLine(text), !isCreditLine(text) else {
                return false
            }
            return !line.syllables.isEmpty
        }
    }

    private static func resolveNetease(
        _ sources: LyricSourceCollection,
        requiresTranslationForYRC: Bool
    ) -> ResolvedLyrics? {
        guard let netease = sources.netease else { return nil }

        if let yrc = normalized(netease.yrc),
           !requiresTranslationForYRC
            || normalized(netease.translatedYRC) != nil
            || normalized(netease.translatedLRC) != nil {
            let lines = LyricParser.parse(
                yrc: yrc,
                lrc: netease.lrc ?? "",
                translatedYRC: netease.translatedYRC ?? "",
                translatedLRC: netease.translatedLRC ?? "",
                romanizedYRC: netease.romanizedYRC ?? "",
                romanizedLRC: netease.romanizedLRC ?? ""
            )
            if hasSubstantiveLines(lines) {
                return ResolvedLyrics(
                    source: .netease,
                    quality: .neteaseVerbatim,
                    lines: lines,
                    isPureMusic: netease.isPureMusic
                )
            }
        }

        if let lrc = normalized(netease.lrc) {
            let lines = LyricParser.parse(
                yrc: "",
                lrc: lrc,
                translatedLRC: netease.translatedLRC ?? "",
                romanizedLRC: netease.romanizedLRC ?? ""
            )
            if hasSubstantiveLines(lines) {
                return ResolvedLyrics(
                    source: .netease,
                    quality: .neteaseLineSynchronized,
                    lines: lines,
                    isPureMusic: netease.isPureMusic
                )
            }
        }
        return nil
    }

    private static func resolveQQMusic(
        _ sources: LyricSourceCollection
    ) -> ResolvedLyrics? {
        resolveQQMusicVerbatim(sources)
            ?? resolveQQMusicLineSynchronized(sources)
    }

    private static func resolveQQMusicVerbatim(
        _ sources: LyricSourceCollection
    ) -> ResolvedLyrics? {
        guard let qqMusic = sources.qqMusic,
              let qrc = normalized(qqMusic.verbatim) else {
            return nil
        }
        let normalizedQRC = QRCLyricNormalizer.normalize(qrc)
        let normalizedRomanization = qqMusic.romanization.map(
            QRCLyricNormalizer.normalize
        ) ?? ""
        let lines = LyricParser.parse(
            yrc: normalizedQRC,
            lrc: qqMusic.lineSynchronized ?? "",
            translatedLRC: qqMusic.translation ?? "",
            romanizedYRC: normalizedRomanization,
            romanizedLRC: qqMusic.romanization ?? "",
            duetLRC: sources.netease?.lrc
        )
        guard hasSubstantiveLines(lines) else { return nil }
        return ResolvedLyrics(
            source: .qqMusic,
            quality: .qqMusicVerbatim,
            lines: lines,
            isPureMusic: sources.netease?.isPureMusic == true
        )
    }

    private static func resolveQQMusicLineSynchronized(
        _ sources: LyricSourceCollection
    ) -> ResolvedLyrics? {
        guard let qqMusic = sources.qqMusic,
              let lrc = normalized(qqMusic.lineSynchronized) else {
            return nil
        }
        let lines = LyricParser.parse(
            yrc: "",
            lrc: lrc,
            translatedLRC: qqMusic.translation ?? "",
            romanizedLRC: qqMusic.romanization ?? "",
            duetLRC: sources.netease?.lrc
        )
        guard hasSubstantiveLines(lines) else { return nil }
        return ResolvedLyrics(
            source: .qqMusic,
            quality: .qqMusicLineSynchronized,
            lines: lines,
            isPureMusic: sources.netease?.isPureMusic == true
        )
    }

    private static func resolveNeteaseYRCUntranslated(
        _ sources: LyricSourceCollection
    ) -> ResolvedLyrics? {
        guard let netease = sources.netease,
              let yrc = normalized(netease.yrc) else {
            return nil
        }
        let lines = LyricParser.parse(
            yrc: yrc,
            lrc: netease.lrc ?? "",
            translatedYRC: netease.translatedYRC ?? "",
            translatedLRC: netease.translatedLRC ?? "",
            romanizedYRC: netease.romanizedYRC ?? "",
            romanizedLRC: netease.romanizedLRC ?? ""
        )
        guard hasSubstantiveLines(lines) else { return nil }
        return ResolvedLyrics(
            source: .netease,
            quality: .neteaseVerbatim,
            lines: lines,
            isPureMusic: netease.isPureMusic
        )
    }

    /// A parsed line set counts as real lyrics only when at
    /// least one line carries actual lyric text. NetEase
    /// instrumental payloads ship an LRC whose only timed line
    /// is the 「纯音乐，请欣赏」 placeholder (plus credit
    /// lines); treating that as lyrics let a placeholder
    /// outrank real QQ line-synced lyrics (build130
    /// regression: 周杰伦《发如雪》).
    private static func hasSubstantiveLines(_ lines: [LyricLine]) -> Bool {
        lines.contains { line in
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !isPlaceholderLine(text) else { return false }
            return !isCreditLine(text)
        }
    }

    /// Official instrumental placeholder lines shipped inside
    /// lyric payloads (NetEase: 「纯音乐，请欣赏」; QQ:
    /// 「此歌曲为没有填词的纯音乐，请您欣赏」). They are
    /// verdict markers, not lyrics.
    private static func isPlaceholderLine(_ text: String) -> Bool {
        text == "纯音乐，请欣赏"
            || text.hasPrefix("此歌曲为没有填词的纯音乐")
            || text == "此歌曲为没有填词的纯音乐，请您欣赏"
    }

    private static func isCreditLine(_ text: String) -> Bool {
        let prefixes = [
            "作词", "作曲", "编曲", "制作人", "监制", "混音", "母带",
            "录音", "和声", "吉他", "贝斯", "鼓", "键盘", "弦乐",
            "词：", "曲：", "词:", "曲:",
        ]
        return prefixes.contains { text.hasPrefix($0) }
    }

    /// Pure-music evidence (build130): NetEase's official
    /// instrumental flag, or a QQ payload whose every line is
    /// the official QQ instrumental placeholder (QQ-only
    /// recordings NetEase does not carry or never flagged).
    /// The service-side gate still requires that no attempted
    /// source hard-failed.
    static func hasPureMusicEvidence(
        _ sources: LyricSourceCollection
    ) -> Bool {
        if sources.netease?.isPureMusic == true { return true }
        guard let qqMusic = sources.qqMusic else { return false }
        var lines: [LyricLine] = []
        if let qrc = normalized(qqMusic.verbatim) {
            lines += LyricParser.parseYRC(QRCLyricNormalizer.normalize(qrc))
        }
        if let lrc = normalized(qqMusic.lineSynchronized) {
            lines += LyricParser.parseLRC(lrc)
        }
        guard !lines.isEmpty else { return false }
        var sawPlaceholder = false
        for line in lines {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if isPlaceholderLine(text) {
                sawPlaceholder = true
            } else if !text.isEmpty, !isCreditLine(text) {
                return false
            }
        }
        return sawPlaceholder
    }

    private static func resolvePureMusic(
        _ sources: LyricSourceCollection
    ) -> ResolvedLyrics? {
        guard sources.pureMusicVerdictAllowed,
              hasPureMusicEvidence(sources) else { return nil }
        return ResolvedLyrics(
            source: .netease,
            quality: .fallback,
            lines: [
                LyricLine(
                    time: 0,
                    text: L10n.string("ui.lyrics.instrumental")
                )
            ],
            isPureMusic: true
        )
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }
}
