#if os(iOS)
import CryptoKit
import Foundation

// 移植自 Coda 0.1.7 `AudioSourceMatching.swift` +
// `AudioSourceTrackMatcher.swift` + `RecordingMatcher.swift` /
// `RecordingTitle.swift`（跨目录匹配规则）+
// `CustomSourceSongSearch.swift`（kw / mg / qs 歌曲 ID 搜索）。
// Cyanic 的目录搜索走既有 `LXCatalogService`（Coda 的
// PluginManager 对应物）；匹配判定、缓存与搜索参数按 Coda。

/// Tier helpers shared by the platforms' playback sources.
enum AudioSourceTiers {
    /// Basic tiers every platform understands; the platform-specific
    /// mixes map to Hi-Res when another platform is asked.
    static func basic(_ quality: AudioQuality) -> AudioQuality {
        switch quality {
            case .standard,.higher,.exhigh,.lossless,.hires: return quality
            case .master,.atmos,.dolby,.surround: return .hires
        }
    }

    /// Comparable rank of a tier, higher is better (Coda's 0-5
    /// bands): the spatial mixes and the master tier share the
    /// top band, so a race judges them by the goal's spatial
    /// rule, not by an invented order among them.
    static func rank(_ quality: AudioQuality) -> Int {
        switch quality {
            case .standard: return 0
            case .higher: return 1
            case .exhigh: return 2
            case .lossless: return 3
            case .hires: return 4
            case .master,.atmos,.dolby,.surround: return 5
        }
    }

    /// Finer rank for winner tie-breaks only (fix166): the
    /// coarse bands above put the master tier and the mixes
    /// in one band, which let a fast official effect tier
    /// tie-win over a custom master tier still resolving.
    /// The coarse `rank` keeps governing goal satisfaction.
    static func fineRank(_ quality: AudioQuality) -> Int {
        switch quality {
            case .standard: return 0
            case .higher: return 10
            case .exhigh: return 20
            case .lossless: return 30
            case .hires: return 40
            case .atmos: return 50
            case .dolby,.surround: return 55
            case .master: return 60
        }
    }

    /// Rank of an LX token / provider label; nil when unjudgeable.
    static func rank(token: String?) -> Int? {
        guard let token,!token.isEmpty else { return nil}
        if let named = LXQualityToken.named(token.lowercased()) {
            if named.token == "192k" { return 1}
            return rank(named.tier)
        }
        if let quality = AudioQuality(lxType: token) { return rank(quality)}
        if let quality = AudioQuality(neteaseLevel: token) { return rank(quality)}
        return nil
    }

    /// The tier a measured bitrate actually serves, for checking a
    /// server-named tier against its file.
    static func tier(forBitrate bitrate: Int) -> AudioQuality? {
        switch bitrate {
            case ..<160_000: return .standard
            case ..<260_000: return .higher
            case ..<500_000: return .exhigh
            case ..<1_500_000: return .lossless
            default: return .hires
        }
    }

    /// Asks a source for each tier and keeps the distinct tiers it
    /// actually serves. A platform that refuses this account
    /// everything throws `CodaChainResolveError.noPermission`.
    static func probe(_ source: any AudioSource, _ query: AudioSourceQuery,
    _ tiers: [AudioQuality]) async throws -> [SourceQualityOption] {
        var options: [SourceQualityOption] = []
        var refusal: String?
        for tier in tiers {
            let stream: AudioSourceStream?
            let askedAt = Date()
            do {
                stream = try await source.resolve(query, quality: tier)
            } catch let miss as AudioSourceMiss {
                if case .noStream(let reason) = miss { refusal = refusal ?? reason}
                if case .noPermission(let reason) = miss { refusal = refusal ?? reason}
                continue
            } catch {
                continue
            }
            guard let stream, let served = stream.quality,!stream.isTrial,
            !options.contains(where: { $0.quality == served}) else { continue}
            // A tier named by the server is checked against its
            // bitrate as well; distinct served tiers only.
            options.append(SourceQualityOption(
            quality: served, token: stream.qualityToken ?? served.lxType,
            title: SourceQualityOption.unifiedTitle(
            quality: served, provider: source.id.platformCode,
            bitrate: stream.bitrate),
            sourceID: source.id, bitrate: stream.bitrate,
            format: stream.format,
            responseTimeMS: Int(Date().timeIntervalSince(askedAt) * 1000)
            ).checked(bitrate: stream.bitrate))
        }
        // Nothing plays and the platform said why: no permission, not "not found".
        if options.isEmpty, let refusal {
            throw CodaChainResolveError.noPermission(source: source.id, reason: refusal)
        }
        return options
    }
}

// MARK: - Recording identity (Coda `RecordingTitle` / `RecordingMatcher`)

/// A song title as catalogs write it, split into what names the song, what
/// names the recording, and what merely annotates it.
///
/// "River Flows in You (你的心河)", "Summer (映画「菊次郎の夏」より)" and
/// "晴天 - 电影《X》插曲" name the same recordings as their bare titles, while
/// "晴天 (Live)" or "晴天 (伴奏)" do not. Only recognised version tags take
/// part in identity; every other bracket or dash suffix is an annotation.
struct RecordingTitle: Hashable, Sendable {
    /// Normalized title with brackets, dash suffixes and featured artists removed.
    let base: String
    /// Canonical recording tags such as "live", "inst", "remix".
    let versions: Set<String>
    /// Normalized annotation segments: translations, sources, featured artists.
    let annotations: [String]

    init(_ raw: String) {
        var outside = ""
        var segments: [String] = []
        var depth = 0
        var current = ""
        for character in raw {
            if Self.openers.contains(character) {
                if depth == 0 { current = ""} else { current.append(character)}
                depth += 1
            } else if Self.closers.contains(character), depth > 0 {
                depth -= 1
                if depth == 0 { segments.append(current)} else { current.append(character)}
            } else if depth > 0 {
                current.append(character)
            } else {
                outside.append(character)
            }
        }
        if depth > 0 { outside += current}
        // "Title - Live", "Title – 电影《X》插曲": a spaced dash starts a suffix.
        if let dash = outside.range(of: #"\s+[-–—－]\s+"#, options:.regularExpression) {
            segments.append(String(outside[dash.upperBound...]))
            outside = String(outside[..<dash.lowerBound])
        }
        if let feat = outside.range(of: #"\s+(feat\.?|ft\.?|featuring)\s+"#,
        options: [.regularExpression,.caseInsensitive]) {
            segments.append(String(outside[feat.lowerBound...]))
            outside = String(outside[..<feat.lowerBound])
        }
        base = RecordingMatcher.normalized(outside)
        var versions = Set<String>()
        var annotations: [String] = []
        for segment in segments {
            let tags = Self.versionTags(in: segment)
            if tags.isEmpty {
                let key = RecordingMatcher.normalized(segment)
                if !key.isEmpty { annotations.append(key)}
            } else {
                versions.formUnion(tags)
            }
        }
        self.versions = versions
        self.annotations = annotations
    }

    private static let openers: Set<Character> = ["(", "（", "[", "【", "〔"]
    private static let closers: Set<Character> = [")", "）", "]", "】", "〕"]

    /// Tags that name a different recording or arrangement, and so different
    /// lyric timing or none at all. Remaster and similar labels are absent on
    /// purpose: the recording and its lyrics stay the same.
    private static let tagPatterns: [(tag: String, pattern: String)] = [
    ("live", #"\blive\b|现场|現場|演唱会|演唱會|音乐会|ライブ"#),
    ("inst", #"伴奏|\binst\b|\binst\.|instrumental|karaoke|off\s*vocal|オフボーカル|纯音乐版|純音樂版|消音"#),
    ("remix", #"remix|\brmx\b|\bmix\b"#),
    ("dj", #"\bdj\b|dj版|慢摇|慢搖"#),
    ("acoustic", #"acoustic|不插电|不插電|unplugged"#),
    ("piano", #"钢琴|鋼琴|piano"#),
    ("guitar", #"吉他|guitar"#),
    ("orchestra", #"交响|交響|orchestra|symphon"#),
    ("female", #"女声|女聲|女生版|female"#),
    ("male", #"男声|男聲|男生版|(?<!fe)\bmale\b"#),
    ("chorus", #"合唱版|对唱版|對唱版|duet"#),
    ("demo", #"\bdemo\b|小样|小樣"#),
    ("cover", #"\bcover\b|翻唱|翻自"#),
    ("speed", #"加速|降速|减速|慢速|倍速|sped\s*up|slowed|nightcore|\d(\.\d+)?\s*x\b"#),
    ("extended", #"extended|加长|加長"#),
    ("edit", #"radio\s*edit|\bedit\b|剪辑版|剪輯版"#),
    ("short", #"tv\s*size|tv版|short\s*ver|片段"#),
    ("lang:yue", #"粤语|粵語"#),
    ("lang:zh", #"国语|國語|普通话|普通話"#),
    ("lang:ja", #"日语版|日語版|日文版|japanese\s*ver"#),
    ("lang:en", #"英文版|英语版|英語版|english\s*ver"#),
    ("lang:ko", #"韩语版|韓語版|韩文版|korean\s*ver"#),
    ]

    static func versionTags(in segment: String) -> Set<String> {
        let text = segment.lowercased()
        return Set(tagPatterns.compactMap { item in
            text.range(of: item.pattern, options:.regularExpression) == nil ? nil : item.tag
        })
    }

    /// Every normalized name this title answers to: its base, its
    /// annotations (often a translation) and the catalog's own aliases.
    func names(aliases: [String] = []) -> Set<String> {
        Set([base] + annotations + aliases.map { RecordingTitle($0).base}).subtracting([""])
    }
}

/// Artist names differ by script across catalogs: Japanese shinjitai
/// ("久石譲" on Netease, "久石让" on QQ Music) is not traditional Chinese, so
/// the Traditional-Simplified transform leaves it alone.
enum RecordingArtistName {
    static func key(_ name: String) -> String {
        String(RecordingMatcher.normalized(name).map { shinjitai[$0] ?? $0})
    }

    /// Every key a credited name answers to: "Taylor Swift (泰勒·斯威夫特)"
    /// is also "Taylor Swift" and "泰勒·斯威夫特".
    static func spellings(of name: String) -> Set<String> {
        var outside = "", inside = ""
        var depth = 0
        for character in name {
            if "(（[【".contains(character) { depth += 1; inside.append(" ") }
            else if ")）]】".contains(character) { depth = max(0, depth - 1) }
            else if depth > 0 { inside.append(character) }
            else { outside.append(character) }
        }
        return Set([name, outside, inside].map(key)).subtracting([""])
    }

    private static let shinjitai: [Character: Character] = [
    "譲": "让", "沢": "泽", "浜": "滨", "広": "广", "歩": "步", "竜": "龙", "桜": "樱",
    "恵": "惠", "斎": "斋", "斉": "齐", "辺": "边", "邉": "边", "渕": "渊", "栄": "荣",
    "亜": "亚", "円": "圆", "駅": "驿", "嶋": "岛", "嶌": "岛", "徳": "德", "瀬": "濑",
    "滝": "泷", "鉄": "铁", "塚": "冢", "剣": "剑", "薫": "薰", "黒": "黑", "涼": "凉",
    "霊": "灵", "聡": "聪", "伝": "传", "継": "继", "続": "续", "対": "对", "単": "单",
    "戦": "战", "鶴": "鹤", "亀": "龟", "髙": "高", "﨑": "崎", "実": "实", "穂": "穗",
    "県": "县", "険": "险", "検": "检", "験": "验", "楽": "乐", "気": "气", "帰": "归",
    "団": "团", "様": "样", "経": "经", "総": "总", "読": "读", "顕": "显", "芸": "艺",
    ]
}

/// The recording being looked for in another catalog, as its own catalog
/// lists it: built once per search and compared with every hit.
struct RecordingTarget: Sendable, Hashable {
    let title: RecordingTitle
    /// The title exactly as written, for the exact-title bonus.
    let rawTitle: String
    /// Every name the song answers to: its base title, its annotations
    /// (often a translation) and the catalog's aliases.
    let names: Set<String>
    /// Every spelling of each credited artist, the main artist first.
    let artists: [Set<String>]
    /// Album title without annotations; empty when unknown.
    let album: String
    /// Seconds; zero when unknown.
    let duration: TimeInterval

    /// `artistAliases[i]` holds the catalog's other names for `artists[i]`.
    init(title: String, artists: [String], album: String, duration: TimeInterval,
    aliases: [String] = [], artistAliases: [Set<String>] = []) {
        self.title = RecordingTitle(title)
        rawTitle = title
        names = self.title.names(aliases: aliases)
        self.artists = RecordingMatcher.targetCredits(artists, aliases: artistAliases)
        self.album = RecordingTitle(album).base
        self.duration = duration.isFinite && duration > 0 ? duration : 0
    }

    /// Cyanic's `Track` carries no catalog alias lists, so the
    /// target is built from the query's own fields; title
    /// annotations still contribute their names.
    init(query: AudioSourceQuery) {
        self.init(title: query.title, artists: query.artists, album: query.album,
        duration: TimeInterval(query.durationMS) / 1000)
    }
}

/// Decides whether a catalog hit is the target's recording, and how close it
/// is. One set of rules for every cross-catalog search.
///
/// Identity is a gate, not a bonus that something else could outweigh: the
/// same base title (or a name the target answers to), exactly the same
/// version tags (Live, 伴奏, Remix, Cover …), the main artist credited and a
/// length within the policy's bound. Among the hits that pass, the score
/// prefers the exact title, the closest length, the same album and the same
/// set of artists.
enum RecordingMatcher {
    /// What differs between looking for a stream and looking for lyrics.
    struct Policy: Sendable {
        /// The widest length difference, in seconds, still taken for the same
        /// recording; short songs get a tighter bound (4%, at least 3 s).
        var durationCap: TimeInterval
        /// A hit without a known length is rejected instead of trusted.
        var requiresDuration: Bool
        /// An instrumental credited under another name ("Yiruma" / "李闰珉")
        /// may still match on the same title and a near-identical length.
        var allowsUncreditedInstrumental: Bool

        /// The wrong version plays the wrong music: nothing beats it.
        static let playback = Policy(durationCap: 5, requiresDuration: true, allowsUncreditedInstrumental: false)
        /// Lyric catalogs often omit lengths and credit instrumentals loosely;
        /// the lyrics' own timing is checked separately.
        static let lyrics = Policy(durationCap: 12, requiresDuration: false, allowsUncreditedInstrumental: true)
    }

    struct TitleMatch: Equatable {
        /// The titles are the same string after normalisation.
        let exact: Bool
        /// The base titles agree, not just an alias or annotation.
        let sameBase: Bool
        /// The hit drops the target's "(Live)"; only a near-identical length proves it.
        let needsDuration: Bool
    }

    // MARK: Text

    /// Case, width, accents, Traditional/Simplified script and punctuation do
    /// not distinguish two titles or names.
    static func normalized(_ text: String) -> String {
        let simplified = text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text
        return simplified.folding(options: [.caseInsensitive,.diacriticInsensitive,.widthInsensitive],
        locale: Locale(identifier: "en_US_POSIX"))
        .filter { $0.isLetter || $0.isNumber}
    }

    /// The artists named in one credit string ("A / B", "A、B", "A & B").
    static func credits(in text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: "/、,，;；&＆"))
        .map { $0.trimmingCharacters(in:.whitespacesAndNewlines)}.filter { !$0.isEmpty}
    }

    /// The target's credits. A catalog without structured credits names every
    /// artist in one string ("汪苏泷 / BY2"): each is credited on its own, and
    /// each still answers to the whole string, so a band such as
    /// "Simon & Garfunkel" written the same way elsewhere matches in full.
    static func targetCredits(_ names: [String], aliases: [Set<String>]) -> [Set<String>] {
        names.enumerated().flatMap { index, name -> [Set<String>] in
            let extra = index < aliases.count ? aliases[index] : []
            let whole = RecordingArtistName.spellings(of: name)
            let parts = credits(in: name)
            guard parts.count > 1 else { return [whole.union(extra)]}
            return parts.map { RecordingArtistName.spellings(of: $0).union(whole).union(extra)}
        }.filter { !$0.isEmpty}
    }

    /// A hit's credits, split only when the whole string is not already one of
    /// the target's artists (band names may contain '&' or '/').
    static func candidateCredits(_ names: [String], target: RecordingTarget) -> [Set<String>] {
        names.flatMap { name -> [Set<String>] in
            let whole = RecordingArtistName.spellings(of: name)
            if target.artists.contains(where: { !$0.isDisjoint(with: whole)}) { return [whole]}
            return credits(in: name).map(RecordingArtistName.spellings(of:))
        }.filter { !$0.isEmpty}
    }

    // MARK: Identity

    /// Whether a catalog title names the target's song and recording: equal
    /// base titles (or one's annotation or the target's alias naming the
    /// other) and exactly the same version tags. Annotations such as
    /// translations or "电视剧《X》插曲" never decide identity; Live, 伴奏 or
    /// Remix always do.
    ///
    /// Catalogs often drop "(Live)" from a live recording's title (Kugou lists
    /// "出现又离开 (Live)" as "出现又离开"). An untagged title may therefore
    /// name a Live target, but only with near-identical length
    /// (`needsDuration`). The reverse, a Live title for a studio target, and
    /// any other missing tag (伴奏 has the original's exact length) still fail.
    static func titleMatch(_ title: String, target: RecordingTarget) -> TitleMatch? {
        let found = RecordingTitle(title), own = target.title
        let untaggedLive = found.versions.isEmpty && own.versions == ["live"]
        guard !found.base.isEmpty, found.versions == own.versions || untaggedLive else { return nil}
        if found.base == own.base {
            return TitleMatch(exact: normalized(title) == normalized(target.rawTitle), sameBase: true,
            needsDuration: untaggedLive)
        }
        return found.names().isDisjoint(with: target.names) ? nil
        : TitleMatch(exact: false, sameBase: false, needsDuration: untaggedLive)
    }

    /// Nil rejects the hit; a higher score is a closer match. `instrumental`
    /// is nil while a lyric provider pre-filters hits whose lyrics are not yet
    /// known. The uncredited-instrumental path scores well below any artist
    /// match.
    static func score(title: String, artists: [String], album: String?, duration: TimeInterval?,
    target: RecordingTarget, policy: Policy, instrumental: Bool? = nil) -> Double? {
        guard let match = titleMatch(title, target: target) else { return nil}
        var score: Double = 40 + (match.exact ? 4 : match.sameBase ? 0 : -4)

        var delta: TimeInterval?
        if let duration, duration.isFinite, duration > 0, target.duration > 0 {
            let difference = abs(duration - target.duration)
            guard difference <= min(policy.durationCap, max(3, target.duration * 0.04)) else { return nil}
            delta = difference
            score += max(0, 18 - difference * 2)
        }
        if policy.requiresDuration, delta == nil { return nil}
        if match.needsDuration {
            guard let delta, delta <= 2 else { return nil}
            score -= 6
        }

        // The same album is the strongest sign of the same release, on a par
        // with the closest length; a different album suggests a compilation,
        // a live album or a re-recording.
        let albumKey = album.map { RecordingTitle($0).base } ?? ""
        if !albumKey.isEmpty,!target.album.isEmpty {
            score += albumKey == target.album ? 20 : -10
        }

        let expected = target.artists
        guard !expected.isEmpty else { return nil}
        let found = candidateCredits(artists, target: target)
        let matched = expected.map { spellings in found.contains { !$0.isDisjoint(with: spellings)}}
        if matched[0] {
            let artistScore = 30 * Double(matched.filter { $0}.count) / Double(expected.count)
            // Extra artists can indicate a different duet or cover recording.
            let extras = found.filter { credit in !expected.contains { !$0.isDisjoint(with: credit)}}.count
            return score + artistScore - min(8, Double(extras) * 4)
        }
        // Sung recordings never take this path, even on the same album:
        // covers reuse titles, lengths and album names.
        guard policy.allowsUncreditedInstrumental, match.sameBase, let delta, delta <= 2,
        instrumental != false else { return nil}
        return score - 15
    }
}

/// Picks the search hit on another platform that is the same recording, with
/// the shared rules (`RecordingMatcher`) under the strict `.playback` policy:
/// playing nothing beats playing the wrong version.
enum AudioSourceTrackMatcher {
    /// The hits of one search page considered. Some platforms rank
    /// covers above the original, which the identity checks turn away.
    static let candidateLimit = 10

    /// The best acceptable candidate, or nil when none passes.
    static func best<Payload>(_ query: AudioSourceQuery,
    in candidates: [AudioSourceCandidate<Payload>]) -> Payload? {
        candidates.prefix(candidateLimit)
        .compactMap { candidate in score(query, candidate).map { (candidate.payload, $0)}}
        .max { $0.1 < $1.1}?.0
    }

    /// Nil rejects the candidate; a higher score is a closer match.
    static func score<Payload>(_ query: AudioSourceQuery,
    _ candidate: AudioSourceCandidate<Payload>) -> Double? {
        RecordingMatcher.score(title: candidate.title, artists: [candidate.artist], album: candidate.album,
        duration: TimeInterval(candidate.durationMS) / 1000,
        target: RecordingTarget(query: query), policy:.playback)
    }

    /// The matched track on another platform, searching the
    /// platform's catalog (Coda `AudioSourceMatchCache.song` over
    /// `PluginManager.searchSongs`, limit 10). Search errors
    /// propagate and are not cached.
    static func searchTrack(_ query: AudioSourceQuery, on platformCode: String) async throws -> Track? {
        if platformCode == query.originCode { return query.track}
        return try await AudioSourceMatchCache.shared.track(platformCode: platformCode, query: query) {
            guard let platform = LXCatalogPlatform(rawValue: platformCode), platform != .aggregate else {
                return []
            }
            return try await LXCatalogService.search(query.keyword, platform: platform, page: 1, limit: 10)
        }
    }

    /// The matched track on another platform, or nil. Goes through
    /// the shared match cache so playback, tier switches and the
    /// quality menu search each platform once.
    static func matchedTrack(_ query: AudioSourceQuery, on platformCode: String) async -> Track? {
        try? await searchTrack(query, on: platformCode)
    }
}

/// The matched track per platform, so playback, tier switches and
/// the quality menu search each platform once (Coda
/// `AudioSourceMatchCache`: a definite answer, match or no
/// match, is kept for ten minutes; errors are not).
actor AudioSourceMatchCache {
    static let shared = AudioSourceMatchCache()
    private static let lifetime: TimeInterval = 10 * 60

    private struct Key: Hashable {
        let platformCode: String
        let playbackKey: String
    }

    private var entries: [Key: (expiry: Date, track: Track?)] = [:]

    func track(platformCode: String, query: AudioSourceQuery,
    search: @Sendable () async throws -> [Track]) async throws -> Track? {
        let key = Key(platformCode: platformCode, playbackKey: query.playbackKey)
        let now = Date()
        if let entry = entries[key], entry.expiry > now { return entry.track}
        let candidates = try await search().map {
            AudioSourceCandidate(title: $0.name,
            artist: $0.artists.map(\.name).joined(separator: " / "),
            album: $0.album.name, durationMS: $0.durationMS, payload: $0)
        }
        let track = AudioSourceTrackMatcher.best(query, in: candidates)
        if entries.count > 300 { entries = entries.filter { $0.value.expiry > now}}
        entries[key] = (now.addingTimeInterval(Self.lifetime), track)
        return track
    }
}

// MARK: - Song IDs for kw / mg / qs (Coda `CustomSourceSongSearch`)

/// Finds a song on the platforms LX Music scripts serve that
/// Cyanic has no session pool for: Kuwo (through its own
/// catalog, anonymously), Migu (through the search LX Music
/// itself uses) and Qishui. Each answer, a match or no match,
/// is kept for a while so playback, downloads and the source
/// list search each platform once.
///
/// Qishui has no catalog search in Cyanic (the platform was
/// deleted; Coda reaches it through a provider plugin), so a
/// qs lookup without the track's own qs ID finds nothing.
actor CodaChainCustomSourceSongSearch {
    static let shared = CodaChainCustomSourceSongSearch()
    private static let lifetime: TimeInterval = 10 * 60

    /// What LX Music's `musicInfo` needs from a platform.
    struct Song: Sendable, Equatable {
        let songmid: String
        var copyrightID: String?
        var albumID: String?
    }

    private struct Key: Hashable {
        let platform: String
        let playbackKey: String
    }

    private var entries: [Key: (expiry: Date, task: Task<Song?, Error>)] = [:]

    func song(platform: String, query: AudioSourceQuery) async throws -> Song? {
        let key = Key(platform: platform, playbackKey: query.playbackKey)
        let now = Date()
        if entries.count > 300 { entries = entries.filter { $0.value.expiry > now}}
        let task: Task<Song?, Error>
        if let entry = entries[key], entry.expiry > now {
            task = entry.task
        } else {
            task = Task {
                switch platform {
                    case "kw": return try await Self.kuwo(query)
                    case "mg": return try await Self.migu(query)
                    default: return nil
                }
            }
            entries[key] = (now.addingTimeInterval(Self.lifetime), task)
        }
        do {
            return try await task.value
        } catch {
            // Errors are transient; only a definite answer is remembered.
            entries[key] = nil
            throw error
        }
    }

    // MARK: Kuwo

    private static func kuwo(_ query: AudioSourceQuery) async throws -> Song? {
        let songs = try await LXCatalogService.search(query.keyword, platform:.kw, page: 1, limit: 10)
        let candidates = songs.compactMap { song -> AudioSourceCandidate<String>? in
            let id = song.sourceMetadata["songmid"] ?? song.sourceMetadata["copyrightId"]
            ?? (song.id > 0 ? String(song.id) : "")
            guard !id.isEmpty else { return nil}
            return AudioSourceCandidate(title: song.name,
            artist: song.artists.map(\.name).joined(separator: " / "),
            album: song.album.name, durationMS: song.durationMS, payload: id)
        }
        return AudioSourceTrackMatcher.best(query, in: candidates).map { Song(songmid: $0)}
    }

    // MARK: Migu

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 10
        return URLSession(configuration: configuration)
    }()

    private static let miguDevice = "963B7AA0D21511ED807EE5846EC87D20"

    /// LX Music's Migu search: the signature is an MD5 over the keyword, two
    /// app constants, the device and the time.
    static func miguSignature(keyword: String, time: String) -> String {
        let text = keyword + "6cdc72a439cef99a3418d2a78aa28c73" + "yyapp2d16148780a1dcc7408e06336b98cfd50" + miguDevice + time
        return Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0)}.joined()
    }

    private static func migu(_ query: AudioSourceQuery) async throws -> Song? {
        let keyword = query.keyword
        guard !keyword.isEmpty else { return nil}
        var components = URLComponents(string: "https://jadeite.migu.cn/music_search/v3/search/searchAll")!
        components.queryItems = [
        .init(name: "isCorrect", value: "0"),.init(name: "isCopyright", value: "1"),
        .init(name: "searchSwitch", value: #"{"song":1,"album":0,"singer":0,"tagSong":1,"mvSong":0,"bestShow":1,"songlist":0,"lyricSong":0}"#),
        .init(name: "pageSize", value: "10"),.init(name: "text", value: keyword),
        .init(name: "pageNo", value: "1"),.init(name: "sort", value: "0"),.init(name: "sid", value: "USS"),
        ]
        // `URLComponents` leaves `+` and `&` inside values alone; the keyword must not.
        components.percentEncodedQuery = components.percentEncodedQuery?
        .replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { return nil}
        let time = String(Int(Date().timeIntervalSince1970 * 1000))
        var request = URLRequest(url: url)
        request.setValue("A_music_3.6.1", forHTTPHeaderField: "uiVersion")
        request.setValue(miguDevice, forHTTPHeaderField: "deviceId")
        request.setValue(time, forHTTPHeaderField: "timestamp")
        request.setValue(miguSignature(keyword: keyword, time: time), forHTTPHeaderField: "sign")
        request.setValue("0146921", forHTTPHeaderField: "channel")
        request.setValue("Mozilla/5.0 (Linux; U; Android 11.0.0; zh-cn; MI 11 Build/OPR1.170623.032) AppleWebKit/534.30 (KHTML, like Gecko) Version/4.0 Mobile Safari/534.30",
        forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode)}) ?? false,
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AudioSourceMiss.noStream(String(localized: "咪咕音乐搜索失败"))
        }
        guard json["code"] as? String == "000000" else {
            throw AudioSourceMiss.noStream(String(localized: "咪咕音乐搜索失败：\(json["info"] as? String ?? "")"))
        }
        return best(query, in: json)
    }

    /// The best match among Migu's search results, which come as groups.
    static func best(_ query: AudioSourceQuery, in json: [String: Any]) -> Song? {
        let groups = (json["songResultData"] as? [String: Any])?["resultList"] as? [[[String: Any]]] ?? []
        let candidates = groups.flatMap { $0}.compactMap { item -> AudioSourceCandidate<Song>? in
            guard let songID = text(item["songId"]), let copyrightID = text(item["copyrightId"]) else { return nil}
            let singers = (item["singerList"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String}
            let seconds = (item["duration"] as? NSNumber)?.intValue ?? Int(text(item["duration"]) ?? "") ?? 0
            return AudioSourceCandidate(title: item["name"] as? String ?? "", artist: singers.joined(separator: " / "),
            album: item["album"] as? String ?? "", durationMS: seconds * 1000,
            payload: Song(songmid: songID, copyrightID: copyrightID, albumID: text(item["albumId"])))
        }
        return AudioSourceTrackMatcher.best(query, in: candidates)
    }

    private static func text(_ value: Any?) -> String? {
        switch value {
            case let value as String: return value.isEmpty ? nil : value
            case let value as NSNumber: return value.stringValue
            default: return nil
        }
    }
}
#endif
