import Foundation

/// YouTube Music 目录客户端（#131 聚合搜索补腿，用户
/// 2026-12-17 16:30 改定并入本轮）。
///
/// 走 Innertube 未登录接口（music.youtube.com/youtubei/v1，
/// WEB_REMIX 客户端上下文），无凭证。2026-12-17 云端出口
/// 实测结论：
/// - 搜索四类（歌曲/音乐人/专辑/歌单）未登录可用，中文库
/// 以官方频道与专辑关联行居多；响应无 continuation，
/// 单页约 20 行，分页如实耗尽（与 Apple Music 同口径）。
/// - 专辑（MPREb_）、歌手（UC…）、歌单（VLPL…）browse
/// 未登录可得曲目行；歌词走 next→MPLYt browse，未登录
/// 返回纯文本（无时间戳）。
/// - player 取流在云端出口被 LOGIN_REQUIRED / UNPLAYABLE
/// 墙挡下（PO token 军备竞赛）；取流尽力而为，失败由
/// 上层回退跨平台匹配，不重试轰炸。
/// - 大陆真机网络通常不可直达：全部入口先过可达性探针
/// （结果缓存 30 分钟），探针失败整腿静默关闭，属预期
/// 行为而非故障。
enum YouTubeMusicCatalogClient {
private static let session: URLSession = {
let configuration = URLSessionConfiguration.ephemeral
configuration.timeoutIntervalForRequest = 15
configuration.timeoutIntervalForResource = 20
return URLSession(configuration: configuration)
}()

private static let base = "https://music.youtube.com/youtubei/v1/"
private static let userAgent =
"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
+ "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

/// 搜索过滤参数（Innertube 固定编码，2026-12-17 实测）。
private enum SearchFilter {
static let songs = "EgWKAQIIAWoMEAMQBBAJEAoQBRAV"
static let artists = "EgWKAQIgAWoMEAMQBBAJEAoQBRAV"
static let albums = "EgWKAQIYAWoMEAMQBBAJEAoQBRAV"
static let playlists = "EgWKAQIoAWoMEAMQBBAJEAoQBRAV"
}

// MARK: - Reachability probe

/// 可达性探针（30 分钟缓存）：一次最小搜索请求证明
/// Innertube 可达且信封可解析。聚合层据此决定本腿
/// 是否参与；单源搜索在探针失败时如实报不可用。
static func probeReachable() async -> Bool {
await YTMReachabilityProbe.shared.reachable()
}

private actor YTMReachabilityProbe {
static let shared = YTMReachabilityProbe()
private var cached: (reachable: Bool, expiresAt: Date)?

private var inFlight: Task<Bool, Never>?

func reachable() async -> Bool {
if let cached, Date() < cached.expiresAt {
return cached.reachable
}
if let inFlight {
return await inFlight.value
}
let task = Task { await YouTubeMusicCatalogClient.runProbe()}
inFlight = task
let ok = await task.value
inFlight = nil
// Positive results hold 30 minutes; failures retry
// after 5 so a network change (e.g. VPN on) is
// picked up without an app restart.
cached = (ok, Date().addingTimeInterval(ok ? 30 * 60 : 5 * 60))
return ok
}
}

private static func runProbe() async -> Bool {
do {
_ = try await postJSON(
path: "search",
payload: searchPayload(query: "周杰伦", params: SearchFilter.songs),
timeout: 4)
return true
} catch {
return false
}
}

private static func requireReachable() async throws {
guard await probeReachable() else { throw LXCatalogError.unavailable}
}

// MARK: - Search

/// 单曲搜索。Innertube 未登录响应无 continuation，
/// page>1 如实回空页；无官方 total（恒 nil）。
static func searchSongs(keyword: String, page: Int, limit: Int)
async throws -> (tracks: [Track], total: Int?) {
let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
guard !keyword.isEmpty else { return ([], nil)}
guard page <= 1 else { return ([], nil)}
try await requireReachable()
let root = try await postJSON(
path: "search",
payload: searchPayload(query: keyword, params: SearchFilter.songs))
let rows = listRows(in: root)
let tracks = rows.compactMap { track(from: $0, fallbackAlbum: nil)}
return (Array(tracks.prefix(max(limit, 1))), nil)
}

static func searchArtists(keyword: String, limit: Int)
async throws -> [LXCatalogService.LXArtistSummary] {
let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
guard !keyword.isEmpty else { return []}
try await requireReachable()
let root = try await postJSON(
path: "search",
payload: searchPayload(query: keyword, params: SearchFilter.artists))
var seen = Set<String>()
var output: [LXCatalogService.LXArtistSummary] = []
for row in listRows(in: root) {
guard let browseID = browseID(in: row, pageType: "MUSIC_PAGE_TYPE_ARTIST")
?? browseID(in: row, pageType: nil),
browseID.hasPrefix("UC"),
seen.insert(browseID).inserted else { continue}
let name = columnText(row, index: 0)
guard !name.isEmpty else { continue}
output.append(LXCatalogService.LXArtistSummary(
id: browseID, name: name,
avatarURL: thumbnailURL(in: row), source: .ytm))
}
return Array(output.prefix(max(limit, 1)))
}

static func searchAlbums(keyword: String, page: Int, limit: Int)
async throws -> (albums: [LXCatalogService.LXArtistAlbum], total: Int?) {
let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
guard !keyword.isEmpty else { return ([], nil)}
guard page <= 1 else { return ([], nil)}
try await requireReachable()
let root = try await postJSON(
path: "search",
payload: searchPayload(query: keyword, params: SearchFilter.albums))
var seen = Set<String>()
var output: [LXCatalogService.LXArtistAlbum] = []
for row in listRows(in: root) {
guard let albumID = browseID(in: row, pageType: "MUSIC_PAGE_TYPE_ALBUM"),
seen.insert(albumID).inserted else { continue}
let name = columnText(row, index: 0)
guard !name.isEmpty else { continue}
// 第二列形如「专辑 • 周杰倫 • 2004年」。
let detail = columnText(row, index: 1)
let parts = detail.split(separator: "•").map {
$0.trimmingCharacters(in: .whitespaces)
}
output.append(LXCatalogService.LXArtistAlbum(
id: albumID, name: name,
coverURL: thumbnailURL(in: row),
songCount: nil,
artistName: parts.count > 1 ? parts[1] : "",
source: .ytm,
typeText: parts.first))
}
return (Array(output.prefix(max(limit, 1))), nil)
}

static func searchSonglists(keyword: String, page: Int, limit: Int)
async throws -> (playlists: [LXPlaylistSummary], total: Int?) {
let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
guard !keyword.isEmpty else { return ([], nil)}
guard page <= 1 else { return ([], nil)}
try await requireReachable()
let root = try await postJSON(
path: "search",
payload: searchPayload(query: keyword, params: SearchFilter.playlists))
var seen = Set<String>()
var output: [LXPlaylistSummary] = []
for row in listRows(in: root) {
guard let rawID = browseID(in: row, pageType: "MUSIC_PAGE_TYPE_PLAYLIST")
?? browseID(in: row, pageType: nil),
rawID.hasPrefix("VL") || rawID.hasPrefix("PL") || rawID.hasPrefix("OLAK"),
seen.insert(rawID).inserted else { continue}
let playlistID = rawID.hasPrefix("VL") ? String(rawID.dropFirst(2)) : rawID
let name = columnText(row, index: 0)
guard !name.isEmpty else { continue}
// 第二列形如「Steve L • 1406万次观看」。
let detail = columnText(row, index: 1)
let parts = detail.split(separator: "•").map {
$0.trimmingCharacters(in: .whitespaces)
}
output.append(LXPlaylistSummary(
id: playlistID, name: name,
coverURL: thumbnailURL(in: row),
playCount: parts.count > 1 ? parseCount(parts[1]) : 0,
trackCount: 0,
description: nil,
author: parts.first,
source: .ytm))
}
return (Array(output.prefix(max(limit, 1))), nil)
}

// MARK: - Artist / Album / Playlist

/// 歌手热门歌曲（歌手页首个歌曲 shelf）。单页口径：
/// page>1 回空页，total 恒 nil（无官方全量总数）。
static func artistSongs(artistID: String, page: Int, limit: Int)
async throws -> (tracks: [Track], total: Int?, rawCount: Int) {
let artistID = artistID.trimmingCharacters(in: .whitespacesAndNewlines)
guard artistID.hasPrefix("UC") else { throw LXCatalogError.invalidResponse}
guard page <= 1 else { return ([], nil, 0)}
try await requireReachable()
let root = try await browse(browseID: artistID)
let rows = listRows(in: root).filter { !isMusicVideoRow($0)}
let tracks = rows.compactMap { track(from: $0, fallbackAlbum: nil)}
return (Array(tracks.prefix(max(limit, 1))), nil, rows.count)
}

/// 歌手专辑（歌手页「专辑」「单曲和迷你专辑」两条
/// carousel）。单页口径，total 恒 nil。
static func artistAlbums(artistID: String, page: Int, limit: Int)
async -> (albums: [LXCatalogService.LXArtistAlbum], total: Int?, rawCount: Int) {
let artistID = artistID.trimmingCharacters(in: .whitespacesAndNewlines)
guard artistID.hasPrefix("UC"), page <= 1 else { return ([], nil, 0)}
guard await probeReachable() else { return ([], nil, 0)}
guard let root = try? await browse(browseID: artistID) else { return ([], nil, 0)}
let artistName = headerInfo(in: root).title
var output: [LXCatalogService.LXArtistAlbum] = []
var seen = Set<String>()
for shelf in renderers(in: root, key: "musicCarouselShelfRenderer") {
let header = shelf["header"] as? [String: Any]
let basic = header?["musicCarouselShelfBasicHeaderRenderer"] as? [String: Any]
let title = runsText(basic?["title"] as? [String: Any])
guard title.contains("专辑") || title.contains("单曲") else { continue}
for item in shelf["contents"] as? [[String: Any]] ?? [] {
guard let twoRow = item["musicTwoRowItemRenderer"] as? [String: Any],
let albumID = browseID(in: twoRow, pageType: "MUSIC_PAGE_TYPE_ALBUM"),
seen.insert(albumID).inserted else { continue}
let name = runsText(twoRow["title"] as? [String: Any])
guard !name.isEmpty else { continue}
let subtitle = runsText(twoRow["subtitle"] as? [String: Any])
let parts = subtitle.split(separator: "•").map {
$0.trimmingCharacters(in: .whitespaces)
}
output.append(LXCatalogService.LXArtistAlbum(
id: albumID, name: name,
coverURL: thumbnailURL(in: twoRow),
songCount: nil,
artistName: artistName,
source: .ytm,
typeText: parts.first))
}
}
return (Array(output.prefix(max(limit, 1))), nil, output.count)
}

/// 专辑曲目（browse MPREb_）。行内歌手列常为空，
/// 歌手名取专辑头副标题，取不到留空不编造。
static func albumTracks(albumID: String) async throws -> [Track] {
let albumID = albumID.trimmingCharacters(in: .whitespacesAndNewlines)
guard albumID.hasPrefix("MPREb_") else { throw LXCatalogError.invalidResponse}
try await requireReachable()
let root = try await browse(browseID: albumID)
let header = headerInfo(in: root)
let fallback = AlbumRef(
id: stableNumericID(albumID),
name: header.title,
picUrl: header.coverURL)
var tracks: [Track] = []
for row in listRows(in: root) {
guard var track = track(from: row, fallbackAlbum: fallback) else { continue}
if track.artists.first?.name.isEmpty == true, !header.artistName.isEmpty {
track = Track(
id: track.id, name: track.name,
artists: [ArtistRef(
id: 0, name: header.artistName, picUrl: nil,
providerID: header.artistID)],
album: track.album, durationMS: track.durationMS,
source: track.source, sourceMetadata: track.sourceMetadata)
}
tracks.append(track)
}
return tracks
}

/// 歌单曲目（browse VL+歌单 ID）。MV 行（标题带
/// Official MV 等标记）不进曲目表，避免把视频行
/// 当歌曲排队；其余带 videoId 的行照收。
static func playlistTracks(id: String) async throws -> LXPlaylistDetail {
let playlistID = id.trimmingCharacters(in: .whitespacesAndNewlines)
guard !playlistID.isEmpty else { throw LXCatalogError.invalidResponse}
try await requireReachable()
let browseID = playlistID.hasPrefix("VL") ? playlistID : "VL" + playlistID
let root = try await browse(browseID: browseID)
let header = headerInfo(in: root)
var tracks: [Track] = []
for row in listRows(in: root) {
if isMusicVideoRow(row) { continue}
guard let track = track(from: row, fallbackAlbum: nil) else { continue}
tracks.append(track)
}
return LXPlaylistDetail(
id: playlistID,
name: header.title.isEmpty ? "YouTube Music 歌单" : header.title,
coverURL: header.coverURL,
description: header.description,
author: header.artistName.isEmpty ? nil : header.artistName,
playCount: header.playCount,
tracks: tracks,
source: .ytm)
}

// MARK: - Playback

/// 取流尽力而为：WEB_REMIX 与 ANDROID_MUSIC 两套
/// 上下文各试一次，只收 AVPlayer 可播的 mp4a 音频
/// 直链（opus/webm 不可播，不冒充）。LOGIN_REQUIRED
/// / UNPLAYABLE / 无直链一律回 nil，由上层回退跨
/// 平台匹配；不重试轰炸。
static func playURL(videoId: String) async -> (url: URL, quality: String)? {
let videoId = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
guard videoId.count == 11 else { return nil}
guard await probeReachable() else { return nil}
for client in [webRemixClient, androidMusicClient] {
var payload = basePayload(client: client)
payload["videoId"] = videoId
payload["playbackContext"] = [
"contentPlaybackContext": ["html5Preference": "HTML5_PREF_WANTS"],
]
guard let root = try? await postJSON(path: "player", payload: payload),
let status = (root["playabilityStatus"] as? [String: Any])?["status"] as? String,
status == "OK",
let streaming = root["streamingData"] as? [String: Any],
let formats = streaming["adaptiveFormats"] as? [[String: Any]] else {
continue
}
var best: (url: URL, bitrate: Int)?
for format in formats {
guard let mime = format["mimeType"] as? String,
mime.hasPrefix("audio/mp4"),
let rawURL = format["url"] as? String,
let url = URL(string: rawURL) else { continue}
let bitrate = (format["averageBitrate"] as? Int)
?? (format["bitrate"] as? Int) ?? 0
// Formats without bitrate metadata are skipped:
// the quality badge must reflect a measured tier,
// never an invented one.
guard bitrate > 0 else { continue}
if best == nil || bitrate > best!.bitrate {
best = (url, bitrate)
}
}
if let best {
return (best.url, qualityLabel(bitrate: best.bitrate))
}
}
return nil
}

private static func qualityLabel(bitrate: Int) -> String {
switch bitrate {
case 256_000...: return "320k"
case 160_000...: return "192k"
case 96_000...: return "128k"
default: return "128k"
}
}

// MARK: - Lyrics

/// 未登录歌词（纯文本，无时间戳）：next 找 MPLYt
/// 歌词 browseId，再 browse 取描述架文本。无歌词架
/// 回 nil（明确无歌词）；网络/解析失败抛错（硬失败，
/// 不得读作纯音乐）。
static func lyricsText(videoId: String) async throws -> String? {
let videoId = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
guard videoId.count == 11 else { throw LXCatalogError.invalidResponse}
try await requireReachable()
var nextPayload = basePayload(client: webRemixClient)
nextPayload["videoId"] = videoId
nextPayload["isAudioOnly"] = true
let next = try await postJSON(path: "next", payload: nextPayload)
guard let lyricsBrowseID = lyricsBrowseID(in: next) else { return nil}
let root = try await browse(browseID: lyricsBrowseID)
for shelf in renderers(in: root, key: "musicDescriptionShelfRenderer") {
let text = runsText(shelf["description"] as? [String: Any])
.trimmingCharacters(in: .whitespacesAndNewlines)
if !text.isEmpty { return text}
}
return nil
}

private static func lyricsBrowseID(in root: [String: Any]) -> String? {
var found: String?
walk(root) { dict in
guard found == nil,
let endpoint = dict["browseEndpoint"] as? [String: Any],
let browseID = endpoint["browseId"] as? String,
browseID.hasPrefix("MPLYt") else { return}
found = browseID
}
return found
}

// MARK: - Mapping

private static func track(from row: [String: Any],
fallbackAlbum: AlbumRef?) -> Track? {
guard let videoID = videoID(in: row) else { return nil}
let name = columnText(row, index: 0)
guard !name.isEmpty else { return nil}
let artistBrowseID = browseID(in: row, pageType: "MUSIC_PAGE_TYPE_ARTIST")
let albumBrowseID = browseID(in: row, pageType: "MUSIC_PAGE_TYPE_ALBUM")
// 第二列 runs 形如 [歌手, " • ", 专辑, " • ", 时长]；
// 专辑页行第二列常为空，时长在 fixedColumns。
let detailRuns = columnRuns(row, index: 1)
let artistName = detailRuns.first(where: {
browseID(inRun: $0) == artistBrowseID && artistBrowseID != nil
}).map { ($0["text"] as? String) ?? ""} ?? firstRunText(detailRuns)
let albumName = detailRuns.first(where: {
browseID(inRun: $0) == albumBrowseID && albumBrowseID != nil
}).map { ($0["text"] as? String) ?? ""} ?? ""
let durationMS = durationMS(in: row)
let artist = ArtistRef(
id: artistBrowseID.map(stableNumericID) ?? 0,
name: artistName,
picUrl: nil,
providerID: artistBrowseID)
let album: AlbumRef
if let albumBrowseID {
album = AlbumRef(
id: stableNumericID(albumBrowseID),
name: albumName,
picUrl: thumbnailURL(in: row))
} else if let fallbackAlbum {
album = fallbackAlbum
} else {
album = AlbumRef(id: 0, name: albumName, picUrl: thumbnailURL(in: row))
}
var metadata: [String: String] = [
"ytmVideoId": videoID,
// playbackKey 的稳定键走 songmid 槽位。
"songmid": videoID,
]
if let artistBrowseID { metadata["ytmArtistId"] = artistBrowseID}
if let albumBrowseID { metadata["ytmAlbumId"] = albumBrowseID}
// 带专辑关联（MPREb）的行是官方发行曲目；无专辑
// 关联的多为用户上传/视频行，聚合评分据此加减分。
if albumBrowseID != nil || fallbackAlbum != nil {
metadata["ytmOfficial"] = "1"
}
return Track(
id: stableNumericID(videoID),
name: name,
artists: [artist],
album: album,
durationMS: durationMS,
source: "ytm",
sourceMetadata: metadata)
}

/// FNV-1a 稳定数值 ID（与 LXCatalogService 同法）：
/// Swift hashValue 每进程随机，不能作持久身份。
private static func stableNumericID(_ value: String) -> Int {
var hash: UInt64 = 14695981039346656037
for byte in value.utf8 {
hash ^= UInt64(byte)
hash &*= 1099511628211
}
return Int(hash & 0x3fff_ffff_ffff_ffff) + 1
}

/// Music-video rows (official MV uploads) are not
/// songs; playlist and artist track lists exclude them
/// by title markers. Empty markers must never enter
/// this list: every string contains "".
private static func isMusicVideoRow(_ row: [String: Any]) -> Bool {
let markers = ["official mv", "official video", "official music video",
"官方mv", "官方 mv", "(mv)"]
let title = columnText(row, index: 0).lowercased()
return markers.contains { !$0.isEmpty && title.contains($0)}
}

// MARK: - Row parsing helpers

private static func listRows(in root: [String: Any]) -> [[String: Any]] {
renderers(in: root, key: "musicResponsiveListItemRenderer")
}

private static func renderers(in root: [String: Any], key: String) -> [[String: Any]] {
var output: [[String: Any]] = []
walk(root) { dict in
if let value = dict[key] as? [String: Any] {
output.append(value)
}
}
return output
}

private static func walk(_ value: Any, visit: ([String: Any]) -> Void) {
if let dict = value as? [String: Any] {
visit(dict)
for child in dict.values { walk(child, visit: visit)}
} else if let array = value as? [Any] {
for child in array { walk(child, visit: visit)}
}
}

private static func runsText(_ textDict: [String: Any]?) -> String {
guard let runs = textDict?["runs"] as? [[String: Any]] else { return ""}
return runs.compactMap { $0["text"] as? String}.joined()
}

private static func columnRuns(_ row: [String: Any], index: Int) -> [[String: Any]] {
guard let columns = row["flexColumns"] as? [[String: Any]],
columns.indices.contains(index),
let renderer = columns[index]["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any],
let text = renderer["text"] as? [String: Any],
let runs = text["runs"] as? [[String: Any]] else { return []}
return runs
}

private static func columnText(_ row: [String: Any], index: Int) -> String {
columnRuns(row, index: index).compactMap { $0["text"] as? String}.joined()
}

private static func firstRunText(_ runs: [[String: Any]]) -> String {
for run in runs {
let text = (run["text"] as? String) ?? ""
if !text.trimmingCharacters(in: .whitespaces).isEmpty,
!text.contains("•") {
return text
}
}
return ""
}

private static func browseID(inRun run: [String: Any]) -> String? {
let endpoint = (run["navigationEndpoint"] as? [String: Any])?["browseEndpoint"] as? [String: Any]
return endpoint?["browseId"] as? String
}

private static func pageType(inRun run: [String: Any]) -> String? {
let endpoint = (run["navigationEndpoint"] as? [String: Any])?["browseEndpoint"] as? [String: Any]
let configs = endpoint?["browseEndpointContextSupportedConfigs"] as? [String: Any]
let musicConfig = configs?["browseEndpointContextMusicConfig"] as? [String: Any]
return musicConfig?["pageType"] as? String
}

/// 行内指定 pageType 的 browseId；pageType 为 nil 时
/// 取行内第一个 browseId。
private static func browseID(in row: [String: Any], pageType: String?) -> String? {
var found: String?
walk(row) { dict in
guard found == nil,
let endpoint = dict["browseEndpoint"] as? [String: Any],
let browseID = endpoint["browseId"] as? String else { return}
if let pageType {
let configs = endpoint["browseEndpointContextSupportedConfigs"] as? [String: Any]
let musicConfig = configs?["browseEndpointContextMusicConfig"] as? [String: Any]
guard (musicConfig?["pageType"] as? String) == pageType else { return}
}
found = browseID
}
return found
}

private static func videoID(in row: [String: Any]) -> String? {
if let playlistItem = row["playlistItemData"] as? [String: Any],
let videoID = playlistItem["videoId"] as? String, videoID.count == 11 {
return videoID
}
var found: String?
walk(row) { dict in
guard found == nil,
let watch = dict["watchEndpoint"] as? [String: Any],
let videoID = watch["videoId"] as? String,
videoID.count == 11 else { return}
found = videoID
}
return found
}

private static func durationMS(in row: [String: Any]) -> Int {
var texts: [String] = []
for run in columnRuns(row, index: 1) {
if let text = run["text"] as? String { texts.append(text)}
}
if let fixed = row["fixedColumns"] as? [[String: Any]] {
for column in fixed {
let renderer = column["musicResponsiveListItemFixedColumnRenderer"] as? [String: Any]
texts.append(runsText(renderer?["text"] as? [String: Any]))
}
}
for text in texts {
if let ms = parseDuration(text) { return ms}
}
return 0
}

private static func parseDuration(_ text: String) -> Int? {
let trimmed = text.trimmingCharacters(in: .whitespaces)
let parts = trimmed.split(separator: ":")
guard parts.count == 2 || parts.count == 3,
parts.allSatisfy({ $0.allSatisfy(\.isNumber) && !$0.isEmpty}) else { return nil}
let numbers = parts.compactMap { Int($0)}
guard numbers.count == parts.count else { return nil}
let seconds = numbers.reduce(0) { $0 * 60 + $1}
return seconds > 0 ? seconds * 1000 : nil
}

/// 「1.1亿」「1406万」「6205万」等中文计数 → Int。
private static func parseCount(_ text: String) -> Int {
var value = text
for marker in ["播放次数：", "播放次数:", "次观看", "次播放"] {
value = value.replacingOccurrences(of: marker, with: "")
}
value = value.trimmingCharacters(in: .whitespaces)
var multiplier = 1.0
if value.hasSuffix("亿") {
multiplier = 100_000_000
value = String(value.dropLast())
} else if value.hasSuffix("万") {
multiplier = 10_000
value = String(value.dropLast())
}
guard let number = Double(value) else { return 0}
return Int(number * multiplier)
}

private static func thumbnailURL(in row: [String: Any]) -> String? {
var found: String?
walk(row) { dict in
guard found == nil,
let thumbs = dict["thumbnails"] as? [[String: Any]],
let last = thumbs.last,
let url = last["url"] as? String, !url.isEmpty else { return}
found = url
}
guard let found else { return nil}
// 120px 缩略图升到 544px（googleusercontent 尺寸参数）。
return found.replacingOccurrences(
of: #"=w\d+-h\d+"#, with: "=w544-h544",
options: .regularExpression)
}

private struct HeaderInfo {
var title = ""
var artistName = ""
var artistID: String?
var coverURL: String?
var description: String?
var playCount = 0
}

private static func headerInfo(in root: [String: Any]) -> HeaderInfo {
var info = HeaderInfo()
let headers = renderers(in: root, key: "musicResponsiveHeaderRenderer")
+ renderers(in: root, key: "musicDetailHeaderRenderer")
guard let header = headers.first else { return info}
info.title = runsText(header["title"] as? [String: Any])
info.coverURL = thumbnailURL(in: header)
let subtitleRuns = (header["subtitle"] as? [String: Any])?["runs"] as? [[String: Any]] ?? []
for run in subtitleRuns {
if pageType(inRun: run) == "MUSIC_PAGE_TYPE_ARTIST" {
info.artistName = (run["text"] as? String) ?? ""
info.artistID = browseID(inRun: run)
}
let text = (run["text"] as? String) ?? ""
if text.contains("次观看") || text.contains("播放") {
info.playCount = parseCount(text)
}
}
if info.artistName.isEmpty {
info.artistName = runsText(header["straplineTextOne"] as? [String: Any])
info.artistID = browseID(in: header, pageType: "MUSIC_PAGE_TYPE_ARTIST")
}
let description = runsText(header["description"] as? [String: Any])
info.description = description.isEmpty ? nil : description
return info
}

// MARK: - Networking

private static var webRemixClient: [String: Any] { [
"clientName": "WEB_REMIX",
"clientVersion": "1.20241202.01.00",
"hl": "zh-CN",
"gl": "TW",
] }

private static var androidMusicClient: [String: Any] { [
"clientName": "ANDROID_MUSIC",
"clientVersion": "6.42.52",
"androidSdkVersion": 30,
"hl": "zh-CN",
"gl": "TW",
] }

private static func basePayload(client: [String: Any]) -> [String: Any] {
["context": ["client": client]]
}

private static func searchPayload(query: String, params: String) -> [String: Any] {
var payload = basePayload(client: webRemixClient)
payload["query"] = query
payload["params"] = params
return payload
}

private static func browse(browseID: String) async throws -> [String: Any] {
var payload = basePayload(client: webRemixClient)
payload["browseId"] = browseID
return try await postJSON(path: "browse", payload: payload)
}

private static func postJSON(path: String, payload: [String: Any],
timeout: TimeInterval = 15) async throws -> [String: Any] {
guard let url = URL(string: base + path + "?prettyPrint=false") else {
throw LXCatalogError.invalidResponse
}
var request = URLRequest(url: url)
request.httpMethod = "POST"
request.timeoutInterval = timeout
request.setValue("application/json", forHTTPHeaderField: "Content-Type")
request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
request.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
request.setValue("https://music.youtube.com/", forHTTPHeaderField: "Referer")
request.httpBody = try JSONSerialization.data(withJSONObject: payload)
let data: Data
do {
let (body, response) = try await session.data(for: request)
guard let http = response as? HTTPURLResponse else {
throw LXCatalogError.unavailable
}
if http.statusCode == 429 { throw LXCatalogError.rateLimited}
guard http.statusCode == 200 else { throw LXCatalogError.unavailable}
data = body
} catch let error as LXCatalogError {
throw error
} catch is CancellationError {
throw CancellationError()
} catch let error as URLError where error.code == .cancelled {
throw CancellationError()
} catch {
throw LXCatalogError.unavailable
}
guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
throw LXCatalogError.invalidResponse
}
// 地区/登录墙以 error 信封返回：按腿失败处理，
// 不弹窗（熔断由聚合层统一计数）。
if root["error"] != nil { throw LXCatalogError.unavailable}
return root
}
}
