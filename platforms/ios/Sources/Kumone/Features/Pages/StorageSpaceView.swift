#if os(iOS)
import SwiftUI

/// 存储空间页：Cyanic 设置页风格（分组卡片、系统排版、
/// 液态玻璃按钮），数字全部来自 StorageSpaceManager 的
/// 真实枚举。音乐与数据缓存上限在本页以系统菜单直接
/// 选择，数据缓存另有自动清理开关，不再有二级页。
struct StorageSpaceView: View {
    @State private var snapshot: StorageSpaceManager.Snapshot?
    @State private var limitOption: MusicCacheManager.LimitOption = .automatic
    @State private var limitBytes: Int64 = 0
    @State private var dataLimitOption: DataCacheSettings.LimitOption = DataCacheSettings.limitOption
    @State private var dataLimitBytes: Int64 = 0
    @State private var dataAutoClean: Bool = DataCacheSettings.autoCleanEnabled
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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                headerCard
                categoryCard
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
                Text("将删除歌曲的节拍与 Coda AutoMix 分析结果，之后播放时会自动重新分析。歌曲文件不受影响。")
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

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            Text("Cyanic 占用")
                .font(AppFont.font(.headline))
                .foregroundStyle(.secondary)
            Text(snapshot.map { StorageSpaceManager.formatBytes($0.totalBytes) } ?? "计算中…")
                .font(AppFont.font(.largeTitle, weight: .bold))
                .foregroundStyle(.primary)
            storageBar
            legend
        }
        .padding(Theme.Spacing.page)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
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
                Rectangle().fill(Theme.accent)
                    .frame(width: cyanicWidth)
                Rectangle().fill(Color.secondary.opacity(0.45))
                    .frame(width: usedWidth)
                Rectangle().fill(Color.secondary.opacity(0.18))
            }
            .clipShape(Capsule())
        }
        .frame(height: 10)
    }

    private var legend: some View {
        HStack(spacing: Theme.Spacing.page) {
            legendItem(color: Theme.accent, text: percentText)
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

    private var categoryCard: some View {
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
        .padding(Theme.Spacing.page)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
    }

    private var dataCacheRow: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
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
            dataLimitMenuRow
            dataAutoCleanRow
            Text(dataCacheStatusText)
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 数据缓存上限（fix200）：与音乐缓存同一菜单形态；
    /// 上限口径为数据缓存与分析缓存两行合计（分析
    /// 缓存同属可再生数据，一并纳入预算）。
    private var dataLimitMenuRow: some View {
        Menu {
            Picker("数据缓存上限", selection: dataLimitSelection) {
                ForEach(DataCacheSettings.LimitOption.allCases) { option in
                    Text(dataLimitOptionLabel(option)).tag(option)
                }
            }
        } label: {
            HStack(spacing: Theme.Spacing.md) {
                Text("数据缓存上限：\(dataLimitDescription)")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: Theme.Spacing.md)
                Text("修改上限")
                    .font(AppFont.font(.subheadline, weight: .medium))
                    .foregroundStyle(Theme.accent)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, Theme.Spacing.xl)
            .frame(minHeight: 44)
            .compatGlass(flattenOnWallpaper: false,
                         in: RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
            .contentShape(Rectangle())
        }
        .disabled(isWorking)
    }

    private var dataAutoCleanRow: some View {
        HStack(spacing: Theme.Spacing.md) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text("自动清理")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.primary)
                Text(dataAutoClean
                     ? "启动与写入时自动清理过期缓存，超限时按最近使用顺序淘汰"
                     : "已关闭：上限仅用于统计提示，不会自动删除数据缓存")
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Theme.Spacing.md)
            Toggle("", isOn: dataAutoCleanBinding)
                .labelsHidden()
        }
        .padding(.horizontal, Theme.Spacing.xl)
        .padding(.vertical, Theme.Spacing.md)
        .frame(minHeight: 44)
        .compatGlass(flattenOnWallpaper: false,
                     in: RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
        .disabled(isWorking)
    }

    private var dataCacheStatusText: String {
        guard let snapshot else { return "当前占用计算中…" }
        let used = snapshot.dataCacheBytes + snapshot.analysisCacheBytes
        let base = "当前占用（含分析缓存）\(StorageSpaceManager.formatBytes(used)) / 上限 \(StorageSpaceManager.formatBytes(dataLimitBytes))"
        return dataAutoClean
            ? base + " · 自动清理已开启"
            : base + " · 自动清理已关闭，上限仅作统计提示，可随时手动清理"
    }

    private var dataLimitSelection: Binding<DataCacheSettings.LimitOption> {
        Binding(
            get: { dataLimitOption },
            set: { option in
                guard option != dataLimitOption else { return }
                dataLimitOption = option
                Task { await applyDataLimit(option) }
            })
    }

    private func dataLimitOptionLabel(_ option: DataCacheSettings.LimitOption) -> String {
        switch option {
        case .automatic:
            return "自动设置（预估 \(StorageSpaceManager.formatCap(dataAutomaticLimitBytes))）"
        default:
            return option.displayName
        }
    }

    private var dataAutomaticLimitBytes: Int64 {
        guard let snapshot else { return dataLimitBytes }
        return DataCacheSettings.automaticLimitBytes(
            volumeTotal: snapshot.volumeTotalBytes,
            volumeAvailable: snapshot.volumeAvailableBytes)
    }

    private var dataLimitDescription: String {
        switch dataLimitOption {
        case .automatic:
            return "自动（预估 \(StorageSpaceManager.formatCap(dataLimitBytes))）"
        default:
            return dataLimitOption.displayName
        }
    }

    private var dataAutoCleanBinding: Binding<Bool> {
        Binding(
            get: { dataAutoClean },
            set: { enabled in
                guard enabled != dataAutoClean else { return }
                dataAutoClean = enabled
                Task { await applyDataAutoClean(enabled) }
            })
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
            limitMenuRow
        }
    }

    /// 缓存上限：系统液态玻璃菜单直接选择，选中项带对号，
    /// 选择即时生效并持久化（LRU 语义由 MusicCacheManager
    /// 的 setLimit 保证）。
    private var limitMenuRow: some View {
        Menu {
            Picker("音乐缓存上限", selection: limitSelection) {
                ForEach(MusicCacheManager.LimitOption.allCases) { option in
                    Text(limitOptionLabel(option)).tag(option)
                }
            }
        } label: {
            HStack(spacing: Theme.Spacing.md) {
                Text("缓存上限：\(limitDescription)")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: Theme.Spacing.md)
                Text("修改上限")
                    .font(AppFont.font(.subheadline, weight: .medium))
                    .foregroundStyle(Theme.accent)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, Theme.Spacing.xl)
            .frame(minHeight: 44)
            .compatGlass(flattenOnWallpaper: false,
                         in: RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
            .contentShape(Rectangle())
        }
        .disabled(isWorking)
    }

    private var limitSelection: Binding<MusicCacheManager.LimitOption> {
        Binding(
            get: { limitOption },
            set: { option in
                guard option != limitOption else { return }
                limitOption = option
                Task { await applyLimit(option) }
            })
    }

    private func limitOptionLabel(_ option: MusicCacheManager.LimitOption) -> String {
        switch option {
        case .automatic:
            return "自动设置（预估 \(StorageSpaceManager.formatCap(automaticLimitBytes))）"
        case .none:
            return "不缓存"
        default:
            return option.displayName
        }
    }

    private var automaticLimitBytes: Int64 {
        guard let snapshot else { return limitBytes }
        return MusicCacheManager.automaticLimitBytes(
            volumeTotal: snapshot.volumeTotalBytes,
            volumeAvailable: snapshot.volumeAvailableBytes)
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
            description: "歌曲的节拍与 Coda AutoMix 分析结果，与歌曲文件分开存放，清理歌曲缓存不会删除它。",
            explanation: Explanation(
                id: "analysis", title: "分析缓存",
                message: "播放时生成的节拍与 Coda AutoMix 分析保存在独立目录，与歌曲文件分开存放。清理音乐缓存不会删除分析结果，清理分析缓存也不会删除歌曲文件；分析被清理后，下次播放会自动重新分析。")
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
                glassButtonLabel("管理")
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

    private func glassButtonLabel(_ title: String) -> some View {
        Text(title)
            .font(AppFont.font(.subheadline, weight: .medium))
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, Theme.Spacing.section)
            .frame(minHeight: 34)
            .compatGlass(flattenOnWallpaper: false, in: Capsule())
            .contentShape(Capsule())
    }

    private func clearButton(enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            glassButtonLabel("清理")
                .opacity(enabled ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .disabled(!enabled || isWorking)
    }

    private func manageButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            glassButtonLabel("管理")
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
        dataLimitOption = DataCacheSettings.limitOption
        dataLimitBytes = DataCacheSettings.effectiveLimitBytes()
        dataAutoClean = DataCacheSettings.autoCleanEnabled
    }

    /// 数据缓存上限变更（fix200）：持久化后，自动清理
    /// 开启时立即按新上限淘汰一轮；关闭时仅更新统计
    /// 口径，不自动删。
    private func applyDataLimit(_ option: DataCacheSettings.LimitOption) async {
        guard !isWorking else { return }
        isWorking = true
        DataCacheSettings.limitOption = option
        if DataCacheSettings.autoCleanEnabled {
            await CacheMaintenance.enforceDataCacheBudget(reason: "修改上限")
        }
        await reload(force: true)
        isWorking = false
        switch option {
        case .automatic:
            FeedbackCenter.shared.show(
                "数据缓存上限已设置为自动（预估 \(StorageSpaceManager.formatCap(dataLimitBytes))）",
                kind: .success)
        default:
            FeedbackCenter.shared.show(
                "数据缓存上限已设置为 \(option.displayName)",
                kind: .success)
        }
    }

    /// 自动清理开关变更（fix200）：开启时立即跑一轮
    /// 清扫与预算淘汰；关闭时仅持久化，上限转为统计
    /// 提示，手动清理入口保留。
    private func applyDataAutoClean(_ enabled: Bool) async {
        guard !isWorking else { return }
        isWorking = true
        DataCacheSettings.autoCleanEnabled = enabled
        if enabled {
            await CacheMaintenance.runAutoCleanupNow()
        }
        await reload(force: true)
        isWorking = false
        FeedbackCenter.shared.show(
            enabled
                ? "数据缓存自动清理已开启"
                : "数据缓存自动清理已关闭，上限仅作统计提示",
            kind: .success)
    }

    private func applyLimit(_ option: MusicCacheManager.LimitOption) async {
        guard !isWorking else { return }
        isWorking = true
        let bytes = await MusicCacheManager.shared.setLimit(
            option,
            protectedPlaybackKey: PlayerService.shared.protectedCachePlaybackKey)
        await StorageSpaceManager.shared.invalidate()
        await reload(force: true)
        isWorking = false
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
            protectedPlaybackKey: PlayerService.shared.protectedCachePlaybackKey)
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
                        in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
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
