#if os(iOS)
import CoreTransferable
import Observation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 完整听歌报告页（Destination.listeningReport）：
/// 报告卡点按进入。2026-12-19 全部重做：顶部今日
/// 24 小时圆环（恒为今日）+ 周/月/年周期卡、听歌
/// 分布、最常听歌曲、平台分布，数据全部来自本机
/// ListeningStatsStore（daily 每日秒数 + 逐曲事件
/// 日志，自 build-152 起积累）；数据不足的板块如实
/// 空态，不编造。官方听歌排行已迁回独立页
/// （ListeningRankView），本页不再承载官方数据。
struct ListeningReportPage: View {
    private var stats = ListeningStatsStore.shared
    private var player = PlayerService.shared
    private var earphoneStore = ReportEarphoneImageStore.shared

    @State private var kind: ReportPeriodKind = .week
    @State private var offset = 0
    /// 听歌分布卡独立周期（2026-12-19 10:03 定版：
    /// 卡内周/月切换只控制分布卡自身，不与顶部
    /// 周/月/年胶囊同步；顶部切到年时分布跟随进
    /// 年视图，卡内可再切回月独立）。
    @State private var distKind: ReportPeriodKind = .week
    @State private var distOffset = 0
    @State private var distSnapshot: ReportPeriodSnapshot?
    @State private var snapshot: ReportPeriodSnapshot?
    @State private var today: ReportTodaySnapshot?
    @State private var updatedAt = Date()
    @State private var selectedBarDate: Date?
    @State private var selectedMonthDay: Date?
    @State private var barsShown = false
    @State private var coverImage: UIImage?
    @State private var loadedCoverURL: URL?
    @State private var coverColors: ArtworkColors = .fallback
    /// 整页背景取色源：本周最常听歌曲封面（与报告
    /// 周周期同一区间、与图 2 周期卡同一取色管线）。
    @State private var weekCoverURL: URL?
    @State private var loadedWeekCoverURL: URL?
    @State private var weekColors: ArtworkColors = .fallback
    @State private var shareImage: ReportShareCardImage?
    @State private var isRenderingShare = false
    @State private var showEarphonePicker = false
    @State private var earphoneItem: PhotosPickerItem?
    @State private var segmentDrag: CGFloat = 0
    @AppStorage("officialReport.mode") private var reportModeRaw = OfficialReportMode.local.rawValue
    @State private var reportModeDrag: CGFloat = 0
    @State private var officialRefreshTick = 0
    @State private var topMode: ReportTopMode = .songs
    @State private var topModeDrag: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    /// tab 过渡背板抵消位移（fix186）：整栈微移
    /// 时封面渐变背板反向抵消保持静止。
    @Environment(\.tabBackdropCounterOffsetX) private var backdropCounterOffsetX

    private var reportMode: OfficialReportMode {
        OfficialReportMode(rawValue: reportModeRaw) ?? .local
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.section) {
                if reportMode == .local {
                    header
                    ringSection
                    periodSwitcher
                    periodBar
                    periodCard
                    topSongsSection
                    distributionSection
                    platformSection
                } else {
                    OfficialListeningReportView(refreshTick: officialRefreshTick)
                }
                PlayerClearanceSpacer()
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.top, reportMode == .official ? Theme.Spacing.page : Theme.Spacing.xl)
        }
        .detailSoftTopScrollEdge()
        .background { pageBackground }
        .publishReportBackdrop(isLight: reportBackdropIsLight)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .compatHiddenToolbarBackground()
        .toolbar {
            ToolbarItem(placement: .principal) {
                reportModeCapsule
            }
            if reportMode == .official {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        officialRefreshTick += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 36, height: 36)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("刷新官方听歌报告")
                }
            }
        }
        .refreshable {
            if reportMode == .official {
                officialRefreshTick += 1
            } else {
                refresh()
            }
        }
        .onAppear {
            // 内存采样（内存优化 A 组）：进听歌报告页
            // 记一行，同场景 180 秒内合并计数。
            DiagnosticLogStore.shared.recordMemorySample(scene: "听歌报告")
        }
        .task(id: rebuildKey) { rebuild() }
        .task(id: distRebuildKey) { rebuildDistribution() }
        .task(id: backfillKey) { await backfillMissingDayCovers() }
        .onChange(of: kind) { _, newKind in
            if newKind == .year {
                distKind = .year
                distOffset = 0
            }
        }
        .task(id: effectiveSnapshot.coverURL) { await loadCover() }
        .task(id: weekCoverURL) { await loadWeekCover() }
        .photosPicker(isPresented: $showEarphonePicker, selection: $earphoneItem, matching: .images)
        .onChange(of: earphoneItem) { _, item in
            guard let item else { return }
            Task { await importEarphone(item) }
        }
        .sheet(item: $shareImage) { item in
            ReportShareCardSheet(image: item.image)
        }
    }

    private var rebuildKey: String {
        "\(kind.rawValue)-\(offset)-\(stats.events.count)-\(Int(stats.totalSeconds))-\(stats.backfilledDayCovers.count)"
    }

    private var distRebuildKey: String {
        "\(distKind.rawValue)-\(distOffset)-\(stats.events.count)-\(Int(stats.totalSeconds))-\(stats.backfilledDayCovers.count)"
    }

    /// 封面补图任务键（fix209）：分布周期或补图天数
    /// 变化时重跑；补图无新增时键不变、不重复拉取。
    private var backfillKey: String {
        "\(distKind.rawValue)-\(distOffset)-\(stats.backfilledDayCovers.count)"
    }

    /// 分布卡独立快照首帧兜底（与 effectiveSnapshot 同口径）。
    private var effectiveDistSnapshot: ReportPeriodSnapshot {
        distSnapshot ?? ReportPeriodSnapshot.make(stats: stats, kind: distKind, offset: distOffset, now: Date())
    }

    /// 首帧 task 未跑时同步兜底，避免空白一帧。
    private var effectiveSnapshot: ReportPeriodSnapshot {
        snapshot ?? ReportPeriodSnapshot.make(stats: stats, kind: kind, offset: offset, now: Date())
    }

    private var effectiveToday: ReportTodaySnapshot {
        today ?? ReportTodaySnapshot.make(stats: stats, now: Date())
    }

    private func rebuild() {
        let now = Date()
        snapshot = ReportPeriodSnapshot.make(stats: stats, kind: kind, offset: offset, now: now)
        today = ReportTodaySnapshot.make(stats: stats, now: now)
        // 整页背景恒取本周最常听（不随顶部胶囊周期
        // 切换），刷新时随 rebuild 同步更新。
        weekCoverURL = ReportPeriodSnapshot.make(stats: stats, kind: .week, offset: 0, now: now).coverURL
        updatedAt = now
    }

    private func rebuildDistribution() {
        distSnapshot = ReportPeriodSnapshot.make(stats: stats, kind: distKind, offset: distOffset, now: Date())
        resetDistSelections()
        barsShown = false
        withAnimation(Theme.Animation.gated(Theme.Animation.emphasis, reduceMotion: reduceMotion)) {
            barsShown = true
        }
    }

    /// 月历封面补图（fix209）：逐曲事件日志 2026-12-19
    /// 才引入，此前天数只有 daily 秒数、无事件，月历
    /// 格取不到封面。补图只针对当前分布周期内「有
    /// 时长、无事件封面、无补图」的天数：从已登录
    /// 平台插件的最近播放（带 playedAt）按天回填
    /// 当天播得最多的歌的封面并落盘，下次进页直接
    /// 读补图表。插件 playedAt 缺失时宿主以当前时刻
    /// 倒序合成（只落今天），不会编造历史天封面。
    private func backfillMissingDayCovers() async {
        let cal = Calendar.current
        let now = Date()
        let bounds = distKind.bounds(offset: distOffset, now: now)
        let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: now)) ?? now
        let limit = min(bounds.end, tomorrow)
        var missing: [Date] = []
        var day = cal.startOfDay(for: bounds.start)
        while day < limit {
            let next = cal.date(byAdding: .day, value: 1, to: day) ?? day
            if stats.minutes(on: day) > 0, stats.backfilledCover(on: day) == nil {
                let hasEventCover = stats.events(from: day, to: next).contains {
                    !($0.track.album.picUrl ?? "").isEmpty
                }
                if !hasEventCover { missing.append(day) }
            }
            day = next
        }
        guard !missing.isEmpty else { return }

        var plays: [PluginRecentPlay] = []
        for provider in [MusicProvider.netease, MusicProvider.qq] {
            guard let plugin = PluginManager.shared.platform(for: provider),
                  plugin.hasSession else { continue }
            if let fetched = try? await plugin.recentSongs(limit: 300) {
                plays.append(contentsOf: fetched)
            }
        }
        guard !plays.isEmpty else { return }

        var entries: [(day: Date, picUrl: String)] = []
        for missingDay in missing {
            let next = cal.date(byAdding: .day, value: 1, to: missingDay) ?? missingDay
            let dayPlays = plays.filter {
                $0.playedAt >= missingDay && $0.playedAt < next
                    && !($0.track.album.picUrl ?? "").isEmpty
            }
            guard !dayPlays.isEmpty else { continue }
            var counts: [String: Int] = [:]
            for play in dayPlays { counts[play.track.playbackKey, default: 0] += 1 }
            let best = dayPlays.max { lhs, rhs in
                let lc = counts[lhs.track.playbackKey] ?? 0
                let rc = counts[rhs.track.playbackKey] ?? 0
                if lc != rc { return lc < rc }
                return lhs.playedAt < rhs.playedAt
            }
            if let picUrl = best?.track.album.picUrl, !picUrl.isEmpty {
                entries.append((day: missingDay, picUrl: picUrl))
            }
        }
        let added = stats.mergeBackfilledDayCovers(entries)
        DiagnosticLogStore.shared.append(
            level: .info, category: "听歌报告",
            message: "月历封面补图",
            detail: "缺失 \(missing.count) 天，补上 \(added) 天",
            runCategory: .playback)
    }

    private func refresh() {
        rebuild()
        rebuildDistribution()
        Task { await loadCover(force: true) }
    }

    private func resetDistSelections() {
        let snap = effectiveDistSnapshot
        switch distKind {
        case .week:
            selectedBarDate = snap.bars.first(where: { $0.isCurrent })?.date
                ?? snap.bars.last(where: { $0.minutes > 0 })?.date
                ?? snap.bars.first?.date
        case .year:
            selectedBarDate = snap.bars.first(where: { $0.isCurrent })?.date
                ?? snap.bars.max(by: { $0.minutes < $1.minutes })?.date
        case .month:
            selectedMonthDay = snap.monthCells.first(where: { $0.isToday })?.date
                ?? snap.monthCells.last(where: { $0.minutes > 0 })?.date
                ?? snap.monthCells.last(where: { $0.date != nil })?.date
        }
    }

    // MARK: - 顶部标题

    private var header: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.md) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text("听歌报告")
                    .font(AppFont.font(size: 28, weight: .bold))
                Text(headerSubtitle)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: Theme.Spacing.md)
            Button {
                refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 40, height: 40)
                    .compatGlass(interactive: true, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("刷新听歌报告")
        }
    }

    private var headerSubtitle: String {
        let cal = Calendar.current
        let month = cal.component(.month, from: updatedAt)
        let day = cal.component(.day, from: updatedAt)
        let weekday = ReportFormat.weekdayName(updatedAt)
        let hour = cal.component(.hour, from: updatedAt)
        let minute = cal.component(.minute, from: updatedAt)
        return "\(month)月\(day)日 \(weekday) · 更新于 \(String(format: "%02d:%02d", hour, minute))"
    }

    // MARK: - 本机 / 官方切换（fix214）

    private var reportModeCapsule: some View {
        GeometryReader { geo in
            let segmentWidth = geo.size.width / 2
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(switcherThumbColor)
                    .frame(width: segmentWidth - 8, height: 30)
                    .offset(x: reportModeThumbX(segmentWidth: segmentWidth, totalWidth: geo.size.width))
                HStack(spacing: 0) {
                    ForEach(OfficialReportMode.allCases) { item in
                        Button {
                            selectReportMode(item)
                        } label: {
                            Text(item.title)
                                .font(AppFont.font(size: 13, weight: reportMode == item ? .semibold : .medium))
                                .foregroundStyle(reportModeTextColor(item))
                                .frame(width: segmentWidth, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(item.title)听歌报告")
                    }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { value in
                        reportModeDrag = value.translation.width
                    }
                    .onEnded { value in
                        if value.translation.width > 24 {
                            selectReportMode(.official)
                        } else if value.translation.width < -24 {
                            selectReportMode(.local)
                        }
                        withAnimation(Theme.Animation.gated(Theme.Animation.springSnappy, reduceMotion: reduceMotion)) {
                            reportModeDrag = 0
                        }
                    }
            )
        }
        .frame(width: 176, height: 36)
        .compatGlass(in: Capsule())
    }

    private func reportModeThumbX(segmentWidth: CGFloat, totalWidth: CGFloat) -> CGFloat {
        let base = segmentWidth * CGFloat(reportMode.index) + 4
        return min(max(base + reportModeDrag, 4), totalWidth - segmentWidth + 4)
    }

    private func reportModeTextColor(_ item: OfficialReportMode) -> Color {
        guard reportMode == item else { return switcherUnselectedTextColor }
        return colorScheme == .dark ? .black : .white
    }

    private func selectReportMode(_ item: OfficialReportMode) {
        guard item != reportMode else { return }
        withAnimation(Theme.Animation.gated(Theme.Animation.springSnappy, reduceMotion: reduceMotion)) {
            reportModeRaw = item.rawValue
        }
    }

    // MARK: - 今日圆环

    private var ringSection: some View {
        ReportTodayRing(today: effectiveToday,
                        earphoneImage: earphoneStore.image,
                        onPickEarphone: { showEarphonePicker = true },
                        onDeleteEarphone: { earphoneStore.clear() })
            .frame(maxWidth: 340)
            .frame(maxWidth: .infinity)
    }

    @MainActor
    private func importEarphone(_ item: PhotosPickerItem) async {
        defer { earphoneItem = nil }
        do {
            guard let data = try await loadImageData(from: item),
                  earphoneStore.save(data: data) else {
                FeedbackCenter.shared.show("无法读取图片，请重新选择", kind: .failure)
                return
            }
            FeedbackCenter.shared.show("耳机图片已更新", kind: .success)
        } catch {
            FeedbackCenter.shared.show("耳机图片读取失败，请检查照片权限", kind: .failure)
        }
    }

    private func loadImageData(from item: PhotosPickerItem) async throws -> Data? {
        do {
            if let data = try await item.loadTransferable(type: Data.self),
               UIImage(data: data) != nil {
                return data
            }
        } catch {
            // 落到图片表示再试一次（与壁纸导入同口径）。
        }
        return try await item.loadTransferable(type: ReportImageTransfer.self)?.data
    }

    // MARK: - 周/月/年切换

    private var periodSwitcher: some View {
        GeometryReader { geo in
            let segmentWidth = geo.size.width / 3
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(switcherThumbColor)
                    .frame(width: segmentWidth - 8, height: 36)
                    .offset(x: thumbX(segmentWidth: segmentWidth, totalWidth: geo.size.width))
                HStack(spacing: 0) {
                    ForEach(ReportPeriodKind.allCases) { item in
                        Button {
                            selectKind(item)
                        } label: {
                            Text(item.title)
                                .font(AppFont.font(.subheadline, weight: kind == item ? .semibold : .medium))
                                .foregroundStyle(segmentTextColor(item))
                                .frame(width: segmentWidth, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(item.title)报告")
                    }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 10)
                    .onChanged { value in
                        segmentDrag = value.translation.width
                    }
                    .onEnded { value in
                        commitSegmentDrag(translation: value.translation.width,
                                          segmentWidth: segmentWidth)
                        withAnimation(Theme.Animation.gated(Theme.Animation.springSnappy, reduceMotion: reduceMotion)) {
                            segmentDrag = 0
                        }
                    }
            )
        }
        .frame(height: 44)
        .compatGlass(in: Capsule())
    }

    private func thumbX(segmentWidth: CGFloat, totalWidth: CGFloat) -> CGFloat {
        let base = segmentWidth * CGFloat(kind.index) + 4
        let minX: CGFloat = 4
        let maxX = totalWidth - segmentWidth + 4
        return min(max(base + segmentDrag, minX), maxX)
    }

    /// 切换胶囊滑块色（2026-12-19 深色适配：显式
    /// 黑/白纯色，深色下白滑块与深色玻璃轨道拉开
    /// 对比，不用 Color.primary 以免玻璃染色发灰）。
    private var switcherThumbColor: Color {
        colorScheme == .dark ? Color.white : Color.black
    }

    /// 切换胶囊未选文字色：primary 0.72（深浅两
    /// 模式在玻璃轨道上都清晰，.secondary 深色下
    /// 对比不足）。
    private var switcherUnselectedTextColor: Color {
        Color.primary.opacity(0.72)
    }

    private func segmentTextColor(_ item: ReportPeriodKind) -> Color {
        guard kind == item else { return switcherUnselectedTextColor }
        return colorScheme == .dark ? .black : .white
    }

    private func selectKind(_ item: ReportPeriodKind) {
        guard item != kind else { return }
        withAnimation(Theme.Animation.gated(Theme.Animation.springSnappy, reduceMotion: reduceMotion)) {
            kind = item
            offset = 0
        }
    }

    private func commitSegmentDrag(translation: CGFloat, segmentWidth: CGFloat) {
        guard segmentWidth > 0 else { return }
        let rawIndex = CGFloat(kind.index) + translation / segmentWidth
        let nearest = Int(rawIndex.rounded())
        let clamped = min(max(nearest, 0), ReportPeriodKind.allCases.count - 1)
        if let item = ReportPeriodKind.fromIndex(clamped) {
            selectKind(item)
        }
    }

    private var periodBar: some View {
        HStack(spacing: Theme.Spacing.md) {
            Button {
                stepPeriod(-1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("上一\(kind.unit)")
            Spacer(minLength: Theme.Spacing.none)
            VStack(spacing: Theme.Spacing.micro) {
                Text(effectiveSnapshot.periodLabel)
                    .font(AppFont.font(.subheadline, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                if kind == .month {
                    Text("共 \(ReportFormat.duration(minutes: effectiveSnapshot.totalMinutes))")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: Theme.Spacing.none)
            Button {
                stepPeriod(1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(offset >= 0)
            .opacity(offset >= 0 ? 0.25 : 1)
            .accessibilityLabel("下一\(kind.unit)")
        }
    }

    private func stepPeriod(_ delta: Int) {
        let next = offset + delta
        guard next <= 0 else { return }
        withAnimation(Theme.Animation.gated(Theme.Animation.springStandard, reduceMotion: reduceMotion)) {
            offset = next
        }
    }

    // MARK: - 周期卡

    private var periodCard: some View {
        ReportPeriodCardView(snapshot: effectiveSnapshot,
                             coverImage: coverImage,
                             colors: coverColors,
                             showsShareButton: true,
                             isRenderingShare: isRenderingShare,
                             onShare: { Task { await renderShareCard() } })
    }

    /// 整页背景（2026-12-19 用户定版）：本周听得
    /// 最多的那首歌封面取色铺满整页、向下渐隐到
    /// 页面底色；无本周数据（或封面取色失败）回退
    /// 默认底色，不编色。浅色用粉彩化取色、深色用
    /// 压暗取色，页面 primary 文字两模式均可读。
    /// 整页背景渐变停靠点（不透明度、位置）：背景绘制
    /// 与迷你栏墨色判定共用同一份停靠点，底部区域明度
    /// 按迷你栏所在位置的实际混合色计算，不另写一份
    /// 近似数值（2026-12-19 迷你栏报告页适配）。
    private static let pageTintStops: [(opacity: Double, location: Double)] = [
        (opacity: 0.85, location: 0),
        (opacity: 0.35, location: 0.45),
        (opacity: 0, location: 0.85)
    ]

    /// 渐变是否实际绘制（与原 pageBackground 同条件）。
    private var pageTintActive: Bool {
        weekCoverURL != nil && loadedWeekCoverURL == weekCoverURL && weekColors != .fallback
    }

    private var pageBackground: some View {
        ZStack {
            Color(.systemBackground)
            if reportMode == .local, pageTintActive {
                LinearGradient(
                    stops: Self.pageTintStops.map {
                        .init(color: weekTint.opacity($0.opacity),
                              location: CGFloat($0.location))
                    },
                    startPoint: .top, endPoint: .bottom)
            }
        }
        .ignoresSafeArea()
        // 背板抵消位移（fix186）：横向扩边 20pt
        // 后反向抵消整栈微移，背板静止且不露边带；
        // 渐变纵向分布，扩边无视觉差。
        .padding(.horizontal, -20)
        .offset(x: backdropCounterOffsetX)
        .animation(Theme.Animation.gated(Theme.Animation.smooth, reduceMotion: reduceMotion),
                   value: loadedWeekCoverURL)
    }

    /// 本周取色 HSB（浅色粉彩、深色压暗）：weekTint
    /// 绘制与底部明度计算共用同一组分量。
    private var weekTintHSB: (hue: Double, saturation: Double, brightness: Double) {
        if colorScheme == .dark {
            return (hue: weekColors.hue,
                    saturation: min(weekColors.saturation * 0.9, 0.65),
                    brightness: 0.30)
        }
        return (hue: weekColors.hue,
                saturation: min(weekColors.saturation * 0.55, 0.42),
                brightness: 0.94)
    }

    private var weekTint: Color {
        let hsb = weekTintHSB
        return Color(hue: hsb.hue, saturation: hsb.saturation, brightness: hsb.brightness)
    }

    /// 迷你栏所在位置（整页高度约 90% 处）的背景是否
    /// 浅色：渐变在该位置的不透明度（按 pageTintStops
    /// 线性插值）把取色混合到系统底色上，再算混合色
    /// 相对明度。渐变在底部已渐隐到 0，底部实际色由
    /// 系统底色主导——浅色模式恒浅、深色模式恒深，封面
    /// 取色落地前后判定一致，进页首帧即正确墨色、不闪
    /// 错色；停靠点日后调整时判定随同一份停靠点跟随。
    private var reportBackdropIsLight: Bool {
        if reportMode == .official { return colorScheme == .light }
        return reportBackdropBottomLuminance > 0.55
    }

    private var reportBackdropBottomLuminance: Double {
        let sampleLocation = 0.90
        let bottomTintOpacity = pageTintActive
            ? Self.tintOpacity(at: sampleLocation)
            : 0
        let tint = Self.rgbComponents(fromHSB: weekTintHSB)
        let base: (red: Double, green: Double, blue: Double) =
            colorScheme == .dark ? (red: 0, green: 0, blue: 0) : (red: 1, green: 1, blue: 1)
        let red = tint.red * bottomTintOpacity + base.red * (1 - bottomTintOpacity)
        let green = tint.green * bottomTintOpacity + base.green * (1 - bottomTintOpacity)
        let blue = tint.blue * bottomTintOpacity + base.blue * (1 - bottomTintOpacity)
        return 0.2126 * red + 0.7152 * green + 0.0722 * blue
    }

    /// 渐变停靠点在给定位置的不透明度（分段线性插值，
    /// 首停靠点之前取首值、末停靠点之后取末值）。
    private static func tintOpacity(at location: Double) -> Double {
        let stops = pageTintStops
        guard let first = stops.first, let last = stops.last else { return 0 }
        if location <= first.location { return first.opacity }
        if location >= last.location { return last.opacity }
        for index in 1..<stops.count {
            let upper = stops[index]
            let lower = stops[index - 1]
            if location <= upper.location {
                let span = upper.location - lower.location
                guard span > 0 else { return upper.opacity }
                let fraction = (location - lower.location) / span
                return lower.opacity + (upper.opacity - lower.opacity) * fraction
            }
        }
        return last.opacity
    }

    /// HSB 转 RGB 分量（相对明度计算用，sRGB 近似）。
    private static func rgbComponents(
        fromHSB hsb: (hue: Double, saturation: Double, brightness: Double)
    ) -> (red: Double, green: Double, blue: Double) {
        let wrappedHue = hsb.hue.truncatingRemainder(dividingBy: 1)
        let normalizedHue = wrappedHue < 0 ? wrappedHue + 1 : wrappedHue
        let chroma = hsb.brightness * hsb.saturation
        let sector = normalizedHue * 6
        let x = chroma * (1 - abs(sector.truncatingRemainder(dividingBy: 2) - 1))
        let match = hsb.brightness - chroma
        var components: (red: Double, green: Double, blue: Double) = (red: chroma, green: 0, blue: x)
        switch Int(sector) % 6 {
        case 0:
            components = (red: chroma, green: x, blue: 0)
        case 1:
            components = (red: x, green: chroma, blue: 0)
        case 2:
            components = (red: 0, green: chroma, blue: x)
        case 3:
            components = (red: 0, green: x, blue: chroma)
        case 4:
            components = (red: x, green: 0, blue: chroma)
        default:
            components = (red: chroma, green: 0, blue: x)
        }
        return (red: components.red + match,
                green: components.green + match,
                blue: components.blue + match)
    }

    @MainActor
    private func loadWeekCover() async {
        guard let url = weekCoverURL else {
            weekColors = .fallback
            loadedWeekCoverURL = nil
            return
        }
        if loadedWeekCoverURL == url { return }
        let image = await ImageCache.shared.image(for: url, maxPixelSize: 512)
        guard weekCoverURL == url else { return }
        loadedWeekCoverURL = url
        if let image {
            weekColors = ArtworkPalette.extract(from: image, cacheKey: url.absoluteString)
        } else {
            weekColors = .fallback
        }
    }

    @MainActor
    private func loadCover(force: Bool = false) async {
        guard let url = effectiveSnapshot.coverURL else {
            coverImage = nil
            loadedCoverURL = nil
            coverColors = .fallback
            return
        }
        if !force, loadedCoverURL == url, coverImage != nil {
            return
        }
        let image = await ImageCache.shared.image(for: url, maxPixelSize: 512)
        guard effectiveSnapshot.coverURL == url else { return }
        coverImage = image
        loadedCoverURL = url
        if let image {
            coverColors = ArtworkPalette.extract(from: image, cacheKey: url.absoluteString)
        } else {
            coverColors = .fallback
        }
    }

    @MainActor
    private func renderShareCard() async {
        guard !isRenderingShare else { return }
        isRenderingShare = true
        defer { isRenderingShare = false }
        await loadCover(force: true)
        let card = ReportShareCardView(snapshot: effectiveSnapshot,
                                       coverImage: coverImage,
                                       colors: coverColors)
        let renderer = ImageRenderer(content: card)
        renderer.scale = 3
        if let image = renderer.uiImage {
            shareImage = ReportShareCardImage(image: image)
        } else {
            FeedbackCenter.shared.show("分享卡片生成失败，请稍后重试", kind: .failure)
        }
    }

    // MARK: - 听歌分布

    @ViewBuilder
    private var distributionSection: some View {
        sectionTitle("听歌分布")
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            distributionHeader
            if distKind == .month {
                distributionMonthBar
            }
            if !effectiveDistSnapshot.hasData {
                Text("这段时间还没有听歌记录，听几首歌后这里会出现你的听歌分布")
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                switch distKind {
                case .week:
                    ReportBarChart(bars: effectiveDistSnapshot.bars,
                                   averageMinutes: effectiveDistSnapshot.averageBarMinutes,
                                   selectedDate: $selectedBarDate,
                                   barsShown: barsShown)
                case .year:
                    ReportBarChart(bars: effectiveDistSnapshot.bars,
                                   averageMinutes: effectiveDistSnapshot.averageBarMinutes,
                                   selectedDate: $selectedBarDate,
                                   barsShown: barsShown)
                    if let selected = selectedBar {
                        HStack {
                            Text(selected.label)
                                .font(AppFont.font(.subheadline, weight: .semibold))
                            Spacer(minLength: Theme.Spacing.md)
                            Text("共 \(ReportFormat.duration(minutes: Int(selected.minutes.rounded())))")
                                .font(AppFont.font(.subheadline, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                        }
                    }
                case .month:
                    ReportMonthCalendar(cells: effectiveDistSnapshot.monthCells,
                                        selectedDay: $selectedMonthDay)
                    if let cell = selectedMonthCell, let date = cell.date {
                        HStack {
                            Text(ReportFormat.monthDayWeekday(date))
                                .font(AppFont.font(.subheadline, weight: .semibold))
                            Spacer(minLength: Theme.Spacing.md)
                            Text(ReportFormat.duration(minutes: Int(cell.minutes.rounded())))
                                .font(AppFont.font(.subheadline, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                        }
                    }
                }
            }
        }
        .padding(Theme.Spacing.page)
        .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }

    /// 分布卡内头部（图 3/4 形态）：左标题随卡内
    /// 视图变，日均/月均标注居中靠右，右上角周/月
    /// 切换胶囊为独立切换（2026-12-19 10:03 定版：
    /// 只控制分布卡自身，不与顶部胶囊同步；顶部切
    /// 到年时分布跟随进年视图，胶囊显月/年可切回）。
    private var distributionHeader: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.md) {
            Text(distributionTitle)
                .font(AppFont.font(size: 17, weight: .semibold))
                .lineLimit(1)
            Spacer(minLength: Theme.Spacing.sm)
            if distKind != .month && effectiveDistSnapshot.hasData {
                Text(distributionAverageText)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            distributionKindSwitcher
        }
    }

    private var distributionTitle: String {
        switch distKind {
        case .week: return "近 7 天 · 每天"
        case .month: return "每月 · 每天"
        case .year: return "每年 · 每月"
        }
    }

    private var distributionAverageText: String {
        let label = distKind == .year ? "月均" : "日均"
        let minutes = Int(effectiveDistSnapshot.averageBarMinutes.rounded())
        return "- - - \(label) \(ReportFormat.duration(minutes: minutes))"
    }

    /// 卡内切换段：周/月两段（图 3/4）；年视图
    /// （顶部切年跟随进入）显月/年两段，点月切回
    /// 独立月视图，之后胶囊恢复周/月两段。
    private var distributionSegments: [ReportPeriodKind] {
        distKind == .year ? [.month, .year] : [.week, .month]
    }

    private var distributionThumbX: CGFloat {
        let index = distributionSegments.firstIndex(of: distKind) ?? 0
        return CGFloat(index) * 44 + 4
    }

    private func distributionSegmentTextColor(_ item: ReportPeriodKind) -> Color {
        guard distKind == item else { return switcherUnselectedTextColor }
        return colorScheme == .dark ? .black : .white
    }

    private func selectDistributionKind(_ item: ReportPeriodKind) {
        guard item != distKind else { return }
        withAnimation(Theme.Animation.gated(Theme.Animation.springSnappy, reduceMotion: reduceMotion)) {
            distKind = item
            distOffset = 0
        }
    }

    private func stepDistMonth(_ delta: Int) {
        let next = distOffset + delta
        guard next <= 0 else { return }
        withAnimation(Theme.Animation.gated(Theme.Animation.springStandard, reduceMotion: reduceMotion)) {
            distOffset = next
        }
    }

    /// 月视图卡内月份条（图 4）：左右箭头切月，
    /// 只动分布卡的 distOffset，不影响顶部周期。
    private var distributionMonthBar: some View {
        HStack(spacing: Theme.Spacing.md) {
            Button {
                stepDistMonth(-1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("上一月")
            Spacer(minLength: Theme.Spacing.none)
            VStack(spacing: Theme.Spacing.micro) {
                Text(effectiveDistSnapshot.periodLabel)
                    .font(AppFont.font(.subheadline, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text("共 \(ReportFormat.duration(minutes: effectiveDistSnapshot.totalMinutes))")
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: Theme.Spacing.none)
            Button {
                stepDistMonth(1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(distOffset >= 0)
            .opacity(distOffset >= 0 ? 0.25 : 1)
            .accessibilityLabel("下一月")
        }
    }

    private var distributionKindSwitcher: some View {
        ZStack(alignment: .leading) {
            Capsule()
                .fill(switcherThumbColor)
                .frame(width: 36, height: 28)
                .offset(x: distributionThumbX)
            HStack(spacing: 0) {
                ForEach(distributionSegments) { item in
                    Button {
                        selectDistributionKind(item)
                    } label: {
                        Text(item.title)
                            .font(AppFont.font(.subheadline, weight: distKind == item ? .semibold : .medium))
                            .foregroundStyle(distributionSegmentTextColor(item))
                            .frame(width: 44, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(item.title)分布")
                }
            }
        }
        .frame(width: CGFloat(distributionSegments.count) * 44, height: 36)
        .compatGlass(in: Capsule())
    }

    private var selectedBar: ReportBar? {
        guard let selectedBarDate else { return nil }
        return effectiveDistSnapshot.bars.first { $0.date == selectedBarDate }
    }

    private var selectedMonthCell: ReportMonthCell? {
        guard let selectedMonthDay else { return nil }
        return effectiveDistSnapshot.monthCells.first { $0.date == selectedMonthDay }
    }

    // MARK: - 最常听的歌曲/歌手

    @ViewBuilder
    private var topSongsSection: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.md) {
            Text(topMode.sectionTitle)
                .font(AppFont.font(.headline, weight: .semibold))
            Spacer(minLength: Theme.Spacing.md)
            topModeSwitcher
        }
        switch topMode {
        case .songs:
            if effectiveSnapshot.topTracks.isEmpty {
                emptyCard("逐曲统计从 build-152 后开始积累，听几首歌后这里会出现你的最常听歌曲")
            } else {
                // 单张液态玻璃卡包全部行（2026-12-19 用户
                // 定版）：行本身无材质直接呈现，行间分割线
                // （末行下不加），行首序号 1–5。
                VStack(spacing: 0) {
                    ForEach(Array(effectiveSnapshot.topTracks.enumerated()), id: \.element.id) { index, stat in
                        if index > 0 {
                            topRowDivider
                        }
                        Button {
                            player.play(tracks: effectiveSnapshot.topTracks.map(\.track),
                                        source: .none, startAtIndex: index)
                        } label: {
                            topSongRow(stat, rank: index + 1)
                                .padding(.horizontal, Theme.Spacing.page)
                                .padding(.vertical, Theme.Spacing.lg)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("播放\(stat.track.name)，听了 \(stat.count) 次")
                    }
                }
                .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            }
        case .artists:
            if effectiveSnapshot.topArtists.isEmpty {
                emptyCard("逐曲统计从 build-152 后开始积累，听几首歌后这里会出现你的最常听歌手")
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(effectiveSnapshot.topArtists.enumerated()), id: \.element.id) { index, stat in
                        if index > 0 {
                            topRowDivider
                        }
                        NavigationLink(value: stat.destination) {
                            topArtistRow(stat, rank: index + 1)
                                .padding(.horizontal, Theme.Spacing.page)
                                .padding(.vertical, Theme.Spacing.lg)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("查看歌手\(stat.name)，听了 \(stat.count) 次")
                    }
                }
                .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            }
        }
    }

    private var topModeSwitcher: some View {
        GeometryReader { geo in
            let segmentWidth = geo.size.width / 2
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(switcherThumbColor)
                    .frame(width: segmentWidth - 6, height: 26)
                    .offset(x: topModeThumbX(segmentWidth: segmentWidth, totalWidth: geo.size.width))
                HStack(spacing: 0) {
                    ForEach(ReportTopMode.allCases) { item in
                        Button {
                            selectTopMode(item)
                        } label: {
                            Text(item.title)
                                .font(AppFont.font(.caption, weight: topMode == item ? .semibold : .medium))
                                .foregroundStyle(topModeTextColor(item))
                                .frame(width: segmentWidth, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("最常听的\(item.title)")
                    }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { value in
                        topModeDrag = value.translation.width
                    }
                    .onEnded { value in
                        commitTopModeDrag(translation: value.translation.width,
                                          segmentWidth: segmentWidth)
                        withAnimation(Theme.Animation.gated(Theme.Animation.springSnappy, reduceMotion: reduceMotion)) {
                            topModeDrag = 0
                        }
                    }
            )
        }
        .frame(width: 132, height: 32)
        .compatGlass(in: Capsule())
    }

    private func topModeThumbX(segmentWidth: CGFloat, totalWidth: CGFloat) -> CGFloat {
        let base = segmentWidth * CGFloat(topMode.index) + 3
        let minX: CGFloat = 3
        let maxX = totalWidth - segmentWidth + 3
        return min(max(base + topModeDrag, minX), maxX)
    }

    private func topModeTextColor(_ item: ReportTopMode) -> Color {
        guard topMode == item else { return switcherUnselectedTextColor }
        return colorScheme == .dark ? .black : .white
    }

    private func selectTopMode(_ item: ReportTopMode) {
        guard item != topMode else { return }
        withAnimation(Theme.Animation.gated(Theme.Animation.springSnappy, reduceMotion: reduceMotion)) {
            topMode = item
        }
    }

    private func commitTopModeDrag(translation: CGFloat, segmentWidth: CGFloat) {
        guard segmentWidth > 0 else { return }
        let rawIndex = CGFloat(topMode.index) + translation / segmentWidth
        let nearest = Int(rawIndex.rounded())
        let clamped = min(max(nearest, 0), ReportTopMode.allCases.count - 1)
        if let item = ReportTopMode.fromIndex(clamped) {
            selectTopMode(item)
        }
    }

    /// 行首序号（OPPO Sans 4.0 Bold 15pt、定宽 36，
    /// 与详情页单曲行序号同口径）。
    private func topRankNumeral(_ rank: Int) -> some View {
        Text(String(rank))
            .font(RankNumeralFont.font(size: 15))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .minimumScaleFactor(0.65)
            .frame(width: 36)
    }

    /// 最常听行间分割线：左缩进对齐文字起始
    /// （卡内边距 + 序号列 36 + 间距 + 图 44 + 间距）。
    private var topRowDivider: some View {
        Divider()
            .padding(.leading, Theme.Spacing.page + 36 + Theme.Spacing.lg + 44 + Theme.Spacing.lg)
    }

    private func topArtistRow(_ stat: ReportArtistStat, rank: Int) -> some View {
        HStack(spacing: Theme.Spacing.lg) {
            topRankNumeral(rank)
            CachedAsyncImage(url: stat.avatarURL?.absoluteString.resizedImageURL(200) ?? stat.avatarURL,
                             animated: false) {
                Circle()
                    .fill(Theme.accent.opacity(0.16))
            }
            .frame(width: 44, height: 44)
            .clipShape(Circle())
            Text(stat.name)
                .font(AppFont.font(.subheadline, weight: .semibold))
                .lineLimit(1)
            Spacer(minLength: Theme.Spacing.md)
            Text("听了 \(stat.count) 次")
                .font(AppFont.font(.caption, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }

    private func topSongRow(_ stat: ReportTrackStat, rank: Int) -> some View {
        HStack(spacing: Theme.Spacing.lg) {
            topRankNumeral(rank)
            CachedAsyncImage(url: stat.track.album.picUrl?.resizedImageURL(200)
                             ?? stat.track.album.picUrl.flatMap { URL(string: $0) },
                             animated: false) {
                RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous)
                    .fill(Theme.accent.opacity(0.16))
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                Text(stat.track.name)
                    .font(AppFont.font(.subheadline, weight: .semibold))
                    .lineLimit(1)
                Text(stat.track.artistNames)
                    .font(AppFont.font(.caption2))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Theme.Spacing.md)
            Text("听了 \(stat.count) 次")
                .font(AppFont.font(.caption, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 平台分布

    @ViewBuilder
    private var platformSection: some View {
        sectionTitle("平台分布")
        if effectiveSnapshot.platformShares.isEmpty {
            emptyCard("逐曲统计从 build-152 后开始积累，听几首歌后这里会出现平台分布")
        } else {
            VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                ReportPlatformBar(shares: effectiveSnapshot.platformShares)
                VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                    ForEach(effectiveSnapshot.platformShares) { share in
                        HStack(spacing: Theme.Spacing.md) {
                            Circle()
                                .fill(share.bucket.color)
                                .frame(width: 9, height: 9)
                            Text(share.bucket.label)
                                .font(AppFont.font(.subheadline))
                            Spacer(minLength: Theme.Spacing.md)
                            Text("\(share.percent)%")
                                .font(AppFont.font(.subheadline, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(Theme.Spacing.page)
            .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
    }

    // MARK: - 通用

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(AppFont.font(.headline, weight: .semibold))
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func emptyCard(_ text: String) -> some View {
        Text(text)
            .font(AppFont.font(.footnote))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Spacing.page)
            .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}

// MARK: - 周期与数据模型

/// 报告周期：周（周日起）/ 月（自然月）/ 年（自然年），
/// offset 0 为当前周期、负数为过去周期。
private enum ReportPeriodKind: String, CaseIterable, Identifiable {
    case week
    case month
    case year

    var id: String { rawValue }

    var title: String {
        switch self {
        case .week: return "周"
        case .month: return "月"
        case .year: return "年"
        }
    }

    var unit: String { title }

    var index: Int {
        switch self {
        case .week: return 0
        case .month: return 1
        case .year: return 2
        }
    }

    static func fromIndex(_ index: Int) -> ReportPeriodKind? {
        allCases.first { $0.index == index }
    }

    /// 周期区间 [start, end)。
    func bounds(offset: Int, now: Date) -> (start: Date, end: Date) {
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        switch self {
        case .week:
            let weekday = cal.component(.weekday, from: today)
            let sunday = cal.date(byAdding: .day, value: -(weekday - 1) + offset * 7, to: today) ?? today
            return (sunday, cal.date(byAdding: .day, value: 7, to: sunday) ?? today)
        case .month:
            let comps = cal.dateComponents([.year, .month], from: today)
            let first = cal.date(from: DateComponents(year: comps.year, month: comps.month, day: 1)) ?? today
            let start = cal.date(byAdding: .month, value: offset, to: first) ?? first
            return (start, cal.date(byAdding: .month, value: 1, to: start) ?? today)
        case .year:
            let year = cal.component(.year, from: today)
            let jan1 = cal.date(from: DateComponents(year: year, month: 1, day: 1)) ?? today
            let start = cal.date(byAdding: .year, value: offset, to: jan1) ?? jan1
            return (start, cal.date(byAdding: .year, value: 1, to: start) ?? today)
        }
    }

    func periodLabel(offset: Int, bounds: (start: Date, end: Date)) -> String {
        let cal = Calendar.current
        switch self {
        case .week:
            let lastDay = cal.date(byAdding: .day, value: 6, to: bounds.start) ?? bounds.start
            return "\(ReportFormat.monthDotDay(bounds.start)) - \(ReportFormat.monthDotDay(lastDay))"
        case .month:
            return "\(cal.component(.year, from: bounds.start))年\(cal.component(.month, from: bounds.start))月"
        case .year:
            return "\(cal.component(.year, from: bounds.start))年"
        }
    }

    func cardTitle(offset: Int, bounds: (start: Date, end: Date)) -> String {
        switch self {
        case .week:
            if offset == 0 { return "本周" }
            if offset == -1 { return "上周" }
            return periodLabel(offset: offset, bounds: bounds)
        case .month:
            if offset == 0 { return "本月" }
            if offset == -1 { return "上月" }
            return periodLabel(offset: offset, bounds: bounds)
        case .year:
            if offset == 0 { return "本年" }
            if offset == -1 { return "去年" }
            return periodLabel(offset: offset, bounds: bounds)
        }
    }
}

private struct ReportBar: Identifiable {
    var id: Date { date }
    var date: Date
    var label: String
    var minutes: Double
    var isCurrent: Bool
}

private struct ReportMonthCell: Identifiable {
    var id: Int
    /// nil 为月初补位空格。
    var date: Date?
    var day: Int
    var minutes: Double
    var coverURL: URL?
    var isFuture: Bool
    var isToday: Bool
}

private struct ReportTrackStat: Identifiable {
    var id: String { track.playbackKey }
    var track: Track
    var count: Int
    var seconds: Double
}

/// 最常听板块的歌曲/歌手两态（2026-12-19 修订）：
/// 标题随态变化，右侧玻璃胶囊横滑/点按切换。
private enum ReportTopMode: String, CaseIterable, Identifiable {
    case songs
    case artists

    var id: String { rawValue }

    var title: String {
        switch self {
        case .songs: return "歌曲"
        case .artists: return "歌手"
        }
    }

    var sectionTitle: String {
        switch self {
        case .songs: return "最常听的歌曲"
        case .artists: return "最常听的歌手"
        }
    }

    var index: Int {
        switch self {
        case .songs: return 0
        case .artists: return 1
        }
    }

    static func fromIndex(_ index: Int) -> ReportTopMode? {
        allCases.first { $0.index == index }
    }
}

private struct ReportArtistStat: Identifiable {
    var id: String
    var name: String
    var count: Int
    var seconds: Double
    /// 头像取该歌手本周期最常听歌曲的封面（事件日志
    /// 不带歌手头像，封面为本机可得的最近似图）。
    var avatarURL: URL?
    var platformKey: String
    var numericID: Int
    var providerID: String?

    var destination: Destination {
        if ReportPlatformBucket.bucket(for: platformKey) == .netease, numericID > 0 {
            return .artist(numericID, seedName: name, seedAvatarURL: avatarURL)
        }
        return .lxArtist(source: LXCatalogPlatform(rawValue: platformKey) ?? .tx,
                         name: name,
                         avatarURL: avatarURL?.absoluteString,
                         artistID: providerID)
    }
}

private enum ReportPlatformBucket: String, CaseIterable {
    case netease
    case qq
    case lx

    var label: String {
        switch self {
        case .netease: return "网易云"
        case .qq: return "QQ 音乐"
        case .lx: return "LX"
        }
    }

    var color: Color {
        switch self {
        case .netease: return Color(red: 0.94, green: 0.16, blue: 0.12)
        case .qq: return Color(red: 0.13, green: 0.78, blue: 0.45)
        case .lx: return Color(red: 0.55, green: 0.40, blue: 0.95)
        }
    }

    static func bucket(for platformKey: String) -> ReportPlatformBucket {
        switch platformKey {
        case "wy", "163", "netease", "neteasecloudmusic", "netease-cloud-music", "cloudmusic":
            return .netease
        case "tx", "qq", "qqmusic", "qq-music":
            return .qq
        default:
            return .lx
        }
    }
}

private struct ReportPlatformShare: Identifiable {
    var id: String { bucket.rawValue }
    var bucket: ReportPlatformBucket
    var seconds: Double
    var percent: Int
}

/// 周期快照：全部板块一次算好，body 只读。
/// 口径：总时长与分布柱/日历按 daily 每日结算秒数；
/// 播放次数/歌曲/歌手/平台占比/最常听按逐曲事件日志
/// （事件自 build-152 起积累，早于事件的 daily 时长
/// 不产生逐曲归属）。
private struct ReportPeriodSnapshot {
    var kind: ReportPeriodKind
    var offset: Int
    var periodLabel: String
    var cardTitle: String
    var totalSeconds: Double
    var playCount: Int
    var songCount: Int
    var artistCount: Int
    var daysListened: Int
    var longestStreak: Int
    var averagePerListenedDay: Int
    var averageBarMinutes: Double
    var bars: [ReportBar]
    var monthCells: [ReportMonthCell]
    var topTracks: [ReportTrackStat]
    var topArtists: [ReportArtistStat]
    var platformShares: [ReportPlatformShare]
    var persona: String?
    var coverURL: URL?

    var totalMinutes: Int { Int((totalSeconds / 60).rounded()) }
    var hasData: Bool { totalSeconds > 0 || playCount > 0 }

    @MainActor
    static func make(stats: ListeningStatsStore, kind: ReportPeriodKind, offset: Int, now: Date) -> ReportPeriodSnapshot {
        let cal = Calendar.current
        let bounds = kind.bounds(offset: offset, now: now)
        let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: now)) ?? now
        let elapsedEnd = min(bounds.end, tomorrow)
        let totalSeconds = stats.seconds(from: bounds.start, to: bounds.end)
        let events = stats.events(from: bounds.start, to: bounds.end)

        // 天数口径：已流逝天数（当前周期截到今天）。
        let elapsedDays = max(1, cal.dateComponents([.day], from: bounds.start, to: elapsedEnd).day ?? 1)
        var daysListened = 0
        var longestStreak = 0
        var streakRun = 0
        var cursor = bounds.start
        while cursor < elapsedEnd {
            let minutes = stats.minutes(on: cursor)
            if minutes > 0 { daysListened += 1 }
            if minutes >= 1 {
                streakRun += 1
                longestStreak = max(longestStreak, streakRun)
            } else {
                streakRun = 0
            }
            guard let next = cal.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
        }

        // 分布柱：周按天（周日起 7 天），年按月（12 个月）。
        var bars: [ReportBar] = []
        switch kind {
        case .week:
            let symbols = ["日", "一", "二", "三", "四", "五", "六"]
            for dayOffset in 0..<7 {
                guard let day = cal.date(byAdding: .day, value: dayOffset, to: bounds.start) else { continue }
                let weekday = cal.component(.weekday, from: day) - 1
                bars.append(ReportBar(date: day, label: symbols[weekday],
                                      minutes: stats.minutes(on: day),
                                      isCurrent: cal.isDateInToday(day)))
            }
        case .year:
            let year = cal.component(.year, from: bounds.start)
            for month in 1...12 {
                guard let monthStart = cal.date(from: DateComponents(year: year, month: month, day: 1)) else { continue }
                let monthEnd = cal.date(byAdding: .month, value: 1, to: monthStart) ?? monthStart
                let minutes = stats.seconds(from: monthStart, to: monthEnd) / 60
                bars.append(ReportBar(date: monthStart, label: "\(month)月",
                                      minutes: minutes,
                                      isCurrent: offset == 0 && month == cal.component(.month, from: now)))
            }
        case .month:
            break
        }
        let averageBarMinutes: Double
        switch kind {
        case .week:
            averageBarMinutes = totalSeconds / 60 / Double(elapsedDays)
        case .year:
            let elapsedMonths = offset == 0 ? cal.component(.month, from: now) : 12
            averageBarMinutes = totalSeconds / 60 / Double(max(1, elapsedMonths))
        case .month:
            averageBarMinutes = 0
        }

        // 月历格：周一始，封面取当天听得最多的歌。
        var monthCells: [ReportMonthCell] = []
        if kind == .month {
            monthCells = makeMonthCells(stats: stats, bounds: bounds, now: now)
        }

        // 逐曲聚合：歌曲 / 歌手 / 平台 / 时段。
        var trackGroups: [String: ReportTrackStat] = [:]
        var artistKeys = Set<String>()
        var artistGroups: [String: ReportArtistStat] = [:]
        var artistCoverCounts: [String: [String: Int]] = [:]
        var bucketSeconds: [ReportPlatformBucket: Double] = [:]
        var bucketEvents: [ReportPlatformBucket: Int] = [:]
        var hourBuckets = Array(repeating: 0.0, count: 24)
        for event in events {
            let key = event.track.playbackKey
            if var stat = trackGroups[key] {
                stat.count += 1
                stat.seconds += event.seconds
                stat.track = event.track
                trackGroups[key] = stat
            } else {
                trackGroups[key] = ReportTrackStat(track: event.track, count: 1, seconds: event.seconds)
            }
            for artist in event.track.artists {
                let artistKey = artist.providerID.map { "\(event.platformKey):\($0)" }
                    ?? (artist.id > 0 ? "\(event.platformKey):\(artist.id)" : "\(event.platformKey):name:\(artist.name)")
                artistKeys.insert(artistKey)
                if var stat = artistGroups[artistKey] {
                    stat.count += 1
                    stat.seconds += event.seconds
                    artistGroups[artistKey] = stat
                } else {
                    artistGroups[artistKey] = ReportArtistStat(
                        id: artistKey,
                        name: artist.name,
                        count: 1,
                        seconds: event.seconds,
                        avatarURL: nil,
                        platformKey: event.platformKey,
                        numericID: artist.id,
                        providerID: artist.providerID)
                }
                if let cover = event.track.album.picUrl {
                    artistCoverCounts[artistKey, default: [:]][cover, default: 0] += 1
                }
            }
            bucketSeconds[ReportPlatformBucket.bucket(for: event.platformKey), default: 0] += event.seconds
            bucketEvents[ReportPlatformBucket.bucket(for: event.platformKey), default: 0] += 1
            let hour = cal.component(.hour, from: event.startedAt)
            if hourBuckets.indices.contains(hour) {
                hourBuckets[hour] += event.seconds
            }
        }
        let topTracks = trackGroups.values
            .sorted { ($0.count, $0.seconds) > ($1.count, $1.seconds) }
        var topArtists = artistGroups.values
            .sorted { ($0.count, $0.seconds) > ($1.count, $1.seconds) }
        for index in topArtists.indices {
            let covers = artistCoverCounts[topArtists[index].id] ?? [:]
            if let bestCover = covers.max(by: { $0.value < $1.value })?.key {
                topArtists[index].avatarURL = URL(string: bestCover)
            }
        }
        let platformShares = makePlatformShares(
            bucketSeconds: bucketSeconds, bucketEvents: bucketEvents)

        // 人格徽章：3 小时滑动窗峰值时段，事件不足不显示。
        var persona: String?
        let hourTotal = hourBuckets.reduce(0, +)
        if events.count >= 10, hourTotal > 0 {
            var peakShare = 0.0
            var peakStartHour = 0
            for start in 0..<24 {
                let window = hourBuckets[start]
                    + hourBuckets[(start + 1) % 24]
                    + hourBuckets[(start + 2) % 24]
                if window / hourTotal > peakShare {
                    peakShare = window / hourTotal
                    peakStartHour = start
                }
            }
            persona = personaLabel(peakStartHour: peakStartHour)
        }

        let averagePerListenedDay = daysListened > 0
            ? Int((totalSeconds / 60 / Double(daysListened)).rounded())
            : 0

        return ReportPeriodSnapshot(
            kind: kind,
            offset: offset,
            periodLabel: kind.periodLabel(offset: offset, bounds: bounds),
            cardTitle: kind.cardTitle(offset: offset, bounds: bounds),
            totalSeconds: totalSeconds,
            playCount: events.count,
            songCount: trackGroups.count,
            artistCount: artistKeys.count,
            daysListened: daysListened,
            longestStreak: longestStreak,
            averagePerListenedDay: averagePerListenedDay,
            averageBarMinutes: averageBarMinutes,
            bars: bars,
            monthCells: monthCells,
            topTracks: Array(topTracks.prefix(5)),
            topArtists: Array(topArtists.prefix(5)),
            platformShares: platformShares,
            persona: persona,
            coverURL: topTracks.first { Self.nonEmptyPicUrl($0.track) != nil }
                .flatMap { Self.nonEmptyPicUrl($0.track) }
                .flatMap { URL(string: $0) }
        )
    }

    /// 非空封面 URL 串（fix209）：空串与 nil 同等
    /// 视为无封面，走回退链。
    private static func nonEmptyPicUrl(_ track: Track) -> String? {
        track.album.picUrl.flatMap { $0.isEmpty ? nil : $0 }
    }

    @MainActor
    private static func makeMonthCells(stats: ListeningStatsStore,
                                       bounds: (start: Date, end: Date),
                                       now: Date) -> [ReportMonthCell] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        let dayCount = cal.range(of: .day, in: .month, for: bounds.start)?.count ?? 30
        let firstWeekday = cal.component(.weekday, from: bounds.start)
        let leadingBlanks = (firstWeekday - 2 + 7) % 7
        var cells: [ReportMonthCell] = []
        for blank in 0..<leadingBlanks {
            cells.append(ReportMonthCell(id: blank, date: nil, day: 0,
                                         minutes: 0, coverURL: nil,
                                         isFuture: false, isToday: false))
        }
        for day in 1...dayCount {
            guard let date = cal.date(byAdding: .day, value: day - 1, to: bounds.start) else { continue }
            let dayEnd = cal.date(byAdding: .day, value: 1, to: date) ?? date
            var groups: [String: ReportTrackStat] = [:]
            for event in stats.events(from: date, to: dayEnd) {
                let key = event.track.playbackKey
                if var stat = groups[key] {
                    stat.count += 1
                    stat.seconds += event.seconds
                    stat.track = event.track
                    groups[key] = stat
                } else {
                    groups[key] = ReportTrackStat(track: event.track, count: 1, seconds: event.seconds)
                }
            }
            let top = groups.values.max { ($0.count, $0.seconds) < ($1.count, $1.seconds) }
            // 封面回退链（fix209）：当天最常听 → 当天
            // 有封面的最常听 → 按天补图表（事件日志
            // 引入前的天数靠补图，见 backfillMissingDayCovers）。
            let eventCover = top.flatMap { Self.nonEmptyPicUrl($0.track) }
                ?? groups.values
                    .filter { Self.nonEmptyPicUrl($0.track) != nil }
                    .max { ($0.count, $0.seconds) < ($1.count, $1.seconds) }
                    .flatMap { Self.nonEmptyPicUrl($0.track) }
            cells.append(ReportMonthCell(
                id: leadingBlanks + day,
                date: date,
                day: day,
                minutes: stats.minutes(on: date),
                coverURL: eventCover.flatMap { URL(string: $0) }
                    ?? stats.backfilledCover(on: date),
                isFuture: date > today,
                isToday: cal.isDateInToday(date)
            ))
        }
        return cells
    }

    private static func makePlatformShares(
        bucketSeconds: [ReportPlatformBucket: Double],
        bucketEvents: [ReportPlatformBucket: Int]
    ) -> [ReportPlatformShare] {
        // 有事件的平台恒入列（fix170）：刚起播秒数未
        // 结算的平台也显示（占比按秒数计，可为 0%），
        // 不让已落账的播放因秒数未落而整行消失。
        let entries = ReportPlatformBucket.allCases
            .map { (bucket: $0, seconds: bucketSeconds[$0] ?? 0) }
            .filter { $0.seconds > 0 || (bucketEvents[$0.bucket] ?? 0) > 0 }
        let total = entries.reduce(0) { $0 + $1.seconds }
        guard total > 0 else {
            return entries.map {
                ReportPlatformShare(bucket: $0.bucket, seconds: $0.seconds, percent: 0)
            }
        }
        // 最大余数法分配整数百分比，保证合计 100。
        var percents: [ReportPlatformBucket: Int] = [:]
        var remainders: [(bucket: ReportPlatformBucket, remainder: Double)] = []
        var assigned = 0
        for entry in entries {
            let exact = entry.seconds / total * 100
            let floorValue = Int(exact.rounded(.down))
            percents[entry.bucket] = floorValue
            assigned += floorValue
            remainders.append((entry.bucket, exact - Double(floorValue)))
        }
        var leftover = 100 - assigned
        for item in remainders.sorted(by: { $0.remainder > $1.remainder }) {
            guard leftover > 0 else { break }
            percents[item.bucket, default: 0] += 1
            leftover -= 1
        }
        return entries
            .sorted { $0.seconds > $1.seconds }
            .map { ReportPlatformShare(bucket: $0.bucket, seconds: $0.seconds, percent: percents[$0.bucket] ?? 0) }
    }

    private static func personaLabel(peakStartHour: Int) -> String {
        switch peakStartHour {
        case 0, 1, 2, 3, 4: return "深夜循环派"
        case 5, 6, 7, 8: return "清晨唤醒派"
        case 9, 10, 11: return "上午专注派"
        case 12, 13: return "午间小憩派"
        case 14, 15, 16, 17: return "午后陪伴派"
        case 18, 19, 20: return "傍晚放松派"
        default: return "夜晚沉浸派"
        }
    }
}

/// 今日快照（圆环）：总时长按 daily 结算，弧段按
/// 事件日志的 [起播, 起播+已听秒数] 合并；与平时
/// 对比按此前 30 天 daily 日均（至少 7 天有数据）。
private struct ReportTodaySnapshot {
    struct Arc: Identifiable {
        var id: Double { start }
        var start: Double
        var end: Double
    }

    var totalMinutes: Int
    var arcs: [Arc]
    var nowFraction: Double
    var compareText: String?

    @MainActor
    static func make(stats: ListeningStatsStore, now: Date) -> ReportTodaySnapshot {
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: now)
        let dayEnd = cal.date(byAdding: .day, value: 1, to: dayStart) ?? now
        let totalMinutes = Int(stats.minutes(on: now).rounded())

        var spans: [(start: Double, end: Double)] = []
        for event in stats.events {
            let eventEnd = event.startedAt.addingTimeInterval(max(0, event.seconds))
            guard eventEnd > dayStart, event.startedAt < dayEnd, event.seconds > 0 else { continue }
            let start = max(event.startedAt, dayStart).timeIntervalSince(dayStart) / 86400
            let end = min(eventEnd, dayEnd).timeIntervalSince(dayStart) / 86400
            if end > start { spans.append((start, end)) }
        }
        spans.sort { $0.start < $1.start }
        var arcs: [Arc] = []
        for span in spans {
            if let last = arcs.last, span.start <= last.end {
                arcs[arcs.count - 1].end = max(last.end, span.end)
            } else {
                arcs.append(Arc(start: span.start, end: span.end))
            }
        }

        let nowFraction = min(max(now.timeIntervalSince(dayStart) / 86400, 0), 1)

        var compareText: String?
        var previousTotal = 0.0
        var previousDataDays = 0
        for dayOffset in 1...30 {
            guard let day = cal.date(byAdding: .day, value: -dayOffset, to: dayStart) else { continue }
            let minutes = stats.minutes(on: day)
            previousTotal += minutes
            if minutes > 0 { previousDataDays += 1 }
        }
        if previousDataDays >= 7 {
            let average = previousTotal / 30
            let diff = Int((Double(totalMinutes) - average).rounded())
            if diff == 0 {
                compareText = "与平时持平"
            } else if diff > 0 {
                compareText = "比平时多 \(ReportFormat.duration(minutes: diff))"
            } else {
                compareText = "比平时少 \(ReportFormat.duration(minutes: -diff))"
            }
        }

        return ReportTodaySnapshot(totalMinutes: totalMinutes,
                                   arcs: arcs,
                                   nowFraction: nowFraction,
                                   compareText: compareText)
    }
}

/// 报告文案格式化（时长/日期），全页共用一口径。
private enum ReportFormat {
    static func duration(minutes: Int) -> String {
        if minutes >= 60 { return "\(minutes / 60)小时\(minutes % 60)分" }
        return "\(minutes)分钟"
    }

    static func clock(minutes: Double) -> String {
        let total = Int(minutes.rounded())
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }

    static func monthDotDay(_ date: Date) -> String {
        let cal = Calendar.current
        return "\(cal.component(.month, from: date)).\(cal.component(.day, from: date))"
    }

    static func weekdayName(_ date: Date) -> String {
        let names = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let weekday = Calendar.current.component(.weekday, from: date)
        return names[(weekday - 1) % 7]
    }

    static func monthDayWeekday(_ date: Date) -> String {
        let cal = Calendar.current
        return "\(cal.component(.month, from: date))月\(cal.component(.day, from: date))日 \(weekdayName(date))"
    }
}

// MARK: - 今日 24 小时圆环

/// 今日圆环：外圈 24 小时刻度（0 在顶、顺时针），
/// 实际聆听时段黄色弧段，当前时刻点标记；中间液态
/// 玻璃圆内耳机图片（可上传/更换/删除）+ 今日时长。
private struct ReportTodayRing: View {
    var today: ReportTodaySnapshot
    var earphoneImage: UIImage?
    var onPickEarphone: () -> Void
    var onDeleteEarphone: () -> Void

    private var arcColor: Color { Color(red: 0.93, green: 0.78, blue: 0.35) }

    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let center = size / 2
            let ringRadius = size / 2 - 30
            ZStack {
                ticks(size: size, ringRadius: ringRadius)
                Circle()
                    .stroke(Color.primary.opacity(0.16), lineWidth: 14)
                    .frame(width: ringRadius * 2, height: ringRadius * 2)
                ForEach(today.arcs) { arc in
                    Circle()
                        .trim(from: arc.start, to: max(arc.end, arc.start + 0.0015))
                        .stroke(arcColor, style: StrokeStyle(lineWidth: 14, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: ringRadius * 2, height: ringRadius * 2)
                }
                hourLabels(center: center, ringRadius: ringRadius)
                nowMarker(center: center, ringRadius: ringRadius)
                centerContent(diameter: max(ringRadius * 2 - 44, 120))
            }
            .frame(width: size, height: size)
        }
        .aspectRatio(1, contentMode: .fit)
    }

    private func ticks(size: CGFloat, ringRadius: CGFloat) -> some View {
        ZStack {
            ForEach(0..<24, id: \.self) { hour in
                Rectangle()
                    .fill(Color.primary.opacity(hour % 6 == 0 ? 0.55 : 0.30))
                    .frame(width: 1.5, height: hour % 6 == 0 ? 10 : 6)
                    .offset(y: -(ringRadius + 13))
                    .frame(width: size, height: size)
                    .rotationEffect(.degrees(Double(hour) * 15))
            }
        }
    }

    private func hourLabels(center: CGFloat, ringRadius: CGFloat) -> some View {
        ZStack {
            ForEach([0, 6, 12, 18], id: \.self) { hour in
                let angle = Double(hour) / 24 * 2 * Double.pi
                let labelRadius = ringRadius + 24
                Text("\(hour)")
                    .font(AppFont.font(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(Color.primary.opacity(0.75))
                    .position(x: center + labelRadius * CGFloat(sin(angle)),
                              y: center - labelRadius * CGFloat(cos(angle)))
            }
        }
    }

    private func nowMarker(center: CGFloat, ringRadius: CGFloat) -> some View {
        let angle = today.nowFraction * 2 * Double.pi
        return Circle()
            .fill(Color.primary)
            .frame(width: 11, height: 11)
            .overlay {
                Circle().stroke(Color(.systemBackground), lineWidth: 2)
            }
            .position(x: center + ringRadius * CGFloat(sin(angle)),
                      y: center - ringRadius * CGFloat(cos(angle)))
    }

    private func centerContent(diameter: CGFloat) -> some View {
        VStack(spacing: Theme.Spacing.sm) {
            earphoneArea
            Text("今日听了")
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
            todayDurationText
            if let compareText = today.compareText {
                Text(compareText)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(Theme.Spacing.page)
        .frame(width: diameter, height: diameter)
        .compatGlass(in: Circle())
    }

    private var todayDurationText: some View {
        let hours = today.totalMinutes / 60
        let minutes = today.totalMinutes % 60
        return HStack(alignment: .firstTextBaseline, spacing: 3) {
            if hours > 0 {
                Text("\(hours)")
                    .font(AppFont.font(size: 42, weight: .bold, design: .rounded))
                Text("小时")
                    .font(AppFont.font(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                Text("\(minutes)")
                    .font(AppFont.font(size: 42, weight: .bold, design: .rounded))
                Text("分")
                    .font(AppFont.font(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
            } else {
                Text("\(minutes)")
                    .font(AppFont.font(size: 42, weight: .bold, design: .rounded))
                Text("分钟")
                    .font(AppFont.font(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .monospacedDigit()
        .contentTransition(.numericText())
        .gatedAnimation(Theme.Animation.smooth, value: today.totalMinutes)
    }

    /// 圆环中心耳机图区：与入口卡同口径（2026-12-19
    /// 10:57 定版）——上传后图片直接呈现在玻璃圆内，
    /// 无底板方框、无描边、无裁剪，透明底主体浮现、
    /// 不透明图按原样完整呈现；未上传时占位带底板
    /// 方框，上传入口可辨识。交互（10:59 定版）：未
    /// 上传点按直接选图；已上传点按在原地弹出系统
    /// 液态玻璃菜单（上「更换图片」、下「删除图片」
    /// 红色字），原长按菜单移除、统一为点按菜单。
    @ViewBuilder
    private var earphoneArea: some View {
        if let earphoneImage {
            Menu {
                Button {
                    onPickEarphone()
                } label: {
                    Label("更换图片", systemImage: "photo")
                }
                Button(role: .destructive) {
                    onDeleteEarphone()
                } label: {
                    Label("删除图片", systemImage: "trash")
                }
            } label: {
                Image(uiImage: earphoneImage)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 160, maxHeight: 72)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("更换耳机图片")
        } else {
            Button {
                onPickEarphone()
            } label: {
                VStack(spacing: Theme.Spacing.xs) {
                    Image(systemName: "headphones")
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("点按上传耳机图片")
                        .font(AppFont.font(.caption2))
                        .foregroundStyle(.secondary)
                }
                .frame(width: 132, height: 72)
                .background(
                    Color.primary.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("上传耳机图片")
        }
    }
}

// MARK: - 周期卡

/// 周期卡（图 2 形态）：背景为本周期最常听歌曲
/// 封面（主体右上、其余取色渐隐），卡内周期总时长、
/// 四格统计、最长连续天数与人格徽章；分享时以同一
/// 视图（隐藏按钮）ImageRenderer 渲染。
private struct ReportPeriodCardView: View {
    var snapshot: ReportPeriodSnapshot
    var coverImage: UIImage?
    var colors: ArtworkColors
    var showsShareButton: Bool
    var isRenderingShare: Bool = false
    var onShare: (() -> Void)?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            background
            content
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .foregroundStyle(.white)
    }

    private var topColor: Color {
        Color(hue: colors.hue,
              saturation: min(colors.saturation * 1.05, 0.85),
              brightness: min(max(colors.brightness, 0.38), 0.55))
    }

    private var bottomColor: Color {
        Color(hue: colors.hue,
              saturation: colors.saturation * 0.75,
              brightness: 0.13)
    }

    private var background: some View {
        ZStack(alignment: .topTrailing) {
            LinearGradient(colors: [topColor, bottomColor],
                           startPoint: .topTrailing, endPoint: .bottomLeading)
            coverArtwork
            LinearGradient(colors: [Color.black.opacity(0.05), Color.black.opacity(0.38)],
                           startPoint: .top, endPoint: .bottom)
        }
    }

    @ViewBuilder
    private var coverArtwork: some View {
        if let coverImage {
            Image(uiImage: coverImage)
                .resizable()
                .scaledToFill()
                .frame(width: 230, height: 230)
                .offset(x: 46, y: -34)
                .mask {
                    LinearGradient(colors: [Color.white, Color.white.opacity(0)],
                                   startPoint: .topTrailing, endPoint: .bottomLeading)
                }
        } else if let coverURL = snapshot.coverURL {
            CachedAsyncImage(url: coverURL, animated: false, maxPixelSize: 512) {
                Color.clear
            }
            .frame(width: 230, height: 230)
            .offset(x: 46, y: -34)
            .mask {
                LinearGradient(colors: [Color.white, Color.white.opacity(0)],
                               startPoint: .topTrailing, endPoint: .bottomLeading)
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            HStack(alignment: .top, spacing: Theme.Spacing.md) {
                VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    Text(snapshot.cardTitle)
                        .font(AppFont.font(size: 15, weight: .medium))
                    Text("共听歌")
                        .font(AppFont.font(size: 19, weight: .semibold))
                }
                Spacer(minLength: Theme.Spacing.md)
                if let persona = snapshot.persona {
                    HStack(spacing: Theme.Spacing.xs) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .semibold))
                        Text(persona)
                            .font(AppFont.font(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, Theme.Spacing.lg)
                    .padding(.vertical, Theme.Spacing.sm)
                    .compatGlass(in: Capsule())
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.sm) {
                Text("\(snapshot.totalMinutes)")
                    .font(AppFont.font(size: 56, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .gatedAnimation(Theme.Animation.smooth, value: snapshot.totalMinutes)
                Text("分钟")
                    .font(AppFont.font(size: 19, weight: .semibold))
            }
            if snapshot.hasData {
                Text("约 \(ReportFormat.duration(minutes: snapshot.totalMinutes)) · 听歌的日子平均每天 \(snapshot.averagePerListenedDay) 分钟")
                    .font(AppFont.font(.subheadline))
                    .opacity(0.88)
            } else {
                Text("这段时间还没有听歌记录，听几首歌后这里会生成你的报告")
                    .font(AppFont.font(.subheadline))
                    .opacity(0.88)
            }
            statsPanel
            if snapshot.longestStreak > 0 {
                HStack(spacing: Theme.Spacing.sm) {
                    Image(systemName: "flame.fill")
                        .font(.system(size: 13, weight: .semibold))
                    Text("最长连续听歌 \(snapshot.longestStreak) 天")
                        .font(AppFont.font(.subheadline, weight: .medium))
                }
            }
            if showsShareButton {
                Button {
                    onShare?()
                } label: {
                    HStack(spacing: Theme.Spacing.md) {
                        if isRenderingShare {
                            ProgressView()
                                .tint(Color.black.opacity(0.75))
                        } else {
                            Image(systemName: "square.and.arrow.up")
                        }
                        Text("生成分享卡片")
                            .font(AppFont.font(.subheadline, weight: .semibold))
                    }
                    .foregroundStyle(Color.black.opacity(0.85))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Theme.Spacing.lg)
                    .background(Color.white, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isRenderingShare)
            } else {
                Text("Cyanic 听歌报告")
                    .font(AppFont.font(.caption, weight: .semibold))
                    .opacity(0.6)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .padding(Theme.Spacing.page)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statsPanel: some View {
        HStack(spacing: 0) {
            statCell(value: snapshot.playCount, label: "次播放")
            statCell(value: snapshot.songCount, label: "首歌曲")
            statCell(value: snapshot.artistCount, label: "位歌手")
            statCell(value: snapshot.daysListened, label: "天")
        }
        .padding(.vertical, Theme.Spacing.lg)
        .background(Color.white.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }

    private func statCell(value: Int, label: String) -> some View {
        VStack(spacing: Theme.Spacing.xs) {
            Text("\(value)")
                .font(AppFont.font(size: 21, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
                .gatedAnimation(Theme.Animation.smooth, value: value)
            Text(label)
                .font(AppFont.font(.caption))
                .opacity(0.8)
        }
        .frame(maxWidth: .infinity)
    }
}

/// 分享卡渲染面：周期卡定宽 360，隐藏分享按钮。
private struct ReportShareCardView: View {
    var snapshot: ReportPeriodSnapshot
    var coverImage: UIImage?
    var colors: ArtworkColors

    var body: some View {
        ReportPeriodCardView(snapshot: snapshot,
                             coverImage: coverImage,
                             colors: colors,
                             showsShareButton: false,
                             onShare: nil)
            .frame(width: 360)
    }
}

private struct ReportShareCardImage: Identifiable {
    var id = UUID()
    var image: UIImage
}

/// 系统分享面板（存相册/分享走系统活动）。
private struct ReportShareCardSheet: UIViewControllerRepresentable {
    var image: UIImage

    init(image: UIImage) {
        self.image = image
    }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [image], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// 相册图片的 Transferable 兜底表示（与壁纸导入同法）。
private struct ReportImageTransfer: Transferable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .image) { data in
            ReportImageTransfer(data: data)
        }
    }
}

// MARK: - 分布柱图（周/年）

/// 柱状分布：日均/月均虚线 + 标注，当前柱深色
/// 高亮，选中柱柱顶标时长，点柱切换选中。
private struct ReportBarChart: View {
    var bars: [ReportBar]
    var averageMinutes: Double
    @Binding var selectedDate: Date?
    var barsShown: Bool
    @Environment(\.colorScheme) private var colorScheme

    private var peakMinutes: Double {
        max(bars.map(\.minutes).max() ?? 0, averageMinutes, 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            ZStack(alignment: .bottom) {
                HStack(alignment: .bottom, spacing: Theme.Spacing.sm) {
                    ForEach(bars) { bar in
                        barColumn(bar)
                    }
                }
                averageLine
            }
            HStack(spacing: Theme.Spacing.sm) {
                ForEach(bars) { bar in
                    Text(bar.isCurrent && bars.count == 7 ? "今天" : bar.label)
                        .font(AppFont.font(size: bars.count > 7 ? 10 : 12,
                                           weight: isHighlighted(bar) ? .bold : .medium))
                        .foregroundStyle(isHighlighted(bar) ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func barColumn(_ bar: ReportBar) -> some View {
        let selected = selectedDate == bar.date
        let ratio = min(bar.minutes / peakMinutes, 1)
        let height: CGFloat = barsShown ? CGFloat(max(4, 150 * ratio)) : 4
        return Button {
            selectedDate = bar.date
        } label: {
            VStack(spacing: Theme.Spacing.xs) {
                Text(selected ? ReportFormat.duration(minutes: Int(bar.minutes.rounded())) : " ")
                    .font(AppFont.font(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .frame(height: 16)
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(barFill(bar: bar, selected: selected))
                    .frame(width: bars.count > 7 ? 18 : 30, height: height)
            }
            .frame(maxWidth: .infinity, alignment: .bottom)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(bar.label) \(ReportFormat.duration(minutes: Int(bar.minutes.rounded())))")
    }

    /// 高亮判定：当前柱（今日/当月）或选中柱。
    /// 默认选中即当前柱，两条件任一成立都深色，
    /// 避免单条件失效时今日柱退回普通色。
    private func isHighlighted(_ bar: ReportBar) -> Bool {
        bar.isCurrent || selectedDate == bar.date
    }

    /// 柱子纯色填充（2026-12-19 09:35 定版：不用
    /// 液态玻璃、不加渐变）：高亮柱（今日/当月/
    /// 选中）显式深色纯色（浅色黑、深色白，图 3
    /// 今日为黑色），普通柱浅灰纯色。卡片容器仍
    /// 为系统液态玻璃。
    private func barFill(bar: ReportBar, selected: Bool) -> Color {
        if bar.isCurrent || selected {
            return colorScheme == .dark ? Color.white : Color.black
        }
        return colorScheme == .dark ? Color.white.opacity(0.30) : Color.black.opacity(0.24)
    }

    private var averageLine: some View {
        GeometryReader { geo in
            let ratio = min(averageMinutes / peakMinutes, 1)
            let y = geo.size.height - 150 * CGFloat(ratio)
            Path { path in
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: geo.size.width, y: y))
            }
            .stroke(Color.primary.opacity(0.4),
                    style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        }
        .frame(height: 166)
        .allowsHitTesting(false)
    }
}

// MARK: - 月历

/// 月历网格（周一始）：每格背景为当天听得最多
/// 歌曲的封面小图，格内填当天总时长 H:MM，未来
/// 日期灰显，选中格描边。
private struct ReportMonthCalendar: View {
    var cells: [ReportMonthCell]
    @Binding var selectedDay: Date?
    @Environment(\.colorScheme) private var colorScheme

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 6), count: 7)
    }

    var body: some View {
        VStack(spacing: Theme.Spacing.sm) {
            HStack(spacing: 6) {
                ForEach(["一", "二", "三", "四", "五", "六", "日"], id: \.self) { label in
                    Text(label)
                        .font(AppFont.font(.caption, weight: .medium))
                        .foregroundStyle(Color.primary.opacity(0.75))
                        .frame(maxWidth: .infinity)
                }
            }
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(cells) { cell in
                    cellView(cell)
                }
            }
        }
    }

    @ViewBuilder
    private func cellView(_ cell: ReportMonthCell) -> some View {
        if let date = cell.date {
            Button {
                selectedDay = date
            } label: {
                ZStack {
                    cellBackground(cell)
                    VStack(spacing: 0) {
                        Text("\(cell.day)")
                            .font(AppFont.font(size: 12, weight: cell.isToday ? .bold : .medium, design: .rounded))
                            .monospacedDigit()
                            .padding(.top, 5)
                        Spacer(minLength: 0)
                        if cell.minutes > 0 {
                            Text(ReportFormat.clock(minutes: cell.minutes))
                                .font(AppFont.font(size: 10, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .padding(.bottom, 5)
                        }
                    }
                    .foregroundStyle(cellTextColor(cell))
                }
                .frame(height: 58)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    if selectedDay == date {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color.primary, lineWidth: 2)
                    }
                }
                .opacity(cell.isFuture ? 0.35 : 1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(cell.isFuture)
            .accessibilityLabel("\(cell.day)日 \(ReportFormat.duration(minutes: Int(cell.minutes.rounded())))")
        } else {
            Color.clear.frame(height: 58)
        }
    }

    @ViewBuilder
    private func cellBackground(_ cell: ReportMonthCell) -> some View {
        if let coverURL = cell.coverURL, !cell.isFuture {
            CachedAsyncImage(url: coverURL, animated: false, maxPixelSize: 160) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(cellEmptyFill)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .overlay {
                LinearGradient(colors: [Color.black.opacity(0.18), Color.black.opacity(0.42)],
                               startPoint: .top, endPoint: .bottom)
            }
        } else {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(cellEmptyFill)
        }
    }

    /// 无封面格底色：深色下白 0.10 与玻璃卡拉开
    /// 层次，浅色保持黑 0.06。
    private var cellEmptyFill: Color {
        colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06)
    }

    private func cellTextColor(_ cell: ReportMonthCell) -> Color {
        cell.coverURL != nil && !cell.isFuture ? .white : .primary
    }
}

// MARK: - 平台堆叠条

/// 平台分布横向堆叠条（图 5 形态）。
private struct ReportPlatformBar: View {
    var shares: [ReportPlatformShare]

    var body: some View {
        GeometryReader { geo in
            let total = max(shares.reduce(0) { $0 + $1.seconds }, 1)
            HStack(spacing: 2) {
                ForEach(shares) { share in
                    Rectangle()
                        .fill(share.bucket.color)
                        .frame(width: max(geo.size.width * CGFloat(share.seconds / total) - 2, 3))
                }
            }
        }
        .frame(height: 14)
        .clipShape(Capsule())
    }
}

/// 听歌报告页背景明暗的共享状态（2026-12-19 迷你栏
/// 适配）：报告页出现时发布、消失时撤下，TabView 层
/// 迷你栏读栈顶信号同步墨色（accessory 不在报告页
/// 环境子树内，与详情页 DetailBackdropLightState 同一
/// 路线）。报告页此前不在任何背景信号覆盖内，迷你栏
/// 回落「我的」页封面信号，暗封面时白字压在报告页
/// 浅色取色背景上看不清。栈按发布顺序维护：报告页
/// push 详情页时报告页消失撤下、详情信号登顶，pop
/// 后报告页重新发布；切 tab 时同理。栈空表示报告页
/// 不可见，迷你栏回落原有判定（详情、「我的」沉浸、
/// App 外观）。
@MainActor
@Observable
final class ReportBackdropLightState {
    static let shared = ReportBackdropLightState()
    /// 栈顶（当前可见）报告页背景是否浅色；nil 为无报告页。
    private(set) var topIsLight: Bool?
    @ObservationIgnored private var stack: [(id: UUID, isLight: Bool)] = []

    /// 页面出现：登顶发布（重复出现先撤旧位再登顶）。
    func publish(id: UUID, isLight: Bool) {
        stack.removeAll { $0.id == id }
        stack.append((id: id, isLight: isLight))
        refreshTop()
    }

    /// 页面背景明暗变化（取色落地或外观翻转）：原地
    /// 更新，不改变栈序——被覆盖页的迟到翻转不抢栈顶。
    func update(id: UUID, isLight: Bool) {
        guard let index = stack.firstIndex(where: { $0.id == id }) else { return }
        stack[index].isLight = isLight
        refreshTop()
    }

    /// 页面消失：撤下其发布。
    func remove(id: UUID) {
        stack.removeAll { $0.id == id }
        refreshTop()
    }

    private func refreshTop() {
        let top = stack.last?.isLight
        if topIsLight != top {
            topIsLight = top
        }
    }
}

/// 报告页背景明暗发布：挂在报告页根部，只发布信号、
/// 不改布局。出现发布、明暗变化更新、消失撤下。
private struct ReportBackdropPublishModifier: ViewModifier {
    let isLight: Bool
    @State private var publishID = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear {
                ReportBackdropLightState.shared.publish(
                    id: publishID, isLight: isLight
                )
            }
            .onChange(of: isLight) { _, newValue in
                ReportBackdropLightState.shared.update(
                    id: publishID, isLight: newValue
                )
            }
            .onDisappear {
                ReportBackdropLightState.shared.remove(id: publishID)
            }
    }
}

extension View {
    func publishReportBackdrop(isLight: Bool) -> some View {
        modifier(ReportBackdropPublishModifier(isLight: isLight))
    }
}
#endif
