#if os(iOS)
import SwiftUI

/// 听歌报告官方页（fix214）：网易云云村听歌足迹与
/// QQ 听歌时长两区，数据全部宿主直连官方同步账，
/// 取不到显「—」不编数。歌手分钟与关键词文案为
/// 宿主聚合，页面明示标注。
struct OfficialListeningReportView: View {
    let refreshTick: Int

    @AppStorage("officialReport.platform") private var platformRaw = OfficialReportPlatform.netease.rawValue
    @AppStorage("officialReport.neteasePeriod") private var netEasePeriodRaw = OfficialReportPeriod.week.rawValue
    @AppStorage("officialReport.qqPeriod") private var qqPeriodRaw = OfficialReportPeriod.week.rawValue

    @State private var netEaseBundle: NetEaseOfficialBundle?
    @State private var qqBundle: QQOfficialBundle?
    @State private var loadingNetEase = false
    @State private var loadingQQ = false
    @State private var pendingNetEaseReload = false
    @State private var pendingQQReload = false
    @State private var netEaseFailed = false
    @State private var qqFailed = false
    @State private var netEaseGeneration = 0
    @State private var qqGeneration = 0
    @State private var internalRetry = 0
    @State private var weekOffset = 0
    @State private var monthOffset = 0
    @State private var selectedWeekBarID: String?
    @State private var selectedQQMonthID: String?
    @State private var selectedQQYear: Int?
    @State private var selectedNetEaseYear: Int?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openLogin) private var openLogin

    private var platform: OfficialReportPlatform {
        OfficialReportPlatform(rawValue: platformRaw) ?? .netease
    }

    private var netEasePeriod: OfficialReportPeriod {
        OfficialReportPeriod(rawValue: netEasePeriodRaw) ?? .week
    }

    private var qqPeriod: OfficialReportPeriod {
        OfficialReportPeriod(rawValue: qqPeriodRaw) ?? .week
    }

    private static let netEaseRed = Color(red: 238 / 255, green: 62 / 255, blue: 66 / 255)
    private static let qqBlue = Color(red: 90 / 255, green: 190 / 255, blue: 245 / 255)

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.page) {
            platformCapsule
            if platform == .netease {
                netEaseSection
            } else {
                qqSection
            }
        }
        .task(id: refreshTick) { await loadBoth() }
        .task(id: platformRaw) { await loadPlatformIfNeeded() }
        .task(id: internalRetry) {
            guard internalRetry > 0 else { return }
            await loadBoth()
        }
        .task(id: "\(weekOffset)-\(monthOffset)") {
            guard netEaseBundle != nil else { return }
            await loadNetEase()
        }
    }

    // MARK: - Capsules

    private var platformCapsule: some View {
        OfficialGlassCapsule(
            titles: OfficialReportPlatform.allCases.map(\.title),
            selectedIndex: platform.index,
            height: 44, fontSize: 14
        ) { index in
            guard let item = OfficialReportPlatform.allCases.first(where: { $0.index == index }) else { return }
            withAnimation(Theme.Animation.gated(Theme.Animation.springSnappy, reduceMotion: reduceMotion)) {
                platformRaw = item.rawValue
            }
        }
    }

    private func periodCapsule(
        selected: OfficialReportPeriod, onSelect: @escaping (OfficialReportPeriod) -> Void
    ) -> some View {
        OfficialGlassCapsule(
            titles: OfficialReportPeriod.allCases.map(\.title),
            selectedIndex: selected.index,
            height: 40, fontSize: 13
        ) { index in
            guard let item = OfficialReportPeriod.allCases.first(where: { $0.index == index }) else { return }
            withAnimation(Theme.Animation.gated(Theme.Animation.springSnappy, reduceMotion: reduceMotion)) {
                onSelect(item)
            }
        }
    }

    // MARK: - Loading

    private func loadBoth() async {
        // Parallel legs (fix216): the QQ bundle takes
        // ~10s of serial calls and must not queue
        // behind NetEase, nor vice versa.
        async let netEase: Void = loadNetEase()
        async let qq: Void = loadQQ()
        _ = await (netEase, qq)
    }

    private func loadPlatformIfNeeded() async {
        switch platform {
        case .netease:
            if netEaseBundle == nil { await loadNetEase() }
        case .qq:
            if qqBundle == nil { await loadQQ() }
        }
    }

    private func loadNetEase() async {
        if loadingNetEase {
            pendingNetEaseReload = true
            return
        }
        guard AccountStore.shared.isLoggedIn else {
            netEaseBundle = nil
            netEaseFailed = false
            return
        }
        loadingNetEase = true
        netEaseFailed = false
        netEaseGeneration += 1
        let generation = netEaseGeneration
        let targetWeekOffset = weekOffset
        let targetMonthOffset = monthOffset
        // Unstructured task (fix216): switching
        // platform/period cancels the SwiftUI task,
        // which used to kill every in-flight leg
        // ("网络请求失败：已取消") and discard data
        // already fetched. The load now runs to
        // completion; only a newer generation
        // supersedes its result.
        let bundle = await Task {
            await OfficialListeningReportService.loadNetEase(
                weekOffset: targetWeekOffset, monthOffset: targetMonthOffset)
        }.value
        guard generation == netEaseGeneration else { return }
        loadingNetEase = false
        if let bundle {
            netEaseBundle = bundle
            netEaseFailed = false
        } else {
            // Keep the last good bundle on a transient
            // failure instead of blanking the page.
            netEaseFailed = netEaseBundle == nil
        }
        if let bundle {
            selectedWeekBarID = bundle.week.bars.first(where: { $0.isCurrent })?.id
                ?? bundle.week.bars.last?.id
            selectedNetEaseYear = bundle.years.last?.year
        }
        if pendingNetEaseReload {
            pendingNetEaseReload = false
            await loadNetEase()
        }
    }

    private func loadQQ() async {
        if loadingQQ {
            pendingQQReload = true
            return
        }
        guard QQMusicSessionStore.shared.isLoggedIn else {
            qqBundle = nil
            qqFailed = false
            return
        }
        loadingQQ = true
        qqFailed = false
        qqGeneration += 1
        let generation = qqGeneration
        // Unstructured task + generation guard, same
        // cancellation shield as NetEase (fix216).
        let bundle = await Task {
            await OfficialListeningReportService.loadQQ()
        }.value
        guard generation == qqGeneration else { return }
        loadingQQ = false
        if let bundle {
            qqBundle = bundle
            qqFailed = false
        } else {
            qqFailed = qqBundle == nil
        }
        if let bundle {
            selectedQQMonthID = bundle.monthPoints.last?.id
            selectedQQYear = bundle.years.last(where: { $0.isCurrent })?.date.map {
                Calendar.current.component(.year, from: $0)
            } ?? bundle.years.last?.date.map {
                Calendar.current.component(.year, from: $0)
            }
        }
        if pendingQQReload {
            pendingQQReload = false
            await loadQQ()
        }
    }

    // MARK: - Shared states

    private func loginGuide(platformName: String) -> some View {
        VStack(spacing: Theme.Spacing.lg) {
            Image(systemName: "person.crop.circle.badge.questionmark")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("未登录\(platformName)")
                .font(AppFont.font(.headline, weight: .semibold))
            Text("登录后这里会显示账号同步的官方听歌数据")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                openLogin()
            } label: {
                Text("去登录")
                    .font(AppFont.font(.subheadline, weight: .semibold))
                    .padding(.horizontal, Theme.Spacing.wide)
                    .padding(.vertical, Theme.Spacing.lg)
                    .compatGlass(interactive: true, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Spacing.huge)
    }

    private func loadingState(_ text: String) -> some View {
        VStack(spacing: Theme.Spacing.lg) {
            ProgressView()
            Text(text)
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Spacing.huge)
    }

    private func failureState(_ text: String) -> some View {
        VStack(spacing: Theme.Spacing.lg) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(text)
                .font(AppFont.font(.subheadline, weight: .semibold))
            Button {
                internalRetry += 1
            } label: {
                Text("重试")
                    .font(AppFont.font(.subheadline, weight: .semibold))
                    .padding(.horizontal, Theme.Spacing.wide)
                    .padding(.vertical, Theme.Spacing.lg)
                    .compatGlass(interactive: true, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Spacing.huge)
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.page) {
            content()
        }
        .padding(Theme.Spacing.page)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
                .stroke(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.07), lineWidth: 1)
        }
    }

    private func periodNav(
        label: String, canGoForward: Bool,
        onBack: @escaping () -> Void, onForward: @escaping () -> Void
    ) -> some View {
        HStack(spacing: Theme.Spacing.md) {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("上一周期")
            Spacer(minLength: Theme.Spacing.none)
            Text(label)
                .font(AppFont.font(.subheadline, weight: .semibold, design: .rounded))
                .monospacedDigit()
            Spacer(minLength: Theme.Spacing.none)
            Button(action: onForward) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canGoForward)
            .opacity(canGoForward ? 1 : 0.25)
            .accessibilityLabel("下一周期")
        }
    }
}


// MARK: - NetEase section

extension OfficialListeningReportView {
    @ViewBuilder
    private var netEaseSection: some View {
        if !AccountStore.shared.isLoggedIn {
            card { loginGuide(platformName: "网易云音乐") }
        } else if loadingNetEase, netEaseBundle == nil {
            card { loadingState("正在拉取网易云官方数据") }
        } else if let bundle = netEaseBundle {
            card {
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    Text("云村听歌足迹")
                        .font(AppFont.font(size: 28, weight: .bold))
                    Text("总时长\(OfficialReportFormat.hoursMinutes(bundle.totalSeconds))")
                        .font(AppFont.font(.subheadline, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                periodCapsule(selected: netEasePeriod) { item in
                    netEasePeriodRaw = item.rawValue
                }
                switch netEasePeriod {
                case .week:
                    netEaseWeek(bundle.week)
                case .month:
                    netEaseMonth(bundle.month)
                case .year:
                    netEaseYear(bundle.years)
                }
            }
        } else if netEaseFailed {
            card { failureState("网易云官方数据拉取失败") }
        } else {
            card { loadingState("正在拉取网易云官方数据") }
        }
    }

    private func netEaseWeek(_ week: NetEaseOfficialWeek) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.page) {
            periodNav(
                label: week.periodLabel,
                canGoForward: weekOffset < 0,
                onBack: { weekOffset -= 1 },
                onForward: { weekOffset = min(weekOffset + 1, 0) })
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(weekOffset == 0 ? "本周收听时长" : "收听时长")
                    .font(AppFont.font(.caption, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(OfficialReportFormat.hoursMinutes(week.totalSeconds))
                    .font(AppFont.font(size: 34, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text("已听 \(week.listenedDays.map(String.init) ?? "—")/\(max(week.bars.count, 7)) 天")
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
            }
            netEaseBars(week.bars)
            if weekOffset == 0 {
                Divider()
                VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                    HStack(spacing: Theme.Spacing.md) {
                        Text("今日收听")
                            .font(AppFont.font(.subheadline, weight: .semibold))
                        Spacer(minLength: Theme.Spacing.none)
                        Text("\(week.todayCount.map(String.init) ?? "—") 首歌曲")
                            .font(AppFont.font(.caption, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                    if week.todayTracks.isEmpty {
                        Text("今日歌曲暂未取到")
                            .font(AppFont.font(.caption))
                            .foregroundStyle(.secondary)
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: Theme.Spacing.md) {
                                ForEach(Array(week.todayTracks.enumerated()), id: \.offset) { index, track in
                                    Button {
                                        playNetEaseToday(index: index, tracks: week.todayTracks)
                                    } label: {
                                        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                                            CachedAsyncImage(
                                                url: track.album.picUrl?.resizedImageURL(200)
                                                    ?? track.album.picUrl.flatMap { URL(string: $0) },
                                                animated: false) {
                                                RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous)
                                                    .fill(Self.netEaseRed.opacity(0.16))
                                            }
                                            .frame(width: 64, height: 64)
                                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                                            Text(track.name)
                                                .font(AppFont.font(size: 11, weight: .medium))
                                                .foregroundStyle(.primary)
                                                .lineLimit(2)
                                                .frame(width: 64, alignment: .leading)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("播放 \(track.name)")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func playNetEaseToday(index: Int, tracks: [Track]) {
        guard tracks.indices.contains(index) else { return }
        PlayerService.shared.play(
            tracks: tracks, source: .none,
            startAt: tracks[index], context: .recents)
    }

    private func netEaseBars(_ bars: [OfficialBarPoint]) -> some View {
        let maxSeconds = max(bars.compactMap(\.seconds).max() ?? 0, 1)
        return HStack(alignment: .bottom, spacing: Theme.Spacing.md) {
            ForEach(bars) { bar in
                let selected = bar.id == selectedWeekBarID
                VStack(spacing: Theme.Spacing.xs) {
                    ZStack {
                        if selected {
                            VStack(spacing: Theme.Spacing.micro) {
                                Text(bar.isCurrent ? "今日" : bar.date.map { OfficialReportFormat.monthDay($0) } ?? bar.label)
                                    .font(AppFont.font(size: 10, weight: .semibold))
                                Text("听歌 \(OfficialReportFormat.hoursMinutesShort(bar.seconds))")
                                    .font(AppFont.font(size: 10, weight: .medium))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, Theme.Spacing.md)
                            .padding(.vertical, Theme.Spacing.xs)
                            .background {
                                Capsule().fill(Self.netEaseRed)
                            }
                        }
                    }
                    .frame(height: 38)
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Self.netEaseRed.opacity(selected ? 1 : 0.72))
                        .frame(height: max(6, 110 * CGFloat(bar.seconds ?? 0) / CGFloat(maxSeconds)))
                    if bar.isCurrent {
                        Text("今")
                            .font(AppFont.font(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 18, height: 18)
                            .background { Circle().fill(Self.netEaseRed) }
                    } else {
                        Text(bar.label)
                            .font(AppFont.font(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(height: 18)
                    }
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { selectedWeekBarID = bar.id }
                .accessibilityLabel("\(bar.label) \(OfficialReportFormat.hoursMinutes(bar.seconds))")
            }
        }
        .frame(height: 190, alignment: .bottom)
    }

    private func netEaseMonth(_ month: NetEaseOfficialMonth) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.page) {
            periodNav(
                label: month.periodLabel,
                canGoForward: monthOffset < 0,
                onBack: { monthOffset -= 1 },
                onForward: { monthOffset = min(monthOffset + 1, 0) })
            HStack(spacing: Theme.Spacing.lg) {
                ZStack {
                    Circle()
                        .fill(Self.netEaseRed.opacity(0.14))
                        .frame(width: 64, height: 64)
                    Image(systemName: "heart.fill")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(Self.netEaseRed)
                }
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    Text("云村超级乐迷")
                        .font(AppFont.font(.headline, weight: .bold))
                    Text("本月听歌时长超\(OfficialReportFormat.percentText(month.percent))村民！")
                        .font(AppFont.font(.subheadline, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: Theme.Spacing.none)
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text("本月收听时长")
                    .font(AppFont.font(.caption, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(OfficialReportFormat.hoursMinutes(month.totalSeconds))
                    .font(AppFont.font(size: 34, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text("已听 \(month.listenedDays.map(String.init) ?? "—")/\(month.daysInMonth) 天")
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
            }
            netEaseCalendar(month)
            HStack(spacing: Theme.Spacing.page) {
                monthFact(title: "最晚听歌时刻", value: month.latestText ?? "—")
                monthFact(title: monthDiffTitle(month), value: monthDiffText(month))
            }
        }
    }

    private func monthFact(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Text(title)
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
            Text(value)
                .font(AppFont.font(size: 20, weight: .bold, design: .rounded))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func monthDiffTitle(_ month: NetEaseOfficialMonth) -> String {
        guard let total = month.totalSeconds, let previous = month.previousTotalSeconds else {
            return "比上月多听"
        }
        return total >= previous ? "比上月多听" : "比上月少听"
    }

    private func monthDiffText(_ month: NetEaseOfficialMonth) -> String {
        guard let total = month.totalSeconds, let previous = month.previousTotalSeconds else {
            return "—"
        }
        return OfficialReportFormat.hoursMinutes(abs(total - previous))
    }

    private func netEaseCalendar(_ month: NetEaseOfficialMonth) -> some View {
        let cal = Calendar.current
        let firstWeekday = cal.component(.weekday, from: month.monthDate)
        let leading = (firstWeekday + 5) % 7
        let listenedDays = Set(month.dayBars.compactMap { bar -> Int? in
            guard let date = bar.date, (bar.seconds ?? 0) > 0 else { return nil }
            return cal.component(.day, from: date)
        })
        let todayDay = cal.isDate(month.monthDate, equalTo: Date(), toGranularity: .month)
            ? cal.component(.day, from: Date()) : nil
        let cells: [Int?] = Array(repeating: nil, count: leading)
            + (1...month.daysInMonth).map { Optional($0) }
        return VStack(spacing: Theme.Spacing.md) {
            HStack(spacing: Theme.Spacing.md) {
                ForEach(["一", "二", "三", "四", "五", "六", "日"], id: \.self) { name in
                    Text(name)
                        .font(AppFont.font(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: Theme.Spacing.md), count: 7),
                spacing: Theme.Spacing.md
            ) {
                ForEach(Array(cells.enumerated()), id: \.offset) { _, day in
                    if let day {
                        let listened = listenedDays.contains(day)
                        ZStack {
                            if listened {
                                Circle().fill(Self.netEaseRed)
                            } else {
                                Circle()
                                    .stroke(
                                        Color.secondary.opacity(0.55),
                                        style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                            }
                            if day == todayDay {
                                Circle()
                                    .stroke(Self.netEaseRed, lineWidth: 2)
                                    .padding(-3)
                            }
                            Text("\(day)")
                                .font(AppFont.font(size: 12, weight: listened ? .semibold : .medium, design: .rounded))
                                .foregroundStyle(listened ? .white : .secondary)
                        }
                        .frame(width: 32, height: 32)
                    } else {
                        Color.clear.frame(width: 32, height: 32)
                    }
                }
            }
        }
    }

    private func netEaseYear(_ years: [NetEaseOfficialYearEntry]) -> some View {
        let selected = years.first(where: { $0.year == selectedNetEaseYear }) ?? years.last
        return VStack(alignment: .leading, spacing: Theme.Spacing.page) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text("年度听歌足迹")
                    .font(AppFont.font(.headline, weight: .bold))
                Text("年数据随每年听歌报告发布")
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
            }
            if let selected {
                ZStack {
                    Circle()
                        .trim(from: 0.08, to: 0.92)
                        .stroke(Self.netEaseRed.opacity(0.22), lineWidth: 8)
                        .rotationEffect(.degrees(90))
                        .frame(width: 190, height: 190)
                    Circle()
                        .trim(from: 0.08, to: 0.55)
                        .stroke(Self.netEaseRed, lineWidth: 8)
                        .rotationEffect(.degrees(90))
                        .frame(width: 190, height: 190)
                    VStack(spacing: Theme.Spacing.xs) {
                        Text("\(selected.year)")
                            .font(AppFont.font(size: 44, weight: .bold, design: .rounded))
                            .monospacedDigit()
                        Text("年")
                            .font(AppFont.font(.caption, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                periodNav(
                    label: "\(selected.year)年",
                    canGoForward: (years.last?.year ?? selected.year) > selected.year,
                    onBack: {
                        if let previous = years.last(where: { $0.year < selected.year }) {
                            selectedNetEaseYear = previous.year
                        }
                    },
                    onForward: {
                        if let next = years.first(where: { $0.year > selected.year }) {
                            selectedNetEaseYear = next.year
                        }
                    })
                HStack(spacing: Theme.Spacing.page) {
                    monthFact(title: "听歌时长", value: OfficialReportFormat.hoursMinutes(selected.seconds))
                    monthFact(title: "听歌总数", value: selected.count.map { "\($0)首" } ?? "—")
                }
            } else {
                Text("年度数据暂未取到")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, Theme.Spacing.huge)
            }
        }
    }
}


// MARK: - QQ section

extension OfficialListeningReportView {
    @ViewBuilder
    private var qqSection: some View {
        if !QQMusicSessionStore.shared.isLoggedIn {
            card { loginGuide(platformName: "QQ 音乐") }
        } else if loadingQQ, qqBundle == nil {
            card { loadingState("正在拉取 QQ 音乐官方数据") }
        } else if let bundle = qqBundle {
            card {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.md) {
                    Text("听歌时长")
                        .font(AppFont.font(size: 28, weight: .bold))
                    Text("Listening Time")
                        .font(AppFont.font(.subheadline, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: Theme.Spacing.none)
                }
                periodCapsule(selected: qqPeriod) { item in
                    qqPeriodRaw = item.rawValue
                }
                switch qqPeriod {
                case .week:
                    qqWeek(bundle)
                case .month:
                    qqMonth(bundle)
                case .year:
                    qqYear(bundle)
                }
            }
        } else if qqFailed {
            card { failureState("QQ 音乐官方数据拉取失败") }
        } else {
            card { loadingState("正在拉取 QQ 音乐官方数据") }
        }
    }

    private func qqWeek(_ bundle: QQOfficialBundle) -> some View {
        let average = qqWeekAverage(bundle)
        let previousAverage = bundle.previousWeekTotalSeconds.map { Double($0) / 7 / 60 }
        return VStack(alignment: .leading, spacing: Theme.Spacing.page) {
            Text(qqWeekPeriodLabel(bundle.weekBars))
                .font(AppFont.font(.subheadline, weight: .semibold, design: .rounded))
                .monospacedDigit()
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text("本周日均听歌时长")
                    .font(AppFont.font(.caption, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(average.map { "\(Int($0.rounded()))分钟" } ?? "—")
                    .font(AppFont.font(size: 34, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text(qqWeekCompareText(average: average, previous: previousAverage))
                    .font(AppFont.font(.caption, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            qqWeekBars(bundle)
            Divider()
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                HStack(spacing: Theme.Spacing.md) {
                    Text("歌手排行")
                        .font(AppFont.font(.subheadline, weight: .semibold))
                    Spacer(minLength: Theme.Spacing.none)
                    Text("宿主按官方数据估算")
                        .font(AppFont.font(size: 10))
                        .foregroundStyle(.secondary)
                }
                if bundle.weekArtists.isEmpty {
                    Text("歌手排行暂未取到")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(bundle.weekArtists.prefix(5)) { artist in
                        qqArtistRow(artist)
                    }
                }
            }
        }
    }

    private func qqWeekAverage(_ bundle: QQOfficialBundle) -> Double? {
        guard let total = bundle.weekTotalSeconds else { return nil }
        let days = max(bundle.weekBars.count, 1)
        return Double(total) / Double(days) / 60
    }

    private func qqWeekCompareText(average: Double?, previous: Double?) -> String {
        guard let average, let previous, previous > 0 else {
            return "本周日均听歌时长比上周 —"
        }
        let percent = (average - previous) / previous * 100
        if percent >= 0 {
            return "本周日均听歌时长比上周多\(Int(percent.rounded()))%"
        }
        return "本周日均听歌时长比上周少\(Int(abs(percent).rounded()))%"
    }

    private func qqWeekPeriodLabel(_ bars: [OfficialBarPoint]) -> String {
        guard let first = bars.first?.date, let last = bars.last?.date else {
            return "本周"
        }
        return "\(OfficialReportFormat.monthDay(first))-\(OfficialReportFormat.monthDay(last))"
    }

    private func qqWeekBars(_ bundle: QQOfficialBundle) -> some View {
        let bars = bundle.weekBars
        let maxSeconds = max(
            bars.compactMap(\.seconds).max() ?? 0,
            Int(bundle.thirtyDayAverageSeconds ?? 0), 1)
        return VStack(spacing: Theme.Spacing.md) {
            ZStack(alignment: .bottom) {
                HStack(alignment: .bottom, spacing: Theme.Spacing.md) {
                    ForEach(bars) { bar in
                        VStack(spacing: Theme.Spacing.xs) {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Self.qqBlue.opacity(bar.isCurrent ? 1 : 0.72))
                                .frame(height: max(6, 120 * CGFloat(bar.seconds ?? 0) / CGFloat(maxSeconds)))
                            Text(bar.label)
                                .font(AppFont.font(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .frame(height: 150, alignment: .bottom)
                if let average = bundle.thirtyDayAverageSeconds {
                    VStack(spacing: Theme.Spacing.xs) {
                        Text("近30天平均值")
                            .font(AppFont.font(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        Rectangle()
                            .fill(Color.secondary.opacity(0.7))
                            .frame(height: 1)
                    }
                    .offset(y: -(120 * CGFloat(average) / CGFloat(maxSeconds)) - 18)
                }
            }
            .frame(height: 170, alignment: .bottom)
        }
    }

    private func qqArtistRow(_ artist: OfficialArtistRank) -> some View {
        HStack(spacing: Theme.Spacing.lg) {
            CachedAsyncImage(
                url: artist.avatarURL?.absoluteString.resizedImageURL(200) ?? artist.avatarURL,
                animated: false) {
                Circle().fill(Self.qqBlue.opacity(0.18))
            }
            .frame(width: 40, height: 40)
            .clipShape(Circle())
            Text(artist.name)
                .font(AppFont.font(.subheadline, weight: .semibold))
                .lineLimit(1)
            Spacer(minLength: Theme.Spacing.md)
            Text("\(artist.estimatedSeconds / 60)分钟")
                .font(AppFont.font(.caption, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }

    private func qqMonth(_ bundle: QQOfficialBundle) -> some View {
        let selected = bundle.monthPoints.first(where: { $0.id == selectedQQMonthID })
            ?? bundle.monthPoints.last
        let monthNumber = selected?.date.map { Calendar.current.component(.month, from: $0) }
            ?? Calendar.current.component(.month, from: Date())
        return VStack(alignment: .leading, spacing: Theme.Spacing.page) {
            Text(selected?.date.map {
                "\(Calendar.current.component(.year, from: $0))年\(Calendar.current.component(.month, from: $0))月"
            } ?? "本月")
                .font(AppFont.font(.subheadline, weight: .semibold, design: .rounded))
                .monospacedDigit()
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text("\(monthNumber)月听歌首数")
                    .font(AppFont.font(.caption, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(selected?.count.map { "\($0)首" } ?? "—")
                    .font(AppFont.font(size: 34, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }
            qqMonthCurve(bundle)
            qqKeywordCard(bundle, selected: selected)
        }
    }

    private func qqMonthCurve(_ bundle: QQOfficialBundle) -> some View {
        let points = bundle.monthPoints
        let maxCount = max(points.compactMap(\.count).max() ?? 0, 1)
        let selectedIndex = points.firstIndex(where: { $0.id == selectedQQMonthID })
            ?? max(points.count - 1, 0)
        return GeometryReader { geo in
            let width = geo.size.width
            let height: CGFloat = 150
            let step = points.count > 1 ? width / CGFloat(points.count - 1) : width
            ZStack(alignment: .topLeading) {
                if points.count > 1 {
                    Path { path in
                        for (index, point) in points.enumerated() {
                            let x = step * CGFloat(index)
                            let y = height - (height - 30) * CGFloat(point.count ?? 0) / CGFloat(maxCount)
                            if index == 0 {
                                path.move(to: CGPoint(x: x, y: y))
                            } else {
                                path.addLine(to: CGPoint(x: x, y: y))
                            }
                        }
                    }
                    .stroke(Self.qqBlue, lineWidth: 2.5)
                }
                ForEach(Array(points.enumerated()), id: \.offset) { index, point in
                    let x = step * CGFloat(index)
                    let y = height - (height - 30) * CGFloat(point.count ?? 0) / CGFloat(maxCount)
                    Circle()
                        .fill(index == selectedIndex ? Self.qqBlue : Color(.secondarySystemBackground))
                        .overlay {
                            Circle().stroke(Self.qqBlue, lineWidth: 2)
                        }
                        .frame(width: index == selectedIndex ? 14 : 10,
                               height: index == selectedIndex ? 14 : 10)
                        .offset(x: x - 7, y: y - 7)
                        .onTapGesture { selectedQQMonthID = point.id }
                    Text(point.label)
                        .font(AppFont.font(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 36)
                        .offset(x: x - 18, y: height + 8)
                }
                if points.indices.contains(selectedIndex) {
                    let point = points[selectedIndex]
                    let x = step * CGFloat(selectedIndex)
                    let y = height - (height - 30) * CGFloat(point.count ?? 0) / CGFloat(maxCount)
                    VStack(spacing: Theme.Spacing.xs) {
                        Text(qqMonthBubbleText(points: points, index: selectedIndex))
                            .font(AppFont.font(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, Theme.Spacing.md)
                            .padding(.vertical, Theme.Spacing.xs)
                            .background { Capsule().fill(Self.qqBlue) }
                        if let top = bundle.monthArtists.first {
                            CachedAsyncImage(
                                url: top.avatarURL?.absoluteString.resizedImageURL(200) ?? top.avatarURL,
                                animated: false) {
                                Circle().fill(Self.qqBlue.opacity(0.18))
                            }
                            .frame(width: 28, height: 28)
                            .clipShape(Circle())
                        }
                    }
                    .offset(x: min(max(x - 36, 0), max(width - 72, 0)), y: max(y - 74, 0))
                }
            }
            .frame(height: height + 30)
        }
        .frame(height: 180)
    }

    private func qqMonthBubbleText(points: [OfficialBarPoint], index: Int) -> String {
        let current = points[index].count ?? 0
        guard index > 0, let previous = points[index - 1].count, previous > 0 else {
            return "\(current)首"
        }
        let percent = (Double(current - previous) / Double(previous) * 100).rounded()
        if percent >= 0 { return "\(current)首 · +\(Int(percent))%" }
        return "\(current)首 · \(Int(percent))%"
    }

    private func qqKeywordCard(
        _ bundle: QQOfficialBundle, selected: OfficialBarPoint?
    ) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(spacing: Theme.Spacing.md) {
                Text("本月关键词")
                    .font(AppFont.font(.subheadline, weight: .semibold))
                Spacer(minLength: Theme.Spacing.none)
                Text("宿主生成")
                    .font(AppFont.font(size: 10))
                    .foregroundStyle(.secondary)
            }
            Text(qqKeywordText(bundle, selected: selected))
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.primary)
                .lineSpacing(4)
        }
        .padding(Theme.Spacing.page)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .fill(Self.qqBlue.opacity(colorScheme == .dark ? 0.16 : 0.10))
        }
    }

    private func qqKeywordText(
        _ bundle: QQOfficialBundle, selected: OfficialBarPoint?
    ) -> String {
        let keywords = qqKeywords(from: bundle.monthTitles)
        let topArtist = bundle.monthArtists.first?.name
        let countText = selected?.count.map { "\($0)首歌" } ?? "这段时光"
        if keywords.count >= 2, let topArtist {
            return "这个月，你反复听见「\(keywords[0])」与「\(keywords[1])」，\(topArtist)陪你走过了\(countText)的时光。"
        }
        if let keyword = keywords.first, let topArtist {
            return "这个月，「\(keyword)」是你的关键词，\(topArtist)陪你走过了\(countText)的时光。"
        }
        if let topArtist {
            return "这个月，\(topArtist)陪你走过了\(countText)的时光。"
        }
        return "这个月，你的听歌足迹正在慢慢长大。"
    }

    private func qqKeywords(from titles: [String]) -> [String] {
        var counts: [String: Int] = [:]
        var order: [String] = []
        for title in titles {
            let letters = Array(title.filter { $0.isLetter })
            guard letters.count >= 2 else { continue }
            for index in 0...(letters.count - 2) {
                let word = String(letters[index...(index + 1)])
                if counts[word] == nil { order.append(word) }
                counts[word, default: 0] += 1
            }
        }
        return order.sorted {
            let left = counts[$0] ?? 0
            let right = counts[$1] ?? 0
            if left != right { return left > right }
            return (order.firstIndex(of: $0) ?? 0) < (order.firstIndex(of: $1) ?? 0)
        }.prefix(4).map { $0 }
    }

    private func qqYear(_ bundle: QQOfficialBundle) -> some View {
        let selected = bundle.years.first(where: { point in
            point.date.map { Calendar.current.component(.year, from: $0) } == selectedQQYear
        }) ?? bundle.years.last
        let selectedYear = selected?.date.map { Calendar.current.component(.year, from: $0) }
        let maxSeconds = max(bundle.years.compactMap(\.seconds).max() ?? 0, 1)
        return VStack(alignment: .leading, spacing: Theme.Spacing.page) {
            periodNav(
                label: selectedYear.map { "\($0)年" } ?? "年度",
                canGoForward: qqYearCanGoForward(bundle, selectedYear: selectedYear),
                onBack: { stepQQYear(bundle, delta: -1) },
                onForward: { stepQQYear(bundle, delta: 1) })
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text("年度听歌时长")
                    .font(AppFont.font(.caption, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(OfficialReportFormat.hoursMinutes(selected?.seconds))
                    .font(AppFont.font(size: 34, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }
            HStack(alignment: .bottom, spacing: Theme.Spacing.md) {
                ForEach(bundle.years) { point in
                    let year = point.date.map { Calendar.current.component(.year, from: $0) }
                    let isSelected = year == selectedYear
                    VStack(spacing: Theme.Spacing.xs) {
                        ZStack {
                            if isSelected {
                                VStack(spacing: Theme.Spacing.xs) {
                                    Text("\(point.count.map(String.init) ?? "—")首")
                                        .font(AppFont.font(size: 11, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, Theme.Spacing.md)
                                        .padding(.vertical, Theme.Spacing.xs)
                                        .background { Capsule().fill(Self.qqBlue) }
                                    qqYearAvatar(bundle, year: year)
                                }
                            }
                        }
                        .frame(height: 62)
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Self.qqBlue.opacity(isSelected ? 1 : 0.55))
                            .frame(height: max(6, 120 * CGFloat(point.seconds ?? 0) / CGFloat(maxSeconds)))
                        Text(point.label)
                            .font(AppFont.font(size: 11, weight: isSelected ? .semibold : .medium, design: .rounded))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { selectedQQYear = year }
                }
            }
            .frame(height: 220, alignment: .bottom)
        }
    }

    private func qqYearAvatar(_ bundle: QQOfficialBundle, year: Int?) -> some View {
        Group {
            if let year, let top = bundle.yearTopArtists[year] {
                CachedAsyncImage(
                    url: top.avatarURL?.absoluteString.resizedImageURL(200) ?? top.avatarURL,
                    animated: false) {
                    Circle().fill(Self.qqBlue.opacity(0.18))
                }
            } else {
                ZStack {
                    Circle().fill(Self.qqBlue.opacity(0.18))
                    Image(systemName: "person.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Self.qqBlue)
                }
            }
        }
        .frame(width: 32, height: 32)
        .clipShape(Circle())
    }

    private func qqYearCanGoForward(_ bundle: QQOfficialBundle, selectedYear: Int?) -> Bool {
        guard let selectedYear else { return false }
        return bundle.years.contains {
            ($0.date.map { Calendar.current.component(.year, from: $0) } ?? 0) > selectedYear
        }
    }

    private func stepQQYear(_ bundle: QQOfficialBundle, delta: Int) {
        let years = bundle.years.compactMap {
            $0.date.map { Calendar.current.component(.year, from: $0) }
        }.sorted()
        guard let current = selectedQQYear ?? years.last,
              let index = years.firstIndex(of: current) else { return }
        let next = index + delta
        guard years.indices.contains(next) else { return }
        selectedQQYear = years[next]
    }
}

// MARK: - Glass capsule

private struct OfficialGlassCapsule: View {
    let titles: [String]
    let selectedIndex: Int
    let height: CGFloat
    let fontSize: CGFloat
    let onSelect: (Int) -> Void

    @State private var drag: CGFloat = 0
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            let count = max(titles.count, 1)
            let segmentWidth = geo.size.width / CGFloat(count)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(colorScheme == .dark ? Color.white : Color.black)
                    .frame(width: segmentWidth - 8, height: height - 8)
                    .offset(x: thumbX(segmentWidth: segmentWidth, totalWidth: geo.size.width))
                HStack(spacing: 0) {
                    ForEach(Array(titles.enumerated()), id: \.offset) { index, title in
                        Button {
                            onSelect(index)
                        } label: {
                            Text(title)
                                .font(AppFont.font(size: fontSize, weight: index == selectedIndex ? .semibold : .medium))
                                .foregroundStyle(textColor(index))
                                .frame(width: segmentWidth, height: height)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(title)
                    }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 10)
                    .onChanged { value in drag = value.translation.width }
                    .onEnded { value in
                        let raw = CGFloat(selectedIndex) + value.translation.width / max(segmentWidth, 1)
                        let nearest = min(max(Int(raw.rounded()), 0), count - 1)
                        onSelect(nearest)
                        withAnimation(Theme.Animation.gated(Theme.Animation.springSnappy, reduceMotion: reduceMotion)) {
                            drag = 0
                        }
                    }
            )
        }
        .frame(height: height)
        .compatGlass(in: Capsule())
    }

    private func thumbX(segmentWidth: CGFloat, totalWidth: CGFloat) -> CGFloat {
        let base = segmentWidth * CGFloat(selectedIndex) + 4
        return min(max(base + drag, 4), totalWidth - segmentWidth + 4)
    }

    private func textColor(_ index: Int) -> Color {
        guard index == selectedIndex else { return Color.primary.opacity(0.72) }
        return colorScheme == .dark ? .black : .white
    }
}
#endif
