#if os(iOS)
import Foundation
import MetricKit

/// Writes crash / hang / CPU-exception diagnostics delivered by MetricKit
/// into the app's diagnostic log so they show up in 诊断日志 and its export.
final class MetricKitDiagnostics: NSObject, MXMetricManagerSubscriber {
    static let shared = MetricKitDiagnostics()
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        MXMetricManager.shared.add(self)
    }

    /// MetricKit 同一诊断可能重复交付（build-163 日志中同一
    /// timeStampEnd 出现 ×3）；按交付窗口+计数去重，只记一次。
    private func isDuplicate(_ payload: MXDiagnosticPayload,
                             crashes: Int, hangs: Int, cpu: Int, disk: Int) -> Bool {
        let key = "\(payload.timeStampEnd.timeIntervalSince1970)-\(crashes)-\(hangs)-\(cpu)-\(disk)"
        let storeKey = "metrickit.seenDiagnosticKeys"
        var seen = UserDefaults.standard.stringArray(forKey: storeKey) ?? []
        if seen.contains(key) { return true }
        seen.append(key)
        if seen.count > 50 { seen.removeFirst(seen.count - 50) }
        UserDefaults.standard.set(seen, forKey: storeKey)
        return false
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            let crashes = payload.crashDiagnostics?.count ?? 0
            let hangs = payload.hangDiagnostics?.count ?? 0
            let cpu = payload.cpuExceptionDiagnostics?.count ?? 0
            let disk = payload.diskWriteExceptionDiagnostics?.count ?? 0
            guard crashes + hangs + cpu + disk > 0 else { continue }
            guard !isDuplicate(payload, crashes: crashes, hangs: hangs, cpu: cpu, disk: disk) else { continue }
            let summary = "崩溃 \(crashes) · 卡死 \(hangs) · CPU 异常 \(cpu) · 磁盘写入异常 \(disk)"
            let detail = String(data: payload.jsonRepresentation(), encoding: .utf8)
            let crashDetails = (payload.crashDiagnostics ?? []).map { crash in
                let metadata = String(data: crash.jsonRepresentation(), encoding: .utf8) ?? "JSON 编码失败"
                let stack = String(data: crash.callStackTree.jsonRepresentation(), encoding: .utf8) ?? "调用栈编码失败"
                return "诊断元数据与完整 JSON：\n\(metadata)\n调用栈（符号化需要对应版本 dSYM）：\n\(stack)"
            }
            Task { @MainActor in
                DiagnosticLogStore.shared.append(
                    level: crashes > 0 ? .error : .warning,
                    category: "MetricKit",
                    message: summary,
                    detail: detail, runCategory: .system)
                for (index, crashDetail) in crashDetails.enumerated() {
                    DiagnosticLogStore.shared.append(
                        level: .error, category: "MetricKit",
                        message: "系统确认崩溃 \(index + 1)/\(crashes)（延迟交付，不代表当前页面崩溃）",
                        detail: crashDetail, runCategory: .system)
                }
            }
        }
    }
}
#endif
