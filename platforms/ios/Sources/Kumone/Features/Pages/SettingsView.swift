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
    // 只转发三个控制器引用（恒定），不观察 PlayerService 全量发布。
    private var player: PlayerService { PlayerService.shared }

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
        // SettingsView 以 @Environment(PlayerService.self)
        // 读取（#139）：显式注入，不依赖 sheet 继承根环境。
        .environment(player)
        .environment(player.meloPlayerStore)
        .environment(player.lyricsNotificationController)
        .environment(player.floatingLyricsController)
        // 与 MeloX ContentView 设置 sheet 一致：large 档位、圆角 32、
        // 隐藏拖动条，且不设 presentationBackground——底色由各设置页
        // 根背景（systemGroupedBackground + ignoresSafeArea）承担。
        .presentationDetents([.large])
        .presentationCornerRadius(32)
        .presentationDragIndicator(.hidden)
    }
}
#endif

struct SettingsView: View {
    @Environment(SettingsManager.self) private var settings
    /// 播放器外观设置（背景/常亮/暂停缩小，#131）走 MeloX AppSettings，
    /// 与歌词设置同源；根（iOS IOSMainWindow / 设置 sheet，macOS App 根）
    /// 已注入 AppSettings.shared。
    @Environment(AppSettings.self) private var appSettings
    @Environment(PlayerService.self) private var player
    private var account = AccountStore.shared
#if os(iOS)
    @Environment(\.dismiss) private var dismiss
    @State private var lxStore = LXSourceStore.shared
    @Environment(QQMusicSessionStore.self) private var qqMusic
    @Bindable private var backgroundStore = BackgroundImageStore.shared
    @Bindable private var dynamicWallpaper = DynamicWallpaperStore.shared
#endif
    @State private var storageTotalText = ""
    @State private var showEqualizer = false
    private var equalizer = MoumusicEqualizer.shared
#if os(iOS)
    @State private var showSourceManager = false
    @State private var isImportingBackgroundFile = false
    @State private var backgroundFileTarget: WallpaperScheme = .light
    private enum WallpaperScheme { case light, dark }
    @State private var waterPhoto: PhotosPickerItem?
    private var logStore = DiagnosticLogStore.shared
    @Bindable private var highRefresh = HighRefreshController.shared
    @AppStorage(AppAppearanceKeys.accent) private var accentRaw = AppAccent.red.rawValue
    @AppStorage(AppAppearanceKeys.disableLiquid) private var disableLiquid = false
    @AppStorage(AppAppearanceKeys.floatingEffects) private var floatingEffects = false
    @AppStorage(AppAppearanceKeys.customFont) private var customFontName = ""
    @State private var showFontImporter = false
    @AppStorage("moumusic.tabBarMinimize") private var tabBarMinimizes = true
    @AppStorage("moumusic.appLanguage") private var appLanguage = "system"
    @AppStorage("moumusic.mixWithOthers") private var mixWithOthers = false
    @AppStorage("moumusic.hapticsEnabled") private var hapticsEnabled = true
    @AppStorage("moumusic.vipReminder") private var vipReminder = true
    @AppStorage("moumusic.qualityDowngradeNotice") private var qualityDowngradeNotice = true
    @AppStorage("moumusic.vipThirdPartyFallback") private var vipThirdPartyFallback = false
    @AppStorage("moumusic.fadeEnabled") private var fadeEnabled = true
#endif
    @State private var backupStore = AppDataBackupManager.shared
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
            VStack(alignment: .leading, spacing: Theme.Spacing.huge) {
                if isAccountRowVisible {
                    accountRow
                }
                if trimmedQuery.isEmpty {
                    ForEach(Self.sections) { section in
                        settingsSection(section.title) {
                            ForEach(Array(section.pages.enumerated()), id: \.element.id) { index, page in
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
                            .font(AppFont.font(.subheadline))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    } else if !matchedPages.isEmpty {
                        settingsSection("搜索结果") {
                            ForEach(Array(matchedPages.enumerated()), id: \.element.id) { index, page in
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
                // 内容末尾版本号：六分区与恢复默认之后、悬浮
                // 搜索条之上（底部 88 留白避让搜索条）。
                settingsVersionFooter
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.top, Theme.Spacing.xxl)
            .padding(.bottom, 88)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(Color.clear)
        .tint(Theme.accent)
        .overlay(alignment: .bottom) {
            SettingsFloatingSearchBar(query: $settingsQuery)
        }
        .navigationTitle("Cyanic")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: Theme.Spacing.md) {
                    appIconImage
                    Text("Cyanic")
                        .font(AppFont.font(.headline))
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
    /// 各平台 session store 均为 @Observable，平台切换或
    /// 登录态变化时卡片即时刷新。
    private var accountRow: some View {
        NavigationLink(value: Destination.accountSync) {
            HStack(spacing: Theme.Spacing.page) {
                accountRowAvatar
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                    Text(accountRowInfo.nickname)
                        .font(AppFont.font(.title3, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(accountRowInfo.subtitle)
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .layoutPriority(1)
                Spacer(minLength: Theme.Spacing.md)
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.vertical, Theme.Spacing.page)
            .frame(minHeight: 100)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(settingsCardFill, in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
    }

    @ViewBuilder
    private var accountRowAvatar: some View {
        CachedAsyncImage(url: accountRowInfo.avatarURL?.resizedImageURL(160)) {
            Group {
                if let platform = accountRowInfo.platform {
                    PlatformMarkPlaceholder(platform: platform, size: 60)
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
        let platform: LXCatalogPlatform?
    }

    /// 当前平台口径与 MyProfileView.activeProfilePlatform 一致：
    /// 按平台切换所选平台。
    private var accountRowInfo: AccountRowInfo {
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
                platform: .wy)
        case .tx:
            return AccountRowInfo(
                nickname: qqMusic.isLoggedIn ? (qqMusic.profileName ?? "QQ 音乐") : "未登录",
                subtitle: qqMusic.isLoggedIn
                    ? "QQ 音乐账号 · 账号与平台"
                    : "点击登录 QQ 音乐，同步歌单与收藏",
                avatarURL: qqMusic.isLoggedIn ? qqMusic.avatarURL : nil,
                platform: .tx)
        default:
            return AccountRowInfo(
                nickname: "未登录",
                subtitle: "\(platform.displayName)暂无账号登录 · 账号与平台",
                avatarURL: nil,
                platform: nil)
        }
    }

    /// 还原分区：对齐 MeloX 还原卡（标题 .headline、卡片圆角 26、
    /// 说明文字 .footnote 位于卡片下方）。
    private var restoreSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            Text("还原")
                .font(AppFont.font(.headline))
                .foregroundStyle(.secondary)
                .padding(.horizontal, Theme.Spacing.xxl)
            VStack(alignment: .leading, spacing: Theme.Spacing.none) {
                restoreRow
            }
            .background(settingsCardFill, in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
            Text("播放、歌词、界面、壁纸与锁屏设置回到默认值")
                .font(AppFont.font(.footnote))
                .foregroundStyle(.secondary)
                .padding(.horizontal, Theme.Spacing.xxl)
        }
    }

    private var restoreRow: some View {
        Button(role: .destructive) {
            showRestoreConfirm = true
        } label: {
            HStack(spacing: Theme.Spacing.xxl) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(.red)
                    .frame(width: 30)
                Text("恢复默认设置")
                    .font(AppFont.font(.body, weight: .semibold))
                    .foregroundStyle(.red)
                Spacer(minLength: Theme.Spacing.md)
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.vertical, Theme.Spacing.xxl)
            .frame(minHeight: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func settingsPageRow(_ page: SettingsPage) -> some View {
        NavigationLink(value: page) {
            HStack(spacing: Theme.Spacing.xxl) {
                Image(systemName: page.icon)
                    .font(.title3.weight(.medium))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    Text(page.title)
                        .font(AppFont.font(.body, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(page.summary)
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
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 小号灰色段标题 + 圆角卡片。
    private func settingsSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            Text(title)
                .font(AppFont.font(.headline))
                .foregroundStyle(.secondary)
                .padding(.horizontal, Theme.Spacing.xxl)
            VStack(alignment: .leading, spacing: Theme.Spacing.none) {
                content()
            }
            .background(settingsCardFill, in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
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

    /// 头部图标：Cyanic 深浅两版新图标（SettingsHeaderIcon），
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
                    VStack(alignment: .leading, spacing: Theme.Spacing.huge) {
                        pageGroups(page)
                        if !page.groups.contains(where: { isGroupVisible($0) }) {
                            Text("没有找到匹配的设置项")
                                .font(AppFont.font(.subheadline))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 40)
                        }
                    }
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.top, Theme.Spacing.xxl)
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
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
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
            VStack(alignment: .leading, spacing: Theme.Spacing.huge) {
                ForEach(SettingsPage.allCases) { page in
                    pageGroups(page)
                }
                settingsGroupCard("还原") {
                    Button("恢复默认设置") {
                        showRestoreConfirm = true
                    }
                    Text("播放、歌词、界面、壁纸与锁屏设置回到默认值；不影响账号登录与收藏、歌单、下载数据。")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                settingsVersionFooter
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.top, Theme.Spacing.xxl)
            .padding(.bottom, Theme.Spacing.huge)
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
            qualityTierGroup
            playbackBehaviorGroup
        case .playerInterface:
            playerBackgroundGroup
            melismaControlsGroup
            playerScreenGroup
        case .lyrics, .systemLyrics, .floatingLyrics:
            // iOS 上由 settingsDetailPage 直接呈现 MeloX 页；
            // 此处仅 macOS 内联占位。
            settingsGroupCard(page.title) {
                Text("歌词设置在 iOS 上提供。")
                    .font(AppFont.font(.caption))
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
            wallpaperGroup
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
            VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                Text(title)
                    .font(AppFont.font(.headline))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Spacing.xxl)
                VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
                    content()
                }
                .padding(.horizontal, Theme.Spacing.page)
                .padding(.vertical, Theme.Spacing.page)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(settingsCardFill, in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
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

    /// Plain marketing version only (e.g. "1.0.0"). Both
    /// version surfaces (settings-home footer and About
    /// page) display `appVersionWithBuild` below so the
    /// two read identically (F6-04).
    private var appVersion: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = (info["CFBundleShortVersionString"] as? String ?? "1.0.0")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return short.isEmpty ? "1.0.0" : short
    }

    /// Marketing version with build number (e.g. "1.0.0 (3)"),
    /// read from the bundle so it always matches the
    /// installed package. The build part is the package's
    /// own build number (CFBundleVersion), unchanged.
    private var appVersionWithBuild: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let build = (info["CFBundleVersion"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return build.isEmpty ? appVersion : "\(appVersion) (\(build))"
    }

    /// 设置内容末尾的版本号行：居中弱化小字，与设置页既有
    /// 弱化文案同风格，深浅色随 secondary 自适应。
    private var settingsVersionFooter: some View {
        Text(verbatim: "Cyanic v\(appVersionWithBuild)")
            .font(AppFont.font(.footnote))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .accessibilityLabel(Text(verbatim: "Cyanic 版本 \(appVersionWithBuild)"))
    }

    // MARK: - 1. 播放器

    private var playbackAudioGroup: some View {
        @Bindable var settings = settings
        return settingsGroupCard("播放与音频") {
            Picker("播放来源", selection: $settings.playbackSourceMode) {
                ForEach(PlaybackSourceMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
#if os(iOS)
            .pickerStyle(.segmented)
            .onChange(of: settings.playbackSourceMode) { _, _ in
                #if os(iOS)
                Haptics.selectionHaptic()
                #endif
            }
#endif
            .settingFeedback(of: settings.playbackSourceMode, message: { (mode: PlaybackSourceMode) in
                "播放来源已切换为\(mode.displayName)"
            })
            Text(settings.playbackSourceMode.explanation)
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)

            Label("重要：自动模式先请求已登录账号能提供的完整音频；如果官方接口只返回试听片段或目标音质不可用，再回退到已启用的三方音源，避免歌曲播放 30 秒后停止。", systemImage: "exclamationmark.triangle.fill")
                .font(AppFont.font(.caption, weight: .semibold))
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)

            Text("自动模式先尝试对应平台已登录账号的官方音源；账号不可用时再按顺序回退到 LX。最终显示以接口实际返回的音质为准，不会把请求档位当成真实音质。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)

#if os(iOS)
            Toggle("播放失败时切换平台", isOn: $settings.enableSourcePlatformFallback)
                .settingFeedback(of: settings.enableSourcePlatformFallback, name: "播放失败时切换平台")
            Text(settings.enableSourcePlatformFallback
                 ? "当前平台无法播放时，允许音源尝试其他平台的同名歌曲。"
                 : "单平台模式：只使用歌曲标记的平台，不跨平台匹配。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
            Toggle("账号模式下用第三方音源播放会员歌曲", isOn: $vipThirdPartyFallback)
                .settingFeedback(of: vipThirdPartyFallback, name: "账号模式下用第三方音源播放会员歌曲")
            Text("仅在播放来源为「账号音源（官方）」、账号不是会员、而歌曲需要会员时生效；会员账号始终使用账号音源播放会员歌曲。官方只返回试听片段时，会自动尝试第三方音源补完整版。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
            Toggle("第三方音源播放会员歌时提醒", isOn: $vipReminder)
                .settingFeedback(of: vipReminder, name: "第三方音源播放会员歌时提醒")
            Toggle("音质降级时提示", isOn: $qualityDowngradeNotice)
                .settingFeedback(of: qualityDowngradeNotice, name: "音质降级时提示")
            Text("所选音质（如母带、环绕声）这首歌没有、改按较低音质播放时，是否弹出提示。关闭后只在诊断日志里记录。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
#endif
            Button {
                showEqualizer = true
            } label: {
                HStack {
                    Label("均衡器", systemImage: "waveform.path.ecg")
                    Spacer()
                    Text(equalizer.isEnabled ? "已开启" : "已关闭")
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 44)
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                Text("左右声道")
                    .font(AppFont.font(.subheadline, weight: .semibold))
                HStack(spacing: Theme.Spacing.lg) {
                    Text("左")
                        .font(AppFont.font(.subheadline, weight: .medium))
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
                                // 声道刚离开居中时切到引擎链，让平衡立即生效。
                                if wasCentered, abs(newValue) >= 0.02 {
                                    PlayerService.shared.restartCurrentForAudioProcessing()
                                }
                                #endif
                            }
                        ),
                        in: -1...1,
                        onEditingChanged: { editing in
                            guard !editing else { return }
                            let balance = equalizer.balance
                            let message: String
                            if abs(balance) < 0.02 {
                                message = "左右声道已调整为居中"
                            } else if balance > 0 {
                                message = "左右声道已调整为偏右 \(Int((balance * 100).rounded()))%"
                            } else {
                                message = "左右声道已调整为偏左 \(Int((-balance * 100).rounded()))%"
                            }
                            FeedbackCenter.shared.show(message, kind: .success)
                        }
                    )
                    Text("右")
                        .font(AppFont.font(.subheadline, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: Theme.Spacing.none) {
                    ForEach(0..<5, id: \.self) { index in
                        Capsule()
                            .fill(Color.secondary.opacity(index == 2 ? 0.9 : 0.45))
                            .frame(width: 1.5, height: index == 2 ? 10 : 6)
                        if index < 4 { Spacer(minLength: Theme.Spacing.none) }
                    }
                }
                .padding(.horizontal, Theme.Spacing.wide)
                Text(equalizer.balance > 0.02 ? "偏右" : (equalizer.balance < -0.02 ? "偏左" : "居中"))
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
                Text("声道平衡对任意音质生效（无损、母带均可处理）。")
                    .font(AppFont.font(.caption2))
                    .foregroundStyle(.tertiary)
            }
            .frame(minHeight: 44)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("左右声道平衡")
#if os(iOS)
            Toggle("人声分离", isOn: $settings.vocalSeparationEnabled)
                .settingFeedback(of: settings.vocalSeparationEnabled, name: "人声分离")
            Text(settings.vocalSeparationEnabled
                 ? "播放器右侧会出现人声 / 原声 / 伴奏推子：向上推接近人声，向下推接近伴奏，居中为原声。"
                 : "打开后可在播放器右侧调节人声与伴奏比例。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
            if settings.vocalSeparationEnabled {
                Text("通过中置声道分离实现：人声会被增强或抵消，低频鼓点会尽量保留。对任意音质生效（无损、母带均可处理）。")
                    .font(AppFont.font(.caption2))
                    .foregroundStyle(.tertiary)
            }
#endif
            Text("音频会按播放来源设置选择账号音源或已导入的 LX 音源；歌词、封面和评论仍按歌曲平台获取。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
            Text("音质也可在歌曲播放页的音质菜单里调整；可用档位由账号接口或当前 LX 音源实际返回的数据共同决定。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
        }
    }

    /// 音质选择独立分区：无线 / 蜂窝两行横条，滑动条在低→高
    /// 档位间吸附选择，当前网络那行带「当前网络」徽标；
    /// 「总是最高」打开时两行暂不生效。
    private var qualityTierGroup: some View {
        @Bindable var settings = settings
        return settingsGroupCard("音质选择") {
            Toggle("总是最高音质", isOn: $settings.alwaysHighestQuality)
                .settingFeedback(of: settings.alwaysHighestQuality, name: "总是最高音质")
            Text("打开后不分网络，始终请求最高档位；歌曲或账号不支持时自动降级。")
                .font(AppFont.font(.caption))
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

            Text("按当前网络使用对应的音质选择（标准 128k、极高 320k、无损 16bit、Hi-Res 24bit，不足时降级，超清母带为音源可提供的最高音质），下一首开始生效。音质受歌曲版权和账号权限限制；均衡器、左右声道或人声分离开启时按所选音质播放并实时处理。无法判断网络类型时按无线网络档位播放。")
                .font(AppFont.font(.caption))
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
        return VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            HStack(spacing: Theme.Spacing.md) {
                Label(title, systemImage: systemImage)
                    .font(AppFont.font(.body, weight: .medium))
                if isCurrentNetwork {
                    Text("当前网络")
                        .font(AppFont.font(.caption2, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, Theme.Spacing.md)
                        .padding(.vertical, Theme.Spacing.micro)
                        .background(Theme.accent.opacity(0.14), in: Capsule())
                }
                Spacer()
                Text(selection.wrappedValue.displayName)
                    .font(AppFont.font(.body, weight: .semibold))
                    .foregroundStyle(Theme.accent)
            }
            Slider(value: indexBinding, in: 0...Double(tiers.count - 1), step: 1, onEditingChanged: { editing in
                guard !editing else { return }
                FeedbackCenter.shared.show("\(title)已调整为\(selection.wrappedValue.displayName)", kind: .success)
            })
                .accessibilityLabel(Text(verbatim: title))
                .accessibilityValue(Text(verbatim: selection.wrappedValue.displayName))
            HStack(spacing: Theme.Spacing.none) {
                ForEach(tiers) { tier in
                    Text(tier.shortName)
                        .font(AppFont.font(size: 10, weight: tier == selection.wrappedValue ? .bold : .regular))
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
        @Bindable var settings = settings
        return settingsGroupCard("播放行为") {
#if os(iOS)
            Toggle("与其他音频同时播放", isOn: $mixWithOthers)
                .onChange(of: mixWithOthers) { value in
                    let options: AVAudioSession.CategoryOptions = value ? [.mixWithOthers] : []
                    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: PlayerService.audioSessionMode, policy: PlayerService.audioSessionPolicy(mixing: value), options: options)
                }
                .settingFeedback(of: mixWithOthers, name: "与其他音频同时播放")
            Toggle("播放暂停淡入淡出", isOn: $fadeEnabled)
                .settingFeedback(of: fadeEnabled, name: "播放暂停淡入淡出")
            NavigationLink {
                AutoMixSettingsView()
            } label: {
                HStack(spacing: Theme.Spacing.lg) {
                    Label("AutoMix", systemImage: "waveform.path")
                    Spacer(minLength: Theme.Spacing.md)
                    Text(AutoMixSettingsStore.shared.enabled ? "已开启" : "已关闭")
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .frame(minHeight: 44)
            Text("自然切歌时按节拍与响度平滑过渡到下一首；手动切歌只做短暂微淡。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
            Toggle("启动时自动播放上次歌曲", isOn: $settings.resumePlaybackPosition)
                .settingFeedback(of: settings.resumePlaybackPosition, name: "启动时自动播放上次歌曲")
            Text(settings.resumePlaybackPosition
                 ? "重新打开应用时，会从上次听到的进度继续播放。"
                 : "重新打开应用时，当前歌曲从头播放。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
            Toggle("拔出耳机自动暂停", isOn: $settings.autoPauseOnRouteChange)
                .settingFeedback(of: settings.autoPauseOnRouteChange, name: "拔出耳机自动暂停")
            Text(settings.autoPauseOnRouteChange
                 ? "断开耳机、车载或蓝牙输出时自动暂停当前歌曲。"
                 : "断开输出设备时继续播放，请确认周围环境适合播放。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
#else
            Text("播放行为设置在 iOS 上提供。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
#endif
        }
    }

    /// 播放器背景与封面（#131，MeloX PlayerAppearanceSettingsView
    /// 背景分区）：样式/色彩/画质/动态速度/音乐响应/模糊/暂停缩小
    /// 全部绑定 AppSettings，播放页背景实时生效。
    private var playerBackgroundGroup: some View {
        settingsGroupCard("背景与封面") {
#if os(iOS)
            playerBackgroundControls
#else
            Text("播放器背景设置在 iOS 上提供。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
#endif
        }
    }

#if os(iOS)
    @ViewBuilder
    private var playerBackgroundControls: some View {
        @Bindable var appSettings = appSettings
        Picker("背景样式", selection: $appSettings.playerBackgroundStyle) {
            ForEach(PlayerBackgroundStyle.allCases) { style in
                Text(style.title).tag(style)
            }
        }
        .pickerStyle(.menu)
        .settingFeedback(of: appSettings.playerBackgroundStyle, message: { (style: PlayerBackgroundStyle) in
            "背景样式已切换为\(style.title)"
        })
        playerBackgroundSlider(
            title: "背景色彩",
            value: $appSettings.playerBackgroundSaturation,
            range: AppSettings.playerBackgroundSaturationRange,
            step: 0.05,
            valueText: "\(Int((appSettings.playerBackgroundSaturation * 100).rounded()))%",
            feedback: {
                "背景色彩已调整为 \(Int((appSettings.playerBackgroundSaturation * 100).rounded()))%"
            }
        )
        if appSettings.playerBackgroundStyle != .blurredArtwork {
            Picker("背景渲染画质", selection: $appSettings.playerBackgroundRenderQuality) {
                ForEach(PlayerBackgroundRenderQuality.allCases) { quality in
                    Text(quality.title).tag(quality)
                }
            }
            .pickerStyle(.menu)
            .settingFeedback(of: appSettings.playerBackgroundRenderQuality, message: { (quality: PlayerBackgroundRenderQuality) in
                "背景渲染画质已切换为\(quality.title)"
            })
            Text(appSettings.playerBackgroundRenderQuality.detail)
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            playerBackgroundSlider(
                title: "动态速度",
                value: $appSettings.playerBackgroundMotionIntensity,
                range: AppSettings.playerBackgroundMotionIntensityRange,
                step: 0.1,
                valueText: "\(Int((appSettings.playerBackgroundMotionIntensity * 100).rounded()))%",
                feedback: {
                    "动态速度已调整为 \(Int((appSettings.playerBackgroundMotionIntensity * 100).rounded()))%"
                }
            )
            if appSettings.playerBackgroundStyle == .flowingLight {
                Toggle("重拍暗角", isOn: $appSettings.playerBackgroundBeatEffectsEnabled)
                    .settingFeedback(of: appSettings.playerBackgroundBeatEffectsEnabled, name: "重拍暗角")
            } else {
                Toggle("随音乐响应", isOn: $appSettings.playerBackgroundAudioResponseEnabled)
                    .settingFeedback(of: appSettings.playerBackgroundAudioResponseEnabled, name: "随音乐响应")
            }
        } else {
            playerBackgroundSlider(
                title: "背景模糊",
                value: $appSettings.playerBackgroundBlur,
                range: AppSettings.playerBackgroundBlurRange,
                step: 5,
                valueText: "\(Int(appSettings.playerBackgroundBlur.rounded()))",
                feedback: {
                    "背景模糊已调整为 \(Int(appSettings.playerBackgroundBlur.rounded()))"
                }
            )
        }
        Toggle("暂停时缩小封面", isOn: $appSettings.shrinksPausedArtwork)
            .settingFeedback(of: appSettings.shrinksPausedArtwork, name: "暂停时缩小封面")
        Text(playerBackgroundFooter)
            .font(AppFont.font(.caption))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// MelismaKit 播放控件与舞台（2026-12-18 全量接入）：
    /// 弹簧控件开关、触觉档位、弹簧时长/回弹、单画布
    /// 舞台开关。舞台仅在 MelismaKit 渲染器开启且处于
    /// 歌词态时生效。
    private var melismaControlsGroup: some View {
        settingsGroupCard("Melisma 播放控件") {
            melismaControlsControls
        }
    }

    @ViewBuilder
    private var melismaControlsControls: some View {
        @Bindable var appSettings = appSettings
        Toggle("物理弹簧播放控件", isOn: $appSettings.melismaControlsEnabled)
            .settingFeedback(of: appSettings.melismaControlsEnabled, name: "物理弹簧播放控件")
        Text("播放/暂停形变与上一曲/下一曲三箭头接力由 MelismaKit 的 Core Animation 弹簧驱动；关闭时回退经典字形按钮。")
            .font(AppFont.font(.caption))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if appSettings.melismaControlsEnabled {
            Picker("触觉反馈", selection: $appSettings.melismaControlHaptics) {
                ForEach(MelismaControlHaptics.allCases) { haptics in
                    Text(haptics.title).tag(haptics)
                }
            }
            .pickerStyle(.menu)
            .settingFeedback(of: appSettings.melismaControlHaptics, message: { (haptics: MelismaControlHaptics) in
                "触觉反馈已切换为\(haptics.title)"
            })
            playerBackgroundSlider(
                title: "弹簧时长",
                value: $appSettings.melismaControlSpringDuration,
                range: AppSettings.melismaControlSpringDurationRange,
                step: 0.05,
                valueText: String(
                    format: "%.2f 秒",
                    appSettings.melismaControlSpringDuration
                ),
                feedback: {
                    String(
                        format: "弹簧时长已调整为 %.2f 秒",
                        appSettings.melismaControlSpringDuration
                    )
                }
            )
            playerBackgroundSlider(
                title: "弹簧回弹",
                value: $appSettings.melismaControlSpringBounce,
                range: AppSettings.melismaControlSpringBounceRange,
                step: 0.05,
                valueText: "\(Int((appSettings.melismaControlSpringBounce * 100).rounded()))%",
                feedback: {
                    "弹簧回弹已调整为 \(Int((appSettings.melismaControlSpringBounce * 100).rounded()))%"
                }
            )
        }
#if os(iOS)
        Toggle("单画布舞台", isOn: $appSettings.melismaStageEnabled)
            .settingFeedback(of: appSettings.melismaStageEnabled, name: "单画布舞台")
        Text("流体背景与歌词在同一 Metal 画布合成。仅在 MelismaKit 歌词渲染开启且播放页处于歌词态时生效；背景参数跟随上方背景设置。")
            .font(AppFont.font(.caption))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
#endif
    }

    /// 壁纸同步到播放页的有效值，与播放页 backdrop
    /// 判定同口径（动态启用时以动态同步值为准）。
    private var wallpaperSyncToPlayerEffective: Bool {
        dynamicWallpaper.isEnabled
            ? dynamicWallpaper.syncToPlayer
            : backgroundStore.syncToPlayer
    }

    @MainActor
    private var playerBackgroundFooter: String {
        let base: String
        switch appSettings.playerBackgroundStyle {
        case .appleMusicBackdrop:
            base = L10n.string("ui.settings.player_appearance.background.apple_music.footer")
        case .flowingLight:
            base = L10n.string("ui.settings.player_appearance.background.flowing_light.footer")
        case .blurredArtwork:
            base = L10n.string("ui.settings.player_appearance.background.blurred_artwork.footer")
        case .melismaFluid:
            base = L10n.string("ui.settings.player_appearance.background.melisma_fluid.footer")
        }
        // F4-19：壁纸同步开启时播放页优先显示壁纸，
        // 本组背景设置暂不生效，脚注明示避免静默失效。
        guard wallpaperSyncToPlayerEffective else { return base }
        return base + "\n壁纸同步到播放页已开启：播放页优先显示壁纸，本页背景设置暂不生效；关闭壁纸同步后自动恢复。"
    }

    /// 背景数值滑杆行：形态照壁纸显示强度行（标题 + Slider +
    /// 右侧值），松手时带值反馈。
    private func playerBackgroundSlider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        valueText: String,
        feedback: @escaping () -> String
    ) -> some View {
        HStack {
            Text(title)
            Slider(value: value, in: range, step: step, onEditingChanged: { editing in
                guard !editing else { return }
                FeedbackCenter.shared.show(feedback(), kind: .success)
            })
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityValue(Text(verbatim: valueText))
            Text(valueText)
                .font(AppFont.font(.caption).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .trailing)
        }
    }
#endif

    /// 屏幕常亮（#131，MeloX PlayerAppearanceSettingsView 屏幕分区）：
    /// 四档 PlayerScreenAwakeMode，播放页经 ScreenAwakeCoordinator 生效。
    private var playerScreenGroup: some View {
        settingsGroupCard("屏幕") {
#if os(iOS)
            playerScreenControls
#else
            Text("屏幕常亮设置在 iOS 上提供。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
#endif
        }
    }

#if os(iOS)
    @ViewBuilder
    private var playerScreenControls: some View {
        @Bindable var appSettings = appSettings
        Picker("屏幕常亮", selection: $appSettings.playerScreenAwakeMode) {
            ForEach(PlayerScreenAwakeMode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .pickerStyle(.menu)
        .settingFeedback(of: appSettings.playerScreenAwakeMode, message: { (mode: PlayerScreenAwakeMode) in
            "屏幕常亮已切换为\(mode.title)"
        })
        // MeloX 脚注后半句指向横屏天际歌词的独立常亮设置；Cyanic
        // 无天际（构建排除 Skyline）且横屏歌词无独立常亮设置，
        // 故脚注只保留前半句（L10n 同键已同口径）。
        Text(L10n.string("ui.settings.player_appearance.screen.footer"))
            .font(AppFont.font(.caption))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
#endif

    private var wallpaperGroup: some View {
        settingsGroupCard("壁纸") {
#if os(iOS)
            Toggle("启用动态壁纸", isOn: Binding(
                get: { dynamicWallpaper.isEnabled },
                set: { enabled in
                    dynamicWallpaper.isEnabled = enabled
                    if enabled {
                        // 启用时顺带打开同步是副作用（同步开关
                        // 反馈在 Binding setter 内、程序赋值不进
                        // setter），只报「启用动态壁纸」这一条。
                        dynamicWallpaper.syncToApp = true
                    }
                    FeedbackCenter.shared.show(
                        enabled ? "启用动态壁纸已开启" : "启用动态壁纸已关闭",
                        kind: .success
                    )
                }
            ))
            Picker("动态样式", selection: $dynamicWallpaper.kind) {
                ForEach(DynamicWallpaperKind.allCases) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }
            .pickerStyle(.menu)
            .settingFeedback(of: dynamicWallpaper.kind, message: { (kind: DynamicWallpaperKind) in
                "动态样式已切换为\(kind.displayName)"
            })
            Text(dynamicWallpaper.kind.summary)
                .font(AppFont.font(.caption))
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
                .settingFeedback(of: dynamicWallpaper.dotsStyleRaw, message: { (raw: String) in
                    let name: String
                    switch raw {
                    case "wavy": name = "波浪"
                    case "mountains": name = "山脉"
                    case "ocean": name = "海洋"
                    case "standing": name = "站立波"
                    case "flow": name = "流动"
                    case "plasma": name = "等离子"
                    case "snake": name = "蛇形"
                    default: name = raw
                    }
                    return "点阵样式已切换为\(name)"
                })
            }
            if dynamicWallpaper.kind == .water {
                PhotosPicker(selection: $waterPhoto, matching: .images) {
                    Label("上传一张图片作为水面内容", systemImage: "photo")
                }
            }
            HStack {
                Text("显示强度")
                Slider(value: $dynamicWallpaper.intensity, in: 0.2...1.0, onEditingChanged: { editing in
                    guard !editing else { return }
                    FeedbackCenter.shared.show("壁纸显示强度已调整为 \(Int((dynamicWallpaper.intensity * 100).rounded()))%", kind: .success)
                })
                Text(String(format: "%.0f%%", dynamicWallpaper.intensity * 100))
                    .font(AppFont.font(.caption).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)
            }

            Divider()
            Text("自定义壁纸")
                .font(AppFont.font(.subheadline, weight: .semibold))
            VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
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
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
            }

            Divider()
            Text("壁纸同步")
                .font(AppFont.font(.subheadline, weight: .semibold))
            Toggle("同步到应用页面", isOn: wallpaperSyncToApp)
            Toggle("同步到播放页", isOn: wallpaperSyncToPlayer)
            Text("动态壁纸与自定义壁纸共用这两个开关；动态壁纸启用时优先显示，静态背景仍会保留。动态壁纸会在应用进入后台或开启减少动态效果时自动暂停。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

#else
            Text("壁纸设置在 iOS 上提供。")
                .font(AppFont.font(.caption))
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
                // 反馈在 setter 内直发：用户拨动才进 setter，
                // 程序赋值（恢复默认/导入顺带开启）不误报。
                FeedbackCenter.shared.show(
                    value ? "同步到应用页面已开启" : "同步到应用页面已关闭",
                    kind: .success
                )
            }
        )
    }

    private var wallpaperSyncToPlayer: Binding<Bool> {
        Binding(
            get: { dynamicWallpaper.isEnabled ? dynamicWallpaper.syncToPlayer : backgroundStore.syncToPlayer },
            set: { value in
                dynamicWallpaper.syncToPlayer = value
                backgroundStore.syncToPlayer = value
                FeedbackCenter.shared.show(
                    value ? "同步到播放页已开启" : "同步到播放页已关闭",
                    kind: .success
                )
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
        @Bindable var settings = settings
        return MeloXSettingsCard(
            title: "锁屏外观",
            footerText: "锁屏沉浸式封面只控制静态沉浸封面；锁屏动态封面单独开启即可生效，开启动态时优先显示动态封面。动态封面只影响锁屏与灵动岛展示，不会改变实际播放的音质。低电量模式下系统可能自动停用动态封面。"
        ) {
            Toggle("锁屏沉浸式封面", isOn: $settings.lockScreenImmersiveArtwork)
                .settingFeedback(of: settings.lockScreenImmersiveArtwork, name: "锁屏沉浸式封面")
            Toggle("锁屏动态封面", isOn: $settings.lockScreenAnimatedArtworkAutoPlay)
                .settingFeedback(of: settings.lockScreenAnimatedArtworkAutoPlay, name: "锁屏动态封面")
            if settings.lockScreenAnimatedArtworkAutoPlay {
                Toggle("动态封面使用低分辨率", isOn: $settings.lockScreenAnimatedArtworkLowResolution)
                    .settingFeedback(of: settings.lockScreenAnimatedArtworkLowResolution, name: "动态封面使用低分辨率")
                    .padding(.leading, Theme.Spacing.xl)
            }
        }
    }
#endif

    // MARK: - 3. 内容与存储

    private var pluginsGroup: some View {
        settingsGroupCard("音乐插件源") {
#if os(iOS)
            sourceManagerRow
            Text("自定义音源是独立页面：可导入脚本、按优先级排序、订阅 GitHub 音源仓库并更新。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
#endif
        }
    }

    private var storageGroup: some View {
        settingsGroupCard("存储管理") {
#if os(iOS)
            NavigationLink {
                StorageSpaceView()
            } label: {
                HStack(spacing: Theme.Spacing.lg) {
                    Label("存储空间", systemImage: "internaldrive")
                    Spacer(minLength: Theme.Spacing.md)
                    if !storageTotalText.isEmpty {
                        Text(storageTotalText)
                            .font(AppFont.font(.subheadline))
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .frame(minHeight: 44)
            .task {
                let loaded = await StorageSpaceManager.shared.snapshot()
                storageTotalText = StorageSpaceManager.formatBytes(loaded.totalBytes)
            }
            Text("查看 Cyanic 占用、清理数据与音乐缓存、设置音乐缓存上限。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
#else
            Text("存储空间在 iOS 上提供。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
#endif
        }
    }

    private var backupGroup: some View {
        settingsGroupCard("数据备份与恢复") {
            Toggle("自动备份到 iCloud", isOn: $backupStore.automaticICloudBackup)
                .settingFeedback(of: backupStore.automaticICloudBackup, name: "自动备份到 iCloud")
            Text("只备份收藏、歌单和应用设置；账号 Cookie、Token 和密码不会导出或上传。未启用 iCloud 时仍可使用文件备份。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: Theme.Spacing.xl) {
                Button {
                    exportDocument = backupStore.prepareExportDocument()
                    isExportingBackup = exportDocument != nil
                    if exportDocument == nil {
                        FeedbackCenter.shared.show("备份导出失败", kind: .failure)
                    }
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
                // iCloud 恢复会批量改写设置，抑制逐项开关反馈，只报恢复结果一条。
                FeedbackCenter.shared.settingFeedbackSuppressed = true
                let restored = backupStore.restoreFromICloud()
                FeedbackCenter.shared.settingFeedbackSuppressed = false
                FeedbackCenter.shared.show(
                    backupStore.statusMessage.isEmpty
                        ? (restored ? "已从 iCloud 恢复数据" : "iCloud 恢复失败")
                        : backupStore.statusMessage,
                    kind: restored ? .success : .failure
                )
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
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 4. 界面与应用

    private var pageAndTabBarGroup: some View {
        @Bindable var settings = settings
        return settingsGroupCard("页面与标签栏") {
#if os(iOS)
            if !hidesTabBarMinimizeToggle {
                Toggle("滚动时收起底栏", isOn: $tabBarMinimizes)
                    .settingFeedback(of: tabBarMinimizes, name: "滚动时收起底栏")
            }
            Toggle("关闭液态模式", isOn: $disableLiquid)
                .settingFeedback(of: disableLiquid, name: "关闭液态模式")
            Text("关闭后卡片和按钮使用普通半透明材质，更省电。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
            Toggle("全局漂浮特效", isOn: $floatingEffects)
                .settingFeedback(of: floatingEffects, name: "全局漂浮特效")
            Toggle("触摸反馈", isOn: $hapticsEnabled)
                .settingFeedback(of: hapticsEnabled, name: "触摸反馈")
            Text("点击按钮、卡片时让手机轻微震动一下。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
            Toggle("强制 120Hz", isOn: $highRefresh.isForced)
                .settingFeedback(of: highRefresh.isForced, name: "强制 120Hz")
            Text("默认跟随系统；开启后保持最高刷新率，耗电会增加。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
            Toggle("我的页沉浸背景", isOn: $settings.profileImmersiveBackground)
                .settingFeedback(of: settings.profileImmersiveBackground, name: "我的页沉浸背景")
            Text("以当前歌曲封面为「我的」页背景，文字与图标随封面明暗自适应；关闭后使用普通背景。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
#else
            Text("页面与标签栏设置在 iOS 上提供。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
#endif
        }
    }

    private var generalGroup: some View {
        @Bindable var settings = settings
        return settingsGroupCard("通用") {
            VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                Text("主题").font(AppFont.font(.subheadline, weight: .semibold))
                AppearancePicker(selection: $settings.appearance)
                    .settingFeedback(of: settings.appearance, message: { (appearance: AppAppearance) in
                        "主题已切换为\(appearance.displayName)"
                    })
            }
#if os(iOS)
            VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                Text("强调色").font(AppFont.font(.subheadline, weight: .semibold))
                HStack(spacing: Theme.Spacing.xl) {
                    ForEach(AppAccent.allCases) { accent in
                        Button {
                            let changed = accentRaw != accent.rawValue
                            accentRaw = accent.rawValue
                            settings.accentRawValue = accent.rawValue
                            if changed {
                                FeedbackCenter.shared.show("强调色已切换为\(accent.displayName)", kind: .success)
                            }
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
                        .accessibilityLabel(Text(verbatim: accent.displayName))
                    }
                }
                Text("部分界面需重新打开页面后才会应用新颜色。")
                    .font(AppFont.font(.caption))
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
                // 恢复默认设置批量赋值期间不弹语言提示，最终只报恢复成功一条。
                if !FeedbackCenter.shared.isSettingFeedbackSuppressed {
                    FeedbackCenter.shared.show("语言将在重新打开 App 后生效", kind: .info)
                }
            }
            Text("切换后重新打开 App 生效；跟随系统时使用系统语言。仅界面文案随语言变化，歌曲与歌词内容不受影响。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                HStack(spacing: Theme.Spacing.lg) {
                    Image(systemName: "textformat")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 30, height: 30)
                        .background(Theme.accent.opacity(0.14),
                                    in: RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                    VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                        Text("第三方字体")
                            .font(AppFont.font(.subheadline, weight: .medium))
                        Text(customFontName.isEmpty ? "系统默认" : customFontName)
                            .font(AppFont.font(.caption))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: Theme.Spacing.md)
                    if !customFontName.isEmpty {
                        Button("恢复默认") {
                            AppFontStore.shared.clear()
                            customFontName = ""
                            FeedbackCenter.shared.show("已恢复默认字体", kind: .success)
                        }
                        .font(AppFont.font(.caption, weight: .medium))
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                }
                Button {
                    showFontImporter = true
                } label: {
                    Label("导入字体文件", systemImage: "square.and.arrow.down")
                        .font(AppFont.font(.subheadline, weight: .medium))
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background(Theme.accent.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous)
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
                            FeedbackCenter.shared.show("已使用 \(name)", kind: .success)
                        } else {
                            FeedbackCenter.shared.show("这个字体无法安装", kind: .failure)
                        }
                    } onCancel: {
                        showFontImporter = false
                    }
                    .ignoresSafeArea()
                }
                Text("支持导入 ttf 或 otf。导入后全软件文字立即生效（Apple Music 歌词样式除外）；四个标签页的大标题保持系统字体、单曲行序号数字保持 OPPO Sans，不随导入字体变化。")
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
                // OPPO Sans 授权要求显著声明（build126）：
                // 序号数字使用 OPPO Sans 4.0，授权文本随包。
                Text("单曲行序号数字使用 OPPO Sans 字体（© Guangdong OPPO Mobile Telecommunications Corp., Ltd.）。")
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
            }
#endif
        }
    }

    // MARK: - 5. 关于与开发

    private var aboutGroup: some View {
        settingsGroupCard("关于 Cyanic") {
            LabeledContent("版本", value: appVersionWithBuild)
#if os(iOS)
            NavigationLink {
                DiagnosticLogView()
            } label: {
                HStack {
                    Label("运行日志与性能诊断（查看 / 导出）", systemImage: "doc.text.magnifyingglass")
                        .foregroundStyle(Theme.accent)
                    Spacer()
                    Text("\(logStore.entries.count) 条")
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.secondary)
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
        // 批量赋值期间抑制逐项开关/单选反馈，最后只报恢复成功一条。
        FeedbackCenter.shared.settingFeedbackSuppressed = true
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
        // 歌词设置已换 MeloX AppSettings，统一走其重置入口；
        // 播放器背景/常亮/暂停缩小（#131）同在该入口内重置。
        AppSettings.shared.resetLyrics()
#endif
        settings.enableUnblock = false
        settings.homeRecommendationMode = .lx
        settings.homeRecommendationPlatform = .wy
        settings.enableSourcePlatformFallback = true
        settings.autoPauseOnRouteChange = true
        settings.resumePlaybackPosition = true
        settings.vocalSeparationEnabled = false
        // F6-01 补齐四类：AutoMix（恢复默认）、
        // 我的页沉浸背景（默认开）、iCloud 自动备份
        // （默认开）；均衡器在下方 iOS 块内与 balance
        // 同处重置。player/backupStore 的 didSet 负责
        // 落盘，批量反馈抑制已开启不会逐项弹条。
        AutoMixSettingsStore.shared.resetToDefaults()
        player.setAutoMixEnabled(AutoMixSettingsStore.shared.enabled)
        settings.profileImmersiveBackground = true
        backupStore.automaticICloudBackup = true

#if os(iOS)
        accentRaw = AppAccent.red.rawValue
        settings.accentRawValue = AppAccent.red.rawValue
        disableLiquid = false
        floatingEffects = false
        AppFontStore.shared.clear()
        customFontName = ""
        tabBarMinimizes = true
        appLanguage = "system"
        UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        mixWithOthers = false
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: PlayerService.audioSessionMode, policy: PlayerService.audioSessionPolicy(mixing: false), options: [])
        hapticsEnabled = true
        vipReminder = true
        qualityDowngradeNotice = true
        vipThirdPartyFallback = false
        fadeEnabled = true

        highRefresh.isForced = false
        // F6-01：reset() 回平坦曲线（十段增益/前级归零、
        // 预设回默认），再关启用开关；自定义预设属用户
        // 数据保留不删，仅生效增益与启用状态重置。
        equalizer.reset()
        equalizer.setEnabled(false)
        equalizer.setBalance(0)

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

#endif
        FeedbackCenter.shared.settingFeedbackSuppressed = false
        FeedbackCenter.shared.show("已恢复默认设置", kind: .success)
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
        return "账号 网易云 QQ 登录 平台 同步 歌单".contains(query)
    }

    private var isRestoreRowVisible: Bool {
        let query = normalizedQuery
        guard !query.isEmpty else { return true }
        return "恢复默认设置 还原 重置 默认".contains(query)
    }

    private static let settingsKeywords: [String: String] = [
        "播放与音频": "播放来源 第三方音源 回退 切换平台 均衡器 声道 人声分离 会员 vip 降级",
        "音质选择": "音质 期望音质 播放音质 无线 蜂窝 网络 wifi 总是最高 母带 无损",
        "播放行为": "与其他音频同时播放 淡入淡出 启动自动播放 断点续播 耳机暂停 迷你播放器 滑动切歌 睡眠 定时",
        "背景与封面": "背景 封面 模糊 色彩 饱和度 渲染画质 动态速度 流动光影 重拍 暗角 音乐响应 暂停缩小 Apple Music",
        "屏幕": "屏幕常亮 自动锁屏 锁屏",
        "壁纸": "动态壁纸 自定义壁纸 图片背景 背景 同步 模糊 metal 流体 云层",
        "歌词": "样式 逐字 翻译 注音 偏移 提前 同步 来源 amll qq 自定义 悬浮窗 实时活动 通知 外观 内容 交互 动画 字号 字重 刷新率 跟随 对唱 长按 辉光 间奏 melisma",
        "系统歌词显示": "锁屏 灵动岛 控制中心 实时活动 歌词通知 系统歌词 格式 收藏 沉浸封面 动态封面 动态效果 低分辨率",
        "悬浮窗歌词": "悬浮窗 画中画 pip 翻译 下一句 字号",
        "音乐插件源": "lx 音源 脚本 导入",
        "存储管理": "缓存 清理 下载 空间",
        "数据备份与恢复": "备份 导入 导出 恢复 icloud",
        "页面与标签栏": "底栏 液态 玻璃 漂浮 特效 触摸 震动 120hz 刷新率 帧率 性能 我的页 沉浸 背景 封面",
        "通用": "主题 深色 浅色 外观 强调色 颜色 语言 字体 性能 发热 耗电 电池 壁纸 动态壁纸",
        "关于 Cyanic": "Cyanic Echo Music 版本 崩溃 卡死 免责声明 运行环境 诊断 日志"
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
            case .about: return "关于 Cyanic"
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
            case .playerInterface: return "播放器界面背景屏幕常亮"
            case .lyrics: return "外观、内容、交互与动画"
            case .systemLyrics: return "锁屏与控制中心歌词、实时活动与通知"
            case .floatingLyrics: return "画中画悬浮歌词的显示与字号"
            case .plugins: return "LX 音源设置"
            case .storage: return "缓存、下载与数据备份"
            case .pageAndTabBar: return "底栏、液态模式与刷新率"
            case .general: return "主题、强调色、语言、字体与壁纸"
            case .about: return "版本与诊断日志"
            }
        }

        var groups: [String] {
            switch self {
            case .playbackAudio: return ["播放与音频", "音质选择", "播放行为"]
            case .playerInterface: return ["背景与封面", "屏幕"]
            case .lyrics: return ["歌词"]
            case .systemLyrics: return ["系统歌词显示"]
            case .floatingLyrics: return ["悬浮窗歌词"]
            case .plugins: return ["音乐插件源"]
            case .storage: return ["存储管理", "数据备份与恢复"]
            case .pageAndTabBar: return ["页面与标签栏"]
            case .general: return ["通用", "壁纸"]
            case .about: return ["关于 Cyanic"]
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
            switch result {
            case .success:
                FeedbackCenter.shared.show("备份已导出", kind: .success)
            case .failure(let error):
                backupStore.setStatusMessage("备份导出失败：\(error.localizedDescription)")
                // 用户主动取消保存面板不算失败，不弹失败反馈。
                if (error as NSError).code != NSUserCancelledError {
                    FeedbackCenter.shared.show("备份导出失败", kind: .failure)
                }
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
                    if (error as NSError).code != NSUserCancelledError {
                        FeedbackCenter.shared.show("备份导入失败", kind: .failure)
                    }
                }
                return
            }

            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed { url.stopAccessingSecurityScopedResource() }
            }

            do {
                // 导入会批量改写设置，抑制逐项开关反馈，只报导入结果一条。
                FeedbackCenter.shared.settingFeedbackSuppressed = true
                try backupStore.importBackup(data: Data(contentsOf: url))
                FeedbackCenter.shared.settingFeedbackSuppressed = false
                FeedbackCenter.shared.show("备份已导入", kind: .success)
            } catch {
                FeedbackCenter.shared.settingFeedbackSuppressed = false
                backupStore.setStatusMessage("备份导入失败：\(error.localizedDescription)")
                FeedbackCenter.shared.show("备份导入失败", kind: .failure)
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
                    FeedbackCenter.shared.show("背景图片导入失败", kind: .failure)
                    return
                }
                // 导入顺带打开两个同步开关是副作用，不单独弹同步反馈。
                FeedbackCenter.shared.settingFeedbackSuppressed = true
                backgroundStore.syncToApp = true
                backgroundStore.syncToPlayer = true
                FeedbackCenter.shared.settingFeedbackSuppressed = false
                FeedbackCenter.shared.show("背景图片已导入", kind: .success)
            } catch {
                FeedbackCenter.shared.show("背景图片导入失败", kind: .failure)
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
        }
        .alert("恢复默认设置？", isPresented: $showRestoreConfirm) {
            Button("取消", role: .cancel) {}
            Button("恢复默认", role: .destructive) {
                restoreDefaultSettings()
            }
        } message: {
            Text("将把播放、歌词、界面、壁纸与锁屏等设置恢复为默认值。账号登录、收藏、歌单与下载数据不会受影响。")
        }
    }

    private var settingsSheetPresentation: some View {
        AnyView(settingsLifecyclePresentation)
        .sheet(isPresented: $showEqualizer) {
            EqualizerView()
        }
#if os(iOS)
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
        .onChange(of: waterPhoto) { item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   UIImage(data: data) != nil {
                    // setWaterImage 会把动态样式切到水面，抑制样式切换反馈，
                    // 只报水面壁纸更新这一条。
                    FeedbackCenter.shared.settingFeedbackSuppressed = true
                    dynamicWallpaper.setWaterImage(data)
                    FeedbackCenter.shared.settingFeedbackSuppressed = false
                    FeedbackCenter.shared.show("水面壁纸已更新", kind: .success)
                } else {
                    FeedbackCenter.shared.show("水面壁纸更新失败", kind: .failure)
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
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            HStack(spacing: Theme.Spacing.lg) {
                Label(title, systemImage: "photo.on.rectangle.angled")
                Spacer()
                if image != nil {
                    Text("已设置")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                }
            }
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(height: 92)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                    .accessibilityHidden(true)
            }
            HStack(spacing: Theme.Spacing.md) {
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
                        FeedbackCenter.shared.show("\(title)已删除", kind: .success)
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
                Label("自定义音源", systemImage: "waveform.badge.plus")
                Spacer()
                Text(lxStore.sources.isEmpty
                     ? "未导入"
                     : "\(lxStore.playbackSources.count) / \(lxStore.sources.count) 已启用")
                    .font(AppFont.font(.subheadline))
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
            ), in: 0...24, step: 1, onEditingChanged: { editing in
                guard !editing else { return }
                FeedbackCenter.shared.show("背景模糊半径已调整为 \(Int(backgroundStore.blurRadius.rounded()))", kind: .success)
            })
            Text(Int(safeRadius), format: .number)
                .font(AppFont.font(.caption).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 24, alignment: .trailing)
        }
    }
#endif

}

#if os(iOS)
/// 设置底部常驻悬浮搜索条：原生液态玻璃胶囊悬浮底部，
/// 内容在其下滚动（主页与二级页底部留白避让）。输入即过滤：
/// 主页跨分区命中页面行，二级页按组过滤本页；点「取消」
/// 清空并收起键盘。
/// 内部可见（F6-02）：MeloX 设置脚手架复用同一搜索条。
struct SettingsFloatingSearchBar: View {
    @Binding var query: String
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: Theme.Spacing.lg) {
            HStack(spacing: Theme.Spacing.md) {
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
            .padding(.horizontal, Theme.Spacing.xxl)
            .frame(minHeight: 48)
            .liquidGlass(interactive: true, in: Capsule())
            .animation(Theme.Animation.micro, value: query.isEmpty)

            if isFocused || !query.isEmpty {
                Button("取消") {
                    query = ""
                    isFocused = false
                }
                .font(AppFont.font(.subheadline, weight: .medium))
                .foregroundStyle(Theme.accent)
                .buttonStyle(.plain)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, Theme.Spacing.page)
        .padding(.bottom, Theme.Spacing.lg)
        .animation(Theme.Animation.standard, value: isFocused)
        .animation(Theme.Animation.standard, value: query.isEmpty)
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
