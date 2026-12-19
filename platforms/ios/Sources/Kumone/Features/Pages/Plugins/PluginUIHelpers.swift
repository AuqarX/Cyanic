// PluginUIHelpers.swift
// Cyanic 插件管理界面（阶段2）：能力/权限文案与卡片组件。
// 形态照用户 2026-12-19 提供的 Coda 插件详情截图，样式走
// Cyanic 设置页同款卡片（settingsSection/settingsGroupCard 度量）。

import SwiftUI

/// 插件管理页共用的文案映射（能力 id、权限 id、状态、签名）。
enum PluginUIText {
    static func capabilityName(_ id: String) -> String {
        switch id {
        case "search@1": return "搜索"
        case "songs@1": return "歌曲信息"
        case "playback.audio@1": return "播放音源"
        case "lyrics@1": return "歌词"
        case "auth@1": return "登录"
        case "library@1": return "我的音乐"
        case "catalog@1": return "歌单、专辑与歌手"
        case "recommendations@1": return "推荐"
        case "explore@1": return "发现"
        case "mutations@1": return "收藏与编辑"
        case "covers@1": return "封面"
        case "reports@1": return "听歌上报"
        case "coda.home@1": return "首页"
        case "coda.charts@1": return "排行榜"
        case "coda.browse@1": return "浏览"
        case "coda.comments@1": return "评论"
        case "coda.cloud@1": return "云盘"
        case "coda.stats@1": return "听歌统计"
        case "coda.settingsSync@1": return "设置同步"
        default: return id
        }
    }

    /// 能力清单一句话（截图「平台与音源」卡片的说明行）。
    static func capabilitiesSummary(_ requires: [String]) -> String {
        requires.map { capabilityName($0) }.joined(separator: "、")
    }

    static func permissionName(_ id: String) -> String {
        switch id {
        case "net": return "访问网络"
        case "storage": return "在本机保存数据"
        case "secrets": return "在钥匙串保存登录凭证"
        case "files.pick": return "读取你选择的文件"
        case "ui.web": return "打开网页登录窗口"
        default: return id
        }
    }

    static func permissionIcon(_ id: String) -> String {
        switch id {
        case "net": return "network"
        case "storage": return "internaldrive"
        case "secrets": return "key"
        case "files.pick": return "doc"
        case "ui.web": return "globe"
        default: return "questionmark.circle"
        }
    }

    static func statusText(_ status: PluginManager.Status, approved: Bool) -> String {
        if !approved { return "未启用" }
        switch status {
        case .running: return "运行中"
        case .starting: return "启动中…"
        case .stopped: return "未运行"
        case .failed: return "加载失败"
        }
    }

    static func statusColor(_ status: PluginManager.Status, approved: Bool) -> Color {
        switch status {
        case .running: return .green
        case .starting: return .yellow
        case .stopped: return .secondary
        case .failed: return .red
        }
    }

    static func signatureText(_ plugin: InstalledPlugin) -> String {
        switch plugin.signatureState {
        case .unsigned: return "未签名"
        case .pinned: return "已签名（\(String((plugin.signedBy ?? "").prefix(12)))…）"
        case .mismatch: return "签名与首次安装不符"
        }
    }

    static func stagedSignatureText(_ staged: StagedPlugin) -> String {
        staged.signature == nil ? "未签名" : "已签名"
    }

    /// 插件来源的插件源名（origin 为 index 时），供详情「来源」行。
    static func originIndexName(_ plugin: InstalledPlugin) -> String? {
        if case .index(let index, _) = plugin.origin { return index }
        return nil
    }
}

/// 设置页同款分组卡：小号灰色段标题 + 圆角卡片。
struct PluginSectionCard<Content: View>: View {
    let title: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            if let title {
                Text(title)
                    .font(AppFont.font(.headline))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Spacing.xxl)
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.none) {
                content()
            }
            .background(cardFill, in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
        }
    }

    private var cardFill: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color.primary.opacity(0.05)
        #endif
    }
}

/// 卡片内「标签 … 值」行（版本/作者/签名等）。
struct PluginInfoRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(spacing: Theme.Spacing.md) {
            Text(label)
                .font(AppFont.font(.body))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: true, vertical: false)
            Text(value)
                .font(AppFont.font(.body))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, Theme.Spacing.page)
        .padding(.vertical, Theme.Spacing.xxl)
        .frame(minHeight: 52)
    }
}

/// 卡片内分隔线（与设置页行间分隔同缩进）。
struct PluginCardDivider: View {
    var body: some View {
        Divider().padding(.leading, Theme.Spacing.page)
    }
}

/// 权限确认请求：新装/更新的 staged 包，或已装但待确认的插件。
enum PluginApprovalRequest: Identifiable {
    case staged(StagedPlugin)
    case installed(InstalledPlugin)

    var id: String {
        switch self {
        case .staged(let staged): return "staged-\(staged.id.uuidString)"
        case .installed(let plugin): return "installed-\(plugin.id)-\(plugin.digest)"
        }
    }

    var manifest: PluginManifest {
        switch self {
        case .staged(let staged): return staged.manifest
        case .installed(let plugin): return plugin.manifest
        }
    }

    var digest: String {
        switch self {
        case .staged(let staged): return staged.digest
        case .installed(let plugin): return plugin.digest
        }
    }

    var signatureText: String {
        switch self {
        case .staged(let staged): return PluginUIText.stagedSignatureText(staged)
        case .installed(let plugin): return PluginUIText.signatureText(plugin)
        }
    }

    var isUpdate: Bool {
        switch self {
        case .staged(let staged): return staged.replacing != nil
        case .installed: return false
        }
    }

    /// 承接旧平台开关的初始值：既有 legacyGrants（新装为空）。
    var initialLegacyGrants: [String] {
        switch self {
        case .staged(let staged): return staged.replacing?.legacyGrants ?? []
        case .installed(let plugin): return plugin.legacyGrants
        }
    }

    /// 「仅安装，暂不启用」只在安装模式且旧版未曾批准时出现。
    var showsInstallOnly: Bool {
        switch self {
        case .staged(let staged): return staged.replacing?.approvedDigest == nil
        case .installed: return false
        }
    }

    /// 确认页签名四态文案（与详情页三态不同，Coda 同款）。
    var approvalSignatureText: String {
        switch self {
        case .installed(let plugin):
            return PluginUIText.signatureText(plugin)
        case .staged(let staged):
            let pinned = staged.replacing?.pinnedKey
            guard let signature = staged.signature else {
                return pinned == nil ? "未签名" : "签名缺失"
            }
            let key = String(signature.publicKey.prefix(12))
            if let pinned {
                return pinned == signature.publicKey
                    ? "与已安装版本同一作者（\(key)…）"
                    : "作者密钥已变化"
            }
            return "已签名，首次记录作者密钥（\(key)…）"
        }
    }
}
