import Foundation

/// Deezer 目录客户端（#131 聚合搜索第一期）。
///
/// 走 Deezer 官方 API（`https://api.deezer.com`）：无 key。
/// 2026-12-17 云端实测结论：
/// - 中文直查基本失效：曲名全英文译名（如周杰伦《发如雪》在
/// Deezer 为 "Hair Like Snow"，id 2602471992，302 秒，与
/// iTunes TW 301.64 秒互证）；「周杰伦 发如雪」直查 total 0。
/// 故中文走歌手 ID 路线：别名表解析中文名→英文名，
/// `/search/artist` 取 ID → `/artist/{id}/top` 拉热门曲目 →
/// 按归一化歌名包含 / 中英歌名映射过滤。
/// - `/search` total 封顶 300；`/search/playlist` 有歌单搜索；
/// `preview` 为 30 秒试听可播。
/// - `/album/{id}/tracks` 的曲目不带 album 字段，
/// `/artist/{id}/albums` 的专辑不带 artist 与 nb_tracks，
/// 映射时按需补拉详情，不编造缺失字段。
enum DeezerCatalogClient {
private static let session: URLSession = {
let configuration = URLSessionConfiguration.ephemeral
configuration.timeoutIntervalForRequest = 15
configuration.timeoutIntervalForResource = 20
return URLSession(configuration: configuration)
}()

private static let base = "https://api.deezer.com"

// MARK: - Alias tables

/// 华语头部歌手中英别名表（30 条）。匹配时对关键词做包含
/// 判定，长名优先，避免短名误吞。
static let artistAliases: [String: String] = [
"周杰伦": "Jay Chou",
"林俊杰": "JJ Lin",
"邓紫棋": "G.E.M.",
"薛之谦": "Joker Xue",
"孙燕姿": "Stefanie Sun",
"陈奕迅": "Eason Chan",
"李荣浩": "Ronghao Li",
"汪苏泷": "Silence Wang",
"徐佳莹": "LaLa Hsu",
"蔡依林": "Jolin Tsai",
"五月天": "Mayday",
"张杰": "Jason Zhang",
"华晨宇": "Hua Chenyu",
"毛不易": "Mao Buyi",
"周深": "Charlie Zhou",
"王菲": "Faye Wong",
"刘德华": "Andy Lau",
"张学友": "Jacky Cheung",
"梁静茹": "Fish Leong",
"蔡健雅": "Tanya Chua",
"许嵩": "Vae Xu",
"颜人中": "Yan Renzhong",
"郑润泽": "Zheng Runze",
"任然": "Ren Ran",
"张韶涵": "Angela Chang",
"王力宏": "Leehom Wang",
"陶喆": "David Tao",
"萧敬腾": "Jam Hsiao",
"田馥甄": "Hebe Tien",
"林宥嘉": "Yoga Lin",
]

/// 中文歌名 → Deezer 英文曲名映射（周杰伦热门曲目）。
/// Deezer 曲名全英文译名，中文歌名与英文曲名做包含判定
/// 恒不命中，故别名路线过滤时先查此表再比对。条目均经
/// 2026-12-17 实测：Deezer `/artist/69175/top` 英文曲名与
/// iTunes TW 同歌手曲目按时长（±1 秒）交叉核对，并按
/// 歌名字面语义确认对应关系。简繁双键。
private static let titleAliases: [String: String] = [
"发如雪": "Hair Like Snow", "髮如雪": "Hair Like Snow",
"晴天": "Sunny Day",
"青花瓷": "Blue and White Porcelain",
"安静": "Silence", "安靜": "Silence",
"告白气球": "Love Confession", "告白氣球": "Love Confession",
"稻香": "Rice Field",
"夜曲": "Nocturne",
"东风破": "Dong-Feng-Po", "東風破": "Dong-Feng-Po",
"七里香": "Qi-Li-Xiang",
"简单爱": "Simple Love", "簡單愛": "Simple Love",
"菊花台": "Chrysanthemum Terrace",
"一路向北": "All the Way North",
"飘移": "Drifting", "飄移": "Drifting",
"说了再见": "Say Goodbye", "說了再見": "Say Goodbye",
"白色风车": "White Windmill", "白色風車": "White Windmill",
"我的地盘": "My Territory", "我的地盤": "My Territory",
"听妈妈的话": "Listen to Mom", "聽媽媽的話": "Listen to Mom",
"算什么男人": "What Kind of Man", "算什麼男人": "What Kind of Man",
"彩虹": "Rainbow",
"珊瑚海": "Coral Sea",
"龙卷风": "Tornado", "龍捲風": "Tornado",
"千里之外": "Far Away",
"不能说的秘密": "Secret", "不能說的秘密": "Secret",
"霍元甲": "Fearless",
"黑色毛衣": "Black Sweater",
"蒲公英的约定": "A Dandelion's Promise", "蒲公英的約定": "A Dandelion's Promise",
"爱情悬崖": "Cliff", "愛情懸崖": "Cliff",
"最长的电影": "The Longest Movie", "最長的電影": "The Longest Movie",
"超人不会飞": "Superman Can't Fly", "超人不會飛": "Superman Can't Fly",
"花海": "Floral Sea",
"阳光宅男": "Sunshine Nerd", "陽光宅男": "Sunshine Nerd",
"还在流浪": "Still Wandering", "還在流浪": "Still Wandering",
"不该": "Shouldn't Be", "不該": "Shouldn't Be",
"给我一首歌的时间": "Give me the time of a song", "給我一首歌的時間": "Give me the time of a song",
"浪漫手机": "Romantic Cellphone", "浪漫手機": "Romantic Cellphone",
"枫": "Maple Leaf", "楓": "Maple Leaf",
"退后": "A Step Back", "退後": "A Step Back",
"三年二班": "Class 3-2",
"她的睫毛": "Her Eyelashes",
"说好不哭": "Won't Cry", "說好不哭": "Won't Cry",
"可爱女人": "Adorable Lady", "可愛女人": "Adorable Lady",
"听见下雨的声音": "Rhythm of the Rain", "聽見下雨的聲音": "Rhythm of the Rain",
"我不配": "Not Good Enough For You",
"烟花易冷": "Fade Away", "煙花易冷": "Fade Away",
"威廉古堡": "William Castle",
"黑色幽默": "Black Humor",
"开不了口": "I Find It Hard To Say", "開不了口": "I Find It Hard To Say",
"手写的从前": "Handwritten Past", "手寫的從前": "Handwritten Past",
"轨迹": "Track", "軌跡": "Track",
"画沙": "Sand Painting", "畫沙": "Sand Painting",
"回到过去": "Back to the Past", "回到過去": "Back to the Past",
"星晴": "Starry Mood",
"半岛铁盒": "Peninsula Ironbox", "半島鐵盒": "Peninsula Ironbox",
"外婆": "Grandma",
"我是如此相信": "I Truly Believe",
"本草纲目": "Chinese Herbal Manual", "本草綱目": "Chinese Herbal Manual",
"爸我回来了": "Dad, I'm home", "爸我回來了": "Dad, I'm home",
"迷迭香": "Rosemary",
"红模仿": "Moulin Rouge", "紅模仿": "Moulin Rouge",
"爷爷泡的茶": "Grandpa's Tea", "爺爺泡的茶": "Grandpa's Tea",
"忍者": "Ninja",
"周大侠": "Master Chou", "周大俠": "Master Chou",
"反方向的钟": "Counter-clockwise Clock", "反方向的鐘": "Counter-clockwise Clock",
"爱琴海": "Aegean Sea", "愛琴海": "Aegean Sea",
"搁浅": "Step Aside", "擱淺": "Step Aside",
"等你下课": "Waiting For You", "等你下課": "Waiting For You",
"雨下一整晚": "Rain All Night",
"爱情废柴": "Failure at love", "愛情廢柴": "Failure at love",
"最伟大的作品": "Greatest Works of Art", "最偉大的作品": "Greatest Works of Art",
"双截棍": "Nunchucks", "雙截棍": "Nunchucks",
"爱在西元前": "Love before BC", "愛在西元前": "Love before BC",
"太阳之子": "Children of the Sun", "太陽之子": "Children of the Sun",
"夜的第七章": "Chapter Seven",
"以父之名": "In The Name of Father",
"上海一九四三": "Shanghai 1943",
]

// MARK: - Search

/// 单曲搜索。先 `/search?q=` 直查；直查为空且关键词命中
/// 别名表时走歌手 ID 路线（仅第一页有意义，后续页返回
/// 空）。直查 total 取官方值（Deezer 封顶 300），别名
/// 路线 total 为 nil。
static func searchSongs(keyword: String, page: Int, limit: Int) async throws -> (tracks: [Track], total: Int?) {
let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
guard !keyword.isEmpty else { return ([], nil)}
let safeLimit = clampedLimit(limit)
let index = max(page - 1, 0) * safeLimit
let direct: DZPage<DZTrack> = try await fetch(path: "/search", query: [
URLQueryItem(name: "q", value: keyword),
URLQueryItem(name: "index", value: String(index)),
URLQueryItem(name: "limit", value: String(safeLimit)),
])
if !direct.data.isEmpty {
return (tracks(from: direct.data), direct.total)
}
guard page <= 1, let alias = matchArtistAlias(in: keyword) else {
return ([], direct.total)
}
let aliasTracks = try await aliasRouteTracks(keyword: keyword, alias: alias, limit: safeLimit)
return (aliasTracks, nil)
}

/// 歌手搜索。关键词命中别名表时先解析为英文名再查
/// `/search/artist`。失败静默返回空数组。
static func searchArtists(keyword: String, limit: Int) async throws -> [LXCatalogService.LXArtistSummary] {
let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
guard !keyword.isEmpty else { return []}
let query = matchArtistAlias(in: keyword)?.english ?? keyword
do {
let page: DZPage<DZArtist> = try await fetch(path: "/search/artist", query: [
URLQueryItem(name: "q", value: query),
URLQueryItem(name: "limit", value: String(clampedLimit(limit))),
])
let mapped: [LXCatalogService.LXArtistSummary] = page.data.compactMap { artist -> LXCatalogService.LXArtistSummary? in
guard !artist.name.isEmpty else { return nil}
return LXCatalogService.LXArtistSummary(
id: String(artist.id),
name: artist.name,
avatarURL: artist.pictureMedium ?? artist.pictureBig,
source: .dz)
}
return mapped
} catch is CancellationError {
throw CancellationError()
} catch {
throw LXCatalogError.unavailable
}
}

/// 专辑搜索（`/search/album`，index 分页）。关键词中的
/// 中文歌手名先按别名表替换为英文名。失败静默返回空。
static func searchAlbums(keyword: String, page: Int, limit: Int) async throws -> (albums: [LXCatalogService.LXArtistAlbum], total: Int?) {
let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
guard !keyword.isEmpty else { return ([], nil)}
let safeLimit = clampedLimit(limit)
let index = max(page - 1, 0) * safeLimit
do {
let result: DZPage<DZAlbum> = try await fetch(path: "/search/album", query: [
URLQueryItem(name: "q", value: aliasSubstituted(keyword)),
URLQueryItem(name: "index", value: String(index)),
URLQueryItem(name: "limit", value: String(safeLimit)),
])
return (albums(from: result.data, fallbackArtistName: ""), result.total)
} catch is CancellationError {
throw CancellationError()
} catch {
throw LXCatalogError.unavailable
}
}

/// 歌单搜索（`/search/playlist`，index 分页）。搜索载荷
/// 无 description，恒为 nil；playCount 取 fans（Deezer
/// 无播放量字段，fans 为其热度计数，不编造播放量）。
static func searchSonglists(keyword: String, page: Int, limit: Int) async throws -> (playlists: [LXPlaylistSummary], total: Int?) {
let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
guard !keyword.isEmpty else { return ([], nil)}
let safeLimit = clampedLimit(limit)
let index = max(page - 1, 0) * safeLimit
let result: DZPage<DZPlaylist> = try await fetch(path: "/search/playlist", query: [
URLQueryItem(name: "q", value: aliasSubstituted(keyword)),
URLQueryItem(name: "index", value: String(index)),
URLQueryItem(name: "limit", value: String(safeLimit)),
])
let mapped: [LXPlaylistSummary] = result.data.compactMap { playlist -> LXPlaylistSummary? in
guard !playlist.title.isEmpty else { return nil}
return LXPlaylistSummary(
id: String(playlist.id),
name: playlist.title,
coverURL: playlist.pictureMedium ?? playlist.pictureBig,
playCount: playlist.fans ?? 0,
trackCount: playlist.nbTracks ?? 0,
description: nil,
author: playlist.user?.name ?? playlist.creator?.name,
source: .dz)
}
return (mapped, result.total)
}

// MARK: - Artist / Album / Playlist

/// 歌手热门曲目（`/artist/{id}/top`，index 分页）。
/// rawCount 为本页原始条数，供上层判耗尽。
static func artistSongs(artistID: String, page: Int, limit: Int) async throws -> (tracks: [Track], total: Int?, rawCount: Int) {
let artistID = artistID.trimmingCharacters(in: .whitespacesAndNewlines)
guard Int(artistID) != nil else { throw LXCatalogError.invalidResponse}
let safeLimit = clampedLimit(limit)
let index = max(page - 1, 0) * safeLimit
let result: DZPage<DZTrack> = try await fetch(path: "/artist/\(artistID)/top", query: [
URLQueryItem(name: "index", value: String(index)),
URLQueryItem(name: "limit", value: String(safeLimit)),
])
return (tracks(from: result.data), result.total, result.data.count)
}

/// 歌手专辑（`/artist/{id}/albums`，index 分页）。该端点
/// 专辑不带 artist 与 nb_tracks：歌手名补拉歌手详情，
/// songCount 取不到恒为 nil。失败静默返回空。
static func artistAlbums(artistID: String, page: Int, limit: Int) async -> (albums: [LXCatalogService.LXArtistAlbum], total: Int?, rawCount: Int) {
let artistID = artistID.trimmingCharacters(in: .whitespacesAndNewlines)
guard Int(artistID) != nil else { return ([], nil, 0)}
let safeLimit = clampedLimit(limit)
let index = max(page - 1, 0) * safeLimit
do {
let result: DZPage<DZAlbum> = try await fetch(path: "/artist/\(artistID)/albums", query: [
URLQueryItem(name: "index", value: String(index)),
URLQueryItem(name: "limit", value: String(safeLimit)),
])
var artistName = ""
if let artist: DZArtist = try? await fetch(path: "/artist/\(artistID)", query: []) {
artistName = artist.name
}
return (albums(from: result.data, fallbackArtistName: artistName), result.total, result.data.count)
} catch {
return ([], nil, 0)
}
}

/// 专辑曲目（`/album/{id}/tracks` 分页拉全，上限 1000 首）。
/// 该端点曲目不带 album，专辑名/封面/歌手补拉专辑详情，
/// 补拉失败时专辑名留空不编造。
static func albumTracks(albumID: String) async throws -> [Track] {
let albumID = albumID.trimmingCharacters(in: .whitespacesAndNewlines)
guard let albumNumericID = Int(albumID) else { throw LXCatalogError.invalidResponse}
let detail: DZAlbumDetail? = try? await fetch(path: "/album/\(albumID)", query: [])
let fallbackAlbum = AlbumRef(
id: albumNumericID,
name: detail?.title ?? "",
picUrl: detail?.coverMedium ?? detail?.coverBig)
var output: [Track] = []
var index = 0
while output.count < 1000 {
let result: DZPage<DZTrack> = try await fetch(path: "/album/\(albumID)/tracks", query: [
URLQueryItem(name: "index", value: String(index)),
URLQueryItem(name: "limit", value: "100"),
])
if result.data.isEmpty { break}
output.append(contentsOf: tracks(from: result.data, fallbackAlbum: fallbackAlbum))
index += result.data.count
if let total = result.total, index >= total { break}
if result.data.count < 100 { break}
}
return output
}

/// 歌单详情（`/playlist/{id}` + `/playlist/{id}/tracks`
/// 分页拉全，上限 2000 首）。playCount 取 fans。
static func playlistTracks(id: String) async throws -> LXPlaylistDetail {
let id = id.trimmingCharacters(in: .whitespacesAndNewlines)
guard Int(id) != nil else { throw LXCatalogError.invalidResponse}
let detail: DZPlaylistDetail = try await fetch(path: "/playlist/\(id)", query: [])
var output: [Track] = []
var index = 0
while output.count < 2000 {
let result: DZPage<DZTrack> = try await fetch(path: "/playlist/\(id)/tracks", query: [
URLQueryItem(name: "index", value: String(index)),
URLQueryItem(name: "limit", value: "100"),
])
if result.data.isEmpty { break}
output.append(contentsOf: tracks(from: result.data))
index += result.data.count
if let total = result.total, index >= total { break}
if result.data.count < 100 { break}
}
let description = detail.description?.trimmingCharacters(in: .whitespacesAndNewlines)
return LXPlaylistDetail(
id: String(detail.id),
name: detail.title,
coverURL: detail.pictureMedium ?? detail.pictureBig,
description: (description?.isEmpty == false) ? description : nil,
author: detail.creator?.name,
playCount: detail.fans ?? 0,
tracks: output,
source: .dz)
}

// MARK: - Alias route

private struct ArtistAliasMatch: Sendable {
let chinese: String
let english: String
}

/// 关键词包含判定：中文名或英文名（不分大小写）任一被
/// 包含即命中，长中文名优先。
private static func matchArtistAlias(in keyword: String) -> ArtistAliasMatch? {
let loweredKeyword = keyword.lowercased()
let entries: [(chinese: String, english: String)] = artistAliases
.map { entry -> (chinese: String, english: String) in (entry.key, entry.value)}
.sorted { lhs, rhs -> Bool in lhs.chinese.count > rhs.chinese.count}
for entry in entries {
if keyword.contains(entry.chinese) || loweredKeyword.contains(entry.english.lowercased()) {
return ArtistAliasMatch(chinese: entry.chinese, english: entry.english)
}
}
return nil
}

/// 把关键词中的中文歌手名替换为英文名（专辑/歌单搜索用）。
private static func aliasSubstituted(_ keyword: String) -> String {
guard let alias = matchArtistAlias(in: keyword) else { return keyword}
return keyword.replacingOccurrences(of: alias.chinese, with: alias.english)
}

/// 别名路线：英文名查歌手取 ID（归一化同名优先）→
/// `/artist/{id}/top?limit=100` → 按剩余关键词过滤：
/// 归一化歌名包含判定，或中英歌名映射命中。剩余关键词
/// 为空（只搜歌手名）时返回热门曲目前 limit 首。
private static func aliasRouteTracks(keyword: String, alias: ArtistAliasMatch, limit: Int) async throws -> [Track] {
let artists: DZPage<DZArtist> = try await fetch(path: "/search/artist", query: [
URLQueryItem(name: "q", value: alias.english),
URLQueryItem(name: "limit", value: "5"),
])
guard let artist = pickArtist(from: artists.data, englishName: alias.english) else {
return []
}
let top: DZPage<DZTrack> = try await fetch(path: "/artist/\(artist.id)/top", query: [
URLQueryItem(name: "index", value: "0"),
URLQueryItem(name: "limit", value: "100"),
])
let remainder = keywordRemainder(keyword: keyword, alias: alias)
let all = tracks(from: top.data)
guard !remainder.isEmpty else {
return Array(all.prefix(limit))
}
let filtered: [Track] = all.filter { track -> Bool in
titleMatches(trackTitle: track.name, remainder: remainder)
}
return Array(filtered.prefix(limit))
}

private static func pickArtist(from artists: [DZArtist], englishName: String) -> DZArtist? {
let target = normalized(englishName)
let exact: DZArtist? = artists.first { artist -> Bool in
normalized(artist.name) == target
}
return exact ?? artists.first
}

/// 去掉关键词中的歌手名（中文与英文形），余下为歌名部分。
private static func keywordRemainder(keyword: String, alias: ArtistAliasMatch) -> String {
var remainder = keyword.replacingOccurrences(of: alias.chinese, with: " ")
remainder = remainder.replacingOccurrences(
of: alias.english, with: " ", options: .caseInsensitive)
return remainder.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// 歌名匹配：归一化后双向包含，或中英歌名映射命中
/// （剩余关键词查表得英文曲名再做归一化等值/包含）。
private static func titleMatches(trackTitle: String, remainder: String) -> Bool {
let title = normalized(trackTitle)
let query = normalized(remainder)
guard !title.isEmpty, !query.isEmpty else { return false}
if title.contains(query) || query.contains(title) { return true}
if let english = titleAliases[remainder] ?? titleAliases[query] {
let mapped = normalized(english)
return title == mapped || title.contains(mapped)
}
return false
}

/// 归一化：小写并去掉空白与常见标点/括号内容分隔符。
private static func normalized(_ text: String) -> String {
let stripped: String = text.lowercased().filter { character -> Bool in
!character.isWhitespace && !"·.,'\"-_()（）[]《》/\\|".contains(character)
}
return stripped
}

// MARK: - Mapping

private static func tracks(from items: [DZTrack], fallbackAlbum: AlbumRef? = nil) -> [Track] {
let mapped: [Track] = items.compactMap { item -> Track? in
guard !item.title.isEmpty else { return nil}
let artist = ArtistRef(
id: item.artist?.id ?? 0,
name: item.artist?.name ?? "",
picUrl: item.artist?.pictureMedium,
providerID: item.artist.map { value -> String in String(value.id)})
let album: AlbumRef
if let itemAlbum = item.album {
album = AlbumRef(
id: itemAlbum.id,
name: itemAlbum.title,
picUrl: itemAlbum.coverMedium ?? itemAlbum.coverBig)
} else if let fallbackAlbum {
album = fallbackAlbum
} else {
album = AlbumRef(id: 0, name: "", picUrl: nil)
}
var metadata: [String: String] = [
"deezerTrackId": String(item.id),
]
metadata["previewOnly"] = "1"
if let preview = item.preview, !preview.isEmpty {
metadata["previewURL"] = preview
}
if let isrc = item.isrc, !isrc.isEmpty {
metadata["isrc"] = isrc
}
if let artistID = item.artist?.id {
metadata["deezerArtistId"] = String(artistID)
}
let albumID = item.album?.id ?? fallbackAlbum?.id
if let albumID, albumID != 0 {
metadata["deezerAlbumId"] = String(albumID)
}
return Track(
id: item.id,
name: item.title,
artists: [artist],
album: album,
durationMS: (item.duration ?? 0) * 1000,
source: "dz",
sourceMetadata: metadata)
}
return mapped
}

private static func albums(from items: [DZAlbum], fallbackArtistName: String) -> [LXCatalogService.LXArtistAlbum] {
let mapped: [LXCatalogService.LXArtistAlbum] = items.compactMap { item -> LXCatalogService.LXArtistAlbum? in
guard !item.title.isEmpty else { return nil}
return LXCatalogService.LXArtistAlbum(
id: String(item.id),
name: item.title,
coverURL: item.coverMedium ?? item.coverBig,
songCount: item.nbTracks,
artistName: item.artist?.name ?? fallbackArtistName,
source: .dz,
typeText: item.recordType)
}
return mapped
}

private static func clampedLimit(_ limit: Int) -> Int {
min(max(limit, 1), 100)
}

// MARK: - Networking

private static func fetch<T: Decodable & Sendable>(path: String, query: [URLQueryItem]) async throws -> T {
var components = URLComponents(string: base + path)
if !query.isEmpty {
components?.queryItems = query
}
guard let url = components?.url else { throw LXCatalogError.invalidResponse}
var request = URLRequest(url: url)
request.setValue("application/json", forHTTPHeaderField: "Accept")
let data: Data
do {
let (body, response) = try await session.data(for: request)
guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
throw LXCatalogError.unavailable
}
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
// Deezer 出错时可能以 200 返回 {"error":{...}} 信封。
if let envelope = try? JSONDecoder().decode(DZErrorEnvelope.self, from: data),
envelope.error != nil {
throw LXCatalogError.unavailable
}
do {
return try JSONDecoder().decode(T.self, from: data)
} catch {
throw LXCatalogError.invalidResponse
}
}

// MARK: - Wire models
// 字段逐个对照 2026-12-17 实测返回（search / search/artist /
// search/album / search/playlist / artist top / artist albums /
// album tracks / playlist / playlist tracks）。

private struct DZErrorEnvelope: Decodable, Sendable {
let error: DZErrorBody?
}

private struct DZErrorBody: Decodable, Sendable {
let type: String?
let message: String?
let code: Int?
}

private struct DZPage<Item: Decodable & Sendable>: Decodable, Sendable {
let data: [Item]
let total: Int?
}

private struct DZTrack: Decodable, Sendable {
let id: Int
let title: String
let titleShort: String?
let duration: Int?
let preview: String?
let isrc: String?
let artist: DZArtist?
let album: DZAlbum?

enum CodingKeys: String, CodingKey {
case id, title, duration, preview, isrc, artist, album
case titleShort = "title_short"
}
}

private struct DZArtist: Decodable, Sendable {
let id: Int
let name: String
let pictureMedium: String?
let pictureBig: String?

enum CodingKeys: String, CodingKey {
case id, name
case pictureMedium = "picture_medium"
case pictureBig = "picture_big"
}
}

private struct DZAlbum: Decodable, Sendable {
let id: Int
let title: String
let coverMedium: String?
let coverBig: String?
let nbTracks: Int?
let recordType: String?
let artist: DZArtist?

enum CodingKeys: String, CodingKey {
case id, title, artist
case coverMedium = "cover_medium"
case coverBig = "cover_big"
case nbTracks = "nb_tracks"
case recordType = "record_type"
}
}

private struct DZAlbumDetail: Decodable, Sendable {
let id: Int
let title: String
let coverMedium: String?
let coverBig: String?

enum CodingKeys: String, CodingKey {
case id, title
case coverMedium = "cover_medium"
case coverBig = "cover_big"
}
}

private struct DZUser: Decodable, Sendable {
let id: Int
let name: String
}

private struct DZPlaylist: Decodable, Sendable {
let id: Int
let title: String
let nbTracks: Int?
let fans: Int?
let pictureMedium: String?
let pictureBig: String?
let user: DZUser?
let creator: DZUser?

enum CodingKeys: String, CodingKey {
case id, title, fans, user, creator
case nbTracks = "nb_tracks"
case pictureMedium = "picture_medium"
case pictureBig = "picture_big"
}
}

private struct DZPlaylistDetail: Decodable, Sendable {
let id: Int
let title: String
let description: String?
let nbTracks: Int?
let fans: Int?
let pictureMedium: String?
let pictureBig: String?
let creator: DZUser?

enum CodingKeys: String, CodingKey {
case id, title, description, fans, creator
case nbTracks = "nb_tracks"
case pictureMedium = "picture_medium"
case pictureBig = "picture_big"
}
}
}
