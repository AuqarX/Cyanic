import Foundation

/// Host-direct QQ「猜你喜欢」stream client (fix172).
///
/// Star Mix （歌手漫游） used to ride the QQ plugin's radio
/// list and take its first station. The user directed the
/// card onto QQ's official 猜你喜欢-沉浸刷歌 data instead:
/// the personalized radio stream `id=99`
/// (`music.radioProxy.MbTrackRadioSvr` / `get_radio_track`),
/// called by the host over the same musicu transport and
/// Android device profile the duration reporter already
/// speaks with. This is a host capability in the same
/// isolation class as the dynamic-cover interface calls:
/// it only reads the recommendation stream; catalogue,
/// accounts and playback resolution stay on the plugin
/// single path, and the tracks produced here are shaped
/// exactly like plugin-mapped tracks (including the
/// `plugin_data` payload) so downstream playback, lyrics
/// and dynamic-cover code cannot tell them apart.
enum QQGuessStreamClient {
    /// One batch of the 猜你喜欢 stream. `first` marks a
    /// fresh session's first pull (`firstplay: 1`, the
    /// in-production plugin dialect); continuation pulls
    /// pass `firstplay: 0` and rely on the caller's
    /// songmid dedup — the stream has no official cursor.
    static func guessTracks(first: Bool) async throws -> [Track] {
        let data = try await QQDurationReporter.shared.hostMusicuData(
            module: "music.radioProxy.MbTrackRadioSvr",
            method: "get_radio_track",
            param: ["id": 99, "firstplay": first ? 1 : 0, "num": 15])
        guard let rows = data["tracks"] as? [Any] else {
            // Response-shape diagnostic (fix173): key
            // names only, so a real failure names what
            // the server actually sent.
            let keys = data.keys.sorted().prefix(24).joined(separator: ",")
            throw QQHostMusicuError(
                code: nil, detail: "猜你喜欢流响应缺少 tracks（响应键：\(keys)）")
        }
        var seen = Set<String>()
        var tracks: [Track] = []
        for row in rows {
            guard let object = row as? [String: Any],
                  let track = track(fromQQSongObject: unwrap(object)),
                  seen.insert(track.sourceMetadata["songmid"] ?? "").inserted
            else { continue }
            tracks.append(track)
        }
        return tracks
    }

    // MARK: - Wire mapping (mirrors the plugin's mapSong)

    /// The plugin's unwrapQQSong: a row carrying
    /// songmid/mid/songname is the song itself; otherwise
    /// drill through the known wrapper keys.
    private static func unwrap(_ object: [String: Any]) -> [String: Any] {
        if object["songmid"] != nil || object["mid"] != nil
            || object["songname"] != nil {
            return object
        }
        for key in ["songInfo", "songinfo", "track_info", "trackInfo", "data", "song"] {
            if let nested = object[key] as? [String: Any] {
                let inner = unwrap(nested)
                if inner["songmid"] != nil || inner["mid"] != nil
                    || inner["songname"] != nil {
                    return inner
                }
            }
        }
        return object
    }

    private static func track(fromQQSongObject item: [String: Any]) -> Track? {
        let mid = stringValue(item["songmid"]) ?? stringValue(item["mid"]) ?? ""
        let numericID = intValue(item["songid"]) ?? intValue(item["id"]) ?? 0
        guard !mid.isEmpty || numericID > 0 else { return nil }
        let songmid = mid.isEmpty ? String(numericID) : mid

        let singerRows = (item["singer"] as? [Any]) ?? (item["songer"] as? [Any]) ?? []
        var artists: [ArtistRef] = []
        for row in singerRows {
            guard let singer = row as? [String: Any],
                  let name = stringValue(singer["name"]), !name.isEmpty
            else { continue }
            let singerMid = stringValue(singer["mid"])
                ?? stringValue(singer["singermid"]) ?? ""
            artists.append(ArtistRef(
                id: singerMid.isEmpty ? 0 : intID(singerMid),
                name: name,
                picUrl: singerMid.isEmpty ? nil : singerPhotoURL(singerMid),
                providerID: singerMid.isEmpty ? nil : singerMid))
        }

        let albumDict = item["album"] as? [String: Any] ?? [:]
        let albumName = stringValue(albumDict["name"])
            ?? stringValue(item["albumname"]) ?? stringValue(item["albumName"]) ?? ""
        let albumMid = stringValue(albumDict["mid"])
            ?? stringValue(item["albummid"]) ?? stringValue(item["albumMID"]) ?? ""
        let interval = intValue(item["interval"]) ?? 0
        let pay = item["pay"] as? [String: Any] ?? [:]
        let fee = intValue(item["fee"]) ?? intValue(pay["pay_play"])
            ?? intValue(pay["payplay"]) ?? 0
        let file = item["file"] as? [String: Any] ?? [:]
        let mediaMid = stringValue(file["media_mid"])
            ?? stringValue(item["strMediaMid"]) ?? stringValue(item["media_mid"]) ?? ""
        let coverURL = albumMid.isEmpty ? nil : albumPhotoURL(albumMid)

        // plugin_data mirrors the plugin mapSong `data`
        // object key for key, so the plugin's stream/lyric
        // resolution reads qqMid/qqMediaMid/qqSongId from
        // host-fetched tracks exactly as from its own.
        var pluginData: [String: Any] = [:]
        if !mid.isEmpty { pluginData["qqMid"] = mid }
        if !mediaMid.isEmpty { pluginData["qqMediaMid"] = mediaMid }
        if !albumMid.isEmpty { pluginData["qqAlbumMID"] = albumMid }
        if numericID > 0 { pluginData["qqSongId"] = numericID }

        var metadata: [String: String] = [
            "songmid": songmid,
            "source": "tx",
            "plugin_source": "qq",
        ]
        if numericID > 0 { metadata["songId"] = String(numericID) }
        if !albumMid.isEmpty {
            metadata["albumId"] = albumMid
            metadata["albumMid"] = albumMid
        }
        if let singerMid = artists.compactMap(\.providerID).first(where: { !$0.isEmpty }) {
            metadata["singerMid"] = singerMid
        }
        if let coverURL { metadata["coverURL"] = coverURL }
        if !pluginData.isEmpty,
           let encoded = try? JSONSerialization.data(withJSONObject: pluginData),
           let text = String(data: encoded, encoding: .utf8) {
            metadata["plugin_data"] = text
        }

        let track = Track(
            id: intID(songmid),
            name: stringValue(item["songname"]) ?? stringValue(item["name"]) ?? "",
            artists: artists,
            album: AlbumRef(
                id: albumMid.isEmpty ? 0 : intID(albumMid),
                name: albumName,
                picUrl: coverURL),
            durationMS: interval * 1000,
            alias: [],
            transNames: [],
            fee: fee,
            mvID: 0,
            trackNo: 0,
            disc: nil,
            noCopyright: false,
            isCloud: false,
            embeddedPrivilege: nil,
            audioAvailability: .unknown
        ).withSource("tx", metadata: metadata)
        return track
    }

    private static func albumPhotoURL(_ mid: String) -> String {
        "https://y.gtimg.cn/music/photo_new/T002R300x300M000\(mid).jpg"
    }

    private static func singerPhotoURL(_ mid: String) -> String {
        "https://y.gtimg.cn/music/photo_new/T001R300x300M000\(mid).jpg"
    }

    /// Mirrors `ScriptPlatform.intID` (FNV-1a fold) so a
    /// host-fetched track carries the same integer id the
    /// plugin bridge would mint for the same songmid.
    private static func intID(_ nativeID: String) -> Int {
        if let numeric = Int(nativeID), numeric > 0 { return numeric }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in nativeID.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let folded = Int(hash & 0x7fff_ffff_ffff_ffff)
        return folded == 0 ? 1 : folded
    }

    private static func stringValue(_ value: Any?) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return text
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }
}
