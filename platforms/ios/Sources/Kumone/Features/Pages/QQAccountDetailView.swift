#if os(iOS)
import SwiftUI

/// QQ 账号详情页（fix173 重做，fix211 按 v3 定版
/// 删沉浸头黑卡改浅色纵排）：160pt 头像居中 +
/// 官方四格统计 + 听歌数据（SoundPower 今日/累计/
/// 等级）+ 关注与粉丝（官方 RelationList 分页，
/// 分类条换液态玻璃滑块）+ 我的歌单。数据全部走
/// 宿主官方读侧（QQDurationReporter），取不到显示
/// 「—」不编数。
/// 官方关注页的小组/话题两 tab 无公开接口证据，
/// 不做假入口（能力缺口见 fix173 报告）。
struct QQAccountDetailView: View {
    let initialSection: ProviderProfileSection

    @Environment(QQMusicSessionStore.self) private var qqMusic
    @ObservedObject private var pluginManager = PluginManager.shared
    @State private var relationTab: RelationTab = .singers
    @State private var relationStates: [RelationTab: RelationState] = [:]
    @State private var isRefreshing = false

    private enum RelationTab: String, CaseIterable, Identifiable {
        case singers, friends, users, fans
        var id: String { rawValue }
        var title: String {
            switch self {
            case .singers: return "歌手"
            case .friends: return "好友"
            case .users: return "用户"
            case .fans: return "粉丝"
            }
        }
        var kind: QQDurationReporter.QQRelationKind {
            switch self {
            case .singers: return .singers
            case .friends: return .friends
            case .users: return .users
            case .fans: return .fans
            }
        }
    }

    private struct RelationState {
        var entries: [QQDurationReporter.QQRelationEntry] = []
        var total: Int?
        var nextFrom = 0
        var nextPos = ""
        var hasMore = true
        var settled = false
        var failed = false
        var loading = false
    }

    private var loggedIn: Bool { qqMusic.isLoggedIn }

    /// Official SoundPower level text (fix176): the
    /// official title wins, level 0 (S0) renders like
    /// any other tier, and the plugin level only fills
    /// in when the official read returned no level.
    private var officialLevelText: String? {
        if let name = qqMusic.officialLevelName, !name.isEmpty {
            return name
        }
        if let level = qqMusic.officialLevel {
            return "Lv.\(level)"
        }
        return qqMusic.level > 0 ? "Lv.\(qqMusic.level)" : nil
    }

    /// Header cumulative stat (fix176): whole hours at
    /// an hour or more, minutes below that, seconds
    /// under a minute — a real total never renders
    /// as "0小时"/"0分钟" (review fix).
    private var totalStat: (value: Int?, suffix: String?) {
        guard let total = qqMusic.officialTotalSeconds else {
            return (nil, nil)
        }
        if total >= 3_600 {
            return (total / 3_600, "小时")
        }
        if total >= 60 {
            return (total / 60, "分钟")
        }
        return (total, "秒")
    }

    /// Weekly rank row value (fix176): this week's top
    /// track with its count; the weekly report count
    /// stands in when the rank leg returned no rows.
    private var rankSummaryText: String? {
        if let title = qqMusic.officialRankTopTitle, !title.isEmpty {
            if let count = qqMusic.officialRankTopCount {
                return "\(title) · \(count)次"
            }
            return title
        }
        if let count = qqMusic.officialReportWeekCount {
            return "本周 \(count) 首"
        }
        return nil
    }

    /// Weekly report row value (fix176): this week's
    /// official listening duration. The report ledger
    /// settles daily, so when today's realtime figure
    /// already exceeds the settled week total the row
    /// says today is not in yet instead of looking
    /// contradictory (fix178).
    private var reportSummaryText: String? {
        guard let week = qqMusic.officialReportWeekSeconds else { return nil }
        if let today = qqMusic.officialTodaySeconds, today > week {
            return "本周 \(Self.durationText(week))（不含今日）"
        }
        return "本周 \(Self.durationText(week))"
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                    if loggedIn {
                        headerCard(proxy: proxy)
                        listeningCard
                            .id("listening")
                        relationsCard
                            .id("relations")
                        PlatformAccountPlaylists(platform: .tx)
                            .id("playlists")
                    } else if PluginLoginRouting.isPluginManaged(.tx) {
                        EmptyStateView(
                            icon: "person.crop.circle.badge.plus",
                            title: "尚未登录 QQ 音乐",
                            subtitle: "返回「我的」页登录后查看账号资料")
                            .frame(minHeight: 320)
                    } else {
                        VStack(spacing: Theme.Spacing.xxl) {
                            EmptyStateView(
                                icon: "puzzlepiece.extension",
                                title: "QQ 音乐插件未启用",
                                subtitle: "启用插件后可查看账号资料")
                                .frame(minHeight: 260)
                            NavigationLink(value: Destination.pluginManager) {
                                Text("去插件管理")
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    PlayerClearanceSpacer()
                }
                .padding(.vertical, Theme.Spacing.page)
            }
            .navigationTitle("QQ 音乐账号")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                await refresh()
                scrollToInitialSection(proxy)
                // 歌单货架自带加载任务、晚于本页 refresh
                // 落地时分区高度才定型，歌单分区初始定位
                // 再对一次（fix211）。
                if initialSection == .playlists {
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled else { return }
                    scrollToInitialSection(proxy)
                }
            }
            .refreshable { await refresh() }
        }
    }

    /// 分类切换统一入口（fix211）：玻璃滑块、内四格
    /// 与初始分区都经此切 tab 并触发该分类加载（原
    /// Picker onChange 的加载触发随控件替换一并收口
    /// 到这里，数据层零改动）。
    private func selectRelationTab(_ tab: RelationTab) {
        relationTab = tab
        Task { await loadRelations(tab, reset: false) }
    }

    private func scrollToInitialSection(_ proxy: ScrollViewProxy) {
        switch initialSection {
        case .follows:
            selectRelationTab(.singers)
            withAnimation { proxy.scrollTo("relations", anchor: .top) }
        case .fans:
            selectRelationTab(.fans)
            withAnimation { proxy.scrollTo("relations", anchor: .top) }
        case .listening:
            withAnimation { proxy.scrollTo("listening", anchor: .top) }
        case .playlists:
            withAnimation { proxy.scrollTo("playlists", anchor: .top) }
        case .overview:
            break
        }
    }

    // MARK: - Header

    /// fix211 按 v3 定版：删沉浸头黑卡，浅色底纵排
    /// ——160pt 头像居中、名称 + 音响力等级徽章并排
    /// （徽章与听歌数据行共用 officialLevelText 同一
    /// 来源）、平台名、会员行、四格卡原位置。
    private func headerCard(proxy: ScrollViewProxy) -> some View {
        VStack(spacing: Theme.Spacing.page) {
            VStack(spacing: Theme.Spacing.md) {
                CachedAsyncImage(url: qqMusic.avatarURL?.resizedImageURL(768)) {
                    PlatformMarkPlaceholder(platform: .tx, size: 160)
                }
                .frame(width: 160, height: 160)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 1))
                HStack(spacing: Theme.Spacing.sm) {
                    Text(qqMusic.profileName ?? "QQ 音乐用户")
                        .font(AppFont.font(size: 26, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let levelText = officialLevelText {
                        Text(levelText)
                            .font(AppFont.font(size: 12, weight: .bold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, Theme.Spacing.md)
                            .padding(.vertical, Theme.Spacing.xs)
                            .background(Color.primary.opacity(0.08), in: Capsule())
                    }
                }
                Text("QQ 音乐 · 已登录")
                    .font(AppFont.font(size: 13))
                    .foregroundStyle(.secondary)
                if let badge = OfficialMembershipBadge.qq(
                    name: qqMusic.vipLabel,
                    isMember: qqMusic.isVIP == true,
                    level: qqMusic.level > 0 ? qqMusic.level : nil) {
                    ProfileCardMembershipBadge(badge: badge)
                } else if qqMusic.isVIP == false {
                    Text("非会员")
                        .font(AppFont.font(size: 12.5))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, Theme.Spacing.md)

            HStack(spacing: Theme.Spacing.none) {
                statCell(label: "关注", value: qqMusic.follows) {
                    selectRelationTab(.singers)
                    withAnimation { proxy.scrollTo("relations", anchor: .top) }
                }
                statDivider
                statCell(label: "粉丝", value: qqMusic.fans) {
                    selectRelationTab(.fans)
                    withAnimation { proxy.scrollTo("relations", anchor: .top) }
                }
                statDivider
                statCell(
                    // fix191：今日下限兜底时格标改「今日时长」，
                    // 不冒充终身累计。
                    label: qqMusic.officialTotalIsTodayFloor ? "今日时长" : "听歌时长",
                    value: totalStat.value,
                    suffix: totalStat.suffix) {
                    withAnimation { proxy.scrollTo("listening", anchor: .top) }
                }
                statDivider
                statCell(label: "今日有效", value: qqMusic.officialTodaySeconds.map { $0 / 60 }, suffix: "分钟") {
                    withAnimation { proxy.scrollTo("listening", anchor: .top) }
                }
            }
            .padding(.vertical, Theme.Spacing.lg)
            .cyanStaticSurface(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .padding(.horizontal, Theme.Spacing.page)
        }
    }

    private var statDivider: some View {
        Divider().frame(height: 36)
    }

    private func statCell(
        label: String, value: Int?, suffix: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: Theme.Spacing.sm) {
                Text(value.map { number in suffix.map { "\(number)\($0)" } ?? "\(number)" } ?? "—")
                    .font(AppFont.font(size: 18, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(label)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(label) \(value.map(String.init) ?? "暂无数据")")
    }

    // MARK: - Listening data

    private var listeningCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.page) {
            SectionHeader(title: "听歌数据")
                .padding(.horizontal, Theme.Spacing.xxl)
            VStack(spacing: Theme.Spacing.none) {
                listeningRow(
                    icon: "clock.fill", title: "今日有效时长",
                    value: qqMusic.officialTodaySeconds.map { Self.durationText($0) })
                Divider().padding(.leading, Theme.Spacing.xxl)
                listeningRow(
                    icon: "hourglass", title: "累计听歌时长",
                    value: qqMusic.officialTotalSeconds.map {
                        // fix191：年报腿未取到终身累计时累计
                        // 只是今日下限，明示口径不冒充终身。
                        qqMusic.officialTotalIsTodayFloor
                            ? Self.durationText($0) + "（今日下限）"
                            : Self.durationText($0)
                    })
                Divider().padding(.leading, Theme.Spacing.xxl)
                listeningRow(
                    icon: "waveform.path.ecg", title: "音响力等级",
                    value: officialLevelText)
                Divider().padding(.leading, Theme.Spacing.xxl)
                NavigationLink(value: Destination.listeningRank(.tx)) {
                    listeningRowContent(
                        icon: "chart.bar.fill", title: "听歌排行",
                        value: rankSummaryText, showsChevron: true)
                }
                .buttonStyle(.plain)
                Divider().padding(.leading, Theme.Spacing.xxl)
                NavigationLink(value: Destination.listeningReport) {
                    listeningRowContent(
                        icon: "doc.text.fill", title: "听歌报告",
                        value: reportSummaryText, showsChevron: true)
                }
                .buttonStyle(.plain)
            }
            .cyanStaticSurface(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .padding(.horizontal, Theme.Spacing.page)
        }
    }

    private func listeningRow(icon: String, title: String, value: String?) -> some View {
        listeningRowContent(icon: icon, title: title, value: value, showsChevron: false)
    }

    private func listeningRowContent(
        icon: String, title: String, value: String?, showsChevron: Bool
    ) -> some View {
        HStack(spacing: Theme.Spacing.xl) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 24)
            Text(title)
                .font(AppFont.font(.body))
                .foregroundStyle(.primary)
            Spacer()
            Text(value ?? "—")
                .font(AppFont.font(.body, weight: .semibold, design: .rounded))
                .foregroundStyle(value == nil ? .secondary : .primary)
                .lineLimit(1)
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, Theme.Spacing.xxl)
        .padding(.vertical, Theme.Spacing.lg)
        .contentShape(Rectangle())
    }

    private static func durationText(_ seconds: Int) -> String {
        if seconds >= 3_600 {
            let hours = seconds / 3_600
            let minutes = (seconds % 3_600) / 60
            return minutes > 0 ? "\(hours) 小时 \(minutes) 分" : "\(hours) 小时"
        }
        if seconds >= 60 { return "\(seconds / 60) 分钟" }
        return "\(seconds) 秒"
    }

    // MARK: - Relations

    private var relationsCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.page) {
            SectionHeader(title: "关注与粉丝")
                .padding(.horizontal, Theme.Spacing.xxl)
            // fix211：分类条换液态玻璃滑块（可点按/
            // 横拖切换），四分类数据层零改动；计数以
            // 各分类列表接口 total 为准，未落地不显示。
            AccountGlassSegmentedControl(
                titles: RelationTab.allCases.map(\.title),
                counts: RelationTab.allCases.map { relationStates[$0]?.total },
                selection: Binding(
                    get: { RelationTab.allCases.firstIndex(of: relationTab) ?? 0 },
                    set: { index in
                        guard RelationTab.allCases.indices.contains(index) else { return }
                        selectRelationTab(RelationTab.allCases[index])
                    }))
                .padding(.horizontal, Theme.Spacing.page)
            relationList
        }
    }

    @ViewBuilder
    private var relationList: some View {
        let state = relationStates[relationTab] ?? RelationState()
        if !state.settled && state.entries.isEmpty {
            VStack(spacing: Theme.Spacing.xl) {
                ProgressView()
                Text("正在加载\(relationTab.title)…")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 180)
        } else if state.failed && state.entries.isEmpty {
            VStack(spacing: Theme.Spacing.xl) {
                EmptyStateView(
                    icon: "wifi.exclamationmark",
                    title: "\(relationTab.title)读取失败",
                    subtitle: "请检查网络后重试")
                    .frame(minHeight: 160)
                Button("重新加载") {
                    Task { await loadRelations(relationTab, reset: true) }
                }
                .buttonStyle(.borderedProminent)
            }
        } else if state.entries.isEmpty {
            EmptyStateView(
                icon: "person.2",
                title: "暂无\(relationTab.title)",
                subtitle: relationTab == .fans ? "有人关注你后会显示在这里" : "关注后会显示在这里")
                .frame(minHeight: 180)
        } else {
            LazyVStack(spacing: Theme.Spacing.none) {
                ForEach(state.entries) { entry in
                    relationRow(entry)
                    if entry.id != state.entries.last?.id {
                        Divider().padding(.leading, 76)
                    }
                }
                if state.hasMore {
                    HStack(spacing: Theme.Spacing.md) {
                        if state.loading { ProgressView() }
                        Text(state.loading ? "正在加载更多…" : "加载更多")
                            .font(AppFont.font(.subheadline))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .onAppear {
                        Task { await loadRelations(relationTab, reset: false) }
                    }
                }
            }
            .cyanStaticSurface(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .padding(.horizontal, Theme.Spacing.page)
        }
    }

    @ViewBuilder
    private func relationRow(_ entry: QQDurationReporter.QQRelationEntry) -> some View {
        let row = HStack(spacing: Theme.Spacing.xl) {
            CachedAsyncImage(url: entry.avatarURL?.resizedImageURL(160), maxPixelSize: 160) {
                Image(systemName: "person.crop.circle.fill")
                    .resizable().scaledToFit().foregroundStyle(.tertiary)
            }
            .frame(width: 48, height: 48)
            .clipShape(Circle())
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(entry.name)
                    .font(AppFont.font(.body, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let detail = entry.detail, !detail.isEmpty {
                    Text(detail)
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: Theme.Spacing.none)
            if entry.artistMID != nil {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, Theme.Spacing.xxl)
        .padding(.vertical, Theme.Spacing.lg)
        .contentShape(Rectangle())
        if let mid = entry.artistMID {
            NavigationLink(value: Destination.lxArtist(
                source: .tx, name: entry.name,
                avatarURL: entry.avatarURL, artistID: mid)) {
                row
            }
            .buttonStyle(.plain)
        } else {
            row
        }
    }

    // MARK: - Loading

    @MainActor
    private func refresh() async {
        guard loggedIn, !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await qqMusic.refreshProfile()
        await loadRelations(relationTab, reset: true)
    }

    @MainActor
    private func loadRelations(_ tab: RelationTab, reset: Bool) async {
        var state = relationStates[tab] ?? RelationState()
        if reset {
            state = RelationState()
        }
        guard !state.loading, state.hasMore || reset else {
            relationStates[tab] = state
            return
        }
        state.loading = true
        relationStates[tab] = state
        let pageSize = 30
        let page = await QQDurationReporter.shared.relationPage(
            kind: tab.kind, from: state.nextFrom, size: pageSize, pos: state.nextPos)
        guard !Task.isCancelled else {
            // 取消时复位加载标志（fix173 复核）：直接
            // 返回会让该 tab loading 永久为 true、
            // 续拉被守卫挡死。
            state.loading = false
            relationStates[tab] = state
            return
        }
        state.loading = false
        state.settled = true
        if let page {
            state.failed = false
            var seen = Set(state.entries.map(\.id))
            state.entries += page.entries.filter { seen.insert($0.id).inserted }
            state.total = page.total ?? state.total
            state.nextFrom += page.entries.count
            state.nextPos = page.nextPos
            state.hasMore = page.hasMore && !page.entries.isEmpty
        } else {
            state.failed = true
            state.hasMore = false
        }
        relationStates[tab] = state
    }
}
#endif
