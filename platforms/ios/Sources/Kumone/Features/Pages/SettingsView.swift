import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import AVFoundation
import PhotosUI
#endif

struct SettingsView: View {
    @EnvironmentObject private var settings: SettingsManager
#if os(iOS)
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
    /// Expanded groups live only in this visit. Leaving Settings collapses them again.
    @State private var expandedSettings = Set<String>()

    @State private var settingsQuery = ""
    @State private var categoryQuery = ""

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
        settingsScroll(category: nil)
            .navigationDestination(for: SettingsCategory.self) { category in
                settingsScroll(category: category)
                    .navigationTitle(category.rawValue)
                    .navigationBarTitleDisplayMode(.inline)
                    .background(settingsPageFill)
                    .onAppear {
                        expandedSettings.removeAll()
                        categoryQuery = ""
                    }
                    .onDisappear {
                        expandedSettings.removeAll()
                        categoryQuery = ""
                    }
            }
#else
        settingsScroll(category: nil)
#endif
    }

    /// 设置主页（category 为 nil）与各二级页共用同一套滚动内容：
    /// 主页显示四分区卡片，点按经 NavigationStack push 进入二级页；
    /// 搜索时主页跨分区显示命中组，二级页只过滤本分区。
    private func settingsScroll(category: SettingsCategory?) -> some View {
        let query = category == nil ? settingsQuery : categoryQuery
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
#if os(iOS)
        let showsGroups = category != nil || !trimmedQuery.isEmpty
#else
        let showsGroups = true
#endif
        return SettingsPullSearchScrollView(
            query: category == nil ? $settingsQuery : $categoryQuery
        ) {
            VStack(alignment: .leading, spacing: 16) {
#if os(iOS)
            if category == nil && trimmedQuery.isEmpty {
                settingsCategoryCards
            }
#endif
            if showsGroups {
            settingsGroup("音源与音质", category: category, query: query) {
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
            }

            settingsGroup("播放设置", category: category, query: query) {
#if os(iOS)
                Toggle("播放失败时切换平台", isOn: $settings.enableSourcePlatformFallback)
                Text(settings.enableSourcePlatformFallback
                     ? "当前平台无法播放时，允许音源尝试其他平台的同名歌曲。"
                     : "单平台模式：只使用歌曲标记的平台，不跨平台匹配。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("与其他音频同时播放", isOn: $mixWithOthers)
                    .onChange(of: mixWithOthers) { value in
                        let options: AVAudioSession.CategoryOptions = value ? [.mixWithOthers] : []
                        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: options)
                    }
                Toggle("播放暂停淡入淡出", isOn: $fadeEnabled)
                Toggle("启动时自动播放上次歌曲", isOn: $autoPlayLast)
                MiniPlayerGestureSettingsView()
                Toggle("第三方音源播放会员歌时提醒", isOn: $vipReminder)
                Toggle("音质降级时提示", isOn: $qualityDowngradeNotice)
                Text("所选音质（如母带、环绕声）这首歌没有、改按较低音质播放时，是否弹出提示。关闭后只在诊断日志里记录。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("账号模式下用第三方音源播放会员歌曲", isOn: $vipThirdPartyFallback)
                Text("仅在播放来源为「账号音源（官方）」、账号不是会员、而歌曲需要会员时生效；会员账号始终使用账号音源播放会员歌曲。汽水只返回试听片段时，会自动尝试第三方音源补完整版。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("拔出耳机自动暂停", isOn: $settings.autoPauseOnRouteChange)
                Text(settings.autoPauseOnRouteChange
                     ? "断开耳机、车载或蓝牙输出时自动暂停当前歌曲。"
                     : "断开输出设备时继续播放，请确认周围环境适合播放。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("划掉后台后从上次位置继续", isOn: $settings.resumePlaybackPosition)
                Text(settings.resumePlaybackPosition
                     ? "重新打开应用时，会从上次听到的进度继续播放。"
                     : "重新打开应用时，当前歌曲从头播放。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
                Text("音频会按播放来源设置选择账号音源或已导入的 LX 音源；歌词、封面和评论仍按歌曲平台获取。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("音质在歌曲播放页调整；可用档位由账号接口或当前 LX 音源实际返回的数据共同决定。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            settingsGroup("账号与同步", category: category, query: query) {
                NavigationLink(value: Destination.accountSync) {
                    Label("网易云账号与同步", systemImage: "person.crop.circle.badge.checkmark")
                }
                .frame(minHeight: 44)
                Text("网易云登录、歌单与播放记录同步都在这里。QQ、酷狗等其他平台的登录在「我的」页账号区。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            settingsGroup("哔哩哔哩", category: category, query: query) {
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

#if os(iOS)
            settingsGroup("LX 音源", category: category, query: query) {
                sourceManagerRow
                Text("音源管理是独立页面：可导入文件或在线链接、切换当前音源，并测试 musicUrl 接口。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
#endif

            settingsGroup("主题模式", category: category, query: query) {
                AppearancePicker(selection: $settings.appearance)
            }

#if os(iOS)
            settingsGroup("播放器模式", category: category, query: query) {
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
            }

            settingsGroup("壁纸设置", category: category, query: query) {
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
                Toggle("同步到应用页面", isOn: $dynamicWallpaper.syncToApp)
                Toggle("同步到沉浸播放页", isOn: $dynamicWallpaper.syncToPlayer)
                Text("动态壁纸会在应用进入后台或开启减少动态效果时自动暂停；启用后优先显示，静态背景仍会保留。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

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
                    Toggle("同步到播放页", isOn: $backgroundStore.syncToPlayer)
                    Toggle("同步到应用页面", isOn: $backgroundStore.syncToApp)
                    backgroundBlurControl
                    Text("浅色和深色各自一张图。只设置其中一张时，另一种外观会沿用这张图。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            settingsGroup("播放器氛围", category: category, query: query) {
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
            }

#endif

            settingsGroup("歌词显示", category: category, query: query) {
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

            settingsGroup("锁屏设置", category: category, query: query) {
                LockScreenSettingsView()
            }

            settingsGroup("存储与下载", category: category, query: query) {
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

            settingsGroup("数据备份与恢复", category: category, query: query) {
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

#if os(iOS)
            settingsGroup("界面与颜色", category: category, query: query) {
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
                Toggle("关闭液态模式", isOn: $disableLiquid)
                Text("关闭后卡片和按钮使用普通半透明材质，更省电。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("触摸反馈", isOn: $hapticsEnabled)
                Text("点击按钮、卡片时让手机轻微震动一下。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("全局漂浮特效", isOn: $floatingEffects)
                if !hidesTabBarMinimizeToggle {
                    Toggle("滚动时收起底栏", isOn: $tabBarMinimizes)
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
            }
            settingsGroup("显示与性能", category: category, query: query) {
                Toggle("强制 120Hz", isOn: $highRefresh.isForced)
                Text("默认跟随系统；开启后保持最高刷新率，耗电会增加。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

#endif

            settingsGroup("关于与支持", category: category, query: query) {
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
#if os(iOS)
            // The floating player bar is rendered above this scroll view.
            // Keep the last settings group reachable instead of letting the
            // bar cover it on the smaller iPhone layouts.
            PlayerClearanceSpacer()
#endif
            }
            .padding(.horizontal, 18)
            .padding(.top, 30)
            .padding(.bottom, 30)
        }
        .scrollIndicators(.hidden)
        .background(Color.clear)
#if os(iOS)
        .tint(Theme.accent)
#endif
#if os(macOS)
        .frame(width: 440, height: 520)
#endif
        .task {
            DiagnosticLogStore.shared.append(
                level: .info, category: "设置",
                message: "设置页已打开",
                detail: "动态封面：\(settings.lockScreenImmersiveArtwork ? "开" : "关")，自动播放：\(settings.lockScreenAnimatedArtworkAutoPlay ? "开" : "关")"
            )
            updateCacheSize()
        }
    }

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

    private var settingsNavigationPresentation: some View {
        AnyView(settingsFilePresentation)
        .navigationTitle("设置")
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
#endif
        .background(settingsPageFill)
        .onAppear {
#if os(iOS)
            CrashCatcher.mark("设置页面 onAppear")
            // 进设置页整组底栏隐藏（含设置的子页面，子页面不复位）。
            BottomDockVisibilityStore.shared.setSettingsActive(true)
#endif
        }
        .onDisappear {
#if os(iOS)
            CrashCatcher.mark("设置页面 onDisappear")
#endif
            expandedSettings.removeAll()
        }
    }

    private var settingsSheetPresentation: some View {
        AnyView(settingsNavigationPresentation)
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

    private func settingsIcon(for title: String) -> String {
        switch title {
        case "音源与音质": return "waveform"
        case "播放设置": return "play.circle"
        case "哔哩哔哩": return "play.rectangle.fill"
        case "LX 音源": return "square.and.arrow.down"
        case "主题模式": return "circle.lefthalf.filled"
        case "播放器模式": return "slider.horizontal.3"
        case "壁纸设置": return "photo"
        case "播放器氛围": return "sparkles"
        case "歌词显示": return "quote.bubble"
        case "账号与同步": return "person.crop.circle.badge.checkmark"
        case "存储与下载": return "internaldrive"
        case "数据备份与恢复": return "arrow.triangle.2.circlepath"
        case "界面与颜色": return "paintpalette"
        case "显示与性能": return "speedometer"
        case "关于": return "info.circle"
        case "开发者", "开发者工具": return "hammer"
        default: return "gearshape"
        }
    }

    private func settingsGroup<Content: View>(
        _ title: String,
        category: SettingsCategory?,
        query: String,
        @ViewBuilder content: () -> Content
    ) -> AnyView {
        AnyView(settingsGroupContent(title, category: category, query: query, content: content))
    }

    @ViewBuilder
    private func settingsGroupContent<Content: View>(
        _ title: String,
        category: SettingsCategory?,
        query: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let isExpanded = expandedSettings.contains(title) || !query.isEmpty
        if isSettingsGroupVisible(title, category: category, query: query) {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    guard query.isEmpty else { return }
#if os(iOS)
                    CrashCatcher.mark("设置模块 \(title) \(isExpanded ? "收起" : "展开请求")")
#endif
                    withAnimation(.easeInOut(duration: 0.22)) {
                        if expandedSettings.contains(title) {
                            expandedSettings.remove(title)
                        } else {
                            expandedSettings.insert(title)
                        }
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: settingsIcon(for: title))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .frame(width: 34, height: 34)
                            .background(Theme.accent.opacity(0.13),
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 0 : -90))
                            .frame(width: 24, height: 24)
                            .background(Color.primary.opacity(0.05), in: Circle())
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 60)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isExpanded {
                    Divider()
                        .overlay(Color.primary.opacity(0.06))
                        .padding(.horizontal, 16)
                    VStack(alignment: .leading, spacing: 14) {
                        content()
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 16)
#if os(iOS)
                    .onAppear { CrashCatcher.mark("设置模块 \(title) onAppear") }
                    .onDisappear { CrashCatcher.mark("设置模块 \(title) onDisappear") }
#endif
                }
            }
            .background {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(settingsCardFill)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8)
            }
            .shadow(color: .black.opacity(0.04), radius: 10, y: 4)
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

    /// Beans-style two-level settings: category home -> category page, with
    /// a search box that shows matching groups from every category.
    enum SettingsCategory: String, CaseIterable, Identifiable, Hashable {
        case appearance = "外观与界面"
        case playback = "播放与音效"
        case accounts = "账号与平台"
        case about = "关于与支持"

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .appearance: return "paintbrush"
            case .playback: return "speaker.wave.3"
            case .accounts: return "person.2"
            case .about: return "info.circle"
            }
        }

        var summary: String {
            switch self {
            case .appearance: return "主题、播放器、壁纸设置、歌词显示、刷新率"
            case .playback: return "音源与音质、播放设置、LX 音源"
            case .accounts: return "账号登录、同步、哔哩哔哩"
            case .about: return "缓存与备份、反馈、诊断、关于"
            }
        }

        var groups: [String] {
            switch self {
            case .appearance:
                return ["界面与颜色", "主题模式", "播放器模式", "壁纸设置", "播放器氛围", "歌词显示", "锁屏设置", "显示与性能"]
            case .playback:
                return ["音源与音质", "播放设置", "LX 音源"]
            case .accounts:
                return ["账号与同步", "哔哩哔哩"]
            case .about:
                return ["存储与下载", "数据备份与恢复", "关于与支持"]
            }
        }
    }

    private static let settingsKeywords: [String: String] = [
        "音源与音质": "播放来源 播放音质 第三方音源 网络 wifi 蜂窝 回退 切换平台",
        "账号与同步": "登录 网易云 QQ 酷狗 平台显示 同步",
        "播放设置": "触感 启动自动播放 均衡器 睡眠 定时 与其他音频同时播放",
        "哔哩哔哩": "b站 bilibili 视频 登录",
        "LX 音源": "lx user api 脚本 导入",
        "主题模式": "深色 浅色 外观 颜色",
        "播放器模式": "唱片 布局 封面",
        "壁纸设置": "动态壁纸 自定义壁纸 图片背景 metal 流体 云层 背景 同步",
        "播放器氛围": "氛围 背景 光效",
        "歌词显示": "逐字 偏移 注音 翻译 同步",
        "存储与下载": "缓存 清理 下载 空间",
        "数据备份与恢复": "备份 导入 导出 恢复",
        "诊断": "诊断 日志 崩溃 卡死",
        "显示与性能": "高刷新率 120hz 帧率 性能",
        "界面与颜色": "强调色 颜色 液态 玻璃 漂浮 特效 底栏 语言",
        "关于与支持": "版本 日志 诊断 崩溃 卡死 反馈 工单 开发者工具",
        "关于": "版本 免责声明 运行环境"
    ]

    private func isSettingsGroupVisible(
        _ title: String,
        category: SettingsCategory?,
        query: String
    ) -> Bool {
#if os(iOS)
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !normalizedQuery.isEmpty {
            if let category, !category.groups.contains(title) { return false }
            let haystack = (title + " " + (Self.settingsKeywords[title] ?? "")).lowercased()
            return haystack.contains(normalizedQuery)
        }
        return category?.groups.contains(title) == true
#else
        return true
#endif
    }

#if os(iOS)
    /// 设置主页四分区卡片：点按经 NavigationStack push 进入二级页，
    /// 系统侧滑逐级 pop 回到本页，不再整页退出设置。
    @ViewBuilder
    private var settingsCategoryCards: some View {
        ForEach(SettingsCategory.allCases) { category in
            NavigationLink(value: category) {
                HStack(spacing: 16) {
                    Image(systemName: category.icon)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 48, height: 48)
                        .background(Theme.accent.opacity(0.13),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    VStack(alignment: .leading, spacing: 5) {
                        Text(category.rawValue)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(category.summary)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 20)
                .frame(minHeight: 96)
                .background(settingsCardFill, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8)
                }
                .shadow(color: .black.opacity(0.04), radius: 10, y: 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
#endif
#if os(iOS)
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

    private var cacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("im.missuo.Kumone/images", isDirectory: true)
    }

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

    private func updateCacheSizeLegacy() {
        let directory = cacheDirectory
        DispatchQueue.global(qos: .utility).async {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.fileSizeKey]
            )) ?? []
            let bytes = files.reduce(0) {
                $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
            let formatted = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            DispatchQueue.main.async { cacheSize = formatted }
        }
    }

    private func clearCacheLegacy() {
        let directory = cacheDirectory
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            DispatchQueue.main.async {
                cacheSize = "0 字节"
                ToastCenter.shared.show("缓存已清除")
            }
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

/// 设置页隐藏式搜索：搜索条默认不占位，在页面顶部向下拉过阈值后
/// 才展开（液态玻璃胶囊），展开即聚焦输入；点「取消」清空并收起，
/// 查询为空且未聚焦时向上滚过阈值也会自动收起。设置主页与各
/// 二级页各用一份实例，展开状态互不影响。
private struct SettingsPullSearchScrollView<Content: View>: View {
    @Binding var query: String
    @ViewBuilder var content: () -> Content

#if os(iOS)
    @State private var isSearchRevealed = false
    @FocusState private var isSearchFocused: Bool

    private static var revealThreshold: CGFloat { 64 }
    private static var hideThreshold: CGFloat { -120 }
#endif

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
#if os(iOS)
                if isSearchRevealed {
                    searchBar
                        .padding(.horizontal, 18)
                        .padding(.top, 12)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
#endif
                content()
            }
#if os(iOS)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: SettingsScrollOffsetKey.self,
                        value: proxy.frame(in: .named("settingsPullSearchScroll")).minY
                    )
                }
            }
#endif
        }
#if os(iOS)
        .coordinateSpace(name: "settingsPullSearchScroll")
        .onPreferenceChange(SettingsScrollOffsetKey.self) { minY in
            if minY > Self.revealThreshold, !isSearchRevealed {
                withAnimation(.easeInOut(duration: 0.25)) {
                    isSearchRevealed = true
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    isSearchFocused = true
                }
            } else if minY < Self.hideThreshold, isSearchRevealed,
                      query.isEmpty, !isSearchFocused {
                withAnimation(.easeInOut(duration: 0.25)) {
                    isSearchRevealed = false
                }
            }
        }
#endif
    }

#if os(iOS)
    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("搜索设置", text: $query)
                    .focused($isSearchFocused)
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
            .frame(minHeight: 46)
            .liquidGlass(interactive: true, in: Capsule())
            .animation(.easeInOut(duration: 0.15), value: query.isEmpty)

            Button("取消") {
                query = ""
                isSearchFocused = false
                withAnimation(.easeInOut(duration: 0.25)) {
                    isSearchRevealed = false
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Theme.accent)
            .buttonStyle(.plain)
        }
    }
#endif
}

#if os(iOS)
private struct SettingsScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}
#endif
