#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

/// 设置 → 音乐插件源 → 自定义音源. Imported LX scripts are tried
/// top to bottom in list order; the page manages the list, GitHub
/// repository subscriptions, power-saving and diagnostics, and the
/// equalizer entry, mirroring the Coda custom-source page.
struct LXSourceManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @StateObject private var lxStore = LXSourceStore.shared
    @StateObject private var lxAPI = LXUserAPIService.shared
    @StateObject private var subscriptions = LXGitHubSubscriptionStore.shared
    @StateObject private var performance = LXSourcePerformanceStore.shared
    @StateObject private var settings = SettingsManager.shared
    @StateObject private var equalizer = MoumusicEqualizer.shared
    @StateObject private var logStore = DiagnosticLogStore.shared

    @State private var editMode: EditMode = .inactive
    @State private var isSourceListExpanded = true
    @State private var isImportingFile = false
    @State private var showsLinkPrompt = false
    @State private var linkText = ""
    @State private var showsAddRepositoryPrompt = false
    @State private var repositoryText = ""
    @State private var isImporting = false
    @State private var lxError: String?
    @State private var sourceToDelete: LXSourceStore.Source?
    @State private var subscriptionToDelete: LXGitHubSubscriptionStore.Subscription?
    @State private var latencyFailureDetail: String?
    @State private var showsEqualizer = false

    @State private var capabilitiesBySource: [String: [String: [String]]] = [:]
    @State private var loadFailures: [String: String] = [:]
    @State private var latencies: [String: LatencyState] = [:]
    @State private var isMeasuringAll = false

    private enum LatencyState: Equatable {
        case measuring
        case measured(Int)
        case failed(String)
    }

    private var isReordering: Bool { editMode.isEditing }

    var body: some View {
        List {
            sourceListSection
            gitHubSection
            performanceSection
            equalizerSection
        }
        .listStyle(.insetGrouped)
        .environment(\.editMode, $editMode)
        .navigationTitle("自定义音源")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("完成") { dismiss() }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if lxStore.sources.count > 1 || isReordering {
                    Button(isReordering ? "完成" : "排序") {
                        withAnimation { editMode = isReordering ? .inactive : .active }
                    }
                }
            }
        }
        .task {
            await loadAllCapabilities()
            await subscriptions.checkPendingUpdates()
        }
        .onChange(of: lxStore.sources.count) { _, count in
            if count < 2 { editMode = .inactive }
        }
        .sheet(isPresented: $isImportingFile) {
            LXSourceDocumentPicker { urls in
                importFiles(urls)
            }
        }
        .sheet(isPresented: $showsEqualizer) {
            EqualizerView()
        }
        .alert("从链接导入", isPresented: $showsLinkPrompt) {
            TextField("https://", text: $linkText)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("导入") { importLink(linkText) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("输入音源脚本的下载地址，GitHub 链接会自动走国内可达的通道")
        }
        .alert("添加 GitHub 仓库", isPresented: $showsAddRepositoryPrompt) {
            TextField("owner/repo", text: $repositoryText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("添加") { addRepository(repositoryText) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("输入 owner/repo，或粘贴 GitHub 仓库链接")
        }
        .alert("自定义音源", isPresented: Binding(
            get: { lxError != nil },
            set: { if !$0 { lxError = nil } }
        )) {
            Button("好", role: .cancel) { lxError = nil }
        } message: {
            Text(lxError ?? "")
        }
        .alert("检测失败", isPresented: Binding(
            get: { latencyFailureDetail != nil },
            set: { if !$0 { latencyFailureDetail = nil } }
        )) {
            Button("好", role: .cancel) { latencyFailureDetail = nil }
        } message: {
            Text(latencyFailureDetail ?? "")
        }
        .alert("删除音源？", isPresented: Binding(
            get: { sourceToDelete != nil },
            set: { if !$0 { sourceToDelete = nil } }
        ), presenting: sourceToDelete) { source in
            Button("删除", role: .destructive) { deleteSource(source) }
            Button("取消", role: .cancel) {}
        } message: { source in
            Text("将删除「\(source.name)」，之后需要重新导入才能使用。")
        }
        .alert("删除订阅？", isPresented: Binding(
            get: { subscriptionToDelete != nil },
            set: { if !$0 { subscriptionToDelete = nil } }
        ), presenting: subscriptionToDelete) { subscription in
            Button("删除", role: .destructive) {
                subscriptions.removeSubscription(subscription.id)
            }
            Button("取消", role: .cancel) {}
        } message: { subscription in
            Text("将停止订阅 \(subscription.displayName)，已导入的音源不会被删除。")
        }
    }

    // MARK: - 音源列表

    private var sourceListSection: some View {
        Section {
            Button {
                withAnimation { isSourceListExpanded.toggle() }
            } label: {
                HStack {
                    Text("音源列表")
                        .foregroundStyle(.primary)
                    Spacer()
                    Text("\(lxStore.playbackSources.count) / \(lxStore.sources.count) 已启用")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Image(systemName: isSourceListExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isSourceListExpanded {
                if lxStore.sources.isEmpty {
                    Text("还没有音源，从下方导入脚本或订阅 GitHub 仓库。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(lxStore.sources) { source in
                        sourceRow(source)
                    }
                    .onMove { lxStore.move(fromOffsets: $0, toOffset: $1) }
                }

                if !lxStore.playbackSources.isEmpty {
                    actionRow(isMeasuringAll ? "正在检测延迟…" : "检测延迟", systemImage: "speedometer") {
                        measureAllLatencies()
                    }
                    .disabled(isMeasuringAll)
                    actionRow("按成功率与速度智能排序", systemImage: "arrow.up.arrow.down.circle") {
                        smartSort()
                    }
                }
                actionRow("从文件导入", systemImage: "doc.badge.plus") {
                    isImportingFile = true
                }
                actionRow("从链接导入", systemImage: "link.badge.plus") {
                    linkText = ""
                    showsLinkPrompt = true
                }
                actionRow("导出音源到剪贴板", systemImage: "square.and.arrow.up") {
                    exportToClipboard()
                }
                .disabled(lxStore.sources.isEmpty)
                actionRow("从剪贴板导入音源", systemImage: "square.and.arrow.down") {
                    importFromClipboard()
                }
                if isImporting {
                    ProgressView("正在导入音源…")
                }
            }
        } footer: {
            Text("Cyanic 不提供、也不推荐任何音源，导入的脚本及其访问的服务由你自行选择并承担责任，请遵守所在地法律法规。下载功能只能使用这里启用的音源；下载内容仅供个人学习和欣赏，请勿传播。")
        }
    }

    private func actionRow(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .foregroundStyle(Theme.accent)
    }

    @ViewBuilder
    private func sourceRow(_ source: LXSourceStore.Source) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    statusDot(for: source)
                    Text(source.name)
                        .lineLimit(1)
                    latencyView(for: source)
                }
                if let detail = Self.detailText(for: source) {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let failure = loadFailures[source.id], lxStore.isEnabled(source.id) {
                    Text(failure)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else if let caps = capabilitiesBySource[source.id],
                          let summary = Self.capabilitySummary(caps) {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                updateNoticeView(for: source)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: Binding(
                get: { lxStore.isEnabled(source.id) },
                set: { enabled in
                    lxStore.setEnabled(source.id, enabled: enabled)
                    if enabled {
                        Task { await loadCapabilities(for: source) }
                    }
                }
            ))
            .labelsHidden()
            .tint(Theme.accent)
            .accessibilityLabel("启用音源 \(source.name)")
        }
        .contextMenu {
            if !isReordering {
                Button {
                    Task { await reloadSource(source) }
                } label: {
                    Label("重新加载", systemImage: "arrow.clockwise")
                }
                if lxStore.isEnabled(source.id) {
                    Button {
                        Task { await measureLatency(for: source) }
                    } label: {
                        Label("检测延迟", systemImage: "speedometer")
                    }
                }
                if source.sourceURL != nil {
                    Button {
                        redownloadSource(source)
                    } label: {
                        Label("重新下载", systemImage: "arrow.down.circle")
                    }
                }
                if let index = lxStore.sources.firstIndex(where: { $0.id == source.id }) {
                    if index > 0 {
                        Button {
                            lxStore.moveSource(id: source.id, by: -1)
                        } label: {
                            Label("上移", systemImage: "arrow.up")
                        }
                    }
                    if index < lxStore.sources.count - 1 {
                        Button {
                            lxStore.moveSource(id: source.id, by: 1)
                        } label: {
                            Label("下移", systemImage: "arrow.down")
                        }
                    }
                }
                Divider()
                Button(role: .destructive) {
                    sourceToDelete = source
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                sourceToDelete = source
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func statusDot(for source: LXSourceStore.Source) -> some View {
        let color: Color
        if !lxStore.isEnabled(source.id) {
            color = .gray
        } else if loadFailures[source.id] != nil {
            color = .red
        } else if capabilitiesBySource[source.id] != nil {
            color = .green
        } else {
            color = .gray
        }
        return Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .accessibilityLabel(lxStore.isEnabled(source.id)
                ? (loadFailures[source.id] != nil ? "音源状态：加载失败" : "音源状态：可用")
                : "音源状态：已停用")
    }

    @ViewBuilder
    private func latencyView(for source: LXSourceStore.Source) -> some View {
        switch latencies[source.id] {
        case .measuring:
            ProgressView()
                .controlSize(.mini)
                .accessibilityLabel("正在检测延迟…")
        case .measured(let milliseconds):
            Text("\(milliseconds) ms")
                .font(.caption.monospacedDigit())
                .foregroundStyle(Self.latencyColor(milliseconds))
                .fixedSize()
                .accessibilityLabel("延迟 \(milliseconds) 毫秒")
        case .failed(let reason):
            Button("检测失败") {
                latencyFailureDetail = reason
            }
            .font(.caption)
            .foregroundStyle(.red)
            .buttonStyle(.plain)
            .fixedSize()
        case nil:
            EmptyView()
        }
    }

    @ViewBuilder
    private func updateNoticeView(for source: LXSourceStore.Source) -> some View {
        if let notice = lxAPI.sourceUpdateNotices[source.id] {
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.log)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(3)
                Button("查看更新") {
                    if let url = notice.url {
                        openURL(url)
                    } else {
                        updateSource(source)
                    }
                }
                .font(.caption)
                .buttonStyle(.borderless)
            }
        } else if let pending = subscriptions.pendingUpdates[source.id] {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(source.name) \(Self.versionText(pending.newVersion) ?? "新版本") 已发布，请到下载页重新下载并导入。")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(3)
                Button("查看更新") {
                    updateSource(source)
                }
                .font(.caption)
                .buttonStyle(.borderless)
            }
        }
    }

    // MARK: - GitHub 音源仓库订阅

    private var gitHubSection: some View {
        Section {
            ForEach(subscriptions.subscriptions) { subscription in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(subscription.displayName)
                        if let summary = subscription.lastResultSummary {
                            Text(summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: 8)
                    Toggle("", isOn: Binding(
                        get: { subscription.isEnabled },
                        set: { subscriptions.setEnabled(subscription.id, enabled: $0) }
                    ))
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
                VStack(alignment: .leading, spacing: 2) {
                    Text("定时自动更新音源")
                    Text(subscriptions.autoUpdateEnabled
                         ? "已开启：每 24 小时自动检查并应用更新（App 回到前台与后台唤醒时均可触发）"
                         : "已关闭（仅手动更新）：不自动联网检查，仅点「立即更新音源」时同步")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: $subscriptions.autoUpdateEnabled)
                    .labelsHidden()
                    .tint(Theme.accent)
                    .accessibilityLabel("定时自动更新音源")
            }

            actionRow("添加 GitHub 仓库", systemImage: "plus.circle") {
                repositoryText = ""
                showsAddRepositoryPrompt = true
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
                    .font(.caption)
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

    // MARK: - 性能、省电与诊断

    private var performanceSection: some View {
        Section {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Label("轻量省电模式（降发热 / 降耗电）", systemImage: "leaf")
                    Text("开启后自动关闭 3 大耗电项：① 锁屏动态封面的下载与生成（改静态封面）② 播放前的下一首预解析 ③ 引擎实时音效 DSP（切系统直通）。逐字歌词动画与屏幕常亮保持原样。关闭后恢复原配置，动态封面从下一首起生效。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: $settings.lightweightPowerSavingMode)
                    .labelsHidden()
                    .tint(Theme.accent)
                    .accessibilityLabel("轻量省电模式")
            }

            NavigationLink {
                DiagnosticLogView()
            } label: {
                HStack {
                    Label("运行日志与性能诊断（查看 / 导出）", systemImage: "doc.text.magnifyingglass")
                        .foregroundStyle(Theme.accent)
                    Spacer()
                    Text("\(logStore.entries.count) 条")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("性能、省电与诊断")
        }
    }

    // MARK: - 专业音效、AI 分轨与 K 歌

    private var equalizerSection: some View {
        Section {
            Button {
                showsEqualizer = true
            } label: {
                HStack {
                    Label("音效均衡器与专业调节", systemImage: "slider.horizontal.3")
                        .foregroundStyle(Theme.accent)
                    Spacer()
                    Text(equalizerModeText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } header: {
            Text("专业音效、AI 分轨与 K 歌")
        }
    }

    private var equalizerModeText: String {
        // Lightweight power-saving mode bypasses the DSP chain,
        // so the effective mode is passthrough while it is on.
        guard equalizer.isEnabled, !settings.lightweightPowerSavingMode else { return "原声直通" }
        return equalizer.selectedCustomPresetName ?? equalizer.selectedPreset.displayName
    }

    // MARK: - Capabilities & latency

    private func loadAllCapabilities() async {
        for source in lxStore.playbackSources {
            await loadCapabilities(for: source)
        }
    }

    private func loadCapabilities(for source: LXSourceStore.Source) async {
        let capabilities = await lxAPI.capabilities(forSourceID: source.id)
        if capabilities.isEmpty {
            capabilitiesBySource[source.id] = nil
            loadFailures[source.id] = "脚本未能加载，或没有声明可用的平台"
        } else {
            capabilitiesBySource[source.id] = capabilities
            loadFailures[source.id] = nil
        }
    }

    private func reloadSource(_ source: LXSourceStore.Source) async {
        capabilitiesBySource[source.id] = nil
        loadFailures[source.id] = nil
        latencies[source.id] = nil
        if lxStore.selectedID == source.id {
            lxAPI.loadSelectedSource()
        }
        await loadCapabilities(for: source)
    }

    private func measureAllLatencies() {
        guard !isMeasuringAll else { return }
        isMeasuringAll = true
        Task { @MainActor in
            for source in lxStore.playbackSources {
                await measureLatency(for: source)
            }
            isMeasuringAll = false
        }
    }

    private func measureLatency(for source: LXSourceStore.Source) async {
        // Statistics are recorded inside LXUserAPIService's
        // measureLatency (it is a real resolve), so the UI only
        // displays the outcome here.
        latencies[source.id] = .measuring
        do {
            let milliseconds = try await lxAPI.measureLatency(sourceID: source.id)
            latencies[source.id] = .measured(milliseconds)
        } catch {
            latencies[source.id] = .failed(error.localizedDescription)
        }
    }

    private func smartSort() {
        let ids = lxStore.sources.map(\.id)
        let tracked = performance.trackedCount(among: ids)
        lxStore.reorder(ids: performance.sortedIDs(ids))
        ToastCenter.shared.show(tracked > 0
            ? "已按成功率与速度排序（依据 \(tracked) 个音源的播放统计）"
            : "暂无播放统计数据，已保持当前顺序")
    }

    // MARK: - Import / export

    private func importFiles(_ urls: [URL]) {
        guard !isImporting else { return }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            var imported = 0
            var failures: [String] = []
            for url in urls {
                do {
                    try await importSourceFile(at: url)
                    imported += lxStore.lastImportCount
                } catch {
                    failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            if failures.isEmpty {
                ToastCenter.shared.show("已导入 \(imported) 个音源")
            } else {
                lxError = "已导入 \(imported) 个音源，\(failures.count) 个失败：\n" + failures.joined(separator: "\n")
            }
            await loadAllCapabilities()
        }
    }

    private func importLink(_ address: String) {
        guard !isImporting else { return }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            do {
                try await lxStore.importOnlineScript(address)
                let importedName = lxStore.source(
                    matchingCanonicalURL: GitHubFetchService.canonicalURLString(address),
                    name: ""
                )?.name ?? "音源"
                ToastCenter.shared.show("已导入「\(importedName)」")
                await loadAllCapabilities()
            } catch {
                lxError = error.localizedDescription
            }
        }
    }

    private func exportToClipboard() {
        do {
            UIPasteboard.general.string = try lxStore.exportData()
            ToastCenter.shared.show("已复制 \(lxStore.sources.count) 个音源到剪贴板")
        } catch {
            lxError = error.localizedDescription
        }
    }

    private func importFromClipboard() {
        guard !isImporting else { return }
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            lxError = "剪贴板里没有音源"
            return
        }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            do {
                let count = try await lxStore.importData(text)
                ToastCenter.shared.show("已从剪贴板导入 \(count) 个音源")
                await loadAllCapabilities()
            } catch {
                lxError = error.localizedDescription
            }
        }
    }

    private func redownloadSource(_ source: LXSourceStore.Source) {
        Task { @MainActor in
            do {
                try await lxStore.redownload(source)
                ToastCenter.shared.show("已重新下载「\(source.name)」")
                await loadCapabilities(for: source)
            } catch {
                lxError = error.localizedDescription
            }
        }
    }

    private func updateSource(_ source: LXSourceStore.Source) {
        Task { @MainActor in
            do {
                try await subscriptions.updateSingleSource(sourceID: source.id)
                ToastCenter.shared.show("已更新「\(source.name)」")
                await loadCapabilities(for: source)
            } catch {
                lxError = error.localizedDescription
            }
        }
    }

    private func deleteSource(_ source: LXSourceStore.Source) {
        lxStore.remove(source)
        capabilitiesBySource[source.id] = nil
        loadFailures[source.id] = nil
        latencies[source.id] = nil
    }

    private func importSourceFile(at url: URL) async throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        // Read the security-scoped URL directly first. Coordinating the URL
        // before reading it breaks some Files.app providers (especially local
        // Downloads and iCloud Drive) even though the file is available.
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch let directError {
            // A few document providers only expose a stable URL while it is
            // being coordinated. Keep this as a fallback, not the main path.
            var coordinationError: NSError?
            var coordinatedData: Data?
            NSFileCoordinator().coordinate(
                readingItemAt: url,
                options: [],
                error: &coordinationError
            ) { coordinatedURL in
                coordinatedData = try? Data(contentsOf: coordinatedURL, options: .mappedIfSafe)
            }

            if let coordinatedData {
                data = coordinatedData
            } else {
                // Some providers return a temporary URL that cannot be mapped
                // directly. Copying it into our process first gives the
                // parser a normal local file and also prevents a revoked
                // provider URL from being retained by the app.
                let temporaryURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("cyanic-lx-import-\(UUID().uuidString)")
                do {
                    try FileManager.default.copyItem(at: url, to: temporaryURL)
                    defer { try? FileManager.default.removeItem(at: temporaryURL) }
                    data = try Data(contentsOf: temporaryURL, options: .mappedIfSafe)
                } catch {
                    throw coordinationError ?? directError
                }
            }
        }

        guard !data.isEmpty else {
            throw LXSourceStore.ImportError.readFailed
        }
        guard data.count <= 16_000_000 else {
            throw LXSourceStore.ImportError.tooLarge
        }

        let withoutExtension = url.deletingPathExtension().lastPathComponent
        let suggestedName = withoutExtension.isEmpty ? url.lastPathComponent : withoutExtension

        try await lxStore.importSourceData(
            data,
            suggestedName: suggestedName.isEmpty ? "LX 音源" : suggestedName
        )
    }

    // MARK: - Subscriptions

    private func addRepository(_ input: String) {
        if let error = subscriptions.addSubscription(fromInput: input) {
            lxError = error
        } else {
            ToastCenter.shared.show("已添加订阅，点「立即更新音源」同步脚本")
        }
    }

    private func syncSubscriptions() {
        guard subscriptions.subscriptions.contains(where: \.isEnabled) else {
            ToastCenter.shared.show("没有已启用的订阅仓库")
            return
        }
        Task { @MainActor in
            let summary = await subscriptions.syncNow()
            if summary.failures.isEmpty {
                ToastCenter.shared.show(summary.toastText)
            } else {
                lxError = summary.toastText + "\n" + summary.failures.joined(separator: "\n")
            }
            await loadAllCapabilities()
        }
    }

    // MARK: - Formatting

    static func latencyColor(_ milliseconds: Int) -> Color {
        switch milliseconds {
        case ..<1000: return .green
        case ..<3000: return .orange
        default: return .red
        }
    }

    static func versionText(_ version: String) -> String? {
        let trimmed = version.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return (trimmed.first == "v" || trimmed.first == "V") ? trimmed : "v\(trimmed)"
    }

    /// "v1.2 · 作者"
    static func detailText(for source: LXSourceStore.Source) -> String? {
        let parts = [versionText(source.version), source.author.isEmpty ? nil : source.author]
            .compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static let platformNames = [
        "wy": "网易云", "tx": "QQ 音乐", "kg": "酷狗", "kw": "酷我", "mg": "咪咕"
    ]

    /// "网易云、QQ 音乐、酷狗、酷我、咪咕 · 最高 flac24bit".
    /// Platforms are the script's own declarations, shown as-is.
    static func capabilitySummary(_ capabilities: [String: [String]]) -> String? {
        let keys = capabilities.filter { !$0.value.isEmpty }.map(\.key)
        guard !keys.isEmpty else { return nil }
        let order = ["wy", "tx", "kg", "kw", "mg"]
        let ordered = order.filter { keys.contains($0) }
            + keys.filter { !order.contains($0) }.sorted()
        let names = ordered.map { platformNames[$0] ?? LXCatalogPlatform.displayName(for: $0) }
        let best = capabilities.values.flatMap { $0 }
            .filter { qualityRank($0) > 0 }
            .max { qualityRank($0) < qualityRank($1) }
        return names.joined(separator: "、") + (best.map { " · 最高 \($0)" } ?? "")
    }

    private static func qualityRank(_ token: String) -> Int {
        switch token.lowercased() {
        case "128k": return 1
        case "192k": return 2
        case "320k": return 3
        case "flac", "ape", "wav": return 4
        case "flac24bit", "flac24", "hires", "highres": return 5
        case "master": return 6
        default: return 0
        }
    }
}

private struct LXSourceDocumentPicker: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        var contentTypes: [UTType] = [.item, .data, .json, .plainText]
        if let javascript = UTType(filenameExtension: "js") {
            contentTypes.append(javascript)
        }
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: contentTypes,
            asCopy: true
        )
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void

        init(onPick: @escaping ([URL]) -> Void) {
            self.onPick = onPick
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard !urls.isEmpty else { return }
            onPick(urls)
        }
    }
}
#endif
