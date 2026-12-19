#if os(iOS)
import Foundation

// 移植自 Coda 0.1.7 `CustomSource/LXQualityToken.swift`，档位映射到
// Cyanic 的 `AudioQuality`（master / atmos / dolby / surround / hires /
// lossless / exhigh / higher / standard）。
//
// 映射口径（与 Cyanic 现有 `lxType` / `neteaseLevel` 对齐）：
// - Coda `.jyeffect`（高清臻音）→ Cyanic `.atmos`（neteaseLevel 即 jyeffect）
// - Coda `.sky`（全景声）→ Cyanic `.surround`（neteaseLevel 即 sky）；
//   LX `atmos` / `atmos_plus` 与 Coda 一致同归 `.sky`，即 Cyanic `.surround`
//   （文件读出的声道/容器决定最终标注，见 `labelled`）
// - Coda `.jymaster` → Cyanic `.master`
//
// 脚本用自己的词命名档位（jymaster、24bit 等）：别名只在脚本未列出
// 本名时顶替，提问永远用脚本自己的词（`spoken`）。

/// What CodaChain knows of each quality token an LX script may list:
/// the tier it asks for, what kind of tier that is, and the name the
/// source list shows.
struct LXQualityToken: Sendable, Equatable {
    enum Kind: Sendable {
        /// A step on the ladder a request walks down.
        case ladder
        /// A spatial mix: another version of the song, asked for only when wanted.
        case spatial
        /// An effect version （高清臻音）, likewise.
        case effect
    }

    let token: String
    let tier: AudioQuality
    let kind: Kind
    /// The LX token this one is another name for.
    let aliasOf: String?
    /// Beside the tier's unified name, to tell tokens of one tier apart.
    let brand: String?

    init(_ token: String, _ tier: AudioQuality, kind: Kind = .ladder,
         aliasOf: String? = nil, brand: String? = nil) {
        self.token = token
        self.tier = tier
        self.kind = kind
        self.aliasOf = aliasOf
        self.brand = brand
    }

    /// The LX token it stands for: itself, or the one it is an alias of.
    var canonical: String { aliasOf ?? token }
    /// Coda `AudioQualityOption.branded(tier.displayName, brand)`:
    /// the tier's unified name, with the brand in parentheses.
    var title: String {
        let name: String
        switch tier {
        case .surround, .dolby: name = "全景声"
        case .atmos: name = "高清臻音"
        case .master: name = "母带"
        default: name = tier.unifiedName
        }
        guard let brand, !brand.isEmpty else { return name }
        return "\(name)（\(brand)）"
    }

    /// Every token CodaChain understands, from lowest to highest as
    /// the source list orders them (it shows them highest first).
    static let all: [LXQualityToken] = [
        LXQualityToken("128k", .standard),
        LXQualityToken("192k", .higher),
        LXQualityToken("320k", .exhigh),
        LXQualityToken("flac", .lossless),
        // LX's original top tier: a 24-bit file, beside the later hires.
        LXQualityToken("flac24bit", .hires, brand: "24bit"),
        LXQualityToken("24bit", .hires, aliasOf: "flac24bit", brand: "24bit"),
        LXQualityToken("hires", .hires),
        LXQualityToken("jyeffect", .atmos, kind: .effect),
        // Scripts that list these map them to anything from a surround
        // file to plain lossless: the file read decides the label.
        // `sky` is its own token, not an alias of `spatial` (Coda
        // `LXQualityToken.all`): a script listing both is asked for
        // each in its own word.
        LXQualityToken("spatial", .surround, kind: .spatial, brand: "空间音频"),
        LXQualityToken("sky", .surround, kind: .spatial, brand: "沉浸环绕声"),
        LXQualityToken("atmos", .surround, kind: .spatial, brand: "杜比全景声"),
        LXQualityToken("atmos_plus", .surround, kind: .spatial, brand: "臻品全景声"),
        LXQualityToken("master", .master),
        LXQualityToken("jymaster", .master, aliasOf: "master"),
    ]

    private static let byToken = Dictionary(
        uniqueKeysWithValues: all.map { ($0.token, $0) })

    static func named(_ token: String) -> LXQualityToken? { byToken[token] }

    /// The tokens a script's list stands for, lowest first: each LX
    /// token once, in the script's own word for it — the token itself
    /// when listed, else an alias it lists. Tokens CodaChain does not
    /// know are left out.
    static func effective(_ declared: [String]) -> [String] {
        all.filter { entry in
            guard declared.contains(entry.token) else { return false }
            guard let target = entry.aliasOf else { return true }
            // An alias only where neither the token nor an earlier
            // alias of it is listed.
            return !declared.contains(target)
                && !all.contains {
                    $0.aliasOf == target && $0.token != entry.token
                        && declared.contains($0.token)
                        && all.firstIndex(of: $0)! < all.firstIndex(of: entry)!
                }
        }.map(\.token)
    }

    /// The script's word for each LX token it lists, by LX token.
    static func spoken(_ declared: [String]) -> [String: String] {
        Dictionary(uniqueKeysWithValues:
            effective(declared).map { (named($0)!.canonical, $0) })
    }

    /// Tokens a script lists that CodaChain does not understand.
    static func unknown(_ declared: [String]) -> [String] {
        declared.filter { byToken[$0] == nil }
    }

    // MARK: - Ask order (Coda `CustomAudioSource` constants)

    /// Platforms CodaChain can supply a song ID for, in fallback
    /// order: every platform LX Music scripts serve (Coda
    /// `CustomAudioSource.searchablePlatforms`). This is the LX
    /// parse core's platform set, not Cyanic's account-platform
    /// set: mg / qs entries are asked with song IDs found by
    /// search (`CodaChainCustomSourceSongSearch`), never through
    /// a platform account.
    static let searchablePlatforms = ["wy", "tx", "kg", "kw", "mg", "qs"]
    /// Every quality token CodaChain understands, from lowest to
    /// highest, LX Music's own and the aliases scripts use (Coda
    /// `CustomAudioSource.tokenOrder`).
    static let tokenOrder = all.map(\.token)
    /// The LX tokens a step down walks through: the spatial mixes are
    /// a different version of the song, asked for only when wanted.
    static let ladder = ["128k", "192k", "320k", "flac", "flac24bit", "hires", "master"]
    /// The spatial mixes, the newer and better known first, tried
    /// before the ladder when the spatial mix is wanted.
    static let spatialTokens = ["atmos_plus", "atmos", "sky", "spatial"]
    /// What a script that lists no tokens is asked for: LX's basic four.
    static let basicTokens = ["128k", "320k", "flac", "flac24bit"]
    /// Streams below this are previews or placeholders, not the track.
    static let minimumBitrate: Double = 96_000
    /// The browser LX Music presents itself as when it fetches
    /// audio; some audio servers answer browsers only (Coda
    /// `CustomAudioSource.lxUserAgent`, verbatim).
    static let lxUserAgent = "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/69.0.3497.100 Safari/537.36"

    // MARK: - Ask order (Coda `CustomAudioSource.token/tokens`, ported)

    /// Cyanic's tiers split Coda's `.sky` / `.jyeffect` pair
    /// three ways: `.surround` and `.dolby` are the spatial
    /// stops (Coda `.sky`), `.atmos` is the effect tier
    /// （高清臻音， Coda `.jyeffect`). The ask order below is
    /// Coda's `token` / `tokens` with that mapping: a spatial
    /// stop asks the spatial mixes first, the effect tier asks
    /// its own token first, and neither list carries the other
    /// kind's tokens.
    private static func isSpatialStop(_ quality: AudioQuality) -> Bool {
        quality == .surround || quality == .dolby
    }

    /// The highest declared token not above the wanted tier; the
    /// lowest when all are above it; the wanted token when the
    /// script lists none. 192k, which few scripts offer, becomes
    /// 320k rather than 128k. Answers in the script's own word
    /// (`spoken`): a script that lists only 24bit is asked 24bit.
    static func token(for quality: AudioQuality, declared: [String]) -> String {
        let spoken = spoken(declared)
        if isSpatialStop(quality), let spatial = spatialTokens.first(where: { spoken[$0] != nil }) {
            return spoken[spatial]!
        }
        if quality == .atmos, let effect = spoken["jyeffect"] { return effect }
        let wanted: String
        switch quality {
        case .standard: wanted = "128k"
        case .higher: wanted = "192k"
        case .exhigh: wanted = "320k"
        case .lossless: wanted = "flac"
        case .hires, .atmos, .dolby, .surround: wanted = "hires"
        case .master: wanted = "master"
        }
        let known = ladder.filter { spoken[$0] != nil }
        guard !known.isEmpty else {
            // A script that lists nothing is asked in LX's basic terms.
            if wanted == "192k" { return "320k" }
            return basicTokens.contains(wanted) ? wanted : "flac24bit"
        }
        if wanted == "192k", !known.contains(wanted), known.contains("320k") {
            return spoken["320k"]!
        }
        let limit = ladder.firstIndex(of: wanted)!
        return spoken[known.last { ladder.firstIndex(of: $0)! <= limit } ?? known[0]]!
    }

    /// The tier from `token`, then each tier below it on the
    /// ladder; with the spatial mix wanted, the declared spatial
    /// tokens come first, and with the effect tier wanted, the
    /// declared effect token.
    static func tokens(for quality: AudioQuality, declared: [String],
                       spatial: Bool = false) -> [String] {
        let spoken = spoken(declared)
        if spatial || isSpatialStop(quality) {
            let mixes = spatialTokens.compactMap { spoken[$0] }
            let rest = tokens(for: isSpatialStop(quality) ? .hires : quality, declared: declared)
            return mixes + rest.filter { !mixes.contains($0) }
        }
        if quality == .atmos, let effect = spoken["jyeffect"] {
            return [effect] + tokens(for: .hires, declared: declared).filter { $0 != effect }
        }
        let first = token(for: quality, declared: declared)
        let available = declared.isEmpty ? basicTokens : ladder.compactMap { spoken[$0] }
        let rung = { (token: String) in
            ladder.firstIndex(of: named(token)?.canonical ?? token)
        }
        guard let limit = rung(first) else { return [first] }
        return [first] + available.filter { rung($0)! < limit }.reversed()
    }
}
#endif
