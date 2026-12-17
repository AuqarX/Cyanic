import Foundation

struct QQMusicTrackMatch: Codable, Hashable, Sendable {
    let id: Int64
    let title: String
    let album: String
    let artist: String
    let durationSeconds: Int
}

actor QQMusicLyricMatchStore {
    private struct Entry: Codable {
        var match: QQMusicTrackMatch
        var storedAt: Date
    }

    /// Match entries expire so a stale or wrong match cannot
    /// block QQ lyrics forever (build130), and the store is
    /// capped for long-run hygiene.
    private static let entryTTL: TimeInterval = 30 * 24 * 60 * 60
    private static let maxEntries = 2_000

    private let fileURL: URL
    private var entries: [String: Entry]?
    private var persistTask: Task<Void, Never>?

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL
    }

    func match(for neteaseSongID: Int) -> QQMusicTrackMatch? {
        loadIfNeeded()
        guard let entry = entries?[String(neteaseSongID)] else {
            return nil
        }
        guard Date().timeIntervalSince(entry.storedAt) < Self.entryTTL else {
            entries?[String(neteaseSongID)] = nil
            schedulePersist()
            return nil
        }
        return entry.match
    }

    func set(_ match: QQMusicTrackMatch, for neteaseSongID: Int) {
        loadIfNeeded()
        entries?[String(neteaseSongID)] = Entry(match: match, storedAt: Date())
        pruneIfNeeded()
        schedulePersist()
    }

    func remove(for neteaseSongID: Int) {
        loadIfNeeded()
        guard entries?[String(neteaseSongID)] != nil else { return }
        entries?[String(neteaseSongID)] = nil
        schedulePersist()
    }

    private func pruneIfNeeded() {
        guard var entries, entries.count > Self.maxEntries else { return }
        let now = Date()
        entries = entries.filter {
            now.timeIntervalSince($0.value.storedAt) < Self.entryTTL
        }
        if entries.count > Self.maxEntries {
            let oldest = entries.sorted { $0.value.storedAt < $1.value.storedAt }
            for entry in oldest.prefix(entries.count - Self.maxEntries) {
                entries[entry.key] = nil
            }
        }
        self.entries = entries
    }

    private func loadIfNeeded() {
        guard entries == nil else { return }
        guard let data = try? Data(contentsOf: fileURL) else {
            entries = [:]
            return
        }
        if let stored = try? JSONDecoder().decode(
            [String: Entry].self,
            from: data
        ) {
            entries = stored
            return
        }
        // Legacy format (bare match dictionary): adopt with a
        // fresh timestamp so entries age out from now.
        if let legacy = try? JSONDecoder().decode(
            [String: QQMusicTrackMatch].self,
            from: data
        ) {
            let now = Date()
            entries = legacy.mapValues { Entry(match: $0, storedAt: now) }
            return
        }
        entries = [:]
    }

    private func schedulePersist() {
        persistTask?.cancel()
        persistTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            await self?.persistNow()
        }
    }

    private func persistNow() {
        guard let entries,
              let data = try? JSONEncoder().encode(entries) else {
            return
        }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: fileURL, options: .atomic)
    }

    private static var defaultFileURL: URL {
        let root = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return root
            .appendingPathComponent("MeloX", isDirectory: true)
            .appendingPathComponent("Lyrics", isDirectory: true)
            .appendingPathComponent("qq-matches.json")
    }
}
