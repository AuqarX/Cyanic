import Foundation

/// One ranked candidate with the evidence behind its
/// placement, for diagnostics and monotonic publishing.
nonisolated struct CyanicRankedCandidate: Sendable {
    let candidate: CyanicLyricCandidate
    /// 0 = true word-timed, 1 = partial word-timed,
    /// 2 = line-timed (or word coverage too low to trust).
    var tier: Int
    /// Word-timing coverage in 0...1: the lower of the
    /// syllable-line ratio and the syllable-character
    /// ratio over substantive lines.
    let coverage: Double
    let score: Double
    let substantiveLineCount: Int
    var note: String
}

/// Cyanic lyric ranking (fix175). Candidates are tiered
/// by measured word-timing coverage — a source that
/// claims verbatim timings but covers few lines or few
/// characters is demoted instead of trusted — then
/// scored inside the tier by version match, source
/// quality, completeness, and attached translation /
/// romanization layers. Any tier 0/1 candidate beats
/// every tier 2 candidate. The winner's missing
/// translation and romanization lines are completed from
/// the NetEase candidate by nearest timestamp.
nonisolated enum CyanicLyricsRanking {

    // MARK: - Ranking

    static func rank(
        candidates: [CyanicLyricCandidate],
        song: LyricsSongMetadata
    ) -> (winner: ResolvedLyrics?, ranked: [CyanicRankedCandidate]) {
        var ranked: [CyanicRankedCandidate] = []
        for candidate in candidates {
            let substantive = candidate.lines.filter { isSubstantiveLine($0.text) }
            guard !substantive.isEmpty else { continue }
            let coverage = wordCoverage(substantiveLines: substantive)
            let health = wordTimingHealth(substantiveLines: substantive)
            let rawTier = tier(forCoverage: coverage)
            let tier = (rawTier < 2 && health < 0.35) ? 2 : rawTier
            let score = score(
                candidate: candidate,
                substantiveLines: substantive,
                song: song
            )
            var noteParts = [
                "tier\(tier)",
                "逐字覆盖 \(formatRatio(coverage))",
                "匹配 \(formatRatio(candidate.matchScore))",
                "实质行 \(substantive.count)",
            ]
            if rawTier < 2 && tier == 2 {
                noteParts.append("逐字时间轴异常降档")
            } else if tier == 2 && substantive.contains(where: { !$0.syllables.isEmpty }) {
                noteParts.append("逐字覆盖过低降档")
            }
            ranked.append(CyanicRankedCandidate(
                candidate: candidate,
                tier: tier,
                coverage: coverage,
                score: score,
                substantiveLineCount: substantive.count,
                note: noteParts.joined(separator: " · ")
            ))
        }
        let sortRanked = { (list: inout [CyanicRankedCandidate]) in
            list.sort { lhs, rhs in
                if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.candidate.source.rawValue < rhs.candidate.source.rawValue
            }
        }
        sortRanked(&ranked)
        // Cross-source validation: a tier0 winner whose
        // timeline systematically disagrees (>1.5s median)
        // with two other sources that agree with each other
        // is likely a wrong-version match; demote one tier
        // and re-pick instead of trusting its coverage.
        if let top = ranked.first, top.tier == 0, ranked.count >= 3 {
            let offsets = ranked.dropFirst().compactMap {
                medianLineOffset(from: top.candidate, to: $0.candidate)
            }
            let dissenting = offsets.filter { abs($0) > 1.5 }
            if dissenting.count >= 2,
               let low = dissenting.min(), let high = dissenting.max(),
               high - low <= 0.5 {
                ranked[0].tier = 1
                ranked[0].note += " · 交叉验证偏差降档"
                sortRanked(&ranked)
            }
        }
        guard let best = ranked.first else {
            return (winner: nil, ranked: ranked)
        }
        let donor = candidates.first { $0.source == .netease }
        var completedLines = completeLayers(
            winner: best.candidate,
            neteaseDonor: donor
        )
        // Whole-timeline offset correction: when at least
        // two other sources agree the winner runs early or
        // late by a consistent median amount, shift the
        // winner onto the consensus timeline (capped at
        // ±1s so a bad estimate can never wreck a good
        // timeline). Sources disagreeing with each other
        // (spread > 0.3s) leave the winner untouched.
        let consensusOffsets = ranked.dropFirst().compactMap {
            medianLineOffset(from: best.candidate, to: $0.candidate)
        }.filter { abs($0) <= 1.0 }
        if consensusOffsets.count >= 2,
           let low = consensusOffsets.min(),
           let high = consensusOffsets.max(),
           high - low <= 0.3 {
            let shift = median(consensusOffsets)
            if abs(shift) >= 0.08 {
                completedLines = completedLines.map {
                    shiftedLine($0, by: shift)
                }
            }
        }
        let winner = ResolvedLyrics(
            source: best.candidate.source,
            quality: quality(source: best.candidate.source, tier: best.tier),
            lines: completedLines,
            isPureMusic: false
        )
        return (winner: winner, ranked: ranked)
    }

    /// Word-timing coverage: the lower of (substantive
    /// lines carrying syllables / substantive lines) and
    /// (characters covered by syllable timings /
    /// substantive characters), so a payload with one
    /// timed word per line cannot pose as verbatim.
    static func wordCoverage(substantiveLines: [LyricLine]) -> Double {
        guard !substantiveLines.isEmpty else { return 0 }
        let timedLines = substantiveLines.filter { !$0.syllables.isEmpty }.count
        let lineRatio = Double(timedLines) / Double(substantiveLines.count)
        var coveredCharacters = 0
        var totalCharacters = 0
        for line in substantiveLines {
            let lineCharacters = line.text.filter { !$0.isWhitespace }.count
            totalCharacters += lineCharacters
            let syllableCharacters = line.syllables.reduce(0) { partial, syllable in
                partial + syllable.text.filter { !$0.isWhitespace }.count
            }
            coveredCharacters += min(syllableCharacters, lineCharacters)
        }
        let characterRatio = totalCharacters > 0
            ? Double(coveredCharacters) / Double(totalCharacters) : 0
        return min(lineRatio, characterRatio)
    }

    static func tier(forCoverage coverage: Double) -> Int {
        if coverage >= 0.85 { return 0 }
        if coverage >= 0.35 { return 1 }
        return 2
    }

    /// Fraction of syllables whose timing looks genuinely word-by-word
    /// (positive duration and advancing start times across the line),
    /// catching fake verbatim payloads where every syllable shares 0ms
    /// duration or collapses onto one timestamp.
    static func wordTimingHealth(substantiveLines: [LyricLine]) -> Double {
        var totalSyllables = 0
        var healthySyllables = 0
        for line in substantiveLines where !line.syllables.isEmpty {
            var lastTime: TimeInterval = -1
            for syllable in line.syllables {
                totalSyllables += 1
                let duration = syllable.endTime - syllable.startTime
                let hasPositiveDuration = duration > 0.015
                let advances = syllable.startTime > lastTime + 0.005 || lastTime < 0
                if hasPositiveDuration && advances {
                    healthySyllables += 1
                }
                lastTime = max(lastTime, syllable.startTime)
            }
        }
        guard totalSyllables > 0 else { return 0 }
        return Double(healthySyllables) / Double(totalSyllables)
    }

    private static func score(
        candidate: CyanicLyricCandidate,
        substantiveLines: [LyricLine],
        song: LyricsSongMetadata
    ) -> Double {
        var total = candidate.matchScore * 40
        total += sourceQualityPoints(candidate.source)
        total += Double(min(substantiveLines.count, 60)) / 60 * 10
        if song.durationSeconds > 0, let last = substantiveLines.last {
            let endTime = last.time + (last.duration ?? 0)
            let ratio = min(max(endTime / Double(song.durationSeconds), 0), 1)
            total += ratio * 10
        } else {
            total += 5
        }
        let translated = substantiveLines.filter { $0.hasTranslation }.count
        if Double(translated) / Double(substantiveLines.count) > 0.3 {
            total += 3
        }
        if substantiveLines.contains(where: { $0.hasRomanization }) {
            total += 1
        }
        // First-line sanity: a first substantive line past
        // 60s (or before zero) usually means a different
        // intro/edit than the playing track.
        if let first = substantiveLines.first,
           first.time > 60 || first.time < 0 {
            total -= 8
        }
        // Granularity penalty: coarse word chunks (many
        // characters per syllable) highlight in jumps
        // compared with true per-character timing.
        var syllableCount = 0
        var syllableCharacters = 0
        for line in substantiveLines {
            syllableCount += line.syllables.count
            syllableCharacters += line.syllables.reduce(0) { partial, syllable in
                partial + syllable.text.filter { !$0.isWhitespace }.count
            }
        }
        if syllableCount > 0 {
            let average = Double(syllableCharacters) / Double(syllableCount)
            if average > 2.5 {
                total -= min((average - 2.5) * 2, 4)
            }
        }
        return total
    }

    private static func sourceQualityPoints(_ source: LyricSource) -> Double {
        switch source {
        case .amll: return 10
        case .netease: return 9
        case .qqMusic: return 8
        case .kugou: return 7
        case .lrclib: return 3
        case .local, .echoPlatform: return 0
        }
    }

    /// Quality mapping by source and tier. AMLL at tier 2
    /// (TTML parsed but word coverage collapsed) maps to
    /// the Kugou line tier: there is no AMLL line quality,
    /// and ranking it with the other aggregate line
    /// sources keeps publish monotonicity honest.
    static func quality(source: LyricSource, tier: Int) -> LyricQuality {
        switch source {
        case .amll:
            return tier < 2 ? .amllTTML : .kugouLineSynchronized
        case .netease:
            return tier < 2 ? .neteaseVerbatim : .neteaseLineSynchronized
        case .qqMusic:
            return tier < 2 ? .qqMusicVerbatim : .qqMusicLineSynchronized
        case .kugou:
            return tier < 2 ? .kugouVerbatim : .kugouLineSynchronized
        case .lrclib:
            return .lrclibLineSynchronized
        case .local:
            return .localSynchronized
        case .echoPlatform:
            return .fallback
        }
    }

    // MARK: - Cross-source timeline comparison

    /// Median per-line time offset from one candidate to
    /// another, pairing substantive lines by normalized
    /// text (occurrence order for repeated lines) so
    /// credit lines, repeats, and traditional/simplified
    /// differences do not break the alignment. Returns
    /// nil when too few lines pair up.
    static func medianLineOffset(
        from winner: CyanicLyricCandidate,
        to other: CyanicLyricCandidate
    ) -> Double? {
        let winnerLines = winner.lines.filter { isSubstantiveLine($0.text) }
        let otherLines = other.lines.filter { isSubstantiveLine($0.text) }
        guard winnerLines.count >= 8, otherLines.count >= 8 else {
            return nil
        }
        var otherTimesByText: [String: [TimeInterval]] = [:]
        for line in otherLines {
            let key = AggregateSearchService.normalized(line.text)
            if !key.isEmpty {
                otherTimesByText[key, default: []].append(line.time)
            }
        }
        var usedCountByText: [String: Int] = [:]
        var offsets: [Double] = []
        for line in winnerLines {
            let key = AggregateSearchService.normalized(line.text)
            guard !key.isEmpty, let times = otherTimesByText[key] else {
                continue
            }
            let index = usedCountByText[key, default: 0]
            guard index < times.count else { continue }
            usedCountByText[key] = index + 1
            let offset = times[index] - line.time
            if abs(offset) <= 2.0 {
                offsets.append(offset)
            }
        }
        guard offsets.count >= 8 else { return nil }
        return median(offsets)
    }

    static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let middle = sorted.count / 2
        if sorted.count % 2 == 1 {
            return sorted[middle]
        }
        return (sorted[middle - 1] + sorted[middle]) / 2
    }

    /// Shifts a line and every timed layer on it by the
    /// consensus offset, clamped at zero.
    private static func shiftedLine(
        _ line: LyricLine,
        by shift: Double
    ) -> LyricLine {
        func shiftedSyllables(_ syllables: [LyricSyllable]) -> [LyricSyllable] {
            syllables.map { syllable in
                LyricSyllable(
                    text: syllable.text,
                    startTime: max(syllable.startTime + shift, 0),
                    endTime: max(syllable.endTime + shift, 0),
                    ruby: syllable.ruby
                )
            }
        }
        return LyricLine(
            id: line.id,
            time: max(line.time + shift, 0),
            duration: line.duration,
            timingKind: line.timingKind,
            text: line.text,
            syllables: shiftedSyllables(line.syllables),
            romanization: line.romanization,
            romanizationSyllables: shiftedSyllables(line.romanizationSyllables),
            translation: line.translation,
            agent: line.agent,
            backgroundVocal: line.backgroundVocal
        )
    }

    // MARK: - Layer completion

    /// Fills the winner's missing translation and
    /// romanization lines from the NetEase candidate by
    /// nearest timestamp within ±1.2s. Only empty slots
    /// are filled; the winner's own layers always win.
    private static func completeLayers(
        winner: CyanicLyricCandidate,
        neteaseDonor: CyanicLyricCandidate?
    ) -> [LyricLine] {
        guard winner.source != .netease, let donor = neteaseDonor else {
            return winner.lines
        }
        let translationDonors = donor.lines.filter { $0.hasTranslation }
        let romanizationDonors = donor.lines.filter { $0.hasRomanization }
        guard !translationDonors.isEmpty || !romanizationDonors.isEmpty else {
            return winner.lines
        }
        var usedTranslationDonors: Set<String> = []
        var usedRomanizationDonors: Set<String> = []
        return winner.lines.map { line in
            var completed = line
            if !completed.hasTranslation,
               let donorLine = nearestLine(
                   to: line.time, in: translationDonors,
                   excluding: usedTranslationDonors
               ),
               let translation = donorLine.translation {
                usedTranslationDonors.insert(donorLine.id)
                completed = completed.attachingTranslation(translation)
            }
            if !completed.hasRomanization,
               let donorLine = nearestLine(
                   to: line.time, in: romanizationDonors,
                   excluding: usedRomanizationDonors
               ),
               let romanization = donorLine.romanization {
                usedRomanizationDonors.insert(donorLine.id)
                completed = completed.attachingRomanization(
                    romanization,
                    romanizationSyllables: shiftedRomanizationSyllables(
                        donorLine: donorLine, winnerLine: line
                    )
                )
            }
            return completed
        }
    }

    /// Donor romanization syllables carry absolute times
    /// from the donor timeline; shift them onto the winner
    /// line by the line-time delta, and only when the
    /// syllable counts are comparable (otherwise the
    /// whole-line romanization text still attaches).
    private static func shiftedRomanizationSyllables(
        donorLine: LyricLine,
        winnerLine: LyricLine
    ) -> [LyricSyllable] {
        let donorSyllables = donorLine.romanizationSyllables
        guard !donorSyllables.isEmpty, !winnerLine.syllables.isEmpty else {
            return []
        }
        let ratio = Double(donorSyllables.count) / Double(winnerLine.syllables.count)
        guard ratio >= 1.0 / 3.0, ratio <= 3.0 else { return [] }
        let delta = winnerLine.time - donorLine.time
        return donorSyllables.map { syllable in
            LyricSyllable(
                text: syllable.text,
                startTime: max(syllable.startTime + delta, 0),
                endTime: max(syllable.endTime + delta, 0),
                ruby: syllable.ruby
            )
        }
    }

    private static func nearestLine(
        to time: TimeInterval,
        in lines: [LyricLine],
        excluding usedIDs: Set<String>
    ) -> LyricLine? {
        var best: LyricLine?
        var bestDelta = Double.greatestFiniteMagnitude
        for line in lines where !usedIDs.contains(line.id) {
            let delta = abs(line.time - time)
            if delta < bestDelta {
                bestDelta = delta
                best = line
            }
        }
        return bestDelta <= 1.2 ? best : nil
    }

    // MARK: - Pure music

    /// Pure-music evidence: NetEase's official
    /// instrumental flag, or a QQ payload whose lines are
    /// all placeholder/credit with at least one
    /// placeholder (QQ-only recordings NetEase never
    /// flagged).
    static func hasPureMusicEvidence(
        neteasePayload: NeteaseLyricPayload?,
        qqLines: [LyricLine]
    ) -> Bool {
        if neteasePayload?.isPureMusic == true { return true }
        guard !qqLines.isEmpty else { return false }
        var sawPlaceholder = false
        for line in qqLines {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if isPlaceholderLine(text) {
                sawPlaceholder = true
            } else if !text.isEmpty && !isCreditLine(text) {
                return false
            }
        }
        return sawPlaceholder
    }

    /// The pure-music verdict. `gateAllowed` must be true
    /// only when every attempted source settled without a
    /// hard failure, so a transient failure can never
    /// surface as 「纯音乐，请欣赏」.
    static func resolvePureMusic(
        gateAllowed: Bool,
        neteasePayload: NeteaseLyricPayload?,
        qqLines: [LyricLine]
    ) -> ResolvedLyrics? {
        guard gateAllowed,
              hasPureMusicEvidence(neteasePayload: neteasePayload, qqLines: qqLines) else {
            return nil
        }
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

    /// True when every non-empty line is a placeholder,
    /// credit, or platform watermark line and at least
    /// one placeholder is present. Used by the store to
    /// keep placeholder payloads out of the repair
    /// pipeline.
    static func isPureMusicPlaceholder(_ lines: [LyricLine]) -> Bool {
        var sawPlaceholder = false
        for line in lines {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if isPlaceholderLine(text) {
                sawPlaceholder = true
            } else if !text.isEmpty && !isCreditLine(text) && !isWatermarkLine(text) {
                return false
            }
        }
        return sawPlaceholder
    }

    // MARK: - Line classification

    static func hasSubstantiveLines(_ lines: [LyricLine]) -> Bool {
        lines.contains { isSubstantiveLine($0.text) }
    }

    static func isSubstantiveLine(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return !isPlaceholderLine(trimmed) && !isCreditLine(trimmed)
    }

    static func isPlaceholderLine(_ text: String) -> Bool {
        text == "纯音乐，请欣赏"
            || text.hasPrefix("此歌曲为没有填词的纯音乐")
    }

    static func isCreditLine(_ text: String) -> Bool {
        let prefixes = [
            "作词", "作曲", "编曲", "制作人", "监制", "混音", "母带",
            "录音", "和声", "吉他", "贝斯", "鼓", "键盘", "弦乐",
            "词：", "曲：", "词:", "曲:",
        ]
        return prefixes.contains { text.hasPrefix($0) }
    }

    static func isWatermarkLine(_ text: String) -> Bool {
        let tokens = ["QQ音乐", "网易云音乐", "酷狗", "©", "@"]
        return tokens.contains { text.contains($0) }
    }

    private static func formatRatio(_ value: Double) -> String {
        String(format: "%.2f", value)
    }
}
