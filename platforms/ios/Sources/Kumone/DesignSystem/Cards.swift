import SwiftUI

// MARK: - Cover card (playlists / albums)

struct CoverCard: View {
    let coverURL: URL?
    let title: String
    var subtitle: String?
    var playCount: Int = 0
    var size: CGFloat = Theme.Layout.cardSize
    var onPlay: (() -> Void)?
    let onOpen: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                ZStack(alignment: .bottomLeading) {
                    CachedAsyncImage(url: coverURL)
                        .frame(width: size, height: size)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                        )
                    if playCount > 0 {
                        PlayCountBadge(count: playCount)
                            .padding(Theme.Spacing.sm)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    }
                    if let onPlay {
                        PlayOverlayButton(visible: isHovering, action: onPlay)
                            .padding(Theme.Spacing.md)
                    }
                }
                .frame(width: size, height: size)

                Text(title)
                    .font(AppFont.font(size: 13, weight: .medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(AppFont.font(size: 11))
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: size, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.interactiveCard)
        .onHover { isHovering = $0 }
    }
}

// MARK: - Artist card (circular)

struct ArtistCard: View {
    let artist: ArtistSummary
    var size: CGFloat = 128
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            VStack(spacing: Theme.Spacing.lg) {
                CachedAsyncImage(url: artist.picUrl?.resizedImageURL(256))
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                Text(artist.name)
                    .font(AppFont.font(size: 13, weight: .medium))
                    .lineLimit(1)
                    .foregroundStyle(.primary)
            }
            .frame(width: size + 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.interactiveCard)
    }
}

// MARK: - Horizontal shelf

/// A horizontal scroll section whose track reaches the column edges;
/// the resting inset lives inside the HStack (kaset's slide-under trick).
struct Shelf<Content: View>: View {
    let title: LocalizedStringKey
    /// 标题旁副文案（build127 搜索数量行）；默认 nil
    /// 不影响既有调用方。
    var subtitle: String?
    var seeAll: (() -> Void)?
    var spacing: CGFloat = 16
    /// Height of one row of cards.
    ///
    /// Supplying it lets the shelf build its cards lazily, which matters more
    /// than it sounds: a plain `HStack` instantiates every card in the shelf and
    /// keeps it in the responder tree, so hit testing walks all of them on every
    /// frame of a *vertical* scroll — including the ones scrolled off the side
    /// and never seen. Measured at roughly half the cost of scrolling the home
    /// page. It has to be stated rather than measured because a `LazyHStack`
    /// reports no height until something has been scrolled into view, which
    /// leaves the enclosing horizontal ScrollView with nothing to lay out
    /// against and collapses the whole page.
    var rowHeight: CGFloat?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            SectionHeader(title: title, subtitle: subtitle, action: seeAll)
                .padding(.horizontal, Theme.Layout.contentInset)
            ScrollView(.horizontal, showsIndicators: false) {
                cards
                    .padding(.vertical, Theme.Spacing.sm)
            }
            .compatScrollClipDisabled()
        }
    }

    private var edgeInset: some View {
        Color.clear.frame(width: max(0, Theme.Layout.contentInset - spacing), height: 1)
    }

    @ViewBuilder
    private var cards: some View {
        if let rowHeight {
            LazyHStack(alignment: .top, spacing: spacing) {
                edgeInset
                content()
                edgeInset
            }
            .frame(height: rowHeight)
        } else {
            HStack(alignment: .top, spacing: spacing) {
                edgeInset
                content()
                edgeInset
            }
        }
    }
}

// MARK: - Adaptive card grid

/// Set by `CardGrid` on compact iOS so cards fill their (even) column instead
/// of staying a fixed 160pt — which on narrow iPhones only fit one per row.
private struct FlexibleCardWidthKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var flexibleCardWidth: Bool {
        get { self[FlexibleCardWidthKey.self] }
        set { self[FlexibleCardWidthKey.self] = newValue }
    }
}

struct CardGrid<Content: View>: View {
    var minWidth: CGFloat = Theme.Layout.cardSize
    @ViewBuilder var content: () -> Content

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private var isCompact: Bool { horizontalSizeClass == .compact }
    #else
    private var isCompact: Bool { false }
    #endif

    private var columns: [GridItem] {
        isCompact
            ? [GridItem(.flexible(), spacing: Theme.Spacing.page, alignment: .top),
               GridItem(.flexible(), spacing: Theme.Spacing.page, alignment: .top)]
            : [GridItem(.adaptive(minimum: minWidth, maximum: minWidth + 40),
                        spacing: Theme.Spacing.section, alignment: .top)]
    }

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: isCompact ? 20 : 24) {
            content()
        }
        .environment(\.flexibleCardWidth, isCompact)
    }
}

// MARK: - Error / empty states

struct ErrorStateView: View {
    let message: String
    let retry: () -> Void

    @State private var showsDiagnostics = false

    /// 人话映射（#137 A23）：原始报错（NSError 英文文案、
    /// HTTP 状态码、解码错误等技术文本）不直显给用户，
    /// 按类别映射成人话；已是中文短句的业务文案原样
    /// 显示。原始文案收进「诊断信息」折叠区保留，
    /// 反馈问题时可展开复制。
    private var presentation: (text: String, diagnostics: String?) {
        Self.friendlyPresentation(for: message)
    }

    static func friendlyPresentation(for raw: String) -> (text: String, diagnostics: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return ("出了点小问题，请稍后再试", nil)
        }
        if isAlreadyFriendly(trimmed) {
            return (trimmed, nil)
        }
        return (friendlyText(for: trimmed), trimmed)
    }

    /// 已是人话的判据：含中文、不带技术标记、长度适中。
    /// 业务层自写的中文提示（如「歌单不存在」）走此路
    /// 原样呈现，不被映射吞掉。
    private static func isAlreadyFriendly(_ text: String) -> Bool {
        let hasCJK = text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(Int(scalar.value))
        }
        guard hasCJK, text.count <= 60 else { return false }
        let technicalMarkers = [
            "Error Domain", "Code=", "NSURLError", "DecodingError",
            "HTTP ", "http://", "https://", "The operation",
            "The request", "The data", "A server", "cannot be",
        ]
        return !technicalMarkers.contains { text.contains($0) }
    }

    private static func friendlyText(for raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("timed out") || lower.contains("timeout")
            || lower.contains("-1001") || raw.contains("超时") {
            return "网络响应有点慢，请稍后再试"
        }
        if lower.contains("not connected") || lower.contains("offline")
            || lower.contains("-1009") || lower.contains("-1005")
            || lower.contains("-1004") || lower.contains("-1003")
            || lower.contains("network connection was lost")
            || lower.contains("could not connect") || lower.contains("cannot connect")
            || lower.contains("could not be found")
            || raw.contains("无网络") || raw.contains("断网") {
            return "网络好像断开了，请检查连接后重试"
        }
        if lower.contains("401") || lower.contains("403")
            || lower.contains("unauthorized") || lower.contains("forbidden")
            || raw.contains("登录") && (raw.contains("失效") || raw.contains("过期")) {
            return "登录状态可能已失效，请重新登录后再试"
        }
        if lower.contains("404") || lower.contains("not found") {
            return "暂时找不到这份内容"
        }
        if lower.contains("429") || raw.contains("405")
            || lower.contains("too many") || raw.contains("繁忙") {
            return "请求有点频繁，请稍等一会儿再试"
        }
        if lower.contains("500") || lower.contains("502")
            || lower.contains("503") || lower.contains("504")
            || lower.contains("server error") {
            return "服务暂时繁忙，请稍后再试"
        }
        if lower.contains("decoding") || lower.contains("data couldn")
            || lower.contains("couldn't be read")
            || lower.contains("invalid") && lower.contains("response") {
            return "内容读取出了点问题，请稍后再试"
        }
        if lower.contains("cancelled") || lower.contains("canceled") {
            return "加载已中断，请重试"
        }
        return "出了点小问题，请稍后再试"
    }

    var body: some View {
        VStack(spacing: Theme.Spacing.xl) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 40))
                .foregroundStyle(.tertiary)
            Text("加载失败").font(AppFont.font(.headline))
            Text(presentation.text)
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("重试", action: retry)
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
            if let diagnostics = presentation.diagnostics {
                DisclosureGroup(isExpanded: $showsDiagnostics) {
                    Text(diagnostics)
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, Theme.Spacing.sm)
                } label: {
                    Text("诊断信息")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: 320)
                .padding(.top, Theme.Spacing.xs)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }
}

/// 无插件空态（阶段4）：网易云/QQ 内容只由插件供数，
/// 插件未启用时各页统一呈现此态——说明原因并给
/// 「去插件管理」入口，不报网络错误、不拿缓存冒充
/// 可用。按钮经 openPluginManager 环境动作打开
/// 插件管理（IOSMainWindow 注入）。
struct PlatformUnavailableView: View {
    let platformName: String
    @Environment(\.openPluginManager) private var openPluginManager

    var body: some View {
        VStack(spacing: Theme.Spacing.xl) {
            Image(systemName: "puzzlepiece.extension")
                .font(.system(size: 40))
                .foregroundStyle(.tertiary)
            Text("\(platformName)插件未启用")
                .font(AppFont.font(.headline))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text("\(platformName)的内容由插件提供，启用插件后这里会显示推荐与资料。")
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("去插件管理") { openPluginManager() }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .frame(minHeight: 44)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, Theme.Spacing.wide)
    }
}

struct EmptyStateView: View {
    let icon: String
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey?

    var body: some View {
        VStack(spacing: Theme.Spacing.xl) {
            Image(systemName: icon)
                .font(.system(size: 40))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(AppFont.font(.headline))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let subtitle {
                Text(subtitle)
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, Theme.Spacing.wide)
    }
}

#if os(iOS)
/// Beans-style surface used by the migrated iOS profile/settings pages.
///
/// 列表卡片静态化（fix223 F8）：原走 compatGlass
/// 液态玻璃，滚动时每卡逐帧采样背后内容合成。
/// 现改静态实色面（与 SettingsCard 同口径的
/// primary 4.5% 实色填充，零采样成本），玻璃只
/// 留顶栏/底栏/迷你栏等悬浮面；静态壁纸下与
/// 玻璃压平同口径透空（壁纸透出、描边与投影
/// 定义卡面）。描边与投影保留，卡面观感连续。
struct MouGlassCard<Content: View>: View {
    var cornerRadius: CGFloat = Theme.Radius.sheet
    var padding: CGFloat = 16
    @ViewBuilder var content: () -> Content

    private var wallpaper = BackgroundImageStore.shared

    private var staticFill: Color {
        wallpaper.appWallpaperActive
            ? Color.clear
            : Color.primary.opacity(0.045)
    }

    var body: some View {
        content()
            .padding(padding)
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(staticFill)
            }
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.8)
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.10), radius: 12, y: 5)
    }
}
#endif

// MARK: - Settings card

/// 设置页统一卡片：可选标题 + 内容，圆角、细描边和极轻投影，
/// 让主设置页和各个子设置页共享同一套简洁的视觉语言。
struct SettingsCard<Content: View>: View {
    var title: String?
    var icon: String?
    var spacing: CGFloat
    private let content: Content

    init(title: String? = nil,
         icon: String? = nil,
         spacing: CGFloat = 12,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
            if let title {
                HStack(spacing: Theme.Spacing.lg) {
                    if let icon {
                        Image(systemName: icon)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .frame(width: 26, height: 26)
                            .background(Theme.accent.opacity(0.13),
                                        in: RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                    }
                    Text(title)
                        .font(AppFont.font(.subheadline, weight: .semibold))
                        .foregroundStyle(.primary)
                }
            }
            VStack(alignment: .leading, spacing: spacing) {
                content
            }
        }
        .padding(Theme.Spacing.page)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8)
        }
        .shadow(color: .black.opacity(0.03), radius: 8, y: 3)
    }
}
