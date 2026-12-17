import Foundation

/// 「减少建议」的本地记录（长按菜单统一轮）：用户在单曲/
/// 专辑/歌单长按菜单里点「减少建议」后，实体记入本地
/// 持久化集合，推荐页「根据你喜爱的歌曲推荐」与推荐歌单
/// 生成时过滤掉被记录的歌曲/歌手/歌单。纯本地记录，不
/// 上报任何平台、不影响收藏与播放队列。
@MainActor
final class NotInterestedStore: ObservableObject {
    static let shared = NotInterestedStore()

    /// 被减少建议的歌曲播放键（Track.playbackKey）。
    @Published private(set) var trackKeys: Set<String>
    /// 被减少建议的歌手名（归一化小写去空白）。
    @Published private(set) var artistNames: Set<String>
    /// 被减少建议的歌单键（"平台rawValue|歌单id"）。
    @Published private(set) var playlistKeys: Set<String>
    /// 被减少建议的专辑键（"平台rawValue|专辑id"）。
    @Published private(set) var albumKeys: Set<String>

    private enum Key {
        static let tracks = "notInterested.trackKeys"
        static let artists = "notInterested.artistNames"
        static let playlists = "notInterested.playlistKeys"
        static let albums = "notInterested.albumKeys"
    }

    private init() {
        let defaults = UserDefaults.standard
        trackKeys = Set(defaults.stringArray(forKey: Key.tracks) ?? [])
        artistNames = Set(defaults.stringArray(forKey: Key.artists) ?? [])
        playlistKeys = Set(defaults.stringArray(forKey: Key.playlists) ?? [])
        albumKeys = Set(defaults.stringArray(forKey: Key.albums) ?? [])
    }

    // MARK: - 记录

    func markTrack(_ track: Track) {
        var keys = trackKeys
        // 与推荐生成侧同口径：先归一化再取键，source 别名
        // 曲目（qq 等）归一化后键一致，不漏网。
        keys.insert(track.normalizedForLXPlayback().playbackKey)
        trackKeys = keys
        persist()
        showToast()
    }

    func markPlaylist(platform: LXCatalogPlatform, id: String) {
        var keys = playlistKeys
        keys.insert(Self.entityKey(platform: platform, id: id))
        playlistKeys = keys
        persist()
        showToast()
    }

    /// 专辑的「减少建议」同时记下歌手：推荐歌曲按歌手
    /// 过滤时，该歌手的歌一并减少。多歌手专辑的拼接名
    /// （"A / B"）逐个拆开记入，与单歌手名判定对齐。
    func markAlbum(platform: LXCatalogPlatform, id: String, artistName: String) {
        var albums = albumKeys
        albums.insert(Self.entityKey(platform: platform, id: id))
        albumKeys = albums
        insertArtists(from: artistName)
        persist()
        showToast()
    }

    func markArtist(name: String) {
        insertArtists(from: name)
        persist()
        showToast()
    }

    private func insertArtists(from name: String) {
        var artists = artistNames
        for part in name.components(separatedBy: " / ") {
            let artist = Self.normalizedArtistName(part)
            if !artist.isEmpty {
                artists.insert(artist)
            }
        }
        artistNames = artists
    }

    // MARK: - 过滤判定

    func isTrackFiltered(_ track: Track) -> Bool {
        // build130：标记时存规范化 key。源已是规范形
        // （wy/tx 且带 songmid）时原 key 即规范化
        // key，一次查找定案，不再每调用做规范化
        // 拷贝+构键；非规范形才走规范化复查，语义
        // 与原实现一致。
        if trackKeys.contains(track.playbackKey) { return true }
        let sourceIsCanonical = ["wy", "tx"].contains(track.source?.lowercased() ?? "")
            && track.sourceMetadata["songmid"] != nil
        if !sourceIsCanonical,
           trackKeys.contains(track.normalizedForLXPlayback().playbackKey) {
            return true
        }
        return track.artists.contains {
            artistNames.contains(Self.normalizedArtistName($0.name))
        }
    }

    func isPlaylistFiltered(platform: LXCatalogPlatform, id: String) -> Bool {
        playlistKeys.contains(Self.entityKey(platform: platform, id: id))
    }

    func isAlbumFiltered(platform: LXCatalogPlatform, id: String) -> Bool {
        albumKeys.contains(Self.entityKey(platform: platform, id: id))
    }

    func filterTracks(_ tracks: [Track]) -> [Track] {
        tracks.filter { !isTrackFiltered($0) }
    }

    // MARK: - 内部

    private func showToast() {
        FeedbackCenter.shared.show(String(localized: "已减少此类建议"), kind: .success)
    }

    private func persist() {
        let defaults = UserDefaults.standard
        defaults.set(Array(trackKeys), forKey: Key.tracks)
        defaults.set(Array(artistNames), forKey: Key.artists)
        defaults.set(Array(playlistKeys), forKey: Key.playlists)
        defaults.set(Array(albumKeys), forKey: Key.albums)
    }

    private static func entityKey(platform: LXCatalogPlatform, id: String) -> String {
        "\(platform.rawValue)|\(id)"
    }

    private static func normalizedArtistName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
