import Foundation

/// Self-contained parser for the NetEase/QQ lyric payloads
/// (fix175): YRC verbatim lines, LRC line-synchronized lines,
/// translation / romanization side tracks and duet speaker
/// recovery. Hand-written scanners only — no regular
/// expressions on the parse path.
nonisolated enum LyricParser {
    static func parse(
        yrc: String,
        lrc: String,
        translatedYRC: String = "",
        translatedLRC: String = "",
        romanizedYRC: String = "",
        romanizedLRC: String = "",
        duetLRC: String? = nil
    ) -> [LyricLine] {
        let verbatimPrimary = parseYRC(yrc)
        var lines = verbatimPrimary.isEmpty ? parseLRC(lrc) : verbatimPrimary
        guard !lines.isEmpty else { return [] }

        lines = attachAnnotation(
            verbatimSource: translatedYRC,
            lineSource: translatedLRC,
            to: lines,
            kind: .translation
        ).lines

        let romanization = attachAnnotation(
            verbatimSource: romanizedYRC,
            lineSource: romanizedLRC,
            to: lines,
            kind: .romanization
        )
        lines = applyRomanizationSyllables(
            romanization.verbatimPairs,
            to: romanization.lines
        )

        return applyDuet(
            source: duetLRC ?? lrc,
            applyOffset: verbatimPrimary.isEmpty,
            to: lines
        )
    }

    static func parseLRC(_ source: String) -> [LyricLine] {
        let entries = lrcEntries(in: source)
        let base = entries.map { entry in
            LyricLine(
                time: entry.time,
                timingKind: .lineSynchronized,
                text: entry.text
            )
        }
        return inferringDurations(
            in: assigningStableIDs(to: base, kind: "lrc")
        )
    }

    static func parseYRC(_ source: String) -> [LyricLine] {
        var collected: [(order: Int, line: LyricLine)] = []
        var order = 0
        for rawLine in source.split(whereSeparator: { $0.isNewline }) {
            let trimmed = String(rawLine)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parsed: LyricLine?
            if trimmed.hasPrefix("{") {
                parsed = parseCreditLine(trimmed)
            } else {
                parsed = parseTimedLine(trimmed)
            }
            if let parsed {
                collected.append((order: order, line: parsed))
                order += 1
            }
        }
        let sorted = collected.sorted { lhs, rhs in
            if lhs.line.time != rhs.line.time {
                return lhs.line.time < rhs.line.time
            }
            return lhs.order < rhs.order
        }.map(\.line)
        return assigningStableIDs(to: sorted, kind: "yrc")
    }

    // MARK: - Stable identifiers and durations

    private static func assigningStableIDs(
        to lines: [LyricLine],
        kind: String
    ) -> [LyricLine] {
        var occurrenceBySignature: [String: Int] = [:]
        return lines.map { line in
            let signature = "\(line.time.bitPattern):\(LyricLine.stableTextHash(line.text))"
            let occurrence = occurrenceBySignature[signature, default: 0]
            occurrenceBySignature[signature] = occurrence + 1
            return LyricLine(
                id: "\(kind):\(signature):\(occurrence)",
                copying: line
            )
        }
    }

    private static func inferringDurations(
        in lines: [LyricLine]
    ) -> [LyricLine] {
        lines.enumerated().map { index, line in
            let duration: TimeInterval
            if index + 1 < lines.count {
                let gap = lines[index + 1].time - line.time
                duration = gap > 0
                    ? gap
                    : LyricVocalDurationEstimator.estimatedDuration(for: line.text)
            } else {
                duration = LyricVocalDurationEstimator.estimatedDuration(for: line.text)
            }
            return LyricLine(
                id: line.id,
                time: line.time,
                duration: duration,
                timingKind: line.timingKind,
                text: line.text,
                syllables: line.syllables,
                romanization: line.romanization,
                romanizationSyllables: line.romanizationSyllables,
                translation: line.translation,
                agent: line.agent,
                backgroundVocal: line.backgroundVocal
            )
        }
    }

    // MARK: - LRC scanning

    private struct LRCEntry {
        let time: TimeInterval
        let text: String
        let order: Int
    }

    /// Timed LRC entries with the file-wide `[offset:]` tag
    /// applied. LRC convention: a positive offset makes
    /// lyrics appear sooner, so the effective time is the
    /// tag time minus the offset. The last offset tag in
    /// file order wins and applies to every entry.
    private static func lrcEntries(
        in source: String,
        applyOffset: Bool = true
    ) -> [LRCEntry] {
        let rawLines = source.split(whereSeparator: { $0.isNewline })
        var offset: TimeInterval = 0
        if applyOffset {
            for rawLine in rawLines {
                if let value = offsetValue(in: Array(rawLine)) {
                    offset = value
                }
            }
        }

        var entries: [LRCEntry] = []
        var order = 0
        for rawLine in rawLines {
            let chars = Array(rawLine)
            let stamps = scanTimestamps(in: chars)
            guard let lastStamp = stamps.last else { continue }
            let text = String(Array(chars[lastStamp.end...]))
                .trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            for stamp in stamps {
                entries.append(
                    LRCEntry(
                        time: max(stamp.time - offset, 0),
                        text: text,
                        order: order
                    )
                )
                order += 1
            }
        }
        return entries.sorted { lhs, rhs in
            if lhs.time != rhs.time {
                return lhs.time < rhs.time
            }
            return lhs.order < rhs.order
        }
    }

    private static func offsetValue(
        in chars: [Character]
    ) -> TimeInterval? {
        var found: TimeInterval?
        var index = 0
        while index < chars.count {
            guard chars[index] == "[" else {
                index += 1
                continue
            }
            var cursor = index + 1
            let keyword = Array("offset")
            var matched = true
            for expected in keyword {
                guard cursor < chars.count,
                      String(chars[cursor]).lowercased() == String(expected) else {
                    matched = false
                    break
                }
                cursor += 1
            }
            guard matched,
                  cursor < chars.count,
                  chars[cursor] == ":" else {
                index += 1
                continue
            }
            cursor += 1
            while cursor < chars.count,
                  chars[cursor] == " " || chars[cursor] == "\t" {
                cursor += 1
            }
            var sign = 1.0
            if cursor < chars.count, chars[cursor] == "+" {
                cursor += 1
            } else if cursor < chars.count, chars[cursor] == "-" {
                sign = -1.0
                cursor += 1
            }
            guard let whole = readInteger(in: chars, from: cursor) else {
                index += 1
                continue
            }
            cursor = whole.next
            var milliseconds = Double(whole.value)
            if cursor < chars.count, chars[cursor] == "." {
                if let fraction = readFraction(in: chars, from: cursor + 1) {
                    milliseconds += fraction.value
                    cursor = fraction.next
                }
            }
            while cursor < chars.count,
                  chars[cursor] == " " || chars[cursor] == "\t" {
                cursor += 1
            }
            guard cursor < chars.count, chars[cursor] == "]" else {
                index += 1
                continue
            }
            found = sign * milliseconds / 1_000
            index = cursor + 1
        }
        return found
    }

    private static func scanTimestamps(
        in chars: [Character]
    ) -> [(time: TimeInterval, end: Int)] {
        var result: [(time: TimeInterval, end: Int)] = []
        var index = 0
        while index < chars.count {
            if chars[index] == "[",
               let stamp = parseTimestampBracket(in: chars, from: index) {
                result.append(stamp)
                index = stamp.end
            } else {
                index += 1
            }
        }
        return result
    }

    /// Parses `[mm:ss]`, `[mm:ss.ff]`, `[mm:ss:ff]` and
    /// `[hh:mm:ss.ff]` starting at `start` (a `[`).
    /// Returns the time and the index just past `]`.
    private static func parseTimestampBracket(
        in chars: [Character],
        from start: Int
    ) -> (time: TimeInterval, end: Int)? {
        guard let first = readInteger(in: chars, from: start + 1) else {
            return nil
        }
        var cursor = first.next
        guard cursor < chars.count, chars[cursor] == ":" else {
            return nil
        }
        guard let second = readInteger(in: chars, from: cursor + 1) else {
            return nil
        }
        cursor = second.next

        if cursor < chars.count, chars[cursor] == "." {
            guard let fraction = readFraction(in: chars, from: cursor + 1) else {
                return nil
            }
            cursor = fraction.next
            guard cursor < chars.count, chars[cursor] == "]" else {
                return nil
            }
            let time = Double(first.value) * 60
                + Double(second.value)
                + fraction.value
            return (time: time, end: cursor + 1)
        }

        if cursor < chars.count, chars[cursor] == ":" {
            guard let third = readInteger(in: chars, from: cursor + 1) else {
                return nil
            }
            cursor = third.next
            if cursor < chars.count, chars[cursor] == "." {
                guard let fraction = readFraction(in: chars, from: cursor + 1) else {
                    return nil
                }
                cursor = fraction.next
                guard cursor < chars.count, chars[cursor] == "]" else {
                    return nil
                }
                let time = Double(first.value) * 3_600
                    + Double(second.value) * 60
                    + Double(third.value)
                    + fraction.value
                return (time: time, end: cursor + 1)
            }
            guard cursor < chars.count, chars[cursor] == "]" else {
                return nil
            }
            let fraction = Double(third.value) / powerOfTen(third.digits)
            let time = Double(first.value) * 60
                + Double(second.value)
                + fraction
            return (time: time, end: cursor + 1)
        }

        guard cursor < chars.count, chars[cursor] == "]" else {
            return nil
        }
        let time = Double(first.value) * 60 + Double(second.value)
        return (time: time, end: cursor + 1)
    }

    private static func readInteger(
        in chars: [Character],
        from start: Int
    ) -> (value: Int, digits: Int, next: Int)? {
        var cursor = start
        var value = 0
        var digits = 0
        while cursor < chars.count,
              let digit = chars[cursor].wholeNumberValue,
              chars[cursor].isASCII {
            value = value * 10 + digit
            digits += 1
            cursor += 1
            if digits > 6 {
                return nil
            }
        }
        guard digits > 0 else { return nil }
        return (value: value, digits: digits, next: cursor)
    }

    private static func readFraction(
        in chars: [Character],
        from start: Int
    ) -> (value: Double, next: Int)? {
        guard let digits = readInteger(in: chars, from: start) else {
            return nil
        }
        let value = Double(digits.value) / powerOfTen(digits.digits)
        return (value: value, next: digits.next)
    }

    private static func powerOfTen(_ exponent: Int) -> Double {
        var result = 1.0
        for _ in 0..<exponent {
            result *= 10
        }
        return result
    }

    // MARK: - YRC scanning

    private static func parseTimedLine(_ line: String) -> LyricLine? {
        let chars = Array(line)
        guard chars.first == "[",
              let close = chars.firstIndex(of: "]") else {
            return nil
        }
        let header = String(Array(chars[1..<close]))
        let fields = header.split(
            separator: ",",
            omittingEmptySubsequences: false
        )
        guard fields.count >= 2,
              let startMS = Int(String(fields[0]).trimmingCharacters(in: .whitespaces)),
              let durationMS = Int(String(fields[1]).trimmingCharacters(in: .whitespaces)) else {
            return nil
        }
        let lineTime = TimeInterval(max(startMS, 0)) / 1_000
        let lineDuration: TimeInterval? = durationMS > 0
            ? TimeInterval(durationMS) / 1_000
            : nil
        let content = Array(chars[(close + 1)...])
        let groups = scanWordGroups(in: content)

        guard !groups.isEmpty else {
            let text = String(content)
                .trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return nil }
            return LyricLine(
                time: lineTime,
                duration: lineDuration,
                text: text
            )
        }

        var syllables: [LyricSyllable] = []
        for (index, group) in groups.enumerated() {
            let textEnd = index + 1 < groups.count
                ? groups[index + 1].openIndex
                : content.count
            guard textEnd >= group.textStart else { continue }
            let text = String(Array(content[group.textStart..<textEnd]))
            guard !text.isEmpty else { continue }
            let start = TimeInterval(group.startMS) / 1_000
            let end = start + TimeInterval(group.durationMS) / 1_000
            syllables.append(
                LyricSyllable(text: text, startTime: start, endTime: end)
            )
        }
        guard !syllables.isEmpty else { return nil }
        return LyricLine(
            time: lineTime,
            duration: lineDuration,
            text: syllables.map(\.text).joined(),
            syllables: syllables
        )
    }

    private struct WordGroup {
        let startMS: Int
        let durationMS: Int
        let openIndex: Int
        let textStart: Int
    }

    /// Finds `(startMS,durationMS,...)` word groups. Word
    /// times are absolute. A parenthesis that does not
    /// parse as a group stays literal lyric text.
    private static func scanWordGroups(
        in content: [Character]
    ) -> [WordGroup] {
        var groups: [WordGroup] = []
        var index = 0
        while index < content.count {
            guard content[index] == "(" else {
                index += 1
                continue
            }
            var close = index + 1
            while close < content.count, content[close] != ")" {
                close += 1
            }
            guard close < content.count else { break }
            let inner = String(Array(content[(index + 1)..<close]))
            let fields = inner.split(
                separator: ",",
                omittingEmptySubsequences: false
            )
            if fields.count >= 2,
               let startMS = Int(String(fields[0]).trimmingCharacters(in: .whitespaces)),
               let durationMS = Int(String(fields[1]).trimmingCharacters(in: .whitespaces)),
               startMS >= 0,
               durationMS >= 0 {
                groups.append(
                    WordGroup(
                        startMS: startMS,
                        durationMS: durationMS,
                        openIndex: index,
                        textStart: close + 1
                    )
                )
                index = close + 1
            } else {
                index += 1
            }
        }
        return groups
    }

    /// YRC credit lines are JSON objects shaped like
    /// `{"t":1234,"c":[{"tx":"..."}]}`. They stay lyric
    /// lines; upper layers decide what counts as a
    /// substantive line.
    private static func parseCreditLine(_ line: String) -> LyricLine? {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any],
              let stamp = dict["t"] as? NSNumber,
              let items = dict["c"] as? [Any] else {
            return nil
        }
        var text = ""
        for item in items {
            if let itemDict = item as? [String: Any],
               let piece = itemDict["tx"] as? String {
                text += piece
            }
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return LyricLine(time: max(stamp.doubleValue / 1_000, 0), text: trimmed)
    }

    // MARK: - Translation / romanization attachment

    private enum SecondaryKind {
        case translation
        case romanization

        func text(in line: LyricLine) -> String? {
            switch self {
            case .translation:
                line.translation
            case .romanization:
                line.romanization
            }
        }

        func attaching(_ text: String, to line: LyricLine) -> LyricLine {
            switch self {
            case .translation:
                line.attachingTranslation(text)
            case .romanization:
                line.attachingRomanization(text)
            }
        }
    }

    /// Attaches one annotation kind. The verbatim source
    /// wins with a ±0.6 s window; the line source then
    /// fills still-unannotated lines within ±1.2 s. A
    /// verbatim slot that does not parse as YRC is read
    /// as a line source instead.
    private static func attachAnnotation(
        verbatimSource: String,
        lineSource: String,
        to lines: [LyricLine],
        kind: SecondaryKind
    ) -> (lines: [LyricLine], verbatimPairs: [Int: LyricLine]) {
        var result = lines
        var verbatimPairs: [Int: LyricLine] = [:]
        var lineSecondaries: [LyricLine] = []

        let verbatimSecondaries = parseYRC(verbatimSource)
        if !verbatimSecondaries.isEmpty {
            verbatimPairs = matchSecondaries(
                verbatimSecondaries,
                to: result,
                tolerance: 0.6,
                verbatim: true,
                kind: kind
            )
            result = applying(verbatimPairs, kind: kind, to: result)
        } else if !verbatimSource
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lineSecondaries = parseLRC(verbatimSource)
        }

        lineSecondaries += parseLRC(lineSource)
        if !lineSecondaries.isEmpty {
            let ordered = lineSecondaries.sorted { $0.time < $1.time }
            let pairs = matchSecondaries(
                ordered,
                to: result,
                tolerance: 1.2,
                verbatim: false,
                kind: kind
            )
            result = applying(pairs, kind: kind, to: result)
        }
        return (lines: result, verbatimPairs: verbatimPairs)
    }

    private static func applying(
        _ pairs: [Int: LyricLine],
        kind: SecondaryKind,
        to lines: [LyricLine]
    ) -> [LyricLine] {
        lines.enumerated().map { index, line in
            guard let secondary = pairs[index] else { return line }
            let text = secondary.text
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return kind.attaching(text, to: line)
        }
    }

    /// Monotonic one-to-one matching between primary and
    /// secondary lines: maximizes the number of matches,
    /// then minimizes the total time offset (dynamic
    /// programming over the two sorted timelines).
    private static func matchSecondaries(
        _ secondaries: [LyricLine],
        to primaries: [LyricLine],
        tolerance: TimeInterval,
        verbatim: Bool,
        kind: SecondaryKind
    ) -> [Int: LyricLine] {
        guard !secondaries.isEmpty, !primaries.isEmpty else {
            return [:]
        }
        let primaryCount = primaries.count
        let secondaryCount = secondaries.count
        let normalizedPrimaries = primaries.map { normalizedText($0.text) }
        var primaryIndicesByNormalizedText: [String: [Int]] = [:]
        for (index, normalized) in normalizedPrimaries.enumerated()
        where !normalized.isEmpty {
            primaryIndicesByNormalizedText[normalized, default: []]
                .append(index)
        }

        // Scale guard: the DP matrices are quadratic. A
        // pathological payload (megabytes of short lines)
        // falls back to a monotonic greedy match instead
        // of allocating gigabytes.
        if primaryCount * secondaryCount > 250_000 {
            return greedyMatchSecondaries(
                secondaries,
                to: primaries,
                tolerance: tolerance,
                verbatim: verbatim,
                kind: kind,
                normalizedPrimaries: normalizedPrimaries,
                primaryIndicesByNormalizedText: primaryIndicesByNormalizedText
            )
        }

        var allowed = [[Bool]](
            repeating: [Bool](repeating: false, count: secondaryCount),
            count: primaryCount
        )
        var distance = [[TimeInterval]](
            repeating: [TimeInterval](repeating: 0, count: secondaryCount),
            count: primaryCount
        )
        for primaryIndex in 0..<primaryCount {
            guard kind.text(in: primaries[primaryIndex]) == nil else {
                continue
            }
            for secondaryIndex in 0..<secondaryCount {
                let delta = abs(
                    primaries[primaryIndex].time
                        - secondaries[secondaryIndex].time
                )
                guard delta <= tolerance else { continue }
                guard pairAllowed(
                    primaryIndex: primaryIndex,
                    primary: primaries[primaryIndex],
                    secondary: secondaries[secondaryIndex],
                    verbatim: verbatim,
                    normalizedPrimaries: normalizedPrimaries,
                    primaryIndicesByNormalizedText: primaryIndicesByNormalizedText,
                    primaries: primaries
                ) else {
                    continue
                }
                allowed[primaryIndex][secondaryIndex] = true
                distance[primaryIndex][secondaryIndex] = delta
            }
        }

        // choice: 0 = skip primary, 1 = skip secondary,
        // 2 = match primary i-1 with secondary j-1.
        var matchCounts = [[Int]](
            repeating: [Int](repeating: 0, count: secondaryCount + 1),
            count: primaryCount + 1
        )
        var costs = [[TimeInterval]](
            repeating: [TimeInterval](repeating: 0, count: secondaryCount + 1),
            count: primaryCount + 1
        )
        var choices = [[Int]](
            repeating: [Int](repeating: 0, count: secondaryCount + 1),
            count: primaryCount + 1
        )
        for secondaryIndex in 1...secondaryCount {
            choices[0][secondaryIndex] = 1
        }
        for primaryIndex in 1...primaryCount {
            for secondaryIndex in 1...secondaryCount {
                var bestMatches = matchCounts[primaryIndex - 1][secondaryIndex]
                var bestCost = costs[primaryIndex - 1][secondaryIndex]
                var bestChoice = 0

                let skipMatches = matchCounts[primaryIndex][secondaryIndex - 1]
                let skipCost = costs[primaryIndex][secondaryIndex - 1]
                if skipMatches > bestMatches
                    || (skipMatches == bestMatches && skipCost < bestCost) {
                    bestMatches = skipMatches
                    bestCost = skipCost
                    bestChoice = 1
                }

                if allowed[primaryIndex - 1][secondaryIndex - 1] {
                    let candidateMatches =
                        matchCounts[primaryIndex - 1][secondaryIndex - 1] + 1
                    let candidateCost =
                        costs[primaryIndex - 1][secondaryIndex - 1]
                        + distance[primaryIndex - 1][secondaryIndex - 1]
                    if candidateMatches > bestMatches
                        || (candidateMatches == bestMatches
                            && candidateCost <= bestCost) {
                        bestMatches = candidateMatches
                        bestCost = candidateCost
                        bestChoice = 2
                    }
                }

                matchCounts[primaryIndex][secondaryIndex] = bestMatches
                costs[primaryIndex][secondaryIndex] = bestCost
                choices[primaryIndex][secondaryIndex] = bestChoice
            }
        }

        var result: [Int: LyricLine] = [:]
        var primaryIndex = primaryCount
        var secondaryIndex = secondaryCount
        while primaryIndex > 0, secondaryIndex > 0 {
            switch choices[primaryIndex][secondaryIndex] {
            case 2:
                result[primaryIndex - 1] = secondaries[secondaryIndex - 1]
                primaryIndex -= 1
                secondaryIndex -= 1
            case 1:
                secondaryIndex -= 1
            default:
                primaryIndex -= 1
            }
        }
        return result
    }

    /// Monotonic greedy fallback for oversized inputs:
    /// each primary takes the nearest still-unused
    /// secondary inside the tolerance window, scanning
    /// forward only. Linearithmic in practice; used only
    /// when the DP matrix would be too large.
    private static func greedyMatchSecondaries(
        _ secondaries: [LyricLine],
        to primaries: [LyricLine],
        tolerance: TimeInterval,
        verbatim: Bool,
        kind: SecondaryKind,
        normalizedPrimaries: [String],
        primaryIndicesByNormalizedText: [String: [Int]]
    ) -> [Int: LyricLine] {
        var result: [Int: LyricLine] = [:]
        var secondaryPointer = 0
        for (primaryIndex, primary) in primaries.enumerated() {
            guard kind.text(in: primary) == nil else { continue }
            while secondaryPointer < secondaries.count,
                  secondaries[secondaryPointer].time < primary.time - tolerance {
                secondaryPointer += 1
            }
            var bestIndex: Int?
            var bestDelta = Double.greatestFiniteMagnitude
            var probe = secondaryPointer
            while probe < secondaries.count,
                  secondaries[probe].time <= primary.time + tolerance {
                let delta = abs(secondaries[probe].time - primary.time)
                if delta < bestDelta,
                   pairAllowed(
                       primaryIndex: primaryIndex,
                       primary: primary,
                       secondary: secondaries[probe],
                       verbatim: verbatim,
                       normalizedPrimaries: normalizedPrimaries,
                       primaryIndicesByNormalizedText: primaryIndicesByNormalizedText,
                       primaries: primaries
                   ) {
                    bestDelta = delta
                    bestIndex = probe
                }
                probe += 1
            }
            if let bestIndex {
                result[primaryIndex] = secondaries[bestIndex]
                secondaryPointer = bestIndex + 1
            }
        }
        return result
    }

    /// Guards against cross-line attachment: an annotation
    /// identical to its primary is not an annotation; a
    /// verbatim secondary whose text copies a different
    /// nearby primary signals a shifted track; verbatim
    /// pairs must also agree roughly in syllable count
    /// and line duration.
    private static func pairAllowed(
        primaryIndex: Int,
        primary: LyricLine,
        secondary: LyricLine,
        verbatim: Bool,
        normalizedPrimaries: [String],
        primaryIndicesByNormalizedText: [String: [Int]],
        primaries: [LyricLine]
    ) -> Bool {
        let secondaryText = secondary.text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secondaryText.isEmpty else { return false }
        let normalizedSecondary = normalizedText(secondaryText)
        if !normalizedSecondary.isEmpty,
           normalizedSecondary == normalizedPrimaries[primaryIndex] {
            return false
        }
        guard verbatim else { return true }

        if !normalizedSecondary.isEmpty,
           let copies = primaryIndicesByNormalizedText[normalizedSecondary] {
            for otherIndex in copies where otherIndex != primaryIndex {
                if abs(primaries[otherIndex].time - secondary.time) <= 2.0 {
                    return false
                }
            }
        }

        if !primary.syllables.isEmpty, !secondary.syllables.isEmpty {
            let ratio = Double(secondary.syllables.count)
                / Double(primary.syllables.count)
            guard ratio >= 1.0 / 3.0, ratio <= 3.0 else {
                return false
            }
        }
        if let primaryDuration = primary.duration,
           let secondaryDuration = secondary.duration,
           primaryDuration > 0,
           secondaryDuration > 0 {
            let ratio = secondaryDuration / primaryDuration
            guard ratio >= 0.35, ratio <= 2.8 else {
                return false
            }
        }
        return true
    }

    /// Romanization word timings attach only when the
    /// word counts agree or the two syllable timelines
    /// overlap-cover each other monotonically; otherwise
    /// the line keeps the whole-line romanization text
    /// with no syllables.
    private static func applyRomanizationSyllables(
        _ pairs: [Int: LyricLine],
        to lines: [LyricLine]
    ) -> [LyricLine] {
        guard !pairs.isEmpty else { return lines }
        return lines.enumerated().map { index, line in
            guard let romanized = pairs[index],
                  !romanized.syllables.isEmpty,
                  romanizationMappingUsable(
                      primary: line,
                      romanized: romanized
                  ) else {
                return line
            }
            let text = romanized.text
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return line.attachingRomanization(
                text,
                romanizationSyllables: romanized.syllables
            )
        }
    }

    private static func romanizationMappingUsable(
        primary: LyricLine,
        romanized: LyricLine
    ) -> Bool {
        let primarySyllables = primary.syllables
        let romanizedSyllables = romanized.syllables
        guard !primarySyllables.isEmpty, !romanizedSyllables.isEmpty else {
            return false
        }
        if primarySyllables.count == romanizedSyllables.count {
            return true
        }
        var coveredPrimaryIndices = Set<Int>()
        var lastPrimaryIndex = 0
        for romanizedSyllable in romanizedSyllables {
            var bestIndex: Int?
            var bestOverlap: TimeInterval = 0
            for (index, primarySyllable) in primarySyllables.enumerated() {
                let overlap = min(primarySyllable.endTime, romanizedSyllable.endTime)
                    - max(primarySyllable.startTime, romanizedSyllable.startTime)
                if overlap > bestOverlap {
                    bestOverlap = overlap
                    bestIndex = index
                }
            }
            guard let bestIndex,
                  bestOverlap > 0,
                  bestIndex >= lastPrimaryIndex else {
                return false
            }
            lastPrimaryIndex = bestIndex
            coveredPrimaryIndices.insert(bestIndex)
        }
        return coveredPrimaryIndices.count == primarySyllables.count
    }

    private static func normalizedText(_ text: String) -> String {
        let folded = text.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: nil
        )
        var result = ""
        result.reserveCapacity(folded.count)
        for scalar in folded.unicodeScalars
        where CharacterSet.alphanumerics.contains(scalar) {
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    // MARK: - Duet speaker recovery

    private struct DuetRole {
        let identifier: String
        let displayName: String
        let kind: LyricAgentKind
    }

    private struct DuetAssignment {
        let time: TimeInterval
        let role: DuetRole
        let normalizedText: String
    }

    private struct PrefixDetection {
        let role: DuetRole
        let content: String
        let prefixCharacterCount: Int
    }

    /// Minimal speaker recovery: recognizes leading
    /// speaker labels (`男：`, `Female:`, `【合】`, singer
    /// names) in the duet LRC track and assigns agents to
    /// the matching display lines. A label counts as a
    /// speaker only when it is a known role word or
    /// recurs, and at least two distinct persons must be
    /// present. Existing agents are never overwritten.
    private static func applyDuet(
        source: String,
        applyOffset: Bool,
        to lines: [LyricLine]
    ) -> [LyricLine] {
        guard !source.isEmpty, !lines.isEmpty else { return lines }
        let entries = lrcEntries(in: source, applyOffset: applyOffset)
        guard !entries.isEmpty else { return lines }

        var labelCounts: [String: Int] = [:]
        var detections: [Int: PrefixDetection] = [:]
        for (index, entry) in entries.enumerated() {
            if let detection = detectPrefix(in: entry.text) {
                labelCounts[detection.role.identifier, default: 0] += 1
                detections[index] = detection
            }
        }
        let recognizedIdentifiers = Set(
            labelCounts.filter { entry in
                knownRoleIdentifiers.contains(entry.key) || entry.value >= 2
            }.keys
        )
        guard !recognizedIdentifiers.isEmpty else { return lines }

        var assignments: [DuetAssignment] = []
        var activeRole: DuetRole?
        for (index, entry) in entries.enumerated() {
            if let detection = detections[index],
               recognizedIdentifiers.contains(detection.role.identifier) {
                activeRole = detection.role
                if !detection.content.isEmpty {
                    assignments.append(
                        DuetAssignment(
                            time: entry.time,
                            role: detection.role,
                            normalizedText: normalizedText(detection.content)
                        )
                    )
                }
            } else if let activeRole {
                assignments.append(
                    DuetAssignment(
                        time: entry.time,
                        role: activeRole,
                        normalizedText: normalizedText(entry.text)
                    )
                )
            }
        }

        var personIdentifiersInOrder: [String] = []
        for assignment in assignments where assignment.role.kind == .person {
            if !personIdentifiersInOrder.contains(assignment.role.identifier) {
                personIdentifiersInOrder.append(assignment.role.identifier)
            }
        }
        guard personIdentifiersInOrder.count >= 2 else { return lines }

        var alignments: [String: LyricAgentAlignment] = [:]
        for (index, identifier) in personIdentifiersInOrder.enumerated() {
            alignments[identifier] = index.isMultiple(of: 2)
                ? .normal
                : .flipped
        }

        var result: [LyricLine] = []
        for line in lines {
            guard line.agent == nil else {
                result.append(line)
                continue
            }
            let ownDetection = detectPrefix(in: line.text)
            if let ownDetection,
               ownDetection.content.isEmpty,
               recognizedIdentifiers.contains(ownDetection.role.identifier) {
                // Standalone speaker marker lines are
                // stage directions, not lyrics.
                continue
            }
            if let ownDetection,
               !ownDetection.content.isEmpty,
               recognizedIdentifiers.contains(ownDetection.role.identifier) {
                result.append(
                    line.attachingAgent(
                        makeAgent(ownDetection.role, alignments: alignments),
                        text: ownDetection.content,
                        syllables: droppingPrefixCharacters(
                            ownDetection.prefixCharacterCount,
                            from: line.syllables
                        )
                    )
                )
                continue
            }
            if let assignment = matchingAssignment(
                for: line,
                in: assignments
            ) {
                result.append(
                    line.attachingAgent(
                        makeAgent(assignment.role, alignments: alignments)
                    )
                )
                continue
            }
            result.append(line)
        }
        return result
    }

    private static func makeAgent(
        _ role: DuetRole,
        alignments: [String: LyricAgentAlignment]
    ) -> LyricAgent {
        let alignment: LyricAgentAlignment
        if role.kind == .group {
            alignment = .normal
        } else {
            alignment = alignments[role.identifier] ?? .normal
        }
        return LyricAgent(
            identifier: role.identifier,
            displayName: role.displayName,
            kind: role.kind,
            alignment: alignment
        )
    }

    private static func matchingAssignment(
        for line: LyricLine,
        in assignments: [DuetAssignment]
    ) -> DuetAssignment? {
        let normalizedLineText = normalizedText(line.text)
        var textMatch: DuetAssignment?
        var textMatchDistance = TimeInterval.greatestFiniteMagnitude
        var nearest: DuetAssignment?
        var nearestDistance = TimeInterval.greatestFiniteMagnitude
        for assignment in assignments {
            let distance = abs(assignment.time - line.time)
            guard distance <= 1.0 else { continue }
            if distance < nearestDistance {
                nearest = assignment
                nearestDistance = distance
            }
            if !normalizedLineText.isEmpty,
               assignment.normalizedText == normalizedLineText,
               distance < textMatchDistance {
                textMatch = assignment
                textMatchDistance = distance
            }
        }
        if let textMatch {
            return textMatch
        }
        return nearestDistance <= 0.35 ? nearest : nil
    }

    /// Detects a leading speaker label: `【label】content`,
    /// `label:content` or `label：content`. Empty content
    /// marks a standalone speaker switch.
    private static func detectPrefix(
        in text: String
    ) -> PrefixDetection? {
        let chars = Array(text)
        var start = 0
        while start < chars.count, chars[start] == " " || chars[start] == "\t" {
            start += 1
        }
        guard start < chars.count else { return nil }

        if chars[start] == "【" {
            var close = start + 1
            while close < chars.count, chars[close] != "】" {
                close += 1
            }
            if close < chars.count {
                let label = String(Array(chars[(start + 1)..<close]))
                var contentStart = close + 1
                while contentStart < chars.count,
                      chars[contentStart] == " " || chars[contentStart] == "\t" {
                    contentStart += 1
                }
                if contentStart < chars.count,
                   chars[contentStart] == ":" || chars[contentStart] == "：" {
                    contentStart += 1
                    while contentStart < chars.count,
                          chars[contentStart] == " " || chars[contentStart] == "\t" {
                        contentStart += 1
                    }
                }
                return makeDetection(
                    label: label,
                    chars: chars,
                    contentStart: contentStart
                )
            }
        }

        var colon = start
        while colon < chars.count, colon - start <= 16 {
            if chars[colon] == ":" || chars[colon] == "：" {
                break
            }
            colon += 1
        }
        guard colon < chars.count,
              colon > start,
              chars[colon] == ":" || chars[colon] == "：" else {
            return nil
        }
        let label = String(Array(chars[start..<colon]))
        var contentStart = colon + 1
        while contentStart < chars.count,
              chars[contentStart] == " " || chars[contentStart] == "\t" {
            contentStart += 1
        }
        return makeDetection(
            label: label,
            chars: chars,
            contentStart: contentStart
        )
    }

    private static func makeDetection(
        label: String,
        chars: [Character],
        contentStart: Int
    ) -> PrefixDetection? {
        let displayName = label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !displayName.isEmpty, displayName.count <= 16 else {
            return nil
        }
        let sentencePunctuation = CharacterSet(
            charactersIn: "。！？.!?，、；;…"
        )
        guard displayName.unicodeScalars.allSatisfy({
            !sentencePunctuation.contains($0)
        }) else {
            return nil
        }
        let identifier = normalizedText(displayName)
        guard !identifier.isEmpty,
              !metadataRoleIdentifiers.contains(identifier) else {
            return nil
        }
        let content = String(Array(chars[contentStart...]))
            .trimmingCharacters(in: .whitespaces)
        return PrefixDetection(
            role: DuetRole(
                identifier: identifier,
                displayName: displayName,
                kind: groupRoleIdentifiers.contains(identifier)
                    ? .group
                    : .person
            ),
            content: content,
            prefixCharacterCount: contentStart
        )
    }

    private static func droppingPrefixCharacters(
        _ count: Int,
        from syllables: [LyricSyllable]
    ) -> [LyricSyllable] {
        guard count > 0, !syllables.isEmpty else { return syllables }
        var remaining = count
        var result: [LyricSyllable] = []
        for syllable in syllables {
            let characters = Array(syllable.text)
            guard !characters.isEmpty else { continue }
            if remaining >= characters.count {
                remaining -= characters.count
                continue
            }
            if remaining > 0 {
                let fraction = Double(remaining) / Double(characters.count)
                let adjustedStart = syllable.startTime
                    + (syllable.endTime - syllable.startTime) * fraction
                let ruby = syllable.ruby.compactMap { annotation -> LyricRubySyllable? in
                    guard annotation.endTime > adjustedStart else {
                        return nil
                    }
                    return LyricRubySyllable(
                        text: annotation.text,
                        startTime: max(annotation.startTime, adjustedStart),
                        endTime: annotation.endTime
                    )
                }
                result.append(
                    LyricSyllable(
                        text: String(Array(characters.dropFirst(remaining))),
                        startTime: adjustedStart,
                        endTime: syllable.endTime,
                        ruby: ruby
                    )
                )
                remaining = 0
            } else {
                result.append(syllable)
            }
        }
        return result
    }

    private static let knownRoleIdentifiers: Set<String> = [
        "男", "女", "男声", "女声", "合", "合唱", "合声", "和声",
        "众", "全员", "对唱", "male", "female", "man", "woman",
        "duet", "all", "both", "together", "chorus", "ensemble",
        "group"
    ]

    private static let groupRoleIdentifiers: Set<String> = [
        "合", "合唱", "合声", "和声", "众", "全员", "对唱",
        "duet", "all", "both", "together", "chorus", "ensemble",
        "group"
    ]

    private static let metadataRoleIdentifiers: Set<String> = [
        "词", "曲", "作词", "作曲", "词曲", "编曲", "制作",
        "制作人", "监制", "出品", "演唱", "歌手", "原唱", "翻唱",
        "和声编写", "混音", "录音", "母带", "吉他", "贝斯", "鼓",
        "键盘", "lyricist", "lyrics", "composer", "arranger",
        "producer", "mixing", "recording", "mastering", "vocal",
        "vocals", "artist"
    ]
}
