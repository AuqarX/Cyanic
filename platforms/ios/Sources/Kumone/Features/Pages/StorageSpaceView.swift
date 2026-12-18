#if os(iOS)
import SwiftUI

/// 存储空间页（build131）：照网易云「存储空间」参考图——
/// 顶部总占用与三段存储条，下方白色卡内按数据缓存 /
/// 音乐缓存 / 下载的资源 / 自定义资源 / 必要文件分行，
/// 数字全部来自 StorageSpaceManager 的真实枚举。
struct StorageSpaceView: View {
    @State private var snapshot: StorageSpaceManager.Snapshot?
    @State private var limitOption: MusicCacheManager.LimitOption = .automatic
    @State private var limitBytes: Int64 = 0
    @State private var isWorking = false
    @State private var showDownloads = false
    @State private var confirmAction: ConfirmAction?
    @State private var explanation: Explanation?

    private enum ConfirmAction: Identifiable {
        case clearDataCache
        case clearMusicCache
        case clearAnalysisCache

        var id: String {
            switch self {
            case .clearDataCache: return "data"
            case .clearMusicCache: return "music"
            case .clearAnalysisCache: return "analysis"
            }
        }

        var title: String {
            switch self {
            case .clearDataCache: return "清理数据缓存？"
            case .clearMusicCache: return "清理音乐缓存？"
            case .clearAnalysisCache: return "清理分析缓存？"
            }
        }
    }

    private struct Explanation: Identifiable {
        let id: String
        let title: String
        let message: String
    }

    private var accentRed: Color {
        Color(red: 0.93, green: 0.11, blue: 0.14)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                header
                card
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.top, Theme.Spacing.page)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("存储空间")
        .navigationBarTitleDisplayMode(.inline)
        .task { await reload(force: true) }
        .sheet(isPresented: $showDownloads, onDismiss: {
            Task { await reload(force: true) }
        }) {
            DownloadsView()
        }
        .alert(Text(confirmAction?.title ?? "清理缓存？"),
               isPresented: Binding(
                   get: { confirmAction != nil },
                   set: { if !$0 { confirmAction = nil } }),
               presenting: confirmAction) { action in
            Button("取消", role: .cancel) {}
            Button("清理", role: .destructive) {
                Task {
                    switch action {
                    case .clearDataCache: await clearDataCache()
                    case .clearMusicCache: await clearMusicCache()
                    case .clearAnalysisCache: await clearAnalysisCache()
                    }
                }
            }
        } message: { action in
            switch action {
            case .clearDataCache:
                Text("将删除图片、目录与临时数据缓存，清理后不会影响正常使用。")
            case .clearMusicCache:
                Text("将删除全部已缓存的歌曲文件，之后听歌会重新联网加载。已下载的歌曲不受影响。")
            case .clearAnalysisCache:
                Text("将删除歌曲的节拍与 AutoMix 分析结果，之后播放时会自动重新分析。歌曲文件不受影响。")
            }
        }
        .alert(Text(explanation?.title ?? "说明"),
               isPresented: Binding(
                   get: { explanation != nil },
                   set: { if !$0 { explanation = nil } }),
               presenting: explanation) { _ in
            Button("知道了") {}
        } message: { item in
            Text(item.message)
        }
    }

    // MARK: - 顶部总占用

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            Text("Cyanic 占用")
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.primary)
            Text(snapshot.map { StorageSpaceManager.formatBytes($0.totalBytes) } ?? "计算中…")
                .font(AppFont.font(.largeTitle, weight: .bold))
                .foregroundStyle(.primary)
            storageBar
                .padding(.top, Theme.Spacing.lg)
            legend
        }
    }

    private var storageBar: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let total = Double(max(snapshot?.volumeTotalBytes ?? 0, 1))
            let cyanic = Double(snapshot?.totalBytes ?? 0) / total
            let used = Double(snapshot?.volumeUsedBytes ?? 0) / total
            let cyanicWidth = snapshot == nil ? 0 : max(4, width * cyanic)
            let usedWidth = max(0, width * used - cyanicWidth)
            HStack(spacing: Theme.Spacing.none) {
                Rectangle().fill(accentRed)
                    .frame(width: cyanicWidth)
                Rectangle().fill(Color.secondary.opacity(0.45))
                    .frame(width: usedWidth)
                Rectangle().fill(Color.secondary.opacity(0.18))
            }
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous))
        }
        .frame(height: 10)
    }

    private var legend: some View {
        HStack(spacing: Theme.Spacing.page) {
            legendItem(color: accentRed, text: percentText)
            Spacer(minLength: Theme.Spacing.md)
            legendItem(color: Color.secondary.opacity(0.45), text: "手机已用")
            Spacer(minLength: Theme.Spacing.md)
            legendItem(color: Color.secondary.opacity(0.25), text: "手机可用")
        }
        .font(AppFont.font(.caption))
        .foregroundStyle(.secondary)
    }

    private func legendItem(color: Color, text: String) -> some View {
        HStack(spacing: Theme.Spacing.sm) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).lineLimit(1)
        }
    }

    private var percentText: String {
        guard let snapshot else { return "Cyanic 占用计算中" }
        let percent = snapshot.cyanicPercent
        if percent < 0.01 { return "Cyanic 占用不足 0.01%" }
        if percent < 1 { return String(format: "Cyanic 占用 %.2f%%", percent) }
        if percent < 10 { return String(format: "Cyanic 占用 %.1f%%", percent) }
        return String(format: "Cyanic 占用 %.0f%%", percent)
    }

    // MARK: - 分类卡

    private var card: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.none) {
            dataCacheRow
            Divider().padding(.vertical, Theme.Spacing.page)
            musicCacheRow
            Divider().padding(.vertical, Theme.Spacing.page)
            analysisCacheRow
            Divider().padding(.vertical, Theme.Spacing.page)
            downloadsRow
            Divider().padding(.vertical, Theme.Spacing.page)
            customRow
            Divider().padding(.vertical, Theme.Spacing.page)
            necessaryRow
        }
        .padding(Theme.Spacing.section)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }

    private var dataCacheRow: some View {
        storageRow(
            title: "数据缓存",
            sizeText: sizeText(snapshot?.dataCacheBytes),
            description: "使用 Cyanic 过程中产生的临时数据，可提高 Cyanic 使用的流畅性，清理后不会影响正常使用。",
            explanation: Explanation(
                id: "data", title: "数据缓存",
                message: "包含封面与图片缓存、推荐与目录数据、歌词匹配缓存、锁屏封面渲染文件、诊断日志和临时文件。清理后这些内容会在需要时重新生成，不影响收藏、歌单与下载。")
        ) {
            clearButton(enabled: (snapshot?.dataCacheBytes ?? 0) > 0) {
                confirmAction = .clearDataCache
            }
        }
    }

    private var musicCacheRow: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            storageRow(
                title: "音乐缓存",
                sizeText: musicSizeText,
                description: "听歌过程中产生的歌曲缓存，可以提高听歌的流畅性，减少流量消耗。",
                explanation: Explanation(
                    id: "music", title: "音乐缓存",
                    message: "播放歌曲时会自动把歌曲文件缓存到本机，同音质重播时直接播放缓存，不再联网加载。缓存按最近播放顺序保留，超过上限时自动删除最久未听的歌曲。已下载的歌曲不计入音乐缓存。")
            ) {
                clearButton(enabled: (snapshot?.musicCacheBytes ?? 0) > 0) {
                    confirmAction = .clearMusicCache
                }
            }
            NavigationLink {
                MusicCacheLimitView()
            } label: {
                HStack(spacing: Theme.Spacing.md) {
                    Text("缓存上限：\(limitDescription)")
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: Theme.Spacing.md)
                    Text("修改上限")
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.blue)
                }
                .padding(.horizontal, Theme.Spacing.xl)
                .frame(minHeight: 44)
                .background(Color(uiColor: .tertiarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var musicSizeText: String {
        guard let snapshot else { return "计算中…" }
        return "\(StorageSpaceManager.formatBytes(snapshot.musicCacheBytes))（\(snapshot.musicSongCount) 首）"
    }

    private var limitDescription: String {
        switch limitOption {
        case .automatic:
            return "自动（预估 \(StorageSpaceManager.formatCap(limitBytes))）"
        case .none:
            return "不缓存"
        default:
            return limitOption.displayName
        }
    }

    private var analysisCacheRow: some View {
        storageRow(
            title: "分析缓存",
            sizeText: analysisSizeText,
            description: "歌曲的节拍与 AutoMix 分析结果，与歌曲文件分开存放，清理歌曲缓存不会删除它。",
            explanation: Explanation(
                id: "analysis", title: "分析缓存",
                message: "播放时生成的节拍、响度与能量分析保存在独立目录，有自己的容量上限（64 MB），按最近使用顺序保留。清理音乐缓存不会删除分析结果，清理分析缓存也不会删除歌曲文件；分析被清理后，下次播放会自动重新分析。")
        ) {
            clearButton(enabled: (snapshot?.analysisCacheBytes ?? 0) > 0) {
                confirmAction = .clearAnalysisCache
            }
        }
    }

    private var analysisSizeText: String {
        guard let snapshot else { return "计算中…" }
        return "\(StorageSpaceManager.formatBytes(snapshot.analysisCacheBytes))（\(snapshot.analysisCount) 首）"
    }

    private var downloadsRow: some View {
        storageRow(
            title: "下载的资源",
            sizeText: sizeText(snapshot?.downloadsBytes),
            description: "在 Cyanic 下载目录中的单曲，请谨慎清理。",
            explanation: nil
        ) {
            manageButton {
                showDownloads = true
            }
        }
    }

    private var customRow: some View {
        storageRow(
            title: "自定义资源",
            sizeText: sizeText(snapshot?.customBytes),
            description: "自定义背景、资料卡图片与导入字体等你导入的资源，删除后对应效果会恢复默认。",
            explanation: nil
        ) {
            NavigationLink {
                CustomResourcesView()
            } label: {
                Text("管理")
                    .font(AppFont.font(.subheadline, weight: .medium))
                    .foregroundStyle(accentRed)
                    .padding(.horizontal, Theme.Spacing.section)
                    .frame(minHeight: 34)
                    .overlay {
                        Capsule().stroke(accentRed.opacity(0.55), lineWidth: 1)
                    }
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    private var necessaryRow: some View {
        storageRow(
            title: "必要文件",
            sizeText: sizeText(snapshot?.necessaryBytes),
            description: "Cyanic 运行所需的必要文件，包含应用包大小。数据大小因当前 Cyanic 的使用情况而异。",
            explanation: nil
        ) {
            EmptyView()
        }
    }

    // MARK: - 行与按钮

    private func storageRow<Action: View>(
        title: String,
        sizeText: String,
        description: String,
        explanation: Explanation?,
        @ViewBuilder action: () -> Action
    ) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(spacing: Theme.Spacing.sm) {
                Text(title)
                    .font(AppFont.font(.body, weight: .medium))
                    .foregroundStyle(.primary)
                if let explanation {
                    Button {
                        self.explanation = explanation
                    } label: {
                        Image(systemName: "questionmark.circle")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("查看\(title)说明"))
                }
                Spacer(minLength: Theme.Spacing.xl)
                action()
            }
            Text(sizeText)
                .font(AppFont.font(.title, weight: .semibold))
                .foregroundStyle(.primary)
            Text(description)
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func clearButton(enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("清理")
                .font(AppFont.font(.subheadline, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, Theme.Spacing.section)
                .frame(minHeight: 34)
                .background(enabled ? accentRed : accentRed.opacity(0.32), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled || isWorking)
    }

    private func manageButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("管理")
                .font(AppFont.font(.subheadline, weight: .medium))
                .foregroundStyle(accentRed)
                .padding(.horizontal, Theme.Spacing.section)
                .frame(minHeight: 34)
                .overlay {
                    Capsule().stroke(accentRed.opacity(0.55), lineWidth: 1)
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isWorking)
    }

    private func sizeText(_ bytes: Int64?) -> String {
        guard let bytes else { return "计算中…" }
        return StorageSpaceManager.formatBytes(bytes)
    }

    // MARK: - 数据

    private func reload(force: Bool) async {
        let loaded = await StorageSpaceManager.shared.snapshot(forceRefresh: force)
        snapshot = loaded
        limitOption = await MusicCacheManager.shared.limitOption
        limitBytes = await MusicCacheManager.shared.effectiveLimitBytes()
    }

    private func clearDataCache() async {
        guard !isWorking else { return }
        isWorking = true
        let before = snapshot?.dataCacheBytes ?? 0
        await StorageSpaceManager.shared.clearDataCache()
        await reload(force: true)
        isWorking = false
        let cleared = max(0, before - (snapshot?.dataCacheBytes ?? 0))
        FeedbackCenter.shared.show(
            cleared > 0
                ? "数据缓存已清理 \(StorageSpaceManager.formatBytes(cleared))"
                : "数据缓存已清理",
            kind: .success)
    }

    private func clearAnalysisCache() async {
        guard !isWorking else { return }
        isWorking = true
        let before = snapshot?.analysisCacheBytes ?? 0
        await StorageSpaceManager.shared.clearAnalysisCache()
        await reload(force: true)
        isWorking = false
        let cleared = max(0, before - (snapshot?.analysisCacheBytes ?? 0))
        FeedbackCenter.shared.show(
            cleared > 0
                ? "分析缓存已清理 \(StorageSpaceManager.formatBytes(cleared))"
                : "分析缓存已清理",
            kind: .success)
    }

    private func clearMusicCache() async {
        guard !isWorking else { return }
        isWorking = true
        let result = await MusicCacheManager.shared.clearAll(
            protectedPlaybackKey: PlayerService.shared.currentTrack?.playbackKey)
        await StorageSpaceManager.shared.invalidate()
        await reload(force: true)
        isWorking = false
        FeedbackCenter.shared.show(
            result.fileCount > 0
                ? "音乐缓存已清理 \(StorageSpaceManager.formatBytes(result.byteCount))"
                : "音乐缓存已清理",
            kind: .success)
    }
}

// MARK: - 设置音乐缓存上限

/// 照参考图二：自动设置（带评估值）+ 固定档位单选，
/// 选中项右侧红色对号，选择即时生效。
struct MusicCacheLimitView: View {
    @State private var selected: MusicCacheManager.LimitOption = MusicCacheManager.storedLimitOption
    @State private var automaticBytes: Int64 = 0
    @State private var isApplying = false
    @State private var showsAutomaticInfo = false

    private var accentRed: Color {
        Color(red: 0.93, green: 0.11, blue: 0.14)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.none) {
                automaticRow
                ForEach(fixedOptions) { option in
                    Divider().padding(.leading, Theme.Spacing.page)
                    optionRow(option)
                }
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .padding(.top, Theme.Spacing.xxl)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("设置音乐缓存上限")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            selected = await MusicCacheManager.shared.limitOption
            automaticBytes = MusicCacheManager.automaticLimitBytes(
                volumeTotal: volumeValues.total,
                volumeAvailable: volumeValues.available)
        }
        .alert("自动设置", isPresented: $showsAutomaticInfo) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("按手机容量自动评估：取总容量的十分之一与可用空间的一半中的较小值，最高 30G。空间不足时暂停写入新缓存，已有缓存不会被清空。")
        }
    }

    private var fixedOptions: [MusicCacheManager.LimitOption] {
        MusicCacheManager.LimitOption.allCases.filter { $0 != .automatic }
    }

    private var volumeValues: (total: Int64, available: Int64) {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let values = try? home.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey
        ])
        return (Int64(values?.volumeTotalCapacity ?? 0),
                Int64(values?.volumeAvailableCapacityForImportantUsage ?? 0))
    }

    private var automaticRow: some View {
        HStack(spacing: Theme.Spacing.xl) {
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    HStack(spacing: Theme.Spacing.sm) {
                        Text("自动设置")
                            .font(AppFont.font(.body))
                            .foregroundStyle(.primary)
                        Button {
                            showsAutomaticInfo = true
                        } label: {
                            Image(systemName: "questionmark.circle")
                                .font(.system(size: 14))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("自动设置说明"))
                    }
                    Text("根据手机可用空间，自动设置音乐缓存上限\n目前评估为 \(StorageSpaceManager.formatCap(automaticBytes))")
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Theme.Spacing.xl)
                if selected == .automatic {
                    checkmark
                }
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.vertical, Theme.Spacing.xxl)
            .contentShape(Rectangle())
            .onTapGesture {
                if !isApplying { apply(.automatic) }
            }
    }

    private func optionRow(_ option: MusicCacheManager.LimitOption) -> some View {
        Button {
            apply(option)
        } label: {
            HStack(spacing: Theme.Spacing.xl) {
                Text(option.displayName)
                    .font(AppFont.font(.body))
                    .foregroundStyle(.primary)
                Spacer(minLength: Theme.Spacing.xl)
                if selected == option {
                    checkmark
                }
            }
            .padding(.horizontal, Theme.Spacing.page)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isApplying)
    }

    private var checkmark: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(accentRed)
    }

    private func apply(_ option: MusicCacheManager.LimitOption) {
        guard option != selected, !isApplying else { return }
        isApplying = true
        selected = option
        Task {
            let bytes = await MusicCacheManager.shared.setLimit(
                option,
                protectedPlaybackKey: PlayerService.shared.currentTrack?.playbackKey)
            await StorageSpaceManager.shared.invalidate()
            isApplying = false
            switch option {
            case .automatic:
                FeedbackCenter.shared.show(
                    "音乐缓存上限已设置为自动（预估 \(StorageSpaceManager.formatCap(bytes))）",
                    kind: .success)
            case .none:
                FeedbackCenter.shared.show(
                    "已设置为不缓存，新播放的歌曲不会写入音乐缓存",
                    kind: .success)
            default:
                FeedbackCenter.shared.show(
                    "音乐缓存上限已设置为 \(option.displayName)",
                    kind: .success)
            }
        }
    }
}

// MARK: - 自定义资源管理

/// 自定义资源逐项管理：每项显示占用，删除走二次确认，
/// 删除后对应效果恢复默认。
struct CustomResourcesView: View {
    @State private var items: [StorageSpaceManager.CustomResourceItem] = []
    @State private var isLoading = true
    @State private var pendingDelete: StorageSpaceManager.CustomResourceItem?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.none) {
                if isLoading {
                    HStack(spacing: Theme.Spacing.lg) {
                        ProgressView()
                        Text("计算中…")
                            .font(AppFont.font(.subheadline))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.Spacing.section)
                } else {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        if index > 0 {
                            Divider().padding(.leading, Theme.Spacing.page)
                        }
                        itemRow(item)
                    }
                }
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.top, Theme.Spacing.page)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("自定义资源")
        .navigationBarTitleDisplayMode(.inline)
        .task { await reload() }
        .alert(Text(pendingDelete.map { "删除「\($0.title)」？" } ?? "删除？"),
               isPresented: Binding(
                   get: { pendingDelete != nil },
                   set: { if !$0 { pendingDelete = nil } }),
               presenting: pendingDelete) { item in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                Task { await delete(item) }
            }
        } message: { item in
            Text(deleteMessage(for: item))
        }
    }

    private func itemRow(_ item: StorageSpaceManager.CustomResourceItem) -> some View {
        HStack(spacing: Theme.Spacing.xl) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(item.title)
                    .font(AppFont.font(.body, weight: .medium))
                    .foregroundStyle(.primary)
                Text(item.detail)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Theme.Spacing.xl)
            Text(StorageSpaceManager.formatBytes(item.byteCount))
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
            Button("删除") {
                pendingDelete = item
            }
            .font(AppFont.font(.subheadline, weight: .medium))
            .foregroundStyle(.red)
            .disabled(item.byteCount <= 0)
            .opacity(item.byteCount <= 0 ? 0.35 : 1)
        }
        .padding(.horizontal, Theme.Spacing.page)
        .padding(.vertical, Theme.Spacing.xxl)
    }

    private func deleteMessage(for item: StorageSpaceManager.CustomResourceItem) -> String {
        switch item.kind {
        case .wallpaperLight, .wallpaperDark:
            return "删除后该外观下的自定义背景将恢复默认。"
        case .waterWallpaper:
            return "删除后水面壁纸将恢复默认渐变。"
        case .profileCard:
            return "删除后资料卡头像与背景将恢复默认。"
        case .importedFont:
            return "删除后字体将恢复为系统默认。"
        }
    }

    private func reload() async {
        items = await StorageSpaceManager.shared.customResources(forceRefresh: true)
        isLoading = false
    }

    private func delete(_ item: StorageSpaceManager.CustomResourceItem) async {
        switch item.kind {
        case .wallpaperLight:
            BackgroundImageStore.shared.clear(dark: false)
        case .wallpaperDark:
            BackgroundImageStore.shared.clear(dark: true)
        case .waterWallpaper:
            DynamicWallpaperStore.shared.removeWaterImage()
        case .profileCard:
            ProfileAppearanceStore.clearAllStoresImages()
        case .importedFont:
            AppFontStore.shared.clear()
        }
        await StorageSpaceManager.shared.invalidate()
        await reload()
        FeedbackCenter.shared.show("已删除\(item.title)", kind: .success)
    }
}
#endif
