// PluginDetailView.swift
// Cyanic 插件管理界面（阶段2）：已安装插件详情页。
// 形态照用户 2026-12-19 提供的 Coda 截图：版本/作者/描述、运行
// 状态、平台与音源三态、权限与可访问域名、来源与 SHA-256、
// 日志、清除插件数据、卸载插件。

import SwiftUI

struct PluginDetailView: View {
    let pluginID: String

    @ObservedObject private var manager = PluginManager.shared
    @ObservedObject private var logStore = PluginManager.LogStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var approvalRequest: PluginApprovalRequest?
    @State private var undecidedStaged: StagedPlugin?
    @State private var isStagingUpdate = false
    @State private var showClearConfirm = false
    @State private var showUninstallConfirm = false
    @State private var errorMessage: String?

    private var plugin: InstalledPlugin? { manager.plugin(pluginID) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.huge) {
                if let plugin {
                    headerCard(plugin)
                    sourcesCard(plugin)
                    permissionsCard(plugin)
                    if plugin.id == MusicProvider.qishui.rawValue
                        || plugin.manifest.sources.contains(where: { $0.id == MusicProvider.qishui.rawValue }) {
                        QishuiFingerprintCard()
                    }
                    originCard(plugin)
                    logsCard(plugin)
                    dangerCard(plugin)
                    Text("清除数据会删除插件保存的设置、Cookie 和钥匙串凭证，不影响 Cyanic 之前保存的平台登录。")
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, Theme.Spacing.xxl)
                } else {
                    Text("这个插件已被卸载。")
                        .font(AppFont.font(.body))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.top, Theme.Spacing.xxl)
            .padding(.bottom, Theme.Spacing.huge)
        }
        .scrollIndicators(.hidden)
        .background(pageFill)
        .navigationTitle(plugin?.manifest.name.localized ?? "插件")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .sheet(item: $approvalRequest, onDismiss: handleSheetDismissed) { request in
            PluginApprovalView(request: request) { decision in
                handleDecision(request, decision: decision)
            }
        }
        .confirmationDialog("清除「\(plugin?.manifest.name.localized ?? "")」的数据？",
                            isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清除", role: .destructive) { manager.clearData(pluginID) }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("卸载「\(plugin?.manifest.name.localized ?? "")」？",
                            isPresented: $showUninstallConfirm, titleVisibility: .visible) {
            Button("卸载", role: .destructive) {
                manager.uninstall(pluginID)
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("插件提供的平台将不再可用，已保存的账号和歌单记录会保留，重新安装后可继续使用。")
        }
        .alert("插件", isPresented: errorBinding) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: - 分组

    private func headerCard(_ plugin: InstalledPlugin) -> some View {
        let status = manager.status(of: plugin.id)
        return PluginSectionCard(title: nil) {
            PluginInfoRow(label: "版本", value: plugin.manifest.version)
            if let author = plugin.manifest.author {
                PluginCardDivider()
                PluginInfoRow(label: "作者", value: author)
            }
            if let description = plugin.manifest.description?.localized, !description.isEmpty {
                PluginCardDivider()
                Text(description)
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.vertical, Theme.Spacing.xxl)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            PluginCardDivider()
            HStack(spacing: Theme.Spacing.md) {
                Circle()
                    .fill(PluginUIText.statusColor(status, approved: plugin.isApproved))
                    .frame(width: 8, height: 8)
                Text(PluginUIText.statusText(status, approved: plugin.isApproved))
                    .font(AppFont.font(.body))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if plugin.isApproved {
                    Button("重新启动") { manager.restart(plugin.id) }
                        .font(AppFont.font(.body, weight: .semibold))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                        .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.vertical, Theme.Spacing.xxl)
            .frame(minHeight: 52)
            if case .failed(let message) = status {
                PluginCardDivider()
                Text("加载失败：\(message)")
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.vertical, Theme.Spacing.xxl)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !plugin.isApproved {
                PluginCardDivider()
                Button {
                    approvalRequest = .installed(plugin)
                } label: {
                    Label(approveButtonTitle(plugin), systemImage: "checkmark.shield")
                        .font(AppFont.font(.body, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Theme.Spacing.page)
                        .padding(.vertical, Theme.Spacing.xxl)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if let update = manager.updates[plugin.id] {
                PluginCardDivider()
                Button {
                    Task { await stageUpdate(plugin, update: update) }
                } label: {
                    HStack(spacing: Theme.Spacing.md) {
                        if isStagingUpdate { ProgressView() }
                        Label(isStagingUpdate ? "正在下载并校验…" : "更新到 \(update.version)",
                              systemImage: "arrow.down.circle")
                            .font(AppFont.font(.body, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.vertical, Theme.Spacing.xxl)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isStagingUpdate)
            }
        }
    }

    private func sourcesCard(_ plugin: InstalledPlugin) -> some View {
        PluginSectionCard(title: "平台与音源") {
            ForEach(Array(plugin.manifest.sources.enumerated()), id: \.element.id) { index, source in
                if index > 0 { PluginCardDivider() }
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                    Text(source.name.localized)
                        .font(AppFont.font(.body, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(PluginUIText.capabilitiesSummary(source.requires))
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Menu {
                        ForEach(PluginSourceState.allCases, id: \.rawValue) { state in
                            Button {
                                manager.setState(state, for: source.id)
                            } label: {
                                if manager.state(of: source.id) == state {
                                    Label(state.title, systemImage: "checkmark")
                                } else {
                                    Text(state.title)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: Theme.Spacing.sm) {
                            Text(manager.state(of: source.id).title)
                                .font(AppFont.font(.body, weight: .semibold))
                                .foregroundStyle(.red)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(.top, Theme.Spacing.sm)
                    .disabled(!plugin.isApproved)
                }
                .padding(.horizontal, Theme.Spacing.page)
                .padding(.vertical, Theme.Spacing.xxl)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            PluginCardDivider()
            Text("「只用于匹配」：不作为平台显示，只在播放其他平台的歌曲时提供音源和歌词。")
                .font(AppFont.font(.footnote))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, Theme.Spacing.page)
                .padding(.vertical, Theme.Spacing.xxl)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func approveButtonTitle(_ plugin: InstalledPlugin) -> String {
        if let approved = plugin.approvedDigest, approved != plugin.digest {
            return "插件内容已变化，重新确认…"
        }
        return "确认权限并启用…"
    }

    private func permissionsCard(_ plugin: InstalledPlugin) -> some View {
        let permissions = plugin.manifest.permissions ?? []
        return PluginSectionCard(title: "权限") {
            if permissions.isEmpty {
                Text("未声明任何权限")
                    .font(AppFont.font(.body))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.vertical, Theme.Spacing.xxl)
            } else {
                ForEach(Array(permissions.enumerated()), id: \.element) { index, permission in
                    if index > 0 { PluginCardDivider() }
                    HStack(spacing: Theme.Spacing.xxl) {
                        Image(systemName: PluginUIText.permissionIcon(permission))
                            .font(.title3.weight(.medium))
                            .foregroundStyle(.red)
                            .frame(width: 30)
                        Text(PluginUIText.permissionName(permission))
                            .font(AppFont.font(.body))
                            .foregroundStyle(.primary)
                        Spacer(minLength: Theme.Spacing.md)
                    }
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.vertical, Theme.Spacing.xxl)
                    .frame(minHeight: 52)
                }
                if permissions.contains("net") {
                    PluginCardDivider()
                    Text(hostsLine(plugin))
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, Theme.Spacing.page)
                        .padding(.vertical, Theme.Spacing.xxl)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !plugin.legacyGrants.isEmpty {
                    PluginCardDivider()
                    Text("已承接旧平台登录：\(legacyGrantedNames(plugin))")
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, Theme.Spacing.page)
                        .padding(.vertical, Theme.Spacing.xxl)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func originCard(_ plugin: InstalledPlugin) -> some View {
        PluginSectionCard(title: "来源") {
            PluginInfoRow(label: "来源", value: plugin.origin.title)
            PluginCardDivider()
            PluginInfoRow(label: "签名", value: PluginUIText.signatureText(plugin))
            PluginCardDivider()
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                Text("SHA-256")
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
                Text(plugin.digest)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.vertical, Theme.Spacing.xxl)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let repository = plugin.manifest.repository, let url = URL(string: repository) {
                PluginCardDivider()
                Link("项目主页", destination: url)
                    .font(AppFont.font(.body))
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.vertical, Theme.Spacing.xxl)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let bugs = plugin.manifest.bugs, let url = URL(string: bugs) {
                PluginCardDivider()
                Link("反馈问题", destination: url)
                    .font(AppFont.font(.body))
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.vertical, Theme.Spacing.xxl)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func hostsLine(_ plugin: InstalledPlugin) -> String {
        let hosts = plugin.manifest.hosts ?? []
        if hosts.contains("*") { return "可访问任意网站" }
        if hosts.isEmpty { return "未声明可访问的网站" }
        return "可访问：\(hosts.joined(separator: "、"))"
    }

    private func legacyGrantedNames(_ plugin: InstalledPlugin) -> String {
        plugin.legacyGrants.map { platform in
            plugin.manifest.sources.first { $0.id == platform }?.name.localized ?? platform
        }.joined(separator: "、")
    }

    private func logsCard(_ plugin: InstalledPlugin) -> some View {
        let entries = Array((logStore.entriesByPlugin[plugin.id] ?? []).suffix(30).reversed())
        return PluginSectionCard(title: "日志") {
            if entries.isEmpty {
                Text("暂无记录")
                    .font(AppFont.font(.body))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.vertical, Theme.Spacing.xxl)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    if index > 0 { PluginCardDivider() }
                    VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                        Text("\(entry.date.formatted(date: .omitted, time: .standard)) \(entry.level)")
                            .font(AppFont.font(.caption))
                            .foregroundStyle(logLevelColor(entry.level))
                        Text(entry.message)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(6)
                            .textSelection(.enabled)
                    }
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.vertical, Theme.Spacing.md)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func logLevelColor(_ level: String) -> Color {
        switch level {
        case "error": return .red
        case "warn": return .orange
        default: return .secondary
        }
    }

    private func dangerCard(_ plugin: InstalledPlugin) -> some View {
        PluginSectionCard(title: nil) {
            Button(role: .destructive) {
                showClearConfirm = true
            } label: {
                Text("清除插件数据")
                    .font(AppFont.font(.body, weight: .semibold))
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.vertical, Theme.Spacing.xxl)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            PluginCardDivider()
            Button(role: .destructive) {
                showUninstallConfirm = true
            } label: {
                Text("卸载插件")
                    .font(AppFont.font(.body, weight: .semibold))
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.vertical, Theme.Spacing.xxl)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 动作

    @MainActor private func stageUpdate(_ plugin: InstalledPlugin, update: PluginIndex.Entry) async {
        isStagingUpdate = true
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
        isStagingUpdate = false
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
            switch request {
            case .staged(let staged):
                do {
                    let installed = try manager.install(staged)
                    manager.approve(installed.id, legacy: legacy)
                    FeedbackCenter.shared.show("已安装「\(installed.manifest.name.localized)」", kind: .success)
                } catch {
                    manager.discard(staged)
                    errorMessage = error.localizedDescription
                }
            case .installed(let plugin):
                manager.approve(plugin.id, legacy: legacy)
            }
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


/// 汽水插件详情页指纹填写块（宿主侧，插件清单无
/// settings 字段）：与设置页指纹页共用
/// QishuiFingerprintStore，保存即同步写入插件
/// storage `reportFingerprint`，两处填写互相同步。
private struct QishuiFingerprintCard: View {
    @State private var deviceID = QishuiFingerprintStore.deviceID
    @State private var installID = QishuiFingerprintStore.installID
    @State private var savedNote: String?
    @FocusState private var focused: Bool

    private var bothValid: Bool {
        QishuiFingerprintStore.isValid(deviceID)
            && QishuiFingerprintStore.isValid(installID)
    }

    var body: some View {
        PluginSectionCard(title: "汽水指纹") {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                field(title: "device_id", text: $deviceID)
                field(title: "install_id（iid）", text: $installID)
                Text("真机指纹由 PC 官方客户端抓包获取（device_id 与 install_id 各 16 位数字），手机端抓不了。未填写时听歌时长上报可能不入账。")
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let savedNote {
                    Text(savedNote)
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                }
                Button {
                    focused = false
                    let synced = QishuiFingerprintStore.save(
                        deviceID: deviceID, installID: installID)
                    savedNote = synced
                        ? "已保存并同步写入汽水插件。"
                        : "已保存到本机，插件启用后保存一次即同步。"
                    FeedbackCenter.shared.show("汽水指纹已保存", kind: .success)
                } label: {
                    Text("保存")
                        .font(AppFont.font(.body, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!bothValid)
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.vertical, Theme.Spacing.xxl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        #if os(iOS)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { focused = false }
            }
        }
        #endif
    }

    private func field(title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            HStack {
                Text(title)
                    .font(AppFont.font(.subheadline, weight: .medium))
                Spacer()
                Text("\(text.wrappedValue.count)/16")
                    .font(AppFont.font(.caption))
                    .foregroundStyle(
                        QishuiFingerprintStore.isValid(text.wrappedValue)
                            ? Theme.accent : .secondary)
            }
            TextField("16 位数字", text: text)
                .font(AppFont.font(.body))
                .autocorrectionDisabled()
                #if os(iOS)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                #endif
                .focused($focused)
                .padding(.horizontal, Theme.Spacing.md)
                .frame(minHeight: 44)
                .background(
                    Color.primary.opacity(0.06),
                    in: RoundedRectangle(
                        cornerRadius: Theme.Radius.standard,
                        style: .continuous))
                .onChange(of: text.wrappedValue) { _, newValue in
                    let cleaned = QishuiFingerprintStore.sanitized(newValue)
                    if cleaned != newValue {
                        text.wrappedValue = cleaned
                    }
                }
        }
    }
}
