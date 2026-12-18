#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers
import UIKit

// Ported from Coda 0.1.7 `CustomSourcesSection.swift`
// (Wow-CaiCai/Coda, AGPL-3.0): the presentation object, the
// source-list section and the alert presenter keep Coda's
// structure and wording. Cyanic-only pieces ride on the same
// structure and are marked as such: clipboard import/export and
// the GitHub repository subscription section (Coda has
// neither), the legal footer, and the empty-state line.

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
                    message: "音源导入失败", detail: importError)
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

    // MARK: - Cyanic-only: clipboard and re-download

    func importFromClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            importError = "剪贴板里没有音源"
            return
        }
        guard !isImporting else {
            FeedbackCenter.shared.show("正在导入音源，请稍候", kind: .info)
            return
        }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            do {
                let count = try await CodaChainCustomSourceStore.shared.importData(text)
                FeedbackCenter.shared.show("已从剪贴板导入 \(count) 个音源", kind: .success)
            } catch {
                importError = error.localizedDescription
            }
        }
    }

    func exportToClipboard() {
        do {
            UIPasteboard.general.string = try CodaChainCustomSourceStore.shared.exportData()
            FeedbackCenter.shared.show(
                "已复制 \(CodaChainCustomSourceStore.shared.sources.count) 个音源到剪贴板", kind: .success)
        } catch {
            importError = error.localizedDescription
        }
    }

    func redownload(_ source: CodaChainCustomSource) {
        run {
            try await CodaChainCustomSourceStore.shared.redownload(source)
            return source
        }
    }

    func updateFromSubscription(_ source: CodaChainCustomSource) {
        guard !isImporting else {
            FeedbackCenter.shared.show("正在导入音源，请稍候", kind: .info)
            return
        }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            do {
                try await LXGitHubSubscriptionStore.shared.updateSingleSource(sourceID: source.id)
                FeedbackCenter.shared.show("已更新「\(source.name)」", kind: .success)
            } catch {
                importError = error.localizedDescription
            }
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
    @State private var subscriptions = LXGitHubSubscriptionStore.shared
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
            // Cyanic-only: clipboard transfer (Coda has no such path).
            Button {
                presentation.exportToClipboard()
            } label: {
                actionLabel("导出到剪贴板", systemImage: "square.and.arrow.up")
            }
            .disabled(store.sources.isEmpty)
            Button {
                presentation.importFromClipboard()
            } label: {
                actionLabel("从剪贴板导入", systemImage: "square.and.arrow.down")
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

    /// The script's own update notice, or a subscription's
    /// pending update when the script announced none.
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
        } else if let pending = subscriptions.pendingUpdates[source.id] {
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                Text("\(source.name) \(Self.versionText(pending.newVersion) ?? "新版本") 已发布，请到下载页重新下载并导入。")
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.orange)
                    .lineLimit(3)
                Button("查看更新") { presentation.updateFromSubscription(source) }
                    .font(AppFont.font(.caption))
                    .buttonStyle(.borderless)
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

    var body: some View {
        // The timeline is paused unless the dot is breathing.
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !isPulsing)) { context in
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
/// Settings). The source list is Coda's section; the GitHub
/// subscription section below it is Cyanic's own (Coda has no
/// repository subscriptions).
struct CodaChainCustomSourcesView: View {
    /// Sheet presentations keep the 完成 button; the pushed
    /// Settings page relies on the navigation back button.
    var showsDoneButton = true
    @Environment(\.dismiss) private var dismiss
    @StateObject private var presentation = CodaChainCustomSourcesPresentation()
    @StateObject private var fileImporter = CodaChainFilePicker()
    @State private var subscriptions = LXGitHubSubscriptionStore.shared

    @State private var showsAddRepositoryPrompt = false
    @State private var repositoryText = ""
    @State private var subscriptionToDelete: LXGitHubSubscriptionStore.Subscription?

    var body: some View {
        List {
            CodaChainCustomSourcesSection(presentation: presentation)
            gitHubSection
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
        .alert("添加 GitHub 仓库", isPresented: $showsAddRepositoryPrompt) {
            TextField("owner/repo", text: $repositoryText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("添加") { addRepository(repositoryText) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("输入 owner/repo，或粘贴 GitHub 仓库链接")
        }
        .alert("删除订阅？", isPresented: Binding(
            get: { subscriptionToDelete != nil },
            set: { if !$0 { subscriptionToDelete = nil } }
        ), presenting: subscriptionToDelete) { subscription in
            Button("删除", role: .destructive) {
                subscriptions.removeSubscription(subscription.id)
                FeedbackCenter.shared.show("已删除订阅 \(subscription.displayName)", kind: .success)
            }
            Button("取消", role: .cancel) {}
        } message: { subscription in
            Text("将停止订阅 \(subscription.displayName)，已导入的音源不会被删除。")
        }
        .task { await subscriptions.checkPendingUpdates() }
    }

    // MARK: - GitHub 音源仓库订阅 (Cyanic-only)

    private var gitHubSection: some View {
        Section {
            ForEach(subscriptions.subscriptions) { subscription in
                HStack {
                    VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                        Text(subscription.displayName)
                        if let summary = subscription.lastResultSummary {
                            Text(summary)
                                .font(AppFont.font(.caption))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: Theme.Spacing.md)
                    Toggle("", isOn: Binding(
                        get: { subscription.isEnabled },
                        set: { subscriptions.setEnabled(subscription.id, enabled: $0) }
                    ))
                    .settingFeedback(of: subscription.isEnabled, name: "订阅「\(subscription.displayName)」")
                    .labelsHidden()
                    .tint(Theme.accent)
                    .accessibilityLabel("订阅 \(subscription.displayName)")
                }
                .contextMenu {
                    Button(role: .destructive) {
                        subscriptionToDelete = subscription
                    } label: {
                        Label("删除订阅", systemImage: "trash")
                    }
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        subscriptionToDelete = subscription
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            }

            HStack {
                VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    Text("定时自动更新音源")
                    Text(subscriptions.autoUpdateEnabled
                         ? "已开启：每 24 小时自动检查并应用更新（App 回到前台与后台唤醒时均可触发）"
                         : "已关闭（仅手动更新）：不自动联网检查，仅点「立即更新音源」时同步")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Theme.Spacing.md)
                Toggle("", isOn: $subscriptions.autoUpdateEnabled)
                    .settingFeedback(of: subscriptions.autoUpdateEnabled, name: "定时自动更新音源")
                    .labelsHidden()
                    .tint(Theme.accent)
                    .accessibilityLabel("定时自动更新音源")
            }

            Button {
                repositoryText = ""
                showsAddRepositoryPrompt = true
            } label: {
                Label("添加 GitHub 仓库", systemImage: "plus.circle")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .foregroundStyle(Theme.accent)
            }
            Button {
                syncSubscriptions()
            } label: {
                HStack {
                    Label(subscriptions.isSyncing ? "正在更新音源…" : "立即更新音源",
                          systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    if subscriptions.isSyncing {
                        ProgressView()
                    }
                }
                .contentShape(Rectangle())
            }
            .foregroundStyle(Theme.accent)
            .disabled(subscriptions.isSyncing)
            if let status = subscriptions.syncStatusText {
                Text(status)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("GitHub 音源仓库订阅")
        } footer: {
            Text(subscriptions.autoUpdateEnabled
                 ? "当前为自动模式：App 启动或回到前台时，若距上次检查超过 24 小时会自动同步一次，系统也可能在后台唤醒 App 检查（约每天一次）。新脚本会自动应用并写入运行日志。"
                 : "当前为手动模式，不会定时后台检查以节省电量与流量；点击「立即更新音源」即可实时同步仓库最新脚本。")
        }
    }

    private func addRepository(_ input: String) {
        if let error = subscriptions.addSubscription(fromInput: input) {
            presentation.importError = error
        } else {
            FeedbackCenter.shared.show("已添加订阅，点「立即更新音源」同步脚本", kind: .success)
        }
    }

    private func syncSubscriptions() {
        guard subscriptions.subscriptions.contains(where: \.isEnabled) else {
            FeedbackCenter.shared.show("没有已启用的订阅仓库", kind: .failure)
            return
        }
        Task { @MainActor in
            let summary = await subscriptions.syncNow()
            if summary.failures.isEmpty {
                FeedbackCenter.shared.show(summary.toastText, kind: .info)
            } else {
                presentation.importError = summary.toastText + "\n" + summary.failures.joined(separator: "\n")
            }
        }
    }
}
#endif
