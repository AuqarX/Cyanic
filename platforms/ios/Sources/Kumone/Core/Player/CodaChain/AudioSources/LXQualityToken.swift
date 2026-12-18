#if os(iOS)
import Foundation

// 移植自 Coda 0.1.7 `CustomSource/LXQualityToken.swift`，档位映射到
// Cyanic 的 `AudioQuality`（master / atmos / dolby / surround / hires /
// lossless / exhigh / higher / standard）。
//
// 映射口径（与 Cyanic 现有 `lxType` / `neteaseLevel` 对齐）：
// - Coda `.jyeffect`（高清臻音）→ Cyanic `.atmos`（neteaseLevel 即 jyeffect）
// - Coda `.sky`（沉浸环绕声）→ Cyanic `.surround`（neteaseLevel 即 sky）
// - LX `atmos`（杜比全景声）→ Cyanic `.dolby`；`atmos_plus`（臻品全景声）→ `.atmos`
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
    var title: String {
        guard let brand, !brand.isEmpty else { return tier.sourceDisplayName }
        return "\(tier.sourceDisplayName) · \(brand)"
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
        LXQualityToken("spatial", .surround, kind: .spatial, brand: "空间音频"),
        LXQualityToken("sky", .surround, kind: .spatial, aliasOf: "spatial", brand: "沉浸环绕声"),
        LXQualityToken("atmos", .dolby, kind: .spatial, brand: "杜比全景声"),
        LXQualityToken("atmos_plus", .atmos, kind: .spatial, brand: "臻品全景声"),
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
    /// order. Cyanic 现行口径只有 wy / tx / kg / kw；脚本声明的
    /// mg / qs 能力会被记录但永不提问（无目录匹配层）。
    static let searchablePlatforms = ["wy", "tx", "kg", "kw"]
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
    /// The LX Music user agent script servers expect (Coda `CustomAudioSource.lxUserAgent`).
    static let lxUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 lx-music-mobile/1.0.0"

    // MARK: - Ask order (Coda `CustomAudioSource.token/tokens`, ported)

    /// The ladder token a wanted tier asks at (Coda's `wanted`
    /// mapping): the master tier asks `master` itself — never a
    /// basic-tier ceiling — and the spatial / effect mixes ask
    /// `hires` on the ladder (their own tokens go first).
    static func wantedToken(for quality: AudioQuality) -> String {
        switch quality {
        case .standard: return "128k"
        case .higher: return "192k"
        case .exhigh: return "320k"
        case .lossless: return "flac"
        case .hires, .atmos, .dolby, .surround: return "hires"
        case .master: return "master"
        }
    }

    /// The highest declared token not above the wanted tier; the
    /// lowest when all are above it; the wanted token when the
    /// script lists none. 192k, which few scripts offer, becomes
    /// 320k rather than 128k. Answers in the script's own word
    /// (`spoken`): a script that lists only 24bit is asked 24bit.
    static func token(for quality: AudioQuality, declared: [String]) -> String {
        let spoken = spoken(declared)
        // The effect tier （高清臻音） asks its own token first,
        // as Coda's `.jyeffect` does.
        if quality == .atmos, let effect = spoken["jyeffect"] { return effect }
        if QualityRaceSpatialTiers.contains(quality),
           let spatial = spatialTokens.first(where: { spoken[$0] != nil }) {
            return spoken[spatial]!
        }
        let wanted = wantedToken(for: quality)
        let known = ladder.filter { spoken[$0] != nil }
        guard !known.isEmpty else {
            if wanted == "192k" { return "320k" }
            return basicTokens.contains(wanted) ? wanted : "flac24bit"
        }
        if wanted == "192k", !known.contains(wanted), known.contains("320k") {
            return spoken["320k"]!
        }
        let limit = ladder.firstIndex(of: wanted)!
        return spoken[known.last { ladder.firstIndex(of: $0)! <= limit } ?? known[0]]!
    }

    /// The tier from `token(for:)`, then each tier below it on
    /// the ladder, best first (master heads the sequence); with
    /// the spatial mix wanted, the declared spatial tokens come
    /// first, and with the effect tier wanted, the declared
    /// effect token.
    static func tokens(for quality: AudioQuality, declared: [String],
                       spatial: Bool = false) -> [String] {
        let spoken = spoken(declared)
        if spatial || QualityRaceSpatialTiers.contains(quality) {
            var mixes = spatialTokens.compactMap { spoken[$0] }
            if quality == .atmos, let effect = spoken["jyeffect"], !mixes.contains(effect) {
                mixes.insert(effect, at: 0)
            }
            // A spatial preference rides ahead of the wanted
            // tier's own ladder (master stays master); a
            // spatial tier itself ladders from Hi-Res.
            let restQuality = QualityRaceSpatialTiers.contains(quality) ? AudioQuality.hires : quality
            let rest = tokens(for: restQuality, declared: declared)
            return mixes + rest.filter { !mixes.contains($0) }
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
