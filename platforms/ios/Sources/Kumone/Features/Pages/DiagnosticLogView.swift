#if os(iOS)
import SwiftUI
import UIKit

/// 运行日志与性能诊断：日志文件列表（点开看全文详情）
/// 与运行记录条目列表（点开看单条详情），可导出当天
/// 日志文件（分享），也可清空全部记录。
struct DiagnosticLogView: View {
    private var logStore = DiagnosticLogStore.shared
    @State private var showsClearConfirmation = false
    @State private var files: [DiagnosticLogStore.LogFile] = []

    var body: some View {
        List {
            Section("日志文件") {
                if files.isEmpty {
                    Text("暂无日志文件")
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(files) { file in
                        NavigationLink {
                            LogFileDetailView(file: file)
                        } label: {
                            fileRow(file)
                        }
                    }
                }
            }

            Section("运行记录") {
                if logStore.entries.isEmpty {
                    ContentUnavailableView(
                        "暂无日志",
                        systemImage: "doc.text.magnifyingglass",
                        description: Text("音源下载、同步与播放诊断会记录在这里。")
                    )
                } else {
                    ForEach(logStore.entries) { entry in
                        NavigationLink {
                            LogEntryDetailView(entry: entry)
                        } label: {
                            entryRow(entry)
                        }
                    }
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
                .disabled(logStore.entries.isEmpty && files.isEmpty)
            }
        }
        .confirmationDialog("清空全部运行日志？", isPresented: $showsClearConfirmation, titleVisibility: .visible) {
            Button("清空日志", role: .destructive) {
                logStore.clear()
                files = logStore.logFiles()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("日志文件与列表记录都会被删除，此操作不可恢复。")
        }
        .onAppear {
            files = logStore.logFiles()
        }
    }

    private func fileRow(_ file: DiagnosticLogStore.LogFile) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Text(file.name)
                .font(AppFont.font(.subheadline, weight: .medium))
                .lineLimit(1)
            HStack(spacing: Theme.Spacing.md) {
                Text(StorageSpaceManager.formatBytes(file.byteCount))
                Text(file.modifiedAt, format: .dateTime.year().month().day().hour().minute().second())
            }
            .font(AppFont.font(.caption).monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, Theme.Spacing.micro)
    }

    private func entryRow(_ entry: DiagnosticLogStore.Entry) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(spacing: Theme.Spacing.sm) {
                Image(systemName: iconName(for: entry.level))
                    .foregroundStyle(color(for: entry.level))
                    .font(.caption)
                Text(entry.message)
                    .font(AppFont.font(.subheadline, weight: .medium))
                    .lineLimit(2)
                Spacer(minLength: Theme.Spacing.md)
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
                    .lineLimit(3)
            }
        }
        .padding(.vertical, Theme.Spacing.micro)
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

// MARK: - 日志文件详情

/// 日志文件全文查看：后台读文件、按行分段加载
/// （首屏 500 行，滚到底自动续载）、等宽字体可
/// 选择复制、页内查找关键字（命中行过滤+高亮，
/// 清除查找后滚回原位置）、系统分享导出。
struct LogFileDetailView: View {
    let file: DiagnosticLogStore.LogFile

    @State private var lines: [String] = []
    @State private var fullText = ""
    @State private var loadedCount = 0
    @State private var isLoading = true
    @State private var searchText = ""
    @State private var lastSeenLine = 0
    @State private var matchIndices: [Int] = []
    @State private var displayByteCount: Int64 = 0
    @State private var displayModifiedAt = Date.distantPast

    private let pageSize = 500

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Recomputed once per search change (and after load),
    /// not per render: a 5MB log has tens of thousands of
    /// lines. Filter and highlight share the same matching
    /// rule so every hit is highlighted.
    private func recomputeMatches() {
        let query = trimmedSearch
        guard !query.isEmpty else {
            matchIndices = []
            return
        }
        var indices: [Int] = []
        for (index, line) in lines.enumerated()
        where line.range(of: query, options: [.caseInsensitive]) != nil {
            indices.append(index)
        }
        matchIndices = indices
    }

    init(file: DiagnosticLogStore.LogFile) {
        self.file = file
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    header
                    if isLoading {
                        HStack(spacing: Theme.Spacing.md) {
                            ProgressView()
                            Text("正在读取日志…")
                                .font(AppFont.font(.subheadline))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, Theme.Spacing.wide)
                    } else if lines.isEmpty {
                        Text("日志文件为空")
                            .font(AppFont.font(.subheadline))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, Theme.Spacing.wide)
                    } else if trimmedSearch.isEmpty {
                        ForEach(0..<loadedCount, id: \.self) { index in
                            lineRow(index: index)
                                .id(index)
                                .onAppear {
                                    lastSeenLine = index
                                    if index >= loadedCount - 20 {
                                        loadMore()
                                    }
                                }
                        }
                        if loadedCount < lines.count {
                            Button("加载更多（已显示 \(loadedCount)/\(lines.count) 行）") {
                                loadMore()
                            }
                            .font(AppFont.font(.subheadline))
                            .padding(.vertical, Theme.Spacing.xl)
                        }
                    } else {
                        Text("找到 \(matchIndices.count) 处")
                            .font(AppFont.font(.caption))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, Theme.Spacing.sm)
                        ForEach(matchIndices, id: \.self) { index in
                            lineRow(index: index, highlight: trimmedSearch)
                                .id(index)
                        }
                    }
                }
                .padding(.horizontal, Theme.Spacing.xl)
                .padding(.vertical, Theme.Spacing.md)
                .textSelection(.enabled)
            }
            .onChange(of: trimmedSearch) { _, newValue in
                recomputeMatches()
                if newValue.isEmpty && !lines.isEmpty {
                    // Defer one frame: the target row may not
                    // be inserted yet while the view switches
                    // back from the search branch.
                    let target = min(lastSeenLine, max(lines.count - 1, 0))
                    DispatchQueue.main.async {
                        proxy.scrollTo(target, anchor: .top)
                    }
                }
            }
        }
        .navigationTitle(file.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "查找关键字")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    UIPasteboard.general.string = fullText
                    FeedbackCenter.shared.show("日志已复制", kind: .success)
                } label: {
                    Label("复制全文", systemImage: "doc.on.doc")
                }
                .disabled(fullText.isEmpty)
            }
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: file.url) {
                    Label("分享日志", systemImage: "square.and.arrow.up")
                }
            }
        }
        .task {
            await load()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Text(file.name)
                .font(AppFont.font(.headline))
                .lineLimit(2)
            HStack(spacing: Theme.Spacing.lg) {
                Text(StorageSpaceManager.formatBytes(displayByteCount))
                Text(displayModifiedAt, format: .dateTime.year().month().day().hour().minute().second())
                if !lines.isEmpty {
                    Text("\(lines.count) 行")
                }
            }
            .font(AppFont.font(.caption).monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(.bottom, Theme.Spacing.md)
    }

    private func lineRow(index: Int, highlight: String? = nil) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.md) {
            Text("\(index + 1)")
                .font(AppFont.font(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 44, alignment: .trailing)
            Text(attributedLine(lines[index], highlight: highlight))
                .font(AppFont.font(size: 11, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func attributedLine(_ line: String, highlight: String?) -> AttributedString {
        var result = AttributedString(line.isEmpty ? " " : line)
        guard let highlight, !highlight.isEmpty else { return result }
        var searchStart = line.startIndex
        while let range = line.range(of: highlight, options: [.caseInsensitive], range: searchStart..<line.endIndex) {
            if let attributedRange = Range<AttributedString.Index>(range, in: result) {
                result[attributedRange].backgroundColor = Color.yellow.opacity(0.55)
            }
            searchStart = range.upperBound
            if searchStart >= line.endIndex { break }
        }
        return result
    }

    private func loadMore() {
        loadedCount = min(lines.count, loadedCount + pageSize)
    }

    private func load() async {
        let url = file.url
        let loaded = await Task.detached(priority: .userInitiated) { () -> (text: String, lines: [String], bytes: Int64, modified: Date) in
            let values = try? url.resourceValues(
                forKeys: [.fileSizeKey, .contentModificationDateKey])
            let bytes = Int64(values?.fileSize ?? 0)
            let modified = values?.contentModificationDate ?? .distantPast
            guard let data = try? Data(contentsOf: url) else { return ("", [], bytes, modified) }
            let text = String(decoding: data, as: UTF8.self)
            guard !text.isEmpty else { return (text, [], bytes, modified) }
            var parts = text.components(separatedBy: "\n")
            // A trailing newline ends the last line; it does
            // not start a new empty one.
            if text.hasSuffix("\n") { parts.removeLast() }
            return (text, parts, bytes, modified)
        }.value
        fullText = loaded.text
        lines = loaded.lines
        displayByteCount = loaded.bytes
        displayModifiedAt = loaded.modified
        loadedCount = min(pageSize, loaded.lines.count)
        isLoading = false
        recomputeMatches()
    }
}

// MARK: - 单条记录详情

/// 单条运行记录详情：完整文本（时间/级别/分类/
/// 消息/明细）等宽可选择复制，可分享文本。
struct LogEntryDetailView: View {
    let entry: DiagnosticLogStore.Entry

    /// Static formatter (heat fix H42).
    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    private var fullText: String {
        var text = "[\(Self.timestampFormatter.string(from: entry.date))] [\(entry.level.rawValue.uppercased())] [\(entry.category)] \(entry.message)"
        if let detail = entry.detail {
            text += "\n" + detail
        }
        return text
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                Text(entry.message)
                    .font(AppFont.font(.headline))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Theme.Spacing.lg) {
                    Text(entry.level.displayName)
                    Text(entry.category)
                    Text(entry.date, format: .dateTime.year().month().day().hour().minute().second())
                }
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
                Divider()
                Text(fullText)
                    .font(AppFont.font(size: 12, design: .monospaced))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Spacing.page)
        }
        .navigationTitle("日志详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    UIPasteboard.general.string = fullText
                    FeedbackCenter.shared.show("日志已复制", kind: .success)
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: fullText) {
                    Label("分享", systemImage: "square.and.arrow.up")
                }
            }
        }
    }
}
#endif
