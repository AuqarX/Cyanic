import Foundation

/// Persistent cross-platform lyric ID mapping (ID-direct
/// lyric fetch): when a strict search match resolves the
/// counterpart platform ID once (NetEase ID / QQ songmid /
/// Kugou hash), it is stored keyed by the playing track's
/// own identity so the next load fetches word lyrics by
/// exact ID with no search matching at all. Entries are
/// small and capped; a wrong mapping only ever came from
/// a match that already passed the strict gates.
nonisolated final class CyanicLyricIDMapping: @unchecked Sendable {
    static let shared = CyanicLyricIDMapping()

    struct Entry: Codable, Sendable {
        var neteaseID: Int?
        var qqMid: String?
        var kugouHash: String?
        /// 汽水原生 trackID（三边同报匹配缓存扩列；
        /// 旧存档无此键，optional 向后兼容）。
        var qishuiID: String?
        var updatedAt: TimeInterval
    }

    private static let defaultsKey = "cyanic.lyricIDMapping.v1"
    private static let capacity = 2_000
    private let lock = NSLock()
    private var entries: [String: Entry]

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = decoded
        } else {
            entries = [:]
        }
    }

    /// Identity keys for a track, strongest first: exact
    /// platform IDs, then a metadata key so local/LX tracks
    /// without any platform ID still reuse a mapping.
    static func keys(for song: LyricsSongMetadata) -> [String] {
        var keys: [String] = []
        if song.id > 0 { keys.append("wy:\(song.id)") }
        if let mid = CyanicLyricsFetchers.normalizedText(song.qqSongMid) {
            keys.append("qq:\(mid)")
        }
        if let hash = CyanicLyricsFetchers.normalizedText(song.kugouHash) {
            keys.append("kg:\(hash.lowercased())")
        }
        let title = song.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let artist = song.artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !title.isEmpty {
            keys.append("meta:\(title)|\(artist)|\(song.durationSeconds)")
        }
        return keys
    }

    /// Returns the song enriched with any mapped
    /// counterpart IDs it does not already carry.
    func enriched(_ song: LyricsSongMetadata) -> LyricsSongMetadata {
        lock.lock()
        defer { lock.unlock() }
        var neteaseID: Int?
        var qqMid: String?
        var kugouHash: String?
        for key in Self.keys(for: song) {
            guard let entry = entries[key] else { continue }
            neteaseID = neteaseID ?? entry.neteaseID
            qqMid = qqMid ?? entry.qqMid
            kugouHash = kugouHash ?? entry.kugouHash
        }
        guard neteaseID != nil || qqMid != nil || kugouHash != nil else { return song }
        return song.withResolvedIDs(
            neteaseID: neteaseID, qqMid: qqMid, kugouHash: kugouHash
        )
    }

    /// Stores resolved counterpart IDs under every identity
    /// key of the playing track. No-op when nothing new was
    /// resolved beyond what the track already carried.
    func record(
        song: LyricsSongMetadata,
        neteaseID: Int?,
        qqMid: String?,
        kugouHash: String?
    ) {
        let resolvedQQ = CyanicLyricsFetchers.normalizedText(qqMid)
        let resolvedKG = CyanicLyricsFetchers.normalizedText(kugouHash)
        let hasNew = (neteaseID != nil && neteaseID != song.id)
            || (resolvedQQ != nil && resolvedQQ != song.qqSongMid)
            || (resolvedKG != nil && resolvedKG != song.kugouHash)
        guard hasNew else { return }
        lock.lock()
        defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        for key in Self.keys(for: song) {
            var entry = entries[key] ?? Entry(updatedAt: now)
            if let neteaseID, neteaseID > 0 { entry.neteaseID = neteaseID }
            if let resolvedQQ { entry.qqMid = resolvedQQ }
            if let resolvedKG { entry.kugouHash = resolvedKG }
            entry.updatedAt = now
            entries[key] = entry
        }
        if entries.count > Self.capacity {
            let sorted = entries.sorted { $0.value.updatedAt < $1.value.updatedAt }
            for (key, _) in sorted.prefix(entries.count - Self.capacity) {
                entries.removeValue(forKey: key)
            }
        }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    // MARK: - Qishui counterpart (三边同报)

    /// Identity keys for a playing track (report side):
    /// exact platform identity first, then metadata.
    static func reportKeys(source: String?, songmid: String?,
                           numericID: Int, title: String,
                           artist: String, durationSeconds: Int) -> [String] {
        var keys: [String] = []
        let source = (source ?? "").lowercased()
        if source == "qs" || source == "qishui" {
            if let songmid, !songmid.isEmpty { keys.append("qs:\(songmid)") }
        } else if source == "tx" || source == "qq" {
            if let songmid, !songmid.isEmpty { keys.append("qq:\(songmid)") }
        } else if numericID > 0 {
            keys.append("wy:\(numericID)")
        }
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let artist = artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !title.isEmpty {
            keys.append("meta:\(title)|\(artist)|\(durationSeconds)")
        }
        return keys
    }

    /// 已缓存的汽水同曲 ID（严格匹配成功后写入）。
    func qishuiID(forKeys keys: [String]) -> String? {
        lock.lock()
        defer { lock.unlock() }
        for key in keys {
            if let id = entries[key]?.qishuiID, !id.isEmpty { return id }
        }
        return nil
    }

    /// 严格匹配命中的汽水 ID 写回映射缓存。
    func recordQishuiID(_ qishuiID: String, forKeys keys: [String]) {
        let id = qishuiID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !keys.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        for key in keys {
            var entry = entries[key] ?? Entry(updatedAt: now)
            entry.qishuiID = id
            entry.updatedAt = now
            entries[key] = entry
        }
        // 汽水自身键也入表，反向播放时同曲可复用。
        var own = entries["qs:\(id)"] ?? Entry(updatedAt: now)
        own.qishuiID = id
        own.updatedAt = now
        entries["qs:\(id)"] = own
        if entries.count > Self.capacity {
            let sorted = entries.sorted { $0.value.updatedAt < $1.value.updatedAt }
            for (key, _) in sorted.prefix(entries.count - Self.capacity) {
                entries.removeValue(forKey: key)
            }
        }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}
