#if os(iOS)
import SwiftUI

/// QQ 账号详情页（fix173 重做，取代 Echo-Music 时代的
/// ProviderProfileStatusView 裸 List 页）：沉浸头 +
/// 官方四格统计 + 听歌数据（SoundPower 今日/累计/
/// 等级）+ 关注与粉丝（官方 RelationList 分页）+
/// 我的歌单。数据全部走宿主官方读侧
/// （QQDurationReporter），取不到显示「—」不编数。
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
            }
            .refreshable { await refresh() }
        }
    }

    private func scrollToInitialSection(_ proxy: ScrollViewProxy) {
        switch initialSection {
        case .follows:
            relationTab = .singers
            withAnimation { proxy.scrollTo("relations", anchor: .top) }
        case .fans:
            relationTab = .fans
            withAnimation { proxy.scrollTo("relations", anchor: .top) }
        case .listening:
            withAnimation { proxy.scrollTo("listening", anchor: .top) }
        case .overview:
            break
        }
    }

    // MARK: - Header

    private func headerCard(proxy: ScrollViewProxy) -> some View {
        ZStack(alignment: .bottomLeading) {
            headerBackground
            VStack(alignment: .leading, spacing: Theme.Spacing.page) {
                HStack(alignment: .center, spacing: Theme.Spacing.xxl) {
                    CachedAsyncImage(url: qqMusic.avatarURL?.resizedImageURL(384)) {
                        PlatformMarkPlaceholder(platform: .tx, size: 72)
                    }
                    .frame(width: 72, height: 72)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1))
                    VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                        HStack(spacing: Theme.Spacing.sm) {
                            Text(qqMusic.profileName ?? "QQ 音乐用户")
                                .font(AppFont.font(size: 19, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            if let levelText = officialLevelText {
                                Text(levelText)
                                    .font(AppFont.font(size: 11, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, Theme.Spacing.sm)
                                    .padding(.vertical, Theme.Spacing.micro)
                                    .background(.white.opacity(0.22), in: Capsule())
                            }
                        }
                        Text("QQ 音乐 · 已登录")
                            .font(AppFont.font(size: 12.5))
                            .foregroundStyle(.white.opacity(0.85))
                        if let badge = OfficialMembershipBadge.qq(
                            name: qqMusic.vipLabel,
                            isMember: qqMusic.isVIP == true,
                            level: qqMusic.level > 0 ? qqMusic.level : nil) {
                            ProfileCardMembershipBadge(badge: badge)
                        } else if qqMusic.isVIP == false {
                            Text("非会员")
                                .font(AppFont.font(size: 12))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                    }
                    Spacer(minLength: Theme.Spacing.none)
                }
                HStack(spacing: Theme.Spacing.none) {
                    statCell(label: "关注", value: qqMusic.follows) {
                        relationTab = .singers
                        withAnimation { proxy.scrollTo("relations", anchor: .top) }
                    }
                    statCell(label: "粉丝", value: qqMusic.fans) {
                        relationTab = .fans
                        withAnimation { proxy.scrollTo("relations", anchor: .top) }
                    }
                    statCell(
                        // fix191：今日下限兜底时格标改「今日时长」，
                        // 不冒充终身累计。
                        label: qqMusic.officialTotalIsTodayFloor ? "今日时长" : "听歌时长",
                        value: totalStat.value,
                        suffix: totalStat.suffix) {
                        withAnimation { proxy.scrollTo("listening", anchor: .top) }
                    }
                    statCell(label: "今日有效", value: qqMusic.officialTodaySeconds.map { $0 / 60 }, suffix: "分钟") {
                        withAnimation { proxy.scrollTo("listening", anchor: .top) }
                    }
                }
            }
            .padding(Theme.Spacing.page)
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .padding(.horizontal, Theme.Spacing.page)
    }

    private var headerBackground: some View {
        Group {
            if let background = qqMusic.officialBackgroundURL ?? qqMusic.avatarURL {
                CachedAsyncImage(url: background.resizedImageURL(1024), animated: false) {
                    Color.black.opacity(0.55)
                }
                .scaledToFill()
                .blur(radius: 18)
                .clipped()
                .overlay(Color.black.opacity(0.38))
            } else {
                Color.black.opacity(0.55)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 190)
    }

    private func statCell(
        label: String, value: Int?, suffix: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: Theme.Spacing.sm) {
                Text(value.map { number in suffix.map { "\(number)\($0)" } ?? "\(number)" } ?? "—")
                    .font(AppFont.font(size: 18, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(label)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.white.opacity(0.85))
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
            Picker("关系类型", selection: $relationTab) {
                ForEach(RelationTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, Theme.Spacing.page)
            .onChange(of: relationTab) { _, tab in
                Task { await loadRelations(tab, reset: false) }
            }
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
