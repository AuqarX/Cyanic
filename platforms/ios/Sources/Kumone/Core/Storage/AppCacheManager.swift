import Foundation

/// Owns disposable application caches without touching user-owned downloads,
/// playlists, settings, or account credentials.
///
/// Signed-url staging files land in `tmp`, while image and other
/// transient data live under `Library/Caches`. Both locations are
/// included here, so the Settings screen can report and clear them together.
actor AppCacheManager {
    static let shared = AppCacheManager()

    struct ClearResult: Sendable {
        let fileCount: Int
        let byteCount: Int64
    }

    typealias ProgressHandler = @Sendable (Double) async -> Void

    private let fileManager = FileManager.default

    /// 文件清单短期记忆（build130）：全量递归枚举
    /// Caches 在图片目录数万文件时明显卡顿；5 秒内
    /// 复用同一份枚举结果，清理后主动失效。
    private var cachedFileList: [URL]?
    private var cachedFileListAt: Date = .distantPast

    func clearAll(progress: @escaping ProgressHandler) async -> ClearResult {
        // NSCache keeps images alive even after their disk files are gone.
        await ImageCache.shared.removeAll()
        // The shared URL cache keeps its own database under
        // Caches; clearing through the API keeps it consistent
        // instead of deleting files under a live cache.
        URLCache.shared.removeAllCachedResponses()

        await MainActor.run {
            HomeRecommendationCache.shared.clear()
            LXPlaylistDetailCache.shared.clear()
            PlatformPlaylistListCache.shared.clear()
            NeteasePlaylistDetailCache.shared.clear()
            AccountPlaylistTracksCache.shared.clear()
        }

        let result = await clearFiles(cacheFiles(), progress: progress)
        cachedFileList = nil
        await progress(1)
        return result
    }

    private func clearFiles(_ files: [URL], progress: @escaping ProgressHandler) async -> ClearResult {
        let total = max(files.count, 1)
        var removedFiles = 0
        var removedBytes: Int64 = 0

        for (index, file) in files.enumerated() {
            if let values = try? file.resourceValues(forKeys: [.fileSizeKey]) {
                removedBytes += Int64(values.fileSize ?? 0)
            }
            if fileManager.fileExists(atPath: file.path) {
                try? fileManager.removeItem(at: file)
                removedFiles += 1
            }
            if index == files.count - 1 || index.isMultiple(of: 8) {
                await progress(min(1, Double(index + 1) / Double(total)))
            }
        }

        removeEmptyDirectories()
        return ClearResult(fileCount: removedFiles, byteCount: removedBytes)
    }

    // MARK: - 数据缓存预算淘汰候选（fix200）

    /// 一条可淘汰的数据缓存文件：字节数、最近访问时间
    /// （淘汰排序键）与类别名（日志明细用）。
    struct EvictionCandidate: Sendable {
        let url: URL
        let size: Int64
        let lastAccess: Date
        let category: String
    }

    /// 枚举可参与 LRU 淘汰的数据缓存文件，按最近访问
    /// 从旧到新排序。根目录与手动清理同源（cacheRoots）
    /// 并补分析目录与首页快照；豁免：锁屏动态封面
    /// （lease 管理，系统可能正在显示）、音乐缓存
    /// （独立上限体系）、解密/整文件副本各自的最新
    /// 文件（可能是正在播的那首）、当前曲与下一首
    /// 的封面图片文件（fix205，ImageCache 登记的受
    /// 保护文件名，播放中清掉会致切歌冷获取）、在途
    /// 写入（120 秒内修改；tmp 内 600 秒内修改，下载
    /// 暂存可达分钟级）。诊断日志与 App Group 不在
    /// 根目录内，计入占用但不淘汰。
    func dataCacheEvictionCandidates() -> [EvictionCandidate] {
        let now = Date()
        var roots = cacheRoots()
        if let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let echo = support.appendingPathComponent("EchoMusic", isDirectory: true)
            for name in ["CodaAnalysis", "CodaAnalysis017"] {
                roots.append(echo.appendingPathComponent(name, isDirectory: true))
            }
            roots.append(support.appendingPathComponent("CyanicHomeCache", isDirectory: true))
        }
        var seenRoots: Set<String> = []
        roots = roots.filter { seenRoots.insert($0.path).inserted }

        let tmpPath = fileManager.temporaryDirectory.path
        let protectedImageNames = ImageCache.shared.protectedDiskFileNames()
        var candidates: [EvictionCandidate] = []
        var newestPlaybackCopy: [String: (url: URL, modified: Date)] = [:]
        for root in roots {
            guard fileManager.fileExists(atPath: root.path) else { continue }
            guard let enumerator = fileManager.enumerator(
                at: root,
                includingPropertiesForKeys: [
                    .isRegularFileKey, .fileSizeKey,
                    .contentModificationDateKey, .contentAccessDateKey
                ],
                options: []) else { continue }
            let inTmp = root.path == tmpPath
            for case let file as URL in enumerator {
                guard let values = try? file.resourceValues(forKeys: [
                    .isRegularFileKey, .fileSizeKey,
                    .contentModificationDateKey, .contentAccessDateKey
                ]), values.isRegularFile == true else { continue }
                let components = file.pathComponents
                if components.contains("LockScreenArtwork") { continue }
                if components.contains("MusicCache") { continue }
                // fix205：当前/下一首封面图片文件豁免。
                if components.contains("images"),
                   protectedImageNames.contains(file.lastPathComponent) { continue }
                // URLCache 数据库走 API 清理（预算淘汰末段），
                // 不在活缓存下删文件。
                if file.lastPathComponent.hasPrefix("Cache.db") { continue }
                let modified = values.contentModificationDate ?? .distantPast
                // 在途写入保护：刚修改的文件不淘汰。
                let writeGuard: TimeInterval = inTmp ? 600 : 120
                guard now.timeIntervalSince(modified) >= writeGuard else { continue }
                let lastAccess = max(values.contentAccessDate ?? modified, modified)
                let category = Self.evictionCategory(for: file)
                candidates.append(EvictionCandidate(
                    url: file,
                    size: Int64(values.fileSize ?? 0),
                    lastAccess: lastAccess,
                    category: category))
                if category == "解密副本" || category == "整文件副本" {
                    if let current = newestPlaybackCopy[category] {
                        if modified > current.modified {
                            newestPlaybackCopy[category] = (file, modified)
                        }
                    } else {
                        newestPlaybackCopy[category] = (file, modified)
                    }
                }
            }
        }
        let protected = Set(newestPlaybackCopy.values.map { $0.url.path })
        candidates.removeAll { protected.contains($0.url.path) }
        candidates.sort { $0.lastAccess < $1.lastAccess }
        return candidates
    }

    private static func evictionCategory(for url: URL) -> String {
        let components = url.pathComponents
        if components.contains("CyanicLyrics") { return "歌词缓存" }
        if components.contains("CodaChainDecryptedPlayback") { return "解密副本" }
        if components.contains("CodaChainWholeFilePlayback") { return "整文件副本" }
        if components.contains("StaticImmersiveArtwork") { return "静态封面" }
        if components.contains("bg-fetch") { return "后台抓取" }
        if components.contains("analysis-cache")
            || components.contains("CodaAnalysis")
            || components.contains("CodaAnalysis017") { return "分析缓存" }
        if components.contains("CyanicHomeCache") { return "首页快照" }
        if components.contains("images") { return "图片缓存" }
        if components.contains("tmp") { return "临时文件" }
        return "数据缓存"
    }

    private func cacheRoots() -> [URL] {
        var roots: [URL] = []
        if let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first {
            roots.append(caches)
        }
        roots.append(fileManager.temporaryDirectory)

        // Keep Application Support intact by only including directories that
        // are explicitly named as cache/temp. User-saved downloads stored
        // there are intentionally preserved.
        if let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let support = applicationSupport.appendingPathComponent("EchoMusic", isDirectory: true)
            if let children = try? fileManager.contentsOfDirectory(
                at: support,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) {
                roots.append(contentsOf: children.filter { url in
                    let name = url.lastPathComponent.lowercased()
                    return name.contains("cache") || name.contains("temp") || name == "tmp"
                })
            }
            // The background fetch result area is cache-class
            // data whose name matches none of the patterns
            // above; name it explicitly so a data-cache clear
            // reaches it (fix199). The music-cache pipeline
            // directories (bg-staging, music-mirror) stay out:
            // they belong to the music cache.
            roots.append(support.appendingPathComponent("bg-fetch", isDirectory: true))
        }
        return roots
    }

    private func cacheFiles() -> [URL] {
        if let cachedFileList,
           Date().timeIntervalSince(cachedFileListAt) < 5 {
            return cachedFileList
        }
        let result = enumerateCacheFiles()
        cachedFileList = result
        cachedFileListAt = Date()
        return result
    }

    private func enumerateCacheFiles() -> [URL] {
        var result: [URL] = []
        for root in cacheRoots() {
            guard fileManager.fileExists(atPath: root.path) else { continue }
            guard let enumerator = fileManager.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: []
            ) else { continue }
            for case let file as URL in enumerator {
                guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                    continue
                }
                // Lock-screen dynamic-cover videos are lease-managed by
                // DynamicCoverResolver (the system may be displaying a
                // file right now); deleting them here would bypass that
                // protection. They are cleared through
                // DynamicCoverResolver.clearCache() on full clear.
                if file.pathComponents.contains("LockScreenArtwork") { continue }
                // MusicCache files are managed by MusicCacheManager
                // (LRU + user-set cap) and reported as 音乐缓存 on
                // the storage page; the generic data-cache clear
                // must never sweep them.
                if file.pathComponents.contains("MusicCache") { continue }
                result.append(file)
            }
        }
        return result
    }

    private func removeEmptyDirectories() {
        for root in cacheRoots() {
            guard let enumerator = fileManager.enumerator(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: []
            ) else { continue }
            let directories = (enumerator.allObjects as? [URL] ?? [])
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .sorted { $0.path.count > $1.path.count }
            for directory in directories {
                if let contents = try? fileManager.contentsOfDirectory(atPath: directory.path), contents.isEmpty {
                    try? fileManager.removeItem(at: directory)
                }
            }
        }
    }
}
