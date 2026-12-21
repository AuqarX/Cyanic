import SwiftUI
import WidgetKit

/// 桌面播放器小组件（fix192 v5 改版，用户 2026-12-21 定版）：
/// 小尺寸封面下移 + 进度沿下凹弧描边自走 + 三键定高；
/// 中尺寸图1 横排（左封面右信息、进度无时间）；
/// 大尺寸图2/3/4（上封面、带时间进度、星星真按钮、
/// 底部输出胶囊）；三尺寸背景封面渐隐色、平台来源图标；
/// 锁屏矩形/圆形维持 fix187。点本体深链直达播放页，
/// 按钮走 AppIntent 只控制不打开 App。fix197：前景色按
/// 封面背景亮度自适应（亮底深字、暗底浅字，四尺寸统一）。
struct NowPlayingHomeWidget: Widget {
    /// iOS 27 起 iPhone 亦有 extra-large portrait 家族
    /// （部署目标 26.0，符号须可用性门控）。fix196：
    /// 主屏家族按尺寸序连续声明（小/中/大/超大/超大竖版），
    /// 锁屏家族殿后；超大横版（iPad）一并声明、视图走
    /// 中尺寸横排布局，避免图库超大页缺位。
    static var families: [WidgetFamily] {
        var result: [WidgetFamily] = [.systemSmall, .systemMedium, .systemLarge,
                                      .systemExtraLarge]
        if #available(iOS 27, *) {
            result.append(.systemExtraLargePortrait)
        }
        result.append(.accessoryCircular)
        result.append(.accessoryRectangular)
        return result
    }

    /// 图库注册诊断串（fix196）：扩展探针带上运行时
    /// 家族清单，真机日志可核超大竖版是否真注册。
    static var familiesProbeText: String {
        families.map { String($0.rawValue) }.joined(separator: "+")
    }

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: NowPlayingWidgetStore.kind,
                            provider: NowPlayingProvider()) { entry in
            NowPlayingWidgetView(entry: entry)
        }
        .configurationDisplayName("正在播放")
        .description("封面、歌名与播放控制")
        .supportedFamilies(Self.families)
        .contentMarginsDisabled()
    }
}

struct NowPlayingEntry: TimelineEntry {
    let date: Date
    let state: NowPlayingWidgetState?
    let artworkData: Data?
    /// 前景取深色（fix197）：封面背景偏亮时为 true，
    /// 视图据此在深/浅前景间切换（见 provider 判定）。
    let prefersDarkForeground: Bool
}

struct NowPlayingProvider: TimelineProvider {
    func placeholder(in context: Context) -> NowPlayingEntry {
        NowPlayingEntry(date: Date(), state: nil, artworkData: nil,
                        prefersDarkForeground: false)
    }

    func getSnapshot(in context: Context,
                     completion: @escaping (NowPlayingEntry) -> Void) {
        completion(loadEntry())
    }

    func getTimeline(in context: Context,
                     completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        NowPlayingWidgetStore.noteBatteryWidgetRefresh()
        let entry = loadEntry()
        // fix201：进度条/时间文本/弧形进度全部由
        // timerInterval 系统驱动（见 progressBar 与
        // ArcProgressStyle），不再逐秒排 entry（逐秒 entry
        // 每秒整视图重渲染与 timerInterval 双驱动致跑秒
        // 卡顿跳秒）。fix221：自走以状态新鲜度为门——
        // App 被划掉后台后心跳停止，旧单 entry 会按
        // timerInterval 一路自走到曲终、进度假跑（用户
        // 2026-12-21 23:21 实测）。时域收紧到新鲜度截止
        // 时刻：预置一枚截止时刻的暂停 entry（进度冻结
        // 在截止投影位置），policy 同刻重读；App 存活时
        // 心跳已推进 updatedEpoch，重读续上自走；App 已
        // 死时 loadEntry 已把状态冻结为暂停渲染，落下方
        // 15 分钟兜底（App 重启发布即主动 reload，不等
        // 兜底）。切歌/暂停/seek 仍由 app 侧签名变化主动
        // reloadTimelines，不靠本 policy。
        if let state = entry.state, state.isPlaying {
            let deadline = state.freshnessDeadline
            if deadline > entry.date.addingTimeInterval(5) {
                let pausedEntry = NowPlayingEntry(
                    date: deadline,
                    state: state.frozenPaused(at: deadline),
                    artworkData: entry.artworkData,
                    prefersDarkForeground: entry.prefersDarkForeground)
                completion(Timeline(entries: [entry, pausedEntry],
                                    policy: .after(deadline)))
            } else {
                // 新鲜但截止已临近（曲终宽限刚过、心跳仍
                // 在窗内）：30 秒后重读再判，不预置暂停
                // entry 免误闪。
                completion(Timeline(
                    entries: [entry],
                    policy: .after(entry.date.addingTimeInterval(30))))
            }
            return
        }
        let policy: TimelineReloadPolicy = .after(Date().addingTimeInterval(900))
        completion(Timeline(entries: [entry], policy: policy))
    }

    private func loadEntry() -> NowPlayingEntry {
        let rawState = NowPlayingWidgetStore.loadState()
        NowPlayingWidgetStore.writeProbe(
            state: rawState,
            families: NowPlayingHomeWidget.familiesProbeText)
        let artworkData = NowPlayingWidgetStore.loadArtworkData()
        let now = Date()
        // fix221：过期状态（App 已被划掉后台、心跳停止）
        // 冻结为暂停渲染——进度停在最后心跳时刻的投影
        // 位置、播放键显示播放字形，不再按 timerInterval
        // 假跑。探针写原始状态，日志可核判定。
        let state: NowPlayingWidgetState? = rawState.map { loaded -> NowPlayingWidgetState in
            loaded.isStale(at: now)
                ? loaded.frozenPaused(at: loaded.updatedDate)
                : loaded
        }
        return NowPlayingEntry(
            date: now,
            state: state,
            artworkData: artworkData,
            prefersDarkForeground: Self.resolvePrefersDarkForeground(
                state: state, artworkData: artworkData))
    }

    /// 前景配色迟滞存储键（fix197）：按封面指纹记住上次
    /// 决策，亮度落在阈值迟滞带内时沿用，避免封面字节
    /// 微变时前景黑白翻转。
    private static let foregroundSchemeKey = "widget.foregroundScheme.v1"

    /// 按封面平均亮度决定前景取深色还是浅色（fix197）：
    /// 背景为封面模糊 + 渐变罩，文字区罩层约 0.45，
    /// 有效亮度 = 平均亮度 × 0.55；> 0.45 判亮底走深色
    /// 前景 + 浅色罩，否则浅色前景 + 深色罩。阈值 ±0.06
    /// 为迟滞带：同指纹已有决策时沿用。无封面走浅色
    /// 前景（默认深色渐变底）。
    private static func resolvePrefersDarkForeground(
        state: NowPlayingWidgetState?, artworkData: Data?) -> Bool {
        guard let luminance = averageLuminance(of: artworkData) else {
            return false
        }
        let effective = luminance * 0.55
        let threshold = 0.45
        let fingerprint = state?.artworkFingerprint ?? ""
        let defaults = NowPlayingWidgetStore.sharedDefaults
        if !fingerprint.isEmpty, abs(effective - threshold) <= 0.06,
           let stored = defaults?.string(forKey: foregroundSchemeKey) {
            let parts = stored.split(separator: "|", maxSplits: 1)
            if parts.count == 2, String(parts[0]) == fingerprint {
                return String(parts[1]) == "darkText"
            }
        }
        let dark = effective > threshold
        if !fingerprint.isEmpty {
            defaults?.set(fingerprint + "|" + (dark ? "darkText" : "lightText"),
                          forKey: foregroundSchemeKey)
        }
        return dark
    }

    /// 封面平均感知亮度（0...1，gamma 空间加权）：
    /// 1×1 缩放取均值，扩展进程内开销可忽略。
    private static func averageLuminance(of data: Data?) -> Double? {
        guard let data, let image = UIImage(data: data),
              let cgImage = image.cgImage else {
            return nil
        }
        NowPlayingWidgetStore.noteBatteryWidgetDecode()
        var pixel: [UInt8] = [0, 0, 0, 0]
        guard let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let red = Double(pixel[0]) / 255
        let green = Double(pixel[1]) / 255
        let blue = Double(pixel[2]) / 255
        return 0.2126 * red + 0.7152 * green + 0.0722 * blue
    }
}

struct NowPlayingWidgetView: View {
    let entry: NowPlayingEntry
    @Environment(\.widgetFamily) private var family

    private var artwork: UIImage? {
        entry.artworkData.flatMap(UIImage.init(data:))
    }

    /// 前景主色（fix197）：按封面背景亮度自适应——亮底
    /// 深色字、暗底浅色字；次级元素同色系降透明度，
    /// 四尺寸统一取此色，不再写死白色（超大歌名曾漏设
    /// 前景落系统 .primary 黑字压深色底不可读）。
    private var fg: Color {
        entry.prefersDarkForeground ? .black : .white
    }

    /// iOS 27 extra-large portrait（部署目标 26.0，
    /// 符号引用须可用性门控）。
    private var isExtraLargePortrait: Bool {
        if #available(iOS 27, *) {
            return family == .systemExtraLargePortrait
        }
        return false
    }

    var body: some View {
        Group {
            if isExtraLargePortrait {
                extraLargeView
            } else {
                switch family {
                case .systemSmall:
                    smallView
                case .systemMedium:
                    mediumView
                case .systemLarge:
                    largeView
                case .systemExtraLarge:
                    // iPad 超大横版：横排布局自适应宽高。
                    mediumView
                case .accessoryRectangular:
                    accessoryRectangularView
                case .accessoryCircular:
                    accessoryCircularView
                default:
                    smallView
                }
            }
        }
        .widgetURL(URL(string: "cyanic://nowplaying"))
    }

    // MARK: - 小尺寸（v5：封面下移露渐隐色带、进度沿下凹弧
    // 描边、三键定高 y 恒定、歌名右上平台图标）

    private var smallView: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                // fix196：封面贴顶铺满（删顶部留白带），
                // 定高行合计 82pt（20+14+44+4），封面吃
                // 剩余高度，三键锚底 y 恒定不随状态跳。
                arcCover(width: geo.size.width,
                         height: max(geo.size.height - 82, 40))
                if let state = entry.state {
                    // 平台图标在下凹弧下方区域的右侧
                    // （fix196，用户定版位），歌名居中不带图标。
                    ZStack(alignment: .topTrailing) {
                        VStack(spacing: 0) {
                            Text(verbatim: state.title)
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(1)
                                .foregroundStyle(fg)
                                .frame(height: 20)
                                .frame(maxWidth: .infinity)
                                .padding(.horizontal, 30)
                            Text(verbatim: state.artist)
                                .font(.system(size: 11))
                                .lineLimit(1)
                                .foregroundStyle(fg.opacity(0.75))
                                .frame(height: 14)
                                .padding(.horizontal, 10)
                            Spacer(minLength: 0)
                            controlsRow(playSize: 21, skipSize: 15, spacing: -7)
                                .frame(height: 44)
                            Color.clear.frame(height: 4)
                        }
                        if let platform = state.platform {
                            platformIcon(platform, size: 16)
                                .padding(.top, 2)
                                .padding(.trailing, 10)
                        }
                    }
                } else {
                    Spacer(minLength: 0)
                    emptyText
                    Spacer(minLength: 0)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .containerBackground(for: .widget) { coverWashBackground }
    }

    /// 上半整块真封面：定宽定高铺满（含顶部圆角由
    /// 系统小组件外形裁剪），底部下凹弧形收边；进度
    /// 沿同一弧线描边（fix192 删独立进度条）。
    private func arcCover(width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            artworkImage
                .frame(width: width, height: height)
                .clipped()
                .clipShape(CoverArcShape(dip: 11.5))
            if let state = entry.state {
                if let range = state.progressRange {
                    // fix201：弧形进度改系统驱动——自定义
                    // ProgressViewStyle 接收 timerInterval 的
                    // fractionCompleted 逐秒更新，不靠逐秒
                    // entry 重渲染（与进度条/时间文本同源，
                    // 三者同拍）。
                    ProgressView(timerInterval: range, countsDown: false) {
                        EmptyView()
                    } currentValueLabel: {
                        EmptyView()
                    }
                    .progressViewStyle(ArcProgressStyle(dip: 11.5, tint: fg))
                    .frame(width: width, height: height)
                } else {
                    CoverArcProgressShape(dip: 11.5)
                        .stroke(fg.opacity(0.30),
                                style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
                        .frame(width: width, height: height)
                    CoverArcProgressShape(dip: 11.5)
                        .trim(from: 0, to: state.fraction(at: entry.date))
                        .stroke(fg,
                                style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
                        .frame(width: width, height: height)
                }
            }
        }
        .frame(width: width, height: height)
    }

    // MARK: - 中尺寸（v5 图1 横排：左方形封面、右歌名歌手、
    // 右上平台图标、三键居中、底部进度无时间）

    /// 中尺寸封面边长：126pt 上限，小屏（高 148）按
    /// 高度收缩不裁切。
    private func mediumCoverSide(height: CGFloat) -> CGFloat {
        min(126, max(height - 28, 80))
    }

    /// 中尺寸三键间距：右区宽内 44×3 命中区不溢出。
    private func mediumKeySpacing(width: CGFloat, height: CGFloat) -> CGFloat {
        let column = width - 28 - 14 - mediumCoverSide(height: height)
        return min(12, max(2, (column - 132) / 2))
    }

    private var mediumView: some View {
        GeometryReader { geo in
            HStack(spacing: 14) {
                artworkImage
                    .frame(width: mediumCoverSide(height: geo.size.height),
                           height: mediumCoverSide(height: geo.size.height))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 0) {
                    if let state = entry.state {
                        titleRow(state: state, titleSize: 17, iconSize: 25)
                            .frame(height: 24)
                        Text(verbatim: state.artist)
                            .font(.system(size: 13))
                            .lineLimit(1)
                            .foregroundStyle(fg.opacity(0.75))
                            .frame(height: 18)
                        Spacer(minLength: 0)
                        controlsRow(playSize: 26, skipSize: 19,
                                    spacing: mediumKeySpacing(width: geo.size.width,
                                                              height: geo.size.height))
                            .frame(height: 44)
                            .frame(maxWidth: .infinity)
                        progressBar(state: state)
                            .frame(height: 5)
                            .padding(.top, 4)
                    } else {
                        emptyText
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: .leading)
            }
            .padding(14)
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .containerBackground(for: .widget) { coverWashBackground }
    }

    // MARK: - 大尺寸（v5 图2/3/4：上封面、歌名行右端平台
    // 图标、带时间进度、星星真按钮+三键、底部输出胶囊）

    private var largeView: some View {
        largeLayout
    }

    // MARK: - 超大尺寸（iOS 27 extra-large portrait，按
    // 2026-12-21 新参考图：大封面、歌名、歌手+专辑副行、
    // 音浪位换平台图标、进度带时间、星星+三键、音量条、
    // 底部输出胶囊；背景封面渐隐色与三尺寸统一）

    /// 超大封面边长：宽定高，定高行合计约 264pt 时
    /// 封面吃剩余高度（画布约 338×700 时 ≈310pt）。
    private func extraLargeCoverSide(width: CGFloat, height: CGFloat) -> CGFloat {
        min(width - 36, max(height - 264, 160))
    }

    private var extraLargeView: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                Color.clear.frame(height: 18)
                artworkImage
                    .frame(width: extraLargeCoverSide(width: geo.size.width,
                                                      height: geo.size.height),
                           height: extraLargeCoverSide(width: geo.size.width,
                                                       height: geo.size.height))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                if let state = entry.state {
                    Text(verbatim: state.title)
                        .font(.system(size: 21, weight: .semibold))
                        .lineLimit(1)
                        .foregroundStyle(fg)
                        .frame(height: 30)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 18)
                        .padding(.top, 12)
                    HStack(spacing: 8) {
                        Text(verbatim: state.artist)
                            .font(.system(size: 15))
                            .lineLimit(1)
                            .foregroundStyle(fg.opacity(0.85))
                        if !state.album.isEmpty {
                            Text(verbatim: state.album)
                                .font(.system(size: 15))
                                .lineLimit(1)
                                .foregroundStyle(fg.opacity(0.55))
                        }
                        Spacer(minLength: 0)
                        if let platform = state.platform {
                            platformIcon(platform, size: 22)
                        }
                    }
                    .frame(height: 22)
                    .padding(.horizontal, 18)
                    progressBar(state: state)
                        .frame(height: 5)
                        .padding(.horizontal, 18)
                        .padding(.top, 10)
                    timeLabels(state: state)
                        .padding(.horizontal, 18)
                        .padding(.top, 4)
                    HStack(spacing: 0) {
                        favoriteButton(state: state)
                        Spacer(minLength: 0)
                        controlsRow(playSize: 34, skipSize: 24, spacing: 30)
                        Spacer(minLength: 0)
                        Color.clear.frame(width: 44, height: 44)
                    }
                    .frame(height: 52)
                    .padding(.horizontal, 18)
                    .padding(.top, 6)
                    volumeBar(state: state)
                        .padding(.horizontal, 18)
                        .padding(.top, 8)
                    Spacer(minLength: 0)
                    routePill(state: state)
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 14)
                } else {
                    Spacer(minLength: 0)
                    emptyText
                    Spacer(minLength: 0)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .containerBackground(for: .widget) { coverWashBackground }
    }

    /// 进度时间行（fix196 单一时间源）：已播左、-剩余右，
    /// 分列进度条下方，两端与进度条两端同宽贴齐
    /// （fix198 右端段落右对齐，见 remainingText）。
    /// 播放中走系统 timerInterval 文本
    /// 自走（不靠逐秒 entry 重渲染、无双写闪烁），暂停
    /// 或时长未知时静态文本；等宽数字 + 定宽框防跳动。
    private func timeLabels(state: NowPlayingWidgetState) -> some View {
        HStack(spacing: 0) {
            elapsedText(state: state)
                .frame(width: 52, alignment: .leading)
            Spacer(minLength: 0)
            remainingText(state: state)
                .frame(width: 58, alignment: .trailing)
        }
        .font(.system(size: 12).monospacedDigit())
        .foregroundStyle(fg.opacity(0.75))
        .frame(height: 15)
    }

    @ViewBuilder
    private func elapsedText(state: NowPlayingWidgetState) -> some View {
        if let range = state.progressRange {
            Text(timerInterval: range, countsDown: false, showsHours: false)
        } else {
            Text(verbatim: Self.timeText(state.elapsedSeconds(at: entry.date)))
        }
    }

    /// 剩余时间（fix198）：单段拼接文本 + 段落右对齐。
    /// timerInterval 文本视图会被撑到框宽、字形在框内
    /// 靠左，frame 的 trailing 对齐贴不到字形右缘
    /// （真机量测右缘比进度条右端内收约 25pt）；拼接成
    /// 一段后段落右对齐使字形右缘贴框右缘，负号与
    /// 数字同段不脱节。
    @ViewBuilder
    private func remainingText(state: NowPlayingWidgetState) -> some View {
        if let range = state.progressRange {
            (Text(verbatim: "-")
                + Text(timerInterval: range, countsDown: true, showsHours: false))
                .multilineTextAlignment(.trailing)
        } else {
            Text(verbatim: "-" + Self.timeText(
                max(state.duration - state.elapsedSeconds(at: entry.date), 0)))
                .multilineTextAlignment(.trailing)
        }
    }

    /// 显示型音量条（fix192 能力缺口：主屏小组件可交互
    /// 控件只有 Button/Toggle，滑杆只在控制中心控件；
    /// 此处只显示系统音量，不可拖。两案见报告。）
    private func volumeBar(state: NowPlayingWidgetState) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "speaker.fill")
                .font(.system(size: 12))
                .foregroundStyle(fg.opacity(0.8))
            GeometryReader { bar in
                ZStack(alignment: .leading) {
                    Capsule().fill(fg.opacity(0.30))
                    Capsule().fill(fg)
                        .frame(width: bar.size.width * CGFloat(min(max(state.volume, 0), 1)))
                }
            }
            .frame(height: 5)
            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 12))
                .foregroundStyle(fg.opacity(0.8))
        }
        .frame(height: 20)
    }

    /// 大尺寸封面边长（fix196）：去 195pt 死上限，按
    /// 画布宽高自适应——宽内留 18pt 边距，高内扣定高行
    /// 合计 171pt（顶12+距8+歌名22+副行15+距4+进度5+
    /// 距3+时间15+控件48+距4+胶囊25+底10），封面吃
    /// 剩余高度保持方形。
    private func largeCoverSide(width: CGFloat, height: CGFloat) -> CGFloat {
        min(width - 36, max(height - 171, 150))
    }

    private var largeLayout: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                artworkImage
                    .frame(width: largeCoverSide(width: geo.size.width,
                                                 height: geo.size.height),
                           height: largeCoverSide(width: geo.size.width,
                                                  height: geo.size.height))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .padding(.top, 12)
                if let state = entry.state {
                    VStack(alignment: .leading, spacing: 0) {
                        titleRow(state: state, titleSize: 19, iconSize: 22)
                            .frame(height: 22)
                        Text(verbatim: subtitleLine(state: state))
                            .font(.system(size: 13))
                            .lineLimit(1)
                            .foregroundStyle(fg.opacity(0.75))
                            .frame(height: 15)
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    Spacer(minLength: 4)
                    VStack(spacing: 0) {
                        progressBar(state: state)
                            .frame(height: 5)
                        timeLabels(state: state)
                            .padding(.top, 3)
                        HStack(spacing: 0) {
                            favoriteButton(state: state)
                            Spacer(minLength: 0)
                            controlsRow(playSize: 30, skipSize: 21, spacing: 30)
                            Spacer(minLength: 0)
                            Color.clear.frame(width: 44, height: 44)
                        }
                        .frame(height: 48)
                    }
                    .padding(.horizontal, 18)
                    Spacer(minLength: 4)
                    routePill(state: state)
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 10)
                } else {
                    Spacer(minLength: 0)
                    emptyText
                    Spacer(minLength: 0)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .containerBackground(for: .widget) { coverWashBackground }
    }

    private func subtitleLine(state: NowPlayingWidgetState) -> String {
        if state.album.isEmpty {
            return state.artist
        }
        return "\(state.artist) — \(state.album)"
    }

    /// 输出胶囊（fix192）：随系统音频路由变，点按走
    /// widgetURL 进 App（系统不允许小组件弹输出选择器）。
    private func routePill(state: NowPlayingWidgetState) -> some View {
        HStack(spacing: 5) {
            Image(systemName: routeSymbol(state.routeKind))
                .font(.system(size: 11, weight: .medium))
            Text(verbatim: state.routeName)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(fg.opacity(0.9))
        .padding(.horizontal, 12)
        .frame(height: 25)
        .background(Capsule().fill(fg.opacity(0.16)))
    }

    private func routeSymbol(_ kind: String) -> String {
        switch kind {
        case "airplay": return "airplayaudio"
        case "bluetooth": return "wave.3.right.circle"
        case "headphones": return "headphones"
        case "speaker": return "iphone"
        default: return "speaker.wave.2.fill"
        }
    }

    /// 星星收藏真按钮（fix192）：点按切换收藏，
    /// 实心=已收藏、空心=未收藏。
    private func favoriteButton(state: NowPlayingWidgetState) -> some View {
        Button(intent: ToggleFavoriteWidgetIntent()) {
            Image(systemName: state.isFavorite ? "star.fill" : "star")
                .font(.system(size: 19, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(fg)
    }

    // MARK: - 锁屏（维持 fix187）

    private var accessoryRectangularView: some View {
        HStack(spacing: 8) {
            artworkImage
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: entry.state?.title ?? "Cyanic")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(verbatim: entry.state?.artist ?? "暂无播放")
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            playPauseButton(size: 17)
        }
        .containerBackground(for: .widget) { Color.clear }
    }

    private var accessoryCircularView: some View {
        ZStack {
            artworkImage
                .clipShape(Circle())
            playPauseButton(size: 15)
                .padding(7)
                .background(Circle().fill(Color.black.opacity(0.45)))
        }
        .containerBackground(for: .widget) { Color.clear }
    }

    // MARK: - 共用件

    @ViewBuilder
    private var artworkImage: some View {
        if let artwork {
            Image(uiImage: artwork)
                .resizable()
                .scaledToFill()
        } else {
            ZStack {
                LinearGradient(colors: [Color(red: 0.23, green: 0.33, blue: 0.49),
                                        Color(red: 0.36, green: 0.23, blue: 0.43)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "music.note")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(fg.opacity(0.85))
            }
        }
    }

    /// 背景取封面渐隐色：封面重模糊铺底 + 渐变罩
    /// （fix197 罩色随前景方案：浅色前景压暗罩、深色
    /// 前景提亮罩，保证文字对比度）。
    private var coverWashBackground: some View {
        ZStack {
            if let artwork {
                Image(uiImage: artwork)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 26)
                    .clipped()
            } else {
                LinearGradient(colors: [Color(red: 0.16, green: 0.20, blue: 0.30),
                                        Color(red: 0.24, green: 0.16, blue: 0.30)],
                               startPoint: .top, endPoint: .bottom)
            }
            LinearGradient(
                colors: entry.prefersDarkForeground
                    ? [.white.opacity(0.18), .white.opacity(0.52)]
                    : [.black.opacity(0.18), .black.opacity(0.52)],
                startPoint: .top, endPoint: .bottom)
        }
    }

    private var emptyText: some View {
        VStack(spacing: 3) {
            Text(verbatim: "Cyanic")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(fg)
            Text(verbatim: "暂无播放")
                .font(.system(size: 11))
                .foregroundStyle(fg.opacity(0.7))
            // fix191：共享组终局诊断小字——容器不可用时空态
            // 自带处置提示，用户截图即可回传证据；真空态
            // （共享链通、无播放）不显示。
            if NowPlayingWidgetStore.terminalState != .ok {
                Text(verbatim: NowPlayingWidgetStore.terminalState.shortGuidance)
                    .font(.system(size: 9))
                    .lineLimit(3)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(fg.opacity(0.55))
            }
        }
    }

    /// 歌名行 + 平台来源图标（fix192）：左对齐、图标在
    /// 行右端（中/大尺寸用；小尺寸图标在弧下右侧单独
    /// 定位，fix196）。本地/LX 无平台归属时不显示图标。
    private func titleRow(state: NowPlayingWidgetState,
                          titleSize: CGFloat, iconSize: CGFloat) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: state.title)
                .font(.system(size: titleSize, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(fg)
            Spacer(minLength: 0)
            if let platform = state.platform {
                platformIcon(platform, size: iconSize)
            }
        }
    }

    /// 平台字形模板图（与 App 内 PlatformGlyph 同源 asset，
    /// 扩展包内自带一份）：品牌色圆底 + 白字形，纯标识
    /// 不占命中区。
    private func platformIcon(_ platform: String, size: CGFloat) -> some View {
        ZStack {
            Circle().fill(platformDiscColor(platform))
            if let assetName = platformAssetName(platform) {
                Image(assetName)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size * 0.68, height: size * 0.68)
                    .foregroundStyle(.white)
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func platformAssetName(_ platform: String) -> String? {
        switch platform {
        case "wy": return "PlatformGlyphWy"
        case "tx": return "PlatformGlyphTx"
        case "kg": return "PlatformGlyphKg"
        case "kw": return "PlatformGlyphKw"
        default: return nil
        }
    }

    private func platformDiscColor(_ platform: String) -> Color {
        switch platform {
        case "wy": return Color(red: 0.90, green: 0.10, blue: 0.20)
        case "tx": return Color(red: 0.19, green: 0.76, blue: 0.49)
        case "kg": return Color(red: 0.20, green: 0.55, blue: 0.95)
        case "kw": return Color(red: 0.98, green: 0.65, blue: 0.10)
        default: return Color.white.opacity(0.25)
        }
    }

    /// 进度条（fix196）：timerInterval 自走但标签双空——
    /// 默认 currentValueLabel 会自带一份已播时间文本，
    /// 与时间行叠成双写闪烁（179 真机视频实证），
    /// 时间只由 timeLabels 单一来源呈现。
    @ViewBuilder
    private func progressBar(state: NowPlayingWidgetState) -> some View {
        if let range = state.progressRange {
            ProgressView(timerInterval: range, countsDown: false) {
                EmptyView()
            } currentValueLabel: {
                EmptyView()
            }
            .tint(fg)
        } else {
            ProgressView(value: state.progressFraction)
                .tint(fg)
        }
    }

    private static func timeText(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// 三键（fix192）：每键 44×44 命中区定高，播放/暂停
    /// 切换只换字形不重排，y 坐标恒定。
    private func controlsRow(playSize: CGFloat, skipSize: CGFloat,
                             spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            Button(intent: PreviousTrackWidgetIntent()) {
                Image(systemName: "backward.fill")
                    .font(.system(size: skipSize, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(fg)
            playPauseButton(size: playSize)
            Button(intent: NextTrackWidgetIntent()) {
                Image(systemName: "forward.fill")
                    .font(.system(size: skipSize, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(fg)
        }
    }

    private func playPauseButton(size: CGFloat) -> some View {
        Button(intent: TogglePlayPauseWidgetIntent()) {
            Image(systemName: entry.state?.isPlaying == true ? "pause.fill" : "play.fill")
                .font(.system(size: size, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(fg)
    }
}

/// 封面底部下凹弧形收边：两侧上抬、中央下探（fix188 参考图形态）。
struct CoverArcShape: Shape {
    var dip: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - dip))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - dip),
                          control: CGPoint(x: rect.midX, y: rect.maxY + dip))
        path.closeSubpath()
        return path
    }
}

/// 下凹弧进度线（fix192）：与 CoverArcShape 底边同一条
/// 二次曲线，左→右描边，trim 按进度分数裁剪。
struct CoverArcProgressShape: Shape {
    var dip: CGFloat

    func path(in rect: CGRect) -> Path {
        let inset: CGFloat = 1.2
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + inset, y: rect.maxY - dip))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - inset, y: rect.maxY - dip),
                          control: CGPoint(x: rect.midX, y: rect.maxY + dip))
        return path
    }
}

/// 弧形进度样式（fix201）：播放中由 ProgressView 的
/// timerInterval 逐秒驱动 fractionCompleted，弧线与
/// 进度条/时间文本同源同拍，不再靠逐秒 timeline entry
/// 整视图重渲染。底轨与前景描边与暂停态静态形态一致。
struct ArcProgressStyle: ProgressViewStyle {
    var dip: CGFloat
    var tint: Color

    func makeBody(configuration: Configuration) -> some View {
        ZStack {
            CoverArcProgressShape(dip: dip)
                .stroke(tint.opacity(0.30),
                        style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
            CoverArcProgressShape(dip: dip)
                .trim(from: 0, to: configuration.fractionCompleted ?? 0)
                .stroke(tint,
                        style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
        }
    }
}
