#if os(iOS)
import Foundation

/// 崩溃现场记录。
///
/// MetricKit 给出的崩溃帧只有同一二进制内的偏移地址，没有 dSYM 无法符号化，
/// 所以这里改成「面包屑 + 未捕获异常」：关键路径调用 `mark(_:)` 同步追加到
/// `Documents/EchoLogs/Cyanic-crash.log`，下一次启动时导入诊断日志，就能看到崩溃前
/// 最后执行到哪一步。
public enum CrashCatcher {
    /// 上次运行是否在启动后 25 秒内、未写存活确认就
    /// 结束（冷启动闪退/jetsam 嫌疑）。下一次启动据此
    /// 进入降载档：非必需启动任务整体延后，避免死亡
    /// 循环。手动划掉同样触发，只延后不禁用功能。
    static var previousRunEndedEarly = false
    private static var installed = false
    private static var logURL: URL?

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    /// 安装未捕获异常处理器，并导入上一次运行留下的崩溃记录。
    public static func install() {
        guard !installed else { return }
        installed = true

        let manager = FileManager.default
        guard let documents = manager.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let directory = documents.appendingPathComponent("EchoLogs", isDirectory: true)
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("Cyanic-crash.log")
        logURL = url
        importPreviousRun(at: url)
        // 旧版 crash.log 若有遗留一并导入，不丢崩溃现场。
        importPreviousRun(at: directory.appendingPathComponent("crash.log"))

        NSSetUncaughtExceptionHandler { exception in
            CrashCatcher.record(exception)
        }
        mark("应用启动")
    }

    /// 记录一条面包屑。只在主线程调用；同步写文件，崩溃后仍能保留。
    static func mark(_ text: String) {
        guard Thread.isMainThread, logURL != nil else { return }
        append("\(formatter.string(from: Date())) \(text)\n")
    }

    private static func record(_ exception: NSException) {
        let frames = exception.callStackSymbols.joined(separator: "\n")
        let text = """
        \(formatter.string(from: Date())) 未捕获异常 \(exception.name.rawValue)
        原因：\(exception.reason ?? "-")
        调用栈：
        \(frames)

        """
        append(text)
    }

    private static func append(_ text: String) {
        guard let url = logURL, let data = text.data(using: .utf8) else { return }
        guard let handle = try? FileHandle(forWritingTo: url) else {
            try? data.write(to: url, options: .atomic)
            return
        }
        defer { try? handle.close() }
        let end = (try? handle.seekToEnd()) ?? 0
        if end > 65_536 {
            try? handle.truncate(atOffset: 0)
        }
        try? handle.write(contentsOf: data)
    }

    private static func importPreviousRun(at url: URL) {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else { return }
        let lastLine = text.split(separator: "\n").last.map(String.init) ?? ""
        // 启动早期死亡判定：首末面包屑间隔 <25 秒且
        // 无存活确认（存活 30 秒或正常转后台时写入）。
        if !text.contains("存活确认") {
            let stamps = text.split(separator: "\n").compactMap { line -> Date? in
                formatter.date(from: String(line.prefix(23)))
            }
            if let first = stamps.first, let last = stamps.last,
               last.timeIntervalSince(first) < 25 {
                previousRunEndedEarly = true
            }
        }
        try? FileManager.default.removeItem(at: url)
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: text.contains("未捕获异常 ") ? .error : .info,
                category: "运行现场",
                message: text.contains("未捕获异常 ")
                    ? "上次运行记录了未捕获异常：\(lastLine)"
                    : "上次运行末尾记录（无法据此确认崩溃）：\(lastLine)",
                detail: text, runCategory: .system)
        }
    }
}
#endif
