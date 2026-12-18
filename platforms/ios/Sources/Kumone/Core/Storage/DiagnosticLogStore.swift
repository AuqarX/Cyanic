import Combine
import Observation
import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Small, local-only diagnostic journal for the support flow.  It deliberately
/// stores messages supplied by the app rather than request headers, cookies,
/// tokens, or raw provider responses.
@MainActor
@Observable
final class DiagnosticLogStore {
    static let shared = DiagnosticLogStore()

    enum Level: String, CaseIterable, Codable, Identifiable, Sendable {
        case info
        case warning
        case error

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .info: return "信息"
            case .warning: return "警告"
            case .error: return "错误"
            }
        }
    }

    struct Entry: Codable, Identifiable, Hashable, Sendable {
        let id: UUID
        let date: Date
        let level: Level
        let category: String
        let message: String
        let detail: String?
    }

    private(set) var entries: [Entry] = []

    @ObservationIgnored private let fileManager = FileManager.default
    @ObservationIgnored private let maxEntries = 500
    /// 文本日志的串行后台写队列（性能治理，审计 #8）：
    /// append 只攒行进缓冲，格式化与 FileHandle 写都在
    /// 后台批量执行，滚动路径不再同步写文件。分享取
    /// 文件前经 currentLogFileURL 同步刷盘，不丢行。
    @ObservationIgnored private let textLogQueue = DispatchQueue(label: "moumusic.diagnostics.textlog", qos: .utility)
    @ObservationIgnored private var pendingTextEntries: [Entry] = []
    @ObservationIgnored private var textFlushTask: Task<Void, Never>?
    /// JSON 全量落盘的合并任务：切歌突发十余次 append
    /// 此前每次都编码最多 500 条全量原子写。
    @ObservationIgnored private var persistTask: Task<Void, Never>?

    /// 当前 tab 名（长时采样用）：由主窗口在切 tab
    /// 时写入，采样行据此标注退化发生时的页面；
    /// 初值与主窗口初始 tab（home）一致。
    @ObservationIgnored var currentTabName = "home"

    @ObservationIgnored private let launchDate = Date()
    @ObservationIgnored private var samplingTask: Task<Void, Never>?

    private init() {
        load()
        #if os(iOS)
        // 进后台同步刷盘：后台被系统回收时缓冲行不丢。
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushTextLogSync() }
        }
        #endif
        startLongRunSampling()
    }

    // MARK: - 长时退化采样（build130）

    /// 每 5 分钟记一行采样（进程内存、图片磁盘缓存
    /// 体积、关键存储条目数、当前 tab、运行时长），
    /// 启动时另记一行各持久存储体积对照。采样只写
    /// 现有诊断日志、不新增 UI；目录统计在后台算，
    /// 开销可忽略。下次出现长时卡顿时，对照采样行
    /// 即可定位是内存、磁盘缓存还是某存储在涨。
    private func startLongRunSampling() {
        samplingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.recordStorageSnapshot(reason: "启动")
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(300))
                guard !Task.isCancelled else { return }
                #if os(iOS)
                // Background: skip the directory walk entirely;
                // the next foreground sample covers the gap.
                if UIApplication.shared.applicationState == .background {
                    continue
                }
                #endif
                self.recordStorageSnapshot(reason: "采样")
            }
        }
    }

    private func recordStorageSnapshot(reason: String) {
        let tabName = currentTabName
        let entryCount = entries.count
        let favoriteCount = FavoritesStore.shared.tracks.count
        let pendingCount = PendingFavoriteSyncStore.shared.entries.count
        let queueCount = PlayerService.shared.queue.count
        let uptimeMinutes = Int(Date().timeIntervalSince(launchDate) / 60)
        let logsDirectory = self.logsDirectory
        Task.detached(priority: .utility) { [weak self] in
            let imageStats = ImageCache.diskStats()
            let logStats = ImageCache.directoryStats(logsDirectory)
            let memoryMB = Self.residentMemoryMB()
            let message = "内存 \(String(format: "%.0f", memoryMB))MB · "
                + "图片磁盘缓存 \(imageStats.files) 个/\(Self.megabytes(imageStats.bytes))MB · "
                + "诊断日志 \(logStats.files) 个/\(Self.megabytes(logStats.bytes))MB · "
                + "收藏 \(favoriteCount) · 待同步 \(pendingCount) · 队列 \(queueCount) 首 · "
                + "日志条目 \(entryCount) · tab \(tabName) · 运行 \(uptimeMinutes) 分钟"
            var detail: String?
            if reason == "启动" {
                detail = Self.persistentStorageDetail()
            }
            await MainActor.run {
                self?.append(level: .info, category: "长时采样",
                             message: "\(reason)：\(message)", detail: detail)
            }
        }
    }

    private nonisolated static func megabytes(_ bytes: Int64) -> String {
        String(format: "%.1f", Double(bytes) / 1_048_576)
    }

    /// 进程常驻内存（MB）：mach task_info 读取，
    /// 失败回 -1（采样行会如实显示）。
    private nonisolated static func residentMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return -1 }
        return Double(info.resident_size) / 1_048_576
    }

    /// 启动对照行：Application Support/EchoMusic 下
    /// 各持久文件体积（收藏/下载/历史/队列等 JSON
    /// 都在这里），按体积降序列前 12 个，便于下次
    /// 对照哪个存储在涨。
    private nonisolated static func persistentStorageDetail() -> String {
        let fileManager = FileManager.default
        guard let support = fileManager.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return "持久存储：目录不可用"
        }
        let root = support.appendingPathComponent("EchoMusic", isDirectory: true)
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]) else {
            return "持久存储：EchoMusic 目录为空"
        }
        var files: [(name: String, bytes: Int64)] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            files.append((url.lastPathComponent, Int64(values.fileSize ?? 0)))
        }
        files.sort { $0.bytes > $1.bytes }
        let lines = files.prefix(12).map { "\($0.name) \(megabytes($0.bytes))MB" }
        return "持久存储（前 \(lines.count)/共 \(files.count) 个文件）：" + lines.joined(separator: " · ")
    }

    func append(level: Level, category: String, message: String, detail: String? = nil) {
        let safeDetail = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        let entry = Entry(
            id: UUID(),
            date: Date(),
            level: level,
            category: category,
            message: message,
            detail: safeDetail?.isEmpty == false ? safeDetail : nil
        )
        entries.insert(entry, at: 0)
        if entries.count > maxEntries {
            entries.removeLast(entries.count - maxEntries)
        }
        schedulePersist()
        appendTextLog(entry)
    }

    /// JSON 落盘合并：前台 3 秒、后台 10 秒一次
    /// （发热治理 H27，后台播放的切歌日志不再每
    /// 3 秒全量编码 500 条）：内存 entries 即时更新
    /// （导出走内存）；文本日志 1 秒合并批量写，error
    /// 级别与进后台时同步刷盘（崩溃前关键行不丢），
    /// 分享取文件前同步刷盘；目录修剪随合并落盘一起做。
    private func schedulePersist() {
        persistTask?.cancel()
        #if os(iOS)
        let inBackground =
            UIApplication.shared.applicationState == .background
        #else
        let inBackground = false
        #endif
        persistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(inBackground ? 10 : 3))
            guard !Task.isCancelled, let self else { return }
            self.save()
            self.trimTextLogs()
        }
    }

    func clear() {
        persistTask?.cancel()
        persistTask = nil
        textFlushTask?.cancel()
        textFlushTask = nil
        pendingTextEntries.removeAll()
        entries.removeAll(keepingCapacity: false)
        let jsonURL = fileURL
        let directory = logsDirectory
        textLogQueue.sync {
            let fileManager = FileManager.default
            try? fileManager.removeItem(at: jsonURL)
            // 只删目录内文件、不删目录本身：logsDirectory
            // 只解析创建一次，目录被删后本会话后续文本
            // 日志会因目录不存在而全部丢失。
            if let contents = try? fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil) {
                for url in contents {
                    try? fileManager.removeItem(at: url)
                }
            }
            try? fileManager.createDirectory(
                at: directory, withIntermediateDirectories: true)
        }
    }

    /// 落盘目录：App 的 Documents/EchoLogs。Info.plist 已开启
    /// `UIFileSharingEnabled`，用户可以在 iPhone「文件」App →
    /// 我的 iPhone → Echo Music → EchoLogs 里直接拿到日志文件转发。
    /// 目录只解析一次：旧实现每次取用都在主线程跑
    /// createDirectory，主 actor 同步路径上不该有文件 IO。
    @ObservationIgnored private lazy var cachedLogsDirectory: URL = {
        let base = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directory = base.appendingPathComponent("EchoLogs", isDirectory: true)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }()

    var logsDirectory: URL { cachedLogsDirectory }

    /// 日志文件名（build131）：Cyanic-年月日.log；
    /// 单文件超过 5MB 归档时加 8 位随机后缀区分
    /// （Cyanic-20261217-668b2ae2.log）。旧 Echo-*
    /// 文件不改名，列表与详情照常可读。
    nonisolated static func logFileName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd"
        return "Cyanic-\(formatter.string(from: date)).log"
    }

    struct LogFile: Identifiable, Hashable, Sendable {
        let url: URL
        let byteCount: Int64
        let modifiedAt: Date

        var id: String { url.path }
        var name: String { url.lastPathComponent }
    }

    /// 日志目录内全部 .log 文件（新 Cyanic-* 与旧
    /// Echo-*、崩溃现场文件），按修改时间倒序。
    /// 取列表前先刷盘，当日文件大小如实。
    func logFiles() -> [LogFile] {
        flushTextLogSync()
        guard let urls = try? fileManager.contentsOfDirectory(
            at: logsDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]) else { return [] }
        var files: [LogFile] = []
        for url in urls where url.pathExtension.lowercased() == "log" {
            let values = try? url.resourceValues(
                forKeys: [.fileSizeKey, .contentModificationDateKey])
            let byteCount = Int64(values?.fileSize ?? 0)
            // Skip the empty file currentLogFileURL creates
            // for sharing; it is not a real log yet.
            guard byteCount > 0 else { continue }
            files.append(LogFile(
                url: url,
                byteCount: byteCount,
                modifiedAt: values?.contentModificationDate ?? .distantPast))
        }
        files.sort { $0.modifiedAt > $1.modifiedAt }
        return files
    }

    /// 按天滚动的纯文本日志，分享时直接给这个文件。
    /// 取文件前先把缓冲刷盘，保证分享到的不丢行。
    var currentLogFileURL: URL {
        flushTextLogSync()
        // 写前确保目录存在：目录只在首次解析时创建，
        // 清空日志或外部删除后不再重建会丢本会话日志。
        try? fileManager.createDirectory(
            at: logsDirectory, withIntermediateDirectories: true)
        let url = logsDirectory.appendingPathComponent(Self.logFileName(for: Date()))
        if !fileManager.fileExists(atPath: url.path) {
            try? Data().write(to: url, options: .atomic)
        }
        return url
    }

    func exportData() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(entries)) ?? Data("[]".utf8)
    }

    /// 把一条记录追加到当天的文本日志：主线程只攒缓冲，
    /// 格式化与写文件在后台串行队列批量执行（1 秒合并
    /// 窗口）；单文件超过 5MB 时换新文件，只保留最近
    /// 7 天（修剪随 JSON 合并落盘执行）。
    private func appendTextLog(_ entry: Entry) {
        pendingTextEntries.append(entry)
        // error 行多在崩溃/故障前出现：立即入队刷盘，
        // 不等 1 秒合并窗口。入队是异步的：旧实现在此
        // queue.sync 等后台写完，主线程被后台 IO 堵住
        // 正是 build144 看门狗杀的同类隐患；异步入队
        // 后写盘在毫秒级落地，进程被杀的丢行窗口可忽略。
        if entry.level == .error {
            flushTextLog()
            return
        }
        guard textFlushTask == nil else { return }
        textFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            self.textFlushTask = nil
            self.flushTextLog()
        }
    }

    private func flushTextLog() {
        guard !pendingTextEntries.isEmpty else { return }
        let batch = pendingTextEntries
        pendingTextEntries.removeAll()
        let directory = logsDirectory
        textLogQueue.async {
            Self.writeTextEntries(batch, in: directory)
            // build130：修剪随刷盘执行（串行队列内
            // 与写文件同序），持续 append 也不会饿死。
            Self.trimTextLogs(in: directory)
        }
    }

    private func flushTextLogSync() {
        guard !pendingTextEntries.isEmpty else { return }
        let batch = pendingTextEntries
        pendingTextEntries.removeAll()
        let directory = logsDirectory
        textLogQueue.sync {
            Self.writeTextEntries(batch, in: directory)
        }
    }

    private nonisolated static func writeTextEntries(_ batch: [Entry], in directory: URL) {
        let fileManager = FileManager.default
        // 写前确保目录存在（与 currentLogFileURL 同
        // 口径）：目录缺失时 Data.write/FileHandle 都会
        // 静默失败，本会话文本日志全丢。
        try? fileManager.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(logFileName(for: Date()))
        if !fileManager.fileExists(atPath: url.path) {
            try? Data().write(to: url, options: .atomic)
        }
        if let attributes = try? fileManager.attributesOfItem(atPath: url.path),
           let size = attributes[.size] as? Int, size > 5 * 1024 * 1024 {
            let suffix = String(UUID().uuidString.prefix(8)).lowercased()
            let archive = directory.appendingPathComponent(
                "\(url.deletingPathExtension().lastPathComponent)-\(suffix).log")
            try? fileManager.moveItem(at: url, to: archive)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        var text = ""
        for entry in batch {
            text += "[\(formatter.string(from: entry.date))] [\(entry.level.rawValue.uppercased())] [\(entry.category)] \(entry.message)\n"
            if let detail = entry.detail {
                for part in detail.split(separator: "\n") {
                    text += "    \(part)\n"
                }
            }
        }
        guard let data = text.data(using: .utf8) else { return }
        if fileManager.fileExists(atPath: url.path),
           let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// 修剪与写文件同走串行队列：避免主线程删文件与
    /// 后台归档/追加并发操作同一目录。
    private func trimTextLogs() {
        let directory = logsDirectory
        textLogQueue.async {
            Self.trimTextLogs(in: directory)
        }
    }

    /// build130：修剪改为按修改时间保留最近 7 天且
    /// 总量 ≤20MB（旧口径按文件名字典序留 7 个，
    /// 同日归档名含 UUID 顺序不严格）；修剪挂到每
    /// 次文本刷盘后执行，不再只挂 3 秒防抖后（持续
    /// append 时防抖被反复重置、修剪会被饿死）。
    private nonisolated static func trimTextLogs(in directory: URL) {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        var logs: [(url: URL, modified: Date, size: Int64)] = []
        for url in files where url.pathExtension.lowercased() == "log" {
            let values = try? url.resourceValues(
                forKeys: [.contentModificationDateKey, .fileSizeKey])
            logs.append((url,
                         values?.contentModificationDate ?? .distantPast,
                         Int64(values?.fileSize ?? 0)))
        }
        logs.sort { $0.modified < $1.modified }
        let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
        var total = logs.reduce(Int64(0)) { $0 + $1.size }
        let byteBudget: Int64 = 20 * 1024 * 1024
        for entry in logs {
            let expired = entry.modified < cutoff
            guard expired || total > byteBudget else { continue }
            // 最新一个文件永远保留（当日日志正在写）。
            guard entry.url != logs.last?.url else { continue }
            try? fileManager.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    @ObservationIgnored private lazy var cachedFileURL: URL = {
        let root = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoMusic", isDirectory: true)
        try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        return root.appendingPathComponent("diagnostic-logs.json")
    }()

    private var fileURL: URL { cachedFileURL }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        entries = Array((try? decoder.decode([Entry].self, from: data))?.prefix(maxEntries) ?? [])
    }

    private func save() {
        // 编码与写文件移出主线程（条目为 Sendable 值拷贝）。
        let snapshot = entries
        let url = fileURL
        textLogQueue.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(snapshot) else { return }
            // fileURL 的父目录同样只在首次解析时创建，
            // 写前确保存在，避免同类静默丢盘。
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
}
