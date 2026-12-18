import Foundation
import Observation
import Combine

enum FavoriteCollectionKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case playlist
    case album
    case artist

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .playlist: return "歌单"
        case .album: return "专辑"
        case .artist: return "歌手"
        }
    }
}

/// Local collection bookmarks are intentionally independent from provider
/// subscriptions. This keeps an imported LX playlist or a QQ album
/// usable even when the user is not logged in to that provider.
/// Bookmarks from removed platforms stay stored as-is (source is a
/// plain string); they simply no longer sync officially.
struct FavoriteCollection: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let kind: FavoriteCollectionKind
    let source: String
    let providerID: String
    var name: String
    var coverURL: String?
    var subtitle: String?
    var updatedAt: Date

    init(kind: FavoriteCollectionKind, source: String, providerID: String,
         name: String, coverURL: String? = nil, subtitle: String? = nil,
         updatedAt: Date = .now) {
        self.kind = kind
        self.source = source
        self.providerID = providerID
        self.id = FavoritesStore.key(kind: kind, source: source, providerID: providerID)
        self.name = name
        self.coverURL = coverURL
        self.subtitle = subtitle
        self.updatedAt = updatedAt
    }
}

@MainActor
@Observable
final class FavoritesStore {
    static let shared = FavoritesStore()

    private(set) var items: [FavoriteCollection] = [] {
        didSet { itemIDSet = Set(items.map(\.id)) }
    }
    /// Track likes are deliberately local.  Provider account likes are still
    /// exposed by AccountStore, but pressing the heart in the player must work
    /// for every LX source without requiring a provider login.
    private(set) var tracks: [Track] = [] {
        didSet { trackKeySet = Set(tracks.map(\.playbackKey)) }
    }
    /// O(1) 查找索引（性能治理，审计 #3）：与 tracks/items
    /// 同步维护，列表行每帧查询不再线性扫描并逐首构造
    /// playbackKey。语义与原线性扫描完全一致。
    private var trackKeySet: Set<String> = []
    private var itemIDSet: Set<String> = []
    /// False until both persisted lists have been decoded off the
    /// main actor. The store is touched while the root view (and
    /// the now-playing manager's like-command observer) is being
    /// built; decoding the full liked-track list synchronously in
    /// `init` used to sit on the first frame. Reads simply see
    /// empty lists for the first moments and refresh on publish;
    /// mutations finish the load synchronously first so a toggle
    /// can never persist the pre-load empty state over the stored
    /// one.
    private(set) var isLoaded = false

    @ObservationIgnored private let storageKey = "moumusic.favoriteCollections.v1"
    @ObservationIgnored private let trackStorageKey = "moumusic.favoriteTracks.v1"
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private let persistQueue = DispatchQueue(label: "moumusic.favorites.persist",
                                             qos: .utility)
    @ObservationIgnored private var persistGeneration = 0

    private init() {
        loadTask = Task { [weak self] in
            let decoded = await Task.detached(priority: .userInitiated) {
                Self.decodePersisted()
            }.value
            guard let self, !Task.isCancelled, !self.isLoaded else { return }
            self.items = decoded.items
            self.tracks = decoded.tracks
            self.isLoaded = true
            self.loadTask = nil
        }
    }

    private nonisolated static func decodePersisted()
        -> (items: [FavoriteCollection], tracks: [Track]) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var items: [FavoriteCollection] = []
        if let data = UserDefaults.standard.data(forKey: "moumusic.favoriteCollections.v1"),
           let saved = try? decoder.decode([FavoriteCollection].self, from: data) {
            items = saved.sorted { $0.updatedAt > $1.updatedAt }
        }
        var tracks: [Track] = []
        if let data = UserDefaults.standard.data(forKey: "moumusic.favoriteTracks.v1"),
           let saved = try? decoder.decode([Track].self, from: data) {
            tracks = saved
        }
        return (items, tracks)
    }

    private func ensureLoadedForMutation() {
        guard !isLoaded else { return }
        loadTask?.cancel()
        loadTask = nil
        let decoded = Self.decodePersisted()
        items = decoded.items
        tracks = decoded.tracks
        isLoaded = true
    }

    /// Finishes the launch decode synchronously for readers that
    /// must not observe the pre-load empty state (backup snapshots).
    /// No-op once loaded.
    func ensureLoaded() {
        ensureLoadedForMutation()
    }

    /// Async variant (build130): waits for the background
    /// launch decode instead of forcing it onto the main
    /// thread at startup. Falls back to the synchronous
    /// finish only if the load task somehow did not land.
    func awaitLoaded() async {
        if isLoaded { return }
        await loadTask?.value
        if !isLoaded { ensureLoaded() }
    }

    nonisolated static func key(kind: FavoriteCollectionKind, source: String, providerID: String) -> String {
        "\(kind.rawValue)|\(source)|\(providerID)"
    }

    func contains(kind: FavoriteCollectionKind, source: String, providerID: String) -> Bool {
        itemIDSet.contains(Self.key(kind: kind, source: source, providerID: providerID))
    }

    func contains(_ track: Track) -> Bool {
        trackKeySet.contains(track.playbackKey)
    }

    /// 已算好 playbackKey 的行走这里，避免重复构造 key。
    func contains(key: String) -> Bool {
        trackKeySet.contains(key)
    }

    /// Toggles a source-aware local favorite and returns its new state.
    @discardableResult
    func toggle(_ track: Track) -> Bool {
        ensureLoadedForMutation()
        if let index = tracks.firstIndex(where: { $0.playbackKey == track.playbackKey }) {
            tracks.remove(at: index)
            persistTracks()
            return false
        }

        tracks.insert(track, at: 0)
        persistTracks()
        return true
    }

    /// Explicitly sets a track's local favorite state. Official-sync
    /// paths use this after the official write reads back verified,
    /// so the local mirror never leads the official state.
    func setTrack(_ track: Track, liked: Bool) {
        ensureLoadedForMutation()
        if liked {
            if !trackKeySet.contains(track.playbackKey) {
                tracks.insert(track, at: 0)
                persistTracks()
            }
        } else if trackKeySet.contains(track.playbackKey) {
            tracks.removeAll { $0.playbackKey == track.playbackKey }
            persistTracks()
        }
    }

    /// Used by the backup importer.  De-duplicate by playbackKey so an older
    /// backup cannot create repeated rows after a newer local favorite exists.
    func replaceTracks(_ newTracks: [Track]) {
        // Wholesale restore: the pending background decode must
        // not land afterwards and overwrite the restored state.
        loadTask?.cancel()
        loadTask = nil
        isLoaded = true
        var seen = Set<String>()
        tracks = newTracks.filter { seen.insert($0.playbackKey).inserted }
        persistTracks()
    }

    func replaceCollections(_ newItems: [FavoriteCollection]) {
        loadTask?.cancel()
        loadTask = nil
        isLoaded = true
        items = newItems.sorted { $0.updatedAt > $1.updatedAt }
        persistCollections()
    }

    /// Toggles a bookmark and returns the new state.
    @discardableResult
    func toggle(kind: FavoriteCollectionKind, source: String, providerID: String,
                name: String, coverURL: String? = nil, subtitle: String? = nil) -> Bool {
        ensureLoadedForMutation()
        let id = Self.key(kind: kind, source: source, providerID: providerID)
        if itemIDSet.contains(id) {
            items.removeAll { $0.id == id }
            persistCollections()
            return false
        }

        let item = FavoriteCollection(kind: kind, source: source, providerID: providerID,
                                      name: name, coverURL: coverURL, subtitle: subtitle)
        items.insert(item, at: 0)
        persistCollections()
        return true
    }

    func remove(_ item: FavoriteCollection) {
        ensureLoadedForMutation()
        items.removeAll { $0.id == item.id }
        persistCollections()
    }

    /// Local bookmarks of one kind, newest first.
    func collections(kind: FavoriteCollectionKind) -> [FavoriteCollection] {
        items.filter { $0.kind == kind }
    }

    /// Explicitly sets a bookmark to the given state instead of toggling.
    /// Official-sync paths use this so the local mirror can be forced to the
    /// provider's read-back state (official state wins); a no-op when the
    /// bookmark already matches, except that name/cover refresh in place.
    func setCollected(kind: FavoriteCollectionKind, source: String, providerID: String,
                      name: String, coverURL: String? = nil, subtitle: String? = nil,
                      collected: Bool) {
        ensureLoadedForMutation()
        let id = Self.key(kind: kind, source: source, providerID: providerID)
        if collected {
            if let index = items.firstIndex(where: { $0.id == id }) {
                items[index].name = name
                if let coverURL { items[index].coverURL = coverURL }
                if let subtitle { items[index].subtitle = subtitle }
                items[index].updatedAt = .now
            } else {
                items.insert(FavoriteCollection(kind: kind, source: source, providerID: providerID,
                                                name: name, coverURL: coverURL, subtitle: subtitle),
                             at: 0)
            }
        } else {
            items.removeAll { $0.id == id }
        }
        persistCollections()
    }

    /// Encode + write off the main actor (same discipline as
    /// `LocalPlaylistStore.persist`): synchronous value snapshot,
    /// generation counter so only the newest write schedules the
    /// automatic backup, serial queue for ordering.
    private func persistCollections() {
        let snapshot = items
        persistGeneration &+= 1
        let generation = persistGeneration
        let key = storageKey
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

    private func persistTracks() {
        let snapshot = tracks
        persistGeneration &+= 1
        let generation = persistGeneration
        let key = trackStorageKey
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
}
