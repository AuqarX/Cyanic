import Foundation

/// Per-source circuit breaker for aggregate search legs
/// (build131): three consecutive failures open the circuit
/// for five minutes, then a single half-open probe decides.
/// A rate-limit answer opens it for 30 seconds (the
/// Retry-After ceiling from the feasibility report; the
/// clients do not surface the header itself).
actor AggregateSourceGate {
static let shared = AggregateSourceGate()

private struct State {
var consecutiveFailures = 0
var openUntil: Date?
var probing = false
var rateLimitedOpen = false
}

private var states: [LXCatalogPlatform: State] = [:]

/// Whether a leg may run now. An open circuit rejects
/// until its deadline; the first caller after the
/// deadline becomes the half-open probe.
func allow(_ source: LXCatalogPlatform) -> Bool {
var state = states[source] ?? State()
if let openUntil = state.openUntil {
guard Date() >= openUntil else { return false}
guard !state.probing else { return false}
state.probing = true
states[source] = state
return true
}
return true
}

func recordSuccess(_ source: LXCatalogPlatform) {
states[source] = State()
}

/// Whether the source's open circuit came from a
/// rate-limit answer (so an aggregate that failed
/// only through gate rejections still surfaces
/// rateLimited for UI backoff).
func wasRateLimited(_ source: LXCatalogPlatform) -> Bool {
states[source]?.rateLimitedOpen ?? false
}

/// Releases a half-open probe whose leg was cancelled
/// before it could record success/failure; without
/// this the probe flag stuck true and the source
/// stayed open forever.
func releaseProbe(_ source: LXCatalogPlatform) {
var state = states[source] ?? State()
state.probing = false
states[source] = state
}

func recordFailure(_ source: LXCatalogPlatform, rateLimited: Bool) {
var state = states[source] ?? State()
state.probing = false
if rateLimited {
state.openUntil = Date().addingTimeInterval(30)
state.consecutiveFailures = 0
state.rateLimitedOpen = true
} else {
state.rateLimitedOpen = false
state.consecutiveFailures += 1
if state.consecutiveFailures >= 3 {
state.openUntil = Date().addingTimeInterval(300)
state.consecutiveFailures = 0
}
}
states[source] = state
}
}

/// Aggregate (multi-platform) search: parallel legs with
/// per-source timeout and circuit breaking, cross-source
/// deduplication, and original-artist-first ranking
/// (build131). NetEase keeps a longer leg budget: the
/// plugin search leg may legitimately wait out a 405
/// backoff inside the call; the other legs time out at 4s.
enum AggregateSearchService {
struct SongOutcome: Sendable {
var tracks: [Track] = []
var failures = 0
var rateLimited = false
var attempted = 0
/// True when at least one leg returned a full page,
/// so a next aggregate page may hold more recordings
/// even after dedupe shrinks this page below limit.
var hasMoreLegs = false
}

struct PlaylistOutcome: Sendable {
var playlists: [LXPlaylistSummary] = []
var failures = 0
var rateLimited = false
var attempted = 0
var hasMoreLegs = false
}

/// Legs participating in this round (stage 4): wy/tx
/// join only when their plugin is enabled — a leg
/// without a plugin would hard-fail every round and
/// poison the empty-result contract (failures > 0 on a
/// genuine no-match). kg/kw are built-in search
/// sources and always join. The per-source circuit
/// breaker still gates each leg.
private static func activeLegs() async -> [LXCatalogPlatform] {
await MainActor.run {
LXCatalogPlatform.aggregateLegs.filter { $0.isPluginAvailable }
}
}

// MARK: - Songs

static func searchSongs(keyword: String, page: Int, limit: Int) async -> SongOutcome {
let legs = await activeLegs()
var outcome = SongOutcome()
var perLeg: [(source: LXCatalogPlatform, tracks: [Track])] = []

await withTaskGroup(of: (LXCatalogPlatform, [Track]?, Bool).self) { group in
for leg in legs {
group.addTask {
guard await AggregateSourceGate.shared.allow(leg) else {
let limited = await AggregateSourceGate.shared.wasRateLimited(leg)
return (leg, nil, limited)
}
do {
let budget: Double = leg == .wy ? 15 : 4
let result = try await withTimeout(budget) {
try await LXCatalogService.searchWithTotal(
keyword, platform: leg, page: page, limit: limit)
}
await AggregateSourceGate.shared.recordSuccess(leg)
return (leg, result.tracks, false)
} catch is CancellationError {
await AggregateSourceGate.shared.releaseProbe(leg)
return (leg, nil, false)
} catch let error as URLError where error.code == .cancelled {
await AggregateSourceGate.shared.releaseProbe(leg)
return (leg, nil, false)
} catch {
let limited = LXCatalogService.isRateLimited(error)
await AggregateSourceGate.shared.recordFailure(leg, rateLimited: limited)
return (leg, nil, limited)
}
}
}
for await (leg, tracks, limited) in group {
outcome.attempted += 1
if let tracks {
perLeg.append((leg, tracks))
} else {
outcome.failures += 1
outcome.rateLimited = outcome.rateLimited || limited
}
}
}

outcome.hasMoreLegs = perLeg.contains { leg, tracks in
tracks.count >= min(limit, leg == .tx ? 50 : limit)
}
outcome.tracks = Array(
mergeAndRankSongs(perLeg: perLeg, keyword: keyword).prefix(limit))
return outcome
}

/// Dedupe by normalized title + primary artist + duration
/// proximity (±3s); the representative is the
/// best-ranked (playable-first) copy, alternate sources
/// are recorded in metadata. (The ISRC strong key was
/// removed in build132: Deezer was its only writer.)
static func mergeAndRankSongs(
perLeg: [(source: LXCatalogPlatform, tracks: [Track])],
keyword: String
) -> [Track] {
var groups: [[Track]] = []
var groupIndexByKey: [String: [Int]] = [:]

for (_, tracks) in perLeg {
for track in tracks {
let key = dedupeKey(for: track)
var placed = false
for index in groupIndexByKey[key] ?? [] {
if durationsCompatible(groups[index][0], track) {
groups[index].append(track)
placed = true
break
}
}
if !placed {
let index = groups.count
groups.append([track])
groupIndexByKey[key, default: []].append(index)
}
}
}

// Consensus bonus (empirical, 2026-12-17): with a
// title-only query every exact-title cover ties the
// original on title score; the original recording is
// the one several platforms agree on, covers are
// single-source. Distinct-source count breaks the tie
// toward the original without needing the artist in
// the query.
let rankedRepresentatives: [(track: Track, score: Int)] = groups.map { group in
let ranked = group.sorted {
songScore($0, keyword: keyword) > songScore($1, keyword: keyword)
}
var best = ranked[0]
let sources = Array(Set(group.compactMap { track -> String? in
track.source ?? track.sourceMetadata["source"]
})).sorted()
if sources.count > 1 {
best.sourceMetadata["aggregate.sources"] = sources.joined(separator: ",")
}
// Keep the alternates' platform IDs on the representative
// (F5): the lock-screen dynamic-cover resolver cross-checks
// them, so a Kugou representative of a song QQ published a
// dynamic cover for still resolves the real cover instead
// of synthesizing. IDs only — playback identity stays the
// representative's.
if let wyAlternate = ranked.first(where: {
($0.source ?? $0.sourceMetadata["source"]) == "wy"
}) {
let wyID = Int(wyAlternate.sourceMetadata["songmid"] ?? "") ?? wyAlternate.id
if wyID > 0 {
best.sourceMetadata["aggregate.wyId"] = String(wyID)
}
}
if let txAlternate = ranked.first(where: {
($0.source ?? $0.sourceMetadata["source"]) == "tx"
}), let txMid = txAlternate.sourceMetadata["songmid"],
!txMid.isEmpty {
best.sourceMetadata["aggregate.txMid"] = txMid
// Plugin QQ rows stamp the album mid as albumId
// (the bridge shape); LXCatalogService aliases it
// to albumMid, and this fallback covers rows that
// arrive through other routes.
if let txAlbumMid = txAlternate.sourceMetadata["albumMid"] ?? txAlternate.sourceMetadata["albumId"],
!txAlbumMid.isEmpty {
best.sourceMetadata["aggregate.txAlbumMid"] = txAlbumMid
}
}
let consensus = min(max(sources.count - 1, 0) * 8, 40)
return (best, songScore(best, keyword: keyword) + consensus)
}

return rankedRepresentatives.sorted { $0.score > $1.score }.map(\.track)
}

static func dedupeKey(for track: Track) -> String {
let title = normalized(track.name)
let artist = normalized(track.artists.first?.name ?? track.artistNames)
return "\(title)|\(artist)"
}

static func durationsCompatible(_ lhs: Track, _ rhs: Track) -> Bool {
guard lhs.durationMS > 0, rhs.durationMS > 0 else { return true}
// ±3s (empirical, 2026-12-17): platforms disagree by
// up to ~3s on the same recording's duration (299s vs
// 302s for 发如雪); a ±2s bucket split it into two
// aggregate rows.
return abs(lhs.durationMS - rhs.durationMS) <= 3_000
}

/// Original-artist-first score: exact title/artist match
/// dominates, playable sources beat preview-only ones,
/// covers / live / accompaniment markers are demoted.
static func songScore(_ track: Track, keyword: String) -> Int {
let query = normalized(keyword)
let title = normalized(track.name)
let artists = track.artists.map { normalized($0.name)}
var score = 0

if !query.isEmpty {
if title == query { score += 120}
else if title.contains(query) { score += 70}
else if query.contains(title), !title.isEmpty { score += 45}
if artists.contains(query) { score += 110}
else if artists.contains(where: {!$0.isEmpty && query.contains($0)}) { score += 60}
let tokens = keyword.split(whereSeparator: { $0.isWhitespace})
.map { normalized(String($0))}
.filter {!$0.isEmpty}
for token in tokens {
if title.contains(token) { score += 18}
if artists.contains(where: { $0.contains(token)}) { score += 18}
}
}

let source = LXCatalogPlatform(
rawValue: (track.source ?? track.sourceMetadata["source"] ?? "")
.lowercased())
if let source {
if source.isPlayableSource { score += 30}
score += sourcePriority(source)
}
// Legacy preview-only rows (removed am/dz sources,
// build132) still rank below full-track copies when
// they surface from stored data.
if track.sourceMetadata["previewOnly"] == "1" { score -= 30}
if track.durationMS > 0 { score += 5}
if track.isVIP { score -= 5}

let rawTitle = track.name.lowercased()
for marker in ["伴奏", "钢琴版", "翻唱", "cover", "instrumental"] {
if rawTitle.contains(marker) { score -= 45}
}
if rawTitle.contains("live") || track.name.contains("现场") { score -= 25}
if rawTitle.contains("remix") { score -= 12}
return score
}

private static func sourcePriority(_ source: LXCatalogPlatform) -> Int {
switch source {
case .wy: return 6
case .tx: return 5
case .kg: return 4
case .kw: return 3
case .qs: return 2
case .aggregate: return 0
}
}

// MARK: - Artists

static func searchArtists(keyword: String, limit: Int) async -> [LXCatalogService.LXArtistSummary] {
var merged: [LXCatalogService.LXArtistSummary] = []
await withTaskGroup(of: [LXCatalogService.LXArtistSummary].self) { group in
for leg in await activeLegs() {
group.addTask {
guard await AggregateSourceGate.shared.allow(leg) else { return []}
let budget: Double = leg == .wy ? 15 : 4
do {
let result = try await withTimeout(budget) {
await LXCatalogService.searchArtistsSingleSource(
keyword, platform: leg, limit: limit)
}
if result.success {
await AggregateSourceGate.shared.recordSuccess(leg)
return result.artists
}
// SingleSource swallows CancellationError into
// success=false; a superseded search must not
// count as a source failure (build131 P1-C).
if Task.isCancelled {
await AggregateSourceGate.shared.releaseProbe(leg)
return []
}
await AggregateSourceGate.shared.recordFailure(leg, rateLimited: false)
return []
} catch is CancellationError {
await AggregateSourceGate.shared.releaseProbe(leg)
return []
} catch let error as URLError where error.code == .cancelled {
await AggregateSourceGate.shared.releaseProbe(leg)
return []
} catch {
if Task.isCancelled {
await AggregateSourceGate.shared.releaseProbe(leg)
return []
}
await AggregateSourceGate.shared.recordFailure(leg, rateLimited: false)
return []
}
}
}
for await artists in group {
merged.append(contentsOf: artists)
}
}
var seen = Set<String>()
let unique = merged.filter { seen.insert("\($0.source.rawValue)|\($0.id)").inserted}
let query = normalized(keyword)
let sorted = unique.sorted { lhs, rhs in
let lhsExact = normalized(lhs.name) == query
let rhsExact = normalized(rhs.name) == query
if lhsExact != rhsExact { return lhsExact}
return sourcePriority(lhs.source) > sourcePriority(rhs.source)
}
return Array(sorted.prefix(limit))
}

// MARK: - Albums

static func searchAlbums(keyword: String, page: Int, limit: Int) async -> [LXCatalogService.LXArtistAlbum] {
var merged: [LXCatalogService.LXArtistAlbum] = []
await withTaskGroup(of: [LXCatalogService.LXArtistAlbum].self) { group in
for leg in await activeLegs() {
group.addTask {
guard await AggregateSourceGate.shared.allow(leg) else { return []}
let budget: Double = leg == .wy ? 15 : 4
do {
let result = try await withTimeout(budget) {
await LXCatalogService.searchAlbumsSingleSource(
keyword, platform: leg, page: page, limit: limit)
}
if result.success {
await AggregateSourceGate.shared.recordSuccess(leg)
return result.albums
}
// SingleSource swallows CancellationError into
// success=false; a superseded search must not
// count as a source failure (build131 P1-C).
if Task.isCancelled {
await AggregateSourceGate.shared.releaseProbe(leg)
return []
}
await AggregateSourceGate.shared.recordFailure(leg, rateLimited: false)
return []
} catch is CancellationError {
await AggregateSourceGate.shared.releaseProbe(leg)
return []
} catch let error as URLError where error.code == .cancelled {
await AggregateSourceGate.shared.releaseProbe(leg)
return []
} catch {
if Task.isCancelled {
await AggregateSourceGate.shared.releaseProbe(leg)
return []
}
await AggregateSourceGate.shared.recordFailure(leg, rateLimited: false)
return []
}
}
}
for await albums in group {
merged.append(contentsOf: albums)
}
}
var groups: [String: LXCatalogService.LXArtistAlbum] = [:]
for album in merged {
let key = "\(normalized(album.name))|\(normalized(album.artistName))"
if let existing = groups[key] {
if sourcePriority(album.source) > sourcePriority(existing.source) {
groups[key] = album
}
} else {
groups[key] = album
}
}
let query = normalized(keyword)
let sorted = groups.values.sorted { lhs, rhs in
let lhsExact = normalized(lhs.name) == query
let rhsExact = normalized(rhs.name) == query
if lhsExact != rhsExact { return lhsExact}
return sourcePriority(lhs.source) > sourcePriority(rhs.source)
}
return Array(sorted.prefix(limit))
}

// MARK: - Playlists

static func searchSonglists(keyword: String, page: Int, limit: Int) async -> PlaylistOutcome {
var outcome = PlaylistOutcome()
var merged: [LXPlaylistSummary] = []
await withTaskGroup(of: ([LXPlaylistSummary]?, Bool).self) { group in
for leg in await activeLegs() {
group.addTask {
guard await AggregateSourceGate.shared.allow(leg) else {
return (nil, false)
}
do {
let budget: Double = leg == .wy ? 15 : 4
let result = try await withTimeout(budget) {
try await LXCatalogService.searchSonglistsSingleSource(
keyword, platform: leg, page: page, limit: limit)
}
await AggregateSourceGate.shared.recordSuccess(leg)
return (result.playlists, false)
} catch is CancellationError {
await AggregateSourceGate.shared.releaseProbe(leg)
return (nil, false)
} catch let error as URLError where error.code == .cancelled {
await AggregateSourceGate.shared.releaseProbe(leg)
return (nil, false)
} catch {
let limited = LXCatalogService.isRateLimited(error)
await AggregateSourceGate.shared.recordFailure(leg, rateLimited: limited)
return (nil, limited)
}
}
}
for await (playlists, limited) in group {
outcome.attempted += 1
if let playlists {
if playlists.count >= limit { outcome.hasMoreLegs = true }
merged.append(contentsOf: playlists)
} else {
outcome.failures += 1
outcome.rateLimited = outcome.rateLimited || limited
}
}
}
var seen = Set<String>()
let deduped = merged.filter {
seen.insert("\(normalized($0.name))|\(normalized($0.author ?? ""))").inserted
}.sorted { lhs, rhs in
let query = normalized(keyword)
let lhsExact = normalized(lhs.name) == query
let rhsExact = normalized(rhs.name) == query
if lhsExact != rhsExact { return lhsExact}
return lhs.playCount > rhs.playCount
}
outcome.playlists = Array(deduped.prefix(limit))
return outcome
}

// MARK: - Normalization

/// Search normalization: Traditional→Simplified, strip
/// feat. tails and parenthetical notes, fold case and
/// diacritics, drop punctuation and spaces.
static func normalized(_ value: String) -> String {
var text = value
if let simplified = text.applyingTransform(
StringTransform(rawValue: "Hant-Hans"), reverse: false) {
text = simplified
}
text = text.lowercased()
for marker in ["feat.", "feat ", "ft.", "featuring"] {
if let range = text.range(of: marker) {
text = String(text[..<range.lowerBound])
}
}
var stripped = ""
var depth = 0
for character in text {
if character == "(" || character == "（" || character == "[" {
depth += 1
continue
}
if character == ")" || character == "）" || character == "]" {
depth = max(0, depth - 1)
continue
}
if depth == 0 { stripped.append(character)}
}
return stripped
.folding(options: [.diacriticInsensitive], locale: .current)
.filter { $0.isLetter || $0.isNumber}
}

// MARK: - Timeout

static func withTimeout<T: Sendable>(
_ seconds: Double,
operation: @escaping @Sendable () async throws -> T
) async throws -> T {
try await withThrowingTaskGroup(of: T.self) { group in
group.addTask { try await operation()}
group.addTask {
try await Task.sleep(for: .seconds(seconds))
throw LXCatalogError.unavailable
}
guard let result = try await group.next() else {
throw LXCatalogError.unavailable
}
group.cancelAll()
return result
}
}
}
