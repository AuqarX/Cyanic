import SwiftUI
import WidgetKit
import CoreImage
import ImageIO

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
    /// fix222 面 C：预渲染封面（512 档）与预渲染模糊底，
    /// 由 provider 经 WidgetArtworkPrerenderCache 取数；
    /// 视图只上屏预渲染图，不再逐 reload 解 1000 档原图
    /// + 全幅 blur。nil 时视图走占位（与改前无封面一致）。
    let coverImage: UIImage?
    let washImage: UIImage?
}

struct NowPlayingProvider: TimelineProvider {
    func placeholder(in context: Context) -> NowPlayingEntry {
        NowPlayingEntry(date: Date(), state: nil, artworkData: nil,
                        prefersDarkForeground: false,
                        coverImage: nil, washImage: nil)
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
            // fix234：暂停 entry 恒预置，取消旧「截止临近
            // 单 entry + 30 秒重读」分支——该分支在 App
            // 已死时让进度越过截止再假跑 30 秒。截止已过
            // 但未判过期（曲终宽限刚过、心跳仍在窗内）时
            // 暂停 entry 排在一个心跳周期后：App 存活时
            // policy 重读先续上自走不误闪，App 已死时最迟
            // 一个心跳周期冻结。policy 与冻结时刻同刻：
            // isStale 边界已改 ≥，重读时 age 达到窗长即
            // 判过期，不再与预置暂停 entry 竞态覆盖；
            // App 存活时心跳 age ≤10 秒，重读续上自走。
            let deadline = state.freshnessDeadline
            let freezeDate = max(
                deadline,
                entry.date.addingTimeInterval(
                    NowPlayingWidgetState.heartbeatInterval))
            // fix244：截止先落播放续走 entry、宽限
            // 后再落暂停 entry，policy 提前一个心跳
            // 周期请求重读。旧口径暂停 entry 与
            // policy 同刻：重读被预算延迟多久，
            // 小组件就误显暂停多久（App 一直在
            // 播放也停走，用户 2026-12-22 11:42）。
            // 新口径重读延迟 ≤30 秒（提前 10 +
            // 续走 20）不误闪；App 已死最迟
            // 截止+20 秒冻结（约 60 秒）。
            let pausedDate = freezeDate.addingTimeInterval(
                NowPlayingWidgetState.continuationGrace)
            let continuationEntry = NowPlayingEntry(
                date: freezeDate,
                state: state.projectedPlaying(at: freezeDate),
                artworkData: entry.artworkData,
                prefersDarkForeground: entry.prefersDarkForeground,
                coverImage: entry.coverImage,
                washImage: entry.washImage)
            let pausedEntry = NowPlayingEntry(
                date: pausedDate,
                state: state.frozenPaused(at: pausedDate),
                artworkData: entry.artworkData,
                prefersDarkForeground: entry.prefersDarkForeground,
                coverImage: entry.coverImage,
                washImage: entry.washImage)
            // fix245：倍速 ≠1 时 timerInterval 时间文字
            // 显示墙钟秒而非歌曲秒（区间长 duration/rate），
            // 与本体对不上。改逐歌曲秒预置 entry（静态
            // 时间文字取投影锚点），系统按 entry 日期
            // 渲染、无新增 App 唤醒，替代 timerInterval
            // 文本的逐秒重绘；只排到暂停 entry 之前，
            // 划掉后台 ≤60 秒冻结不变。
            // fix248：逐秒 entry 扩到全部速率——小尺寸
            // 下凹弧为自定义 ProgressViewStyle，系统
            // 不逐秒驱动其 fractionCompleted（只有内置
            // 线性/环形样式自走），弧停在 entry 渲染
            // 时刻的分数不跟本体（用户 2026-12-22
            // 12:50 实测）。弧改静态 trim 按 entry
            // 日期取 fraction(at:)，靠逐秒 entry 推进，
            // 与本体差 ≤1 秒；entry 由系统按日期渲染、
            // 无新增 App 唤醒，心跳/reload 频次不变，
            // 耗电净变化 ≤0（fix245 安全 reload 减半
            // 额度保留）。
            // fix252：逐秒 entry 只留真正需要的家族——
            // 小尺寸下凹弧（静态 trim 靠 entry 推进）与
            // 倍速 ≠1 的时间文字（静态歌曲秒）。中/大/
            // 超大/超大竖的进度条与时间文字本就是内置
            // timerInterval 自走，fix248 把逐秒 entry
            // 扩到全部家族后，这些大视图每秒整渲染
            // 一次（超大封面+模糊底全幅重绘），耗尽
            // WidgetKit 刷新预算：policy 重读被延迟
            // 超过续走宽限，timeline 落入预置暂停
            // entry——本体一直在播，超大进度条停走、
            // 误显暂停态（用户 2026-12-22 15:25
            // 实测）。收回逐秒 entry 后大尺寸只靠
            // timerInterval 自走（与本体差 ≤1 秒），
            // 预算留给 policy 重读准时续上，播放中
            // 不再落暂停 entry；渲染频次净减，耗电
            // 净变化 ≤0。暂停/续播/seek/切歌仍由
            // app 侧硬变更即时 reload 跟随。
            var entries = [entry]
            let rate = state.effectiveRate
            let needsPerSecondEntries = context.family == .systemSmall
                || abs(rate - 1) > 0.001
            if rate > 0, needsPerSecondEntries {
                var step = 1
                while step <= 240 {
                    let date = entry.date.addingTimeInterval(
                        Double(step) / rate)
                    if date >= pausedDate { break }
                    if abs(date.timeIntervalSince(freezeDate)) > 0.01 {
                        entries.append(NowPlayingEntry(
                            date: date,
                            state: state.projectedPlaying(at: date),
                            artworkData: entry.artworkData,
                            prefersDarkForeground: entry.prefersDarkForeground,
                            coverImage: entry.coverImage,
                            washImage: entry.washImage))
                    }
                    step += 1
                }
            }
            entries.append(continuationEntry)
            entries.append(pausedEntry)
            entries.sort { $0.date < $1.date }
            completion(Timeline(
                entries: entries,
                policy: .after(freezeDate.addingTimeInterval(
                    -NowPlayingWidgetState.heartbeatInterval))))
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
        let now = Date()
        // fix221：过期状态（App 已被划掉后台、心跳停止）
        // 冻结为暂停渲染——进度停在最后心跳时刻的投影
        // 位置、播放键显示播放字形，不再按 timerInterval
        // 假跑。探针写原始状态，日志可核判定。
        let state: NowPlayingWidgetState? = rawState.map { loaded -> NowPlayingWidgetState in
            // fix234：冻结位置取新鲜度截止投影，与预置
            // 暂停 entry 一致，不回跳到最后心跳位置。
            loaded.isStale(at: now)
                ? loaded.frozenPaused(at: loaded.freshnessDeadline)
                : loaded
        }
        // fix222 面 C：封面先经预渲染缓存（指纹键）取
        // 512 档 + 模糊底，命中时零原图解码；亮度判定
        // 改吃预渲染图/缓存亮度，不再逐 reload 解原图。
        // fix249-C ④：原图懒读——先按指纹查预渲染
        // 缓存（内存/磁盘），命中不读 1000 档原图
        // 文件、entry 亦不持有原图 Data（视图上屏
        // 吃 coverImage）；未命中才读原图走预渲染，
        // 渲染失败时 entry 仍带原图供视图回退解码。
        let cachedPrerender = WidgetArtworkPrerenderCache
            .cachedPrerender(
                fingerprint: state?.artworkFingerprint)
        let artworkData = cachedPrerender == nil
            ? NowPlayingWidgetStore.loadArtworkData() : nil
        let prerender = cachedPrerender
            ?? WidgetArtworkPrerenderCache.prerender(
                fingerprint: state?.artworkFingerprint,
                artworkData: artworkData)
        return NowPlayingEntry(
            date: now,
            state: state,
            artworkData: artworkData,
            prefersDarkForeground: Self.resolvePrefersDarkForeground(
                state: state, luminance: prerender?.luminance),
            coverImage: prerender?.cover,
            washImage: prerender?.wash)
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
        state: NowPlayingWidgetState?, luminance: Double?) -> Bool {
        guard let luminance else {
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
    /// 1×1 缩放取均值。fix222 面 C：只在预渲染缓存
    /// 未命中时对 512 档预渲染图调用（结果随指纹入
    /// 磁盘缓存 sidecar），命中路径零解码取亮度。
    static func averageLuminance(of image: UIImage) -> Double? {
        guard let cgImage = image.cgImage else {
            return nil
        }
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

/// 小组件封面预渲染缓存（fix222 面 C，电池报告 §3.1-3）。
///
/// 改前每次 reload 扩展侧都要解 1000 档封面原图（亮度
/// 判定一次、视图上屏再解、背景再全幅 blur），372 次
/// reload 对应解码 310 次。改后按封面指纹缓存两份
/// 预渲染产物：512 档封面图与 256 档预模糊底，视图
/// 只上屏预渲染图。两级存储：内存 NSCache（进程内
/// 热命中）+ App Group 容器磁盘（扩展进程短命，跨
/// reload 的命中靠磁盘级；JPEG 落盘，亮度随 sidecar
/// 文本一并缓存）。磁盘级只留最近数个指纹（当前 +
/// 上一首量级），写入时修剪。
///
/// 解码计数口径不变：电池「解码」只在缓存未命中、
/// 真正解原图做预渲染时记一次（noteBatteryWidgetDecode
/// 调用点从亮度判定挪到此处未命中分支）；命中时读
/// ≤512 档 JPEG 的小解码不记（非原图解码）。预期
/// 解码数降至约曲目数。
///
/// 扩展自有代码：只依赖 Foundation/UIKit/CoreImage/
/// ImageIO 与共享层 NowPlayingWidgetStore（容器路径），
/// 不引用 KumoneCore 类型（跨 target 约束）。
enum WidgetArtworkPrerenderCache {
    struct Prerender {
        let cover: UIImage
        let wash: UIImage
        let luminance: Double?
    }

    /// 封面预渲染长边（电池报告定版 512 档；超大尺寸
    /// 封面约 310pt，512 档在 3x 下轻微放大，模糊底
    /// 不受影响，验收点见 NOTES-C）。
    private static let coverMaxPixel = 512
    /// 模糊底预渲染长边：背景本就重模糊，256 档足够。
    private static let washMaxPixel = 256
    /// 模糊底高斯半径（256 档像素）：对应改前 1000 档
    /// 上 blur 26 的视觉强度量级。
    private static let washBlurRadius: Double = 14
    /// 磁盘保留指纹数（当前 + 近曲，防切歌回退冷解码）。
    private static let diskKeepFingerprints = 4

    private static let memory = NSCache<NSString, PrerenderBox>()
    // 默认上下文（GPU 不可用时系统自行回落软件渲染，
    // 扩展进程不强制 GPU，避免模糊失败落锐利底图）。
    private static let ciContext = CIContext()

    private final class PrerenderBox {
        let value: Prerender
        init(_ value: Prerender) { self.value = value }
    }

    /// fix249-C ④：只查缓存（内存 → 磁盘）不读
    /// 原图。指纹缺失/none- 时缓存键须靠原图内容
    /// 哈希、无法预查，返回 nil 由调用方读原图
    /// 走 prerender 全路径（行为与改前一致）。
    static func cachedPrerender(fingerprint: String?) -> Prerender? {
        guard let key = cacheKey(
            fingerprint: fingerprint, artworkData: nil) else {
            return nil
        }
        if let hit = memory.object(forKey: key as NSString) {
            return hit.value
        }
        if let diskHit = loadFromDisk(key: key) {
            memory.setObject(PrerenderBox(diskHit), forKey: key as NSString)
            return diskHit
        }
        return nil
    }

    /// 按指纹取预渲染产物：内存 → 磁盘 → 原图预渲染
    /// （未命中记一次解码并回填两级）。无封面数据或
    /// 预渲染失败返回 nil，视图走占位（与改前一致）。
    static func prerender(fingerprint: String?, artworkData: Data?) -> Prerender? {
        guard let artworkData, !artworkData.isEmpty else { return nil }
        guard let key = cacheKey(
            fingerprint: fingerprint, artworkData: artworkData) else {
            return nil
        }
        if let hit = memory.object(forKey: key as NSString) {
            return hit.value
        }
        if let diskHit = loadFromDisk(key: key) {
            memory.setObject(PrerenderBox(diskHit), forKey: key as NSString)
            return diskHit
        }
        guard let rendered = render(from: artworkData) else { return nil }
        NowPlayingWidgetStore.noteBatteryWidgetDecode()
        memory.setObject(PrerenderBox(rendered), forKey: key as NSString)
        storeToDisk(rendered, key: key)
        return rendered
    }

    // MARK: - 键

    /// 缓存键 = 封面指纹（状态自带，曲目 key + 内容
    /// 哈希）；状态缺指纹时按内容 FNV 哈希兜底，与
    /// App 侧 artworkFingerprint 同算法形态。文件名
    /// 再做安全化（只留字母数字与连字符）+ 全键哈希
    /// 后缀防撞。
    private static func cacheKey(
        fingerprint: String?, artworkData: Data?
    ) -> String? {
        let raw: String
        if let fingerprint, !fingerprint.isEmpty, !fingerprint.hasPrefix("none-") {
            raw = fingerprint
        } else if let artworkData {
            var hash: UInt64 = 0xcbf29ce484222325
            for byte in artworkData {
                hash ^= UInt64(byte)
                hash = hash &* 0x100000001b3
            }
            raw = "data-\(artworkData.count)-\(String(hash, radix: 16))"
        } else {
            // fix249-C ④：无有效指纹且未读原图，
            // 无从算键（懒读预查落空）。
            return nil
        }
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in raw.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        let safe = raw.map { character -> Character in
            character.isLetter || character.isNumber || character == "-"
                ? character : "_"
        }
        return String(safe.prefix(80)) + "-" + String(hash, radix: 16)
    }

    // MARK: - 预渲染

    private static func render(from data: Data) -> Prerender? {
        guard let cover = downsampled(data: data, maxPixel: coverMaxPixel) else {
            return nil
        }
        let washBase = downsampled(data: data, maxPixel: washMaxPixel) ?? cover
        let wash = blurred(washBase) ?? washBase
        let luminance = NowPlayingProvider.averageLuminance(of: cover)
        return Prerender(cover: cover, wash: wash, luminance: luminance)
    }

    /// ImageIO 缩略图直解目标档（不全解原图再缩放）。
    private static func downsampled(data: Data, maxPixel: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: thumbnail)
    }

    private static func blurred(_ image: UIImage) -> UIImage? {
        guard let cgImage = image.cgImage else { return nil }
        let input = CIImage(cgImage: cgImage)
        // 先钳边再模糊，避免边缘透明化在铺满时露边。
        let clamped = input.clampedToExtent()
        guard let filter = CIFilter(name: "CIGaussianBlur") else { return nil }
        filter.setValue(clamped, forKey: kCIInputImageKey)
        filter.setValue(washBlurRadius, forKey: kCIInputRadiusKey)
        guard let output = filter.outputImage,
              let rendered = ciContext.createCGImage(output, from: input.extent) else {
            return nil
        }
        return UIImage(cgImage: rendered)
    }

    // MARK: - 磁盘级（App Group 容器）

    private static let diskDirectoryName = "NowPlayingWidget/prerender"

    private static func diskDirectory(for container: URL) -> URL {
        container.appendingPathComponent(diskDirectoryName, isDirectory: true)
    }

    private static func loadFromDisk(key: String) -> Prerender? {
        for id in NowPlayingWidgetStore.candidateGroupIDs {
            guard let container = NowPlayingWidgetStore.containerURL(for: id) else {
                continue
            }
            let directory = diskDirectory(for: container)
            let coverURL = directory.appendingPathComponent(key + "-cover.jpg")
            let washURL = directory.appendingPathComponent(key + "-wash.jpg")
            guard let coverData = try? Data(contentsOf: coverURL),
                  let washData = try? Data(contentsOf: washURL),
                  let cover = UIImage(data: coverData),
                  let wash = UIImage(data: washData) else {
                continue
            }
            let luminanceText = try? String(
                contentsOf: directory.appendingPathComponent(key + "-lum.txt"),
                encoding: .utf8)
            let luminance = luminanceText.flatMap { Double($0) }
            return Prerender(cover: cover, wash: wash, luminance: luminance)
        }
        return nil
    }

    private static func storeToDisk(_ prerender: Prerender, key: String) {
        guard let container = NowPlayingWidgetStore.containerURL else { return }
        let directory = diskDirectory(for: container)
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        if let coverData = prerender.cover.jpegData(compressionQuality: 0.85) {
            try? coverData.write(
                to: directory.appendingPathComponent(key + "-cover.jpg"),
                options: .atomic)
        }
        if let washData = prerender.wash.jpegData(compressionQuality: 0.85) {
            try? washData.write(
                to: directory.appendingPathComponent(key + "-wash.jpg"),
                options: .atomic)
        }
        if let luminance = prerender.luminance {
            try? String(luminance).write(
                to: directory.appendingPathComponent(key + "-lum.txt"),
                atomically: true, encoding: .utf8)
        }
        pruneDisk(directory: directory, keeping: key)
    }

    /// 只留最近 diskKeepFingerprints 个指纹的产物：
    /// 按 cover 文件修改时间倒序，超额指纹整组删除。
    private static func pruneDisk(directory: URL, keeping key: String) {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(
            atPath: directory.path) else { return }
        var coverFiles: [(key: String, modified: Date)] = []
        for name in names where name.hasSuffix("-cover.jpg") {
            let fileKey = String(name.dropLast("-cover.jpg".count))
            let url = directory.appendingPathComponent(name)
            let modified = (try? url.resourceValues(
                forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            coverFiles.append((key: fileKey, modified: modified))
        }
        guard coverFiles.count > diskKeepFingerprints else { return }
        let sorted = coverFiles.sorted { $0.modified > $1.modified }
        for entry in sorted.dropFirst(diskKeepFingerprints)
        where entry.key != key {
            for suffix in ["-cover.jpg", "-wash.jpg", "-lum.txt"] {
                try? fileManager.removeItem(
                    at: directory.appendingPathComponent(entry.key + suffix))
            }
        }
    }
}

struct NowPlayingWidgetView: View {
    let entry: NowPlayingEntry
    @Environment(\.widgetFamily) private var family

    /// fix222 面 C：上屏图改吃 provider 预渲染的 512
    /// 档（entry.coverImage），不再在视图层逐渲染解
    /// 原图。预渲染缺失（无封面/失败）时回退原图解码，
    /// 保底行为与改前一致。
    private var artwork: UIImage? {
        entry.coverImage ?? entry.artworkData.flatMap(UIImage.init(data:))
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
                // fix248：弧恒走静态 trim 按 entry 日期
                // 取 fraction(at:)（锚点+rate 同源），
                // 播放中靠逐秒 timeline entry 推进。
                // 旧路自定义 ArcProgressStyle 吃
                // timerInterval 的 fractionCompleted，
                // 系统只驱动内置样式、自定义样式分数
                // 停在渲染时刻，弧不跟本体进度。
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
                        // fix253：超大歌手行右端平台标识换
                        // 灵动岛式系统播放音浪（用户定版）；
                        // 其他尺寸平台标识不动。
                        playingWaveform(isPlaying: state.isPlaying)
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
        // fix245：倍速 ≠1 时 timerInterval 文字是墙钟秒
        // 不是歌曲秒，改静态文字（逐秒 entry 投影锚点
        // 驱动，与本体歌曲秒一致）。
        if let range = state.progressRange,
           abs(state.effectiveRate - 1) <= 0.001 {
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
        if let range = state.progressRange,
           abs(state.effectiveRate - 1) <= 0.001 {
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
    /// 前景提亮罩，保证文字对比度）。fix222 面 C：
    /// 模糊底改吃预渲染图（entry.washImage，已高斯
    /// 模糊），视图层不再逐渲染跑全幅 blur；预渲染
    /// 缺失时回退原图 + 视图 blur（改前形态）。
    private var coverWashBackground: some View {
        ZStack {
            if let washImage = entry.washImage {
                Image(uiImage: washImage)
                    .resizable()
                    .scaledToFill()
                    .clipped()
            } else if let artwork {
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

    /// 灵动岛式播放音浪（fix253，超大专用）：5 竖条
    /// 圆头波形，色随封面亮度自适应 fg。WidgetKit
    /// 无连续动画（视图按 timeline entry 静态渲染，
    /// 逐秒 entry 已证耗尽刷新预算，fix252），故
    /// 播放态为高低错落满不透明波形、暂停态为
    /// 压平弱化波形，状态切换靠 app 侧硬变更
    /// reload 即时跟随，不新增唤醒。
    private func playingWaveform(isPlaying: Bool) -> some View {
        let heights: [CGFloat] = isPlaying
            ? [10, 18, 13, 20, 11]
            : [5, 5, 5, 5, 5]
        return HStack(alignment: .center, spacing: 3) {
            ForEach(Array(heights.enumerated()), id: \.offset) { _, height in
                Capsule()
                    .fill(fg.opacity(isPlaying ? 0.95 : 0.40))
                    .frame(width: 3.5, height: height)
            }
        }
        .frame(width: 30, height: 22)
        .accessibilityHidden(true)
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
            // fix252：静态兜底按 entry 日期取投影分数，
            // 不取锚点分数——缓冲/暂停冻结位置与本体
            // 同帧，续走/暂停 entry 落点不回跳。
            ProgressView(value: state.fraction(at: entry.date))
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
