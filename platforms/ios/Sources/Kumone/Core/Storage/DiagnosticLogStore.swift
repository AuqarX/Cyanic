import Combine
import Observation
import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(UIKit)
import UIKit
#endif

/// 运行类型分类（8 类）：诊断日志的结构化分类维度，
/// 与既有自由文本 `category` 并存（文本不动，分类
/// 供筛选/导出分组）。rawValue 为中文分类名，直接
/// 进 JSON 与文本日志的 `[分类]` 列。
enum DiagnosticLogCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case playback = "播放"
    case source = "音源"
    case lyrics = "歌词"
    case network = "网络"
    case interface = "界面"
    case background = "后台"
    case energy = "能耗"
    case system = "系统"

    var id: String { rawValue }

    var displayName: String { rawValue }

    var iconName: String {
        switch self {
        case .playback: return "play.circle.fill"
        case .source: return "waveform"
        case .lyrics: return "text.quote"
        case .network: return "network"
        case .interface: return "square.grid.2x2.fill"
        case .background: return "moon.fill"
        case .energy: return "bolt.fill"
        case .system: return "gearshape.fill"
        }
    }

    /// 旧日志兼容归类：旧条目没有结构化分类时，按旧
    /// `category` 文本先行匹配（强信号），再按
    /// category+message 关键词匹配，归不了归系统。
    /// 新条目由调用点显式传分类，不走这里。
    static func inferred(fromLegacyCategory category: String, message: String) -> DiagnosticLogCategory {
        func containsAny(_ text: String, _ keywords: [String]) -> Bool {
            keywords.contains { text.contains($0) }
        }
        // 一阶段：旧 category 文本
        if containsAny(category, ["能耗", "采样"]) { return .energy }
        if category.contains("歌词") { return .lyrics }
        if containsAny(category, ["音源", "LX", "换源", "音质"]) { return .source }
        if containsAny(category, ["封面", "后台治理"]) { return .background }
        if containsAny(category, ["网易云", "QQ", "酷狗", "酷我", "评论", "收藏", "账号", "登录", "网络"])
            || (category.contains("推荐") && !category.contains("推荐加载")) {
            return .network
        }
        if containsAny(category, ["过渡", "播放链", "卡住", "队列", "续播", "音频", "引擎"]) { return .playback }
        if containsAny(category, ["推荐加载", "迷你栏", "歌单详情", "我的页"]) { return .interface }
        if containsAny(category, ["启动", "设置", "备份", "MetricKit", "运行现场"]) { return .system }
        // 二阶段：category + message
        let text = category + " " + message
        if containsAny(text, ["能耗", "采样", "发热"]) { return .energy }
        if text.contains("歌词") { return .lyrics }
        if containsAny(text, ["预解析", "预备下一首", "下一首预备", "取流", "解析失败", "竞速", "解密", "试听"]) { return .source }
        if containsAny(text, ["锁屏", "灵动岛", "后台延长期", "进后台", "回前台"]) { return .background }
        if containsAny(text, ["播放", "过渡", "衔接", "曲末", "中断", "路由", "deck", "stall"]) { return .playback }
        if containsAny(text, ["搜索请求", "真搜索", "接口", "请求", "上报", "云端"]) { return .network }
        if containsAny(text, ["搜索", "页面", "联动", "手势"]) { return .interface }
        return .system
    }
}

/// 重要性三级：重要（错误/失败/降级/关键状态变化/
/// 能耗计数）、普通（常规事件）、调试（高频细节）。
/// 查看页默认只出重要，可切换含普通/全部。
enum DiagnosticLogImportance: String, Codable, CaseIterable, Identifiable, Sendable {
    case important = "重要"
    case normal = "普通"
    case debug = "调试"

    var id: String { rawValue }

    var displayName: String { rawValue }

    /// 严重度（越大越重要），筛选按「下限」比较：
    /// 下限=重要只出重要，下限=普通出重要+普通，
    /// 下限=调试出全部。
    var severity: Int {
        switch self {
        case .important: return 2
        case .normal: return 1
        case .debug: return 0
        }
    }

    /// 三级判定（写入侧）：error/warning 一律重要；
    /// 能耗分类重要；info 命中失败/降级/关键状态
    /// 关键词升重要；耗时/判定/探测等高频细节降
    /// 调试；其余普通。旧条目（legacy）不降调试，
    /// 只分重要/普通（失败/错误/超时类归重要）。
    static func derived(level: DiagnosticLogStore.Level,
                        runCategory: DiagnosticLogCategory,
                        category: String,
                        message: String,
                        legacy: Bool) -> DiagnosticLogImportance {
        if level == .error || level == .warning { return .important }
        if runCategory == .energy { return .important }
        let text = (category + " " + message).lowercased()
        if importantKeywords.contains(where: { text.contains($0) }) { return .important }
        if legacy { return .normal }
        if debugCategories.contains(category) { return .debug }
        if debugKeywords.contains(where: { text.contains($0) }) { return .debug }
        return .normal
    }

    private static let importantKeywords: [String] = [
        "失败", "错误", "超时", "降级", "回退", "兜底", "停止", "已停",
        "重置", "中断", "崩溃", "异常", "卡住", "换源", "过期", "拒绝",
        "未确认", "待补报", "未生成", "缺失", "延后", "仍无", "未就绪",
        // NCBL 上报入账链的关键状态：已接收/已入账确认
        // 须在默认（仅重要）筛选下可见，供入账验收核对。
        "已接收", "已入账",
        "无可问", "落空", "耗尽", "重试", "导入音源", "启用音源",
        // fix241-C ⑦：热降载分档与备份触发/写入行
        // 须在默认（仅重要）筛选下可见，供发热复盘
        // 对账（此前两面零日志行）。
        "热降载", "热状态分档", "备份触发", "备份已写入",
        "停用音源", "删除音源", "已迁移", "宿主就绪", "播放链",
        "failed", "failure", "timeout", "error", "stall", "unplayable", "retry",
    ]

    private static let debugCategories: Set<String> = [
        "推荐加载", "启动耗时", "我的页分区", "歌单详情", "迷你栏",
    ]

    private static let debugKeywords: [String] = [
        "耗时", "判定", "探测", "取流", "缓存命中", "状态变化",
        "获取完成", "首屏就绪", "补齐完成", "会员状态", "歌单列表",
        "搜索请求", "rows=", "count=",
    ]
}

/// Small, local-only diagnostic journal for the support flow.  It deliberately
/// stores messages supplied by the app rather than request headers, cookies,
/// tokens, or raw provider responses.
@MainActor
@Observable
final class DiagnosticLogStore {
    static let shared = DiagnosticLogStore()

    enum Level: String, CaseIterable, Codable, Identifiable, Sendable {
        case info
        case warning
        case error

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .info: return "信息"
            case .warning: return "警告"
            case .error: return "错误"
            }
        }
    }

    struct Entry: Codable, Identifiable, Hashable, Sendable {
        let id: UUID
        /// 首条时间（合并后仍为首条，末条见 lastDate）。
        let date: Date
        let level: Level
        /// 既有自由文本分类（如「音源解析」），文案不动。
        let category: String
        let message: String
        let detail: String?
        /// 运行类型分类（8 类结构化字段）。
        let runCategory: DiagnosticLogCategory
        /// 重要性三级（重要/普通/调试）。
        var importance: DiagnosticLogImportance
        /// 合并计数：同模板日志在窗口内合并的次数（含首条）。
        var repeatCount: Int
        /// 末条时间（未合并时与 date 相同）。
        var lastDate: Date
        /// 文本日志的合并汇总行是否已写出（写出后不再吸收新合并）。
        var mergeSummarized: Bool
        /// 合并键（分类+级别+旧文本分类+归一化文案模板），
        /// 写入时算一次存下：合并扫描只做字符串比较，
        /// 不再对最近 40 条逐条重算模板（build-165 崩溃
        /// 修复：164 的合并扫描在主线程对每条做 4 次 ICU
        /// 正则替换，单次 append 最多约 164 次正则，解析
        /// 风暴期主线程被日志合并饱和且 abort 落在正则内）。
        let mergeKey: String

        enum CodingKeys: String, CodingKey {
            case id, date, level, category, message, detail
            case runCategory, importance, repeatCount, lastDate, mergeSummarized, mergeKey
        }

        static func mergeKey(level: Level, category: String,
                             runCategory: DiagnosticLogCategory, message: String) -> String {
            "\(runCategory.rawValue)|\(level.rawValue)|\(category)|\(normalizedTemplate(message))"
        }

        /// 文案归一化：书名号内容、长十六进制片段与数字
        /// 视为参数替换为 #，同模板仅参数不同的日志
        /// 据此合并计数。手动扫描实现，与旧四步正则
        /// （《…》、「…」、[0-9a-fA-F]{8,}、
        /// [0-9]+(?:[.,][0-9]+)*%?）逐字等价，但不走
        /// ICU：164 五次崩溃中四次 abort 落在正则替换
        /// 内部，日志路径不再引入正则引擎。
        static func normalizedTemplate(_ message: String) -> String {
            var result = replacingBracketed(message, open: "《", close: "》", replacement: "《#》")
            result = replacingBracketed(result, open: "「", close: "」", replacement: "「#」")
            result = replacingHexRuns(result)
            result = replacingNumberRuns(result)
            return result
        }

        private static func replacingBracketed(_ text: String, open: Character,
                                               close: Character, replacement: String) -> String {
            let chars = Array(text)
            var output = ""
            output.reserveCapacity(chars.count)
            var index = 0
            while index < chars.count {
                if chars[index] == open,
                   let end = chars[(index + 1)...].firstIndex(of: close) {
                    output += replacement
                    index = end + 1
                } else {
                    output.append(chars[index])
                    index += 1
                }
            }
            return output
        }

        private static func replacingHexRuns(_ text: String) -> String {
            func isHex(_ character: Character) -> Bool {
                ("0"..."9").contains(character) || ("a"..."f").contains(character)
                    || ("A"..."F").contains(character)
            }
            let chars = Array(text)
            var output = ""
            output.reserveCapacity(chars.count)
            var index = 0
            while index < chars.count {
                guard isHex(chars[index]) else {
                    output.append(chars[index])
                    index += 1
                    continue
                }
                var end = index
                while end < chars.count, isHex(chars[end]) { end += 1 }
                if end - index >= 8 {
                    output.append("#")
                } else {
                    output.append(contentsOf: chars[index..<end])
                }
                index = end
            }
            return output
        }

        private static func replacingNumberRuns(_ text: String) -> String {
            func isDigit(_ character: Character) -> Bool { ("0"..."9").contains(character) }
            let chars = Array(text)
            var output = ""
            output.reserveCapacity(chars.count)
            var index = 0
            while index < chars.count {
                guard isDigit(chars[index]) else {
                    output.append(chars[index])
                    index += 1
                    continue
                }
                var end = index
                while end < chars.count, isDigit(chars[end]) { end += 1 }
                // (?:[.,][0-9]+)*：分隔符后须跟数字才并入。
                while end + 1 < chars.count,
                      chars[end] == "." || chars[end] == ",",
                      isDigit(chars[end + 1]) {
                    end += 1
                    while end < chars.count, isDigit(chars[end]) { end += 1 }
                }
                if end < chars.count, chars[end] == "%" { end += 1 }
                output.append("#")
                index = end
            }
            return output
        }
    }

    /// 主线程发布镜像：视图观察此数组。真实存储在
    /// `storage`（锁保护、任意线程可写），append 后
    /// 以合并后的快照异步发布到这里，视图更新期
    /// 不再被日志写入同步改动（build-165 崩溃修复：
    /// 164 的 append 在主线程同步改 @Observable 数组，
    /// 与 SwiftUI 图更新同栈交错）。
    private(set) var entries: [Entry] = []

    /// 含合并计数的总发生次数（设置页条数展示用）。
    var totalOccurrenceCount: Int {
        entries.reduce(0) { $0 + $1.repeatCount }
    }

    /// 锁保护的日志存储：条目、文本写缓冲与调度状态
    /// 的唯一事实源。append 的调用方遍布解析竞速、
    /// JS 回调与后台任务，全部在此锁内完成合并与
    /// 入队，不再依赖调用线程。
    private final class LogStorage: @unchecked Sendable {
        struct State {
            var entries: [Entry] = []
            var pendingText: [Entry] = []
            var publishScheduled = false
            var inBackground = false
            var persistWork: DispatchWorkItem?
            var textFlushWork: DispatchWorkItem?
            /// 历史日志后台解码是否已合并落定（fix166）：
            /// 落定前 JSON 落盘暂停，防止合并前的新行
            /// 快照覆盖未读完的历史文件；clear() 同样
            /// 置位，合并随后跳过（不复活已清历史）。
            var initialLoadSettled = false
        }

        private let lock = NSLock()
        private var state = State()

        func withLock<T>(_ body: (inout State) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&state)
        }
    }

    @ObservationIgnored nonisolated private let storage = LogStorage()

    @ObservationIgnored private let fileManager = FileManager.default
    nonisolated private static let maxEntries = 500
    /// 重复合并窗口（秒）：同合并键的日志距末条在此
    /// 窗口内再次出现即合并计数（滑动窗口，末条
    /// 时间随合并推进），窗口外再现则另起一条。
    nonisolated private static let mergeWindow: TimeInterval = 180
    /// 合并扫描范围：只在最近若干条里找同键条目，
    /// 交错出现的高频行也能合并，不全表扫描。
    nonisolated private static let mergeScanLimit = 40
    /// 文本日志的串行后台写队列（性能治理，审计 #8）：
    /// append 只攒行进缓冲，格式化与 FileHandle 写都在
    /// 后台批量执行，滚动路径不再同步写文件。分享取
    /// 文件前经 currentLogFileURL 同步刷盘，不丢行。
    nonisolated private static let textLogQueue = DispatchQueue(label: "moumusic.diagnostics.textlog", qos: .utility)

    /// 当前 tab 名（长时采样用）：由主窗口在切 tab
    /// 时写入，采样行据此标注退化发生时的页面；
    /// 初值与主窗口初始 tab（home）一致。
    @ObservationIgnored var currentTabName = "home"

    @ObservationIgnored private let launchDate = Date()
    @ObservationIgnored private var samplingTask: Task<Void, Never>?

    private init() {
        // fix166 冷启动：历史日志解码移出 init 同步段。
        // 本单例首次触达发生在首帧前（启动打点 append），
        // 原 load() 在主线程同步读文件并解码至多 500 条
        // Entry，直接占用锚点→首帧预算；改为首帧后后台
        // 解码再合并（append 在合并前照常入缓冲，合并按
        // id 去重、按时间倒序，不丢新行）。
        scheduleInitialLoad()
        #if os(iOS)
        // 进后台同步刷盘：后台被系统回收时缓冲行不丢；
        // 前后台标记供落盘合并延迟取档（前台 3 秒、
        // 后台 10 秒，发热治理 H27）。
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.handleDidEnterBackground()
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.storage.withLock { $0.inBackground = false }
        }
        // 内存警告采样（内存优化 A 组）：警告到达时记
        // 一行 phys_footprint，导出日志可对照警告前
        // 后的内存水位。
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.recordMemorySample(scene: "内存警告")
        }
        #endif
        startLongRunSampling()
    }

    // MARK: - 长时退化采样（build130）

    /// 每 5 分钟记一行采样（进程内存、图片磁盘缓存
    /// 体积、关键存储条目数、当前 tab、运行时长），
    /// 启动时另记一行各持久存储体积对照。采样只写
    /// 现有诊断日志、不新增 UI；目录统计在后台算，
    /// 开销可忽略。下次出现长时卡顿时，对照采样行
    /// 即可定位是内存、磁盘缓存还是某存储在涨。
    private func startLongRunSampling() {
        samplingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // 启动采样含目录统计与多单例计数，移首帧后
            // （fix166 冷启动）；采样行时间差一帧不影响
            // 长时退化对照口径。
            await StartupTiming.waitForFirstFrame()
            self.recordStorageSnapshot(reason: "启动")
            while !Task.isCancelled {
                // fix227-C ⑧ 长周期采样加 tolerance（周期
                // 10%）：允许系统把采样唤醒与其他唤醒合并，
                // 采样行口径不变（间隔 300–330s）。
                try? await Task.sleep(for: .seconds(300), tolerance: .seconds(30))
                guard !Task.isCancelled else { return }
                #if os(iOS)
                // Background: skip the directory walk entirely;
                // the next foreground sample covers the gap.
                if UIApplication.shared.applicationState == .background {
                    continue
                }
                #endif
                self.recordStorageSnapshot(reason: "采样")
            }
        }
    }

    private nonisolated func handleDidEnterBackground() {
        storage.withLock { $0.inBackground = true }
        flushTextLogSync()
    }

    private func recordStorageSnapshot(reason: String) {
        let tabName = currentTabName
        let entryCount = storage.withLock { $0.entries.count }
        let favoriteCount = FavoritesStore.shared.tracks.count
        let pendingCount = PendingFavoriteSyncStore.shared.entries.count
        let queueCount = PlayerService.shared.queue.count
        let uptimeMinutes = Int(Date().timeIntervalSince(launchDate) / 60)
        let logsDirectory = self.logsDirectory
        Task.detached(priority: .utility) { [weak self] in
            let imageStats = ImageCache.diskStats()
            let logStats = ImageCache.directoryStats(logsDirectory)
            let memoryMB = Self.physFootprintMB()
            // fix241-C ⑦：长时采样带热状态/低电量/
            // 分档，发热时段与内存/缓存曲线同行对照。
            let thermalText = PowerConstraintPolicy.thermalLogName(
                ProcessInfo.processInfo.thermalState)
            let tierText = PowerConstraintPolicy.tierNow.logName
            let lowPowerText = ProcessInfo.processInfo
                .isLowPowerModeEnabled ? "低电量开" : "低电量关"
            let message = "内存 \(String(format: "%.0f", memoryMB))MB · "
                + "thermal \(thermalText) · 分档 \(tierText) · \(lowPowerText) · "
                + "图片磁盘缓存 \(imageStats.files) 个/\(Self.megabytes(imageStats.bytes))MB · "
                + "诊断日志 \(logStats.files) 个/\(Self.megabytes(logStats.bytes))MB · "
                + "收藏 \(favoriteCount) · 待同步 \(pendingCount) · 队列 \(queueCount) 首 · "
                + "日志条目 \(entryCount) · tab \(tabName) · 运行 \(uptimeMinutes) 分钟"
            var detail: String?
            if reason == "启动" {
                detail = Self.persistentStorageDetail()
            }
            self?.append(level: .info, category: "长时采样",
                         message: "\(reason)：\(message)", detail: detail,
                         runCategory: .energy)
        }
    }

    private nonisolated static func megabytes(_ bytes: Int64) -> String {
        String(format: "%.1f", Double(bytes) / 1_048_576)
    }

    /// 事件驱动内存采样（内存优化 A 组）：切歌、进
    /// 详情页、进听歌报告页、内存警告与 LX 宿主释
    /// 放/重建时各记一行，能耗分类、普通级（默认仅
    /// 重要筛选不刷屏，须显式传普通级——能耗分类
    /// 的自动归级是重要）；同场景 180 秒内重复走既
    /// 有同模板合并计数（模板归一化把数值替换为 #，
    /// 场景名区分合并键，合并保留首条数值与末条时
    /// 间）。导出日志即可回看全天内存曲线。
    nonisolated func recordMemorySample(scene: String) {
        let megabytes = Self.physFootprintMB()
        append(level: .info, category: "内存采样",
               message: "内存采样 \(String(format: "%.1f", megabytes)) MB（\(scene)）",
               runCategory: .energy, importance: .normal)
    }

    /// 进程物理内存占用（MB，内存优化 A 组）：优先
    /// task_vm_info 的 phys_footprint（与 Xcode 内存
    /// 图同口径，含压缩页与 IOKit 映射），取不到回
    /// 退 MACH_TASK_BASIC_INFO 的 resident_size；两
    /// 者都失败回 -1（采样行如实显示）。只读栈上结
    /// 构体转 MB，采样热路径零分配。
    private nonisolated static func physFootprintMB() -> Double {
        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let vmResult = withUnsafeMutablePointer(to: &vmInfo) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &vmCount)
            }
        }
        if vmResult == KERN_SUCCESS {
            return Double(vmInfo.phys_footprint) / 1_048_576
        }
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return -1 }
        return Double(info.resident_size) / 1_048_576
    }

    /// 启动对照行：Application Support/EchoMusic 下
    /// 各持久文件体积（收藏/下载/历史/队列等 JSON
    /// 都在这里），按体积降序列前 12 个，便于下次
    /// 对照哪个存储在涨。
    private nonisolated static func persistentStorageDetail() -> String {
        let fileManager = FileManager.default
        guard let support = fileManager.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return "持久存储：目录不可用"
        }
        let root = support.appendingPathComponent("EchoMusic", isDirectory: true)
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]) else {
            return "持久存储：EchoMusic 目录为空"
        }
        var files: [(name: String, bytes: Int64)] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            files.append((url.lastPathComponent, Int64(values.fileSize ?? 0)))
        }
        files.sort { $0.bytes > $1.bytes }
        let lines = files.prefix(12).map { "\($0.name) \(megabytes($0.bytes))MB" }
        return "持久存储（前 \(lines.count)/共 \(files.count) 个文件）：" + lines.joined(separator: " · ")
    }

    /// 写入一条日志。`runCategory` 为运行类型分类
    /// （默认系统，未分类调用点兼容）；`importance`
    /// 为 nil 时按三级判定表自动归级。同合并键
    /// （分类+级别+文本分类+归一化模板）的日志在
    /// 合并窗口内只计数不新增条目：保留首条时间/
    /// 明细与末条时间，计数见 repeatCount，文本
    /// 日志在窗口关闭时补一行合并汇总（×N 与首末
    /// 时间），不丢计数。
    /// 线程安全写入（build-165 崩溃修复）：合并与入队
    /// 全在 `storage` 锁内完成，任意线程可直调；主线程
    /// 镜像以合并快照异步发布，日志写入不再同步改动
    /// @Observable 数组（164 的 assumeIsolated 同步路径
    /// 会在视图更新/解析链同栈内改图，且合并扫描在主
    /// 线程逐条重算正则模板）。合并键写入时算一次，
    /// 扫描只做字符串比较。
    nonisolated func append(level: Level, category: String, message: String, detail: String? = nil,
                runCategory: DiagnosticLogCategory = .system,
                importance: DiagnosticLogImportance? = nil) {
        let now = Date()
        let resolvedImportance = importance ?? DiagnosticLogImportance.derived(
            level: level, runCategory: runCategory, category: category, message: message, legacy: false)
        let key = Entry.mergeKey(level: level, category: category, runCategory: runCategory, message: message)
        var flushImmediately = false
        let shouldPublish = storage.withLock { state -> Bool in
            Self.collectMergeSummaries(state: &state, onlyExpired: true, now: now)
            if let index = state.entries.prefix(Self.mergeScanLimit).firstIndex(where: {
                !$0.mergeSummarized && $0.mergeKey == key
                    && now.timeIntervalSince($0.lastDate) <= Self.mergeWindow
            }) {
                var merged = state.entries[index]
                merged.repeatCount += 1
                merged.lastDate = now
                if resolvedImportance.severity > merged.importance.severity {
                    merged.importance = resolvedImportance
                }
                state.entries.remove(at: index)
                state.entries.insert(merged, at: 0)
            } else {
                let safeDetail = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
                // 明细封顶（内存治理 fix166）：个别接口
                // 明细可达数 KB（整段 JSON），条目上限
                // 500 条下单条封顶 1500 字，日志页与
                // 导出仍可读，驻留量有界。
                let cappedDetail = safeDetail.map {
                    $0.count > 1500 ? String($0.prefix(1500)) + "…" : $0
                }
                let entry = Entry(
                    id: UUID(),
                    date: now,
                    level: level,
                    category: category,
                    message: message,
                    detail: cappedDetail?.isEmpty == false ? cappedDetail : nil,
                    runCategory: runCategory,
                    importance: resolvedImportance,
                    repeatCount: 1,
                    lastDate: now,
                    mergeSummarized: false,
                    mergeKey: key
                )
                state.entries.insert(entry, at: 0)
                if state.entries.count > Self.maxEntries {
                    state.entries.removeLast(state.entries.count - Self.maxEntries)
                }
                state.pendingText.append(entry)
                // error 行多在崩溃/故障前出现：立即入队刷盘，
                // 不等 1 秒合并窗口。
                flushImmediately = entry.level == .error
            }
            if state.publishScheduled { return false }
            state.publishScheduled = true
            return true
        }
        schedulePersist()
        if flushImmediately {
            flushTextLog()
        } else {
            scheduleTextFlush()
        }
        if shouldPublish {
            Task { @MainActor in self.publishSnapshot() }
        }
    }

    /// 把锁内存储快照发布到主线程镜像。发布标记在
    /// 取快照时先清：快照之后到达的 append 会再调度
    /// 一次发布，不丢更新。
    private func publishSnapshot() {
        let snapshot = storage.withLock { state -> [Entry] in
            state.publishScheduled = false
            return state.entries
        }
        entries = snapshot
    }

    /// 关闭已到期的合并（或全部合并）：为 repeatCount>1
    /// 且未汇总的条目生成一行文本合并汇总（×N 与首末
    /// 时间）排进文本写缓冲，并标记已汇总（此后同键
    /// 再现另起一条）。同步刷盘（分享/进后台）前以
    /// onlyExpired=false 调用，保证导出文件带计数。
    private nonisolated static func collectMergeSummaries(state: inout LogStorage.State,
                                              onlyExpired: Bool, now: Date) {
        for index in state.entries.indices
        where state.entries[index].repeatCount > 1 && !state.entries[index].mergeSummarized {
            if onlyExpired && now.timeIntervalSince(state.entries[index].lastDate) <= mergeWindow {
                continue
            }
            state.entries[index].mergeSummarized = true
            state.pendingText.append(mergeSummaryEntry(for: state.entries[index]))
        }
    }

    private nonisolated static func mergeSummaryEntry(for entry: Entry) -> Entry {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "HH:mm:ss"
        let range = "\(formatter.string(from: entry.date))–\(formatter.string(from: entry.lastDate))"
        return Entry(
            id: UUID(),
            date: entry.lastDate,
            level: entry.level,
            category: entry.category,
            message: "\(entry.message) ×\(entry.repeatCount)（\(range)）",
            detail: "合并汇总：同文案共 \(entry.repeatCount) 次（\(range)），首条明细见首行",
            runCategory: entry.runCategory,
            importance: entry.importance,
            repeatCount: 1,
            lastDate: entry.lastDate,
            mergeSummarized: true,
            mergeKey: entry.mergeKey)
    }

    /// JSON 落盘合并：前台 3 秒、后台 10 秒一次
    /// （发热治理 H27，后台播放的切歌日志不再每
    /// 3 秒全量编码 500 条）：内存 entries 即时更新
    /// （导出走内存）；文本日志 1 秒合并批量写，error
    /// 级别与进后台时同步刷盘（崩溃前关键行不丢），
    /// 分享取文件前同步刷盘；目录修剪随合并落盘一起做。
    private nonisolated func schedulePersist() {
        let scheduled = storage.withLock { state -> (DispatchWorkItem, TimeInterval) in
            state.persistWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.persistNow() }
            state.persistWork = work
            return (work, state.inBackground ? 10 : 3)
        }
        Self.textLogQueue.asyncAfter(deadline: .now() + scheduled.1, execute: scheduled.0)
    }

    /// 在文本写队列上执行：编码锁内快照全量原子写，
    /// 随即修剪文本日志（与写文件同序）。
    private nonisolated func persistNow() {
        // 历史合并落定前不写 JSON：快照只有合并前
        // 的新行，写盘会覆盖尚未读完的历史文件
        // （fix166）；落定时 scheduleInitialLoad 会
        // 重新 schedulePersist 补写全量。
        let snapshot = storage.withLock { state -> [Entry]? in
            state.initialLoadSettled ? state.entries : nil
        }
        guard let snapshot else { return }
        let url = fileURL
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(snapshot) {
            // fileURL 的父目录同样只在首次解析时创建，
            // 写前确保存在，避免同类静默丢盘。
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
        Self.trimTextLogs(in: logsDirectory)
    }

    func clear() {
        storage.withLock { state in
            // 历史合并未落定时先置位：随后到达的合并
            // 跳过，不复活刚清掉的历史（fix166）。
            state.initialLoadSettled = true
            state.persistWork?.cancel()
            state.persistWork = nil
            state.textFlushWork?.cancel()
            state.textFlushWork = nil
            state.pendingText.removeAll()
            state.entries.removeAll(keepingCapacity: false)
            state.publishScheduled = false
        }
        entries.removeAll(keepingCapacity: false)
        let jsonURL = fileURL
        let directory = logsDirectory
        Self.textLogQueue.sync {
            let fileManager = FileManager.default
            try? fileManager.removeItem(at: jsonURL)
            // 只删目录内文件、不删目录本身：logsDirectory
            // 只解析创建一次，目录被删后本会话后续文本
            // 日志会因目录不存在而全部丢失。
            if let contents = try? fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil) {
                for url in contents {
                    try? fileManager.removeItem(at: url)
                }
            }
            try? fileManager.createDirectory(
                at: directory, withIntermediateDirectories: true)
        }
    }

    /// 落盘目录：App 的 Documents/EchoLogs。Info.plist 已开启
    /// `UIFileSharingEnabled`，用户可以在 iPhone「文件」App →
    /// 我的 iPhone → Echo Music → EchoLogs 里直接拿到日志文件转发。
    /// 目录只解析一次（静态一次性初始化，任意线程可读）：
    /// 旧实现每次取用都在主线程跑 createDirectory，主
    /// actor 同步路径上不该有文件 IO。
    nonisolated private static let logsDirectoryURL: URL = {
        let fileManager = FileManager.default
        let base = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directory = base.appendingPathComponent("EchoLogs", isDirectory: true)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }()

    nonisolated var logsDirectory: URL { Self.logsDirectoryURL }

    /// 日志文件名（build131）：Cyanic-年月日.log；
    /// 单文件超过 5MB 归档时加 8 位随机后缀区分
    /// （Cyanic-20261217-668b2ae2.log）。旧 Echo-*
    /// 文件不改名，列表与详情照常可读。
    nonisolated static func logFileName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd"
        return "Cyanic-\(formatter.string(from: date)).log"
    }

    struct LogFile: Identifiable, Hashable, Sendable {
        let url: URL
        let byteCount: Int64
        let modifiedAt: Date

        var id: String { url.path }
        var name: String { url.lastPathComponent }
    }

    /// 日志目录内全部 .log 文件（新 Cyanic-* 与旧
    /// Echo-*、崩溃现场文件），按修改时间倒序。
    /// 取列表前先刷盘，当日文件大小如实。
    func logFiles() -> [LogFile] {
        flushTextLogSync()
        guard let urls = try? fileManager.contentsOfDirectory(
            at: logsDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]) else { return [] }
        var files: [LogFile] = []
        for url in urls where url.pathExtension.lowercased() == "log" {
            let values = try? url.resourceValues(
                forKeys: [.fileSizeKey, .contentModificationDateKey])
            let byteCount = Int64(values?.fileSize ?? 0)
            // Skip the empty file currentLogFileURL creates
            // for sharing; it is not a real log yet.
            guard byteCount > 0 else { continue }
            files.append(LogFile(
                url: url,
                byteCount: byteCount,
                modifiedAt: values?.contentModificationDate ?? .distantPast))
        }
        files.sort { $0.modifiedAt > $1.modifiedAt }
        return files
    }

    /// 按天滚动的纯文本日志，分享时直接给这个文件。
    /// 取文件前先把缓冲刷盘，保证分享到的不丢行。
    var currentLogFileURL: URL {
        flushTextLogSync()
        // 写前确保目录存在：目录只在首次解析时创建，
        // 清空日志或外部删除后不再重建会丢本会话日志。
        try? fileManager.createDirectory(
            at: logsDirectory, withIntermediateDirectories: true)
        let url = logsDirectory.appendingPathComponent(Self.logFileName(for: Date()))
        if !fileManager.fileExists(atPath: url.path) {
            try? Data().write(to: url, options: .atomic)
        }
        return url
    }

    func exportData() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let snapshot = storage.withLock { $0.entries }
        return (try? encoder.encode(snapshot)) ?? Data("[]".utf8)
    }

    /// 文本写缓冲的 1 秒合并调度：格式化与写文件在
    /// 后台串行队列批量执行；error 行由 append 立即
    /// 刷盘不等窗口。入队全异步，主线程不被后台 IO
    /// 堵住（build144 看门狗杀的同类隐患）。
    private nonisolated func scheduleTextFlush() {
        let work = storage.withLock { state -> DispatchWorkItem? in
            guard state.textFlushWork == nil else { return nil }
            let item = DispatchWorkItem { [weak self] in
                self?.storage.withLock { $0.textFlushWork = nil }
                self?.flushTextLog()
            }
            state.textFlushWork = item
            return item
        }
        if let work {
            Self.textLogQueue.asyncAfter(deadline: .now() + 1, execute: work)
        }
    }

    private nonisolated func flushTextLog() {
        let batch = storage.withLock { state -> [Entry] in
            let drained = state.pendingText
            state.pendingText.removeAll()
            return drained
        }
        guard !batch.isEmpty else { return }
        let directory = logsDirectory
        Self.textLogQueue.async {
            Self.writeTextEntries(batch, in: directory)
            // build130：修剪随刷盘执行（串行队列内
            // 与写文件同序），持续 append 也不会饿死。
            Self.trimTextLogs(in: directory)
        }
    }

    private nonisolated func flushTextLogSync() {
        // 同步刷盘（分享/进后台/取文件）前先关闭全部
        // 合并：汇总行（×N 与首末时间）随本次刷盘
        // 落文件，导出不丢计数。
        let batch = storage.withLock { state -> [Entry] in
            Self.collectMergeSummaries(state: &state, onlyExpired: false, now: Date())
            let drained = state.pendingText
            state.pendingText.removeAll()
            return drained
        }
        schedulePersist()
        guard !batch.isEmpty else { return }
        let directory = logsDirectory
        Self.textLogQueue.sync {
            Self.writeTextEntries(batch, in: directory)
        }
    }

    private nonisolated static func writeTextEntries(_ batch: [Entry], in directory: URL) {
        let fileManager = FileManager.default
        // 写前确保目录存在（与 currentLogFileURL 同
        // 口径）：目录缺失时 Data.write/FileHandle 都会
        // 静默失败，本会话文本日志全丢。
        try? fileManager.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(logFileName(for: Date()))
        if !fileManager.fileExists(atPath: url.path) {
            try? Data().write(to: url, options: .atomic)
        }
        if let attributes = try? fileManager.attributesOfItem(atPath: url.path),
           let size = attributes[.size] as? Int, size > 5 * 1024 * 1024 {
            let suffix = String(UUID().uuidString.prefix(8)).lowercased()
            let archive = directory.appendingPathComponent(
                "\(url.deletingPathExtension().lastPathComponent)-\(suffix).log")
            try? fileManager.moveItem(at: url, to: archive)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        var text = ""
        for entry in batch {
            // 行格式：[时间] [级别] [重要性] [运行分类] [文本分类] 文案；
            // 合并汇总行文案自带 ×N（首–末）。
            text += "[\(formatter.string(from: entry.date))] [\(entry.level.rawValue.uppercased())] [\(entry.importance.rawValue)] [\(entry.runCategory.rawValue)] [\(entry.category)] \(entry.message)\n"
            if let detail = entry.detail {
                for part in detail.split(separator: "\n") {
                    text += "    \(part)\n"
                }
            }
        }
        guard let data = text.data(using: .utf8) else { return }
        if fileManager.fileExists(atPath: url.path),
           let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// build130：修剪改为按修改时间保留最近 7 天且
    /// 总量 ≤20MB（旧口径按文件名字典序留 7 个，
    /// 同日归档名含 UUID 顺序不严格）；修剪挂到每
    /// 次文本刷盘后执行，不再只挂 3 秒防抖后（持续
    /// append 时防抖被反复重置、修剪会被饿死）。
    private nonisolated static func trimTextLogs(in directory: URL) {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        var logs: [(url: URL, modified: Date, size: Int64)] = []
        for url in files where url.pathExtension.lowercased() == "log" {
            let values = try? url.resourceValues(
                forKeys: [.contentModificationDateKey, .fileSizeKey])
            logs.append((url,
                         values?.contentModificationDate ?? .distantPast,
                         Int64(values?.fileSize ?? 0)))
        }
        logs.sort { $0.modified < $1.modified }
        let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
        var total = logs.reduce(Int64(0)) { $0 + $1.size }
        let byteBudget: Int64 = 20 * 1024 * 1024
        for entry in logs {
            let expired = entry.modified < cutoff
            guard expired || total > byteBudget else { continue }
            // 最新一个文件永远保留（当日日志正在写）。
            guard entry.url != logs.last?.url else { continue }
            try? fileManager.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    nonisolated private static let jsonFileURL: URL = {
        let fileManager = FileManager.default
        let root = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoMusic", isDirectory: true)
        try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        return root.appendingPathComponent("diagnostic-logs.json")
    }()

    private nonisolated var fileURL: URL { Self.jsonFileURL }

    /// 首帧后后台解码历史日志并合并：读文件与 JSON
    /// 解码在 detached 任务执行（Entry 为 Sendable），
    /// 合并回主线程发布镜像。合并前 append 的新行在
    /// 缓冲中保留，按 id 去重后按时间倒序拼回（新行
    /// 时间不早于历史行，排序后口径与原 load 一致）。
    private func scheduleInitialLoad() {
        let url = fileURL
        Task { @MainActor [weak self] in
            await StartupTiming.waitForFirstFrame()
            let loaded = await Task.detached(priority: .utility) {
                () -> [Entry] in
                guard let data = try? Data(contentsOf: url) else { return [] }
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                return Array((try? decoder.decode([Entry].self, from: data))?.prefix(Self.maxEntries) ?? [])
            }.value
            guard let self else { return }
            let merged = storage.withLock { state -> Bool in
                guard !state.initialLoadSettled else { return false }
                state.initialLoadSettled = true
                guard !loaded.isEmpty else { return true }
                let bufferedIDs = Set(state.entries.map(\.id))
                let older = loaded.filter { !bufferedIDs.contains($0.id) }
                state.entries = Array(
                    (state.entries + older)
                        .sorted { $0.date > $1.date }
                        .prefix(Self.maxEntries))
                return true
            }
            guard merged else { return }
            publishSnapshot()
            schedulePersist()
        }
    }
}

// MARK: - 旧日志兼容解码

extension DiagnosticLogStore.Entry {
    /// 兼容旧版 JSON（无 runCategory/importance/合并
    /// 字段）：新字段全部 decodeIfPresent，缺失时
    /// 按旧 category 文本/关键词归类、按三级判定表
    /// 的 legacy 口径归级（失败/错误/超时类归重要，
    /// 其余普通）；枚举按字符串解码再映射，未知值
    /// 回退默认值，解码不因新旧字段差异失败。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        date = try container.decode(Date.self, forKey: .date)
        level = (try container.decodeIfPresent(String.self, forKey: .level))
            .flatMap(DiagnosticLogStore.Level.init(rawValue:)) ?? .info
        category = try container.decode(String.self, forKey: .category)
        message = try container.decode(String.self, forKey: .message)
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
        runCategory = (try container.decodeIfPresent(String.self, forKey: .runCategory))
            .flatMap(DiagnosticLogCategory.init(rawValue:))
            ?? DiagnosticLogCategory.inferred(fromLegacyCategory: category, message: message)
        importance = (try container.decodeIfPresent(String.self, forKey: .importance))
            .flatMap(DiagnosticLogImportance.init(rawValue:))
            ?? DiagnosticLogImportance.derived(
                level: level, runCategory: runCategory,
                category: category, message: message, legacy: true)
        repeatCount = max(1, try container.decodeIfPresent(Int.self, forKey: .repeatCount) ?? 1)
        lastDate = try container.decodeIfPresent(Date.self, forKey: .lastDate) ?? date
        mergeSummarized = try container.decodeIfPresent(Bool.self, forKey: .mergeSummarized) ?? false
        mergeKey = try container.decodeIfPresent(String.self, forKey: .mergeKey)
            ?? Self.mergeKey(level: level, category: category, runCategory: runCategory, message: message)
    }
}
