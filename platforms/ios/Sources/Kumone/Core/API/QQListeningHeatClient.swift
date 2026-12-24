import Foundation

/// Host-built QQ「在听热度榜」(fix265).
///
/// QQ's official chart system has no listening-heat chart
/// (probed 2026-12-24: `musicToplist.ToplistInfoServer`
/// GetAll plus hidden topId scan 1-250, and
/// `music.listening.ListeningSvr` exposes no chart method),
/// and the QQ plugin's charts capability has no such chart
/// either. The user directed a host-assembled chart with
/// the non-official nature stated on the page: the
/// candidate pool is QQ 热歌榜 300 + 飙升榜 100 + 新歌榜
/// 100 (official toplist details, deduplicated), each
/// song's real-time listening count comes from the
/// official per-song `QueryListeningEntrance` cnt (the
/// same figure the official heat page shows per song),
/// sorted descending, top 100. Songs outside the pool
/// cannot enter; the page says so.
///
/// 日榜 is that live ranking. 总榜 has no official
/// calibre to copy, so it is the peak count this device
/// has recorded per song since the page was first opened
/// (persisted locally, updated on every fresh 日榜 fetch,
/// pool songs only) — labelled as a local peak record on
/// the page, never as an official total.
///
/// This is a host read-side capability in the same class
/// as Star Mix / 广场分类 (fix172/fix182): it only reads
/// chart and count data over the reporter's musicu
/// transport; catalogue, accounts and playback resolution
/// stay on the plugin single path, and tracks are shaped
/// by the same mapper as the 猜你喜欢 stream so downstream
/// playback cannot tell them apart. Nothing here runs on
/// the playback path.
enum QQListeningHeatClient {
    struct Entry: Identifiable {
        let track: Track
        /// 日榜: live listening count. 总榜: local peak.
        let count: Int
        var id: String { track.playbackKey }
    }

    struct ChartResult {
        let daily: [Entry]
        let total: [Entry]
        /// Deduplicated candidate-pool size this fetch used.
        let poolCount: Int
        /// Pool songs whose count query failed and which
        /// therefore did not enter the ranking.
        let failedCount: Int
        /// Official charts that failed to load this fetch
        /// (the ranking was built from the rest).
        let missingCharts: [String]
        let fetchedAt: Date
    }

    /// Official pool charts: (topId, display name, size).
    private static let poolCharts: [(topID: Int, name: String, size: Int)] = [
        (26, "热歌榜", 300),
        (62, "飙升榜", 100),
        (27, "新歌榜", 100),
    ]

    /// musicu accepts at most ~30 sub-requests per POST
    /// for this method (probed 2026-12-24: 30 ok, 40
    /// rejected with code 500000), so counts are fetched
    /// in batches of 30 with at most 4 batches in flight.
    private static let countBatchSize = 30
    private static let countConcurrency = 4
    private static let chartLimit = 100
    private static let cacheLifetime: TimeInterval = 10 * 60

    @MainActor private static var cached: ChartResult?
    @MainActor private static var cachedAt: Date?

    /// The chart, from the 10-minute in-memory cache when
    /// fresh. `progress` reports (counted, pool) while a
    /// fresh fetch runs so the page can show real progress
    /// instead of a bare spinner for the ~14 count batches.
    @MainActor
    static func chart(
        force: Bool = false,
        progress: @escaping @MainActor @Sendable (Int, Int) -> Void = { _, _ in }
    ) async throws -> ChartResult {
        if !force, let cached, let cachedAt,
           Date().timeIntervalSince(cachedAt) < cacheLifetime {
            return cached
        }
        let result = try await fetch(progress: progress)
        cached = result
        cachedAt = result.fetchedAt
        return result
    }

    @MainActor
    private static func fetch(
        progress: @escaping @MainActor @Sendable (Int, Int) -> Void
    ) async throws -> ChartResult {
        let pool = try await candidatePool()
        guard !pool.songs.isEmpty else {
            throw QQHostMusicuError(
                code: nil, detail: "在听热度榜候选池为空（热歌/飙升/新歌榜均未取到）")
        }
        progress(0, pool.songs.count)
        let counts = await listeningCounts(
            songIDs: pool.songs.map(\.songID), progress: progress)
        var ranked: [(order: Int, entry: Entry)] = []
        var failed = 0
        for (index, song) in pool.songs.enumerated() {
            if let count = counts[index] {
                ranked.append((index, Entry(track: song.track, count: count)))
            } else {
                failed += 1
            }
        }
        guard !ranked.isEmpty else {
            throw QQHostMusicuError(
                code: nil, detail: "在听人数全部获取失败，请稍后重试")
        }
        ranked.sort {
            $0.entry.count != $1.entry.count
                ? $0.entry.count > $1.entry.count
                : $0.order < $1.order
        }
        let now = Date()
        let total = updatePeaks(
            with: ranked.map { (songID: pool.songs[$0.order].songID, entry: $0.entry) },
            now: now)
        return ChartResult(
            daily: Array(ranked.prefix(chartLimit).map(\.entry)),
            total: total,
            poolCount: pool.songs.count,
            failedCount: failed,
            missingCharts: pool.missingCharts,
            fetchedAt: now)
    }

    // MARK: - Candidate pool

    private struct PoolSong {
        let songID: Int
        let track: Track
    }

    private static func candidatePool() async throws
        -> (songs: [PoolSong], missingCharts: [String])
    {
        let requests = poolCharts.map { chart in
            QQDurationReporter.HostMusicuRequest(
                module: "musicToplist.ToplistInfoServer",
                method: "GetDetail",
                param: ["topId": chart.topID, "offset": 0,
                        "num": chart.size, "period": ""])
        }
        let blocks = try await QQDurationReporter.shared.hostMusicuBatch(requests)
        var songs: [PoolSong] = []
        var seen = Set<Int>()
        var missing: [String] = []
        for (index, chart) in poolCharts.enumerated() {
            let rows = blocks[index]?["songInfoList"] as? [Any] ?? []
            if rows.isEmpty { missing.append(chart.name) }
            for row in rows {
                guard let object = row as? [String: Any],
                      let songID = intValue(object["id"]), songID > 0,
                      seen.insert(songID).inserted,
                      let track = QQGuessStreamClient.track(
                        fromQQSongObject: QQGuessStreamClient.unwrap(object))
                else { continue }
                songs.append(PoolSong(songID: songID, track: track))
            }
        }
        return (songs, missing)
    }

    // MARK: - Listening counts

    /// Per-song counts aligned with `songIDs`; nil where
    /// that song's query failed. A failed batch marks its
    /// whole batch nil and the rest still rank — partial
    /// failure degrades the pool, never the page.
    @MainActor
    private static func listeningCounts(
        songIDs: [Int],
        progress: @escaping @MainActor @Sendable (Int, Int) -> Void
    ) async -> [Int?] {
        let chunks: [[Int]] = stride(from: 0, to: songIDs.count, by: countBatchSize)
            .map { Array(songIDs.dropFirst($0).prefix(countBatchSize)) }
        var counts = [Int?](repeating: nil, count: songIDs.count)
        var counted = 0
        _ = await PlaylistLoadConcurrency.mapProgressive(
            chunks, maxConcurrent: countConcurrency
        ) { chunk in
            await countBatch(songIDs: chunk)
        } onResult: { chunkIndex, batchCounts in
            let base = chunkIndex * countBatchSize
            for (offset, count) in batchCounts.enumerated()
            where base + offset < counts.count {
                counts[base + offset] = count
            }
            counted += batchCounts.count
            progress(counted, songIDs.count)
        }
        return counts
    }

    private static func countBatch(songIDs: [Int]) async -> [Int?] {
        let requests = songIDs.map { songID in
            QQDurationReporter.HostMusicuRequest(
                module: "music.listening.ListeningSvr",
                method: "QueryListeningEntrance",
                param: ["songID": songID, "songType": 1, "from": 0])
        }
        guard let blocks = try? await QQDurationReporter.shared
            .hostMusicuBatch(requests)
        else {
            return [Int?](repeating: nil, count: songIDs.count)
        }
        return blocks.map { block in
            guard let block, let count = intValue(block["cnt"]) else { return nil }
            return max(count, 0)
        }
    }

    // MARK: - Local peak record （总榜）

    private struct PeakRecord: Codable {
        let songID: Int
        var peak: Int
        var peakDate: Date
        var track: Track
    }

    private static let peaksKey = "qqListeningHeatPeaks.v1"
    /// Stored peaks are capped well above the chart size
    /// so songs can re-enter; the tail beyond this is
    /// dropped by peak order.
    private static let peaksCap = 300

    @MainActor
    private static func updatePeaks(
        with ranked: [(songID: Int, entry: Entry)], now: Date
    ) -> [Entry] {
        var records: [Int: PeakRecord] = [:]
        if let data = UserDefaults.standard.data(forKey: peaksKey),
           let decoded = try? JSONDecoder().decode([PeakRecord].self, from: data) {
            for record in decoded { records[record.songID] = record }
        }
        for item in ranked {
            if var record = records[item.songID] {
                record.track = item.entry.track
                if item.entry.count > record.peak {
                    record.peak = item.entry.count
                    record.peakDate = now
                }
                records[item.songID] = record
            } else {
                records[item.songID] = PeakRecord(
                    songID: item.songID, peak: item.entry.count,
                    peakDate: now, track: item.entry.track)
            }
        }
        let sorted = records.values.sorted {
            $0.peak != $1.peak ? $0.peak > $1.peak : $0.songID < $1.songID
        }
        if let data = try? JSONEncoder().encode(Array(sorted.prefix(peaksCap))) {
            UserDefaults.standard.set(data, forKey: peaksKey)
        }
        return sorted.prefix(chartLimit).map {
            Entry(track: $0.track, count: $0.peak)
        }
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }
}
