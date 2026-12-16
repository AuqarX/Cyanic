import Combine
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Small, local-only diagnostic journal for the support flow.  It deliberately
/// stores messages supplied by the app rather than request headers, cookies,
/// tokens, or raw provider responses.
@MainActor
final class DiagnosticLogStore: ObservableObject {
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

    @Published private(set) var entries: [Entry] = []

    private let fileManager = FileManager.default
    private let maxEntries = 500
    /// 文本日志的串行后台写队列（性能治理，审计 #8）：
    /// append 只攒行进缓冲，格式化与 FileHandle 写都在
    /// 后台批量执行，滚动路径不再同步写文件。分享取
    /// 文件前经 currentLogFileURL 同步刷盘，不丢行。
    private let textLogQueue = DispatchQueue(label: "moumusic.diagnostics.textlog", qos: .utility)
    private var pendingTextEntries: [Entry] = []
    private var textFlushTask: Task<Void, Never>?
    /// JSON 全量落盘的合并任务：切歌突发十余次 append
    /// 此前每次都编码最多 500 条全量原子写。
    private var persistTask: Task<Void, Never>?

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

    /// JSON 落盘合并到 3 秒一次：内存 entries 即时更新
    /// （导出走内存）；文本日志 1 秒合并批量写，error
    /// 级别与进后台时同步刷盘（崩溃前关键行不丢），
    /// 分享取文件前同步刷盘；目录修剪随合并落盘一起做。
    private func schedulePersist() {
        persistTask?.cancel()
        persistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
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
        textLogQueue.sync {
            try? fileManager.removeItem(at: fileURL)
            try? fileManager.removeItem(at: logsDirectory)
        }
    }

    /// 落盘目录：App 的 Documents/EchoLogs。Info.plist 已开启
    /// `UIFileSharingEnabled`，用户可以在 iPhone「文件」App →
    /// 我的 iPhone → Echo Music → EchoLogs 里直接拿到日志文件转发。
    var logsDirectory: URL {
        let base = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directory = base.appendingPathComponent("EchoLogs", isDirectory: true)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// 按天滚动的纯文本日志，分享时直接给这个文件。
    /// 取文件前先把缓冲刷盘，保证分享到的不丢行。
    var currentLogFileURL: URL {
        flushTextLogSync()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd"
        let url = logsDirectory.appendingPathComponent("Echo-\(formatter.string(from: Date())).log")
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
        // error 行多在崩溃/故障前出现：立即同步刷盘，
        // 不等 1 秒合并窗口（进程被杀时缓冲行会丢）。
        if entry.level == .error {
            flushTextLogSync()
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
        let dayFormatter = DateFormatter()
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.timeZone = .current
        dayFormatter.dateFormat = "yyyyMMdd"
        let url = directory.appendingPathComponent(
            "Echo-\(dayFormatter.string(from: Date())).log")
        if !fileManager.fileExists(atPath: url.path) {
            try? Data().write(to: url, options: .atomic)
        }
        if let attributes = try? fileManager.attributesOfItem(atPath: url.path),
           let size = attributes[.size] as? Int, size > 5 * 1024 * 1024 {
            let archive = url.deletingPathExtension()
                .appendingPathExtension("\(UUID().uuidString).log")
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

    private nonisolated static func trimTextLogs(in directory: URL) {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let logs = files.filter { $0.pathExtension == "log" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard logs.count > 7 else { return }
        for url in logs.prefix(logs.count - 7) {
            try? fileManager.removeItem(at: url)
        }
    }

    private var fileURL: URL {
        let root = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoMusic", isDirectory: true)
        try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        return root.appendingPathComponent("diagnostic-logs.json")
    }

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
            try? data.write(to: url, options: .atomic)
        }
    }
}
