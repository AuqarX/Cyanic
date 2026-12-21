#if os(iOS)
import Foundation

/// 启动缓存维护（fix199）：给所有「只在写入时修剪、进程被杀
/// 就留孤儿」的缓存补一轮启动清扫，并把共享 URLCache 的
/// 容量钉死。
///
/// 背景：用户真机 Cyanic 占用 8GB+、数据缓存为大头。审计
/// 发现各缓存写入路径大多有上限，但三类残留没有回收者：
/// tmp 里的下载/导出/分析暂存（进程被系统杀掉后 defer
/// 不再执行）、封面渲染的 `.tmp.mp4`（修剪明确跳过）、
/// 解密暂存的无扩展名文件（修剪按扩展名过滤掉）。本轮
/// 清扫只删「年龄足够大、必为死进程残留」的文件，在途
/// 写入（秒级完成）不受影响；用户数据（下载、收藏、
/// 歌单、设置）一律不碰。
enum CacheMaintenance {
    /// 共享 URLCache 容量：此前从未配置，`URLSession.shared`
    /// 的零星调用（解密整文件下载的探测、LX 目录请求）走
    /// 系统默认容量。钉死 10MB 内存 / 50MB 磁盘，超限由
    /// 系统按 LRU 淘汰。
    static func configureSharedURLCache() {
        URLCache.shared.memoryCapacity = 10 * 1024 * 1024
        URLCache.shared.diskCapacity = 50 * 1024 * 1024
    }

    /// 冷启动清扫入口（IOSMainWindow 2500ms 档调用）：
    /// 文件清扫在 utility 分离任务跑，音乐缓存上限复查
    /// 回 actor 执行，结果记一行重要级诊断日志。
    static func runLaunchSweep() async {
        configureSharedURLCache()
        let report = await Task.detached(priority: .utility) {
            sweep()
        }.value
        // 音乐缓存上限复查：自动上限随可用空间变化，
        // 此前只在写入时修剪；启动复查让缩小的上限
        // 立即生效。当前播放曲经 protectedCachePlaybackKey
        // 豁免淘汰（与存储页改上限同一口径）。
        let protectedKey = await MainActor.run {
            PlayerService.shared.protectedCachePlaybackKey
        }
        await MusicCacheManager.shared.trim(protectedPlaybackKey: protectedKey)
        await AutoMix017AnalysisDiskStore.shared.trimToBudget()
        let totalFiles = report.values.reduce(0) { $0 + $1.files }
        let totalBytes = report.values.reduce(Int64(0)) { $0 + $1.bytes }
        let detail = report
            .sorted { $0.key < $1.key }
            .map { "\($0.key) \($0.value.files) 个/\(megabytes($0.value.bytes))MB" }
            .joined(separator: " · ")
        DiagnosticLogStore.shared.append(
            level: .info, category: "缓存维护",
            message: "启动清扫：删除 \(totalFiles) 个文件，释放 \(megabytes(totalBytes))MB",
            detail: detail.isEmpty ? nil : detail,
            runCategory: .system, importance: .important)
    }

    private static func megabytes(_ bytes: Int64) -> String {
        String(format: "%.1f", Double(bytes) / 1_048_576)
    }

    // MARK: - Sweep

    private struct Tally: Sendable {
        var files = 0
        var bytes: Int64 = 0
    }

    private nonisolated static func sweep() -> [String: Tally] {
        let fm = FileManager.default
        let now = Date()
        var report: [String: Tally] = [:]
        func record(_ key: String, _ tally: Tally) {
            guard tally.files > 0 else { return }
            var merged = report[key] ?? Tally()
            merged.files += tally.files
            merged.bytes += tally.bytes
            report[key] = merged
        }

        let tmp = fm.temporaryDirectory
        // tmp 顶层条目：超过 24 小时的一律是死进程残留
        // （在途写入都在秒级完成，后台会话的交付文件由
        // 系统管理且交付后立即移走）。
        record("临时文件", removeAgedTopLevelEntries(
            in: tmp, olderThan: now.addingTimeInterval(-24 * 3600)))
        // AutoMix 分析暂存目录按进程建（UUID 后缀），
        // 超过 1 小时的必为上个进程残留。
        record("分析暂存", removeAgedTopLevelEntries(
            in: tmp, olderThan: now.addingTimeInterval(-3600),
            namePrefix: "coda-beat-analysis-"))

        if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            // 封面渲染临时文件：修剪跳过 .tmp.mp4（归渲染
            // 者 defer），被杀进程的残留在此回收。
            for name in ["LockScreenArtwork", "StaticImmersiveArtwork"] {
                record("封面临时", removeFiles(
                    in: caches.appendingPathComponent(name, isDirectory: true),
                    olderThan: now.addingTimeInterval(-3600)) {
                    $0.hasSuffix(".tmp.mp4")
                })
            }
            // 解密/整文件播放缓存：走各自的修剪（件数+
            // 字节双上限，含无扩展名暂存回收）。
            record("解密暂存", tallyOfDirectory(
                caches.appendingPathComponent("CodaChainDecryptedPlayback", isDirectory: true)) {
                CodaChainEncryptedAudio.pruneForMaintenance()
            })
            record("整文件缓存", tallyOfDirectory(
                caches.appendingPathComponent("CodaChainWholeFilePlayback", isDirectory: true)) {
                CodaChainWholeFileDownload.pruneForMaintenance()
            })
            // 歌词磁盘缓存：过期清扫 + 容量上限。
            record("歌词缓存", tallyOfDirectory(
                caches.appendingPathComponent("CyanicLyrics/v1", isDirectory: true)) {
                CyanicLyricsCache.sweepDiskCache()
            })
        }

        if let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let echo = support.appendingPathComponent("EchoMusic", isDirectory: true)
            // bg-fetch 结果区：1 小时 TTL 之外的 .bin 直接删
            // （此前只在同 key 复取时顺手清，不同 URL 的
            // 结果文件无界累积）。
            record("后台抓取", removeFiles(
                in: echo.appendingPathComponent("bg-fetch", isDirectory: true),
                olderThan: now.addingTimeInterval(-3600)) {
                $0.hasSuffix(".bin")
            })
            // bg-staging：待入册清单引用的暂存保留，其余
            // 超过 24 小时的孤儿删除。
            record("下载暂存", sweepStagingOrphans(echoSupport: echo, now: now))
        }
        return report
    }

    // MARK: - Helpers

    /// 删除目录顶层超过年龄线的条目（文件或目录），
    /// 返回删除的文件数与释放字节（目录递归计数）。
    private nonisolated static func removeAgedTopLevelEntries(
        in directory: URL, olderThan cutoff: Date, namePrefix: String? = nil
    ) -> Tally {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]) else { return Tally() }
        var tally = Tally()
        for entry in entries {
            if let namePrefix, !entry.lastPathComponent.hasPrefix(namePrefix) { continue }
            let modified = (try? entry.resourceValues(
                forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            guard modified < cutoff else { continue }
            let stats = treeStats(of: entry)
            if (try? fm.removeItem(at: entry)) != nil {
                tally.files += stats.files
                tally.bytes += stats.bytes
            }
        }
        return tally
    }

    /// 删除目录内（顶层）超过年龄线且文件名命中的文件。
    private nonisolated static func removeFiles(
        in directory: URL, olderThan cutoff: Date, matching: (String) -> Bool
    ) -> Tally {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]) else { return Tally() }
        var tally = Tally()
        for entry in entries where matching(entry.lastPathComponent) {
            let values = try? entry.resourceValues(
                forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true,
                  (values?.contentModificationDate ?? .distantPast) < cutoff else { continue }
            if (try? fm.removeItem(at: entry)) != nil {
                tally.files += 1
                tally.bytes += Int64(values?.fileSize ?? 0)
            }
        }
        return tally
    }

    /// 以「修剪前后目录差额」计量外部修剪函数的回收量。
    private nonisolated static func tallyOfDirectory(
        _ directory: URL, prune: () -> Void
    ) -> Tally {
        let before = treeStats(of: directory)
        prune()
        let after = treeStats(of: directory)
        return Tally(files: max(0, before.files - after.files),
                     bytes: max(0, before.bytes - after.bytes))
    }

    /// bg-staging 孤儿清扫：待入册清单（music-cache-
    /// pending.json）引用的暂存哈希保留；其余超过
    /// 24 小时的 .part/.json 删除。
    private nonisolated static func sweepStagingOrphans(echoSupport: URL, now: Date) -> Tally {
        let fm = FileManager.default
        let staging = echoSupport.appendingPathComponent("bg-staging", isDirectory: true)
        var keepHashes: Set<String> = []
        let pendingURL = echoSupport
            .appendingPathComponent("MusicCache/music-cache-pending.json")
        if let data = try? Data(contentsOf: pendingURL),
           let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            for row in rows {
                if let id = row["id"] as? String {
                    keepHashes.insert(stableHash(id))
                }
            }
        }
        let cutoff = now.addingTimeInterval(-24 * 3600)
        return removeFiles(in: staging, olderThan: cutoff) { name in
            let stem = (name as NSString).deletingPathExtension
            return (name.hasSuffix(".part") || name.hasSuffix(".json"))
                && !keepHashes.contains(stem)
        }
    }

    /// 与 BackgroundDownloadService.stableHash 同算法
    /// （FNV-1a 64 位十六进制），暂存文件名即此哈希。
    private nonisolated static func stableHash(_ string: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    private nonisolated static func treeStats(of url: URL) -> Tally {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return Tally() }
        if !isDirectory.boolValue {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return Tally(files: 1, bytes: Int64(size))
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]) else { return Tally() }
        var tally = Tally()
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true else { continue }
            tally.files += 1
            tally.bytes += Int64(values?.fileSize ?? 0)
        }
        return tally
    }
}

#endif
