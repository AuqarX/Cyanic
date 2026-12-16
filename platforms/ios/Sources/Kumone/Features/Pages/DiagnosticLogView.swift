#if os(iOS)
import SwiftUI

/// 运行日志与性能诊断：DiagnosticLogStore 的条目列表，可导出
/// 当天日志文件（分享），也可清空全部记录。
struct DiagnosticLogView: View {
    @ObservedObject private var logStore = DiagnosticLogStore.shared
    @State private var showsClearConfirmation = false

    var body: some View {
        List {
            if logStore.entries.isEmpty {
                ContentUnavailableView(
                    "暂无日志",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("音源下载、同步与播放诊断会记录在这里。")
                )
            } else {
                ForEach(logStore.entries) { entry in
                    entryRow(entry)
                }
            }
        }
        .navigationTitle("运行日志与性能诊断")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: logStore.currentLogFileURL) {
                    Label("导出日志", systemImage: "square.and.arrow.up")
                }
                .disabled(logStore.entries.isEmpty)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .destructive) {
                    showsClearConfirmation = true
                } label: {
                    Label("清空日志", systemImage: "trash")
                }
                .disabled(logStore.entries.isEmpty)
            }
        }
        .confirmationDialog("清空全部运行日志？", isPresented: $showsClearConfirmation, titleVisibility: .visible) {
            Button("清空日志", role: .destructive) { logStore.clear() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("日志文件与列表记录都会被删除，此操作不可恢复。")
        }
    }

    private func entryRow(_ entry: DiagnosticLogStore.Entry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: iconName(for: entry.level))
                    .foregroundStyle(color(for: entry.level))
                    .font(.caption)
                Text(entry.message)
                    .font(AppFont.font(.subheadline, weight: .medium))
                Spacer(minLength: 8)
                Text(entry.date, format: .dateTime.month().day().hour().minute().second())
                    .font(AppFont.font(.caption2).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text(entry.category)
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
            if let detail = entry.detail {
                Text(detail)
                    .font(AppFont.font(.caption2))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    private func iconName(for level: DiagnosticLogStore.Level) -> String {
        switch level {
        case .info: return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private func color(for level: DiagnosticLogStore.Level) -> Color {
        switch level {
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        }
    }
}
#endif
