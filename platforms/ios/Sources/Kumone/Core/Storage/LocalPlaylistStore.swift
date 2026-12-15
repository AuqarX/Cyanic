import Foundation
import Combine

struct LocalPlaylist: Codable, Hashable, Identifiable {
    let id: UUID
    var name: String
    var coverURL: String?
    var sourceName: String?
    var tracks: [Track]
    let createdAt: Date
    /// When present, this local playlist mirrors a user-selected cloud
    /// playlist. The source is intentionally explicit so another provider can
    /// be added without confusing it with a normal local import.
    var remoteSource: String?
    var remotePlaylistID: String?
    var remoteRevision: Int?

    init(id: UUID = UUID(), name: String, coverURL: String? = nil,
         sourceName: String? = nil, tracks: [Track] = [], createdAt: Date = .now,
         remoteSource: String? = nil, remotePlaylistID: String? = nil,
         remoteRevision: Int? = nil) {
        self.id = id
        self.name = name
        self.coverURL = coverURL
        self.sourceName = sourceName
        self.tracks = tracks
        self.createdAt = createdAt
        self.remoteSource = remoteSource
        self.remotePlaylistID = remotePlaylistID
        self.remoteRevision = remoteRevision
    }
}

enum PlaylistImportError: LocalizedError {
    case emptyInput
    case unsupportedLink
    case invalidFormat
    case noTracks

    var errorDescription: String? {
        switch self {
        case .emptyInput: return "请输入歌单链接、文字或 JSON 文件内容"
        case .unsupportedLink: return "无法识别歌单链接；支持网易云、QQ、酷狗和汽水公开歌单"
        case .invalidFormat: return "无法识别歌单格式"
        case .noTracks: return "歌单中没有可导入的歌曲"
        }
    }
}

@MainActor
final class LocalPlaylistStore: ObservableObject {
    static let shared = LocalPlaylistStore()

    @Published private(set) var playlists: [LocalPlaylist] = []
    /// False until the persisted library has been decoded off the
    /// main actor. The store is touched while the root view is
    /// being built, and a mirrored library can hold thousands of
    /// tracks, so decoding it synchronously in `init` used to sit
    /// directly on the first frame. Views show a loading state
    /// while this is false; mutations force the load to finish
    /// synchronously first (see `ensureLoadedForMutation`).
    @Published private(set) var isLoaded = false

    private let key = "moumusic.localPlaylists.v1"
    private var loadTask: Task<Void, Never>?
    /// Serial queue for encode + write so a mutation never pays
    /// the full-library JSON encode on the main actor.
    private let persistQueue = DispatchQueue(label: "moumusic.localPlaylists.persist",
                                             qos: .utility)
    private var persistGeneration = 0

    private init() {
        loadTask = Task { [weak self] in
            let saved = await Task.detached(priority: .userInitiated) {
                Self.decodePersisted()
            }.value
            guard let self, !Task.isCancelled, !self.isLoaded else { return }
            self.playlists = saved
            self.isLoaded = true
            self.loadTask = nil
        }
    }

    private nonisolated static func decodePersisted() -> [LocalPlaylist] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = UserDefaults.standard.data(forKey: "moumusic.localPlaylists.v1"),
              let saved = try? decoder.decode([LocalPlaylist].self, from: data) else {
            return []
        }
        return saved
    }

    /// Mutations must never run against the pre-load empty state:
    /// persisting it would erase the stored library. The first
    /// mutation finishes the load synchronously instead (user
    /// actions happen long after the first frame, and by then the
    /// background decode has almost always landed).
    private func ensureLoadedForMutation() {
        guard !isLoaded else { return }
        loadTask?.cancel()
        loadTask = nil
        playlists = Self.decodePersisted()
        isLoaded = true
    }

    /// Finishes the launch decode synchronously for readers that
    /// must not observe the pre-load empty state (backup snapshots,
    /// account mirror sync). No-op once loaded.
    func ensureLoaded() {
        ensureLoadedForMutation()
    }

    func playlist(id: UUID) -> LocalPlaylist? {
        ensureLoadedForMutation()
        return playlists.first { $0.id == id }
    }

    /// Replaces the local library when restoring an app-data backup.  The
    /// decoded document is already source-aware, so no provider login is
    /// needed to restore it.
    func replacePlaylists(_ newPlaylists: [LocalPlaylist]) {
        // A backup restore replaces the library wholesale; the
        // pending background decode must not land afterwards and
        // overwrite the restored state.
        loadTask?.cancel()
        loadTask = nil
        isLoaded = true
        playlists = newPlaylists
        persist()
    }

    func containsRemotePlaylist(source: String, id: Int) -> Bool {
        containsRemotePlaylist(source: source, key: String(id))
    }

    func containsRemotePlaylist(source: String, key: String) -> Bool {
        ensureLoadedForMutation()
        return playlists.contains {
            $0.remoteSource == source && $0.remotePlaylistID == key
        }
    }

    /// Creates or updates a local mirror of a cloud playlist. Existing local
    /// imports are never matched by name; only an explicit provider + remote
    /// ID can be updated automatically.
    @discardableResult
    func upsertRemotePlaylist(
        source: String,
        remoteID: Int,
        name: String,
        coverURL: String?,
        sourceName: String,
        revision: Int,
        tracks: [Track]
    ) -> (id: UUID, inserted: Bool, changed: Bool) {
        upsertRemotePlaylist(source: source, remoteKey: String(remoteID), name: name, coverURL: coverURL,
                             sourceName: sourceName, revision: revision, tracks: tracks)
    }

    /// Same as the Int-id variant for providers whose playlist ids are strings.
    @discardableResult
    func upsertRemotePlaylist(
        source: String,
        remoteKey: String,
        name: String,
        coverURL: String?,
        sourceName: String,
        revision: Int,
        tracks: [Track]
    ) -> (id: UUID, inserted: Bool, changed: Bool) {
        ensureLoadedForMutation()
        let normalizedTracks = tracks.map { $0.normalizedForLXPlayback() }
        if let index = playlists.firstIndex(where: {
            $0.remoteSource == source && $0.remotePlaylistID == remoteKey
        }) {
            let old = playlists[index]
            let changed = old.name != name
                || old.coverURL != coverURL
                || old.remoteRevision != revision
                || old.tracks != normalizedTracks
            guard changed else {
                return (old.id, false, false)
            }
            playlists[index].name = name
            playlists[index].coverURL = coverURL
            playlists[index].sourceName = sourceName
            playlists[index].tracks = normalizedTracks
            playlists[index].remoteRevision = revision
            persist()
            return (old.id, false, true)
        }

        let playlist = LocalPlaylist(
            name: name,
            coverURL: coverURL,
            sourceName: sourceName,
            tracks: normalizedTracks,
            remoteSource: source,
            remotePlaylistID: remoteKey,
            remoteRevision: revision
        )
        playlists.insert(playlist, at: 0)
        persist()
        return (playlist.id, true, true)
    }

    @discardableResult
    func create(name: String, tracks: [Track] = [], coverURL: String? = nil,
                sourceName: String? = nil) -> UUID? {
        ensureLoadedForMutation()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let playlist = LocalPlaylist(name: trimmed, coverURL: coverURL,
                                     sourceName: sourceName, tracks: tracks)
        playlists.insert(playlist, at: 0)
        persist()
        return playlist.id
    }

    func rename(id: UUID, name: String) {
        ensureLoadedForMutation()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[index].name = trimmed
        persist()
    }

    func delete(id: UUID) {
        ensureLoadedForMutation()
        playlists.removeAll { $0.id == id }
        persist()
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        ensureLoadedForMutation()
        playlists.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    func add(_ track: Track, to playlistID: UUID) {
        ensureLoadedForMutation()
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        let key = trackKey(track)
        guard !playlists[index].tracks.contains(where: { trackKey($0) == key }) else {
            FeedbackCenter.shared.show("歌曲已经在这个歌单中", kind: .info)
            return
        }
        playlists[index].tracks.append(track)
        persist()
        FeedbackCenter.shared.show("已添加到「\(playlists[index].name)」", kind: .success)
    }

    /// Adds a group of tracks while preserving the order supplied by the caller.
    /// Local playlists are source-agnostic, so duplicates are skipped using the
    /// same source-aware key as the single-track API.
    @discardableResult
    func add(_ tracks: [Track], to playlistID: UUID) -> Int {
        ensureLoadedForMutation()
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else { return 0 }

        var existingKeys = Set(playlists[index].tracks.map(trackKey))
        var added = 0
        for track in tracks {
            let key = trackKey(track)
            guard existingKeys.insert(key).inserted else { continue }
            playlists[index].tracks.append(track)
            added += 1
        }

        if added > 0 { persist() }
        return added
    }

    func remove(_ track: Track, from playlistID: UUID) {
        ensureLoadedForMutation()
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        let key = trackKey(track)
        playlists[index].tracks.removeAll { trackKey($0) == key }
        persist()
    }

    func remove(_ tracks: [Track], from playlistID: UUID) {
        ensureLoadedForMutation()
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        let keys = Set(tracks.map(trackKey))
        guard !keys.isEmpty else { return }
        playlists[index].tracks.removeAll { keys.contains(trackKey($0)) }
        persist()
    }

    @discardableResult
    func importPlaylist(from input: String) async throws -> UUID {
        let imported = try await PlaylistImportService.importPlaylist(from: input)
        let id = create(name: imported.name, tracks: imported.tracks,
                        coverURL: imported.coverURL, sourceName: imported.sourceName)
        guard let id else { throw PlaylistImportError.invalidFormat }
        return id
    }

    func exportText(_ playlist: LocalPlaylist) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(playlist),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    }

    /// Encode + write off the main actor. The snapshot is taken
    /// synchronously (value types, so it cannot drift), the
    /// generation counter drops writes that a newer mutation has
    /// already superseded, and the serial queue keeps the writes
    /// ordered. `UserDefaults` writes are thread-safe.
    private func persist() {
        let snapshot = playlists
        persistGeneration &+= 1
        let generation = persistGeneration
        let key = self.key
        persistQueue.async { [weak self] in
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(snapshot) else { return }
            UserDefaults.standard.set(data, forKey: key)
            Task { @MainActor [weak self] in
                guard let self, self.persistGeneration == generation else { return }
                AppDataBackupManager.shared.scheduleAutomaticBackup()
            }
        }
    }

    private func trackKey(_ track: Track) -> String {
        let source = track.source ?? "wy"
        let mid = track.sourceMetadata["songmid"] ?? track.sourceMetadata["id"] ?? String(track.id)
        return "\(source)|\(mid)|\(track.name.lowercased())|\(track.artistNames.lowercased())"
    }
}

private struct ImportedPlaylist {
    let name: String
    let coverURL: String?
    let sourceName: String?
    let tracks: [Track]
}

private enum PlaylistImportService {
    static func importPlaylist(from input: String) async throws -> ImportedPlaylist {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw PlaylistImportError.emptyInput }

        // A share sheet often gives us a sentence rather than a bare URL,
        // for example: “这是我收藏的歌单 https://y.qq.com/...”。Extract
        // every URL first and try recognized playlist links in order.
        let candidates = extractURLs(from: value)
        if !candidates.isEmpty {
            var lastError: Error?
            for url in candidates {
                do {
                    return try await importRemotePlaylist(from: url)
                } catch PlaylistImportError.unsupportedLink {
                    // 不是可识别的歌单链接，继续试下一个。
                    continue
                } catch {
                    lastError = error
                }
            }
            throw lastError ?? PlaylistImportError.unsupportedLink
        }

        if let data = value.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) {
            return try importJSON(object)
        }

        throw PlaylistImportError.invalidFormat
    }

    private enum RemotePlaylistPlatform {
        case netease
        case qishui
        case catalog(LXCatalogPlatform)

        var displayName: String {
            switch self {
            case .netease: return LXCatalogPlatform.wy.displayName
            case .qishui: return "汽水音乐"
            case .catalog(let platform): return platform.displayName
            }
        }
    }

    private struct RemotePlaylistReference {
        let platform: RemotePlaylistPlatform
        let id: String
    }

    private static func importRemotePlaylist(from url: URL) async throws -> ImportedPlaylist {
        let resolvedURL = (try? await resolveRedirect(from: url)) ?? url
        var reference = playlistReference(from: resolvedURL) ?? playlistReference(from: url)
        // 汽水短链（qishui.douyin.com/s/…）跳转后也不一定带 ID，
        // 需要抓页面 HTML 才能拿到 playlist_id。
        if reference == nil {
            reference = await qishuiShortLinkReference(from: resolvedURL)
        }
        if reference == nil {
            reference = await qishuiShortLinkReference(from: url)
        }
        guard let reference else {
            throw PlaylistImportError.unsupportedLink
        }

        switch reference.platform {
        case .netease:
            return try await importNeteasePlaylist(id: reference.id)
        case .qishui:
            return try await importQishuiPlaylist(id: reference.id)
        case .catalog(let platform):
            guard platform != .aggregate else { throw PlaylistImportError.unsupportedLink }
            do {
                let detail = try await LXCatalogService.playlistDetail(source: platform,
                                                                         id: reference.id)
                guard !detail.tracks.isEmpty else { throw PlaylistImportError.noTracks }
                return ImportedPlaylist(
                    name: detail.name,
                    coverURL: detail.coverURL,
                    sourceName: platform.displayName,
                    tracks: detail.tracks
                )
            } catch let error as PlaylistImportError {
                throw error
            } catch {
                throw PlaylistImportError.invalidFormat
            }
        }
    }

    private static func importQishuiPlaylist(id: String) async throws -> ImportedPlaylist {
        do {
            let page = try await QishuiCatalogService.playlistDetail(id: id, limit: 1000)
            guard !page.tracks.isEmpty else { throw PlaylistImportError.noTracks }
            return ImportedPlaylist(name: page.name,
                                    coverURL: page.coverURL,
                                    sourceName: RemotePlaylistPlatform.qishui.displayName,
                                    tracks: page.tracks)
        } catch let error as PlaylistImportError {
            throw error
        } catch {
            throw PlaylistImportError.invalidFormat
        }
    }

    /// 汽水短链：先看 URL 里有没有 playlist_id，没有就抓分享页 HTML 再匹配。
    private static func qishuiShortLinkReference(from url: URL) async -> RemotePlaylistReference? {
        guard let host = url.host?.lowercased(), host.contains("qishui") else { return nil }
        if let id = qishuiPlaylistID(from: url) {
            return RemotePlaylistReference(platform: .qishui, id: id)
        }
        guard let html = try? await fetchHTML(url),
              let id = qishuiPlaylistID(fromHTML: html) else { return nil }
        return RemotePlaylistReference(platform: .qishui, id: id)
    }

    private static func qishuiPlaylistID(from url: URL) -> String? {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let query = Dictionary((components?.queryItems ?? []).map {
            ($0.name.lowercased(), $0.value ?? "")
        }, uniquingKeysWith: { first, _ in first })
        if let id = query["playlist_id"] ?? query["playlistid"],
           id.range(of: #"^\d{6,}$"#, options: .regularExpression) != nil {
            return id
        }
        return nil
    }

    private static func qishuiPlaylistID(fromHTML html: String) -> String? {
        let pattern = #"playlist_id[^0-9]{0,8}(\d{6,})"#
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(html.startIndex..., in: html)
        guard let match = expression.firstMatch(in: html, range: range),
              match.numberOfRanges > 1,
              let idRange = Range(match.range(at: 1), in: html) else { return nil }
        return String(html[idRange])
    }

    private static func importNeteasePlaylist(id: String) async throws -> ImportedPlaylist {
        guard let playlistID = Int(id) else { throw PlaylistImportError.unsupportedLink }

        var components = URLComponents(string: "https://music.163.com/api/v6/playlist/detail")!
        components.queryItems = [
            URLQueryItem(name: "id", value: String(playlistID)),
            URLQueryItem(name: "n", value: "1000"),
        ]
        let root = try await fetchJSONObject(components.url!)
        if let code = integer(root["code"]), code != 200 {
            throw PlaylistImportError.invalidFormat
        }
        guard let playlist = (root["playlist"] as? [String: Any])
                ?? ((root["result"] as? [String: Any])?["playlist"] as? [String: Any]) else {
            throw PlaylistImportError.invalidFormat
        }

        var tracks = collectTracks(from: playlist["tracks"] ?? [], defaultSource: "wy")
        let ids = (playlist["trackIds"] as? [[String: Any]])?
            .compactMap { string($0["id"]) }
            .filter { !$0.isEmpty } ?? []
        // The v6 endpoint deliberately returns only a preview in `tracks`
        // even when n=1000. Fetch the full trackIds list so a shared playlist
        // is not silently truncated to ten songs.
        if tracks.count < ids.count, !ids.isEmpty {
            var detailComponents = URLComponents(string: "https://music.163.com/api/song/detail")!
            detailComponents.queryItems = [
                URLQueryItem(name: "ids", value: "[\(ids.joined(separator: ","))]"),
            ]
            if let details = try? await fetchJSONObject(detailComponents.url!) {
                let detailedTracks = collectTracks(from: details["songs"] ?? details["data"] ?? details,
                                                    defaultSource: "wy")
                if !detailedTracks.isEmpty { tracks = detailedTracks }
            }
        }
        guard !tracks.isEmpty else { throw PlaylistImportError.noTracks }

        let name = string(playlist["name"]) ?? "网易云歌单 \(playlistID)"
        let cover = string(playlist["coverImgUrl"])
            ?? string(playlist["picUrl"])
            ?? string(playlist["cover"])
        return ImportedPlaylist(name: name, coverURL: cover,
                                sourceName: "网易云", tracks: tracks)
    }

    private static func fetchHTML(_ url: URL) async throws -> String {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        let (data, _) = try await URLSession.shared.data(for: request)
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Finds the public playlist identifier in a platform share URL. The
    /// patterns intentionally stay provider-specific so a song or artist URL
    /// cannot accidentally be imported as a playlist.
    private static func playlistReference(from url: URL) -> RemotePlaylistReference? {
        guard let host = url.host?.lowercased() else { return nil }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let query = Dictionary((components?.queryItems ?? []).map {
            ($0.name.lowercased(), $0.value ?? "")
        }, uniquingKeysWith: { first, _ in first })
        let parts = url.path.split(separator: "/").map(String.init)

        func firstID(after markers: [String]) -> String? {
            for marker in markers {
                guard let index = parts.firstIndex(where: { $0.lowercased() == marker }),
                      index + 1 < parts.count else { continue }
                let value = parts[index + 1].split(separator: ".").first.map(String.init) ?? ""
                if !value.isEmpty { return value }
            }
            return nil
        }

        if host.contains("163cn.tv") || host.contains("music.163.com") {
            let path = url.path.lowercased()
            let fragment = url.fragment?.lowercased() ?? ""
            guard host.contains("163cn.tv") || path.contains("playlist") || fragment.contains("playlist") else {
                return nil
            }
            if let id = neteasePlaylistID(from: url) {
                return RemotePlaylistReference(platform: .netease, id: String(id))
            }
            return nil
        }

        if host.contains("qishui.com") || host.contains("qishui.douyin.com") {
            let id = query["playlist_id"] ?? query["playlistid"]
            guard let id, id.range(of: #"^\d{6,}$"#, options: .regularExpression) != nil else {
                return nil
            }
            return RemotePlaylistReference(platform: .qishui, id: id)
        }

        if host == "y.qq.com" || host.hasSuffix(".y.qq.com") || host == "c.y.qq.com" {
            let id = query["disstid"] ?? query["playlistid"] ?? query["playlist_id"]
                ?? firstID(after: ["playlist", "playsquare"])
            guard let id, !id.isEmpty else { return nil }
            return RemotePlaylistReference(platform: .catalog(.tx), id: id)
        }

        if host.contains("kugou.com") {
            let id = query["globalid"] ?? query["listid"] ?? query["playlistid"]
                ?? firstID(after: ["single", "playlist", "special"])
            guard let id, !id.isEmpty else { return nil }
            // Kugou's newer share page appends the adapter and page size,
            // e.g. `/single/12345-5-9999.html`; the detail adapter expects
            // only the numeric special ID.
            let normalizedID: String
            if let first = id.split(separator: "-").first,
               Int(first) != nil {
                normalizedID = String(first)
            } else {
                normalizedID = id
            }
            return RemotePlaylistReference(platform: .catalog(.kg), id: normalizedID)
        }

        return nil
    }

    private static func extractURLs(from text: String) -> [URL] {
        let pattern = #"https?://[^\s<>\"'，。！？；、）)\]}]+"#
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let range = NSRange(text.startIndex..., in: text)
        return expression.matches(in: text, range: range).compactMap { match in
            guard let matchRange = Range(match.range, in: text) else { return nil }
            var raw = String(text[matchRange])
            while let last = raw.last, ".,!?;:，。！？；、".contains(last) {
                raw.removeLast()
            }
            guard let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return nil }
            return url
        }
    }

    private static func resolveRedirect(from url: URL) async throws -> URL {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        let (_, response) = try await URLSession.shared.data(for: request)
        return response.url ?? url
    }

    private static func fetchJSONObject(_ url: URL) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PlaylistImportError.invalidFormat
        }
        return object
    }

    private static func neteasePlaylistID(from url: URL) -> Int? {
        func queryID(_ components: URLComponents?) -> Int? {
            components?.queryItems?.first(where: { $0.name.lowercased() == "id" })?.value
                .flatMap(Int.init)
        }

        if let id = queryID(URLComponents(url: url, resolvingAgainstBaseURL: false)) {
            return id
        }
        if let fragment = url.fragment,
           let id = queryID(URLComponents(string: fragment)) {
            return id
        }
        let parts = url.path.split(separator: "/").map(String.init)
        if let index = parts.firstIndex(where: { $0.lowercased() == "playlist" }),
           index + 1 < parts.count {
            return Int(parts[index + 1])
        }
        return nil
    }

    private static func importJSON(_ object: Any, defaultSource: String? = nil) throws -> ImportedPlaylist {
        let tracks = collectTracks(from: object, defaultSource: defaultSource)
        guard !tracks.isEmpty else { throw PlaylistImportError.noTracks }
        let root = object as? [String: Any]
        let name = string(root?["name"])
            ?? string(root?["title"])
            ?? string(root?["playlistName"])
            ?? "导入歌单"
        let cover = string(root?["coverURL"])
            ?? string(root?["coverUrl"])
            ?? string(root?["picUrl"])
            ?? string(root?["coverImgUrl"])
        return ImportedPlaylist(name: name, coverURL: cover,
                                sourceName: string(root?["source"]), tracks: tracks)
    }

    private static func collectTracks(from object: Any, defaultSource: String? = nil) -> [Track] {
        if let array = object as? [Any] {
            return array.flatMap { collectTracks(from: $0, defaultSource: defaultSource) }
        }
        guard let dictionary = object as? [String: Any] else { return [] }
        if let track = makeTrack(dictionary, defaultSource: defaultSource) { return [track] }

        let keys = ["tracks", "songs", "musicList", "musiclist", "list", "playlist", "data", "result"]
        for key in keys {
            if let nested = dictionary[key] {
                let tracks = collectTracks(from: nested, defaultSource: defaultSource)
                if !tracks.isEmpty { return tracks }
            }
        }
        return []
    }

    private static func makeTrack(_ value: [String: Any], defaultSource: String? = nil) -> Track? {
        let name = string(value["name"]) ?? string(value["songName"])
            ?? string(value["SongName"]) ?? string(value["title"])
            ?? string(value["songname"])
        guard let name, !name.isEmpty else { return nil }

        let artistValue = value["artists"] ?? value["ar"]
        let artistNames: [String]
        if let array = artistValue as? [[String: Any]] {
            artistNames = array.compactMap { string($0["name"]) }
        } else if let array = artistValue as? [String] {
            artistNames = array
        } else {
            let text = string(value["artist"]) ?? string(value["singer"])
                ?? string(value["singername"]) ?? string(value["Singers"])
                ?? string(value["artistNames"]) ?? "未知歌手"
            artistNames = text.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        let artists = artistNames.enumerated().map { ArtistRef(id: $0.offset, name: $0.element) }
        let albumValue = value["album"] ?? value["al"]
        let albumDictionary = albumValue as? [String: Any]
        let albumName = string(albumDictionary?["name"])
            ?? string(value["albumName"]) ?? string(value["albumname"]) ?? ""
        let cover = string(albumDictionary?["picUrl"])
            ?? string(albumDictionary?["pic"])
            ?? string(value["coverURL"])
            ?? string(value["picUrl"])
            ?? string(value["img"])
        let rawID = string(value["id"]) ?? string(value["songid"])
            ?? string(value["songId"]) ?? string(value["songmid"])
            ?? string(value["mid"]) ?? string(value["hash"])
        guard let rawID, !rawID.isEmpty else { return nil }
        let id = Int(rawID) ?? stableID(rawID)
        guard id > 0 else { return nil }

        var metadata: [String: String] = [:]
        for key in ["songmid", "songMid", "songId", "hash", "FileHash", "copyrightId",
                    "albumId", "strMediaMid", "albumMid", "id"] {
            if let value = string(value[key]), !value.isEmpty { metadata[key] = value }
        }
        let source = string(value["source"])?.lowercased() ?? defaultSource
        return Track(id: id, name: name, artists: artists,
                     album: AlbumRef(id: Int(string(albumDictionary?["id"]) ?? "") ?? 0,
                                    name: albumName, picUrl: cover),
                     durationMS: durationMS(value), source: source,
                     sourceMetadata: metadata)
    }

    private static func durationMS(_ value: [String: Any]) -> Int {
        let raw = value["durationMS"] ?? value["dt"] ?? value["duration"] ?? value["interval"]
            ?? value["Duration"]
        if let number = raw as? NSNumber { return Int(number.doubleValue) }
        guard let text = string(raw) else { return 0 }
        if text.contains(":") {
            let parts = text.split(separator: ":").compactMap { Double($0) }
            if parts.count == 2 { return Int((parts[0] * 60 + parts[1]) * 1000) }
        }
        let number = Double(text) ?? 0
        return Int(number < 1000 ? number * 1000 : number)
    }

    private static func string(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func integer(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) }
        return nil
    }

    private static func stableID(_ value: String) -> Int {
        var hash: UInt64 = 2_166_136_261
        for byte in value.utf8 { hash = (hash ^ UInt64(byte)) &* 16_777_619 }
        return Int(hash & 0x7fff_ffff)
    }

}
