#if os(iOS)
import Foundation

/// 后台下载传输层（Coda 借鉴 #5）：音乐缓存下载与
/// 插件源文件抓取统一走 background URLSession——
/// App 被系统杀掉后下载由系统续传，完成后唤醒
/// App 交付。两条车道以 taskDescription 前缀区分：
/// - `musiccache|<entryID>`：文件落暂存区后交
///   MusicCacheManager 校验入册（落盘语义不变）；
/// - `fetch|<urlHash>`：文件落结果区，等待中的
///   调用方经 continuation 取回；App 被杀期间完成
///   的抓取在下次调用时从结果区命中。
/// 会话在 startRuntime 激活（同标识重建即接回
/// 系统在途任务并补投完成事件）。
final class BackgroundDownloadService: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = BackgroundDownloadService()

    static let sessionIdentifier = "cyanic.background-downloads"

    /// fetch 车道 HTTP 状态错误（诊断保留状态码）。
    struct FetchHTTPError: LocalizedError {
        let statusCode: Int
        var errorDescription: String? { "HTTP \(statusCode)" }
    }

    private let lock = NSLock()
    private var session: URLSession?
    private var fetchContinuations: [String: [(UUID, CheckedContinuation<Data, Error>)]] = [:]
    private var activated = false

    private override init() { super.init() }

    /// 建立（或接回）后台会话。重复调用无副作用。
    func activate() {
        lock.lock()
        defer { lock.unlock() }
        guard !activated else { return }
        activated = true
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = true
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }

    private var activeSession: URLSession {
        activate()
        lock.lock()
        defer { lock.unlock() }
        // activate() guarantees the session exists.
        return session!
    }

    // MARK: - Music cache lane

    func enqueueMusicCacheDownload(entryID: String, url: URL) {
        let task = activeSession.downloadTask(with: url)
        task.taskDescription = "musiccache|\(entryID)"
        task.priority = URLSessionTask.lowPriority
        task.resume()
    }

    /// 在途音乐缓存任务的 entryID 集合（对账用）。
    func liveMusicCacheEntryIDs() async -> Set<String> {
        await withCheckedContinuation { continuation in
            activeSession.getAllTasks { tasks in
                let ids = tasks.compactMap { task -> String? in
                    guard let description = task.taskDescription,
                          description.hasPrefix("musiccache|") else { return nil }
                    return String(description.dropFirst("musiccache|".count))
                }
                continuation.resume(returning: Set(ids))
            }
        }
    }

    func cancelMusicCacheDownload(entryID: String) {
        activeSession.getAllTasks { tasks in
            for task in tasks where task.taskDescription == "musiccache|\(entryID)" {
                task.cancel()
            }
        }
    }

    /// 暂存文件位置（下载完成、待入册校验）。文件名
    /// 用 entryID 的 FNV 哈希：entryID 含歌名/歌手名
    /// 原文，含 "/" 的歌手名（如 AC/DC）拼路径会
    /// 被当作分隔符导致落盘失败（复核 P0-1）。
    static func stagingURL(entryID: String) -> URL {
        stagingDirectory.appendingPathComponent("\(Self.stableHash(entryID)).part")
    }

    static func stagingSidecarURL(entryID: String) -> URL {
        stagingDirectory.appendingPathComponent("\(Self.stableHash(entryID)).json")
    }

    /// Resumable partial download (fix222 item 4): bytes
    /// a cancelled prefetch already fetched stay here
    /// with a sidecar naming their source URL, expected
    /// length and ETag, so the next attempt resumes
    /// with a Range request instead of re-downloading
    /// from byte zero. Distinct from the `.part`
    /// staging file, which only ever holds a complete,
    /// ready-to-validate download.
    static func partialURL(entryID: String) -> URL {
        stagingDirectory.appendingPathComponent("\(Self.stableHash(entryID)).partial")
    }

    static func partialSidecarURL(entryID: String) -> URL {
        stagingDirectory.appendingPathComponent("\(Self.stableHash(entryID)).partial.json")
    }

    private static func stableHash(_ string: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    static var stagingDirectory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoMusic/bg-staging", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Fetch lane

    private static func fetchKey(for url: URL) -> String {
        // FNV-1a over the absolute string: stable across
        // launches without a crypto dependency.
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in url.absoluteString.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    private static var fetchDirectory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoMusic/bg-fetch", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 删除结果区内超过 1 小时 TTL 的 .bin（与命中
    /// 判定同一口径）。在途任务的结果文件尚未落盘，
    /// 不受影响。
    private static func sweepExpiredFetchResults() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: fetchDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]) else { return }
        let cutoff = Date().addingTimeInterval(-3600)
        for file in files where file.pathExtension == "bin" {
            let modified = (try? file.resourceValues(
                forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if modified < cutoff {
                try? fm.removeItem(at: file)
            }
        }
    }

    /// 后台会话抓取一个文件：结果区 1 小时内命中
    /// 直接返回（覆盖 App 被杀期间完成的抓取）；
    /// 否则入队后台下载并等待交付。超时由调用方
    /// 的通道预算控制（任务本身不设短超时，后台
    /// 续传语义优先）。
    func fetchFile(url: URL) async throws -> Data {
        // 结果区过期清扫（fix199）：此前只在同 key 复取时
        // 删过期文件，不同 URL 的结果 .bin 无界累积；
        // 每次抓取顺手清掉全部过期结果（目录很小）。
        // fix200：受数据缓存自动清理开关门控。
        if DataCacheSettings.autoCleanEnabled {
            Self.sweepExpiredFetchResults()
        }
        let key = Self.fetchKey(for: url)
        let resultURL = Self.fetchDirectory.appendingPathComponent("\(key).bin")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: resultURL.path),
           let modified = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) < 3600,
           let data = try? Data(contentsOf: resultURL), !data.isEmpty {
            return data
        }
        // 过期结果文件顺手清掉，结果区不无界增长。
        try? FileManager.default.removeItem(at: resultURL)
        // 取消感知（复核 P0-2）：调用方 8 秒通道预算
        // 取消时只移除并恢复自己的等待者，后台任务
        // 继续跑、迟到结果照常入结果区；等待者以
        // UUID 标识，不误伤同 key 的其他等待者。
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                let alreadyWaiting = fetchContinuations[key] != nil
                fetchContinuations[key, default: []].append((waiterID, continuation))
                lock.unlock()
                // 同 URL 已有在途任务时只挂接等待，不重复
                // 入队；交付时全部等待者一并恢复。
                guard !alreadyWaiting else { return }
                var request = URLRequest(url: url)
                request.setValue("Cyanic LX source importer", forHTTPHeaderField: "User-Agent")
                request.setValue("text/plain, application/json, application/javascript, */*",
                                 forHTTPHeaderField: "Accept")
                let task = activeSession.downloadTask(with: request)
                task.taskDescription = "fetch|\(key)"
                task.resume()
            }
        } onCancel: {
            lock.lock()
            var cancelled: CheckedContinuation<Data, Error>?
            if var waiters = fetchContinuations[key],
               let index = waiters.firstIndex(where: { $0.0 == waiterID }) {
                cancelled = waiters.remove(at: index).1
                fetchContinuations[key] = waiters.isEmpty ? nil : waiters
            }
            lock.unlock()
            cancelled?.resume(throwing: CancellationError())
        }
    }

    // MARK: - URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let description = downloadTask.taskDescription else { return }
        if description.hasPrefix("musiccache|") {
            let entryID = String(description.dropFirst("musiccache|".count))
            let staging = Self.stagingURL(entryID: entryID)
            try? FileManager.default.removeItem(at: staging)
            do {
                try FileManager.default.moveItem(at: location, to: staging)
            } catch {
                Task {
                    await MusicCacheManager.shared.discardBackgroundDownload(entryID: entryID)
                }
                return
            }
            // 响应元数据随文件落盘：入册校验需要状态码
            // 与 MIME（容器判定），App 重启后仍可完成。
            let http = downloadTask.response as? HTTPURLResponse
            let sidecar: [String: String] = [
                "statusCode": String(http?.statusCode ?? 0),
                "mimeType": http?.mimeType ?? "",
                "url": downloadTask.originalRequest?.url?.absoluteString ?? "",
            ]
            if let data = try? JSONEncoder().encode(sidecar) {
                try? data.write(to: Self.stagingSidecarURL(entryID: entryID), options: .atomic)
            }
            // fix222 面 C：后台缓存填充归 prefetch 桶
            // 迁移（新 API 一次记请求/字节；下载专项
            // 计数 noteDownloadCompleted 保留）。
            BatteryUsageStore.shared.recordNetwork(
                bucket: .prefetch,
                bytesIn: downloadTask.countOfBytesReceived,
                bytesOut: 0,
                failed: false)
            BatteryUsageStore.shared.noteDownloadCompleted(
                bytes: downloadTask.countOfBytesReceived)
            Task {
                await MusicCacheManager.shared.finalizeBackgroundDownload(entryID: entryID)
            }
        } else if description.hasPrefix("fetch|") {
            let key = String(description.dropFirst("fetch|".count))
            let resultURL = Self.fetchDirectory.appendingPathComponent("\(key).bin")
            try? FileManager.default.removeItem(at: resultURL)
            let http = downloadTask.response as? HTTPURLResponse
            let ok = http.map { (200..<300).contains($0.statusCode) } ?? false
            if ok {
                try? FileManager.default.moveItem(at: location, to: resultURL)
            }
            // fix222 面 C：通用后台 fetch 归 other 桶
            // 迁移（非 2xx 记 failed）。
            BatteryUsageStore.shared.recordNetwork(
                bucket: .other,
                bytesIn: downloadTask.countOfBytesReceived,
                bytesOut: 0,
                failed: !ok)
            lock.lock()
            let continuations = fetchContinuations.removeValue(forKey: key) ?? []
            lock.unlock()
            if ok, let data = try? Data(contentsOf: resultURL), !data.isEmpty {
                continuations.forEach { $0.1.resume(returning: data) }
            } else {
                continuations.forEach { $0.1.resume(throwing: FetchHTTPError(statusCode: http?.statusCode ?? -1)) }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let description = task.taskDescription else { return }
        // fix222 面 C：后台下载失败分桶（改前此路径无
        // 网络计数；fetch→other、musiccache→prefetch）。
        BatteryUsageStore.shared.recordNetwork(
            bucket: description.hasPrefix("fetch|") ? .other : .prefetch,
            bytesIn: task.countOfBytesReceived,
            bytesOut: 0,
            failed: true)
        if description.hasPrefix("fetch|") {
            let key = String(description.dropFirst("fetch|".count))
            lock.lock()
            let continuations = fetchContinuations.removeValue(forKey: key) ?? []
            lock.unlock()
            continuations.forEach { $0.1.resume(throwing: error) }
        } else if description.hasPrefix("musiccache|") {
            // 下载失败：清暂存与待入册记录，下次播放
            // 重新触发缓存（与旧前台下载失败语义一致）。
            let entryID = String(description.dropFirst("musiccache|".count))
            Task {
                await MusicCacheManager.shared.discardBackgroundDownload(entryID: entryID)
            }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        // 系统唤醒交付完毕。App 目标的
        // handleEventsForBackgroundURLSession 完成
        // 回调不在本包内（Xcode App 目标管理），
        // 此处无待办：入册工作已在
        // didFinishDownloadingTo 内排入 actor。
    }
}
#endif
