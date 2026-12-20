import SwiftUI
import WidgetKit

/// 桌面播放器小组件（fix187 D 混合版，fix188 小尺寸只改封面）：
/// 小尺寸上半真封面整块铺满、底部下凹弧形收边，歌名/歌手居中、
/// 细进度条自走、底部三键；中尺寸全幅真封面沉浸 + 自走进度；
/// 大尺寸沉浸区 + 信息区 + 「下一首」一行；锁屏矩形/圆形。
/// 点本体深链直达播放页，按钮走 AudioPlaybackIntent 只控制不打开 App。
struct NowPlayingHomeWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: NowPlayingWidgetStore.kind,
                            provider: NowPlayingProvider()) { entry in
            NowPlayingWidgetView(entry: entry)
        }
        .configurationDisplayName("正在播放")
        .description("封面、歌名与播放控制")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge,
                            .accessoryRectangular, .accessoryCircular])
        .contentMarginsDisabled()
    }
}

struct NowPlayingEntry: TimelineEntry {
    let date: Date
    let state: NowPlayingWidgetState?
    let artworkData: Data?
}

struct NowPlayingProvider: TimelineProvider {
    func placeholder(in context: Context) -> NowPlayingEntry {
        NowPlayingEntry(date: Date(), state: nil, artworkData: nil)
    }

    func getSnapshot(in context: Context,
                     completion: @escaping (NowPlayingEntry) -> Void) {
        completion(loadEntry())
    }

    func getTimeline(in context: Context,
                     completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        let entry = loadEntry()
        var entries = [entry]
        // 非播放态 15 分钟兜底重读：App 侧 reload 万一丢失，
        // 小组件不至于永久停在空态。播放中在预计曲末排一个
        // entry 兜底刷新；进度靠 timerInterval 自外推。
        var policy: TimelineReloadPolicy = .after(Date().addingTimeInterval(900))
        if let state = entry.state, let range = state.progressRange,
           range.upperBound > Date() {
            entries.append(NowPlayingEntry(date: range.upperBound,
                                           state: state, artworkData: entry.artworkData))
            policy = .atEnd
        }
        completion(Timeline(entries: entries, policy: policy))
    }

    private func loadEntry() -> NowPlayingEntry {
        let state = NowPlayingWidgetStore.loadState()
        NowPlayingWidgetStore.writeProbe(state: state)
        return NowPlayingEntry(date: Date(),
                               state: state,
                               artworkData: NowPlayingWidgetStore.loadArtworkData())
    }
}

struct NowPlayingWidgetView: View {
    let entry: NowPlayingEntry
    @Environment(\.widgetFamily) private var family

    private var artwork: UIImage? {
        entry.artworkData.flatMap(UIImage.init(data:))
    }

    var body: some View {
        Group {
            switch family {
            case .systemSmall:
                smallView
            case .systemMedium:
                mediumView
            case .systemLarge:
                largeView
            case .accessoryRectangular:
                accessoryRectangularView
            case .accessoryCircular:
                accessoryCircularView
            default:
                smallView
            }
        }
        .widgetURL(URL(string: "cyanic://nowplaying"))
    }

    // MARK: - 小尺寸（fix188 只改封面：上半整块真封面 + 下凹弧形收边，
    // 歌名/歌手居中、细进度条自走、底部三键维持 fix187）

    private var smallView: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                arcCover(height: geo.size.height * 0.44)
                VStack(spacing: 3) {
                    if let state = entry.state {
                        Text(verbatim: state.title)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .foregroundStyle(.white)
                        Text(verbatim: state.artist)
                            .font(.system(size: 11))
                            .lineLimit(1)
                            .foregroundStyle(.white.opacity(0.75))
                        progressBar(state: state)
                            .padding(.horizontal, 14)
                            .padding(.top, 2)
                        controlsRow(playSize: 21, skipSize: 15, spacing: 17)
                            .padding(.top, 1)
                    } else {
                        emptyText
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 10)
                .padding(.top, 5)
                .padding(.bottom, 6)
            }
        }
        .containerBackground(for: .widget) { coverWashBackground }
    }

    /// 上半整块真封面：铺满宽度，底部下凹弧形收边（参考图形态）。
    private func arcCover(height: CGFloat) -> some View {
        artworkImage
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .clipShape(CoverArcShape(dip: 13))
    }

    // MARK: - 中尺寸（全幅真封面沉浸 + 底部压暗 + 自走进度 + 三键）

    private var mediumView: some View {
        VStack(alignment: .leading, spacing: 6) {
            Spacer()
            if let state = entry.state {
                Text(verbatim: state.title)
                    .font(.system(size: 16, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(.white)
                Text(verbatim: state.artist)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .foregroundStyle(.white.opacity(0.8))
                progressBar(state: state)
                HStack {
                    timeLabels(state: state)
                    Spacer()
                    controlsRow(playSize: 24, skipSize: 17, spacing: 20)
                }
            } else {
                emptyText
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(14)
        .containerBackground(for: .widget) { immersiveBackground }
    }

    // MARK: - 大尺寸（沉浸区 + 信息区 + 下一首一行）

    private var largeView: some View {
        VStack(spacing: 0) {
            artworkImage
                .frame(maxWidth: .infinity)
                .frame(height: 178)
                .clipped()
            VStack(alignment: .leading, spacing: 6) {
                if let state = entry.state {
                    Text(verbatim: state.title)
                        .font(.system(size: 17, weight: .semibold))
                        .lineLimit(1)
                        .foregroundStyle(.white)
                    Text(verbatim: state.artist)
                        .font(.system(size: 13))
                        .lineLimit(1)
                        .foregroundStyle(.white.opacity(0.8))
                    if !state.album.isEmpty {
                        Text(verbatim: state.album)
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    progressBar(state: state)
                    HStack {
                        timeLabels(state: state)
                        Spacer()
                        controlsRow(playSize: 27, skipSize: 19, spacing: 24)
                    }
                    if let nextTitle = state.nextTitle {
                        Text(verbatim: nextLine(title: nextTitle,
                                                artist: state.nextArtist))
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .foregroundStyle(.white.opacity(0.65))
                    }
                } else {
                    emptyText
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            Spacer(minLength: 0)
        }
        .containerBackground(for: .widget) { coverWashBackground }
    }

    private func nextLine(title: String, artist: String?) -> String {
        if let artist, !artist.isEmpty {
            return "下一首：\(title) — \(artist)"
        }
        return "下一首：\(title)"
    }

    // MARK: - 锁屏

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
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
    }

    /// 下半背景取封面渐隐色：封面重模糊铺底 + 下压暗渐变。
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
            LinearGradient(colors: [.black.opacity(0.18), .black.opacity(0.52)],
                           startPoint: .top, endPoint: .bottom)
        }
    }

    /// 中尺寸全幅真封面 + 底部压暗（亮色封面字可读）。
    private var immersiveBackground: some View {
        ZStack {
            artworkImage
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            LinearGradient(colors: [.black.opacity(0.05), .black.opacity(0.62)],
                           startPoint: .center, endPoint: .bottom)
        }
    }

    private var emptyText: some View {
        VStack(spacing: 3) {
            Text(verbatim: "Cyanic")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
            Text(verbatim: "暂无播放")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.7))
            // fix191：共享组终局诊断小字——容器不可用时空态
            // 自带处置提示，用户截图即可回传证据；真空态
            // （共享链通、无播放）不显示。
            if NowPlayingWidgetStore.terminalState != .ok {
                Text(verbatim: NowPlayingWidgetStore.terminalState.shortGuidance)
                    .font(.system(size: 9))
                    .lineLimit(3)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
    }

    @ViewBuilder
    private func progressBar(state: NowPlayingWidgetState) -> some View {
        if let range = state.progressRange {
            ProgressView(timerInterval: range, countsDown: false)
            .tint(.white)
        } else {
            ProgressView(value: state.progressFraction)
                .tint(.white)
        }
    }

    @ViewBuilder
    private func timeLabels(state: NowPlayingWidgetState) -> some View {
        if let range = state.progressRange {
            HStack(spacing: 4) {
                Text(timerInterval: range, countsDown: false)
                Text(verbatim: "/")
                Text(timerInterval: range, countsDown: true)
            }
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(.white.opacity(0.75))
        } else if state.duration > 0 {
            Text(verbatim: "\(Self.timeText(state.anchorElapsed)) / \(Self.timeText(state.duration))")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.white.opacity(0.75))
        }
    }

    private static func timeText(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func controlsRow(playSize: CGFloat, skipSize: CGFloat,
                             spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            Button(intent: PreviousTrackWidgetIntent()) {
                Image(systemName: "backward.fill")
                    .font(.system(size: skipSize, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            playPauseButton(size: playSize)
            Button(intent: NextTrackWidgetIntent()) {
                Image(systemName: "forward.fill")
                    .font(.system(size: skipSize, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
        }
    }

    private func playPauseButton(size: CGFloat) -> some View {
        Button(intent: TogglePlayPauseWidgetIntent()) {
            Image(systemName: entry.state?.isPlaying == true ? "pause.fill" : "play.fill")
                .font(.system(size: size, weight: .semibold))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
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
