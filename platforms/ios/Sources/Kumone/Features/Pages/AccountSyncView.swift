import SwiftUI

/// Optional account page. Login is deliberately isolated from LX source
/// management: it synchronises account metadata and listening history only.
struct AccountSyncView: View {
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore
#if os(iOS)
    @EnvironmentObject private var bilibili: BilibiliSessionStore
    @ObservedObject private var qishui = QishuiSessionStore.shared
    @ObservedObject private var migu = MiguSessionStore.shared
#endif
    @StateObject private var syncStore = ListeningSyncStore.shared
    @EnvironmentObject private var player: PlayerService

    @State private var showLogin = false
    @State private var showQQMusicLogin = false
    @State private var showKugouLogin = false
#if os(iOS)
    @State private var showBilibiliLogin = false
    @State private var showQishuiLogin = false
    @State private var showMiguLogin = false
#endif
    @State private var logoutTarget: LogoutTarget?

    /// 「平台账号」分区内各平台的退出登录确认目标。
    private enum LogoutTarget: String, Identifiable {
        case netease, qq, kugou, qishui, migu, bilibili

        var id: String { rawValue }

        var platformName: String {
            switch self {
            case .netease: return "网易云音乐"
            case .qq: return "QQ 音乐"
            case .kugou: return "酷狗音乐"
            case .qishui: return "汽水音乐"
            case .migu: return "咪咕音乐"
            case .bilibili: return "哔哩哔哩"
            }
        }
    }
    @State private var isRefreshing = false
    @State private var records: [PlayRecordItem] = []
    @State private var recordsError: String?
    @State private var showPlaylistPicker = false
#if os(iOS)
    @State private var showDeviceCode = false
    @State private var showCustomize = false
#endif

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                sectionHeading("平台账号", detail: "各平台独立登录与管理")
                platformAccountsCard

#if os(iOS)
                sectionHeading("个人资料", detail: "设备码与资料卡外观")
                personalProfileCard
#endif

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
                AccountCloudPlatformSection(kind: .bilibili)
#endif
                if !anyPlatformLoggedIn {
                    cloudPlaylistsLoginHint
                }
                if account.isLoggedIn {
                    syncCard
                    recentRecords
                }
                DisclosureGroup("查看各平台同步能力") {
                    platformSyncCapabilitiesCard
                        .padding(.top, 12)
                }
                .font(.subheadline.weight(.medium))
                .tint(Theme.accent)
                sourceOnlyNotice

                PlayerClearanceSpacer()
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.top, 12)
        }
        .navigationTitle("账号同步")
        .toolbar {
            if account.isLoggedIn {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Task { await refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(isRefreshing)
                    .accessibilityLabel("刷新账号数据")
                }
            }
        }
        .task(id: account.isLoggedIn) {
            if account.isLoggedIn { await refresh() }
        }
        .sheet(isPresented: $showLogin) {
            NavigationStack {
                LoginSheet()
                    .navigationTitle("登录账号")
                    .navigationBarTitleDisplayMode(.inline)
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
        .sheet(isPresented: $showBilibiliLogin) {
            BilibiliLoginSheet()
                .environmentObject(bilibili)
        }
        .sheet(isPresented: $showQishuiLogin) {
            QishuiLoginSheet()
        }
        .sheet(isPresented: $showMiguLogin) {
            ProviderWebLoginSheet(provider: .migu) { cookie in
                try await MainActor.run {
                    try MiguSessionStore.shared.signIn(cookie: cookie)
                }
            }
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
#if os(iOS)
        .sheet(isPresented: $showDeviceCode) {
            DeviceCodeSheet()
        }
        .sheet(isPresented: $showCustomize) {
            ProfileCustomizeSheet()
        }
#endif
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
                .font(.title3.weight(.semibold))
            Text(detail)
                .font(.caption)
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
            || qishui.isLoggedIn || bilibili.isLoggedIn
#else
        account.isLoggedIn || qqMusic.isLoggedIn || kugou.isLoggedIn
#endif
    }

    /// 无平台登录时云端歌单区的提示（不让整区无声消失）。
    private var cloudPlaylistsLoginHint: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("云端歌单", systemImage: "music.note.list")
                .font(.headline)
            Text("登录网易云、QQ 音乐、酷狗、汽水或哔哩哔哩后，这里会按平台列出各自的云端歌单，可选择加入本地歌单并自动保持更新。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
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
                .font(.headline)
            Spacer(minLength: 8)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
#endif

    private var platformAccountsCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label("平台账号同步", systemImage: "person.2.badge.key.fill")
                .font(.headline)
                .foregroundStyle(Theme.accent)
                .padding(.bottom, 6)

            Text("账号登录只同步资料、歌单和历史；播放仍由当前播放策略决定。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)

            platformAccountRow(
                platformName: "网易云音乐",
                nickname: account.profile?.nickname,
                avatarURL: account.profile?.avatarUrl,
                brand: "BrandNetease",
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
                brand: "BrandQQ",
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
                brand: "BrandKugou",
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
                brand: "BrandQishui",
                loggedInDetail: "已登录 · 同步账号资料",
                loggedOutDetail: "未登录 · 扫码登录",
                isLoggedIn: qishui.isLoggedIn,
                login: { showQishuiLogin = true },
                logoutTarget: .qishui
            )
            Divider().padding(.leading, 52)
            platformAccountRow(
                platformName: "咪咕音乐",
                nickname: migu.profileName,
                avatarURL: nil,
                brand: "BrandMigu",
                loggedInDetail: "已登录 · 账号会话已保存",
                loggedOutDetail: "未登录 · 网页登录",
                isLoggedIn: migu.isLoggedIn,
                login: { showMiguLogin = true },
                logoutTarget: .migu
            )
            Divider().padding(.leading, 52)
            platformAccountRow(
                platformName: "哔哩哔哩",
                nickname: bilibili.profileName,
                avatarURL: bilibili.avatarURL,
                brand: "BrandBilibili",
                loggedInDetail: "已登录 · \(bilibili.membershipTitle ?? "普通账号")",
                loggedOutDetail: "未登录 · 扫码 / 手机号 / 网页",
                isLoggedIn: bilibili.isLoggedIn,
                login: { showBilibiliLogin = true },
                logoutTarget: .bilibili
            )
#endif
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 1)
        }
    }

#if os(iOS)
    /// 设备码与资料卡自定义：原「我的」页汇总页的两个入口，汇总页删除后挪到这里。
    private var personalProfileCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label("个人资料", systemImage: "person.crop.rectangle")
                .font(.headline)
                .foregroundStyle(Theme.accent)
                .padding(.bottom, 6)

            Text("设备码决定本机用户 ID；头像、昵称与背景图只保存在本机。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)

            platformRow(
                title: "设备码",
                subtitle: "查看、复制或恢复本机用户 ID",
                icon: "number.square",
                isLoggedIn: false
            ) { showDeviceCode = true }
            Divider().padding(.leading, 52)
            platformRow(
                title: "自定义头像和背景",
                subtitle: "资料卡昵称、头像与背景图",
                icon: "slider.horizontal.3",
                isLoggedIn: false
            ) { showCustomize = true }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 1)
        }
    }
#endif

    private var platformSyncCapabilitiesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("同步能力", systemImage: "arrow.triangle.2.circlepath")
                .font(.headline)
                .foregroundStyle(Theme.accent)

            Text("这里只展示已经接入并验证过的云端同步能力；没有接口的平台不会伪造“已同步”。本地最近播放和听歌时长仍会保留。")
                .font(.caption)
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
            syncCapabilityRow(
                title: "哔哩哔哩",
                detail: bilibili.isLoggedIn ? "收藏夹：可同步为本地歌单；听歌时长云同步：无法同步" : "未登录：登录后可同步收藏夹"
            )
#endif
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 1)
        }
    }

    private func syncCapabilityRow(title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: detail.contains("可同步") && !detail.contains("无法")
                  ? "checkmark.circle.fill" : "info.circle.fill")
                .foregroundStyle(detail.contains("可同步") && !detail.contains("无法") ? .green : .orange)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    /// Brand artwork for the four account platforms; other rows keep their symbol.
    @ViewBuilder
    private func platformMark(title: String, icon: String) -> some View {
        let brand: String? = {
            if title.contains("网易") { return "BrandNetease" }
            if title.contains("QQ") { return "BrandQQ" }
            if title.contains("酷狗") { return "BrandKugou" }
            if title.contains("汽水") { return "BrandQishui" }
            if title.contains("咪咕") { return "BrandMigu" }
            if title.contains("哔哩") { return "BrandBilibili" }
            return nil
        }()
        if let brand {
            BrandIconView(name: brand)
                .frame(width: 34, height: 34)
        } else {
            Image(systemName: icon)
                .font(.title3.weight(.semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 34)
        }
    }
    private func platformRow(
        title: String,
        subtitle: String,
        icon: String,
        isLoggedIn: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                platformMark(title: title, icon: icon)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: isLoggedIn ? "checkmark.circle.fill" : "chevron.right")
                    .foregroundStyle(isLoggedIn ? .green : .secondary)
            }
            .contentShape(Rectangle())
            .padding(.vertical, 12)
        }
        .buttonStyle(.plain)
    }

    /// 「平台账号」分区的单平台行：已登录显示账号头像与昵称，
    /// 行尾 ••• 菜单内有重新登录与退出登录（退出走二次确认）；
    /// 未登录显示平台图标与登录方式，点按打开登录。
    private func platformAccountRow(
        platformName: String,
        nickname: String?,
        avatarURL: String?,
        brand: String,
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
                        BrandIconView(name: brand)
                    }
                } else {
                    BrandIconView(name: brand)
                }
            }
            .frame(width: 34, height: 34)
            .clipShape(Circle())

            VStack(alignment: .leading, spacing: 3) {
                Text(isLoggedIn ? displayName : platformName)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(isLoggedIn ? "\(platformName) · \(loggedInDetail)" : loggedOutDetail)
                    .font(.caption)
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
            Task { await account.logout(); records = [] }
        case .qq:
            qqMusic.signOut()
        case .kugou:
            kugou.signOut()
#if os(iOS)
        case .qishui:
            qishui.signOut()
        case .migu:
            migu.signOut()
        case .bilibili:
            bilibili.signOut()
#else
        case .qishui, .migu, .bilibili:
            break
#endif
        case nil:
            break
        }
        logoutTarget = nil
    }

    private var sourceOnlyNotice: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("网易云账号与同步", systemImage: "lock.shield.fill")
                .font(.headline)
                .foregroundStyle(Theme.accent)
            Text("登录网易云后可以同步账号资料、每日推荐、云端歌单、播放记录和听歌时长。QQ 音乐、酷狗、汽水与哔哩哔哩的云端歌单可在上方「同步选项」中按平台同步到本地歌单。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Theme.accent.opacity(0.18), lineWidth: 1)
        }
    }

    private var syncCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("听歌同步", systemImage: "chart.bar.xaxis")
                .font(.headline)
            HStack(spacing: 10) {
                syncMetric(title: "本机已提交", value: syncStore.formattedDuration)
                syncMetric(title: "歌曲数", value: "\(syncStore.syncedTrackCount)")
                syncMetric(title: "状态", value: syncStore.platformStatusText)
            }
            if syncStore.remotePlayCount > 0 {
                Text("网易云云端播放次数：\(syncStore.remotePlayCount)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if syncStore.remoteRecordsError != nil {
                Text("网易云最近播放暂时无法读取；播放时长上报会在网络恢复后继续尝试。")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("播放歌曲达到有效时长后，Echo Music 会提交实际收听时长。这里显示本机已提交的累计量，网易云听歌足迹的入账结果以官方统计为准。没有可用账号音频时，LX 音源负责提供回退音频地址。")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let date = syncStore.lastSyncedAt {
                Text("最近上报 " + RelativeDateTimeFormatter().localizedString(for: date, relativeTo: .now))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else {
                Text("播放达到有效时长后会自动上报")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var cloudPlaylistsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Label("云端歌单", systemImage: "music.note.list")
                    .font(.headline)
                Spacer()
                if account.isSyncingPlaylists {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            Text("已获取 \(account.userPlaylists.count) 个歌单，包含我喜欢的音乐和收藏歌单。选择后才会加入本地歌单；已加入的歌单会在每次打开应用时检查更新。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Image(systemName: account.lastPlaylistSyncAt == nil ? "clock" : "checkmark.circle.fill")
                    .foregroundStyle(account.lastPlaylistSyncAt == nil ? Color.secondary : Color.green)
                Text(lastPlaylistSyncText)
                    .font(.caption)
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
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var lastPlaylistSyncText: String {
        guard let date = account.lastPlaylistSyncAt else { return "尚未同步云端歌单" }
        return "上次同步 \(RelativeDateTimeFormatter().localizedString(for: date, relativeTo: .now))"
    }

    private func syncMetric(title: String, value: String) -> some View {
        return VStack(alignment: .leading, spacing: 5) {
            Text(value)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var recentRecords: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("最近播放", systemImage: "clock.arrow.circlepath")
                    .font(.headline)
                Spacer()
                if isRefreshing { ProgressView().controlSize(.small) }
            }

            if let recordsError {
                Text(recordsError)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if records.isEmpty && !isRefreshing {
                Text("暂时没有播放记录。登录只用于同步账号信息，不会影响 LX 音源播放。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                TrackListView(tracks: records.map(\.song), style: .compact, source: .none, context: .recents)
            }
        }
    }

    private func refresh() async {
        guard account.isLoggedIn else { return }
        isRefreshing = true
        recordsError = nil
        defer { isRefreshing = false }

        // Refresh the account first. The previous implementation captured the
        // user ID before bootstrap(), so a stale profile could be used for the
        // first records request after login or account switching.
        await account.bootstrap()
        guard account.isLoggedIn, let uid = account.profile?.userId else {
            recordsError = "账号状态已失效，请重新登录后再试。"
            return
        }
        do {
            records = try await NeteaseAPI.playRecords(uid: uid, week: true)
            await syncStore.refreshRemoteRecords(uid: uid)
        } catch {
            recordsError = "播放记录暂时无法获取，稍后可重试。"
        }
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
                        .font(.title3.weight(.semibold))
                    Text("只会导入你勾选的歌单。之后应用每次打开都会检查已加入歌单的更新时间，有变化时自动更新本地副本。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 4)

                HStack(spacing: 12) {
                    Text("已选择 \(selectedIDs.count) / \(visiblePlaylists.count)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button(allVisiblePlaylistsSelected ? "取消全选" : "全选") {
                        toggleSelectAll()
                    }
                    .font(.subheadline.weight(.semibold))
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
        .navigationBarTitleDisplayMode(.inline)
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
                    .font(.headline)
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
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if isImported {
                            Text("已加入")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    Text("\(playlist.trackCount) 首 · \(playlist.creator?.nickname ?? "云端歌单")")
                        .font(.caption)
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
                ToastCenter.shared.show("已添加 \(report.changedCount) 个歌单，后续会自动同步更新")
                dismiss()
            } else {
                ToastCenter.shared.show("已完成部分同步，\(report.failed.count) 个歌单稍后重试")
                dismiss()
            }
        }
    }
}

#if os(iOS)
/// 账号与平台页的单平台云端歌单分区（QQ 音乐 / 酷狗 / 汽水 / 哔哩哔哩）：
/// 已登录平台恒显示分区，区内加载中 / 读取失败可重试 / 暂无歌单 /
/// 歌单卡四态，与「我的」页 PlatformPlaylistSection 同口径；
/// 同步动作复用 PlatformCloudPlaylistsCard（勾选加入本地歌单、
/// 已加入的自动保持更新）。网易云分区走 AccountStore 既有卡片。
private struct AccountCloudPlatformSection: View {
    enum Kind {
        case qq, kugou, qishui, bilibili

        var title: String {
            switch self {
            case .qq: return "QQ 音乐"
            case .kugou: return "酷狗音乐"
            case .qishui: return "汽水音乐"
            case .bilibili: return "哔哩哔哩"
            }
        }

        var source: String {
            switch self {
            case .qq: return "qq"
            case .kugou: return "kugou"
            case .qishui: return "qishui"
            case .bilibili: return "bilibili"
            }
        }

        var sourceName: String {
            self == .bilibili ? "哔哩哔哩收藏夹" : title
        }
    }

    let kind: Kind

    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore
    @EnvironmentObject private var bilibili: BilibiliSessionStore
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
        case .bilibili: return bilibili.isLoggedIn
        }
    }

    /// Reload trigger: the section's own login flag and session
    /// revision are part of the key so a login flip after the
    /// store's async profile refresh restarts the load (same
    /// reasoning as PlatformPlaylistSection.loadKey).
    private var loadKey: String {
        switch kind {
        case .qq:
            return "qq-\(qqMusic.isLoggedIn)-\(qqMusic.sessionRevision)-\(reloadNonce)"
        case .kugou:
            return "kugou-\(kugou.isLoggedIn)-\(kugou.sessionRevision)-\(reloadNonce)"
        case .qishui:
            return "qishui-\(qishui.isLoggedIn)-\(qishui.sessionRevision)-\(reloadNonce)"
        case .bilibili:
            return "bilibili-\(bilibili.isLoggedIn)-\(reloadNonce)"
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
                .font(.headline)
            Text(headerCountText)
                .font(.caption)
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
        case .bilibili:
            BrandIconView(name: "BrandBilibili")
        }
    }

    private var headerCountText: String {
        if isLoading, items.isEmpty { return "读取中" }
        if loadFailed, items.isEmpty { return "读取失败" }
        return "\(items.count) 个歌单"
    }

    @ViewBuilder
    private var stateContent: some View {
        if isLoading, items.isEmpty {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在读取歌单…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(height: 44)
        } else if loadFailed, items.isEmpty {
            Button { reloadNonce &+= 1 } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                    Text("歌单读取失败，点击重试")
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(height: 44)
            .accessibilityLabel("\(kind.title)歌单读取失败，点击重试")
        } else if items.isEmpty {
            Text("暂无歌单")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(height: 44)
        } else {
            // The shared card pads itself by the page inset; the
            // page already applies it, so cancel the duplicate.
            PlatformCloudPlaylistsCard(
                source: kind.source,
                sourceName: kind.sourceName,
                items: items
            ) {
                await load()
            }
            .padding(.horizontal, -Theme.Layout.contentInset)
        }
    }

    // MARK: - Data

    @MainActor
    private func load() async {
        guard isLoggedIn else {
            items = []
            loadFailed = false
            isLoading = false
            return
        }
        isLoading = true
        defer { isLoading = false }
        // Failures are recorded, not swallowed into an empty list:
        // the section stays visible with a retry row instead of
        // vanishing as if the platform were logged out.
        do {
            switch kind {
            case .qq:
                guard let cookie = qqMusic.cookie else {
                    throw SectionLoadError.missingCredential
                }
                let lists = try await QQMusicAPI.shared.userPlaylists(cookie: cookie)
                items = Self.unique(lists, by: \.id).map { list in
                    CloudPlaylistItem(id: list.id, name: list.name,
                                      coverURL: list.coverURL, count: list.count) {
                        try await LXCatalogService.playlistDetail(source: .tx, id: list.id).tracks
                    }
                }
            case .kugou:
                guard let cookie = await kugou.cookieWithDevice() else {
                    throw SectionLoadError.missingCredential
                }
                let lists = try await KugouAPI.shared.userPlaylists(cookie: cookie)
                items = Self.unique(lists, by: \.id).map { list in
                    CloudPlaylistItem(id: list.id, name: list.name,
                                      coverURL: list.coverURL, count: list.count) {
                        let rows = try await KugouAPI.shared.cloudPlaylistSongs(
                            id: list.id, cookie: cookie)
                        return rows.compactMap { AccountPlaylistsView.kugouTrack($0) }
                    }
                }
            case .qishui:
                guard let credential = qishui.credential else {
                    throw SectionLoadError.missingCredential
                }
                let lists = try await QishuiCatalogService.myPlaylists(credential: credential)
                items = Self.unique(lists, by: \.id).map { list in
                    CloudPlaylistItem(id: list.id, name: list.name,
                                      coverURL: list.coverURL, count: list.trackCount) {
                        let credential = await MainActor.run { QishuiSessionStore.shared.credential }
                        return try await QishuiCatalogService.playlistDetail(
                            id: list.id, ownerId: list.ownerId, limit: 1000,
                            credential: credential
                        ).tracks
                    }
                }
            case .bilibili:
                let cookie = bilibili.cookie
                let folders = try await BilibiliAPI.shared.favoriteFolders(cookie: cookie)
                items = folders.map { folder in
                    CloudPlaylistItem(id: String(folder.id), name: folder.title,
                                      coverURL: folder.coverURL, count: folder.mediaCount) {
                        var videos: [BilibiliAPI.Video] = []
                        for page in 1...8 {
                            let batch = try await BilibiliAPI.shared.favoriteVideos(
                                folderID: folder.id, page: page, pageSize: 30, cookie: cookie)
                            videos += batch
                            if batch.count < 30 { break }
                        }
                        return videos.map { Track.bilibili($0) }
                    }
                }
            }
            loadFailed = false
            DiagnosticLogStore.shared.append(
                level: .info, category: "账号与平台",
                message: "\(kind.title)云端歌单已加载",
                detail: "歌单数：\(items.count)")
            // Keep playlists the user already added up to date every
            // time the page opens (Qishui mirrors PlatformAccountPlaylists,
            // which does not auto-refresh its local copies).
            if kind != .qishui {
                await CloudPlaylistSync.refreshMirrored(
                    source: kind.source, sourceName: kind.sourceName, items: items)
            }
        } catch {
            if Task.isCancelled { return }
            items = []
            loadFailed = true
            DiagnosticLogStore.shared.append(
                level: .warning, category: "账号与平台",
                message: "\(kind.title)云端歌单读取失败",
                detail: error.localizedDescription)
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
