// PluginManagerView.swift
// Cyanic 插件管理界面（阶段2）：插件主页、插件源页与条目页。
// 形态对齐 Coda 0.1.7 PluginsView：崩溃提示 / 已安装 / 安装插件
// （文件·网址·插件源）/ 可更新。安装流程：下载或读取 → SHA-256
// 校验（宿主 stage）→ 权限确认 → 安装（可仅安装或安装并启用）。
// 本阶段平台职责仍由内置实现承担，插件平台仅注册不供数（阶段3 接管）。

import SwiftUI
import UniformTypeIdentifiers

/// Cyanic 官方插件源（默认内置，首次打开插件页自动添加）。
enum PluginDefaultSource {
    static let url = "https://raw.githubusercontent.com/AuqarX/cyanic-plugins/main/index.json"
    static let seededKey = "plugins.defaultSourceSeeded"
}

struct PluginManagerView: View {
    @ObservedObject private var manager = PluginManager.shared

    /// 本地导入接受的包类型：`.cyanicplugin` 与 `.codaplugin`，
    /// `.item` 保留以兼容目录与无扩展名包。
    private static var pluginContentTypes: [UTType] {
        [.item] + PluginArchive.packageExtensions.compactMap { UTType(filenameExtension: $0) }
    }

    @State private var isRefreshing = false
    @State private var isWorking = false
    @State private var showFilePicker = false
    @State private var showURLInstall = false
    @State private var installAddress = ""
    @State private var pendingFiles: [URL] = []
    @State private var approvalRequest: PluginApprovalRequest?
    @State private var undecidedStaged: StagedPlugin?
    @State private var errorMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.huge) {
                if !manager.crashedPlugins.isEmpty {
                    crashedCard
                }
                if !manager.pluginsAwaitingApproval.isEmpty {
                    awaitingCard
                }
                installedCard
                installCard
                if !manager.updates.isEmpty {
                    updatesCard
                }
                Text("插件以声明的权限在本机运行，网络访问只达插件声明的域名。插件包内容变化后，需要重新确认权限才会启用更新。")
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Spacing.xxl)
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.top, Theme.Spacing.xxl)
            .padding(.bottom, Theme.Spacing.huge)
        }
        .scrollIndicators(.hidden)
        .background(pageFill)
        .navigationTitle("插件")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await refreshAll() }
                } label: {
                    if isRefreshing {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(isRefreshing)
                .accessibilityLabel("刷新插件源")
            }
        }
        .task { await bootstrapAndSeed() }
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: Self.pluginContentTypes,
                      allowsMultipleSelection: true) { result in
            handleFilePick(result)
        }
        .alert("从网址安装插件", isPresented: $showURLInstall) {
            TextField("https://…/plugin.cyanicplugin", text: $installAddress)
                .autocorrectionDisabled()
            Button("取消", role: .cancel) {}
            Button("读取") {
                let address = installAddress
                Task { await stageRemote(address) }
            }
        } message: {
            Text("输入 .cyanicplugin 或 .codaplugin 文件的 https 地址")
        }
        .sheet(item: $approvalRequest, onDismiss: handleSheetDismissed) { request in
            PluginApprovalView(request: request) { decision in
                handleDecision(request, decision: decision)
            }
        }
        .alert("无法安装插件", isPresented: errorBinding) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: - 分组

    private var crashedCard: some View {
        PluginSectionCard(title: nil) {
            Label {
                Text("上次启动插件时应用意外退出，以下插件已暂停：\(crashedNames)")
                    .font(AppFont.font(.body))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.vertical, Theme.Spacing.page)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var crashedNames: String {
        manager.crashedPlugins.sorted()
            .map { manager.plugin($0)?.manifest.name.localized ?? $0 }
            .joined(separator: "、")
    }

    private var awaitingCard: some View {
        PluginSectionCard(title: "待确认") {
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                Text("有 \(manager.pluginsAwaitingApproval.count) 个从其他设备同步的插件等待确认")
                    .font(AppFont.font(.body))
                    .foregroundStyle(.primary)
                Text("确认后将启用这些插件，之后其他设备启用的插件也会自动启用。")
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
                Button("确认并启用") { manager.approveSyncedPlugins() }
                    .font(AppFont.font(.body, weight: .semibold))
                    .padding(.top, Theme.Spacing.sm)
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.vertical, Theme.Spacing.page)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var installedCard: some View {
        PluginSectionCard(title: "已安装") {
            if manager.plugins.isEmpty {
                Text("尚未安装插件")
                    .font(AppFont.font(.body))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.vertical, Theme.Spacing.xxl)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(Array(manager.plugins.enumerated()), id: \.element.id) { index, plugin in
                    if index > 0 { PluginCardDivider() }
                    NavigationLink {
                        PluginDetailView(pluginID: plugin.id)
                            .padAlignedBackButton()
                    } label: {
                        installedRow(plugin)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func installedRow(_ plugin: InstalledPlugin) -> some View {
        HStack(spacing: Theme.Spacing.xxl) {
            Circle()
                .fill(PluginUIText.statusColor(manager.status(of: plugin.id), approved: plugin.isApproved))
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                HStack(spacing: Theme.Spacing.sm) {
                    Text(plugin.manifest.name.localized)
                        .font(AppFont.font(.body, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(plugin.manifest.version)
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    if plugin.isDevelopment {
                        Text("开发")
                            .font(AppFont.font(.caption, weight: .semibold))
                            .foregroundStyle(.orange)
                            .fixedSize()
                    }
                }
                Text(installedSummary(plugin))
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.forward")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .fixedSize()
        }
        .padding(.horizontal, Theme.Spacing.page)
        .padding(.vertical, Theme.Spacing.xxl)
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func installedSummary(_ plugin: InstalledPlugin) -> String {
        if !plugin.isApproved { return "未启用 · 需确认权限" }
        if case .failed(let message) = manager.status(of: plugin.id) {
            return "加载失败：\(message)"
        }
        return plugin.manifest.sources
            .map { "\($0.name.localized) · \(manager.state(of: $0.id).title)" }
            .joined(separator: "，")
    }

    private var installCard: some View {
        PluginSectionCard(title: "安装插件") {
            if isWorking {
                HStack(spacing: Theme.Spacing.md) {
                    ProgressView()
                    Text("正在读取插件…")
                        .font(AppFont.font(.body))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, Theme.Spacing.page)
                .padding(.vertical, Theme.Spacing.xxl)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            installRow(icon: "doc.badge.plus", title: "从文件安装…") {
                if isWorking {
                    FeedbackCenter.shared.show("正在读取插件，请稍候", kind: .info)
                } else {
                    showFilePicker = true
                }
            }
            PluginCardDivider()
            installRow(icon: "link.badge.plus", title: "从网址安装…") {
                if isWorking {
                    FeedbackCenter.shared.show("正在读取插件，请稍候", kind: .info)
                } else {
                    installAddress = ""
                    showURLInstall = true
                }
            }
            PluginCardDivider()
            NavigationLink {
                PluginIndexesView()
                    .padAlignedBackButton()
            } label: {
                HStack(spacing: Theme.Spacing.xxl) {
                    Image(systemName: "tray.full")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 30)
                    Text("插件源")
                        .font(AppFont.font(.body))
                        .foregroundStyle(.primary)
                    Spacer(minLength: Theme.Spacing.md)
                    Text("\(manager.indexes.count)")
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.forward")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, Theme.Spacing.page)
                .padding(.vertical, Theme.Spacing.xxl)
                .frame(minHeight: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func installRow(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.xxl) {
                Image(systemName: icon)
                    .font(.title3.weight(.medium))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 30)
                Text(title)
                    .font(AppFont.font(.body))
                    .foregroundStyle(.primary)
                Spacer(minLength: Theme.Spacing.md)
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.vertical, Theme.Spacing.xxl)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var updatesCard: some View {
        PluginSectionCard(title: "可更新") {
            ForEach(Array(manager.updates.keys.sorted().enumerated()), id: \.element) { index, id in
                if index > 0 { PluginCardDivider() }
                if let plugin = manager.plugin(id), let update = manager.updates[id] {
                    HStack(spacing: Theme.Spacing.xxl) {
                        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                            Text(plugin.manifest.name.localized)
                                .font(AppFont.font(.body, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text("\(plugin.manifest.version) → \(update.version)")
                                .font(AppFont.font(.caption))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Button("更新") {
                            Task { await stageUpdate(plugin, update: update) }
                        }
                        .font(AppFont.font(.body, weight: .semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                        .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                        .disabled(isWorking)
                    }
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.vertical, Theme.Spacing.xxl)
                    .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
                }
            }
        }
    }

    // MARK: - 动作

    @MainActor private func bootstrapAndSeed() async {
        await manager.bootstrap()
        manager.refreshUpdates()
        await manager.checkUpdateURLs()
        guard !UserDefaults.standard.bool(forKey: PluginDefaultSource.seededKey) else { return }
        if manager.indexes.contains(where: { $0.url == PluginDefaultSource.url }) {
            UserDefaults.standard.set(true, forKey: PluginDefaultSource.seededKey)
            return
        }
        do {
            try await manager.addIndex(PluginDefaultSource.url)
            // 成功后才置标志：源仓未就绪时下次打开插件页会重试。
            UserDefaults.standard.set(true, forKey: PluginDefaultSource.seededKey)
        } catch {
            FeedbackCenter.shared.show("默认插件源添加失败：\(error.localizedDescription)", kind: .failure)
        }
    }

    @MainActor private func refreshAll() async {
        isRefreshing = true
        await manager.refreshIndexes()
        await manager.checkUpdateURLs()
        isRefreshing = false
    }

    @MainActor private func handleFilePick(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, !urls.isEmpty else { return }
        pendingFiles = urls
        Task { await stageNextFile() }
    }

    @MainActor private func stageNextFile() async {
        guard !pendingFiles.isEmpty else {
            isWorking = false
            return
        }
        isWorking = true
        let url = pendingFiles.removeFirst()
        do {
            let staged = try await manager.stage(fileAt: url)
            undecidedStaged = staged
            approvalRequest = .staged(staged)
        } catch {
            errorMessage = error.localizedDescription
            pendingFiles = []
            isWorking = false
        }
    }

    @MainActor private func stageRemote(_ address: String) async {
        isWorking = true
        do {
            let staged = try await manager.stage(remote: address)
            undecidedStaged = staged
            approvalRequest = .staged(staged)
        } catch {
            errorMessage = error.localizedDescription
        }
        isWorking = false
    }

    @MainActor private func stageUpdate(_ plugin: InstalledPlugin, update: PluginIndex.Entry) async {
        isWorking = true
        do {
            let staged = try await manager.stage(remote: update.url, expectedSHA256: update.sha256,
                                                 index: PluginUIText.originIndexName(plugin))
            if let replacing = staged.replacing, replacing.approvedDigest == staged.digest {
                _ = try manager.install(staged)
                FeedbackCenter.shared.show("已安装「\(staged.manifest.name.localized)」", kind: .success)
            } else {
                undecidedStaged = staged
                approvalRequest = .staged(staged)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isWorking = false
    }

    @MainActor private func handleDecision(_ request: PluginApprovalRequest, decision: PluginApprovalDecision) {
        undecidedStaged = nil
        approvalRequest = nil
        var failed = false
        switch decision {
        case .cancel:
            if case .staged(let staged) = request { manager.discard(staged) }
        case .installOnly:
            if case .staged(let staged) = request {
                do {
                    let installed = try manager.install(staged)
                    FeedbackCenter.shared.show("已安装「\(installed.manifest.name.localized)」", kind: .success)
                } catch {
                    manager.discard(staged)
                    errorMessage = error.localizedDescription
                    failed = true
                }
            }
        case .enable(let legacy):
            switch request {
            case .staged(let staged):
                do {
                    let installed = try manager.install(staged)
                    manager.approve(installed.id, legacy: legacy)
                    FeedbackCenter.shared.show("已安装「\(installed.manifest.name.localized)」", kind: .success)
                } catch {
                    manager.discard(staged)
                    errorMessage = error.localizedDescription
                    failed = true
                }
            case .installed(let plugin):
                manager.approve(plugin.id, legacy: legacy)
            }
        }
        // 出错时错误 alert 正在呈现，不再 stage 下一文件抢呈现位，队列清空待用户重选。
        if failed {
            pendingFiles = []
            isWorking = false
        } else {
            advanceQueue()
        }
    }

    /// 确认 sheet 被下滑关闭（未走决策回调）时丢弃暂存包并推进队列。
    @MainActor private func handleSheetDismissed() {
        guard let staged = undecidedStaged else { return }
        undecidedStaged = nil
        manager.discard(staged)
        advanceQueue()
    }

    @MainActor private func advanceQueue() {
        if !pendingFiles.isEmpty {
            Task {
                try? await Task.sleep(nanoseconds: 350_000_000)
                await stageNextFile()
            }
        } else {
            isWorking = false
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
    }

    private var pageFill: Color {
        #if os(iOS)
        Color(uiColor: .systemGroupedBackground)
        #else
        Color.clear
        #endif
    }
}

// MARK: - 插件源页

struct PluginIndexesView: View {
    @ObservedObject private var manager = PluginManager.shared

    @State private var showAddSource = false
    @State private var addAddress = PluginDefaultSource.url
    @State private var isAdding = false
    @State private var isWorking = false
    @State private var approvalRequest: PluginApprovalRequest?
    @State private var undecidedStaged: StagedPlugin?
    @State private var errorMessage: String?
    @State private var addErrorMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.huge) {
                if manager.indexes.isEmpty {
                    PluginSectionCard(title: nil) {
                        Text("尚未添加插件源")
                            .font(AppFont.font(.body))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, Theme.Spacing.page)
                            .padding(.vertical, Theme.Spacing.xxl)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    ForEach(manager.indexes) { index in
                        sourceSection(index)
                    }
                }
                PluginSectionCard(title: nil) {
                    Button {
                        addAddress = PluginDefaultSource.url
                        showAddSource = true
                    } label: {
                        HStack(spacing: Theme.Spacing.xxl) {
                            Image(systemName: "plus")
                                .font(.title3.weight(.medium))
                                .foregroundStyle(Theme.accent)
                                .frame(width: 30)
                            Text("添加插件源…")
                                .font(AppFont.font(.body))
                                .foregroundStyle(.primary)
                            Spacer(minLength: Theme.Spacing.md)
                            if isAdding { ProgressView() }
                        }
                        .padding(.horizontal, Theme.Spacing.page)
                        .padding(.vertical, Theme.Spacing.xxl)
                        .frame(minHeight: 52)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isAdding)
                }
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.top, Theme.Spacing.xxl)
            .padding(.bottom, Theme.Spacing.huge)
        }
        .scrollIndicators(.hidden)
        .background(pageFill)
        .navigationTitle("插件源")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .refreshable {
            await manager.refreshIndexes()
            await manager.checkUpdateURLs()
        }
        .alert("添加插件源", isPresented: $showAddSource) {
            TextField("https://…/index.json", text: $addAddress)
                .autocorrectionDisabled()
            Button("取消", role: .cancel) {}
            Button("添加") {
                let address = addAddress
                Task { await addSource(address) }
            }
        }
        .sheet(item: $approvalRequest, onDismiss: handleSheetDismissed) { request in
            PluginApprovalView(request: request) { decision in
                handleDecision(request, decision: decision)
            }
        }
        .alert("无法安装插件", isPresented: errorBinding) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .alert("无法添加插件源", isPresented: addErrorBinding) {
            Button("好", role: .cancel) { addErrorMessage = nil }
        } message: {
            Text(addErrorMessage ?? "")
        }
    }

    private func sourceSection(_ index: PluginIndex) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            HStack(spacing: Theme.Spacing.md) {
                Text(index.name)
                    .font(AppFont.font(.headline))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("移除") { manager.removeIndex(index.url) }
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .padding(.horizontal, Theme.Spacing.xxl)
            VStack(alignment: .leading, spacing: Theme.Spacing.none) {
                ForEach(Array(index.entries.enumerated()), id: \.element.id) { offset, entry in
                    if offset > 0 { PluginCardDivider() }
                    entryRow(index, entry: entry)
                }
            }
            .background(cardFill, in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
            Text(index.url)
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Spacing.xxl)
        }
    }

    private func entryRow(_ index: PluginIndex, entry: PluginIndex.Entry) -> some View {
        HStack(spacing: Theme.Spacing.xxl) {
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                HStack(spacing: Theme.Spacing.sm) {
                    Text(entry.name)
                        .font(AppFont.font(.body, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(entry.version)
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
                if let author = entry.author, !author.isEmpty {
                    Text(author)
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if let description = entry.description, !description.isEmpty {
                    Text(description)
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(entryActionTitle(entry)) {
                Task { await stageEntry(index, entry: entry) }
            }
            .font(AppFont.font(.body, weight: .semibold))
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
            .contentShape(Rectangle())
            .disabled(isWorking)
        }
        .padding(.horizontal, Theme.Spacing.page)
        .padding(.vertical, Theme.Spacing.xxl)
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
    }

    private func entryActionTitle(_ entry: PluginIndex.Entry) -> String {
        guard let installed = manager.plugin(entry.id) else { return "安装" }
        // 同版本包内容可已更新（sha 变化）：允许重装覆盖，
        // 否则旧包能力缺失时无入口更新。
        if installed.manifest.version == entry.version { return "重装" }
        return "更新"
    }

    @MainActor private func addSource(_ address: String) async {
        isAdding = true
        do {
            try await manager.addIndex(address)
        } catch {
            addErrorMessage = error.localizedDescription
        }
        isAdding = false
    }

    @MainActor private func stageEntry(_ index: PluginIndex, entry: PluginIndex.Entry) async {
        isWorking = true
        do {
            let staged = try await manager.stage(remote: entry.url, expectedSHA256: entry.sha256, index: index.name)
            if let replacing = staged.replacing, replacing.approvedDigest == staged.digest {
                _ = try manager.install(staged)
                FeedbackCenter.shared.show("已安装「\(staged.manifest.name.localized)」", kind: .success)
            } else {
                undecidedStaged = staged
                approvalRequest = .staged(staged)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isWorking = false
    }

    /// 确认 sheet 被下滑关闭（未走决策回调）时丢弃暂存包。
    @MainActor private func handleSheetDismissed() {
        guard let staged = undecidedStaged else { return }
        undecidedStaged = nil
        manager.discard(staged)
    }

    @MainActor private func handleDecision(_ request: PluginApprovalRequest, decision: PluginApprovalDecision) {
        undecidedStaged = nil
        approvalRequest = nil
        switch decision {
        case .cancel:
            if case .staged(let staged) = request { manager.discard(staged) }
        case .installOnly:
            if case .staged(let staged) = request {
                do {
                    let installed = try manager.install(staged)
                    FeedbackCenter.shared.show("已安装「\(installed.manifest.name.localized)」", kind: .success)
                } catch {
                    manager.discard(staged)
                    errorMessage = error.localizedDescription
                }
            }
        case .enable(let legacy):
            if case .staged(let staged) = request {
                do {
                    let installed = try manager.install(staged)
                    manager.approve(installed.id, legacy: legacy)
                    FeedbackCenter.shared.show("已安装「\(installed.manifest.name.localized)」", kind: .success)
                } catch {
                    manager.discard(staged)
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
    }

    private var addErrorBinding: Binding<Bool> {
        Binding(get: { addErrorMessage != nil }, set: { if !$0 { addErrorMessage = nil } })
    }

    private var cardFill: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color.primary.opacity(0.05)
        #endif
    }

    private var pageFill: Color {
        #if os(iOS)
        Color(uiColor: .systemGroupedBackground)
        #else
        Color.clear
        #endif
    }
}
