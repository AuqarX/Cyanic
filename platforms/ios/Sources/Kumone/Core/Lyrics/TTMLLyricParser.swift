import Foundation

/// Self-contained TTML lyric parser (fix175): builds its
/// own element tree with Foundation's XMLParser and
/// reads lines, timed spans, ruby annotations, background
/// vocals, agents and auxiliary translation /
/// transliteration tracks from it.
nonisolated enum TTMLLyricParser {
    static func parse(_ source: String) -> [LyricLine] {
        guard let data = source.data(using: .utf8) else { return [] }
        let builder = TTMLTreeBuilder()
        let parser = XMLParser(data: data)
        parser.delegate = builder
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = true
        guard parser.parse(), let root = builder.root else { return [] }

        let agents = collectAgents(in: root)
        let translations = collectTracks(named: "translation", in: root)
        let transliterations = collectTracks(
            named: "transliteration",
            in: root
        )

        let lines = root.descendants(named: "p").compactMap { node in
            makeLine(
                node,
                agents: agents,
                translations: translations,
                transliterations: transliterations
            )
        }
        return lines.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.time != rhs.element.time {
                    return lhs.element.time < rhs.element.time
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    // MARK: - Lines

    private static func makeLine(
        _ node: TTMLTreeNode,
        agents: [String: LyricAgent],
        translations: [String: [TTMLAuxiliaryTrack]],
        transliterations: [String: [TTMLAuxiliaryTrack]]
    ) -> LyricLine? {
        guard let start = parseTime(node.attribute("begin")) else {
            return nil
        }
        let syllables = timedSpans(in: node)
        let end = parseTime(node.attribute("end"))
            ?? parseTime(node.attribute("dur")).map { start + $0 }
            ?? syllables.map(\.endTime).max()
        guard let end, end >= start else { return nil }

        let text: String
        if syllables.isEmpty {
            text = node.text(excludingRoles: auxiliaryRoles)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            text = syllables.map(\.text).joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else { return nil }

        let key = node.attribute("key")
        let translation = roleText("x-translation", in: node)
            ?? key.flatMap { preferredTrack(for: $0, in: translations)?.text }
        let transliteration = key.flatMap {
            preferredTrack(for: $0, in: transliterations)
        }
        let romanization = roleText("x-roman", in: node)
            ?? transliteration?.text
        let agent = node.attribute("agent").flatMap { agents[$0] }
        let backgroundVocal = backgroundVocal(
            in: node,
            parentStart: start,
            parentEnd: end
        )

        return LyricLine(
            time: start,
            duration: end - start,
            text: text,
            syllables: syllables,
            romanization: normalized(romanization),
            romanizationSyllables: transliteration?.syllables ?? [],
            translation: normalized(translation),
            agent: agent,
            backgroundVocal: backgroundVocal
        )
    }

    // MARK: - Timed spans and ruby

    private static let auxiliaryRoles: Set<String> = [
        "x-translation", "x-roman", "x-bg"
    ]

    /// Direct child spans carrying their own timing.
    /// Auxiliary-role spans never join the main track.
    /// A pure-whitespace text node between spans (no
    /// newline, so not pretty-print indentation) merges
    /// into the preceding syllable to preserve spaces.
    private static func timedSpans(
        in parent: TTMLTreeNode
    ) -> [LyricSyllable] {
        var result: [LyricSyllable] = []
        for (index, content) in parent.contents.enumerated() {
            guard case .child(let span) = content,
                  span.localName == "span",
                  !auxiliaryRoles.contains(where: { span.hasRole($0) }) else {
                continue
            }
            let envelope = span.rubyRole == "container"
                ? descendantEnvelope(of: span)
                : nil
            guard let start = parseTime(span.attribute("begin")) ?? envelope?.start,
                  let end = parseTime(span.attribute("end")) ?? envelope?.end,
                  end >= start else {
                continue
            }

            var text: String
            if span.rubyRole == "container" {
                let base = rubyBaseText(in: span)
                text = base.isEmpty
                    ? span.text(excludingRoles: auxiliaryRoles)
                    : base
            } else {
                text = span.text(excludingRoles: auxiliaryRoles)
            }
            if index + 1 < parent.contents.count,
               case .text(let separator) = parent.contents[index + 1],
               !separator.contains("\n"),
               separator.allSatisfy({ $0.isWhitespace }) {
                text += separator
            }
            guard !text.isEmpty else { continue }

            result.append(
                LyricSyllable(
                    text: text,
                    startTime: start,
                    endTime: end,
                    ruby: rubySyllables(
                        in: span,
                        fallbackStart: start,
                        fallbackEnd: end
                    )
                )
            )
        }
        return result
    }

    /// Depth-first walk that never descends into
    /// auxiliary-role subtrees; returning false from the
    /// visitor stops descent into that node.
    private static func walkRubyScope(
        _ node: TTMLTreeNode,
        visit: (TTMLTreeNode) -> Bool
    ) {
        guard visit(node) else { return }
        for child in node.children {
            if auxiliaryRoles.contains(where: { child.hasRole($0) }) {
                continue
            }
            walkRubyScope(child, visit: visit)
        }
    }

    /// Base text of a ruby container: outermost
    /// `tts:ruby="base"` nodes only.
    private static func rubyBaseText(in span: TTMLTreeNode) -> String {
        var parts: [String] = []
        walkRubyScope(span) { node in
            if node.rubyRole == "base" {
                parts.append(node.text(excludingRoles: auxiliaryRoles))
                return false
            }
            return true
        }
        return parts.joined()
    }

    /// Timing envelope of a ruby container's descendants,
    /// for containers without their own begin/end.
    private static func descendantEnvelope(
        of span: TTMLTreeNode
    ) -> (start: TimeInterval, end: TimeInterval)? {
        var start: TimeInterval?
        var end: TimeInterval?
        walkRubyScope(span) { node in
            if let begin = parseTime(node.attribute("begin")) {
                start = start.map { min($0, begin) } ?? begin
            }
            if let nodeEnd = parseTime(node.attribute("end")) {
                end = end.map { max($0, nodeEnd) } ?? nodeEnd
            }
            return true
        }
        guard let start, let end, end >= start else { return nil }
        return (start: start, end: end)
    }

    /// Ruby annotation syllables: every `tts:ruby="text"`
    /// descendant outside auxiliary subtrees, keeping its
    /// own timing when authored and falling back to the
    /// enclosing span range otherwise.
    private static func rubySyllables(
        in span: TTMLTreeNode,
        fallbackStart: TimeInterval,
        fallbackEnd: TimeInterval
    ) -> [LyricRubySyllable] {
        var nodes: [TTMLTreeNode] = []
        walkRubyScope(span) { node in
            if node.rubyRole == "text" {
                nodes.append(node)
                return false
            }
            return true
        }
        return nodes.compactMap { node in
            let text = node.plainText
            guard !text.isEmpty else { return nil }
            let start = parseTime(node.attribute("begin")) ?? fallbackStart
            let end = parseTime(node.attribute("end")) ?? fallbackEnd
            guard end >= start else { return nil }
            return LyricRubySyllable(
                text: text,
                startTime: start,
                endTime: end
            )
        }
    }

    // MARK: - Background vocals

    private static func backgroundVocal(
        in node: TTMLTreeNode,
        parentStart: TimeInterval,
        parentEnd: TimeInterval
    ) -> LyricBackgroundVocal? {
        var entries: [(index: Int, node: TTMLTreeNode)] = []
        for (index, content) in node.contents.enumerated() {
            if case .child(let child) = content,
               child.localName == "span",
               child.hasRole("x-bg") {
                entries.append((index: index, node: child))
            }
        }
        guard let firstEntry = entries.first else { return nil }

        let syllables = entries.flatMap { timedSpans(in: $0.node) }
        let rawText: String
        if syllables.isEmpty {
            rawText = entries.map {
                $0.node.text(excludingRoles: ["x-translation", "x-roman"])
            }.joined()
        } else {
            rawText = syllables.map(\.text).joined()
        }
        guard let text = normalized(rawText) else { return nil }

        let authoredStart = entries
            .compactMap { parseTime($0.node.attribute("begin")) }
            .min()
        let authoredEnd = entries
            .compactMap { parseTime($0.node.attribute("end")) }
            .max()
        let start = authoredStart ?? syllables.first?.startTime ?? parentStart
        let end = authoredEnd ?? syllables.last?.endTime ?? parentEnd

        var firstPrimaryIndex: Int?
        for (index, content) in node.contents.enumerated() {
            guard case .child(let child) = content,
                  child.localName == "span" else {
                continue
            }
            if !auxiliaryRoles.contains(where: { child.hasRole($0) }) {
                firstPrimaryIndex = index
                break
            }
        }
        let position: LyricBackgroundVocalsPosition
        if let firstPrimaryIndex, firstEntry.index < firstPrimaryIndex {
            position = .beforePrimary
        } else {
            position = .afterPrimary
        }

        let translation = entries
            .compactMap { roleText("x-translation", in: $0.node) }
            .first

        return LyricBackgroundVocal(
            time: start,
            duration: max(end - start, 0),
            text: text,
            syllables: syllables,
            translation: normalized(translation),
            position: position
        )
    }

    // MARK: - Agents and auxiliary tracks

    private static func collectAgents(
        in root: TTMLTreeNode
    ) -> [String: LyricAgent] {
        var result: [String: LyricAgent] = [:]
        var personIndex = 0
        for node in root.descendants(named: "agent") {
            guard let identifier = node.attribute("id"),
                  result[identifier] == nil else {
                continue
            }
            let kind: LyricAgentKind =
                node.attribute("type")?.lowercased() == "group"
                    ? .group
                    : .person
            let alignment: LyricAgentAlignment
            if kind == .group {
                alignment = .normal
            } else {
                alignment = personIndex == 0 ? .normal : .flipped
                personIndex += 1
            }
            let name = node.descendants(named: "name").first?
                .plainText
                .trimmingCharacters(in: .whitespacesAndNewlines)
            result[identifier] = LyricAgent(
                identifier: identifier,
                displayName: normalized(name) ?? identifier,
                kind: kind,
                alignment: alignment
            )
        }
        return result
    }

    private static func collectTracks(
        named containerName: String,
        in root: TTMLTreeNode
    ) -> [String: [TTMLAuxiliaryTrack]] {
        var result: [String: [TTMLAuxiliaryTrack]] = [:]
        for container in root.descendants(named: containerName) {
            let inheritedLanguage = container.attribute("lang")
            for textNode in container.descendants(named: "text") {
                guard let key = textNode.attribute("for") else {
                    continue
                }
                let syllables = timedSpans(in: textNode)
                let rawText: String
                if syllables.isEmpty {
                    rawText = textNode.text(excludingRoles: ["x-bg"])
                } else {
                    rawText = syllables.map(\.text).joined()
                }
                guard let text = normalized(rawText) else { continue }
                result[key, default: []].append(
                    TTMLAuxiliaryTrack(
                        language: textNode.attribute("lang") ?? inheritedLanguage,
                        text: text,
                        syllables: syllables
                    )
                )
            }
        }
        return result
    }

    /// Text of the preferred inline span carrying `role`
    /// among the node's direct children.
    private static func roleText(
        _ role: String,
        in node: TTMLTreeNode
    ) -> String? {
        let candidates = node.children
            .filter { $0.localName == "span" && $0.hasRole(role) }
            .map { span in
                TTMLAuxiliaryTrack(
                    language: span.attribute("lang"),
                    text: span.text(excludingRoles: [])
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    syllables: []
                )
            }
            .filter { !$0.text.isEmpty }
        return preferredTrack(in: candidates)?.text
    }

    private static func preferredTrack(
        for key: String,
        in tracks: [String: [TTMLAuxiliaryTrack]]
    ) -> TTMLAuxiliaryTrack? {
        preferredTrack(in: tracks[key] ?? [])
    }

    private static func preferredTrack(
        in tracks: [TTMLAuxiliaryTrack]
    ) -> TTMLAuxiliaryTrack? {
        tracks.min { lhs, rhs in
            languagePriority(lhs.language) < languagePriority(rhs.language)
        }
    }

    /// Simplified Chinese first, then other Chinese,
    /// then English, then everything else.
    private static func languagePriority(_ language: String?) -> Int {
        let value = language?.lowercased() ?? ""
        if value.contains("zh-hans") || value.contains("zh_cn") {
            return 0
        }
        if value == "zh" || value.hasPrefix("zh-") {
            return 1
        }
        if value.hasPrefix("en") {
            return 2
        }
        return 3
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Time expressions

    /// Accepts `123.456s`, `123456ms`, `mm:ss.mmm`,
    /// `hh:mm:ss.mmm` and plain seconds.
    private static func parseTime(_ value: String?) -> TimeInterval? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowercased = trimmed.lowercased()
        if lowercased.hasSuffix("ms"),
           let milliseconds = Double(trimmed.dropLast(2)) {
            return milliseconds >= 0 && milliseconds.isFinite
                ? milliseconds / 1_000 : nil
        }
        if lowercased.hasSuffix("s"),
           let seconds = Double(trimmed.dropLast()) {
            return seconds >= 0 && seconds.isFinite ? seconds : nil
        }
        if lowercased.hasSuffix("m"),
           let minutes = Double(trimmed.dropLast()) {
            return minutes >= 0 && minutes.isFinite ? minutes * 60 : nil
        }
        if lowercased.hasSuffix("h"),
           let hours = Double(trimmed.dropLast()) {
            return hours >= 0 && hours.isFinite ? hours * 3_600 : nil
        }
        let parts = trimmed.split(
            separator: ":",
            omittingEmptySubsequences: false
        )
        switch parts.count {
        case 1:
            guard let seconds = Double(parts[0]),
                  seconds >= 0, seconds.isFinite else {
                return nil
            }
            return seconds
        case 2:
            guard let minutes = Double(parts[0]),
                  let seconds = Double(parts[1]),
                  minutes >= 0, minutes.isFinite,
                  seconds >= 0, seconds.isFinite else {
                return nil
            }
            return minutes * 60 + seconds
        case 3:
            guard let hours = Double(parts[0]),
                  let minutes = Double(parts[1]),
                  let seconds = Double(parts[2]),
                  hours >= 0, hours.isFinite,
                  minutes >= 0, minutes.isFinite,
                  seconds >= 0, seconds.isFinite else {
                return nil
            }
            return hours * 3_600 + minutes * 60 + seconds
        default:
            return nil
        }
    }
}

private struct TTMLAuxiliaryTrack {
    let language: String?
    let text: String
    let syllables: [LyricSyllable]
}

// MARK: - Element tree

nonisolated private final class TTMLTreeNode {
    enum Content {
        case text(String)
        case child(TTMLTreeNode)
    }

    let qualifiedName: String
    let attributes: [String: String]
    var contents: [Content] = []

    init(qualifiedName: String, attributes: [String: String]) {
        self.qualifiedName = qualifiedName
        self.attributes = attributes
    }

    var localName: String {
        Self.localPart(of: qualifiedName)
    }

    var children: [TTMLTreeNode] {
        contents.compactMap { content in
            guard case .child(let node) = content else { return nil }
            return node
        }
    }

    var rubyRole: String? {
        attribute("ruby")
    }

    static func localPart(of name: String) -> String {
        name.split(separator: ":").last.map(String.init) ?? name
    }

    func attribute(_ localName: String) -> String? {
        if let exact = attributes[localName] {
            return exact
        }
        for (key, value) in attributes
        where Self.localPart(of: key) == localName {
            return value
        }
        return nil
    }

    func hasRole(_ role: String) -> Bool {
        attribute("role") == role
    }

    func descendants(named name: String) -> [TTMLTreeNode] {
        var result: [TTMLTreeNode] = []
        collectDescendants(named: name, into: &result)
        return result
    }

    private func collectDescendants(
        named name: String,
        into result: inout [TTMLTreeNode]
    ) {
        if localName == name {
            result.append(self)
        }
        for child in children {
            child.collectDescendants(named: name, into: &result)
        }
    }

    /// All descendant text, ruby annotations included.
    var plainText: String {
        var result = ""
        for content in contents {
            switch content {
            case .text(let value):
                result += value
            case .child(let node):
                result += node.plainText
            }
        }
        return result
    }

    /// Descendant text with auxiliary-role subtrees and
    /// ruby annotation text removed.
    func text(excludingRoles excluded: Set<String>) -> String {
        if excluded.contains(where: { hasRole($0) }) {
            return ""
        }
        if rubyRole == "text" {
            return ""
        }
        var result = ""
        for content in contents {
            switch content {
            case .text(let value):
                result += value
            case .child(let node):
                result += node.text(excludingRoles: excluded)
            }
        }
        return result
    }
}

nonisolated private final class TTMLTreeBuilder: NSObject, XMLParserDelegate {
    private(set) var root: TTMLTreeNode?
    private var stack: [TTMLTreeNode] = []
    /// Depth cap: real TTML nests a handful of levels;
    /// beyond this the document is pathological and the
    /// recursive tree walks must never see it.
    private static let maximumDepth = 128
    private var overflowDepth = 0

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if stack.count >= Self.maximumDepth {
            overflowDepth += 1
            return
        }
        let node = TTMLTreeNode(
            qualifiedName: qName ?? elementName,
            attributes: attributeDict
        )
        if let parent = stack.last {
            parent.contents.append(.child(node))
        } else {
            root = node
        }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        appendText(string)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let string = String(data: CDATABlock, encoding: .utf8) {
            appendText(string)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if overflowDepth > 0 {
            overflowDepth -= 1
            return
        }
        _ = stack.popLast()
    }

    private func appendText(_ string: String) {
        guard let node = stack.last else { return }
        if case .text(let existing)? = node.contents.last {
            node.contents[node.contents.count - 1] = .text(existing + string)
        } else {
            node.contents.append(.text(string))
        }
    }
}
