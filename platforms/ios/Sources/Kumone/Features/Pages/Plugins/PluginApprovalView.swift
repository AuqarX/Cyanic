// PluginApprovalView.swift
// Cyanic 插件管理界面（阶段2）：权限确认 sheet。
// 形态与文案对齐 Coda 0.1.7 PluginApprovalView：安装/更新/启用
// 三种进入方式，决策三值（取消 / 仅安装 / 启用并承接勾选的旧平台）。
// 确认后宿主写入 approvedDigest（包内容变化后须重新确认）。

import SwiftUI

/// 权限确认的决策（Coda PluginApprovalView 的三值回调）。
enum PluginApprovalDecision {
    case cancel
    case installOnly
    case enable(legacy: [String])
}

struct PluginApprovalView: View {
    let request: PluginApprovalRequest
    let onDecision: (PluginApprovalDecision) -> Void

    @State private var legacySelection: Set<String>

    init(request: PluginApprovalRequest,
         onDecision: @escaping (PluginApprovalDecision) -> Void) {
        self.request = request
        self.onDecision = onDecision
        _legacySelection = State(initialValue: Set(request.initialLegacyGrants))
    }

    private var manifest: PluginManifest { request.manifest }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.huge) {
                    headerCard
                    sourcesCard
                    permissionsCard
                    if let legacy = manifest.legacy, !legacy.isEmpty {
                        legacyCard(legacy)
                    }
                    signatureCard
                }
                .padding(.horizontal, Theme.Spacing.page)
                .padding(.top, Theme.Spacing.xxl)
                .padding(.bottom, Theme.Spacing.huge)
            }
            .scrollIndicators(.hidden)
            .background(pageFill)
            .navigationTitle(request.isUpdate ? "更新插件" : "安装插件")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { onDecision(.cancel) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(mainButtonTitle) {
                        onDecision(.enable(legacy: Array(legacySelection).sorted()))
                    }
                    .font(AppFont.font(.body, weight: .semibold))
                }
            }
            .safeAreaInset(edge: .bottom) {
                if request.showsInstallOnly {
                    Button("仅安装，暂不启用") { onDecision(.installOnly) }
                        .font(AppFont.font(.body, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Theme.Spacing.md)
                        .background(.bar)
                }
            }
        }
    }

    private var mainButtonTitle: String {
        switch request {
        case .installed: return "启用"
        case .staged(let staged): return staged.replacing == nil ? "安装并启用" : "更新并启用"
        }
    }

    private var headerCard: some View {
        PluginSectionCard(title: nil) {
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                Text(manifest.name.localized)
                    .font(AppFont.font(.title3, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(versionAuthorLine)
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
                if let description = manifest.description?.localized, !description.isEmpty {
                    Text(description)
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if case .staged(let staged) = request, let replacing = staged.replacing {
                    Text("更新 \(replacing.manifest.version) → \(manifest.version)")
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                }
                if case .staged(let staged) = request {
                    Text(staged.origin.title)
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.vertical, Theme.Spacing.page)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var versionAuthorLine: String {
        var parts = [manifest.version]
        if let author = manifest.author, !author.isEmpty { parts.append(author) }
        return parts.joined(separator: " · ")
    }

    private var sourcesCard: some View {
        PluginSectionCard(title: "提供") {
            ForEach(Array(manifest.sources.enumerated()), id: \.element.id) { index, source in
                if index > 0 { PluginCardDivider() }
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                    Text("\(source.name.localized)（\(source.id)）")
                        .font(AppFont.font(.body, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(PluginUIText.capabilitiesSummary(source.requires))
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let notice = source.enableNotice?.localized, !notice.isEmpty {
                        Text(notice)
                            .font(AppFont.font(.footnote))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, Theme.Spacing.page)
                .padding(.vertical, Theme.Spacing.xxl)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var permissionsCard: some View {
        let permissions = manifest.permissions ?? []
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
                    Text(hostsLine)
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(hostsIsWildcard ? .orange : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, Theme.Spacing.page)
                        .padding(.vertical, Theme.Spacing.xxl)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var hostsIsWildcard: Bool { (manifest.hosts ?? []).contains("*") }

    private var hostsLine: String {
        let hosts = manifest.hosts ?? []
        if hosts.contains("*") { return "可访问任意网站" }
        if hosts.isEmpty { return "未声明可访问的网站" }
        return "可访问：\(hosts.joined(separator: "、"))"
    }

    private func legacyCard(_ legacy: [String: PluginManifest.Legacy]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            PluginSectionCard(title: "承接旧平台") {
                ForEach(Array(legacy.keys.sorted().enumerated()), id: \.element) { index, platform in
                    if index > 0 { PluginCardDivider() }
                    Toggle(isOn: legacyBinding(platform)) {
                        Text("交给它 \(sourceName(platform)) 已保存的登录")
                            .font(AppFont.font(.body))
                            .foregroundStyle(.primary)
                    }
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.vertical, Theme.Spacing.xxl)
                }
            }
            Text("打开后，插件可以读取 Cyanic 之前保存的该平台登录凭证，免去重新登录。凭证会交给插件的作者编写的代码处理。")
                .font(AppFont.font(.footnote))
                .foregroundStyle(.secondary)
                .padding(.horizontal, Theme.Spacing.xxl)
        }
    }

    private var signatureCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            PluginSectionCard(title: nil) {
                PluginInfoRow(label: "签名", value: request.approvalSignatureText)
                PluginCardDivider()
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                    Text("SHA-256")
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                    Text(request.digest)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, Theme.Spacing.page)
                .padding(.vertical, Theme.Spacing.xxl)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text("Cyanic 只确认插件内容与作者首次安装时一致，不代表插件安全或合法。")
                .font(AppFont.font(.footnote))
                .foregroundStyle(.secondary)
                .padding(.horizontal, Theme.Spacing.xxl)
        }
    }

    private func sourceName(_ platform: String) -> String {
        manifest.sources.first { $0.id == platform }?.name.localized ?? platform
    }

    private func legacyBinding(_ platform: String) -> Binding<Bool> {
        Binding(
            get: { legacySelection.contains(platform) },
            set: { enabled in
                if enabled { legacySelection.insert(platform) } else { legacySelection.remove(platform) }
            })
    }

    private var pageFill: Color {
        #if os(iOS)
        Color(uiColor: .systemGroupedBackground)
        #else
        Color.clear
        #endif
    }
}
