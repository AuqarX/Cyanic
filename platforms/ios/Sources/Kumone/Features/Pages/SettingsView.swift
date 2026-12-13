import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import AVFoundation
import PhotosUI
#endif

#if os(iOS)
/// 设置以底部浮出 sheet 呈现（MeloX 形态）：large 全屏档位贴边
/// （非 large 档位在 iOS 26 下是带边距的浮动卡片，会露出下层页面）、
/// 圆角 32，sheet 内自带 NavigationStack 逐级 push，侧滑逐级返回由
/// FullScreenPopGestureInstaller 驱动系统 pop（只挂根页面一份，
/// 不与系统边缘手势双重触发）。入口在「我的」页齿轮与 iPad 侧栏。
struct SettingsSheetView: View {
    @EnvironmentObject private var player: PlayerService

    var body: some View {
        NavigationStack {
            SettingsView()
                .appDestinations()
                .background(FullScreenPopGestureInstaller())
        }
        // 栈底铺满分组底色：push 到二级页时其安全区边缘也保持同色，
        // 与 MeloX 各页 grouped 背景铺满的效果等价。
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .environment(AppSettings.shared)
        // MeloX settings subpages read the player bridge and the two
        // system-lyric controllers from the environment.
        .environment(player.meloPlayerStore)
        .environment(player.lyricsNotificationController)
        .environment(player.floatingLyricsController)
        // 与 MeloX ContentView 设置 sheet 一致：large 档位、圆角 32、
        // 隐藏拖动条，且不设 presentationBackground——底色由各设置页
        // 根背景（systemGroupedBackground + ignoresSafeArea）承担。
        .presentationDetents([.large])
        .presentationCornerRadius(32)
        .presentationDragIndicator(.hidden)
        .onDisappear {
            // sheet 关闭后恢复底栏（sheet 期间底栏在 sheet 之下，
            // SettingsView.onAppear 置位隐藏，关闭时在这里复位）。
            BottomDockVisibilityStore.shared.setSettingsActive(false)
        }
    }
}
#endif

struct SettingsView: View {
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var account = AccountStore.shared
#if os(iOS)
    @Environment(\.dismiss) private var dismiss
    @StateObject private var lxStore = LXSourceStore.shared
    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore
    @EnvironmentObject private var bilibili: BilibiliSessionStore
    @ObservedObject private var qishui = QishuiSessionStore.shared
    @ObservedObject private var migu = MiguSessionStore.shared
    @AppStorage("moumusic.home.bilibiliActive") private var bilibiliActive = false
    @ObservedObject private var backgroundStore = BackgroundImageStore.shared
    @ObservedObject private var dynamicWallpaper = DynamicWallpaperStore.shared
    @ObservedObject private var playerAmbience = PlayerAmbienceStore.shared
#endif
    @State private var cacheSize = "计算中…"

    @State private var isClearingCache = false
    @State private var cacheProgress: Double?
    @State private var cacheClearMessage: String?
    @State private var cacheSummaries: [String: AppCacheManager.Summary] = [:]
    @State private var showEqualizer = false
    @ObservedObject private var equalizer = MoumusicEqualizer.shared
#if os(iOS)
    @State private var showSourceManager = false
    @State private var showDownloads = false
    @State private var showPlayerLayoutEditor = false
    @State private var isImportingBackgroundFile = false
    @State private var backgroundFileTarget: WallpaperScheme = .light
    private enum WallpaperScheme { case light, dark }
    @State private var waterPhoto: PhotosPickerItem?
    @State private var showFeedback = false
    @State private var showDeveloperTools = false
    @ObservedObject private var deviceReporter = DeviceReporter.shared
    @ObservedObject private var highRefresh = HighRefreshController.shared
    @AppStorage(AppAppearanceKeys.accent) private var accentRaw = AppAccent.red.rawValue
    @AppStorage(AppAppearanceKeys.disableLiquid) private var disableLiquid = false
    @AppStorage(AppAppearanceKeys.floatingEffects) private var floatingEffects = false
    @AppStorage(AppAppearanceKeys.customFont) private var customFontName = ""
    @State private var showFontImporter = false
    @AppStorage("moumusic.tabBarMinimize") private var tabBarMinimizes = true
    @AppStorage("moumusic.appLanguage") private var appLanguage = "system"
    @AppStorage("moumusic.mixWithOthers") private var mixWithOthers = false
    @AppStorage("moumusic.hapticsEnabled") private var hapticsEnabled = true
    @AppStorage("moumusic.autoPlayLast") private var autoPlayLast = false
    @AppStorage("moumusic.vipReminder") private var vipReminder = true
    @AppStorage("moumusic.qualityDowngradeNotice") private var qualityDowngradeNotice = true
    @AppStorage("moumusic.vipThirdPartyFallback") private var vipThirdPartyFallback = false
    @AppStorage("moumusic.fadeEnabled") private var fadeEnabled = true
    @AppStorage("moumusic.showDeveloperTools") private var showDeveloperToolsEntry = true
#endif
    @StateObject private var backupStore = AppDataBackupManager.shared
    @State private var isExportingBackup = false
    @State private var isImportingBackup = false
    @State private var exportDocument: MoumusicBackupFileDocument?
    @State private var showRestoreConfirm = false

    /// 主页与二级页共用一份搜索词：主页跨分区命中页面行，
    /// 二级页按组过滤本页设置项。
    @State private var settingsQuery = ""

    /// iPad 横屏走左侧功能栏，没有会随滚动收起的底栏，因此只在竖屏（或手机）显示该开关。
    private var hidesTabBarMinimizeToggle: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
            && UIScreen.main.bounds.width > UIScreen.main.bounds.height
        #else
        false
        #endif
    }

    var body: some View {
        settingsPresentation
    }

    private var settingsContent: some View {
#if os(iOS)
        settingsHome
            .navigationDestination(for: SettingsPage.self) { page in
                settingsDetailPage(page)
            }
#else
        settingsMacContent
#endif
    }

    // MARK: - 主页（六分区）

#if os(iOS)
    private var settingsHome: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                if isAccountRowVisible {
                    accountRow
                }
                if trimmedQuery.isEmpty {
                    ForEach(Self.sections) { section in
                        settingsSection(section.title) {
                            ForEach(Array(section.pages.enumerated()), id: \.offset) { index, page in
                                if index > 0 {
                                    Divider().padding(.leading, 58)
                                }
                                settingsPageRow(page)
                            }
                        }
                    }
                } else {
                    let matchedPages = SettingsPage.allCases.filter { isPageVisible($0) }
                    if matchedPages.isEmpty && !isRestoreRowVisible {
                        Text("没有找到匹配的设置项")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    } else if !matchedPages.isEmpty {
                        settingsSection("搜索结果") {
                            ForEach(Array(matchedPages.enumerated()), id: \.offset) { index, page in
                                if index > 0 {
                                    Divider().padding(.leading, 58)
                                }
                                settingsPageRow(page)
                            }
                        }
                    }
                }
                if isRestoreRowVisible {
                    restoreSection
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 88)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(Color.clear)
        .tint(Theme.accent)
        .overlay(alignment: .bottom) {
            SettingsFloatingSearchBar(query: $settingsQuery)
        }
        .navigationTitle("Echo Music")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 8) {
                    appIconImage
                    Text("Echo Music")
                        .font(.headline)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                closeButton
            }
        }
        // MeloX 根背景：systemGroupedBackground 铺满安全区，
        // sheet 不设 presentationBackground 时底色由此承担、贴边无缝。
        .background { settingsPageFill.ignoresSafeArea() }
    }

    /// 顶部账号行：跟随当前平台显示该平台的头像、昵称与平台名
    /// （与「我的」页账号区同源），点击进账号与平台页。
    /// 各平台 session store 均为 ObservableObject，平台切换或
    /// 登录态变化时卡片即时刷新。
    private var accountRow: some View {
        NavigationLink(value: Destination.accountSync) {
            HStack(spacing: 16) {
                accountRowAvatar
                VStack(alignment: .leading, spacing: 5) {
                    Text(accountRowInfo.nickname)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(accountRowInfo.subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .frame(minHeight: 100)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(settingsCardFill, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    @ViewBuilder
    private var accountRowAvatar: some View {
        CachedAsyncImage(url: accountRowInfo.avatarURL?.resizedImageURL(160)) {
            Group {
                if let brand = accountRowInfo.brand {
                    BrandIconView(name: brand)
                } else {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 60))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 60, height: 60)
        .clipShape(Circle())
    }

    private struct AccountRowInfo {
        let nickname: String
        let subtitle: String
        let avatarURL: String?
        let brand: String?
    }

    /// 当前平台口径与 MyProfileView.activeProfilePlatform 一致：
    /// 哔哩哔哩模式开启时以哔哩哔哩为准，其余按平台切换所选平台。
    private var accountRowInfo: AccountRowInfo {
        if bilibiliActive, settings.bilibiliMode != .disabled {
            return AccountRowInfo(
                nickname: bilibili.isLoggedIn ? (bilibili.profileName ?? "哔哩哔哩") : "未登录",
                subtitle: bilibili.isLoggedIn
                    ? "哔哩哔哩账号 · 账号与平台"
                    : "点击登录哔哩哔哩，同步收藏与资料",
                avatarURL: bilibili.isLoggedIn ? bilibili.avatarURL : nil,
                brand: "BrandBilibili")
        }
        let platform = settings.homeRecommendationMode == .netease
            ? LXCatalogPlatform.wy : settings.homeRecommendationPlatform
        switch platform {
        case .wy:
            return AccountRowInfo(
                nickname: account.profile?.nickname ?? "未登录",
                subtitle: account.isLoggedIn
                    ? "网易云账号 · 账号与平台"
                    : "点击登录网易云，同步歌单与播放记录",
                avatarURL: account.profile?.avatarUrl,
                brand: "BrandNetease")
        case .tx:
            return AccountRowInfo(
                nickname: qqMusic.isLoggedIn ? (qqMusic.profileName ?? "QQ 音乐") : "未登录",
                subtitle: qqMusic.isLoggedIn
                    ? "QQ 音乐账号 · 账号与平台"
                    : "点击登录 QQ 音乐，同步歌单与收藏",
                avatarURL: qqMusic.isLoggedIn ? qqMusic.avatarURL : nil,
                brand: "BrandQQ")
        case .kg:
            return AccountRowInfo(
                nickname: kugou.isLoggedIn ? (kugou.profileName ?? "酷狗音乐") : "未登录",
                subtitle: kugou.isLoggedIn
                    ? "酷狗音乐账号 · 账号与平台"
                    : "点击登录酷狗音乐，同步歌单与收藏",
                avatarURL: kugou.isLoggedIn ? kugou.avatarURL : nil,
                brand: "BrandKugou")
        case .sd:
            return AccountRowInfo(
                nickname: qishui.isLoggedIn ? (qishui.profileName ?? "汽水音乐") : "未登录",
                subtitle: qishui.isLoggedIn
                    ? "汽水音乐账号 · 账号与平台"
                    : "点击登录汽水音乐，同步歌单与收藏",
                avatarURL: qishui.isLoggedIn ? qishui.avatarURL : nil,
                brand: "BrandQishui")
        case .mg:
            return AccountRowInfo(
                nickname: migu.isLoggedIn ? (migu.profileName ?? "咪咕音乐") : "未登录",
                subtitle: migu.isLoggedIn
                    ? "咪咕音乐账号 · 账号与平台"
                    : "点击登录咪咕音乐，保存账号会话",
                avatarURL: nil,
                brand: "BrandMigu")
        default:
            return AccountRowInfo(
                nickname: "未登录",
                subtitle: "\(platform.displayName)暂无账号登录 · 账号与平台",
                avatarURL: nil,
                brand: nil)
        }
    }

    /// 还原分区：对齐 MeloX 还原卡（标题 .headline、卡片圆角 26、
    /// 说明文字 .footnote 位于卡片下方）。
    private var restoreSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("还原")
                .font(.headline)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
            VStack(alignment: .leading, spacing: 0) {
                restoreRow
            }
            .background(settingsCardFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            Text("播放、歌词、界面、壁纸、氛围与锁屏设置回到默认值")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
        }
    }

    private var restoreRow: some View {
        Button(role: .destructive) {
            showRestoreConfirm = true
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(.red)
                    .frame(width: 30)
                Text("恢复默认设置")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.red)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .frame(minHeight: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func settingsPageRow(_ page: SettingsPage) -> some View {
        NavigationLink(value: page) {
            HStack(spacing: 14) {
                Image(systemName: page.icon)
                    .font(.title3.weight(.medium))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 3) {
                    Text(page.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(page.summary)
                        .font(.caption)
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
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 小号灰色段标题 + 圆角卡片。
    private func settingsSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .background(settingsCardFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
    }

    /// 关闭钮对齐 MeloX 主页工具栏（系统 xmark 图标钮，无自绘圆底）。
    private var closeButton: some View {
        Button {
            dismiss()
        } label: {
            Image(systemName: "xmark")
        }
        .accessibilityLabel("关闭设置")
    }

    /// 头部图标：用户深浅两版波浪图（SettingsHeaderIcon），
    /// 尺寸与圆角对齐 MeloX 头部（28×28、连续圆角 7）。
    private var appIconImage: some View {
        SettingsHeaderIconView()
    }
#endif

    // MARK: - 二级页

#if os(iOS)
    private func settingsDetailPage(_ page: SettingsPage) -> some View {
        Group {
            switch page {
            case .lyrics:
                LyricsSettingsView()
            case .systemLyrics:
                SystemPlaybackSettingsView {
                    lockScreenAppearanceGroup
                }
            case .floatingLyrics:
                FloatingLyricsSettingsView()
            default:
                ScrollView {
                    VStack(alignment: .leading, spacing: 32) {
                        pageGroups(page)
                        if !page.groups.contains(where: { isGroupVisible($0) }) {
                            Text("没有找到匹配的设置项")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 40)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 88)
                }
                .scrollIndicators(.hidden)
                .scrollDismissesKeyboard(.interactively)
                .background(Color.clear)
                .tint(Theme.accent)
                .overlay(alignment: .bottom) {
                    SettingsFloatingSearchBar(query: $settingsQuery)
                }
                .navigationTitle(page.title)
                .navigationBarTitleDisplayMode(.inline)
                .background(settingsPageFill)
            }
        }
    }
#endif

#if os(macOS)
    /// macOS 无 sheet 形态：六分区全部组内联一页滚动展示，
    /// 组内容与 iOS 二级页共用同一套构建函数。
    private var settingsMacContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                ForEach(SettingsPage.allCases) { page in
                    pageGroups(page)
                }
                settingsGroupCard("还原") {
                    Button("恢复默认设置") {
                        showRestoreConfirm = true
                    }
                    Text("播放、歌词、界面、壁纸、氛围与锁屏设置回到默认值；不影响账号登录与收藏、歌单、下载数据。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 30)
        }
        .scrollIndicators(.hidden)
        .navigationTitle("设置")
        .frame(width: 440, height: 520)
    }
#endif

    @ViewBuilder
    private func pageGroups(_ page: SettingsPage) -> some View {
        switch page {
        case .playbackAudio:
            playbackAudioGroup
            playbackBehaviorGroup
        case .playerInterface:
            playerInterfaceGroup
            wallpaperAmbienceGroup
        case .lyrics, .systemLyrics, .floatingLyrics:
            // iOS 上由 settingsDetailPage 直接呈现 MeloX 页；
            // 此处仅 macOS 内联占位。
            settingsGroupCard(page.title) {
                Text("歌词设置在 iOS 上提供。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .plugins:
            pluginsGroup
        case .storage:
            storageGroup
            backupGroup
        case .pageAndTabBar:
            pageAndTabBarGroup
        case .general:
            generalGroup
        case .about:
            aboutGroup
        }
    }

    // MARK: - 分组卡片

    /// 二级页组卡片：小号灰色段标题 + 圆角卡片，组内控件常显；
    /// 搜索时按组标题与关键词过滤整组显隐。
    @ViewBuilder
    private func settingsGroupCard<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        if isGroupVisible(title) {
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                VStack(alignment: .leading, spacing: 14) {
                    content()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(settingsCardFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            }
        }
    }

    private var settingsCardFill: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color.primary.opacity(0.05)
        #endif
    }

    private var settingsPageFill: Color {
        #if os(iOS)
        Color(uiColor: .systemGroupedBackground)
        #else
        Color.clear
        #endif
    }

    private var appVersion: String {
        ReleaseChecker.currentDisplayVersion
    }

    // MARK: - 1. 播放器

    private var playbackAudioGroup: some View {
        settingsGroupCard("播放与音频") {
            Picker("播放来源", selection: $settings.playbackSourceMode) {
                ForEach(PlaybackSourceMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
#if os(iOS)
            .pickerStyle(.segmented)
#endif
            Text(settings.playbackSourceMode.explanation)
                .font(.caption)
                .foregroundStyle(.secondary)

            Label("重要：自动模式先请求已登录账号能提供的完整音频；如果官方接口只返回试听片段或目标音质不可用，再回退到已启用的三方音源，避免歌曲播放 30 秒后停止。", systemImage: "exclamationmark.triangle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)

            qualityTierSection

            Text("自动模式先尝试对应平台已登录账号的官方音源；账号不可用时再按顺序回退到 LX。最终显示以接口实际返回的音质为准，不会把请求档位当成真实音质。")
                .font(.caption)
                .foregroundStyle(.secondary)

#if os(iOS)
            Toggle("播放失败时切换平台", isOn: $settings.enableSourcePlatformFallback)
            Text(settings.enableSourcePlatformFallback
                 ? "当前平台无法播放时，允许音源尝试其他平台的同名歌曲。"
                 : "单平台模式：只使用歌曲标记的平台，不跨平台匹配。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("账号模式下用第三方音源播放会员歌曲", isOn: $vipThirdPartyFallback)
            Text("仅在播放来源为「账号音源（官方）」、账号不是会员、而歌曲需要会员时生效；会员账号始终使用账号音源播放会员歌曲。汽水只返回试听片段时，会自动尝试第三方音源补完整版。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("第三方音源播放会员歌时提醒", isOn: $vipReminder)
            Toggle("音质降级时提示", isOn: $qualityDowngradeNotice)
            Text("所选音质（如母带、环绕声）这首歌没有、改按较低音质播放时，是否弹出提示。关闭后只在诊断日志里记录。")
                .font(.caption)
                .foregroundStyle(.secondary)
#endif
            Button {
                showEqualizer = true
            } label: {
                HStack {
                    Label("均衡器", systemImage: "waveform.path.ecg")
                    Spacer()
                    Text(equalizer.isEnabled ? "已开启" : "已关闭")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 44)
            VStack(alignment: .leading, spacing: 6) {
                Text("左右声道")
                    .font(.subheadline.weight(.semibold))
                HStack(spacing: 10) {
                    Text("左")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { equalizer.balance },
                            set: { newValue in
                                #if os(iOS)
                                let previous = (equalizer.balance * 2).rounded()
                                let next = (newValue * 2).rounded()
                                if previous != next { Haptics.tick() }
                                let wasCentered = abs(equalizer.balance) < 0.02
                                #endif
                                equalizer.setBalance(newValue)
                                #if os(iOS)
                                // 声道刚离开居中时，当前流若挂不上处理 tap，按 320k 重新解析让平衡立即生效。
                                if wasCentered, abs(newValue) >= 0.02 {
                                    PlayerService.shared.restartCurrentForAudioProcessing()
                                }
                                #endif
                            }
                        ),
                        in: -1...1
                    )
                    Text("右")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 0) {
                    ForEach(0..<5, id: \.self) { index in
                        Capsule()
                            .fill(Color.secondary.opacity(index == 2 ? 0.9 : 0.45))
                            .frame(width: 1.5, height: index == 2 ? 10 : 6)
                        if index < 4 { Spacer(minLength: 0) }
                    }
                }
                .padding(.horizontal, 28)
                Text(equalizer.balance > 0.02 ? "偏右" : (equalizer.balance < -0.02 ? "偏左" : "居中"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("调整声道平衡时为保证实时处理，最高按 320k 播放。")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .frame(minHeight: 44)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("左右声道平衡")
#if os(iOS)
            Toggle("人声分离", isOn: $settings.vocalSeparationEnabled)
            Text(settings.vocalSeparationEnabled
                 ? "播放器右侧会出现人声 / 原声 / 伴奏推子：向上推接近人声，向下推接近伴奏，居中为原声。"
                 : "打开后可在播放器右侧调节人声与伴奏比例。")
                .font(.caption)
                .foregroundStyle(.secondary)
            if settings.vocalSeparationEnabled {
                Text("通过中置声道分离实现：人声会被增强或抵消，低频鼓点会尽量保留。为保证实时处理，开启时最高按 320k 播放。")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
#endif
            Text("音频会按播放来源设置选择账号音源或已导入的 LX 音源；歌词、封面和评论仍按歌曲平台获取。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("音质也可在搜索页与歌曲播放页的音质菜单里调整；可用档位由账号接口或当前 LX 音源实际返回的数据共同决定。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// 期望音质分区：无线 / 蜂窝两行横条，滑动条在低→高
    /// 档位间吸附选择，当前网络那行带「当前网络」徽标；
    /// 「总是最高」打开时两行暂不生效。
    private var qualityTierSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("期望音质")
                .font(.headline)

            Toggle("总是最高音质", isOn: $settings.alwaysHighestQuality)
            Text("打开后不分网络，始终请求最高档位；歌曲或账号不支持时自动降级。")
                .font(.caption)
                .foregroundStyle(.secondary)

            Group {
                qualityTierRow(
                    title: "无线网络播放音质",
                    systemImage: "wifi",
                    isCurrentNetwork: !settings.isCellularConnection,
                    selection: Binding(
                        get: { settings.wifiAudioQuality },
                        set: { settings.wifiAudioQuality = $0; QualitySupport.rememberChoice($0) }
                    )
                )
                qualityTierRow(
                    title: "蜂窝网络播放音质",
                    systemImage: "cellularbars",
                    isCurrentNetwork: settings.isCellularConnection,
                    selection: Binding(
                        get: { settings.cellularAudioQuality },
                        set: { settings.cellularAudioQuality = $0 }
                    )
                )
            }
            .disabled(settings.alwaysHighestQuality)
            .opacity(settings.alwaysHighestQuality ? 0.55 : 1)

            Text("按当前网络使用对应的期望音质（标准 128k、极高 320k、无损 16bit、Hi-Res 24bit，不足时降级，超清母带为音源可提供的最高音质），下一首开始生效。音质受歌曲版权和账号权限限制；均衡器、左右声道或人声分离开启时，为保证实时处理最高按 320k 播放。无法判断网络类型时按无线网络档位播放。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func qualityTierRow(title: String, systemImage: String,
                                isCurrentNetwork: Bool,
                                selection: Binding<AudioQuality>) -> some View {
        let tiers = AudioQuality.tiersLowToHigh
        let indexBinding = Binding<Double>(
            get: { Double(tiers.firstIndex(of: selection.wrappedValue) ?? 0) },
            set: { newValue in
                let index = min(max(Int(newValue.rounded()), 0), tiers.count - 1)
                if tiers[index] != selection.wrappedValue {
                    #if os(iOS)
                    Haptics.tick()
                    #endif
                    selection.wrappedValue = tiers[index]
                }
            }
        )
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label(title, systemImage: systemImage)
                    .font(.body.weight(.medium))
                if isCurrentNetwork {
                    Text("当前网络")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Theme.accent.opacity(0.14), in: Capsule())
                }
                Spacer()
                Text(selection.wrappedValue.displayName)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.accent)
            }
            Slider(value: indexBinding, in: 0...Double(tiers.count - 1), step: 1)
                .accessibilityLabel(title)
                .accessibilityValue(selection.wrappedValue.displayName)
            HStack(spacing: 0) {
                ForEach(tiers) { tier in
                    Text(tier.shortName)
                        .font(.system(size: 10, weight: tier == selection.wrappedValue ? .bold : .regular))
                        .foregroundStyle(tier == selection.wrappedValue ? Theme.accent : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .frame(minHeight: 44)
    }

    private var playbackBehaviorGroup: some View {
        settingsGroupCard("播放行为") {
#if os(iOS)
            Toggle("与其他音频同时播放", isOn: $mixWithOthers)
                .onChange(of: mixWithOthers) { value in
                    let options: AVAudioSession.CategoryOptions = value ? [.mixWithOthers] : []
                    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: options)
                }
            Toggle("播放暂停淡入淡出", isOn: $fadeEnabled)
            Toggle("启动时自动播放上次歌曲", isOn: $autoPlayLast)
            Toggle("划掉后台后从上次位置继续", isOn: $settings.resumePlaybackPosition)
            Text(settings.resumePlaybackPosition
                 ? "重新打开应用时，会从上次听到的进度继续播放。"
                 : "重新打开应用时，当前歌曲从头播放。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("拔出耳机自动暂停", isOn: $settings.autoPauseOnRouteChange)
            Text(settings.autoPauseOnRouteChange
                 ? "断开耳机、车载或蓝牙输出时自动暂停当前歌曲。"
                 : "断开输出设备时继续播放，请确认周围环境适合播放。")
                .font(.caption)
                .foregroundStyle(.secondary)
            MiniPlayerGestureSettingsView()
#else
            Text("播放行为设置在 iOS 上提供。")
                .font(.caption)
                .foregroundStyle(.secondary)
#endif
        }
    }

    private var playerInterfaceGroup: some View {
        settingsGroupCard("播放器界面") {
#if os(iOS)
            Picker("播放器模式", selection: $settings.nowPlayingMode) {
                ForEach(NowPlayingMode.pickerCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            Text("选择播放页的布局风格；沉浸、经典、简洁、歌词、唱片和唱片架互不覆盖。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                showPlayerLayoutEditor = true
            } label: {
                Label("自定义歌词布局", systemImage: "slider.horizontal.3")
            }
            .frame(minHeight: 44)
            Text("调整歌词缩放、歌词行距和当前选中歌词大小，所有播放器模式共用并自动保存。")
                .font(.caption)
                .foregroundStyle(.secondary)
#else
            Text("播放器界面设置在 iOS 上提供。")
                .font(.caption)
                .foregroundStyle(.secondary)
#endif
        }
    }

    private var wallpaperAmbienceGroup: some View {
        settingsGroupCard("壁纸与氛围") {
#if os(iOS)
            Toggle("启用动态壁纸", isOn: Binding(
                get: { dynamicWallpaper.isEnabled },
                set: { enabled in
                    dynamicWallpaper.isEnabled = enabled
                    if enabled {
                        dynamicWallpaper.syncToApp = true
                    }
                }
            ))
            Picker("动态样式", selection: $dynamicWallpaper.kind) {
                ForEach(DynamicWallpaperKind.allCases) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }
            .pickerStyle(.menu)
            Text(dynamicWallpaper.kind.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
            if dynamicWallpaper.kind == .dots {
                Picker("点阵样式", selection: $dynamicWallpaper.dotsStyleRaw) {
                    Text("波浪").tag("wavy")
                    Text("山脉").tag("mountains")
                    Text("海洋").tag("ocean")
                    Text("站立波").tag("standing")
                    Text("流动").tag("flow")
                    Text("等离子").tag("plasma")
                    Text("蛇形").tag("snake")
                }
                .pickerStyle(.menu)
            }
            if dynamicWallpaper.kind == .water {
                PhotosPicker(selection: $waterPhoto, matching: .images) {
                    Label("上传一张图片作为水面内容", systemImage: "photo")
                }
            }
            HStack {
                Text("显示强度")
                Slider(value: $dynamicWallpaper.intensity, in: 0.2...1.0)
                Text(String(format: "%.0f%%", dynamicWallpaper.intensity * 100))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)
            }

            Divider()
            Text("自定义壁纸")
                .font(.subheadline.weight(.semibold))
            VStack(alignment: .leading, spacing: 10) {
                wallpaperPicker(
                    title: "浅色模式壁纸",
                    image: backgroundStore.image,
                    selection: $backgroundStore.photoSelection,
                    fileFlag: .light
                )
                wallpaperPicker(
                    title: "深色模式壁纸",
                    image: backgroundStore.darkImage,
                    selection: $backgroundStore.darkPhotoSelection,
                    fileFlag: .dark
                )
                backgroundBlurControl
                Text("浅色和深色各自一张图。只设置其中一张时，另一种外观会沿用这张图。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()
            Text("壁纸同步")
                .font(.subheadline.weight(.semibold))
            Toggle("同步到应用页面", isOn: wallpaperSyncToApp)
            Toggle("同步到播放页", isOn: wallpaperSyncToPlayer)
            Text("动态壁纸与自定义壁纸共用这两个开关；动态壁纸启用时优先显示，静态背景仍会保留。动态壁纸会在应用进入后台或开启减少动态效果时自动暂停。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()
            Text("播放器氛围")
                .font(.subheadline.weight(.semibold))
            Toggle("封面动态氛围", isOn: $playerAmbience.isEnabled)
            Text("来自 Beans 的封面主色光晕；它和全局动态壁纸是两套独立效果。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Text("呼吸光晕")
                Slider(value: $playerAmbience.breath, in: 0...1)
                Text(String(format: "%.0f%%", playerAmbience.breath * 100))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)
            }

            Picker("背景浮尘", selection: $playerAmbience.dustMode) {
                ForEach(MoumusicPlayerDustMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            if playerAmbience.dustMode == .snow {
                HStack {
                    Text("浮尘密度")
                    Slider(value: $playerAmbience.dustDensity, in: 0.25...2.5)
                    Text(String(format: "%.1fx", playerAmbience.dustDensity))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .trailing)
                }
                HStack {
                    Text("浮尘大小")
                    Slider(value: $playerAmbience.dustSize, in: 0.6...3.2)
                    Text(String(format: "%.1fx", playerAmbience.dustSize))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .trailing)
                }
            }
#else
            Text("壁纸与氛围设置在 iOS 上提供。")
                .font(.caption)
                .foregroundStyle(.secondary)
#endif
        }
    }

#if os(iOS)
    /// 壁纸同步总开关：动态壁纸与自定义壁纸共用一组开关，
    /// 一个开关同时写两个 store 的对应值；读取时动态壁纸
    /// 启用则以动态壁纸的值为准（动态优先规则不变）。
    private var wallpaperSyncToApp: Binding<Bool> {
        Binding(
            get: { dynamicWallpaper.isEnabled ? dynamicWallpaper.syncToApp : backgroundStore.syncToApp },
            set: { value in
                dynamicWallpaper.syncToApp = value
                backgroundStore.syncToApp = value
            }
        )
    }

    private var wallpaperSyncToPlayer: Binding<Bool> {
        Binding(
            get: { dynamicWallpaper.isEnabled ? dynamicWallpaper.syncToPlayer : backgroundStore.syncToPlayer },
            set: { value in
                dynamicWallpaper.syncToPlayer = value
                backgroundStore.syncToPlayer = value
            }
        )
    }
#endif

    // MARK: - 2. 系统与扩展歌词

    /// Echo 锁屏外观设置（沉浸封面 / 动态封面 / 低分辨率）：非歌词
    /// 设置，按「非歌词设置内容不变」保留，注入在 MeloX 系统歌词
    /// 显示页（SystemPlaybackSettingsView）顶部「显示收藏按钮」
    /// 之后。旧锁屏歌词开关与位置（lockScreenLyricsEnabled /
    /// lockScreenLyricPosition）已由 MeloX 系统歌词与实时活动
    /// 设置取代，不再呈现；MeloX 的「锁屏全屏封面」开关已删除，
    /// 锁屏封面统一由下面两个开关控制。
#if os(iOS)
    private var lockScreenAppearanceGroup: some View {
        MeloXSettingsCard(
            title: "锁屏外观",
            footerText: "锁屏沉浸式封面只控制静态沉浸封面；锁屏动态封面单独开启即可生效，开启动态时优先显示动态封面。动态封面只影响锁屏与灵动岛展示，不会改变实际播放的音质。低电量模式下系统可能自动停用动态封面。"
        ) {
            Toggle("锁屏沉浸式封面", isOn: $settings.lockScreenImmersiveArtwork)
            Toggle("锁屏动态封面", isOn: $settings.lockScreenAnimatedArtworkAutoPlay)
            if settings.lockScreenAnimatedArtworkAutoPlay {
                Toggle("动态封面使用低分辨率", isOn: $settings.lockScreenAnimatedArtworkLowResolution)
                    .padding(.leading, 12)
            }
        }
    }
#endif

    // MARK: - 3. 内容与存储

    private var pluginsGroup: some View {
        settingsGroupCard("音乐插件源") {
#if os(iOS)
            sourceManagerRow
            Text("音源管理是独立页面：可导入文件或在线链接、切换当前音源，并测试 musicUrl 接口。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
#endif
            NavigationLink {
                NavigationStack {
                    BilibiliSettingsView()
                        .environmentObject(settings)
                        .background(FullScreenPopGestureInstaller())
                }
            } label: {
                Label("打开 B 站独立设置", systemImage: "slider.horizontal.3")
            }
            .frame(minHeight: 44)
            Text("视频、音频和首页推荐客户端已移到独立页面，不再和全局音源设置混在一起。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var storageGroup: some View {
        settingsGroupCard("存储管理") {
            LabeledContent("图片缓存", value: cacheSize)
            ForEach(AppCacheManager.CacheCategory.allCases) { category in
                Button {
                    clearCache(category)
                } label: {
                    HStack(spacing: 10) {
                        Label(category.displayName, systemImage: category.symbolName)
                        Spacer(minLength: 8)
                        if let summary = cacheSummaries[category.rawValue] {
                            Text("\(summary.fileCount) · \(ByteCountFormatter.string(fromByteCount: summary.byteCount, countStyle: .file))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Image(systemName: "trash")
                            .foregroundStyle(.red)
                    }
                }
                .disabled(isClearingCache)
                .frame(minHeight: 44)
            }
            Button("清除缓存") { clearCache() }
#if os(iOS)
            if let cacheProgress {
                ProgressView(value: cacheProgress)
                Text("正在清理缓存 \(Int(cacheProgress * 100))%")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let cacheClearMessage {
                Text(cacheClearMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button {
                showDownloads = true
            } label: {
                Label("下载管理", systemImage: "arrow.down.circle")
            }
#endif
        }
    }

    private var backupGroup: some View {
        settingsGroupCard("数据备份与恢复") {
            Toggle("自动备份到 iCloud", isOn: $backupStore.automaticICloudBackup)
            Text("只备份本地收藏、歌单和应用设置；账号 Cookie、Token 和密码不会导出或上传。未启用 iCloud 时仍可使用文件备份。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 12) {
                Button {
                    exportDocument = backupStore.prepareExportDocument()
                    isExportingBackup = exportDocument != nil
                } label: {
                    Label("导出备份", systemImage: "square.and.arrow.up")
                }

                Button {
                    isImportingBackup = true
                } label: {
                    Label("导入恢复", systemImage: "square.and.arrow.down")
                }
            }

            Button {
                _ = backupStore.restoreFromICloud()
            } label: {
                Label(
                    backupStore.isICloudAvailable ? "立即从 iCloud 恢复" : "iCloud 不可用",
                    systemImage: backupStore.isICloudAvailable ? "icloud.and.arrow.down" : "icloud.slash"
                )
            }
            .disabled(!backupStore.isICloudAvailable)

            if let lastBackupDate = backupStore.lastBackupDate {
                LabeledContent("上次 iCloud 备份", value: lastBackupDate.formatted(date: .abbreviated, time: .shortened))
            }
            if !backupStore.statusMessage.isEmpty {
                Text(backupStore.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 4. 界面与应用

    private var pageAndTabBarGroup: some View {
        settingsGroupCard("页面与标签栏") {
#if os(iOS)
            if !hidesTabBarMinimizeToggle {
                Toggle("滚动时收起底栏", isOn: $tabBarMinimizes)
            }
            Toggle("关闭液态模式", isOn: $disableLiquid)
            Text("关闭后卡片和按钮使用普通半透明材质，更省电。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("全局漂浮特效", isOn: $floatingEffects)
            Toggle("触摸反馈", isOn: $hapticsEnabled)
            Text("点击按钮、卡片时让手机轻微震动一下。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("强制 120Hz", isOn: $highRefresh.isForced)
            Text("默认跟随系统；开启后保持最高刷新率，耗电会增加。")
                .font(.caption)
                .foregroundStyle(.secondary)
#else
            Text("页面与标签栏设置在 iOS 上提供。")
                .font(.caption)
                .foregroundStyle(.secondary)
#endif
        }
    }

    private var generalGroup: some View {
        settingsGroupCard("通用") {
            VStack(alignment: .leading, spacing: 10) {
                Text("主题").font(.subheadline.weight(.semibold))
                AppearancePicker(selection: $settings.appearance)
            }
#if os(iOS)
            VStack(alignment: .leading, spacing: 10) {
                Text("强调色").font(.subheadline.weight(.semibold))
                HStack(spacing: 12) {
                    ForEach(AppAccent.allCases) { accent in
                        Button {
                            accentRaw = accent.rawValue
                            settings.objectWillChange.send()
                        } label: {
                            Circle()
                                .fill(accent.color)
                                .frame(width: 30, height: 30)
                                .overlay {
                                    if accentRaw == accent.rawValue {
                                        Image(systemName: "checkmark")
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(.white)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(accent.displayName)
                    }
                }
                Text("部分界面需重新打开页面后才会应用新颜色。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Picker("语言", selection: $appLanguage) {
                Text("跟随系统").tag("system")
                Text("简体中文").tag("zh-Hans")
                Text("English").tag("en")
            }
            .onChange(of: appLanguage) { value in
                if value == "system" {
                    UserDefaults.standard.removeObject(forKey: "AppleLanguages")
                } else {
                    UserDefaults.standard.set([value], forKey: "AppleLanguages")
                }
                ToastCenter.shared.show("语言将在重新打开 App 后生效")
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "textformat")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 30, height: 30)
                        .background(Theme.accent.opacity(0.14),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("第三方字体")
                            .font(.subheadline.weight(.medium))
                        Text(customFontName.isEmpty ? "系统默认" : customFontName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if !customFontName.isEmpty {
                        Button("恢复默认") {
                            AppFontStore.shared.clear()
                            customFontName = ""
                        }
                        .font(.caption.weight(.medium))
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                }
                Button {
                    showFontImporter = true
                } label: {
                    Label("导入字体文件", systemImage: "square.and.arrow.down")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background(Theme.accent.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Theme.accent.opacity(0.22), lineWidth: 0.8)
                        }
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.accent)
                .sheet(isPresented: $showFontImporter) {
                    FontDocumentPicker { url in
                        showFontImporter = false
                        if let name = AppFontStore.shared.install(url) {
                            customFontName = name
                            ToastCenter.shared.show("已使用 \(name)")
                        } else {
                            ToastCenter.shared.show("这个字体无法安装")
                        }
                    } onCancel: {
                        showFontImporter = false
                    }
                    .ignoresSafeArea()
                }
                Text("支持导入 ttf 或 otf。导入后重新打开页面即可看到效果。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
#endif
        }
    }

    // MARK: - 5. 关于与开发

    private var aboutGroup: some View {
        settingsGroupCard("关于 Echo Music") {
            LabeledContent("版本", value: appVersion)
#if os(iOS)
            NavigationLink {
                DiagnosticLogView()
            } label: {
                Label("诊断日志", systemImage: "waveform.path.ecg")
            }
            Button {
                showFeedback = true
            } label: {
                Label("提交反馈", systemImage: "bubble.left.and.text.bubble.right")
            }
            if deviceReporter.isDeveloper {
                Toggle("显示开发者工具", isOn: $showDeveloperToolsEntry)
                if showDeveloperToolsEntry {
                    Button {
                        showDeveloperTools = true
                    } label: {
                        Label("开发者工具", systemImage: "hammer")
                    }
                }
            }
#endif
        }
    }

    // MARK: - 6. 还原

    /// 恢复默认设置：逐项写回各 store 初始化默认值。只碰设置键，
    /// 账号登录（Cookie/Token）、收藏、歌单与下载数据一律不动；
    /// 壁纸图片保留，只重置其开关与模糊。SettingsManager 逐项
    /// 赋值触发 @Published 刷新，界面即时反映。
    private func restoreDefaultSettings() {
        settings.wifiAudioQuality = .exhigh
        settings.cellularAudioQuality = .exhigh
        settings.alwaysHighestQuality = false
        QualitySupport.rememberChoice(.exhigh)
        settings.playbackSourceMode = .automatic
        settings.appearance = .auto
#if os(iOS)
        settings.nowPlayingMode = .immersive
        settings.lockScreenImmersiveArtwork = true
        settings.lockScreenAnimatedArtworkAutoPlay = true
        settings.lockScreenAnimatedArtworkLowResolution = false
        // 歌词设置已换 MeloX AppSettings，统一走其重置入口。
        AppSettings.shared.resetLyrics()
#endif
        settings.enableUnblock = false
        settings.autoCheckUpdates = true
        settings.homeRecommendationMode = .lx
        settings.homeRecommendationPlatform = .wy
        settings.enableSourcePlatformFallback = true
        settings.autoPauseOnRouteChange = true
        settings.resumePlaybackPosition = true
        settings.vocalSeparationEnabled = false
        settings.bilibiliMode = .watch
        settings.bilibiliDanmakuEnabled = true
        settings.bilibiliRecommendationSource = .app
        settings.objectWillChange.send()

#if os(iOS)
        accentRaw = AppAccent.red.rawValue
        settings.objectWillChange.send()
        disableLiquid = false
        floatingEffects = false
        AppFontStore.shared.clear()
        customFontName = ""
        tabBarMinimizes = true
        appLanguage = "system"
        UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        mixWithOthers = false
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
        hapticsEnabled = true
        autoPlayLast = false
        vipReminder = true
        qualityDowngradeNotice = true
        vipThirdPartyFallback = false
        fadeEnabled = true
        showDeveloperToolsEntry = true
        UserDefaults.standard.set(true, forKey: "moumusic.miniPlayerSwipeTracks")

        highRefresh.isForced = false
        equalizer.setBalance(0)
        PlayerLayoutStore.shared.reset()

        dynamicWallpaper.isEnabled = false
        dynamicWallpaper.syncToApp = true
        dynamicWallpaper.syncToPlayer = true
        dynamicWallpaper.kind = .fractalClouds
        dynamicWallpaper.dotsStyleRaw = "wavy"
        dynamicWallpaper.speed = 0.35
        dynamicWallpaper.intensity = 0.9

        backgroundStore.syncToApp = true
        backgroundStore.syncToPlayer = true
        backgroundStore.blurRadius = 8

        playerAmbience.isEnabled = true
        playerAmbience.breath = 0.6
        playerAmbience.dustMode = .off
        playerAmbience.dustDensity = 1
        playerAmbience.dustSize = 1
#endif
        ToastCenter.shared.show("已恢复默认设置")
    }

    // MARK: - 搜索过滤

    private var trimmedQuery: String {
        settingsQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedQuery: String {
        trimmedQuery.lowercased()
    }

    private func isGroupVisible(_ title: String) -> Bool {
        let query = normalizedQuery
        guard !query.isEmpty else { return true }
        let haystack = (title + " " + (Self.settingsKeywords[title] ?? "")).lowercased()
        return haystack.contains(query)
    }

    /// 主页搜索跨分区命中：页面标题、说明或其任一组关键词命中即显示该行。
    private func isPageVisible(_ page: SettingsPage) -> Bool {
        let query = normalizedQuery
        guard !query.isEmpty else { return true }
        if (page.title + " " + page.summary).lowercased().contains(query) {
            return true
        }
        return page.groups.contains { isGroupVisible($0) }
    }

    private var isAccountRowVisible: Bool {
        let query = normalizedQuery
        guard !query.isEmpty else { return true }
        return "账号 网易云 QQ 酷狗 汽水 哔哩哔哩 咪咕 登录 平台 同步 歌单".contains(query)
    }

    private var isRestoreRowVisible: Bool {
        let query = normalizedQuery
        guard !query.isEmpty else { return true }
        return "恢复默认设置 还原 重置 默认".contains(query)
    }

    private static let settingsKeywords: [String: String] = [
        "播放与音频": "播放来源 播放音质 第三方音源 回退 切换平台 均衡器 声道 人声分离 会员 vip 降级 网络 wifi 蜂窝",
        "播放行为": "与其他音频同时播放 淡入淡出 启动自动播放 断点续播 耳机暂停 迷你播放器 滑动切歌 睡眠 定时",
        "播放器界面": "播放器模式 唱片 布局 封面 歌词布局",
        "壁纸与氛围": "动态壁纸 自定义壁纸 图片背景 背景 同步 氛围 光晕 浮尘 呼吸 模糊 metal 流体 云层",
        "歌词": "样式 逐字 翻译 注音 偏移 提前 同步 来源 amll qq 自定义 悬浮窗 实时活动 通知 外观 内容 交互 动画 字号 字重 刷新率 跟随 对唱 长按 辉光 间奏 melisma",
        "系统歌词显示": "锁屏 灵动岛 控制中心 实时活动 歌词通知 系统歌词 格式 收藏 沉浸封面 动态封面 动态效果 低分辨率",
        "悬浮窗歌词": "悬浮窗 画中画 pip 翻译 下一句 字号",
        "音乐插件源": "lx 音源 脚本 导入 b站 bilibili 视频",
        "存储管理": "缓存 清理 下载 空间",
        "数据备份与恢复": "备份 导入 导出 恢复 icloud",
        "页面与标签栏": "底栏 液态 玻璃 漂浮 特效 触摸 震动 120hz 刷新率 帧率 性能",
        "通用": "主题 深色 浅色 外观 强调色 颜色 语言 字体",
        "关于 Echo Music": "版本 日志 诊断 崩溃 卡死 反馈 工单 开发者工具 免责声明 运行环境"
    ]

    // MARK: - 分区与页面模型

    private struct SettingsSection: Identifiable {
        let title: String
        let pages: [SettingsPage]
        var id: String { title }
    }

    private static let sections: [SettingsSection] = [
        SettingsSection(title: "播放器", pages: [.playbackAudio, .playerInterface, .lyrics]),
        SettingsSection(title: "系统与扩展歌词", pages: [.systemLyrics, .floatingLyrics]),
        SettingsSection(title: "内容与存储", pages: [.plugins, .storage]),
        SettingsSection(title: "界面与应用", pages: [.pageAndTabBar, .general]),
        SettingsSection(title: "关于与开发", pages: [.about])
    ]

    private enum SettingsPage: String, CaseIterable, Identifiable, Hashable {
        case playbackAudio
        case playerInterface
        case lyrics
        case systemLyrics
        case floatingLyrics
        case plugins
        case storage
        case pageAndTabBar
        case general
        case about

        var id: String { rawValue }

        var title: String {
            switch self {
            case .playbackAudio: return "播放与音频"
            case .playerInterface: return "播放器界面"
            case .lyrics: return "歌词"
            case .systemLyrics: return "系统歌词显示"
            case .floatingLyrics: return "悬浮窗歌词"
            case .plugins: return "音乐插件源"
            case .storage: return "存储管理"
            case .pageAndTabBar: return "页面与标签栏"
            case .general: return "通用"
            case .about: return "关于 Echo Music"
            }
        }

        var icon: String {
            switch self {
            case .playbackAudio: return "speaker.wave.3.fill"
            case .playerInterface: return "slider.horizontal.3"
            case .lyrics: return "quote.bubble"
            case .systemLyrics: return "lock.display"
            case .floatingLyrics: return "pip"
            case .plugins: return "puzzlepiece.extension.fill"
            case .storage: return "internaldrive.fill"
            case .pageAndTabBar: return "rectangle.bottomthird.inset.filled"
            case .general: return "paintpalette.fill"
            case .about: return "info.circle.fill"
            }
        }

        var summary: String {
            switch self {
            case .playbackAudio: return "播放来源、音质、均衡器与人声分离"
            case .playerInterface: return "播放器模式、壁纸与氛围"
            case .lyrics: return "外观、内容、交互与动画"
            case .systemLyrics: return "锁屏与控制中心歌词、实时活动与通知"
            case .floatingLyrics: return "画中画悬浮歌词的显示与字号"
            case .plugins: return "LX 音源与 B 站设置"
            case .storage: return "缓存、下载与数据备份"
            case .pageAndTabBar: return "底栏、液态模式与刷新率"
            case .general: return "主题、强调色、语言与字体"
            case .about: return "版本、诊断日志与反馈"
            }
        }

        var groups: [String] {
            switch self {
            case .playbackAudio: return ["播放与音频", "播放行为"]
            case .playerInterface: return ["播放器界面", "壁纸与氛围"]
            case .lyrics: return ["歌词"]
            case .systemLyrics: return ["系统歌词显示"]
            case .floatingLyrics: return ["悬浮窗歌词"]
            case .plugins: return ["音乐插件源"]
            case .storage: return ["存储管理", "数据备份与恢复"]
            case .pageAndTabBar: return ["页面与标签栏"]
            case .general: return ["通用"]
            case .about: return ["关于 Echo Music"]
            }
        }
    }

    // MARK: - 呈现链（文件导入导出 / 子 sheet / 生命周期）

    private var settingsFilePresentation: some View {
        AnyView(settingsContent)
        .fileExporter(
            isPresented: $isExportingBackup,
            document: exportDocument,
            contentType: .json,
            defaultFilename: "EchoMusic-Backup"
        ) { result in
            if case .failure(let error) = result {
                backupStore.setStatusMessage("备份导出失败：\(error.localizedDescription)")
            }
        }
        .fileImporter(
            isPresented: $isImportingBackup,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else {
                if case .failure(let error) = result {
                    backupStore.setStatusMessage("备份导入失败：\(error.localizedDescription)")
                }
                return
            }

            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed { url.stopAccessingSecurityScopedResource() }
            }

            do {
                try backupStore.importBackup(data: Data(contentsOf: url))
            } catch {
                backupStore.setStatusMessage("备份导入失败：\(error.localizedDescription)")
            }
        }
#if os(iOS)
        .fileImporter(
            isPresented: $isImportingBackgroundFile,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let imageData = try Data(contentsOf: url)
                guard backgroundStore.save(data: imageData, dark: backgroundFileTarget == .dark) else {
                    ToastCenter.shared.show("背景图片导入失败")
                    return
                }
                backgroundStore.syncToApp = true
                backgroundStore.syncToPlayer = true
                ToastCenter.shared.show("背景图片已导入")
            } catch {
                ToastCenter.shared.show("背景图片导入失败")
            }
        }
#endif
    }

    private var settingsLifecyclePresentation: some View {
        AnyView(settingsFilePresentation)
        .background(settingsPageFill)
        .onAppear {
#if os(iOS)
            CrashCatcher.mark("设置页面 onAppear")
            // 进设置整组底栏隐藏（含设置的子页面，子页面不复位）；
            // sheet 关闭时由 SettingsSheetView 复位，push 形态
            // 回到「我的」时由 MyProfileView 复位。
            BottomDockVisibilityStore.shared.setSettingsActive(true)
#endif
        }
        .onDisappear {
#if os(iOS)
            CrashCatcher.mark("设置页面 onDisappear")
#endif
        }
        .task {
            DiagnosticLogStore.shared.append(
                level: .info, category: "设置",
                message: "设置页已打开",
                detail: "沉浸封面：\(settings.lockScreenImmersiveArtwork ? "开" : "关")，锁屏动态封面：\(settings.lockScreenAnimatedArtworkAutoPlay ? "开" : "关")"
            )
            updateCacheSize()
        }
        .alert("恢复默认设置？", isPresented: $showRestoreConfirm) {
            Button("取消", role: .cancel) {}
            Button("恢复默认", role: .destructive) {
                restoreDefaultSettings()
            }
        } message: {
            Text("将把播放、歌词、界面、壁纸、氛围与锁屏等设置恢复为默认值。账号登录、收藏、歌单与下载数据不会受影响。")
        }
    }

    private var settingsSheetPresentation: some View {
        AnyView(settingsLifecyclePresentation)
        .sheet(isPresented: $showEqualizer) {
            EqualizerView()
        }
#if os(iOS)
        .sheet(isPresented: $showFeedback) {
            FeedbackSheet()
        }
        .sheet(isPresented: $showDeveloperTools) {
            DeveloperToolsView()
        }
        .sheet(isPresented: $showSourceManager) {
            NavigationStack {
                LXSourceManagerView()
                    .background(FullScreenPopGestureInstaller())
            }
        }
#endif
    }

    private var settingsPresentation: some View {
        AnyView(settingsSheetPresentation)
#if os(iOS)
        .sheet(isPresented: $showDownloads) {
            DownloadsView()
        }
        .sheet(isPresented: $showPlayerLayoutEditor) {
            PlayerLayoutEditorView()
                .environmentObject(settings)
        }
        .onChange(of: waterPhoto) { item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    dynamicWallpaper.setWaterImage(data)
                    ToastCenter.shared.show("水面壁纸已更新")
                }
                waterPhoto = nil
            }
        }
        .onChange(of: backgroundStore.photoSelection) { _ in
            Task { await backgroundStore.importSelection() }
        }
        .onChange(of: backgroundStore.darkPhotoSelection) { _ in
            Task { await backgroundStore.importDarkSelection() }
        }
#endif
    }

    // MARK: - 壁纸与缓存辅助

#if os(iOS)
    private func wallpaperPicker(
        title: String,
        image: UIImage?,
        selection: Binding<PhotosPickerItem?>,
        fileFlag: WallpaperScheme
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label(title, systemImage: "photo.on.rectangle.angled")
                Spacer()
                if image != nil {
                    Text("已设置")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(height: 92)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityHidden(true)
            }
            HStack(spacing: 8) {
                PhotosPicker(selection: selection, matching: .images, photoLibrary: .shared()) {
                    Label("选择图片", systemImage: "photo.badge.plus")
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(backgroundStore.isImporting)
                Button {
                    backgroundFileTarget = fileFlag
                    isImportingBackgroundFile = true
                } label: {
                    Label("从文件选择", systemImage: "folder.badge.plus")
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(backgroundStore.isImporting)
                if image != nil {
                    Button(role: .destructive) {
                        backgroundStore.clear(dark: fileFlag == .dark)
                    } label: {
                        Label("移除", systemImage: "trash")
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private var sourceManagerRow: some View {
        Button {
            showSourceManager = true
        } label: {
            HStack {
                Label("管理 / 导入 LX 音源", systemImage: "waveform.badge.plus")
                Spacer()
                Text(lxStore.selectedSource?.name ?? "未启用")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(minHeight: 44)
    }

    private var backgroundBlurControl: some View {
        let radius = backgroundStore.blurRadius
        let safeRadius = radius.isFinite ? min(max(radius, 0), 24) : 8
        return HStack {
            Text("背景模糊")
            Slider(value: Binding(
                get: { safeRadius },
                set: { backgroundStore.blurRadius = $0 }
            ), in: 0...24, step: 1)
            Text(Int(safeRadius), format: .number)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 24, alignment: .trailing)
        }
    }
#endif

    private func updateCacheSize() {
        Task { @MainActor in
            let summary = await AppCacheManager.shared.summary()
            cacheSize = ByteCountFormatter.string(fromByteCount: summary.byteCount, countStyle: .file)
            var values: [String: AppCacheManager.Summary] = [:]
            for category in AppCacheManager.CacheCategory.allCases {
                values[category.rawValue] = await AppCacheManager.shared.summary(for: category)
            }
            cacheSummaries = values
        }
    }

    private func clearCache(_ category: AppCacheManager.CacheCategory? = nil) {
        guard !isClearingCache else { return }
        isClearingCache = true
        cacheProgress = 0
        cacheClearMessage = nil
        Task { @MainActor in
            let result: AppCacheManager.ClearResult
            if let category {
                result = await AppCacheManager.shared.clear(category) { value in
                    await MainActor.run {
                        cacheProgress = value
                    }
                }
            } else {
                result = await AppCacheManager.shared.clearAll { value in
                    await MainActor.run {
                        cacheProgress = value
                    }
                }
                // Rendered lock-screen loops live in their own cache with
                // lease protection; clear them through their owner so a
                // file the system is currently displaying is never deleted
                // out from under it.
                #if os(iOS)
                if #available(iOS 26.0, *) { DynamicCoverResolver.clearCache() }
                #endif
            }
            updateCacheSize()
            cacheProgress = nil
            isClearingCache = false
            cacheClearMessage = category.map { "已清理 \($0.displayName) · \(result.fileCount) 个文件" }
                ?? "已清理全部缓存 · \(result.fileCount) 个文件"
            ToastCenter.shared.show("缓存已清除")
        }
    }
}

#if os(iOS)
private struct MiniPlayerGestureSettingsView: View {
    @AppStorage("moumusic.miniPlayerSwipeTracks") private var miniPlayerSwipeTracks = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle("在迷你播放器左右滑动切歌", isOn: $miniPlayerSwipeTracks)
            Text("开启后，在底栏迷你播放器上向左或向右滑动即可切换上/下一首；纵向滑动仍然是展开播放页。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// 设置底部常驻悬浮搜索条：原生液态玻璃胶囊悬浮底部，
/// 内容在其下滚动（主页与二级页底部留白避让）。输入即过滤：
/// 主页跨分区命中页面行，二级页按组过滤本页；点「取消」
/// 清空并收起键盘。
private struct SettingsFloatingSearchBar: View {
    @Binding var query: String
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("搜索设置", text: $query)
                    .focused($isFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .transition(.opacity)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 48)
            .liquidGlass(interactive: true, in: Capsule())
            .animation(.easeInOut(duration: 0.15), value: query.isEmpty)

            if isFocused || !query.isEmpty {
                Button("取消") {
                    query = ""
                    isFocused = false
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Theme.accent)
                .buttonStyle(.plain)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 10)
        .animation(.easeInOut(duration: 0.2), value: isFocused)
        .animation(.easeInOut(duration: 0.2), value: query.isEmpty)
    }
}
#endif

/// A compact three-way control matching the native settings pattern in the
/// reference UI. The binding applies the same transition whether the user
/// taps a segment or changes the value from an accessibility action.
private struct AppearancePicker: View {
    @Binding var selection: AppAppearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Picker("主题", selection: appearanceBinding) {
            ForEach(AppAppearance.allCases) { appearance in
                Text(appearance.displayName)
                    .tag(appearance)
            }
        }
        .pickerStyle(.segmented)
        .tint(Theme.accent)
        .animation(reduceMotion ? nil : AppAnimation.smooth, value: selection)
    }

    private var appearanceBinding: Binding<AppAppearance> {
        Binding(
            get: { selection },
            set: { newValue in
                guard newValue != selection else { return }
                if reduceMotion {
                    selection = newValue
                } else {
                    withAnimation(AppAnimation.smooth) {
                        selection = newValue
                    }
                }
            }
        )
    }
}
