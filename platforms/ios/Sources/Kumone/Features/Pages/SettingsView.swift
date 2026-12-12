import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import AVFoundation
import PhotosUI
#endif

#if os(iOS)
/// 设置以底部浮出 sheet 呈现（MeloX 形态）：近全屏大档位、圆角，
/// sheet 内自带 NavigationStack 逐级 push，侧滑逐级返回由
/// FullScreenPopGestureInstaller 驱动系统 pop（只挂根页面一份，
/// 不与系统边缘手势双重触发）。入口在「我的」页齿轮与 iPad 侧栏。
struct SettingsSheetView: View {
    var body: some View {
        NavigationStack {
            SettingsView()
                .appDestinations()
                .background(FullScreenPopGestureInstaller())
        }
        .presentationDetents([.fraction(0.93)])
        .presentationCornerRadius(28)
        .presentationDragIndicator(.hidden)
        .presentationBackground(Color(uiColor: .systemGroupedBackground))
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
            VStack(alignment: .leading, spacing: 22) {
                if isAccountRowVisible {
                    accountRow
                }
                if trimmedQuery.isEmpty {
                    ForEach(Self.sections) { section in
                        settingsSection(section.title) {
                            ForEach(Array(section.pages.enumerated()), id: \.offset) { index, page in
                                if index > 0 {
                                    Divider().padding(.leading, 62)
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
                                    Divider().padding(.leading, 62)
                                }
                                settingsPageRow(page)
                            }
                        }
                    }
                }
                if isRestoreRowVisible {
                    settingsSection("还原") {
                        restoreRow
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 110)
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
        .background(settingsPageFill)
    }

    /// 顶部账号行：网易云主账号头像 + 昵称，点击进账号与平台页。
    private var accountRow: some View {
        NavigationLink(value: Destination.accountSync) {
            HStack(spacing: 14) {
                CachedAsyncImage(url: account.profile?.avatarUrl?.resizedImageURL(160)) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 52))
                        .foregroundStyle(.secondary)
                }
                .frame(width: 52, height: 52)
                .clipShape(Circle())
                VStack(alignment: .leading, spacing: 3) {
                    Text(account.profile?.nickname ?? "未登录")
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(account.isLoggedIn
                         ? "网易云账号 · 账号与平台"
                         : "点击登录网易云，同步歌单与播放记录")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 76)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(settingsCardFill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8)
        }
        .shadow(color: .black.opacity(0.04), radius: 10, y: 4)
    }

    private var restoreRow: some View {
        Button {
            showRestoreConfirm = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "arrow.counterclockwise.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.red)
                    .frame(width: 34, height: 34)
                    .background(Color.red.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("恢复默认设置")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.red)
                    Text("播放、歌词、界面、壁纸、氛围与锁屏设置回到默认值")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 62)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func settingsPageRow(_ page: SettingsPage) -> some View {
        NavigationLink(value: page) {
            HStack(spacing: 12) {
                Image(systemName: page.icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 34, height: 34)
                    .background(Theme.accent.opacity(0.13),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(page.title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                    Text(page.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 62)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 小号灰色段标题 + 圆角卡片。
    private func settingsSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .background(settingsCardFill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8)
            }
            .shadow(color: .black.opacity(0.04), radius: 10, y: 4)
        }
    }

    private var closeButton: some View {
        Button {
            dismiss()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 30, height: 30)
                .background(Color.primary.opacity(0.06), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("关闭设置")
    }

    private var appIconImage: some View {
        Group {
            if let icon = Self.bundleAppIcon {
                Image(uiImage: icon)
                    .resizable()
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Theme.accent)
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                    }
            }
        }
        .frame(width: 26, height: 26)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private static var bundleAppIcon: UIImage? {
        guard let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String],
              let name = files.last else { return nil }
        return UIImage(named: name)
    }
#endif

    // MARK: - 二级页

#if os(iOS)
    private func settingsDetailPage(_ page: SettingsPage) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                pageGroups(page)
                if !page.groups.contains(where: { isGroupVisible($0) }) {
                    Text("没有找到匹配的设置项")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 110)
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
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                closeButton
            }
        }
        .background(settingsPageFill)
    }
#endif

#if os(macOS)
    /// macOS 无 sheet 形态：六分区全部组内联一页滚动展示，
    /// 组内容与 iOS 二级页共用同一套构建函数。
    private var settingsMacContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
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
            .padding(.horizontal, 18)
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
        case .lyrics:
            lyricsGroup
        case .lockScreen:
            lockScreenGroup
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
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
                VStack(alignment: .leading, spacing: 14) {
                    content()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(settingsCardFill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8)
                }
                .shadow(color: .black.opacity(0.04), radius: 10, y: 4)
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

            Picker("默认播放音质", selection: Binding(
                get: { settings.audioQuality },
                set: { settings.audioQuality = $0; QualitySupport.rememberChoice($0) }
            )) {
                ForEach(AudioQuality.allCases) { quality in
                    Text("\(quality.displayName) · \(quality.sourceDisplayName)")
                        .tag(quality)
                }
            }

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
                                #endif
                                equalizer.setBalance(newValue)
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
            Text("音质在歌曲播放页调整；可用档位由账号接口或当前 LX 音源实际返回的数据共同决定。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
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

    private var lyricsGroup: some View {
        settingsGroupCard("歌词") {
            Text("歌词样式、逐字歌词、翻译和同步偏移请在歌曲播放页的“歌词设置”中调整。播放页会优先使用音源提供的真实逐字时间轴，没有时间轴时只做整行高亮。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Picker("歌词样式", selection: $settings.lyricsDisplayStyle) {
                ForEach(LyricsDisplayStyle.allCases) { style in
                    Text(style.displayName).tag(style)
                }
            }
            Toggle("显示逐字歌词", isOn: $settings.verbatimLyrics)
            Toggle("显示歌词翻译", isOn: $settings.showLyricsTranslation)
            Picker("日文歌词注音", selection: $settings.lyricsAnnotation) {
                ForEach(LyricsAnnotation.allCases) { annotation in
                    Text(annotation.displayName).tag(annotation)
                }
            }
            HStack {
                Text("歌词同步")
                Spacer()
                Text(String(format: "%+.2f 秒", settings.lyricsOffset))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: $settings.lyricsOffset, in: -2...2, step: 0.05)
            LyricsColorSettingsView()
#if os(macOS)
            Toggle("桌面歌词", isOn: $settings.showDesktopLyrics)
            Toggle("桌面歌词水平居中", isOn: $settings.desktopLyricsCentered)
                Text("开启后仅保留垂直位置，桌面歌词始终位于屏幕水平中心。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
#endif
        }
    }

    // MARK: - 2. 系统与扩展歌词

    private var lockScreenGroup: some View {
        settingsGroupCard("锁屏与灵动岛") {
#if os(iOS)
            LockScreenSettingsView()
#else
            Text("锁屏与灵动岛设置在 iOS 上提供。")
                .font(.caption)
                .foregroundStyle(.secondary)
#endif
        }
    }

    // MARK: - 3. 内容与存储

    private var pluginsGroup: some View {
        settingsGroupCard("音乐插件源") {
            NavigationLink(value: Destination.accountSync) {
                Label("账号与平台", systemImage: "person.crop.circle.badge.checkmark")
            }
            .frame(minHeight: 44)
            Text("网易云登录、歌单与播放记录同步都在这里。QQ、酷狗等其他平台的登录在「我的」页账号区。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

#if os(iOS)
            Divider()
            sourceManagerRow
            Text("音源管理是独立页面：可导入文件或在线链接、切换当前音源，并测试 musicUrl 接口。")
                .font(.caption)
                .foregroundStyle(.secondary)
#endif

            Divider()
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
        settings.audioQuality = .exhigh
        QualitySupport.rememberChoice(.exhigh)
        settings.playbackSourceMode = .automatic
        settings.appearance = .auto
#if os(iOS)
        settings.nowPlayingMode = .immersive
        settings.lockScreenImmersiveArtwork = true
        settings.lockScreenAnimatedArtworkAutoPlay = true
        settings.lockScreenAnimatedArtworkLowResolution = false
        settings.lockScreenLyricsEnabled = true
        settings.lockScreenLyricPosition = .artistBar
#endif
        settings.showLyricsTranslation = true
        settings.showLyricsRomaji = false
        settings.lyricsAnnotation = .off
        settings.lyricsDisplayStyle = .amll
        settings.verbatimLyrics = true
        settings.lyricsOffset = 0
        settings.lyricsCurrentColorHex = "#FFFFFF"
        settings.lyricsInactiveColorHex = "#B8B8B8"
        settings.enableUnblock = false
        settings.autoCheckUpdates = true
        settings.showDesktopLyrics = false
        settings.desktopLyricsCentered = false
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
        return "账号 网易云 登录 平台".contains(query)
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
        "歌词": "逐字 偏移 注音 翻译 同步 颜色 样式 桌面歌词",
        "锁屏与灵动岛": "锁屏 灵动岛 实时歌词 沉浸封面 动态效果 低分辨率 控制中心",
        "音乐插件源": "账号 平台 登录 网易云 qq 酷狗 同步 lx 音源 脚本 导入 b站 bilibili 视频",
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
        SettingsSection(title: "系统与扩展歌词", pages: [.lockScreen]),
        SettingsSection(title: "内容与存储", pages: [.plugins, .storage]),
        SettingsSection(title: "界面与应用", pages: [.pageAndTabBar, .general]),
        SettingsSection(title: "关于与开发", pages: [.about])
    ]

    private enum SettingsPage: String, CaseIterable, Identifiable, Hashable {
        case playbackAudio
        case playerInterface
        case lyrics
        case lockScreen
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
            case .lockScreen: return "锁屏与灵动岛"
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
            case .lyrics: return "quote.bubble.fill"
            case .lockScreen: return "lock.fill"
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
            case .lyrics: return "样式、逐字、翻译与颜色"
            case .lockScreen: return "实时歌词、沉浸封面与动态效果"
            case .plugins: return "账号与平台、LX 音源与 B 站设置"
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
            case .lockScreen: return ["锁屏与灵动岛"]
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
                detail: "动态封面：\(settings.lockScreenImmersiveArtwork ? "开" : "关")，自动播放：\(settings.lockScreenAnimatedArtworkAutoPlay ? "开" : "关")"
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

private struct LyricsColorSettingsView: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ColorPicker("正在唱的歌词颜色", selection: Binding(
                get: { settings.lyricsCurrentColor },
                set: { settings.lyricsCurrentColorHex = $0.hexString }
            ), supportsOpacity: false)
            ColorPicker("其他歌词颜色", selection: Binding(
                get: { settings.lyricsInactiveColor },
                set: { settings.lyricsInactiveColorHex = $0.hexString }
            ), supportsOpacity: false)
        }
    }
}

#if os(iOS)
private struct LockScreenSettingsView: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("锁屏歌词设置")
                    .font(.headline)
                Text("控制锁屏播放器、控制中心与灵动岛上显示的歌词与歌曲信息。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle(isOn: $settings.lockScreenLyricsEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("锁屏与灵动岛实时歌词")
                    Text("在锁屏播放器、控制中心与灵动岛实时滚动显示当前歌词（兼容 LiveContainer，暂停自动恢复）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // 标签单独成行左侧固定：Picker 选中项文案很长，
            // 与标签同排时会把标签挤没（实机截图出现过）。
            HStack(spacing: 8) {
                Text("锁屏歌词位置")
                    .lineLimit(1)
                    .layoutPriority(1)
                Spacer(minLength: 8)
                Picker("", selection: $settings.lockScreenLyricPosition) {
                    ForEach(LockScreenLyricPosition.allCases) { position in
                        Text(position.displayName)
                            .tag(position)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("锁屏歌词位置")
            Toggle("锁屏沉浸式封面", isOn: $settings.lockScreenImmersiveArtwork)
            Toggle("锁屏动态效果", isOn: $settings.lockScreenAnimatedArtworkAutoPlay)
            if settings.lockScreenAnimatedArtworkAutoPlay {
                Toggle("动态封面使用低分辨率", isOn: $settings.lockScreenAnimatedArtworkLowResolution)
                    .padding(.leading, 12)
            }
            Text("动态锁屏封面只影响锁屏与灵动岛展示，不会改变实际播放的音质。低电量模式下系统可能自动停用动态效果。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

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
