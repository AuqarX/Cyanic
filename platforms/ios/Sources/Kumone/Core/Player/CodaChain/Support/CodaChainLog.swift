// CodaChain log adapter for Cyanic.
//
// The Coda streaming chain logs through `CodaChainStreamingLogger`
// (OSLog) and, in the deck, through Coda's `zzTrace` debug trace.
// Cyanic's user-visible journal is `DiagnosticLogStore`; this adapter
// forwards the chain's error-level lines and deck traces into it so a
// playback failure can be read back from Settings › 诊断日志, while
// debug chatter stays in OSLog only (the journal keeps 500 entries).
//
// `DiagnosticLogStore` is @MainActor-isolated; every entry point here
// is nonisolated and hops to the main actor, so network/render queues
// can log without blocking or racing the store.

import Foundation

enum CodaChainLog {
    /// Category for engine/deck lines in the diagnostic journal.
    static let engineCategory = "播放引擎"
    /// Category for stream/network lines.
    static let networkCategory = "播放网络"

    /// trace 限频（fix173 能耗）：同一消息前缀 1 秒内
    /// 只入账一条。deck.play 风暴（16:25 每秒约 90
    /// 条）已由 deck.play 早返回从源头消除，此处为
    /// 其余 trace 调用点的兜底：每条 trace 都 spawn
    /// MainActor Task 并走日志模板归一化/合并/发布，
    /// 高频重复 trace 只烧 CPU 不增加信息。error/
    /// warning/info 不限频（失败取证优先）。
    private final class TraceThrottle: @unchecked Sendable {
        private let lock = NSLock()
        private var lastByPrefix: [String: Date] = [:]

        func shouldEmit(_ message: String) -> Bool {
            let prefix = String(message.prefix(while: { !$0.isWhitespace }))
            let now = Date()
            lock.lock()
            defer { lock.unlock() }
            if let last = lastByPrefix[prefix], now.timeIntervalSince(last) < 1 {
                return false
            }
            if lastByPrefix.count > 64 { lastByPrefix.removeAll() }
            lastByPrefix[prefix] = now
            return true
        }
    }

    private static let traceThrottle = TraceThrottle()

    /// Deck trace line (Coda's `zzTrace` replacement). Info level:
    /// these are state breadcrumbs, not failures — journaled as
    /// 播放/调试 so they stay out of the default 重要 view.
    nonisolated static func trace(_ message: String) {
        guard traceThrottle.shouldEmit(message) else { return }
        append(level: .info, category: engineCategory, message: message, detail: nil,
               runCategory: .playback, importance: .debug)
    }

    /// Error-level streaming line, forwarded from
    /// `CodaChainStreamingLogger` so parser/converter/network failures
    /// reach the journal, not just OSLog.
    nonisolated static func error(category: String, message: String, detail: String? = nil,
                                  runCategory: DiagnosticLogCategory? = nil) {
        append(level: .error, category: category, message: message, detail: detail,
               runCategory: runCategory ?? inferredRunCategory(for: category), importance: nil)
    }

    /// Warning-level line (retries, fallbacks, route rebuilds).
    nonisolated static func warning(category: String, message: String, detail: String? = nil,
                                    runCategory: DiagnosticLogCategory? = nil) {
        append(level: .warning, category: category, message: message, detail: detail,
               runCategory: runCategory ?? inferredRunCategory(for: category), importance: nil)
    }

    /// Info-level line (loads, whole-file fallback, cache commits).
    nonisolated static func info(category: String, message: String, detail: String? = nil,
                                 runCategory: DiagnosticLogCategory? = nil) {
        append(level: .info, category: category, message: message, detail: detail,
               runCategory: runCategory ?? inferredRunCategory(for: category), importance: nil)
    }

    /// Journal run-category for the two chain text categories;
    /// anything else falls back to the legacy-text inference.
    private nonisolated static func inferredRunCategory(for category: String) -> DiagnosticLogCategory {
        switch category {
        case engineCategory: return .playback
        case networkCategory: return .network
        default: return DiagnosticLogCategory.inferred(fromLegacyCategory: category, message: "")
        }
    }

    private nonisolated static func append(level: DiagnosticLogStore.Level,
                                           category: String,
                                           message: String,
                                           detail: String?,
                                           runCategory: DiagnosticLogCategory,
                                           importance: DiagnosticLogImportance?) {
        Task { @MainActor in
            DiagnosticLogStore.shared.append(level: level, category: category,
                                             message: message, detail: detail,
                                             runCategory: runCategory, importance: importance)
        }
    }
}
