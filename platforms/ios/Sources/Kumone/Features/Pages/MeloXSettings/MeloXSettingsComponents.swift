import SwiftUI

#if os(iOS)
/// MeloX 歌词设置页脚手架：MeloX 原生 Form 分组在 Echo 中以
/// settingsGroupCard 同款卡片等价呈现（见 MeloXSettingsCard），
/// 容器度量对齐 MeloX 设置主页（SettingsView / SettingsHomeComponents）：
/// 分区间距 32、水平边距 16、顶部 14、底部留白随搜索条有无取 88/24，二级页标题
/// inline、系统返回（无右上关闭钮，与 MeloX 二级页一致）。
struct MeloXSettingsScaffold<Content: View>: View {
    let title: LocalizedStringKey
    /// F6-02：三张 MeloX 根页（歌词/系统歌词/悬浮
    /// 歌词）传入搜索词绑定，底部常驻与通用二级页
    /// 同款的悬浮搜索条，88pt 底距转为搜索条避让
    /// （不再是死白）；未传的深层子页底距收为 24。
    var searchQuery: Binding<String>? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.huge) {
                content()
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.top, Theme.Spacing.xxl)
            .padding(.bottom, searchQuery == nil ? 24 : 88)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(
            Color(uiColor: .systemGroupedBackground)
                .ignoresSafeArea()
        )
        .tint(Theme.accent)
        .overlay(alignment: .bottom) {
            if let searchQuery {
                SettingsFloatingSearchBar(query: searchQuery)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// F6-02：MeloX 根页搜索过滤——关键词串（已解析的
/// 本地化标题/控件名拼接）包含查询词即命中，空
/// 查询恒命中，与通用二级页的组级过滤同口径。
func meloXSettingsMatches(query: String, keywords: String) -> Bool {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return true }
    return keywords.lowercased().contains(trimmed.lowercased())
}

/// 搜索无命中时的空文案，与通用二级页同文案同样式。
struct MeloXSettingsNoMatchText: View {
    var body: some View {
        Text("没有找到匹配的设置项")
            .font(AppFont.font(.subheadline))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.top, 40)
    }
}

/// MeloX Form Section 的等价卡片：分段标题 .headline 次级色、
/// 水平内缩 14（MeloX SettingsHomeSectionCard），卡片圆角 26
/// 连续、次级分组底色（与 Echo settingsGroupCard 对齐后的度量一致），
/// 页脚为 .footnote 次级色说明文字。组内控件纵向间距 14、
/// 内边距水平 18 / 垂直 16。
struct MeloXSettingsCard<Content: View>: View {
    let title: LocalizedStringKey?
    let footer: AnyView?
    @ViewBuilder var content: () -> Content

    init(
        title: LocalizedStringKey? = nil,
        footerText: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.footer = footerText.map { text in
            AnyView(Text(text))
        }
        self.content = content
    }

    init<Footer: View>(
        title: LocalizedStringKey? = nil,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder footer: @escaping () -> Footer
    ) {
        self.title = title
        self.footer = AnyView(footer())
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            if let title {
                Text(title)
                    .font(AppFont.font(.headline))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Spacing.xxl)
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
                content()
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.vertical, Theme.Spacing.page)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(uiColor: .secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous)
            )
            if let footer {
                footer
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Theme.Spacing.xxl)
            }
        }
    }
}

/// 无内边距的行列表卡片（导航行整行铺满）：用于歌词设置主页的
/// 四个子页入口，行度量对齐 MeloX SettingsHomeSectionCard
/// （行高 ≥68、水平 18、垂直 13、分隔线左缩 58）。
struct MeloXSettingsListCard<Content: View>: View {
    let title: LocalizedStringKey?
    let footerText: String?
    @ViewBuilder var content: () -> Content

    init(
        title: LocalizedStringKey? = nil,
        footerText: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.footerText = footerText
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            if let title {
                Text(title)
                    .font(AppFont.font(.headline))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Spacing.xxl)
            }
            VStack(spacing: Theme.Spacing.none) {
                content()
            }
            .background(
                Color(uiColor: .secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous)
            )
            if let footerText {
                Text(footerText)
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Theme.Spacing.xxl)
            }
        }
    }
}

/// 列表卡片内的分隔线（左缩 58，与 MeloX 主页行分隔线一致）。
struct MeloXSettingsRowDivider: View {
    var body: some View {
        Divider()
            .padding(.leading, 58)
    }
}

/// 导航行：图标 .title3 medium、宽 30、Echo 强调色（不跟随
/// MeloX 红色 tint），标题 .body semibold，副标题 .caption，
/// 右侧 chevron .caption semibold（MeloX SettingsHomeSectionCard 行）。
struct MeloXSettingsNavRowLabel: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let systemImage: String

    var body: some View {
        HStack(spacing: Theme.Spacing.xxl) {
            Image(systemName: systemImage)
                .font(.title3.weight(.medium))
                .foregroundStyle(Theme.accent)
                .frame(width: 30)

            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(title)
                    .font(AppFont.font(.body, weight: .semibold))
                    .foregroundStyle(.primary)

                Text(subtitle)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .layoutPriority(1)

            Spacer(minLength: Theme.Spacing.md)

            Image(systemName: "chevron.forward")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, Theme.Spacing.page)
        .padding(.vertical, Theme.Spacing.xxl)
        .frame(minHeight: 68)
        .contentShape(.rect)
    }
}

/// 控件卡片内的链接行：MeloX Form 中 NavigationLink 行的等价呈现
/// （Label + 右侧 chevron，行高 ≥44）。
struct MeloXSettingsLinkRowLabel: View {
    let title: LocalizedStringKey
    let systemImage: String

    var body: some View {
        HStack(spacing: Theme.Spacing.md) {
            Label(title, systemImage: systemImage)
            Spacer(minLength: Theme.Spacing.md)
            Image(systemName: "chevron.forward")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .frame(minHeight: 44)
        .contentShape(.rect)
    }
}
#endif
