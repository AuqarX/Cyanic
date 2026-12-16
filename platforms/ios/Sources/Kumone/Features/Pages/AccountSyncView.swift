import SwiftUI

/// 分区卡面与设置页完全同口径（SettingsView.settingsCardFill /
/// settingsPageFill）：iOS 抬升的 secondarySystemGroupedBackground
/// 圆角 26 卡面、页面 systemGroupedBackground 打底，深浅色均成立；
/// macOS 卡面 primary 5% 透明、页面不打底。文件级定义供
/// AccountSyncView 与 AccountCloudPlatformSection 共用。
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
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore
#if os(iOS)
    @ObservedObject private var qishui = QishuiSessionStore.shared
#endif
    @StateObject private var syncStore = ListeningSyncStore.shared

    @State private var showLogin = false
    @State private var showQQMusicLogin = false
    @State private var showKugouLogin = false
#if os(iOS)
    @State private var showQishuiLogin = false
#endif
    @State private var logoutTarget: LogoutTarget?

    /// 「平台账号」分区内各平台的退出登录确认目标。
    private enum LogoutTarget: String, Identifiable {
        case netease, qq, kugou, qishui

        var id: String { rawValue }

        var platformName: String {
            switch self {
            case .netease: return "网易云音乐"
            case .qq: return "QQ 音乐"
            case .kugou: return "酷狗音乐"
            case .qishui: return "汽水音乐"
            }
        }
    }
    @State private var isRefreshing = false
    @State private var showPlaylistPicker = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                sectionHeading("平台账号", detail: "各平台独立登录与管理")
                platformAccountsCard

                sectionHeading("同步选项", detail: "按需选择歌单，自动记录有效收听")
                // 云端歌单按平台分区：每个已登录平台各列一份，
                // 与「我的」页分区口径一致；未登录平台不列。
                if account.isLoggedIn {
#if os(iOS)
                    cloudPlatformHeader(title: "网易云音乐") {
                        PlatformSectionGlyph(platform: .wy)
                    }
#endif
                    cloudPlaylistsCard
                }
#if os(iOS)
                AccountCloudPlatformSection(kind: .qq)
                AccountCloudPlatformSection(kind: .kugou)
                AccountCloudPlatformSection(kind: .qishui)
#endif
                if !anyPlatformLoggedIn {
                    cloudPlaylistsLoginHint
                }
                if account.isLoggedIn {
                    syncCard
                }
                DisclosureGroup("查看各平台同步能力") {
                    platformSyncCapabilitiesCard
                        .padding(.top, 12)
                }
                .font(AppFont.font(.subheadline, weight: .medium))
                .tint(Theme.accent)
                sourceOnlyNotice

                PlayerClearanceSpacer()
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.top, 12)
        }
        .background { accountPageFill.ignoresSafeArea() }
        .navigationTitle("账号同步")
        .toolbar {
            if account.isLoggedIn {
                #if os(iOS)
                ToolbarItem(placement: .navigationBarTrailing) { refreshToolbarButton }
                #else
                ToolbarItem(placement: .primaryAction) { refreshToolbarButton }
                #endif
            }
        }
        .task(id: account.isLoggedIn) {
            if account.isLoggedIn { await refresh() }
        }
        .sheet(isPresented: $showLogin) {
            NavigationStack {
                LoginSheet()
                    .navigationTitle("登录账号")
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
            }
            .presentationDetents([.large])
        }
        .sheet(isPresented: $showQQMusicLogin) {
            QQMusicLoginSheet()
                .environmentObject(qqMusic)
        }
        .sheet(isPresented: $showKugouLogin) {
            KugouLoginSheet()
                .environmentObject(kugou)
        }
#if os(iOS)
        .sheet(isPresented: $showQishuiLogin) {
            QishuiLoginSheet()
        }
#endif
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
            Text("退出\(logoutTarget?.platformName ?? "")账号后，本机保存的登录状态将被清除，该平台的歌单分区也会随之隐藏。")
        }
        .sheet(isPresented: $showPlaylistPicker) {
            NavigationStack {
                RemotePlaylistPickerView()
                    .environmentObject(account)
            }
            .presentationDetents([.large])
        }
    }

    private func sectionHeading(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(AppFont.font(.title3, weight: .semibold))
            Text(detail)
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
        }
        .padding(.top, 8)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    /// 任一平台已登录（云端歌单分区至少有一区）。
    private var anyPlatformLoggedIn: Bool {
#if os(iOS)
        account.isLoggedIn || qqMusic.isLoggedIn || kugou.isLoggedIn
            || qishui.isLoggedIn
#else
        account.isLoggedIn || qqMusic.isLoggedIn || kugou.isLoggedIn
#endif
    }

    /// 无平台登录时云端歌单区的提示（不让整区无声消失）。
    private var cloudPlaylistsLoginHint: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("云端歌单", systemImage: "music.note.list")
                .font(AppFont.font(.headline))
            Text("登录网易云、QQ 音乐、酷狗或汽水后，这里会按平台列出各自的云端歌单，可选择加入本地歌单并自动保持更新。")
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(accountCardFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

#if os(iOS)
    /// 云端歌单分区头：平台标 + 平台名，与「我的」页分区同风格。
    private func cloudPlatformHeader<Glyph: View>(
        title: String,
        @ViewBuilder glyph: () -> Glyph
    ) -> some View {
        HStack(spacing: 10) {
            glyph()
                .frame(width: 28, height: 28)
            Text(title)
                .font(AppFont.font(.headline))
            Spacer(minLength: 8)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
#endif

    private var platformAccountsCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label("平台账号同步", systemImage: "person.2.badge.key.fill")
                .font(AppFont.font(.headline))
                .foregroundStyle(Theme.accent)
                .padding(.bottom, 6)

            Text("账号登录只同步资料、歌单和历史；播放仍由当前播放策略决定。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)

            platformAccountRow(
                platformName: "网易云音乐",
                nickname: account.profile?.nickname,
                avatarURL: account.profile?.avatarUrl,
                platform: .wy,
                loggedInDetail: "已登录 · 账号资料已同步",
                loggedOutDetail: "未登录 · 扫码 / 手机号 / 网页",
                isLoggedIn: account.isLoggedIn,
                login: { showLogin = true },
                logoutTarget: .netease
            )
            Divider().padding(.leading, 52)
            platformAccountRow(
                platformName: "QQ 音乐",
                nickname: qqMusic.profileName,
                avatarURL: qqMusic.avatarURL,
                platform: .tx,
                loggedInDetail: "已登录 · 同步账号资料",
                loggedOutDetail: "未登录 · 扫码 / 手机号 / 网页",
                isLoggedIn: qqMusic.isLoggedIn,
                login: { showQQMusicLogin = true },
                logoutTarget: .qq
            )
            Divider().padding(.leading, 52)
            platformAccountRow(
                platformName: "酷狗音乐",
                nickname: kugou.profileName,
                avatarURL: kugou.avatarURL,
                platform: .kg,
                loggedInDetail: "已登录 · 同步账号资料",
                loggedOutDetail: "未登录 · 扫码 / 手机号 / 网页",
                isLoggedIn: kugou.isLoggedIn,
                login: { showKugouLogin = true },
                logoutTarget: .kugou
            )
#if os(iOS)
            Divider().padding(.leading, 52)
            platformAccountRow(
                platformName: "汽水音乐",
                nickname: qishui.profileName,
                avatarURL: qishui.avatarURL,
                platform: .sd,
                loggedInDetail: "已登录 · 同步账号资料",
                loggedOutDetail: "未登录 · 扫码登录",
                isLoggedIn: qishui.isLoggedIn,
                login: { showQishuiLogin = true },
                logoutTarget: .qishui
            )
#endif
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(accountCardFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private var platformSyncCapabilitiesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("同步能力", systemImage: "arrow.triangle.2.circlepath")
                .font(AppFont.font(.headline))
                .foregroundStyle(Theme.accent)

            Text("这里只展示已经接入并验证过的云端同步能力；没有接口的平台不会伪造“已同步”。本地最近播放和听歌时长仍会保留。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            syncCapabilityRow(
                title: "网易云音乐",
                detail: account.isLoggedIn ? "歌单、最近播放、听歌时长：可同步" : "未登录：无法同步"
            )
            syncCapabilityRow(
                title: "QQ 音乐",
                detail: qqMusic.isLoggedIn ? "云端歌单：可同步到本地歌单；听歌时长云同步：无法同步" : "未登录：登录后可同步云端歌单"
            )
            syncCapabilityRow(
                title: "酷狗音乐",
                detail: kugou.isLoggedIn ? "云端歌单：可同步到本地歌单；听歌时长云同步：无法同步" : "未登录：登录后可同步云端歌单"
            )
#if os(iOS)
            syncCapabilityRow(
                title: "汽水音乐",
                detail: qishui.isLoggedIn ? "云端歌单：可同步到本地歌单；听歌时长云同步：无法同步" : "未登录：登录后可同步云端歌单"
            )
#endif
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(accountCardFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private func syncCapabilityRow(title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: detail.contains("可同步") && !detail.contains("无法")
                  ? "checkmark.circle.fill" : "info.circle.fill")
                .foregroundStyle(detail.contains("可同步") && !detail.contains("无法") ? .green : .orange)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(AppFont.font(.subheadline, weight: .semibold))
                Text(detail)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    /// 「平台账号」分区的单平台行：已登录显示账号头像与昵称，
    /// 行尾 ••• 菜单内有重新登录与退出登录（退出走二次确认）；
    /// 未登录显示平台图标与登录方式，点按打开登录。
    /// 函数体先建行内容再按登录态二选一返回，必须带
    /// @ViewBuilder，否则不透明返回类型无从推断（#63 编译失败）。
    @ViewBuilder
    private func platformAccountRow(
        platformName: String,
        nickname: String?,
        avatarURL: String?,
        platform: LXCatalogPlatform,
        loggedInDetail: String,
        loggedOutDetail: String,
        isLoggedIn: Bool,
        login: @escaping () -> Void,
        logoutTarget target: LogoutTarget
    ) -> some View {
        let displayName = (nickname?.isEmpty == false) ? nickname! : platformName
        let rowContent = HStack(spacing: 12) {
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

            VStack(alignment: .leading, spacing: 3) {
                Text(isLoggedIn ? displayName : platformName)
                    .font(AppFont.font(.body, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(isLoggedIn ? "\(platformName) · \(loggedInDetail)" : loggedOutDetail)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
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
        .padding(.vertical, 12)

        // 未登录整行是登录按钮；已登录行不设整行点按，
        // 操作只走行尾 ••• 菜单（重新登录 / 退出登录）。
        if isLoggedIn {
            rowContent
                .accessibilityElement(children: .contain)
                .accessibilityLabel("\(platformName)，已登录，\(displayName)")
        } else {
            Button(action: login) { rowContent }
                .buttonStyle(.plain)
                .accessibilityLabel("\(platformName)，未登录")
                .accessibilityHint("打开\(platformName)登录")
        }
    }

    /// 退出登录（已过二次确认）：各平台清本机登录状态，
    /// 「我的」页与云端歌单分区随登录态自动刷新。
    private func performLogout() {
        switch logoutTarget {
        case .netease:
            Task { await account.logout() }
        case .qq:
            qqMusic.signOut()
        case .kugou:
            kugou.signOut()
#if os(iOS)
        case .qishui:
            qishui.signOut()
#else
        case .qishui:
            break
#endif
        case nil:
            break
        }
        logoutTarget = nil
    }

    private var refreshToolbarButton: some View {
        Button {
            Task { await refresh() }
        } label: {
            Image(systemName: "arrow.clockwise")
        }
        .disabled(isRefreshing)
        .accessibilityLabel("刷新账号数据")
    }

    private var sourceOnlyNotice: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("网易云账号与同步", systemImage: "lock.shield.fill")
                .font(AppFont.font(.headline))
                .foregroundStyle(Theme.accent)
            Text("登录网易云后可以同步账号资料、每日推荐、云端歌单、播放记录和听歌时长。QQ 音乐、酷狗与汽水的云端歌单可在上方「同步选项」中按平台同步到本地歌单。")
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        // 与设置页分区卡片同口径：抬升卡面、无描边无薄染。
        .background(accountCardFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private var syncCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("听歌同步", systemImage: "chart.bar.xaxis")
                .font(AppFont.font(.headline))
            HStack(spacing: 10) {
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
        .padding(16)
        .background(accountCardFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private var cloudPlaylistsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Label("云端歌单", systemImage: "music.note.list")
                    .font(AppFont.font(.headline))
                Spacer()
                if account.isSyncingPlaylists {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            Text("已获取 \(account.userPlaylists.count) 个歌单，包含我喜欢的音乐和收藏歌单。选择后才会加入本地歌单；已加入的歌单会在每次打开应用时检查更新。")
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Image(systemName: account.lastPlaylistSyncAt == nil ? "clock" : "checkmark.circle.fill")
                    .foregroundStyle(account.lastPlaylistSyncAt == nil ? Color.secondary : Color.green)
                Text(lastPlaylistSyncText)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }

            Button {
                showPlaylistPicker = true
            } label: {
                Label("选择要加入的歌单（支持全选）", systemImage: "checklist")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)

            if let error = account.lastPlaylistSyncError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(accountCardFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private var lastPlaylistSyncText: String {
        guard let date = account.lastPlaylistSyncAt else { return "尚未同步云端歌单" }
        return "上次同步 \(sharedRelativeDateFormatter.localizedString(for: date, relativeTo: .now))"
    }

    private func syncMetric(title: String, value: String) -> some View {
        return VStack(alignment: .leading, spacing: 5) {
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
        guard account.isLoggedIn else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        // Refresh the account first so the sync metrics use the
        // current profile after login or account switching.
        await account.bootstrap()
        guard account.isLoggedIn, let uid = account.profile?.userId else { return }
        await syncStore.refreshRemoteRecords(uid: uid)
    }
}

/// Lets the user opt individual cloud playlists into the local playlist page.
/// The source is intentionally provider-specific; an LX User API script does
/// not provide a common account or playlist protocol for other platforms.
struct RemotePlaylistPickerView: View {
    @EnvironmentObject private var account: AccountStore
    @StateObject private var localPlaylists = LocalPlaylistStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var selectedIDs = Set<Int>()
    @State private var isImporting = false

    private var likedPlaylists: [PlaylistSummary] {
        account.userPlaylists.filter(\.isLikedSongsList)
    }

    private var createdPlaylists: [PlaylistSummary] {
        account.createdPlaylists
    }

    private var subscribedPlaylists: [PlaylistSummary] {
        account.subscribedPlaylists
    }

    /// Keep selection based on unique remote IDs because a playlist can appear
    /// in more than one section (for example liked + created).
    private var visiblePlaylists: [PlaylistSummary] {
        var seen = Set<Int>()
        return (likedPlaylists + createdPlaylists + subscribedPlaylists).filter {
            seen.insert($0.id).inserted
        }
    }

    private var allVisiblePlaylistsSelected: Bool {
        let ids = Set(visiblePlaylists.map(\.id))
        return !ids.isEmpty && ids.isSubset(of: selectedIDs)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Label("选择要同步的歌单", systemImage: "arrow.down.circle")
                        .font(AppFont.font(.title3, weight: .semibold))
                    Text("只会导入你勾选的歌单。之后应用每次打开都会检查已加入歌单的更新时间，有变化时自动更新本地副本。")
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 4)

                HStack(spacing: 12) {
                    Text("已选择 \(selectedIDs.count) / \(visiblePlaylists.count)")
                        .font(AppFont.font(.caption, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button(allVisiblePlaylistsSelected ? "取消全选" : "全选") {
                        toggleSelectAll()
                    }
                    .font(AppFont.font(.subheadline, weight: .semibold))
                    .disabled(visiblePlaylists.isEmpty || isImporting)
                }

                playlistSection("我喜欢的音乐", playlists: likedPlaylists)
                playlistSection("我的歌单", playlists: createdPlaylists)
                playlistSection("收藏的歌单", playlists: subscribedPlaylists)

                if account.userPlaylists.isEmpty {
                    EmptyStateView(
                        icon: "music.note.list",
                        title: "暂时没有云端歌单",
                        subtitle: "请先刷新账号数据，或确认当前账号有可见歌单。"
                    )
                    .frame(maxWidth: .infinity, minHeight: 240)
                }

                PlayerClearanceSpacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
        }
        .scrollIndicators(.hidden)
        .navigationTitle("同步歌单")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    importSelected()
                } label: {
                    if isImporting {
                        ProgressView()
                    } else {
                        Text("添加 \(selectedIDs.count)")
                    }
                }
                .disabled(isImporting || selectedIDs.isEmpty)
            }
        }
        .task {
            selectedIDs = Set(account.userPlaylists.filter {
                localPlaylists.containsRemotePlaylist(source: "netease", id: $0.id)
            }.map(\.id))
        }
    }

    @ViewBuilder
    private func playlistSection(_ title: String, playlists: [PlaylistSummary]) -> some View {
        if !playlists.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(AppFont.font(.headline))
                VStack(spacing: 8) {
                    ForEach(playlists) { playlist in
                        playlistRow(playlist)
                    }
                }
            }
        }
    }

    private func playlistRow(_ playlist: PlaylistSummary) -> some View {
        let isSelected = selectedIDs.contains(playlist.id)
        let isImported = localPlaylists.containsRemotePlaylist(source: "netease", id: playlist.id)

        return Button {
            if isSelected {
                selectedIDs.remove(playlist.id)
            } else {
                selectedIDs.insert(playlist.id)
            }
        } label: {
            HStack(spacing: 12) {
                CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(128), animated: false)
                    .frame(width: 52, height: 52)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(playlist.name)
                            .font(AppFont.font(.body, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if isImported {
                            Text("已加入")
                                .font(AppFont.font(.caption2, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    Text("\(playlist.trackCount) 首 · \(playlist.creator?.nickname ?? "云端歌单")")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Theme.accent : .secondary)
                    .frame(width: 44, height: 44)
            }
            .padding(10)
            .background(
                isSelected ? Theme.accent.opacity(0.10) : Color.primary.opacity(0.045),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(playlist.name)，\(isSelected ? "已选择" : "未选择")")
    }

    private func toggleSelectAll() {
        let ids = Set(visiblePlaylists.map(\.id))
        if allVisiblePlaylistsSelected {
            selectedIDs.subtract(ids)
        } else {
            selectedIDs.formUnion(ids)
        }
    }

    private func importSelected() {
        isImporting = true
        Task {
            let report = await account.importSelectedPlaylists(selectedIDs)
            isImporting = false
            if report.failed.isEmpty {
                FeedbackCenter.shared.show("已添加 \(report.changedCount) 个歌单，后续会自动同步更新", kind: .success)
                dismiss()
            } else {
                FeedbackCenter.shared.show("已完成部分同步，\(report.failed.count) 个歌单稍后重试", kind: .info)
                dismiss()
            }
        }
    }
}

#if os(iOS)
/// 账号与平台页的单平台云端歌单分区（QQ 音乐 / 酷狗 / 汽水）：
/// 已登录平台恒显示分区，区内加载中 / 读取失败可重试 / 暂无歌单 /
/// 歌单卡四态，与资料库歌单段同口径；
/// 同步动作复用 PlatformCloudPlaylistsCard（勾选加入本地歌单、
/// 已加入的自动保持更新）。网易云分区走 AccountStore 既有卡片。
private struct AccountCloudPlatformSection: View {
    enum Kind {
        case qq, kugou, qishui

        var title: String {
            switch self {
            case .qq: return "QQ 音乐"
            case .kugou: return "酷狗音乐"
            case .qishui: return "汽水音乐"
            }
        }

        var source: String {
            switch self {
            case .qq: return "qq"
            case .kugou: return "kugou"
            case .qishui: return "qishui"
            }
        }

        var sourceName: String {
            title
        }
    }

    let kind: Kind

    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore
    @ObservedObject private var qishui = QishuiSessionStore.shared

    @State private var items: [CloudPlaylistItem] = []
    @State private var isLoading = true
    @State private var loadFailed = false
    @State private var reloadNonce = 0

    private var isLoggedIn: Bool {
        switch kind {
        case .qq: return qqMusic.isLoggedIn
        case .kugou: return kugou.isLoggedIn
        case .qishui: return qishui.isLoggedIn
        }
    }

    /// Reload trigger: the section's own login flag and session
    /// revision are part of the key so a login flip after the
    /// store's async profile refresh restarts the load.
    private var loadKey: String {
        switch kind {
        case .qq:
            return "qq-\(qqMusic.isLoggedIn)-\(qqMusic.sessionRevision)-\(reloadNonce)"
        case .kugou:
            return "kugou-\(kugou.isLoggedIn)-\(kugou.sessionRevision)-\(reloadNonce)"
        case .qishui:
            return "qishui-\(qishui.isLoggedIn)-\(qishui.sessionRevision)-\(reloadNonce)"
        }
    }

    var body: some View {
        Group {
            // A logged-in platform always gets its section; load
            // failures and empty libraries render as in-section
            // states, never as a missing section.
            if isLoggedIn {
                VStack(alignment: .leading, spacing: 10) {
                    header
                    stateContent
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: loadKey) { await load() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            glyph
                .frame(width: 28, height: 28)
            Text(kind.title)
                .font(AppFont.font(.headline))
            Text(headerCountText)
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private var glyph: some View {
        switch kind {
        case .qq:
            PlatformSectionGlyph(platform: .tx)
        case .kugou:
            PlatformSectionGlyph(platform: .kg)
        case .qishui:
            PlatformSectionGlyph(platform: .sd)
        }
    }

    private var headerCountText: String {
        if isLoading, items.isEmpty { return "读取中" }
        if loadFailed, items.isEmpty { return "读取失败" }
        return "\(items.count) 个歌单"
    }

    /// 加载中 / 失败 / 空态的占位行：与歌单卡同为设置页同款卡面，
    /// 分区在任何状态下都是完整的卡片分区。
    private func statePlaceholder<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 44)
            .padding(.horizontal, 16)
            .background(accountCardFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    @ViewBuilder
    private var stateContent: some View {
        if isLoading, items.isEmpty {
            statePlaceholder {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在读取歌单…")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                }
            }
        } else if loadFailed, items.isEmpty {
            statePlaceholder {
                Button { reloadNonce &+= 1 } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                        Text("歌单读取失败，点击重试")
                            .font(AppFont.font(.caption))
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(kind.title)歌单读取失败，点击重试")
            }
        } else if items.isEmpty {
            statePlaceholder {
                Text("暂无歌单")
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
            }
        } else {
            // The shared card pads itself by the page inset; the
            // page already applies it, so cancel the duplicate.
            PlatformCloudPlaylistsCard(
                source: kind.source,
                sourceName: kind.sourceName,
                items: items,
                usesSettingsCardStyle: true
            ) {
                await load()
            }
            .padding(.horizontal, -Theme.Layout.contentInset)
        }
    }

    // MARK: - Data

    private var platform: LXCatalogPlatform {
        switch kind {
        case .qq: return .tx
        case .kugou: return .kg
        case .qishui: return .sd
        }
    }

    private var accountFingerprint: String {
        switch kind {
        case .qq: return PlaylistAccountFingerprint.cookie(platform: .tx, cookie: qqMusic.cookie)
        case .kugou: return PlaylistAccountFingerprint.cookie(platform: .kg, cookie: kugou.cookie)
        case .qishui: return PlaylistAccountFingerprint.qishui(userId: qishui.credential?.userId)
        }
    }

    /// Same stale-while-revalidate path as the 「我的」 sections:
    /// cached lists paint instantly, the official list loads through
    /// the shared coalescing cache, and a failed revalidation keeps
    /// the cached card on screen.
    @MainActor
    private func load() async {
        guard isLoggedIn else {
            items = []
            loadFailed = false
            isLoading = false
            return
        }
        let started = Date()
        let cache = PlatformPlaylistListCache.shared
        let account = accountFingerprint
        if let entry = cache.entry(platform: platform, account: account) {
            items = entry.summaries.map(cloudItem(from:))
            isLoading = false
            loadFailed = false
            PlaylistLoadTiming.log(
                category: "账号与平台", message: "\(kind.title)云端歌单缓存命中",
                detail: "歌单数：\(entry.summaries.count) · 缓存耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms · \(cache.isFresh(entry) ? "新鲜，跳过网络" : "已过期，后台刷新")")
            if cache.isFresh(entry) {
                await refreshMirroredIfNeeded()
                return
            }
        } else {
            isLoading = true
        }
        defer { isLoading = false }
        // Failures are recorded, not swallowed into an empty list:
        // the section stays visible with a retry row instead of
        // vanishing as if the platform were logged out.
        do {
            let networkStarted = Date()
            let summaries = try await cache.load(platform: platform, account: account) {
                try await fetchSummaries()
            }
            guard !Task.isCancelled else { return }
            items = summaries.map(cloudItem(from:))
            loadFailed = false
            DiagnosticLogStore.shared.append(
                level: .info, category: "账号与平台",
                message: "\(kind.title)云端歌单已加载",
                detail: "歌单数：\(items.count) · 网络耗时：\(PlaylistLoadTiming.milliseconds(since: networkStarted))ms · 总耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms")
            await refreshMirroredIfNeeded()
        } catch {
            if Task.isCancelled { return }
            if items.isEmpty {
                loadFailed = true
            } else {
                loadFailed = false
            }
            DiagnosticLogStore.shared.append(
                level: .warning, category: "账号与平台",
                message: "\(kind.title)云端歌单读取失败",
                detail: error.localizedDescription)
        }
    }

    @MainActor
    private func refreshMirroredIfNeeded() async {
        // Keep playlists the user already added up to date every
        // time the page opens (Qishui mirrors PlatformAccountPlaylists,
        // which does not auto-refresh its local copies).
        if kind != .qishui {
            await CloudPlaylistSync.refreshMirrored(
                source: kind.source, sourceName: kind.sourceName, items: items)
        }
    }

    @MainActor
    private func fetchSummaries() async throws -> [CachedPlaylistSummary] {
        switch kind {
        case .qq:
            guard let cookie = qqMusic.cookie else {
                throw SectionLoadError.missingCredential
            }
            let lists = try await QQMusicAPI.shared.userPlaylists(cookie: cookie)
            return Self.unique(lists, by: \.id).map {
                CachedPlaylistSummary(id: $0.id, name: $0.name,
                                      coverURL: $0.coverURL, trackCount: $0.count)
            }
        case .kugou:
            guard let cookie = await kugou.cookieWithDevice() else {
                throw SectionLoadError.missingCredential
            }
            let lists = try await KugouAPI.shared.userPlaylists(cookie: cookie)
            return Self.unique(lists, by: \.id).map {
                CachedPlaylistSummary(id: $0.id, name: $0.name,
                                      coverURL: $0.coverURL, trackCount: $0.count)
            }
        case .qishui:
            guard let credential = qishui.credential else {
                throw SectionLoadError.missingCredential
            }
            let lists = try await QishuiCatalogService.myPlaylists(credential: credential)
            return Self.unique(lists, by: \.id).map {
                CachedPlaylistSummary(id: $0.id, name: $0.name,
                                      coverURL: $0.coverURL, trackCount: $0.trackCount,
                                      ownerId: $0.ownerId, isLiked: $0.isLiked)
            }
        }
    }

    private func cloudItem(from summary: CachedPlaylistSummary) -> CloudPlaylistItem {
        switch kind {
        case .qq:
            return CloudPlaylistItem(id: summary.id, name: summary.name,
                                     coverURL: summary.coverURL, count: summary.trackCount) {
                try await LXCatalogService.playlistDetail(source: .tx, id: summary.id).tracks
            }
        case .kugou:
            return CloudPlaylistItem(id: summary.id, name: summary.name,
                                     coverURL: summary.coverURL, count: summary.trackCount) {
                let cookie = await KugouSessionStore.shared.cookieWithDevice() ?? ""
                let rows = try await KugouAPI.shared.cloudPlaylistSongs(
                    id: summary.id, cookie: cookie)
                return rows.compactMap { AccountPlaylistsView.kugouTrack($0) }
            }
        case .qishui:
            return CloudPlaylistItem(id: summary.id, name: summary.name,
                                     coverURL: summary.coverURL, count: summary.trackCount) {
                let credential = await MainActor.run { QishuiSessionStore.shared.credential }
                return try await QishuiCatalogService.playlistDetail(
                    id: summary.id, ownerId: summary.ownerId, limit: 1000,
                    credential: credential
                ).tracks
            }
        }
    }

    private enum SectionLoadError: LocalizedError {
        case missingCredential

        var errorDescription: String? { "登录凭证缺失" }
    }

    private static func unique<T>(_ items: [T], by key: KeyPath<T, String>) -> [T] {
        var seen = Set<String>()
        return items.filter { seen.insert($0[keyPath: key]).inserted }
    }
}
#endif
