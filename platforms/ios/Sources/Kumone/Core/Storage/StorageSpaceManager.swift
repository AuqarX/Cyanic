#if os(iOS)
import Foundation

/// Storage accounting for the 存储空间 page (build131).
///
/// Every byte in the app container is classified exactly once:
///
/// - 数据缓存：`Library/Caches`, `tmp`, cache-named support
///   directories, the home snapshot cache, diagnostic logs,
///   the background fetch results, and the whole App Group
///   container (widget state/artwork and the Live Activity
///   artwork cache).
/// - 音乐缓存：the `MusicCache` directory as it stands on
///   disk, plus its in-flight pipeline (`music-mirror`
///   byte mirrors and `bg-staging` downloads awaiting
///   registration), so the row matches the bytes the
///   pipeline actually holds instead of the manifest sum.
/// - 下载的资源：the `Downloads` directory plus its manifest.
/// - 自定义资源：user-imported visual resources — static
///   wallpapers, the profile card background, and the
///   imported font.
/// - 必要文件：everything else, computed as the container total
///   minus the four categories above, so the rows always sum to
///   the headline number. The app bundle is included here.
///
/// Enumeration runs off the main actor; a snapshot is reused for
/// five seconds so re-entering the page does not re-walk the
/// container (the build130 cache-statistics memo, generalized).
actor StorageSpaceManager {
    static let shared = StorageSpaceManager()

    struct Snapshot: Sendable {
        let totalBytes: Int64
        let dataCacheBytes: Int64
        let musicCacheBytes: Int64
        let musicSongCount: Int
        let analysisCacheBytes: Int64
        let analysisCount: Int
        let downloadsBytes: Int64
        let customBytes: Int64
        let necessaryBytes: Int64
        let volumeTotalBytes: Int64
        let volumeAvailableBytes: Int64

        var volumeUsedBytes: Int64 {
            max(0, volumeTotalBytes - volumeAvailableBytes)
        }

        /// Cyanic share of the volume as a percentage value
        /// (0.42 means 0.42%).
        var cyanicPercent: Double {
            guard volumeTotalBytes > 0 else { return 0 }
            return Double(totalBytes) / Double(volumeTotalBytes) * 100
        }
    }

    struct CustomResourceItem: Sendable, Identifiable {
        enum Kind: String, Sendable {
            case wallpaperLight
            case wallpaperDark
            case profileCard
            case importedFont
        }

        let kind: Kind
        let title: String
        let detail: String
        let byteCount: Int64

        var id: String { kind.rawValue }
    }

    private var cached: Snapshot?
    private var cachedAt: Date = .distantPast
    private var cachedCustom: [CustomResourceItem] = []

    func snapshot(forceRefresh: Bool = false) async -> Snapshot {
        if !forceRefresh, let cached,
           Date().timeIntervalSince(cachedAt) < 5 {
            return cached
        }
        let music = await MusicCacheManager.shared.summary()
        let computed = await Task.detached(priority: .utility) {
            Self.compute(musicBytes: music.byteCount, musicSongs: music.songCount)
        }.value
        cached = computed.snapshot
        cachedCustom = computed.custom
        cachedAt = Date()
        return computed.snapshot
    }

    func customResources(forceRefresh: Bool = false) async -> [CustomResourceItem] {
        _ = await snapshot(forceRefresh: forceRefresh)
        return cachedCustom
    }

    func invalidate() {
        cached = nil
        cachedAt = .distantPast
    }

    // MARK: - Classification

    private struct Computed: Sendable {
        let snapshot: Snapshot
        let custom: [CustomResourceItem]
    }

    private nonisolated static func compute(musicBytes: Int64, musicSongs: Int) -> Computed {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let library = fm.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? home.appendingPathComponent("Library", isDirectory: true)
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? library.appendingPathComponent("Caches", isDirectory: true)
        let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? home.appendingPathComponent("Documents", isDirectory: true)
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? library.appendingPathComponent("Application Support", isDirectory: true)
        let echoSupport = support.appendingPathComponent("EchoMusic", isDirectory: true)
        let tmp = fm.temporaryDirectory
        let bundle = Bundle.main.bundleURL
        let group = fm.containerURL(
            forSecurityApplicationGroupIdentifier: "group.xiaxia.Auqarx.cyanic")

        // 数据缓存
        var dataCache = size(of: caches) + size(of: tmp)
        dataCache += size(of: support.appendingPathComponent("CyanicHomeCache", isDirectory: true))
        dataCache += size(of: documents.appendingPathComponent("EchoLogs", isDirectory: true))
        dataCache += size(of: echoSupport.appendingPathComponent("diagnostic-logs.json"))
        // Background fetch results (LX source imports): a
        // TTL'd result area, counted here instead of falling
        // into the necessary-files remainder (fix199).
        dataCache += size(of: echoSupport.appendingPathComponent("bg-fetch", isDirectory: true))
        if let children = try? fm.contentsOfDirectory(
            at: echoSupport, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]) {
            for child in children {
                let name = child.lastPathComponent.lowercased()
                // Music cache and analysis cache are their
                // own categories (Coda borrow #7 decoupling).
                guard name != "musiccache",
                      name != "analysis-cache",
                      name != "codaanalysis",
                      name != "codaanalysis017" else { continue }
                if name.contains("cache") || name.contains("temp") || name == "tmp" {
                    dataCache += size(of: child)
                }
            }
        }
        if let group {
            // The whole group container is cache-class data
            // (widget state, widget artwork, Live Activity
            // artwork); counting only the artwork subfolder
            // left the rest in the necessary remainder.
            dataCache += size(of: group)
        }

        // 音乐缓存（磁盘实况）：已入册文件目录 + 在途
        // 管线（字节镜像、待入册暂存）。此前只报清单
        // 字节和，管线字节落进必要文件差额，行数与
        // 实际占用对不上（fix199）。
        let musicPipelineBytes = size(of: echoSupport.appendingPathComponent("MusicCache", isDirectory: true))
            + size(of: echoSupport.appendingPathComponent("music-mirror", isDirectory: true))
            + size(of: echoSupport.appendingPathComponent("bg-staging", isDirectory: true))
        let musicRowBytes = max(musicBytes, musicPipelineBytes)

        // 分析缓存（与音频缓存解耦，独立目录）：
        // 017 分析目录与两个旧链目录（节拍分析、Coda
        // AutoMix）合并统计；旧目录只剩存量文件，清除时
        // 一并删掉。017 分析按首保存（约 17 KB/首），
        // fix199 起 200MB 上限 LRU 淘汰（见
        // AutoMix017AnalysisDiskStore.trimToBudget）。
        let analysisDir = echoSupport.appendingPathComponent(
            "analysis-cache", isDirectory: true)
        let codaAnalysisDir = echoSupport.appendingPathComponent(
            "CodaAnalysis", isDirectory: true)
        let codaAnalysis017Dir = echoSupport.appendingPathComponent(
            "CodaAnalysis017", isDirectory: true)
        let analysisBytes = size(of: analysisDir) + size(of: codaAnalysisDir)
            + size(of: codaAnalysis017Dir)
        let analysisCount = [analysisDir, codaAnalysisDir, codaAnalysis017Dir].reduce(0) { total, dir in
            total + ((try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles])) ?? [])
                .filter { $0.pathExtension.lowercased() == "json" }.count
        }

        // 下载的资源
        let downloads = size(of: echoSupport.appendingPathComponent("Downloads", isDirectory: true))
            + size(of: echoSupport.appendingPathComponent("downloads.json"))

        // 自定义资源
        let custom = customItems(support: support, echoSupport: echoSupport)
        let customBytes = custom.reduce(Int64.zero) { $0 + $1.byteCount }

        // 总占用与必要文件（差额保证五类相加等于总数）
        var total = size(of: bundle) + size(of: documents) + size(of: library) + size(of: tmp)
        if let group { total += size(of: group) }
        let accounted = dataCache + musicRowBytes + analysisBytes + downloads + customBytes
        let necessary = max(0, total - accounted)
        // Reconcile: if category paths ever overlap the container
        // walk, keep the headline equal to the row sum.
        let headline = accounted + necessary

        let values = try? home.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey
        ])
        let snapshot = Snapshot(
            totalBytes: headline,
            dataCacheBytes: dataCache,
            musicCacheBytes: musicRowBytes,
            musicSongCount: musicSongs,
            analysisCacheBytes: analysisBytes,
            analysisCount: analysisCount,
            downloadsBytes: downloads,
            customBytes: customBytes,
            necessaryBytes: necessary,
            volumeTotalBytes: Int64(values?.volumeTotalCapacity ?? 0),
            volumeAvailableBytes: Int64(values?.volumeAvailableCapacityForImportantUsage ?? 0)
        )
        return Computed(snapshot: snapshot, custom: custom)
    }

    private nonisolated static func customItems(support: URL, echoSupport: URL) -> [CustomResourceItem] {
        let backgroundDir = support.appendingPathComponent("EchoMusicBackground", isDirectory: true)
        let light = size(of: backgroundDir.appendingPathComponent("wallpaper.jpg"))
        let dark = size(of: backgroundDir.appendingPathComponent("wallpaper-dark.jpg"))
        var profile: Int64 = 0
        if let children = try? FileManager.default.contentsOfDirectory(
            at: echoSupport, includingPropertiesForKeys: nil) {
            for child in children where child.lastPathComponent.hasPrefix("profile-")
                && child.pathExtension.lowercased() == "jpg" {
                profile += size(of: child)
            }
        }
        let font = size(of: support.appendingPathComponent("custom-font.dat"))
        return [
            CustomResourceItem(kind: .wallpaperLight, title: "浅色背景图片",
                               detail: "应用与播放页的自定义背景（浅色）", byteCount: light),
            CustomResourceItem(kind: .wallpaperDark, title: "深色背景图片",
                               detail: "应用与播放页的自定义背景（深色）", byteCount: dark),
            CustomResourceItem(kind: .profileCard, title: "资料卡背景",
                               detail: "个人资料卡的背景图片", byteCount: profile),
            CustomResourceItem(kind: .importedFont, title: "导入字体",
                               detail: "导入的第三方字体文件", byteCount: font)
        ]
    }

    /// Allocated size of a file or directory tree. Missing paths
    /// count as zero.
    private nonisolated static func size(of url: URL) -> Int64 {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        if !isDirectory.boolValue {
            let values = try? url.resourceValues(forKeys: [
                .totalFileAllocatedSizeKey, .fileSizeKey
            ])
            return Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [
                .isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey
            ],
            options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: [
                .isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey
            ]), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        return total
    }

    // MARK: - Clearing

    /// Clears every data-cache location: the shared cache
    /// manager (image/catalogue/media/tmp files and in-memory
    /// tiers), lease-managed lock-screen artwork through its
    /// owner, diagnostic logs, and the App Group artwork cache.
    /// Downloads, music cache, custom resources, settings, and
    /// account data are untouched.
    func clearDataCache() async {
        _ = await AppCacheManager.shared.clearAll { _ in }
#if os(iOS)
        if #available(iOS 26.0, *) {
            await DynamicCoverResolver.clearCacheAndWait()
        }
        await MainActor.run {
            DiagnosticLogStore.shared.clear()
        }
#endif
        if let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.xiaxia.Auqarx.cyanic") {
            try? FileManager.default.removeItem(
                at: group.appendingPathComponent(
                    "LyricsLiveActivityArtwork", isDirectory: true))
            // Widget artwork regenerates on the next publish;
            // the live state file stays so the widget does
            // not blank out until the next track change.
            try? FileManager.default.removeItem(
                at: group.appendingPathComponent("NowPlayingWidget/artwork.jpg"))
        }
        invalidate()
    }

    /// Clears the analysis cache only (memory timelines,
    /// persisted analyses, analyzer segment caches). Audio
    /// files in the music cache and downloads are untouched;
    /// tracks simply re-analyze on next play.
    func clearAnalysisCache() async {
        await AutoMix017AnalysisDiskStore.shared.clearAll()
        // Retired-chain leftovers: the old beat-analysis and
        // Coda AutoMix directories go with the same clear.
        if let support = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: false) {
            let echoSupport = support.appendingPathComponent("EchoMusic", isDirectory: true)
            for legacy in ["analysis-cache", "CodaAnalysis"] {
                try? FileManager.default.removeItem(
                    at: echoSupport.appendingPathComponent(legacy, isDirectory: true))
            }
        }
        invalidate()
    }

    // MARK: - Formatting

    /// NetEase-style size text: two decimals, decimal units
    /// (`958.05 MB`, `0.00 KB`).
    static func formatBytes(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0.00 KB" }
        let units = ["KB", "MB", "GB", "TB"]
        var value = Double(bytes) / 1000
        var index = 0
        while value >= 1000, index < units.count - 1 {
            value /= 1000
            index += 1
        }
        return String(format: "%.2f %@", value, units[index])
    }

    /// Compact cap label for the automatic limit (`30G`, `400M`).
    static func formatCap(_ bytes: Int64) -> String {
        if bytes >= 1_000_000_000 {
            let g = Double(bytes) / 1_000_000_000
            return g == g.rounded() ? "\(Int(g))G" : String(format: "%.1fG", g)
        }
        return "\(bytes / 1_000_000)M"
    }
}

#endif
