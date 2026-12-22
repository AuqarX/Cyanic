#if os(iOS)
import AVFoundation
import Foundation
import Network
import UIKit

/// Persistent cache for streamed audio (build131 存储空间改造).
///
/// The playback chain previously kept no on-disk copy of streamed
/// songs: every replay re-resolved and re-downloaded the file.
/// This manager stores progressive audio files (official direct
/// links and LX-resolved direct links) under Application Support
/// keyed by `playbackKey + quality`, so a replay at the same
/// requested tier starts from the local file. HLS playlists and
/// responses whose container cannot be identified are not cached;
/// user downloads live in `DownloadManager` and never enter here.
///
/// Eviction is LRU on `lastPlayedAt`. The entry for the track
/// currently playing is never evicted by a trim.
actor MusicCacheManager {
    static let shared = MusicCacheManager()

    /// Path cost for the cache-download gate: a second full
    /// download of the playing track is only worth its radio
    /// time on an unmetered path (or in the foreground, where
    /// the user can see the trade). Updated by NWPathMonitor.
    private var pathIsExpensive = false
    private var pathIsConstrained = false
    private let pathMonitor = NWPathMonitor()
    private var pathMonitorStarted = false

    private func startPathMonitorIfNeeded() {
        guard !pathMonitorStarted else { return }
        pathMonitorStarted = true
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let expensive = path.isExpensive
            let constrained = path.isConstrained
            Task { await self?.applyPathCost(expensive: expensive, constrained: constrained) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "cyanic.musicCache.path"))
    }

    private func applyPathCost(expensive: Bool, constrained: Bool) {
        pathIsExpensive = expensive
        pathIsConstrained = constrained
    }

    // MARK: - Limit options

    enum LimitOption: String, CaseIterable, Identifiable, Sendable {
        case automatic
        case none
        case m100
        case m200
        case m400
        case m600
        case m800
        case g1
        case g2
        case g4
        case g10
        case g20
        case g40

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .automatic: return "自动设置"
            case .none: return "不缓存"
            case .m100: return "100M"
            case .m200: return "200M"
            case .m400: return "400M"
            case .m600: return "600M"
            case .m800: return "800M"
            case .g1: return "1G"
            case .g2: return "2G"
            case .g4: return "4G"
            case .g10: return "10G"
            case .g20: return "20G"
            case .g40: return "40G"
            }
        }

        /// Fixed cap in bytes (decimal MB/GB, matching the labels);
        /// nil for the automatic option, whose cap is evaluated
        /// from the volume. `.none` caps at zero: writes stop,
        /// existing entries are kept until the user clears them.
        var fixedBytes: Int64? {
            switch self {
            case .automatic: return nil
            case .none: return 0
            case .m100: return 100_000_000
            case .m200: return 200_000_000
            case .m400: return 400_000_000
            case .m600: return 600_000_000
            case .m800: return 800_000_000
            case .g1: return 1_000_000_000
            case .g2: return 2_000_000_000
            case .g4: return 4_000_000_000
            case .g10: return 10_000_000_000
            case .g20: return 20_000_000_000
            case .g40: return 40_000_000_000
            }
        }
    }

    private static let limitDefaultsKey = "cyanic.musicCache.limit.v1"

    /// Synchronous read of the persisted choice for view
    /// initial state (avoids a first-frame wrong checkmark).
    nonisolated static var storedLimitOption: LimitOption {
        let raw = UserDefaults.standard.string(forKey: limitDefaultsKey)
        return raw.flatMap { LimitOption(rawValue: $0) } ?? .automatic
    }

    var limitOption: LimitOption {
        get {
            let raw = UserDefaults.standard.string(forKey: Self.limitDefaultsKey)
            return raw.flatMap(LimitOption.init(rawValue:)) ?? .automatic
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.limitDefaultsKey)
        }
    }

    /// Automatic cap: one tenth of the volume, never more than
    /// half of the currently available space, capped at 12G and
    /// rounded down to a whole 100M. Returns 0 when the volume
    /// cannot be read, which pauses new writes instead of
    /// guessing a cap. The ceiling was 30G until fix199: on a
    /// 512G phone the automatic cache alone could hold most
    /// of the app's 8GB footprint before the user ever picked
    /// a limit, so the default now stays near the g10 tier
    /// (explicit g20/g40 choices are unaffected).
    static func automaticLimitBytes(volumeTotal: Int64, volumeAvailable: Int64) -> Int64 {
        guard volumeTotal > 0, volumeAvailable > 0 else { return 0 }
        let byTotal = volumeTotal / 10
        let byAvailable = volumeAvailable / 2
        let capped = min(12_000_000_000, min(byTotal, byAvailable))
        return (capped / 100_000_000) * 100_000_000
    }

    /// Volume capacity cache (heat fix H34): the
    /// statfs read behind `.automatic` is reused for
    /// 60 s — free space moves slowly, and the cap is
    /// rounded to 100M steps anyway.
    private var cachedVolumeCapacity:
        (total: Int64, available: Int64, at: TimeInterval)?

    /// Effective cap for the stored option, evaluated against the
    /// live volume for `.automatic`.
    func effectiveLimitBytes() -> Int64 {
        if let fixed = limitOption.fixedBytes { return fixed }
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = cachedVolumeCapacity, now - cached.at < 60 {
            return Self.automaticLimitBytes(
                volumeTotal: cached.total,
                volumeAvailable: cached.available)
        }
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let values = try? home.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey
        ])
        let total = Int64(values?.volumeTotalCapacity ?? 0)
        let available = Int64(values?.volumeAvailableCapacityForImportantUsage ?? 0)
        cachedVolumeCapacity = (total, available, now)
        return Self.automaticLimitBytes(
            volumeTotal: total,
            volumeAvailable: available
        )
    }

    /// Stores the option and immediately trims to the new cap.
    /// Returns the effective cap after the change.
    @discardableResult
    func setLimit(_ option: LimitOption, protectedPlaybackKey: String?) -> Int64 {
        limitOption = option
        trim(protectedPlaybackKey: protectedPlaybackKey)
        return effectiveLimitBytes()
    }

    // MARK: - Entries

    struct Entry: Codable, Sendable, Identifiable {
        let id: String
        let playbackKey: String
        let title: String
        let artist: String
        /// Requested tier the entry answers to (menu-tier raw value).
        let quality: String
        let servedQuality: String?
        let providerLabel: String?
        let sourceLabel: String?
        let platform: String?
        let fileName: String
        let byteCount: Int64
        let durationSeconds: Double
        let createdAt: Date
        var lastPlayedAt: Date
    }

    /// 后台下载待入册记录（Coda 借鉴 #5）：下载由
    /// background URLSession 执行，入册所需元数据
    /// 先行落盘，App 被杀后凭本记录完成校验入册。
    struct PendingCacheDownload: Codable, Sendable {
        let id: String
        let playbackKey: String
        let title: String
        let artist: String
        let quality: String
        let servedQuality: String?
        let providerLabel: String?
        let sourceLabel: String?
        let platform: String?
        let streamURLString: String
        let trackDuration: Double
        var generation: Int
        let requestedAt: Date
    }

    struct Summary: Sendable {
        let byteCount: Int64
        let songCount: Int
        let entryCount: Int
    }

    struct ClearResult: Sendable {
        let fileCount: Int
        let byteCount: Int64
    }

    private let fileManager = FileManager.default
    private var entries: [String: Entry] = [:]
    /// playbackKey → entry ids (perf fix 1.5): a local-copy
    /// lookup answers every stored tier in one index hit
    /// instead of probing eight tier keys. Ids resolve
    /// through `entries` at query time, so timestamp-only
    /// updates (markPlayed) never stale the index.
    private var entryIDsByPlaybackKey: [String: [String]] = [:]
    /// Files already proven playable, by file name (perf
    /// fix 1.5): a file whose size and modification stamp
    /// still match its validation skips the AVAsset probe.
    /// Registration validates before entry creation, so a
    /// freshly cached file is stamped then and never pays
    /// the probe on its first play.
    private struct ValidationStamp: Equatable {
        let byteCount: Int64
        let modified: Date?
    }
    private var validatedStamps: [String: ValidationStamp] = [:]
    /// Manifest writes run on this serial queue (perf fix
    /// 1.4): encode+write no longer block the actor, and
    /// the queue preserves write order.
    private let saveQueue = DispatchQueue(
        label: "cyanic.music-cache.manifest", qos: .utility)
    /// Pending debounced manifest write for timestamp-only
    /// changes (markPlayed).
    private var pendingSaveTask: Task<Void, Never>?
    private var loaded = false
    private var inFlight: Set<String> = []
    private var pendingDownloads: [String: PendingCacheDownload] = [:]
    /// Byte-mirror sessions in progress (Coda borrow #8):
    /// playback bytes land in a mirror file instead of a
    /// second download. `slicePassed` records that playback
    /// survived the cache slice, matching the point where
    /// the old path would have started its download.
    private struct ActiveMirror {
        var pending: PendingCacheDownload
        var slicePassed = false
        /// Mirror reached full coverage before the cache
        /// slice: registration waits for the slice so a
        /// fast skip still leaves the track uncached,
        /// matching the old download path (review P2-1).
        var completedStatusCode: Int?
        var completedMimeType: String?
    }

    private var activeMirrors: [String: ActiveMirror] = [:]
    /// Bumped by `clearAll` so a download that finishes after a
    /// clear cannot resurrect entries the user just deleted.
    private var generation = 0

    private nonisolated static var cacheDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoMusic", isDirectory: true)
            .appendingPathComponent("MusicCache", isDirectory: true)
    }

    private nonisolated static var manifestURL: URL {
        cacheDirectory.appendingPathComponent("music-cache.json")
    }

    private static func entryID(playbackKey: String, quality: AudioQuality) -> String {
        "\(playbackKey)|\(quality.menuTier.rawValue)"
    }

    private nonisolated static var mirrorDirectory: URL {
        cacheDirectory.deletingLastPathComponent()
            .appendingPathComponent("music-mirror", isDirectory: true)
    }

    private static func mirrorFileURL(entryID: String) -> URL {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in entryID.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return mirrorDirectory.appendingPathComponent(
            "\(String(hash, radix: 16)).mirror")
    }

    /// Resumable-download partial for an entry (fix222
    /// item 4 lane, fix241 fallback joins it): lives in
    /// the background staging directory as
    /// `<hash>.partial` with a `<hash>.partial.json`
    /// sidecar — the exact shapes `sweepExpiredPartials`
    /// already ages out. The hash is the same FNV-1a
    /// the staging/mirror names use, so one entry maps
    /// to one partial across lanes and launches.
    private static func partialFileURL(entryID: String) -> URL {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in entryID.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return BackgroundDownloadService.stagingDirectory
            .appendingPathComponent(
                "\(String(hash, radix: 16)).partial")
    }

    private static func partialSidecarURL(entryID: String) -> URL {
        partialFileURL(entryID: entryID)
            .appendingPathExtension("json")
    }

    // MARK: - Lookup

    /// Returns a validated cache entry for the track at the
    /// requested tier, or nil. A file that is missing, empty, or
    /// no longer playable is dropped so playback re-resolves
    /// instead of starting from a broken file.
    func entry(for track: Track, requestedQuality: AudioQuality) async -> Entry? {
        ensureLoaded()
        let id = Self.entryID(playbackKey: track.playbackKey, quality: requestedQuality)
        guard let entry = entries[id] else { return nil }
        return await validatedEntry(entry)
    }

    /// Every validated cache entry for the song across stored
    /// tiers, in one index lookup (perf fix 1.5). The local
    /// copy check used to probe each of the eight tier keys
    /// separately, paying an AVAsset load per stored tier on
    /// every resolve.
    func entries(playbackKey: String) async -> [Entry] {
        ensureLoaded()
        var result: [Entry] = []
        for id in entryIDsByPlaybackKey[playbackKey] ?? [] {
            guard let entry = entries[id] else { continue }
            if let validated = await validatedEntry(entry) {
                result.append(validated)
            }
        }
        return result
    }

    /// Validates one entry's file: size must match, and the
    /// AVAsset playability probe runs only when the file's
    /// stamp differs from its last validation (perf fix
    /// 1.5). A missing, empty, or unplayable file drops the
    /// entry so playback re-resolves instead of starting
    /// from a broken file.
    private func validatedEntry(_ entry: Entry) async -> Entry? {
        let url = Self.cacheDirectory.appendingPathComponent(entry.fileName)
        let values = try? url.resourceValues(
            forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize ?? 0
        guard size > 0, Int64(size) == entry.byteCount else {
            remove(entry)
            return nil
        }
        let stamp = ValidationStamp(
            byteCount: entry.byteCount, modified: values?.contentModificationDate)
        if validatedStamps[entry.fileName] != stamp {
            let asset = AVURLAsset(url: url)
            let playable = (try? await asset.load(.isPlayable)) ?? false
            let duration = (try? await asset.load(.duration).seconds) ?? 0
            guard playable, duration > 0, duration.isFinite else {
                remove(entry)
                return nil
            }
            validatedStamps[entry.fileName] = stamp
        }
        // Re-check after the awaits: a clear or trim may have
        // removed (or replaced) the entry while the asset was
        // loading; only the exact same file may be returned.
        guard entries[entry.id]?.fileName == entry.fileName else { return nil }
        return entries[entry.id] ?? entry
    }

    /// Any validated cached file for the track, regardless of
    /// tier. Beat analysis uses it as its decode source so a
    /// cached track never pays a second whole-file download.
    func anyCachedFileURL(playbackKey: String) -> URL? {
        ensureLoaded()
        for id in entryIDsByPlaybackKey[playbackKey] ?? [] {
            guard let entry = entries[id] else { continue }
            let url = Self.cacheDirectory.appendingPathComponent(entry.fileName)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            if size > 0, Int64(size) == entry.byteCount {
                return url
            }
        }
        return nil
    }

    // MARK: - Playback-key index

    private func rebuildPlaybackKeyIndex() {
        entryIDsByPlaybackKey = Dictionary(
            grouping: entries.values, by: \.playbackKey
        ).mapValues { $0.map(\.id) }
    }

    private func indexInsert(_ entry: Entry) {
        if entryIDsByPlaybackKey[entry.playbackKey]?.contains(entry.id) != true {
            entryIDsByPlaybackKey[entry.playbackKey, default: []].append(entry.id)
        }
    }

    private func indexRemove(_ entry: Entry) {
        entryIDsByPlaybackKey[entry.playbackKey]?.removeAll { $0 == entry.id }
        if entryIDsByPlaybackKey[entry.playbackKey]?.isEmpty == true {
            entryIDsByPlaybackKey[entry.playbackKey] = nil
        }
        validatedStamps[entry.fileName] = nil
    }

    nonisolated func fileURL(for entry: Entry) -> URL {
        Self.cacheDirectory.appendingPathComponent(entry.fileName)
    }

    func markPlayed(_ entry: Entry) {
        ensureLoaded()
        guard var stored = entries[entry.id] else { return }
        stored.lastPlayedAt = Date()
        entries[entry.id] = stored
        // Timestamp-only change: the manifest write is
        // debounced instead of re-encoding the whole list
        // on every cached play (perf fix 1.4).
        scheduleSave()
    }

    func summary() -> Summary {
        ensureLoaded()
        let bytes = entries.values.reduce(Int64.zero) { $0 + $1.byteCount }
        let songs = Set(entries.values.map(\.playbackKey)).count
        return Summary(byteCount: bytes, songCount: songs, entryCount: entries.count)
    }

    // MARK: - Writing

    /// Downloads the resolved stream into the cache in the
    /// background. Called after playback has started; failures
    /// are silent (the next replay simply re-resolves). The
    /// entry is keyed by the served tier when it parses, so a
    /// downgraded answer never locks the requested tier to the
    /// lower file.
    func cacheStream(track: Track,
                     requestedQuality: AudioQuality,
                     streamURL: URL,
                     servedQuality: String?,
                     providerLabel: String?,
                     sourceLabel: String?,
                     platform: String?) async {
        ensureLoaded()
        guard !streamURL.isFileURL else { return }
        let limit = effectiveLimitBytes()
        guard limit > 0 else { return }
        let servedTier = servedQuality.flatMap { AudioQuality(lxType: $0) }
        let keyTier = servedTier ?? requestedQuality
        let id = Self.entryID(playbackKey: track.playbackKey, quality: keyTier)
        if let existing = entries[id] {
            markPlayed(existing)
            return
        }
        guard !inFlight.contains(id), pendingDownloads[id] == nil,
              activeMirrors[id] == nil else { return }
        inFlight.insert(id)
        defer { inFlight.remove(id) }
        let startGeneration = generation
        // Start path monitoring now so the first path update
        // lands during the buffer-building sleep below,
        // instead of racing the energy gate after it.
        startPathMonitorIfNeeded()

        // Let the streaming player build its buffer first and
        // fetch at low priority, so caching never competes
        // with first-play bandwidth on weak networks.
        // fix227-C ⑧ 缓存维护等待加 tolerance（20%）：
        // 晚醒只让缓冲更足，系统可合并唤醒。
        try? await Task.sleep(for: .seconds(5), tolerance: .seconds(1))
        guard generation == startGeneration, effectiveLimitBytes() > 0 else { return }
        // Energy gate: the cache fetch is a second full download
        // of the playing track. In Low Power Mode it never runs;
        // on a metered/constrained path it waits for a
        // foreground play instead of doubling the radio time
        // of every background track. A skipped track simply
        // caches on a later unmetered play.
        startPathMonitorIfNeeded()
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            EnergyDiagnostics.shared.noteCacheDownloadSkipped()
            return
        }
        if pathIsExpensive || pathIsConstrained {
            let inBackground = await MainActor.run {
                UIApplication.shared.applicationState == .background
            }
            if inBackground {
                EnergyDiagnostics.shared.noteCacheDownloadSkipped()
                return
            }
        }
        EnergyDiagnostics.shared.noteCacheDownloadStarted()
        // 后台会话下载（Coda 借鉴 #5）：待入册记录
        // 先落盘再入队，App 被杀后系统续传并唤醒
        // 交付，finalizeBackgroundDownload 完成
        // 校验入册（校验口径与旧前台下载一致）。
        pendingDownloads[id] = PendingCacheDownload(
            id: id,
            playbackKey: track.playbackKey,
            title: track.name,
            artist: track.artistNames,
            quality: keyTier.menuTier.rawValue,
            servedQuality: servedQuality,
            providerLabel: providerLabel,
            sourceLabel: sourceLabel,
            platform: platform,
            streamURLString: streamURL.absoluteString,
            trackDuration: track.duration,
            generation: startGeneration,
            requestedAt: Date()
        )
        savePending()
        BackgroundDownloadService.shared.enqueueMusicCacheDownload(entryID: id, url: streamURL)
    }

    // MARK: - Prefetch fill (QueuePrefetcher)

    /// Byte count of a validated entry for the track at
    /// the requested tier, without the asset probe
    /// `entry(for:)` pays — the prefetcher's window
    /// accounting only needs the size. Nil when no
    /// entry (or a broken one) is on disk.
    func prefetchCachedBytes(track: Track, requestedQuality: AudioQuality) -> Int64? {
        ensureLoaded()
        let id = Self.entryID(playbackKey: track.playbackKey, quality: requestedQuality)
        guard let entry = entries[id] else { return nil }
        let url = Self.cacheDirectory.appendingPathComponent(entry.fileName)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size > 0, Int64(size) == entry.byteCount else { return nil }
        return entry.byteCount
    }

    /// Downloads one resolved stream into the cache for
    /// the queue prefetcher and returns the stored byte
    /// count. The bytes land in the same `.part` staging
    /// file the background session uses and register
    /// through the same `finalizeBackgroundDownload`
    /// validation, so a prefetched file is
    /// indistinguishable from a played one — analysis,
    /// segment rendering and playback all read the one
    /// copy. Returns nil when the fill is skipped
    /// (already cached at another tier's key, merged
    /// with an in-flight download/mirror for the same
    /// key, energy gate, or validation refusal);
    /// throws only on network failure, so the caller
    /// can stop its window instead of retrying.
    func prefetchDownload(track: Track,
                          requestedQuality: AudioQuality,
                          streamURL: URL,
                          servedQuality: String?,
                          providerLabel: String?,
                          sourceLabel: String?,
                          platform: String?,
                          headers: [String: String] = [:]) async throws -> Int64? {
        ensureLoaded()
        let limit = effectiveLimitBytes()
        guard limit > 0 else { return nil }
        let servedTier = servedQuality.flatMap { AudioQuality(lxType: $0) }
        let keyTier = servedTier ?? requestedQuality
        let id = Self.entryID(playbackKey: track.playbackKey, quality: keyTier)
        if let existing = entries[id] {
            return existing.byteCount
        }
        // Same-key merge: a play-driven download, a
        // background fill or a byte mirror already owns
        // this entry; prefetching must not double-fetch.
        guard !inFlight.contains(id), pendingDownloads[id] == nil,
              activeMirrors[id] == nil else { return nil }
        startPathMonitorIfNeeded()
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            return nil
        }
        // fix227 item 1: a prefetch fill never runs
        // on a metered path, foreground included —
        // the request below already refuses expensive
        // and constrained access, so starting here
        // would only spend a doomed attempt. Explicit
        // downloads use another path and are not
        // gated; current playback is never gated.
        if pathIsExpensive || pathIsConstrained {
            BatteryUsageStore.shared.recordMeteredGateSkip(gate: "预取下载")
            return nil
        }
        inFlight.insert(id)
        defer { inFlight.remove(id) }
        let startGeneration = generation
        pendingDownloads[id] = PendingCacheDownload(
            id: id,
            playbackKey: track.playbackKey,
            title: track.name,
            artist: track.artistNames,
            quality: keyTier.menuTier.rawValue,
            servedQuality: servedQuality,
            providerLabel: providerLabel,
            sourceLabel: sourceLabel,
            platform: platform,
            streamURLString: streamURL.absoluteString,
            trackDuration: track.duration,
            generation: startGeneration,
            requestedAt: Date()
        )
        savePending()
        // A decrypted copy already on disk (Coda `store`'s
        // fileURL branch): the cache keeps its own copy, since
        // the decrypted copies are pruned on their own schedule.
        if streamURL.isFileURL {
            let staging = BackgroundDownloadService.stagingURL(entryID: id)
            try? fileManager.createDirectory(
                at: BackgroundDownloadService.stagingDirectory,
                withIntermediateDirectories: true)
            try? fileManager.removeItem(at: staging)
            do {
                try fileManager.copyItem(at: streamURL, to: staging)
            } catch {
                pendingDownloads[id] = nil
                savePending()
                throw error
            }
            let sidecar: [String: String] = [
                "statusCode": "200",
                "mimeType": "",
                "url": streamURL.absoluteString
            ]
            if let data = try? JSONEncoder().encode(sidecar) {
                try? data.write(
                    to: BackgroundDownloadService.stagingSidecarURL(entryID: id),
                    options: .atomic)
            }
            await finalizeBackgroundDownload(entryID: id)
            return entries[id]?.byteCount
        }
        var request = URLRequest(url: streamURL)
        request.allowsExpensiveNetworkAccess = false
        request.allowsConstrainedNetworkAccess = false
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        // fix222 item 4: resumable partial download. A
        // prefetch cancelled by a reorder keeps the
        // bytes it already fetched; the next attempt for
        // the same entry resumes with a Range request
        // instead of discarding them (the old whole-file
        // `download(for:)` threw partials away).
        let partial = Self.partialFileURL(entryID: id)
        let partialSidecar = Self.partialSidecarURL(entryID: id)
        let outcome: PrefetchPartialDownload.Outcome
        do {
            outcome = try await PrefetchPartialDownload.download(
                request: request, partialURL: partial,
                sidecarURL: partialSidecar)
        } catch let partialError as PrefetchPartialDownload.Failure {
            BatteryUsageStore.shared.recordNetwork(
                bucket: .prefetch,
                bytesIn: partialError.receivedBytes, bytesOut: 0,
                failed: !(partialError.underlying is CancellationError))
            pendingDownloads[id] = nil
            savePending()
            throw partialError.underlying
        }
        BatteryUsageStore.shared.recordNetwork(
            bucket: .prefetch,
            bytesIn: outcome.receivedBytes, bytesOut: 0, failed: false)
        // fix222 面 C：noteDownloadCompleted 为下载专项
        // 计数（非网络总计数），保留旧口径按落盘总
        // 大小记（续传时含此前已下字节）。
        if let downloadedSize = (try? fileManager.attributesOfItem(atPath: partial.path))?[.size] as? NSNumber {
            BatteryUsageStore.shared.noteDownloadCompleted(bytes: downloadedSize.int64Value)
        }
        guard generation == startGeneration else {
            try? fileManager.removeItem(at: partial)
            try? fileManager.removeItem(at: partialSidecar)
            pendingDownloads[id] = nil
            savePending()
            return nil
        }
        // Atomic commit: the completed download lands in
        // the `.part` staging file first; only the
        // validated move in `finalizeBackgroundDownload`
        // makes it a cache entry, so a reader never sees
        // a partial file.
        let staging = BackgroundDownloadService.stagingURL(entryID: id)
        try? fileManager.createDirectory(
            at: BackgroundDownloadService.stagingDirectory,
            withIntermediateDirectories: true)
        try? fileManager.removeItem(at: staging)
        do {
            try fileManager.moveItem(at: partial, to: staging)
        } catch {
            pendingDownloads[id] = nil
            savePending()
            return nil
        }
        try? fileManager.removeItem(at: partialSidecar)
        let sidecar: [String: String] = [
            "statusCode": "200",
            "mimeType": outcome.mimeType,
            "url": streamURL.absoluteString
        ]
        if let data = try? JSONEncoder().encode(sidecar) {
            try? data.write(
                to: BackgroundDownloadService.stagingSidecarURL(entryID: id),
                options: .atomic)
        }
        await finalizeBackgroundDownload(entryID: id)
        return entries[id]?.byteCount
    }

    // MARK: - Byte mirror (Coda borrow #8)

    struct MirrorSession: Sendable {
        let entryID: String
        let fileURL: URL
    }

    /// Begins a byte-mirror session for a track about to
    /// stream. Returns nil when mirroring is not worthwhile
    /// (cache off, already cached, download already in
    /// flight); playback then streams directly and the
    /// background download path remains the cache writer.
    /// Mirroring itself costs no extra traffic — it records
    /// bytes playback already fetched — so the low-power /
    /// metered gate that guards the second download does
    /// not apply here.
    func beginMirror(track: Track,
                     requestedQuality: AudioQuality,
                     streamURL: URL,
                     servedQuality: String?,
                     providerLabel: String?,
                     sourceLabel: String?,
                     platform: String?) -> MirrorSession? {
        ensureLoaded()
        guard !streamURL.isFileURL else { return nil }
        guard effectiveLimitBytes() > 0 else { return nil }
        // Start path monitoring now so the abandon
        // fallback's metered gate reads a settled path
        // (review P2-2).
        startPathMonitorIfNeeded()
        let servedTier = servedQuality.flatMap { AudioQuality(lxType: $0) }
        let keyTier = servedTier ?? requestedQuality
        let id = Self.entryID(playbackKey: track.playbackKey, quality: keyTier)
        if let existing = entries[id] {
            markPlayed(existing)
            return nil
        }
        guard !inFlight.contains(id), pendingDownloads[id] == nil,
              activeMirrors[id] == nil else { return nil }
        try? fileManager.createDirectory(at: Self.mirrorDirectory,
                                         withIntermediateDirectories: true)
        let fileURL = Self.mirrorFileURL(entryID: id)
        try? fileManager.removeItem(at: fileURL)
        activeMirrors[id] = ActiveMirror(pending: PendingCacheDownload(
            id: id,
            playbackKey: track.playbackKey,
            title: track.name,
            artist: track.artistNames,
            quality: keyTier.menuTier.rawValue,
            servedQuality: servedQuality,
            providerLabel: providerLabel,
            sourceLabel: sourceLabel,
            platform: platform,
            streamURLString: streamURL.absoluteString,
            trackDuration: track.duration,
            generation: generation,
            requestedAt: Date()
        ))
        return MirrorSession(entryID: id, fileURL: fileURL)
    }

    /// Playback survived the cache slice with this mirror
    /// active: from here an abandoned mirror falls back to
    /// the background download, exactly where the old path
    /// would have started one.
    func mirrorSlicePassed(entryID: String) async {
        guard activeMirrors[entryID] != nil else { return }
        activeMirrors[entryID]?.slicePassed = true
        if let statusCode = activeMirrors[entryID]?.completedStatusCode {
            let mimeType = activeMirrors[entryID]?.completedMimeType
            await registerCompletedMirror(entryID: entryID,
                                          statusCode: statusCode,
                                          mimeType: mimeType)
        }
    }

    /// The mirror reached full coverage: hand the file to
    /// the same staging validation the background download
    /// uses, so registration rules stay identical.
    func completeMirror(entryID: String, statusCode: Int, mimeType: String?) async {
        ensureLoaded()
        guard activeMirrors[entryID] != nil else { return }
        guard activeMirrors[entryID]?.slicePassed == true else {
            activeMirrors[entryID]?.completedStatusCode = statusCode
            activeMirrors[entryID]?.completedMimeType = mimeType
            return
        }
        await registerCompletedMirror(entryID: entryID,
                                      statusCode: statusCode,
                                      mimeType: mimeType)
    }

    private func registerCompletedMirror(entryID: String, statusCode: Int,
                                         mimeType: String?) async {
        guard let mirror = activeMirrors.removeValue(forKey: entryID) else { return }
        let mirrorURL = Self.mirrorFileURL(entryID: entryID)
        let staging = BackgroundDownloadService.stagingURL(entryID: entryID)
        try? fileManager.createDirectory(
            at: BackgroundDownloadService.stagingDirectory,
            withIntermediateDirectories: true)
        try? fileManager.removeItem(at: staging)
        do {
            try fileManager.moveItem(at: mirrorURL, to: staging)
        } catch {
            // Hand-off failed: fall back to the background
            // download instead of losing the cache write
            // (review P2-4).
            await enqueueFallbackDownload(pending: mirror.pending)
            return
        }
        let sidecar: [String: String] = [
            "statusCode": String(statusCode),
            "mimeType": mimeType ?? "",
            "url": mirror.pending.streamURLString
        ]
        if let data = try? JSONEncoder().encode(sidecar) {
            try? data.write(
                to: BackgroundDownloadService.stagingSidecarURL(entryID: entryID),
                options: .atomic)
        }
        pendingDownloads[entryID] = mirror.pending
        savePending()
        await finalizeBackgroundDownload(entryID: entryID)
    }

    /// Download fallback shared by abandon and mirror
    /// hand-off failure, with the old second download's
    /// energy gate.
    ///
    /// fix241: the fallback runs the prefetch lane's
    /// resumable `.partial` download (Range + If-Range
    /// resume, fix222 item 4) instead of a fresh
    /// whole-file background download. An interrupted
    /// attempt keeps its partial + sidecar, and the
    /// next trigger for the same entry and URL resumes
    /// from the retained bytes instead of re-pulling
    /// the whole track. The mirror file itself is not
    /// seeded into the partial: mirror bytes land at
    /// their original offsets and may contain holes
    /// (seek / standby-deck starts), and the coverage
    /// ranges live in the cache writer, which does not
    /// hand a contiguous-prefix length to this manager
    /// — seeding blind would risk a corrupt entry.
    /// Fire-and-forget like the background enqueue it
    /// replaces; the pending record lands first so a
    /// relaunch reconciles (and resumes) the entry.
    private func enqueueFallbackDownload(pending: PendingCacheDownload) async {
        guard pending.generation == generation,
              effectiveLimitBytes() > 0, entries[pending.id] == nil,
              pendingDownloads[pending.id] == nil else { return }
        startPathMonitorIfNeeded()
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            EnergyDiagnostics.shared.noteCacheDownloadSkipped()
            return
        }
        if pathIsExpensive || pathIsConstrained {
            let inBackground = await MainActor.run {
                UIApplication.shared.applicationState == .background
            }
            if inBackground {
                EnergyDiagnostics.shared.noteCacheDownloadSkipped()
                return
            }
        }
        guard URL(string: pending.streamURLString) != nil else { return }
        pendingDownloads[pending.id] = pending
        savePending()
        EnergyDiagnostics.shared.noteCacheDownloadStarted()
        Task { await self.runPartialFallbackDownload(pending: pending) }
    }

    /// One resumable fallback attempt (fix241). Success
    /// hands the completed partial to the same staging
    /// validation the background lane uses; failure
    /// keeps the partial + sidecar for the next
    /// trigger's Range resume and clears the pending
    /// record so the entry is not blocked in-process
    /// (the prefetch lane's failure semantics).
    private func runPartialFallbackDownload(pending: PendingCacheDownload) async {
        guard pending.generation == generation,
              entries[pending.id] == nil,
              !inFlight.contains(pending.id),
              let url = URL(string: pending.streamURLString) else { return }
        inFlight.insert(pending.id)
        defer { inFlight.remove(pending.id) }
        // No allowsExpensive/Constrained refusal here:
        // the energy gate above already decided (low
        // power never, metered only in the foreground),
        // matching the background fallback this
        // replaces. Playback is never gated either way.
        let request = URLRequest(url: url)
        let partial = Self.partialFileURL(entryID: pending.id)
        let partialSidecar = Self.partialSidecarURL(entryID: pending.id)
        let outcome: PrefetchPartialDownload.Outcome
        do {
            outcome = try await PrefetchPartialDownload.download(
                request: request, partialURL: partial,
                sidecarURL: partialSidecar)
        } catch let partialError as PrefetchPartialDownload.Failure {
            BatteryUsageStore.shared.recordNetwork(
                bucket: .prefetch,
                bytesIn: partialError.receivedBytes, bytesOut: 0,
                failed: !(partialError.underlying is CancellationError))
            if pendingDownloads[pending.id]?.generation == pending.generation {
                pendingDownloads[pending.id] = nil
                savePending()
            }
            return
        } catch {
            if pendingDownloads[pending.id]?.generation == pending.generation {
                pendingDownloads[pending.id] = nil
                savePending()
            }
            return
        }
        BatteryUsageStore.shared.recordNetwork(
            bucket: .prefetch,
            bytesIn: outcome.receivedBytes, bytesOut: 0, failed: false)
        if let downloadedSize = (try? fileManager.attributesOfItem(atPath: partial.path))?[.size] as? NSNumber {
            BatteryUsageStore.shared.noteDownloadCompleted(bytes: downloadedSize.int64Value)
        }
        guard pending.generation == generation else {
            try? fileManager.removeItem(at: partial)
            try? fileManager.removeItem(at: partialSidecar)
            if pendingDownloads[pending.id]?.generation == pending.generation {
                pendingDownloads[pending.id] = nil
                savePending()
            }
            return
        }
        let staging = BackgroundDownloadService.stagingURL(entryID: pending.id)
        try? fileManager.createDirectory(
            at: BackgroundDownloadService.stagingDirectory,
            withIntermediateDirectories: true)
        try? fileManager.removeItem(at: staging)
        do {
            try fileManager.moveItem(at: partial, to: staging)
        } catch {
            if pendingDownloads[pending.id]?.generation == pending.generation {
                pendingDownloads[pending.id] = nil
                savePending()
            }
            return
        }
        try? fileManager.removeItem(at: partialSidecar)
        let sidecar: [String: String] = [
            "statusCode": "200",
            "mimeType": outcome.mimeType,
            "url": pending.streamURLString
        ]
        if let data = try? JSONEncoder().encode(sidecar) {
            try? data.write(
                to: BackgroundDownloadService.stagingSidecarURL(entryID: pending.id),
                options: .atomic)
        }
        // The pending record must be present for
        // finalize; a reconcile-spawned attempt already
        // has it, an enqueue-spawned one saved it above.
        if pendingDownloads[pending.id] == nil {
            pendingDownloads[pending.id] = pending
            savePending()
        }
        await finalizeBackgroundDownload(entryID: pending.id)
    }

    /// Playback ended before the mirror completed. The
    /// mirror file is discarded (its bytes may contain
    /// holes — see `enqueueFallbackDownload`); if the
    /// cache slice had passed, the resumable partial
    /// download takes over (with the same energy gate
    /// as the old second download).
    func abandonMirror(entryID: String) async {
        ensureLoaded()
        guard let mirror = activeMirrors.removeValue(forKey: entryID) else { return }
        try? fileManager.removeItem(at: Self.mirrorFileURL(entryID: entryID))
        guard mirror.slicePassed else { return }
        await enqueueFallbackDownload(pending: mirror.pending)
    }

    /// fix222 item 4: partial downloads older than a
    /// day (or beyond a 200 MB total) are dropped; a
    /// partial whose entry was cached meanwhile is
    /// dropped too. Called from reconciliation and
    /// from the background-tail maintenance step.
    func sweepExpiredPartials() {
        let directory = BackgroundDownloadService.stagingDirectory
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]) else { return }
        var partials: [(url: URL, modified: Date, size: Int64)] = []
        var total: Int64 = 0
        for url in urls where url.pathExtension == "partial" {
            let values = try? url.resourceValues(
                forKeys: [.contentModificationDateKey, .fileSizeKey])
            let size = Int64(values?.fileSize ?? 0)
            partials.append((url, values?.contentModificationDate ?? .distantPast, size))
            total += size
        }
        partials.sort { $0.modified < $1.modified }
        let dayAgo = Date().addingTimeInterval(-24 * 3600)
        for partial in partials {
            let expired = partial.modified < dayAgo
            let overCap = total > 200 * 1024 * 1024
            guard expired || overCap else { continue }
            try? fileManager.removeItem(at: partial.url)
            try? fileManager.removeItem(
                at: partial.url.appendingPathExtension("json"))
            total -= partial.size
        }
    }

    /// 待入册对账（复核 P1-3）：暂存已到位的立即
    /// 入册；无暂存且无在途任务的重新入队（直链
    /// 过期会在入册校验被拒后自愈）；超过 24 小时
    /// 的丢弃。
    private func reconcilePendingDownloads() async {
        sweepExpiredPartials()
        guard !pendingDownloads.isEmpty else { return }
        let live = await BackgroundDownloadService.shared.liveMusicCacheEntryIDs()
        var changed = false
        for pending in Array(pendingDownloads.values) {
            if fileManager.fileExists(atPath: BackgroundDownloadService.stagingURL(entryID: pending.id).path) {
                await finalizeBackgroundDownload(entryID: pending.id)
            } else if Date().timeIntervalSince(pending.requestedAt) > 24 * 3600 {
                pendingDownloads[pending.id] = nil
                changed = true
            } else if !live.contains(pending.id),
                      URL(string: pending.streamURLString) != nil {
                // fix241: resume through the partial lane
                // (Range from retained bytes) instead of
                // a whole-file background re-download. A
                // still-live background task (cacheStream
                // lane) is left alone above, so the two
                // lanes never pull the same entry twice.
                Task { await self.runPartialFallbackDownload(pending: pending) }
            }
        }
        if changed { savePending() }
    }

    private var finalizingEntryIDs: Set<String> = []

    /// 后台下载完成后的入册（Coda 借鉴 #5）：读
    /// 暂存文件与响应侧车，跑与旧前台路径相同的
    /// 校验（状态码、容器、大小、可播、时长、
    /// 上限复查），通过后移入缓存目录并写条目。
    func finalizeBackgroundDownload(entryID: String) async {
        ensureLoaded()
        // 同 entryID 防双跑（复核 P2）：对账派发与
        // 完成事件派发可能并发进入。
        guard !finalizingEntryIDs.contains(entryID) else { return }
        finalizingEntryIDs.insert(entryID)
        defer { finalizingEntryIDs.remove(entryID) }
        guard let pending = pendingDownloads[entryID] else {
            // 记录已清（clearAll 竞态）：顺手清暂存孤儿。
            try? fileManager.removeItem(at: BackgroundDownloadService.stagingURL(entryID: entryID))
            try? fileManager.removeItem(at: BackgroundDownloadService.stagingSidecarURL(entryID: entryID))
            return
        }
        let staging = BackgroundDownloadService.stagingURL(entryID: entryID)
        defer {
            pendingDownloads[entryID] = nil
            savePending()
            try? fileManager.removeItem(at: staging)
            try? fileManager.removeItem(at: BackgroundDownloadService.stagingSidecarURL(entryID: entryID))
        }
        guard pending.generation == generation else { return }
        guard entries[entryID] == nil else { return }
        let sidecarData = try? Data(contentsOf: BackgroundDownloadService.stagingSidecarURL(entryID: entryID))
        let sidecar = sidecarData.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        let statusCode = Int(sidecar["statusCode"] ?? "") ?? 0
        guard (200..<300).contains(statusCode) else { return }
        guard let streamURL = URL(string: pending.streamURLString) else { return }
        let response = HTTPURLResponse(url: streamURL, statusCode: statusCode,
                                       httpVersion: nil,
                                       headerFields: ["Content-Type": sidecar["mimeType"] ?? ""])
        guard let response, let ext = Self.cacheableExtension(url: streamURL, response: response) else {
            return
        }
        let size = (try? staging.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let limit = effectiveLimitBytes()
        guard size > 0, limit > 0, Int64(size) <= limit else { return }

        let asset = AVURLAsset(url: staging)
        let playable = (try? await asset.load(.isPlayable)) ?? false
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        guard playable, duration > 0, duration.isFinite else { return }
        if pending.trackDuration > 45, duration < max(45, pending.trackDuration * 0.65) {
            return
        }
        // 上限复查（复核 P1-1）：校验 await 期间上限
        // 可能调小，新文件须仍装得下才入册。
        let currentLimit = effectiveLimitBytes()
        guard pending.generation == generation, currentLimit > 0,
              Int64(size) <= currentLimit else { return }

        try? fileManager.createDirectory(at: Self.cacheDirectory,
                                         withIntermediateDirectories: true)
        let fileName = "\(UUID().uuidString).\(ext)"
        let destination = Self.cacheDirectory.appendingPathComponent(fileName)
        do {
            try fileManager.moveItem(at: staging, to: destination)
        } catch {
            return
        }
        let now = Date()
        let registered = Entry(
            id: entryID,
            playbackKey: pending.playbackKey,
            title: pending.title,
            artist: pending.artist,
            quality: pending.quality,
            servedQuality: pending.servedQuality,
            providerLabel: pending.providerLabel,
            sourceLabel: pending.sourceLabel,
            platform: pending.platform,
            fileName: fileName,
            byteCount: Int64(size),
            durationSeconds: duration,
            createdAt: now,
            lastPlayedAt: now
        )
        entries[entryID] = registered
        indexInsert(registered)
        // The staging file passed the playability probe
        // above and the move preserves its bytes: stamp it
        // validated so the first play skips the probe.
        let modified = (try? destination.resourceValues(
            forKeys: [.contentModificationDateKey]))?.contentModificationDate
        validatedStamps[fileName] = ValidationStamp(
            byteCount: Int64(size), modified: modified)
        save()
        trim(protectedPlaybackKey: pending.playbackKey)
    }

    /// 后台下载失败/取消：清待入册记录与暂存。
    func discardBackgroundDownload(entryID: String) {
        ensureLoaded()
        pendingDownloads[entryID] = nil
        savePending()
        try? fileManager.removeItem(at: BackgroundDownloadService.stagingURL(entryID: entryID))
        try? fileManager.removeItem(at: BackgroundDownloadService.stagingSidecarURL(entryID: entryID))
    }

    private static var pendingManifestURL: URL {
        cacheDirectory.appendingPathComponent("music-cache-pending.json")
    }

    private func savePending() {
        try? fileManager.createDirectory(at: Self.cacheDirectory,
                                         withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(Array(pendingDownloads.values)) {
            try? data.write(to: Self.pendingManifestURL, options: .atomic)
        }
    }

    /// Container gate: HLS playlists and unidentified payloads
    /// are not cached. Extension wins; otherwise the MIME type
    /// decides.
    private static func cacheableExtension(url: URL, response: URLResponse) -> String? {
        let ext = url.pathExtension.lowercased()
        if ["mp3", "m4a", "flac", "aac", "ogg", "opus", "wav", "mp4"].contains(ext) {
            return ext
        }
        if ext == "m3u8" { return nil }
        switch (response.mimeType ?? "").lowercased() {
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/mp4", "audio/x-m4a", "audio/m4a": return "m4a"
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/aac", "audio/x-aac": return "aac"
        case "audio/ogg": return "ogg"
        case "audio/opus": return "opus"
        case "audio/wav", "audio/x-wav": return "wav"
        default: return nil
        }
    }

    // MARK: - Eviction and clearing

    /// LRU trim to the effective cap. `.none` keeps existing
    /// entries (writes already stop); the protected track (the
    /// one playing now) is never evicted.
    func trim(protectedPlaybackKey: String?) {
        ensureLoaded()
        guard limitOption != .none else { return }
        let limit = effectiveLimitBytes()
        // An automatic estimate of 0 (volume unreadable or
        // nearly full) pauses writes only; it must not evict
        // the existing cache down to nothing.
        guard !(limitOption == .automatic && limit == 0) else { return }
        var total = entries.values.reduce(Int64.zero) { $0 + $1.byteCount }
        guard total > limit else { return }
        let candidates = entries.values
            .filter { $0.playbackKey != protectedPlaybackKey && !inFlight.contains($0.id) }
            .sorted {
                if $0.lastPlayedAt != $1.lastPlayedAt { return $0.lastPlayedAt < $1.lastPlayedAt }
                return $0.createdAt < $1.createdAt
            }
        var removed = false
        var evictedFiles = 0
        var evictedBytes: Int64 = 0
        for candidate in candidates {
            if total <= limit { break }
            try? fileManager.removeItem(
                at: Self.cacheDirectory.appendingPathComponent(candidate.fileName))
            entries[candidate.id] = nil
            indexRemove(candidate)
            total -= candidate.byteCount
            removed = true
            evictedFiles += 1
            evictedBytes += candidate.byteCount
        }
        if removed {
            BatteryUsageStore.shared.noteCacheEvict(files: evictedFiles, bytes: evictedBytes)
            save()
        }
    }

    /// Clears the cache except the currently playing track's
    /// entries: deleting its file mid-playback breaks seeks
    /// and the crossfade tail, which re-read the file URL.
    func clearAll(protectedPlaybackKey: String? = nil) -> ClearResult {
        ensureLoaded()
        generation += 1
        // 后台在途下载一并取消（Coda 借鉴 #5）：
        // generation 已 bump，迟到完成也会被入册
        // 守卫丢弃；此处主动取消省流量并清记录。
        for entryID in Array(pendingDownloads.keys) {
            BackgroundDownloadService.shared.cancelMusicCacheDownload(entryID: entryID)
            try? fileManager.removeItem(at: BackgroundDownloadService.stagingURL(entryID: entryID))
            try? fileManager.removeItem(at: BackgroundDownloadService.stagingSidecarURL(entryID: entryID))
            // fix241: retained partial bytes are cache
            // too — a clear drops them with the staging
            // files (an in-flight partial attempt sees
            // the generation bump and discards itself).
            try? fileManager.removeItem(at: Self.partialFileURL(entryID: entryID))
            try? fileManager.removeItem(at: Self.partialSidecarURL(entryID: entryID))
        }
        pendingDownloads = [:]
        savePending()
        // 镜像会话一并作废（Coda 借鉴 #8）：generation
        // 已 bump，迟到完成会被入册守卫丢弃；此处清
        // 记录与镜像文件，播放器侧 loader 随条目替换
        // 自然失效。
        for entryID in Array(activeMirrors.keys) {
            if let protectedPlaybackKey,
               activeMirrors[entryID]?.pending.playbackKey == protectedPlaybackKey {
                // The playing track keeps its mirror (its
                // cache entry is likewise protected); the
                // pending generation follows the bump so
                // completion can still register.
                activeMirrors[entryID]?.pending.generation = generation
                continue
            }
            try? fileManager.removeItem(at: Self.mirrorFileURL(entryID: entryID))
            activeMirrors[entryID] = nil
        }
        var kept: [String: Entry] = [:]
        var removedFiles = 0
        var removedBytes: Int64 = 0
        for entry in entries.values {
            if let protectedPlaybackKey, entry.playbackKey == protectedPlaybackKey {
                kept[entry.id] = entry
                continue
            }
            try? fileManager.removeItem(
                at: Self.cacheDirectory.appendingPathComponent(entry.fileName))
            removedFiles += 1
            removedBytes += entry.byteCount
        }
        entries = kept
        rebuildPlaybackKeyIndex()
        let keptFileNames = Set(kept.values.map(\.fileName))
        validatedStamps = validatedStamps.filter { keptFileNames.contains($0.key) }
        // Sweep staging leftovers and orphans in the same pass,
        // keeping the manifest and protected files.
        let keptNames = Set(kept.values.map(\.fileName))
        if let contents = try? fileManager.contentsOfDirectory(
            at: Self.cacheDirectory, includingPropertiesForKeys: nil) {
            for file in contents
            where file.lastPathComponent != "music-cache.json"
                && file.lastPathComponent != "music-cache-pending.json"
                && !keptNames.contains(file.lastPathComponent) {
                try? fileManager.removeItem(at: file)
            }
        }
        save()
        return ClearResult(fileCount: removedFiles, byteCount: removedBytes)
    }

    // MARK: - Persistence

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        try? fileManager.createDirectory(at: Self.cacheDirectory,
                                         withIntermediateDirectories: true)
        var decoded: [Entry] = []
        if let data = try? Data(contentsOf: Self.manifestURL),
           let stored = try? JSONDecoder().decode([Entry].self, from: data) {
            decoded = stored
        }
        var kept: [String: Entry] = [:]
        var referenced = Set<String>()
        for entry in decoded {
            let url = Self.cacheDirectory.appendingPathComponent(entry.fileName)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard size > 0, Int64(size) == entry.byteCount else {
                try? fileManager.removeItem(at: url)
                continue
            }
            kept[entry.id] = entry
            referenced.insert(entry.fileName)
        }
        entries = kept
        rebuildPlaybackKeyIndex()
        // 后台下载对账（Coda 借鉴 #5）：载入待入册
        // 记录；暂存文件已到位的立即入册，超过 24
        // 小时仍无暂存文件的记录丢弃（直链多已
        // 过期，下次播放重新触发）。
        if let data = try? Data(contentsOf: Self.pendingManifestURL),
           let stored = try? JSONDecoder().decode([PendingCacheDownload].self, from: data) {
            pendingDownloads = Dictionary(stored.map { ($0.id, $0) },
                                          uniquingKeysWith: { _, latest in latest })
        }
        // generation 跨重启归一化（复核 P1-2）：存活
        // 的 pending 证明入队后未被 clearAll 清掉，
        // 其 generation 归一为当前值，不误杀合法下载。
        for id in Array(pendingDownloads.keys) {
            if pendingDownloads[id]?.generation != generation {
                pendingDownloads[id]?.generation = generation
            }
        }
        // 镜像文件不跨进程存活：上个进程的残留直接清掉。
        try? fileManager.removeItem(at: Self.mirrorDirectory)
        Task { await self.reconcilePendingDownloads() }
        // Orphan sweep: files no entry references (interrupted
        // writes from a previous process) do not count as cache.
        if let contents = try? fileManager.contentsOfDirectory(
            at: Self.cacheDirectory, includingPropertiesForKeys: nil) {
            for file in contents {
                let name = file.lastPathComponent
                if name == "music-cache.json" || name == "music-cache-pending.json" || referenced.contains(name) { continue }
                try? fileManager.removeItem(at: file)
            }
        }
        if kept.count != decoded.count { save() }
    }

    /// Drops the entry backing a local file URL (playback
    /// failure path: a cached file that fails mid-play is
    /// removed so the next start re-resolves instead of
    /// hitting the same broken file).
    func removeEntry(forFileURL url: URL) {
        ensureLoaded()
        guard url.isFileURL,
              let entry = entries.values.first(where: {
                  Self.cacheDirectory.appendingPathComponent($0.fileName).path == url.path
              }) else { return }
        remove(entry)
    }

    private func remove(_ entry: Entry) {
        try? fileManager.removeItem(
            at: Self.cacheDirectory.appendingPathComponent(entry.fileName))
        // Only drop the index row if it still points at this
        // exact file; a same-id replacement must survive.
        if entries[entry.id]?.fileName == entry.fileName {
            entries[entry.id] = nil
            indexRemove(entry)
        } else {
            validatedStamps[entry.fileName] = nil
        }
        save()
    }

    /// Debounced manifest write for timestamp-only changes
    /// (perf fix 1.4): coalesces for 2 s, then writes the
    /// latest snapshot through `save()`.
    private func scheduleSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = Task { [weak self] in
            // fix227-C ⑧ 清单落盘去抖加 tolerance（20%）：
            // 落盘晚 ≤0.4s 无语义变化，唤醒可合并。
            try? await Task.sleep(for: .seconds(2), tolerance: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            await self.save()
        }
    }

    private func save() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        let snapshot = Array(entries.values)
        saveQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: Self.manifestURL, options: .atomic)
        }
    }
}

/// Resumable prefetch download (fix222 item 4):
/// streams the response into the entry's `.partial`
/// file in delegate-sized chunks. Cancellation or a
/// transport failure keeps the partial plus a sidecar
/// (source URL, expected length, ETag); the next
/// attempt resumes with `Range` + `If-Range`, falls
/// back to a clean restart when the server answers
/// 200, and discards the partial only when the server
/// refuses the address outright (expired signature),
/// where the retained bytes could never complete.
private enum PrefetchPartialDownload {
    struct Outcome {
        /// Bytes transferred by this attempt (a resume
        /// counts only its new bytes).
        var receivedBytes: Int64
        var mimeType: String
    }

    struct Failure: Error {
        var receivedBytes: Int64
        var underlying: Error
    }

    struct Sidecar: Codable {
        var url: String
        var expectedLength: Int64?
        var etag: String?
        var mimeType: String = ""
    }

    static func download(
        request: URLRequest,
        partialURL: URL,
        sidecarURL: URL
    ) async throws -> Outcome {
        let fileManager = FileManager.default
        guard let sourceURL = request.url else {
            throw Failure(receivedBytes: 0, underlying: URLError(.badURL))
        }
        var sidecar = (try? Data(contentsOf: sidecarURL))
            .flatMap { try? JSONDecoder().decode(Sidecar.self, from: $0) }
        var existingBytes: Int64 = 0
        if let size = (try? partialURL.resourceValues(
            forKeys: [.fileSizeKey]))?.fileSize {
            existingBytes = Int64(size)
        }
        if sidecar?.url != sourceURL.absoluteString {
            sidecar = Sidecar(
                url: sourceURL.absoluteString,
                expectedLength: nil, etag: nil)
            existingBytes = 0
            try? fileManager.removeItem(at: partialURL)
        }
        if let expected = sidecar?.expectedLength,
           existingBytes > expected {
            existingBytes = 0
            try? fileManager.removeItem(at: partialURL)
        }
        if let expected = sidecar?.expectedLength,
           existingBytes == expected, existingBytes > 0 {
            return Outcome(
                receivedBytes: 0, mimeType: sidecar?.mimeType ?? "")
        }

        var attempt = request
        if existingBytes > 0 {
            attempt.setValue(
                "bytes=\(existingBytes)-", forHTTPHeaderField: "Range")
            if let etag = sidecar?.etag {
                attempt.setValue(etag, forHTTPHeaderField: "If-Range")
            }
        }

        let delegate = Delegate(
            partialURL: partialURL, sidecarURL: sidecarURL,
            sourceURL: sourceURL, existingBytes: existingBytes,
            priorSidecar: sidecar)
        let session = URLSession(
            configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: attempt)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private final class Delegate: NSObject, URLSessionDataDelegate {
        var continuation: CheckedContinuation<Outcome, Error>?
        private let partialURL: URL
        private let sidecarURL: URL
        private let sourceURL: URL
        private var existingBytes: Int64
        private let priorSidecar: Sidecar?
        private var handle: FileHandle?
        private var received: Int64 = 0
        private var totalLength: Int64?
        private var etag: String?
        private var mimeType = ""
        private var refusal: Error?

        init(partialURL: URL, sidecarURL: URL, sourceURL: URL,
             existingBytes: Int64, priorSidecar: Sidecar?) {
            self.partialURL = partialURL
            self.sidecarURL = sidecarURL
            self.sourceURL = sourceURL
            self.existingBytes = existingBytes
            self.priorSidecar = priorSidecar
            self.totalLength = priorSidecar?.expectedLength
            self.etag = priorSidecar?.etag
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                refusal = URLError(.badServerResponse)
                completionHandler(.cancel)
                return
            }
            mimeType = http.mimeType ?? ""
            etag = http.value(forHTTPHeaderField: "ETag") ?? etag
            var appends = false
            switch http.statusCode {
            case 206:
                appends = existingBytes > 0
                totalLength = Self.contentRangeTotal(http)
                    ?? (existingBytes + max(http.expectedContentLength, 0))
            case 200..<300:
                appends = false
                existingBytes = 0
                totalLength = http.expectedContentLength > 0
                    ? http.expectedContentLength : nil
            case 416:
                if let expected = priorSidecar?.expectedLength,
                   existingBytes == expected, existingBytes > 0 {
                    finish(.success(Outcome(
                        receivedBytes: 0,
                        mimeType: mimeType.isEmpty
                            ? (priorSidecar?.mimeType ?? "") : mimeType)))
                } else {
                    discardPartial()
                    refusal = URLError(.badServerResponse)
                }
                completionHandler(.cancel)
                return
            default:
                // The address itself was refused (expired
                // signature): retained bytes can never
                // complete under it.
                discardPartial()
                refusal = URLError(.badServerResponse)
                completionHandler(.cancel)
                return
            }
            do {
                let fileManager = FileManager.default
                try fileManager.createDirectory(
                    at: partialURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                if !fileManager.fileExists(atPath: partialURL.path) {
                    _ = fileManager.createFile(
                        atPath: partialURL.path, contents: nil)
                }
                let opened = try FileHandle(forWritingTo: partialURL)
                if appends {
                    _ = try opened.seekToEnd()
                } else {
                    try opened.truncate(atOffset: 0)
                }
                handle = opened
                completionHandler(.allow)
            } catch {
                refusal = error
                completionHandler(.cancel)
            }
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask,
            didReceive data: Data
        ) {
            guard let handle else { return }
            do {
                try handle.write(contentsOf: data)
                received += Int64(data.count)
            } catch {
                refusal = error
                dataTask.cancel()
            }
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            didCompleteWithError error: Error?
        ) {
            try? handle?.close()
            handle = nil
            if let refusal {
                finish(.failure(Failure(
                    receivedBytes: received, underlying: refusal)))
                return
            }
            if let error {
                // Cancellation or transport failure: keep
                // the partial for the next attempt. The
                // next attempt re-reads the file size, so
                // bookkeeping cannot drift from the bytes
                // actually on disk.
                writeSidecar()
                let underlying = (error as? URLError)?.code == .cancelled
                    ? CancellationError() : error
                finish(.failure(Failure(
                    receivedBytes: received, underlying: underlying)))
                return
            }
            let finalBytes = existingBytes + received
            if let totalLength, finalBytes != totalLength {
                writeSidecar()
                finish(.failure(Failure(
                    receivedBytes: received,
                    underlying: URLError(.networkConnectionLost))))
                return
            }
            totalLength = totalLength ?? finalBytes
            writeSidecar()
            finish(.success(Outcome(
                receivedBytes: received, mimeType: mimeType)))
        }

        private func discardPartial() {
            try? FileManager.default.removeItem(at: partialURL)
            try? FileManager.default.removeItem(at: sidecarURL)
        }

        private func writeSidecar() {
            let sidecar = Sidecar(
                url: sourceURL.absoluteString,
                expectedLength: totalLength, etag: etag,
                mimeType: mimeType.isEmpty
                    ? (priorSidecar?.mimeType ?? "") : mimeType)
            if let data = try? JSONEncoder().encode(sidecar) {
                try? data.write(to: sidecarURL, options: .atomic)
            }
        }

        private func finish(_ result: Result<Outcome, Error>) {
            let continuation = continuation
            self.continuation = nil
            continuation?.resume(with: result)
        }

        private static func contentRangeTotal(
            _ http: HTTPURLResponse
        ) -> Int64? {
            guard let range = http.value(forHTTPHeaderField: "Content-Range"),
                  let slash = range.lastIndex(of: "/") else { return nil }
            return Int64(range[range.index(after: slash)...])
        }
    }
}

#endif
