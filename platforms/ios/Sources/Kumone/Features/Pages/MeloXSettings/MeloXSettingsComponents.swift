import SwiftUI

#if os(iOS)
/// MeloX 歌词设置页脚手架：MeloX 原生 Form 分组在 Echo 中以
/// settingsGroupCard 同款卡片等价呈现（见 MeloXSettingsCard），
/// 容器度量对齐 MeloX 设置主页（SettingsView / SettingsHomeComponents）：
/// 分区间距 32、水平边距 16、顶部 14、底部留白 88，二级页标题
/// inline、系统返回（无右上关闭钮，与 MeloX 二级页一致）。
struct MeloXSettingsScaffold<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                content()
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 88)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(
            Color(uiColor: .systemGroupedBackground)
                .ignoresSafeArea()
        )
        .tint(Theme.accent)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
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
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title)
                    .font(AppFont.font(.headline))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
            }
            VStack(alignment: .leading, spacing: 14) {
                content()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(uiColor: .secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 26, style: .continuous)
            )
            if let footer {
                footer
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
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
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title)
                    .font(AppFont.font(.headline))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
            }
            VStack(spacing: 0) {
                content()
            }
            .background(
                Color(uiColor: .secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 26, style: .continuous)
            )
            if let footerText {
                Text(footerText)
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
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
        HStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.title3.weight(.medium))
                .foregroundStyle(Theme.accent)
                .frame(width: 30)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(AppFont.font(.body, weight: .semibold))
                    .foregroundStyle(.primary)

                Text(subtitle)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .layoutPriority(1)

            Spacer(minLength: 8)

            Image(systemName: "chevron.forward")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 13)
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
        HStack(spacing: 8) {
            Label(title, systemImage: systemImage)
            Spacer(minLength: 8)
            Image(systemName: "chevron.forward")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .frame(minHeight: 44)
        .contentShape(.rect)
    }
}
#endif
