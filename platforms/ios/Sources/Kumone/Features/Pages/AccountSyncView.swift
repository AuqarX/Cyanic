import SwiftUI

/// 分区卡面与设置页完全同口径（SettingsView.settingsCardFill /
/// settingsPageFill）：iOS 抬升的 secondarySystemGroupedBackground
/// 圆角 26 卡面、页面 systemGroupedBackground 打底，深浅色均成立；
/// macOS 卡面 primary 5% 透明、页面不打底。
private var accountCardFill: Color {
    #if os(iOS)
    Color(uiColor: .secondarySystemGroupedBackground)
    #else
    Color.primary.opacity(0.05)
    #endif
}

private var accountPageFill: Color {
    #if os(iOS)
    Color(uiColor: .systemGroupedBackground)
    #else
    Color.clear
    #endif
}

/// Cached: creating a RelativeDateTimeFormatter per render is wasteful;
/// the formatter is never mutated after creation.
private let sharedRelativeDateFormatter = RelativeDateTimeFormatter()

/// Optional account page. Login is deliberately isolated from LX source
/// management: it synchronises account metadata and listening history only.
struct AccountSyncView: View {
    @Environment(AccountStore.self) private var account
    @Environment(QQMusicSessionStore.self) private var qqMusic
    @State private var syncStore = ListeningSyncStore.shared

    /// 观察插件启停：平台行三态（已登录/未登录/
    /// 未启用）随插件在场即时翻转。
    @ObservedObject private var pluginManager = PluginManager.shared
    /// 插件登录呈现（非 nil 时走 PluginLoginSheet，
    /// 阶段4 唯一登录呈现）。
    @State private var pluginLoginTarget: PluginLoginTarget?
    /// 本页发起登录后武装：登录态翻转时才弹成功反馈，
    /// 冷启动 bootstrap 的翻转不误报。
    @State private var neteaseLoginArmed = false
    @State private var qqLoginArmed = false
    @State private var qishuiReportEnabled = QishuiDurationReporter.shared.isEnabled
    @State private var logoutTarget: LogoutTarget?

    /// 「平台账号」分区内各平台的退出登录确认目标。
    private enum LogoutTarget: String, Identifiable {
        case netease, qq, qishui

        var id: String { rawValue }

        var platformName: String {
            switch self {
            case .netease: return "网易云音乐"
            case .qq: return "QQ 音乐"
            case .qishui: return "汽水音乐"
            }
        }
    }
    @State private var isRefreshing = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.page) {
                sectionHeading("平台账号", detail: "各平台独立登录与管理")
                platformAccountsCard

                // fix211 精简：整页只剩「平台账号」与
                // 「听歌同步」两板块。同步选项（云端歌单
                // 选择入口）、各平台同步能力与账号说明
                // 块已删；云端歌单同步引擎与已加入歌单
                // 的更新检查保留（网易云经 refreshLibrary
                // 的镜像同步、QQ 经歌单货架打开时的
                // refreshMirrored），本页不再有选择入口。
                if account.isLoggedIn || qqMusic.isLoggedIn || OfficialCollectionsService.isLoggedIn(.qs) {
                    listeningSyncHeading
                    if account.isLoggedIn {
                        syncCard
                    }
                    if qqMusic.isLoggedIn {
                        qqSyncCard
                    }
                    if OfficialCollectionsService.isLoggedIn(.qs) {
                        qishuiSyncCard
                    }
                }

                PlayerClearanceSpacer()
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.top, Theme.Spacing.xl)
        }
        .background { accountPageFill.ignoresSafeArea() }
        .navigationTitle("账号同步")
        .toolbar {
            if account.isLoggedIn || qqMusic.isLoggedIn || OfficialCollectionsService.isLoggedIn(.qs) {
                #if os(iOS)
                ToolbarItem(placement: .navigationBarTrailing) { refreshToolbarButton }
                #else
                ToolbarItem(placement: .primaryAction) { refreshToolbarButton }
                #endif
            }
        }
        .task(id: "\(account.isLoggedIn)-\(qqMusic.isLoggedIn)-\(OfficialCollectionsService.isLoggedIn(.qs))") {
            if account.isLoggedIn || qqMusic.isLoggedIn || OfficialCollectionsService.isLoggedIn(.qs) { await refresh() }
        }
        // 登录成功反馈只在本页发起过登录时庆祝：冷启动
        // bootstrap 补齐登录态的翻转不误报。
        .onChange(of: account.isLoggedIn) { _, isLoggedIn in
            if isLoggedIn, neteaseLoginArmed {
                neteaseLoginArmed = false
                FeedbackCenter.shared.show("网易云音乐登录成功", kind: .success)
            }
        }
        .onChange(of: qqMusic.isLoggedIn) { _, isLoggedIn in
            if isLoggedIn, qqLoginArmed {
                qqLoginArmed = false
                FeedbackCenter.shared.show("QQ 音乐登录成功", kind: .success)
            }
        }
        .sheet(item: $pluginLoginTarget) { target in
            PluginLoginRouting.sheetContent(for: target)
        }
        .confirmationDialog(
            "退出登录",
            isPresented: Binding(
                get: { logoutTarget != nil },
                set: { if !$0 { logoutTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("退出登录", role: .destructive) { performLogout() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("退出\(logoutTarget?.platformName ?? "")账号后，本机保存的登录状态将被清除。")
        }
    }

    private func sectionHeading(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Text(title)
                .font(AppFont.font(.title3, weight: .semibold))
            Text(detail)
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
        }
        .padding(.top, Theme.Spacing.md)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var platformAccountsCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.none) {
            Label("平台账号同步", systemImage: "person.2.badge.key.fill")
                .font(AppFont.font(.headline))
                .foregroundStyle(Theme.accent)
                .padding(.bottom, Theme.Spacing.sm)

            Text("账号登录只同步资料、歌单和历史；播放仍由当前播放策略决定。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, Theme.Spacing.md)

            platformAccountRow(
                platformName: "网易云音乐",
                nickname: account.profile?.nickname,
                avatarURL: account.profile?.avatarUrl,
                platform: .wy,
                loggedInDetail: "已登录 · 账号资料已同步",
                loggedOutDetail: PluginLoginRouting.isPluginManaged(.netease)
                    ? "未登录 · 点击登录" : "未启用 · 去插件管理安装",
                pluginAvailable: PluginLoginRouting.isPluginManaged(.netease),
                isLoggedIn: account.isLoggedIn,
                login: { neteaseLoginArmed = true; presentLogin(for: .netease) },
                logoutTarget: .netease
            )
            Divider().padding(.leading, 52)
            platformAccountRow(
                platformName: "QQ 音乐",
                nickname: qqMusic.profileName,
                avatarURL: qqMusic.avatarURL,
                platform: .tx,
                loggedInDetail: "已登录 · 同步账号资料",
                loggedOutDetail: PluginLoginRouting.isPluginManaged(.qq)
                    ? "未登录 · 点击登录" : "未启用 · 去插件管理安装",
                pluginAvailable: PluginLoginRouting.isPluginManaged(.qq),
                isLoggedIn: qqMusic.isLoggedIn,
                login: { qqLoginArmed = true; presentLogin(for: .qq) },
                logoutTarget: .qq
            )
            Divider().padding(.leading, 52)
            platformAccountRow(
                platformName: "汽水音乐",
                nickname: pluginManager.platform(for: .qishui)?.sessionProfile?.nickname,
                avatarURL: pluginManager.platform(for: .qishui)?.sessionProfile?.avatarUrl,
                platform: .qs,
                loggedInDetail: "已登录 · 同步账号资料",
                loggedOutDetail: PluginLoginRouting.isPluginManaged(.qishui)
                    ? "未登录 · 点击登录" : "未启用 · 去插件管理安装",
                pluginAvailable: PluginLoginRouting.isPluginManaged(.qishui),
                isLoggedIn: OfficialCollectionsService.isLoggedIn(.qs),
                login: { presentLogin(for: .qishui) },
                logoutTarget: .qishui
            )
        }
        .padding(Theme.Spacing.page)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(accountCardFill, in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
    }

    /// 「平台账号」分区的单平台行（三态）：已登录显示
    /// 账号头像与昵称，行尾 ••• 菜单内有重新登录与
    /// 退出登录（退出走二次确认）；插件在场未登录
    /// 显示平台图标，点按打开插件登录；插件未启用
    /// 整行进插件管理。函数体先建行内容再按状态
    /// 返回，必须带 @ViewBuilder，否则不透明返回
    /// 类型无从推断（#63 编译失败）。
    @ViewBuilder
    private func platformAccountRow(
        platformName: String,
        nickname: String?,
        avatarURL: String?,
        platform: LXCatalogPlatform,
        loggedInDetail: String,
        loggedOutDetail: String,
        pluginAvailable: Bool,
        isLoggedIn: Bool,
        login: @escaping () -> Void,
        logoutTarget target: LogoutTarget
    ) -> some View {
        let displayName = (nickname?.isEmpty == false) ? nickname! : platformName
        let rowContent = HStack(spacing: Theme.Spacing.xl) {
            Group {
                if isLoggedIn, let avatarURL {
                    CachedAsyncImage(url: avatarURL.resizedImageURL(96)) {
                        PlatformMarkPlaceholder(platform: platform, size: 34)
                    }
                } else {
                    PlatformMarkPlaceholder(platform: platform, size: 34)
                }
            }
            .frame(width: 34, height: 34)
            .clipShape(Circle())

            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(isLoggedIn ? displayName : platformName)
                    .font(AppFont.font(.body, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(isLoggedIn ? "\(platformName) · \(loggedInDetail)" : loggedOutDetail)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Theme.Spacing.md)
            if isLoggedIn {
                Menu {
                    Button("重新登录") { login() }
                    Button("退出登录", role: .destructive) { logoutTarget = target }
                } label: {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("\(platformName)账号管理")
            } else {
                Image(systemName: "chevron.right")
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .padding(.vertical, Theme.Spacing.xl)

        // 未登录+插件在场整行是登录按钮；未启用整行
        // 进插件管理；已登录行不设整行点按，操作只
        // 走行尾 ••• 菜单（重新登录 / 退出登录）。
        if isLoggedIn {
            rowContent
                .accessibilityElement(children: .contain)
                .accessibilityLabel("\(platformName)，已登录，\(displayName)")
        } else if pluginAvailable {
            Button(action: login) { rowContent }
                .buttonStyle(.plain)
                .accessibilityLabel("\(platformName)，未登录")
                .accessibilityHint("打开\(platformName)登录")
        } else {
            NavigationLink(value: Destination.pluginManager) { rowContent }
                .buttonStyle(.plain)
                .accessibilityLabel("\(platformName)，插件未启用")
                .accessibilityHint("打开插件管理")
        }
    }

    /// 登录入口分发（阶段4 插件单路）：插件在场弹
    /// 插件登录页；未启用行不调用本函数（改走
    /// 插件管理链接），无死路。
    private func presentLogin(for provider: MusicProvider) {
        if let target = PluginLoginRouting.target(for: provider) {
            pluginLoginTarget = target
        }
    }

    /// 退出登录（已过二次确认）：恒经 PluginAccountBridge
    /// 登出（插件 revoke/clear + 同步清凭证存储），
    /// 「我的」页随登录态自动刷新。
    private func performLogout() {
        switch logoutTarget {
        case .netease:
            Task {
                await PluginLoginRouting.signOut(provider: .netease)
                FeedbackCenter.shared.show("已退出网易云音乐登录", kind: .success)
            }
        case .qq:
            Task {
                await PluginLoginRouting.signOut(provider: .qq)
                FeedbackCenter.shared.show("已退出 QQ 音乐登录", kind: .success)
            }
        case .qishui:
            Task {
                await PluginLoginRouting.signOut(provider: .qishui)
                FeedbackCenter.shared.show("已退出汽水音乐登录", kind: .success)
            }
        case nil:
            break
        }
        logoutTarget = nil
    }

    private var refreshToolbarButton: some View {
        Button {
            Task {
                await refresh()
                if syncStore.remoteRecordsError != nil {
                    FeedbackCenter.shared.show("刷新失败，已保留当前内容", kind: .failure)
                } else if account.isLoggedIn {
                    FeedbackCenter.shared.show("账号数据已刷新", kind: .success)
                } else {
                    FeedbackCenter.shared.show("刷新失败，请重新登录", kind: .failure)
                }
            }
        } label: {
            Image(systemName: "arrow.clockwise")
        }
        .disabled(isRefreshing)
        .accessibilityLabel("刷新账号数据")
    }

    /// 「听歌同步」分区标题（fix211）：原卡内小标题
    /// （图标 + 文字）移到板块外头部作分区标题，卡内
    /// 不再重复。
    private var listeningSyncHeading: some View {
        HStack(spacing: Theme.Spacing.md) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.accent)
            Text("听歌同步")
                .font(AppFont.font(.title3, weight: .semibold))
        }
        .padding(.top, Theme.Spacing.md)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var syncCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
            HStack(spacing: Theme.Spacing.sm) {
                PlatformGlyph(platform: .wy, size: 14)
                    .foregroundStyle(.primary)
                Text("网易云音乐")
                    .font(AppFont.font(.subheadline, weight: .semibold))
            }
            HStack(spacing: Theme.Spacing.lg) {
                syncMetric(title: "本机已提交", value: syncStore.formattedDuration)
                syncMetric(title: "歌曲数", value: "\(syncStore.syncedTrackCount)")
                syncMetric(title: "状态", value: syncStore.platformStatusText)
            }
            if syncStore.remotePlayCount > 0 {
                Text("网易云云端播放次数：\(syncStore.remotePlayCount)")
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
            }
            if syncStore.remoteRecordsError != nil {
                Text("网易云最近播放暂时无法读取；播放时长上报会在网络恢复后继续尝试。")
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("播放歌曲达到有效时长后，Cyanic 会提交实际收听时长。这里显示本机已提交的累计量，网易云听歌足迹的入账结果以官方统计为准。没有可用账号音频时，LX 音源负责提供回退音频地址。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)

            if let date = syncStore.lastSyncedAt {
                Text("最近上报 " + sharedRelativeDateFormatter.localizedString(for: date, relativeTo: .now))
                    .font(AppFont.font(.caption2))
                    .foregroundStyle(.tertiary)
            } else {
                Text("播放达到有效时长后会自动上报")
                    .font(AppFont.font(.caption2))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(Theme.Spacing.page)
        .background(accountCardFill, in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
    }

    private var qqSyncCard: some View {
        let snap = QQDurationReporter.shared.currentSyncSnapshot()
        let todayText = Self.formatSyncDuration(snap.todaySeconds)
        let officialTotalText = qqMusic.officialTotalSeconds.map(Self.formatSyncDuration) ?? "—"
        let statusText = qqMusic.isLoggedIn ? "已连接" : "未登录"

        return VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
            HStack(spacing: Theme.Spacing.sm) {
                PlatformGlyph(platform: .tx, size: 14)
                    .foregroundStyle(.primary)
                Text("QQ 音乐")
                    .font(AppFont.font(.subheadline, weight: .semibold))
            }
            HStack(spacing: Theme.Spacing.lg) {
                syncMetric(title: "今日已上报", value: todayText)
                syncMetric(title: "云端累计", value: officialTotalText)
                syncMetric(title: "状态", value: statusText)
            }
            if let weekSec = qqMusic.officialReportWeekSeconds {
                let weekText = Self.formatSyncDuration(weekSec)
                let countSuffix = qqMusic.officialReportWeekCount.map { "（\($0) 首）" } ?? ""
                Text("QQ 音乐本周云端听歌：\(weekText)\(countSuffix)")
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
            }
            Text("播放 QQ 音乐曲目达到有效时长后，Cyanic 会通过官方时长接口自动上报实际收听秒数，云端累计以 QQ 音乐官方返回为准。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)

            if let date = snap.lastSyncedAt {
                Text("最近上报 " + sharedRelativeDateFormatter.localizedString(for: date, relativeTo: .now))
                    .font(AppFont.font(.caption2))
                    .foregroundStyle(.tertiary)
            } else {
                Text("播放达到有效时长后会自动上报")
                    .font(AppFont.font(.caption2))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(Theme.Spacing.page)
        .background(accountCardFill, in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
    }

    private var qishuiSyncCard: some View {
        let reporter = QishuiDurationReporter.shared
        let _ = DiagnosticLogStore.shared.append(level: .info, category: "账号同步",
            message: "汽水同步卡已展示",
            detail: "enabled=\(qishuiReportEnabled) today=\(reporter.todaySeconds) total=\(reporter.totalSeconds) pending=\(reporter.pendingCount) fingerprint=\(QishuiFingerprintStore.isComplete)",
            runCategory: .network)
        return VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
            HStack(spacing: Theme.Spacing.sm) {
                PlatformGlyph(platform: .qs, size: 14)
                    .foregroundStyle(.primary)
                Text("汽水音乐")
                    .font(AppFont.font(.subheadline, weight: .semibold))
                Spacer()
                Toggle("听歌时长上报", isOn: $qishuiReportEnabled)
                    .labelsHidden()
                    .onChange(of: qishuiReportEnabled) { _, on in
                        reporter.isEnabled = on
                        if on { Task { await reporter.flushPendingForTail(deadline: nil) } }
                    }
            }
            HStack(spacing: Theme.Spacing.lg) {
                syncMetric(title: "今日已上报", value: Self.formatSyncDuration(reporter.todaySeconds))
                syncMetric(title: "本机累计", value: Self.formatSyncDuration(reporter.totalSeconds))
                syncMetric(title: "状态", value: qishuiReportEnabled ? "已连接" : "已暂停")
            }
            Text("任一平台听歌匹配同曲时，汽水与网易云、QQ 三边同时上报。指纹\(QishuiFingerprintStore.isComplete ? "已填" : "未填，未填可能不入账（设置里填写）")；待补 \(reporter.pendingCount) 段。官方总时长以汽水 App 为准。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
            if let date = reporter.lastReportedAt {
                Text("最近上报 " + sharedRelativeDateFormatter.localizedString(for: date, relativeTo: .now))
                    .font(AppFont.font(.caption2))
                    .foregroundStyle(.tertiary)
            } else {
                Text("播放达到有效时长后会自动上报")
                    .font(AppFont.font(.caption2))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(Theme.Spacing.page)
        .background(accountCardFill, in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
    }

    private static func formatSyncDuration(_ seconds: Int) -> String {
        guard seconds > 0 else { return "0 分钟" }
        let minutes = seconds / 60
        if minutes >= 60 {
            let hours = Double(seconds) / 3600.0
            return String(format: "%.1f 小时", hours)
        }
        if minutes >= 1 {
            return "\(minutes) 分钟"
        }
        return "\(seconds) 秒"
    }

    private func syncMetric(title: String, value: String) -> some View {
        return VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Text(value)
                .font(AppFont.font(.subheadline, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(title)
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func refresh() async {
        isRefreshing = true
        defer { isRefreshing = false }

        if account.isLoggedIn {
            // Refresh the account first so the sync metrics use the
            // current profile after login or account switching.
            await account.bootstrap()
            if account.isLoggedIn, let uid = account.profile?.userId {
                await syncStore.refreshRemoteRecords(uid: uid)
            }
        }
        if qqMusic.isLoggedIn {
            await qqMusic.refreshProfile()
        }
    }
}
