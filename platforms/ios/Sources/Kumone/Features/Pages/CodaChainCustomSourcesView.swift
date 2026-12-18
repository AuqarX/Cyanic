#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

// Ported from Coda 0.1.7 `CustomSourcesSection.swift`
// (Wow-CaiCai/Coda, AGPL-3.0): the presentation object, the
// source-list section and the alert presenter keep Coda's
// structure and wording.

/// Pickers and alerts for the custom-source page, hosted on the
/// page itself (iOS dismisses presentations hosted on a Section
/// when the List re-renders).
@MainActor
final class CodaChainCustomSourcesPresentation: ObservableObject {
    @Published var showsLinkPrompt = false
    @Published var link = ""
    @Published var isImporting = false
    @Published var importError: String? {
        didSet {
            if let importError {
                DiagnosticLogStore.shared.append(
                    level: .error, category: "LX 音源",
                    message: "音源导入失败", detail: importError, runCategory: .source)
            }
        }
    }
    @Published var pendingDeletion: CodaChainCustomSource?
    /// Every file stays pickable (`.item`): scripts arrive with any extension
    /// or type the providing app gave them, and the store checks the content.
    static let scriptContentTypes: [UTType] = [.item, .data, .javaScript, .plainText]

    func importFiles(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls) where urls.count == 1:
            importFile(urls[0])
        case .success(let urls):
            importFiles(urls)
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError { importError = error.localizedDescription }
        }
    }

    private func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard !isImporting else {
            FeedbackCenter.shared.show("正在导入音源，请稍候", kind: .info)
            return
        }
        let files: [(data: Data?, url: URL)] = urls.map { url in
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            return (try? Data(contentsOf: url), url)
        }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            var imported = 0
            var failures: [String] = []
            for file in files {
                do {
                    guard let data = file.data else { throw CocoaError(.fileReadUnknown) }
                    let sources = try await CodaChainCustomSourceStore.shared.importFileData(
                        data, fileName: file.url.lastPathComponent)
                    imported += sources.count
                } catch {
                    failures.append("\(file.url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            if failures.isEmpty {
                FeedbackCenter.shared.show("已导入 \(imported) 个音源", kind: .success)
            } else {
                importError = "已导入 \(imported) 个音源，\(failures.count) 个失败：\n"
                    + failures.joined(separator: "\n")
            }
        }
    }

    func importFile(_ url: URL) {
        guard !isImporting else {
            FeedbackCenter.shared.show("正在导入音源，请稍候", kind: .info)
            return
        }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            run { try await CodaChainCustomSourceStore.shared.importScript(data, fileName: url.lastPathComponent) }
        } catch {
            importError = error.localizedDescription
        }
    }

    func importLink(_ address: String) {
        run { try await CodaChainCustomSourceStore.shared.importOnline(address) }
    }

    // MARK: - Re-download

    func redownload(_ source: CodaChainCustomSource) {
        run {
            try await CodaChainCustomSourceStore.shared.redownload(source)
            return source
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> CodaChainCustomSource) {
        guard !isImporting else {
            FeedbackCenter.shared.show("正在导入音源，请稍候", kind: .info)
            return
        }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            do {
                let source = try await operation()
                if case .failed(let message) = CodaChainCustomSourceStore.shared.statuses[source.id] {
                    importError = "已导入「\(source.name)」，但加载失败：\(message)"
                } else {
                    FeedbackCenter.shared.show("已导入「\(source.name)」", kind: .success)
                }
            } catch {
                importError = error.localizedDescription
            }
        }
    }
}

/// 自定义源管理：scripts the user imports in the LX Music
/// custom-source format. Cyanic ships none. Enabled scripts
/// are listed first, disabled ones after them; the order is
/// kept automatically and cannot be changed by hand.
struct CodaChainCustomSourcesSection: View {
    @ObservedObject private var store = CodaChainCustomSourceStore.shared
    @ObservedObject var presentation: CodaChainCustomSourcesPresentation
    @EnvironmentObject private var fileImporter: CodaChainFilePicker
    @Environment(\.openURL) private var openURL

    var body: some View {
        Section {
            if store.sources.isEmpty {
                Text("还没有音源，从下方导入脚本。")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
            }
            ForEach(store.sources) { source in
                row(source)
            }
            .onDelete { offsets in
                offsets.map { store.sources[$0] }.forEach { store.remove($0.id) }
            }

            if store.hasEnabledSources {
                Button { store.measureLatencies() } label: {
                    actionLabel(store.isMeasuringLatency ? "正在检测延迟…" : "检测延迟", systemImage: "speedometer")
                }
                .disabled(store.isMeasuringLatency)
            }
            Button {
                fileImporter.present(CodaChainCustomSourcesPresentation.scriptContentTypes, asCopy: true,
                                     allowsMultipleSelection: true) { [presentation] in
                    presentation.importFiles($0)
                }
            } label: {
                actionLabel("本地导入", systemImage: "doc.badge.plus")
            }
            Button {
                presentation.link = ""
                presentation.showsLinkPrompt = true
            } label: {
                actionLabel("在线导入", systemImage: "link.badge.plus")
            }
            if presentation.isImporting { ProgressView("正在导入音源…") }
        } header: {
            Text("自定义源管理")
        }
        .disabled(presentation.isImporting)
        .task { await store.loadEnabled() }
    }

    private func actionLabel(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .foregroundStyle(Theme.accent)
    }

    @ViewBuilder
    private func row(_ source: CodaChainCustomSource) -> some View {
        HStack(spacing: Theme.Spacing.lg) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Toggle(isOn: Binding(get: { source.isEnabled }, set: { enabled in
                    withAnimation { store.setEnabled(source.id, enabled) }
                })) {
                    VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                        HStack(spacing: Theme.Spacing.sm) {
                            availabilityDot(source)
                            Text(source.name)
                            latency(source)
                        }
                        if let detail = Self.detail(source) {
                            Text(detail)
                                .font(AppFont.font(.caption))
                                .foregroundStyle(.secondary)
                        }
                        status(source)
                    }
                }
                .settingFeedback(of: source.isEnabled, name: "音源「\(source.name)」")
                .accessibilityLabel("启用音源 \(source.name)")
                updateNotice(source)
            }
        }
        .contextMenu {
            Button {
                Task { await store.reload(source.id) }
            } label: {
                Label("重新加载", systemImage: "arrow.clockwise")
            }
            if source.isEnabled {
                Button {
                    store.measureLatency(source.id)
                } label: {
                    Label("检测延迟", systemImage: "speedometer")
                }
            }
            if source.sourceURL != nil {
                Button {
                    presentation.redownload(source)
                } label: {
                    Label("重新下载", systemImage: "arrow.down.circle")
                }
            }
            Divider()
            Button(role: .destructive) {
                presentation.pendingDeletion = source
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    /// The script's own update notice (Coda's update alert).
    @ViewBuilder
    private func updateNotice(_ source: CodaChainCustomSource) -> some View {
        if let notice = store.updateNotices[source.id] {
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                Text(notice.log)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.orange)
                    .lineLimit(3)
                if let url = notice.url {
                    Button("查看更新") { openURL(url) }
                        .font(AppFont.font(.caption))
                        .buttonStyle(.borderless)
                } else if source.sourceURL != nil {
                    Button("查看更新") { presentation.redownload(source) }
                        .font(AppFont.font(.caption))
                        .buttonStyle(.borderless)
                }
            }
        }
    }

    /// Green when the script loaded and declared platforms, red when it failed,
    /// gray (breathing while loading) when it is off or not loaded yet.
    private func availabilityDot(_ source: CodaChainCustomSource) -> some View {
        let status = store.statuses[source.id] ?? .idle
        let (color, label): (Color, String) = {
            guard source.isEnabled else { return (.gray, "已停用") }
            switch status {
            case .ready: return (.green, "可用")
            case .failed: return (.red, "不可用")
            case .loading: return (.gray, "加载中…")
            case .idle: return (.gray, "未加载")
            }
        }()
        return CodaChainStatusDot(color: color, isChecking: source.isEnabled && status == .loading,
                                  accessibilityLabel: "音源状态：\(label)")
    }

    /// "320 ms" beside the name, colored by how long a song would take to start.
    @ViewBuilder
    private func latency(_ source: CodaChainCustomSource) -> some View {
        switch store.latencies[source.id] {
        case .measuring:
            ProgressView()
                .controlSize(.mini)
                .accessibilityLabel("正在检测延迟…")
        case .measured(let milliseconds):
            Text(verbatim: "\(milliseconds) ms")
                .font(AppFont.font(.caption).monospacedDigit())
                .foregroundStyle(Self.latencyColor(milliseconds))
                .fixedSize()
                .accessibilityLabel("延迟 \(milliseconds) 毫秒")
        case .failed:
            Text("检测失败")
                .font(AppFont.font(.caption))
                .foregroundStyle(.red)
                .fixedSize()
        case nil:
            EmptyView()
        }
    }

    static func latencyColor(_ milliseconds: Int) -> Color {
        switch milliseconds {
        case ..<1000: return .green
        case ..<3000: return .orange
        default: return .red
        }
    }

    /// Why the latency check failed; shown only when the script itself loaded.
    private func latencyFailure(_ source: CodaChainCustomSource) -> String? {
        if case .failed(let message) = store.latencies[source.id] { return message }
        return nil
    }

    @ViewBuilder
    private func status(_ source: CodaChainCustomSource) -> some View {
        switch store.statuses[source.id] ?? .idle {
        case .loading:
            Text("正在加载…")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
        case .failed(let message):
            Text(message)
                .font(AppFont.font(.caption))
                .foregroundStyle(.red)
                .lineLimit(3)
        case .idle, .ready:
            if let summary = Self.capabilitySummary(source.capabilities) {
                Text(summary)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
            }
            if let message = latencyFailure(source) {
                Text(message)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }
        }
    }

    /// "v1.2 · 作者"; versions already spelled with a leading v keep it once.
    static func detail(_ source: CodaChainCustomSource) -> String? {
        let parts = [versionText(source.version), source.author.isEmpty ? nil : source.author]
            .compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func versionText(_ version: String) -> String? {
        let trimmed = version.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return (trimmed.first == "v" || trimmed.first == "V") ? trimmed : "v\(trimmed)"
    }

    /// "网易云、QQ 音乐 · 最高 无损": the best tier by the name the source list uses.
    /// Only the searchable platforms are named — the ones playback can ask.
    static func capabilitySummary(_ capabilities: [String: [String]]?) -> String? {
        guard let capabilities, !capabilities.isEmpty else { return nil }
        let names = LXQualityToken.searchablePlatforms
            .filter { capabilities[$0] != nil }
            .map { CustomSourcePin.platformName($0) }
        guard !names.isEmpty else { return nil }
        let listed = capabilities.values.map(LXQualityToken.effective)
        let best = LXQualityToken.all.reversed().first { entry in
            listed.contains { $0.contains(entry.token) }
        }
        return names.joined(separator: "、")
            + (best.map { " · 最高 \(CustomSourcePin.tokenTitle($0.token))" } ?? "")
    }
}

/// The availability dot (Coda `StatusDot`): breathes while a
/// check is running, unless Reduce Motion is on.
private struct CodaChainStatusDot: View {
    let color: Color
    var isChecking = false
    let accessibilityLabel: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        // The timeline is paused unless the dot is
        // breathing. Heat fix H08: 10 fps is plenty
        // for an 8 pt opacity pulse (1.5 s period),
        // and the pulse now also stops off-active —
        // checks can run with the page backgrounded.
        TimelineView(.animation(minimumInterval: 1.0 / 10, paused: !isPulsing || scenePhase != .active)) { context in
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
                .opacity(opacity(at: context.date))
        }
        .frame(width: 8, height: 8)
        .animation(.easeInOut(duration: 0.25), value: color)
        .animation(.easeInOut(duration: 0.25), value: isChecking)
        .accessibilityElement()
        .accessibilityLabel(Text(verbatim: accessibilityLabel))
    }

    private var isPulsing: Bool { isChecking && !reduceMotion }

    private func opacity(at date: Date) -> Double {
        guard isChecking else { return 1 }
        guard isPulsing else { return 0.5 }
        let phase = (sin(date.timeIntervalSinceReferenceDate * .pi / 0.75) + 1) / 2
        return 0.25 + 0.55 * phase
    }
}

struct CodaChainCustomSourcesPresenter: ViewModifier {
    @ObservedObject var presentation: CodaChainCustomSourcesPresentation

    func body(content: Content) -> some View {
        content
            .alert("在线导入", isPresented: $presentation.showsLinkPrompt) {
                TextField("https://", text: $presentation.link)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("导入") { presentation.importLink(presentation.link) }
                Button("取消", role: .cancel) {}
            } message: {
                Text("输入音源脚本的下载地址，GitHub 链接会自动走国内可达的通道")
            }
            .alert("导入失败", isPresented: Binding(get: { presentation.importError != nil },
                                                set: { if !$0 { presentation.importError = nil } })) {
                Button("好", role: .cancel) { presentation.importError = nil }
            } message: {
                Text(presentation.importError ?? "")
            }
            .alert("删除音源？", isPresented: Binding(get: { presentation.pendingDeletion != nil },
                                                 set: { if !$0 { presentation.pendingDeletion = nil } }),
                   presenting: presentation.pendingDeletion) { source in
                Button("删除", role: .destructive) { CodaChainCustomSourceStore.shared.remove(source.id) }
                Button("取消", role: .cancel) {}
            } message: { source in
                Text("将删除「\(source.name)」，之后需要重新导入才能使用。")
            }
    }
}

/// 设置 → 自定义源管理 (Coda's page, reached directly from
/// Settings): the source list is Coda's section.
struct CodaChainCustomSourcesView: View {
    /// Sheet presentations keep the 完成 button; the pushed
    /// Settings page relies on the navigation back button.
    var showsDoneButton = true
    @Environment(\.dismiss) private var dismiss
    @StateObject private var presentation = CodaChainCustomSourcesPresentation()
    @StateObject private var fileImporter = CodaChainFilePicker()

    var body: some View {
        List {
            CodaChainCustomSourcesSection(presentation: presentation)
        }
        .listStyle(.insetGrouped)
        .navigationTitle("自定义源管理")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            if showsDoneButton {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .modifier(CodaChainCustomSourcesPresenter(presentation: presentation))
        .codaChainFilePickerHost(fileImporter)
    }
}
#endif
