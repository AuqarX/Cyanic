import CryptoKit
import Foundation
import SwiftUI
import ImageIO

/// 主色提取结果（占位底色用）：8x8 降采样平均色。
struct DominantColorRGB: Sendable {
    var red: Double
    var green: Double
    var blue: Double
}

/// 主色存储：按归一缓存键保存，锁保护、容量封顶。
/// 封面解码时顺带提取，图片内存被淘汰后占位仍能
/// 以主色打底，不再闪灰块。
final class DominantColorStore: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: DominantColorRGB] = [:]

    func color(forKey key: String) -> DominantColorRGB? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    func store(_ color: DominantColorRGB, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        if storage.count >= 1024 { storage.removeAll(keepingCapacity: true) }
        storage[key] = color
    }
}

/// 受保护磁盘键集合（fix205）：当前曲与下一首封面
/// 的磁盘文件名，锁保护、整表替换。淘汰路径只读
/// 快照，不阻塞登记方。
final class ProtectedDiskKeys: @unchecked Sendable {
    private let lock = NSLock()
    private var names: Set<String> = []

    func replace(_ newNames: Set<String>) {
        lock.lock()
        defer { lock.unlock() }
        names = newNames
    }

    func snapshot() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return names
    }
}

/// 缓存键备忘：归一化 + MD5 按 URL 全串备忘，行
/// 渲染期同步查缓存不重复付字符串处理。
final class CacheKeyMemo: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    func value(for urlString: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[urlString]
    }

    func store(_ key: String, for urlString: String) {
        lock.lock()
        defer { lock.unlock() }
        if storage.count >= 2048 { storage.removeAll(keepingCapacity: true) }
        storage[urlString] = key
    }
}

/// URL 声明尺寸备忘（发热治理 H40）：bucket() 此前
/// 每请求对 URL 全串跑两轮正则；声明尺寸只由 URL
/// 决定，按全串备忘（含未声明的 0 哨兵）。
final class DeclaredSizeMemo: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Int] = [:]

    func value(for urlString: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return storage[urlString]
    }

    func store(_ size: Int, for urlString: String) {
        lock.lock()
        defer { lock.unlock() }
        if storage.count >= 2048 { storage.removeAll(keepingCapacity: true) }
        storage[urlString] = size
    }
}

/// 驻留档位登记（内存治理 fix166）：NSCache 无枚举
/// 接口，另行登记每个归一键当前驻留的尺寸档，供
/// 「同封面大档互斥」与「进后台削大档」按档淘汰。
/// 登记是尽力而为：NSCache 自行淘汰后登记可能多
/// 记，淘汰多记档位只是空操作；登记条数封顶，
/// 超限整表清空（互斥暂时失效，行为退回现状）。
final class ResidentBucketRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var bucketsByDiskKey: [String: Set<Int>] = [:]

    /// 登记新驻留档位，返回应淘汰的同键大档（大于
    /// 行封面档 160 且不等于新档位）：同封面 768/
    /// 1024/1536 三档并存时单张封面可占约 16MB，
    /// 互斥后只留行档与最新大档，大档切换时从磁盘
    /// 重解码（磁盘保留最高分辨率数据）。
    func record(diskKey: String, bucket: Int) -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        if bucketsByDiskKey.count >= 3000 {
            bucketsByDiskKey.removeAll(keepingCapacity: true)
        }
        var buckets = bucketsByDiskKey[diskKey] ?? []
        var evicted: [Int] = []
        if bucket > 160 {
            evicted = buckets.filter { $0 > 160 && $0 != bucket }
            buckets.subtract(evicted)
        }
        buckets.insert(bucket)
        bucketsByDiskKey[diskKey] = buckets
        return evicted
    }

    /// 移除单个驻留登记（fix222 面 C：字节账本淘汰
    /// 与档位互斥淘汰时同步登记，避免登记与实际驻留
    /// 长期漂移）。
    func forget(diskKey: String, bucket: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard var buckets = bucketsByDiskKey[diskKey] else { return }
        buckets.remove(bucket)
        bucketsByDiskKey[diskKey] = buckets.isEmpty ? nil : buckets
    }

    /// 快照所有大于上限的驻留档位（进后台削档用），
    /// 同时把它们从登记中移除。
    func takeBuckets(above limit: Int) -> [(diskKey: String, bucket: Int)] {
        lock.lock()
        defer { lock.unlock() }
        var taken: [(diskKey: String, bucket: Int)] = []
        for (diskKey, buckets) in bucketsByDiskKey {
            let large = buckets.filter { $0 > limit }
            guard !large.isEmpty else { continue }
            taken += large.map { (diskKey: diskKey, bucket: $0) }
            let kept = buckets.subtracting(large)
            bucketsByDiskKey[diskKey] = kept.isEmpty ? nil : kept
        }
        return taken
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        bucketsByDiskKey.removeAll(keepingCapacity: true)
    }
}

/// 内存总字节账本（fix222 面 C，电池报告 §3.2-13）：
/// NSCache 的 totalCostLimit 是软上限（系统可超发、
/// 视图引用驻留不计入），账本按内存键登记每张驻留
/// 图的像素字节与最近使用序，总量超硬上限时按
/// LRU 淘汰。账本是上界口径：NSCache 自行淘汰后
/// 账本可能多记，多记键的淘汰只是空操作且随条目
/// 周转自愈；条数封顶防账本自身膨胀。受保护键
/// （当前/下一首封面，fix205 豁免口径）永不被账本
/// 淘汰选中。
final class MemoryByteLedger: @unchecked Sendable {
    private struct Entry {
        let diskKey: String
        let cost: Int
        var sequence: Int
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var totalBytes = 0
    private var sequence = 0

    /// 登记（或刷新）一个驻留键，返回超限时应淘汰
    /// 的内存键（LRU 序，受保护 diskKey 与刚登记键
    /// 豁免）。淘汰后总量回落到上限内（受保护驻留
    /// 本身超限时只淘汰到无可淘汰为止，不动受保护）。
    func record(memoryKey: String, diskKey: String, cost: Int,
                hardCapBytes: Int, protectedDiskKeys: Set<String>) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        if entries.count >= 4000 {
            entries.removeAll(keepingCapacity: true)
            totalBytes = 0
        }
        sequence += 1
        if let old = entries[memoryKey] {
            totalBytes -= old.cost
        }
        entries[memoryKey] = Entry(diskKey: diskKey, cost: max(cost, 0),
                                   sequence: sequence)
        totalBytes += max(cost, 0)
        guard totalBytes > hardCapBytes else { return [] }
        let evictable = entries
            .filter { key, entry in
                key != memoryKey && !protectedDiskKeys.contains(entry.diskKey)
            }
            .sorted { $0.value.sequence < $1.value.sequence }
        var evicted: [String] = []
        for (key, entry) in evictable {
            guard totalBytes > hardCapBytes else { break }
            entries[key] = nil
            totalBytes -= entry.cost
            evicted.append(key)
        }
        return evicted
    }

    /// 命中刷新使用序（LRU 近似：同步查图路径调用，
    /// 锁内只改序号）。
    func touch(memoryKey: String) {
        lock.lock()
        defer { lock.unlock() }
        guard entries[memoryKey] != nil else { return }
        sequence += 1
        entries[memoryKey]?.sequence = sequence
    }

    func remove(memoryKey: String) {
        lock.lock()
        defer { lock.unlock() }
        if let old = entries.removeValue(forKey: memoryKey) {
            totalBytes -= old.cost
        }
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll(keepingCapacity: true)
        totalBytes = 0
    }

    var residentBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return totalBytes
    }
}

/// 预取队列条目（fix223 F10）：URL + 请求档 +
/// 归一身份键（跨批去重）。
private struct PrefetchItem: Sendable {
    let url: URL
    let maxPixelSize: Int?
    let identity: String
}

/// 全局预取调度（fix223 F10）：单 worker 双车道
/// （urgent 滚动窗口优先于 normal 首屏批量），
/// 每批 12 张、批内并发 4、批间 60ms 让行；
/// 队列内按身份去重，worker 排空后自停、下一
/// 次入队重启。tab 过渡期 worker 先等过渡结束
/// （fix176 口径保留在 worker 启动处）。
private final class PrefetchScheduler: @unchecked Sendable {
    static let shared = PrefetchScheduler()

    private let lock = NSLock()
    private var urgentQueue: [PrefetchItem] = []
    private var normalQueue: [PrefetchItem] = []
    private var queuedIdentities: Set<String> = []
    private var workerActive = false

    func enqueue(_ items: [PrefetchItem], urgent: Bool) {
        lock.lock()
        for item in items where queuedIdentities.insert(item.identity).inserted {
            if urgent {
                urgentQueue.append(item)
            } else {
                normalQueue.append(item)
            }
        }
        let shouldStart = !workerActive
            && (!urgentQueue.isEmpty || !normalQueue.isEmpty)
        if shouldStart {
            workerActive = true
        }
        lock.unlock()
        guard shouldStart else { return }
        Task.detached(priority: .utility) {
            await TabTransitionGate.shared.waitUntilIdle()
            await self.runWorker()
        }
    }

    private func takeBatch() -> [PrefetchItem]? {
        lock.lock()
        defer { lock.unlock() }
        let batch: [PrefetchItem]
        if !urgentQueue.isEmpty {
            batch = Array(urgentQueue.prefix(12))
            urgentQueue.removeFirst(batch.count)
        } else if !normalQueue.isEmpty {
            batch = Array(normalQueue.prefix(12))
            normalQueue.removeFirst(batch.count)
        } else {
            workerActive = false
            return nil
        }
        for item in batch {
            queuedIdentities.remove(item.identity)
        }
        return batch
    }

    private func runWorker() async {
        while let batch = takeBatch() {
            await withTaskGroup(of: Void.self) { group in
                var iterator = batch.makeIterator()
                func enqueueNext() {
                    guard let item = iterator.next() else { return }
                    group.addTask {
                        _ = await ImageCache.shared.image(
                            for: item.url,
                            maxPixelSize: item.maxPixelSize
                        )
                    }
                }
                for _ in 0..<min(4, batch.count) { enqueueNext() }
                for await _ in group { enqueueNext() }
            }
            // 批间让行：把连接与解码带宽还给可见
            // 加载与滚动帧，下一批 60ms 后再起。
            try? await Task.sleep(for: .milliseconds(60))
        }
    }
}

/// Two-tier (memory + disk) image cache with in-flight request coalescing.
actor ImageCache {
    static let shared = ImageCache()

    private nonisolated(unsafe) let memory = NSCache<NSString, PlatformImage>()
    private nonisolated(unsafe) let bucketRegistry = ResidentBucketRegistry()
    private nonisolated(unsafe) let byteLedger = MemoryByteLedger()
    /// 封面内存缓存总字节硬上限（fix222 面 C，电池
    /// 报告 §3.2-13；fix249 面B⑥ 改口径）：分档软
    /// 上限（NSCache totalCostLimit，32–40MB）的
    /// 1.5 倍。旧 150MB 绝对天花板距软上限太远，
    /// NSCache 超发与视图引用驻留可涨到软上限数倍
    /// 才被账本拦下；1.5 倍给系统超发留半档余量、
    /// 同时把失控驻留封在软上限量级。淘汰豁免
    /// 当前/下一首封面（fix205 protectedDiskFileNames
    /// 口径）。
    private static var memoryHardCapBytes: Int {
        DeviceMemoryTier.current.imageCacheCostLimit * 3 / 2
    }
    private nonisolated(unsafe) let colorStore = DominantColorStore()
    private nonisolated(unsafe) let keyMemo = CacheKeyMemo()
    private let diskURL: URL
    private var inflight: [String: Task<(image: PlatformImage?, fetchedLongEdge: Int?, storedLongEdge: Int, networkFailed: Bool), Never>] = [:]
    /// 失败负缓存（fix223 B12）：网络获取失败
    /// （传输失败/非 2xx/解码失败）的 diskKey
    /// 记 5 分钟冷却，冷却期内只走磁盘小图
    /// 回退、不再发网络请求，坏封面在列表
    /// 滚动中不再逐次重拉。成功获取即清冷却；
    /// 取消不记（切歌取消不是源缺陷）。会话
    /// 内有效，条数封顶 1024（满时先清过期）。
    private var failureCooldownUntil: [String: Date] = [:]
    private static let failureCooldownTTL: TimeInterval = 5 * 60
    /// 已确认原图即小于请求档的键：磁盘数据就是最大
    /// 分辨率，不再为凑档位重复拉网络（会话内有效）。
    private var maxedDiskKeys: Set<String> = []
    /// 磁盘层预算（build130 长时退化治理）：此前磁盘
    /// 缓存只进不出、无上限，长时使用目录无限增长。
    /// 上限 300MB，超限按修改时间从旧到新淘汰；
    /// 落盘计数触发检查（fix173 起每 200 次写且
    /// 间隔 ≥300 秒，后台队列枚举，滚动路径零负担）。
    private static let diskBudgetBytes: Int64 = 300 * 1024 * 1024
    private var writesSinceTrim = 0
    private var lastTrimAt = Date.distantPast

    private init() {
        // 内存分档上限（内存优化 B 组，fix166 收高档
        // 至 44MB/560，fix173 再收至 36MB/480）：只改
        // 上限，取图、解码与磁盘
        // 层行为不变；同封面大档互斥与进后台削档
        // 见 ResidentBucketRegistry 与 trimLargeBuckets。
        let tier = DeviceMemoryTier.current
        memory.countLimit = tier.imageCacheCountLimit
        // fix222 面 C / fix249 面B⑥：软上限为分档值，
        // 硬顶为软上限 1.5 倍、由 MemoryByteLedger
        // 强制执行（min 保留作口径自洽兜底）。
        memory.totalCostLimit = min(tier.imageCacheCostLimit,
                                    Self.memoryHardCapBytes)
        MemoryWarningReclaimer.install()
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        diskURL = caches.appendingPathComponent("im.missuo.Kumone/images", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskURL, withIntermediateDirectories: true)
        // 启动时先收一遍存量超限部分（旧版本无上限
        // 攒下的目录），后台执行不挡首帧。
        let directory = diskURL
        Task.detached(priority: .utility) {
            Self.trimDiskCache(in: directory)
        }
    }

    /// 磁盘缓存统计（诊断采样用）：文件数与总字节。
    nonisolated static func diskStats() -> (files: Int, bytes: Int64) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let directory = caches.appendingPathComponent("im.missuo.Kumone/images", isDirectory: true)
        return directoryStats(directory)
    }

    nonisolated static func directoryStats(_ directory: URL) -> (files: Int, bytes: Int64) {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]) else { return (0, 0) }
        var files = 0
        var bytes: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            files += 1
            bytes += Int64(values.fileSize ?? 0)
        }
        return (files, bytes)
    }

    /// 超预算淘汰：按修改时间升序删最旧文件，直到
    /// 回到预算内。只删缓存文件，不碰用户数据。
    private nonisolated static func trimDiskCache(in directory: URL) {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]) else { return }
        var entries: [(url: URL, size: Int64, modified: Date)] = []
        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(
                forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            let size = Int64(values.fileSize ?? 0)
            total += size
            entries.append((url, size, values.contentModificationDate ?? .distantPast))
        }
        guard total > diskBudgetBytes else { return }
        // fix205：当前曲与下一首的封面文件豁免修剪，
        // 与数据缓存 LRU 淘汰同口径。
        let protectedNames = ImageCache.shared.protectedDiskFileNames()
        entries.sort { $0.modified < $1.modified }
        for entry in entries {
            if total <= diskBudgetBytes { break }
            if protectedNames.contains(entry.url.lastPathComponent) { continue }
            try? fileManager.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    /// 落盘计数触发修剪检查（fix173 能耗）：原每 50
    /// 次写枚举全目录（真机 4407 个文件逐个 stat），
    /// 目录贴预算运行时枚举后无事可删、纯 IO。改为
    /// 每 200 次写且距上次修剪 ≥300 秒才枚举；预算
    /// 超限最多滞后 300 秒回收，磁盘占用有界性不变
    /// （单次写入量级 KB–MB，300 秒内新增远小于预算
    /// 余量）。启动修剪不受此门控。
    private func noteDiskWrite() {
        writesSinceTrim += 1
        guard writesSinceTrim >= 200 else { return }
        let now = Date()
        guard now.timeIntervalSince(lastTrimAt) >= 300 else { return }
        writesSinceTrim = 0
        lastTrimAt = now
        let directory = diskURL
        Task.detached(priority: .utility) {
            Self.trimDiskCache(in: directory)
        }
    }

    /// 按显示尺寸分档解码（性能治理，审计 #5）：内存缓存键
    /// 带尺寸档，48pt 行封面不再解出 1024px 位图挤爆
    /// 64MB 缓存。磁盘键归一（#137）：同封面多尺寸
    /// URL 归一到同一条目，磁盘只保留一份最高分辨率
    /// 数据，各档从同一份降采样，不再多尺寸重复下载
    /// 与重复条目。磁盘数据分辨率不足请求档时走网络
    /// 升级（拉请求尺寸并在分辨率更高时覆盖落盘），
    /// 小图数据不冒充大图档位长期糊图；原图本身即
    /// 小于请求档时标记已达最大分辨率，后续直接用
    /// 磁盘数据。maxPixelSize 为 nil 时从 URL 的尺寸
    /// 参数推导（resizedImageURL 的 param=/WxH 形态），
    /// 推导不出按 1024 档（播放页大图口径）。
    /// fetchTimeout（fix205）：锁屏封面获取专用超时。
    /// 默认 nil 走 URLSession.shared 60 秒请求超时；封面
    /// 路径传约 8 秒，慢 CDN 不再把切歌后的无封面窗口
    /// 拉到分钟级。带超时的请求用独立在途键，不与无
    /// 超时的普通获取合并（合并会让 8 秒界失效）。
    func image(for url: URL, maxPixelSize: Int? = nil, fetchTimeout: TimeInterval? = nil) async -> PlatformImage? {
        let bucket = Self.bucket(maxPixelSize: maxPixelSize, url: url)
        let diskKey = Self.cacheKey(for: url, memo: keyMemo)
        let key = Self.memoryKey(diskKey: diskKey, bucket: bucket)
        if let cached = memory.object(forKey: key as NSString) {
            byteLedger.touch(memoryKey: key)
            return cached
        }
        // 在途合并键与内存键分离：带超时的请求不与无
        // 超时请求合并（8 秒界不被 60 秒在途拖住），
        // 内存读写仍走同一键。
        let inflightKey = fetchTimeout != nil ? key + "|t" : key
        if let existing = inflight[inflightKey] {
            return await existing.value.image
        }
        // fix223 B12: inside the failure cooldown
        // the network leg is skipped entirely; the
        // disk fallbacks below still serve a
        // smaller stored image when one exists.
        let skipNetwork = failureCooldownUntil[diskKey].map { $0 > Date() } ?? false
        // 大档复用（fix223 F9）：同封面已有更大档
        // 位图驻留内存时，降采样复用给小档，不回
        // 磁盘重解（同封面多档各解一次是浏览段重
        // 复解码与淘汰重解的来源）。驻留图实际长
        // 边已不大于请求档时直接复用原图、不另占
        // 一份内存账。降采样失败回落磁盘/网络路。
        if let larger = largerResidentImage(diskKey: diskKey, bucket: bucket) {
            if larger.longEdge <= bucket {
                byteLedger.touch(memoryKey: larger.memoryKey)
                return larger.image
            }
            let downsampleTask = Task.detached(priority: .userInitiated) { () -> (image: PlatformImage?, fetchedLongEdge: Int?, storedLongEdge: Int, networkFailed: Bool) in
                (Self.downsampled(larger.image, maxPixelSize: bucket), nil, larger.longEdge, false)
            }
            inflight[inflightKey] = downsampleTask
            let downsampled = await downsampleTask.value
            inflight[inflightKey] = nil
            if let image = downsampled.image {
                storeInMemory(image, memoryKey: key, diskKey: diskKey, bucket: bucket)
                return image
            }
        }

        // Detached: disk reads and bitmap decoding must not serialise on this actor, and the
        // image is decoded here so scrolling never pays for decompression on the main thread.
        let acceptStored = maxedDiskKeys.contains(diskKey)
        let legacyKey = Self.legacyCacheKey(for: url)
        let task = Task.detached(priority: .userInitiated) { [diskURL, colorStore] () -> (image: PlatformImage?, fetchedLongEdge: Int?, storedLongEdge: Int, networkFailed: Bool) in
            let fileURL = diskURL.appendingPathComponent(diskKey)
            var storedData: Data?
            var storedLongEdge = 0
            if let data = try? Data(contentsOf: fileURL) {
                storedData = data
                storedLongEdge = Self.pixelLongEdge(of: data) ?? 0
                if acceptStored || storedLongEdge >= bucket || storedLongEdge == 0,
                   let image = Self.decoded(data: data, maxPixelSize: bucket) {
                    Self.touchDiskFile(fileURL)
                    Self.storeDominantColor(of: image, diskKey: diskKey, store: colorStore)
                    return (image, nil, storedLongEdge, false)
                }
            }
            // 旧版全 URL 键遗留文件：分辨率足够则迁移到
            // 归一键直接使用，不让升级首启冷缓存。
            var legacyData: Data?
            var legacyLongEdge = 0
            let legacyURL = diskURL.appendingPathComponent(legacyKey)
            if legacyKey != diskKey, let data = try? Data(contentsOf: legacyURL) {
                legacyData = data
                legacyLongEdge = Self.pixelLongEdge(of: data) ?? 0
                if legacyLongEdge >= bucket || legacyLongEdge == 0,
                   let image = Self.decoded(data: data, maxPixelSize: bucket) {
                    try? data.write(to: fileURL, options: .atomic)
                    try? FileManager.default.removeItem(at: legacyURL)
                    Self.storeDominantColor(of: image, diskKey: diskKey, store: colorStore)
                    return (image, nil, legacyLongEdge, false)
                }
            }
            let fallbackLongEdge = max(storedLongEdge, legacyLongEdge)
            // fix222 面 C：封面网络分桶（cover）。原实现
            // 此处无任何网络计数，封面流量在电池报告里
            // 不可见；现以 recordNetwork 一次记请求/字节/
            // 失败并入分桶与总计数（防双计约定：新 API
            // 已并入旧总计数，不再叠加 noteNetwork*）。
            // 只加计数，不改获取与重试逻辑。
            let fetchedResponse: (Data, URLResponse)?
            if skipNetwork {
                fetchedResponse = nil
            } else if let fetchTimeout {
                var request = URLRequest(url: url)
                request.timeoutInterval = fetchTimeout
                fetchedResponse = try? await URLSession.shared.data(for: request)
            } else {
                fetchedResponse = try? await URLSession.shared.data(from: url)
            }
            if let (data, response) = fetchedResponse,
               (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
               let image = Self.decoded(data: data, maxPixelSize: bucket) {
                BatteryUsageStore.shared.recordNetwork(
                    bucket: .cover, bytesIn: Int64(data.count), bytesOut: 0, failed: false)
                let fetchedLongEdge = Self.pixelLongEdge(of: data) ?? 0
                // 只在新数据分辨率更高时落盘覆盖：归一键
                // 下磁盘只保留一份最高分辨率数据。
                if fetchedLongEdge > fallbackLongEdge {
                    try? data.write(to: fileURL, options: .atomic)
                    if legacyKey != diskKey {
                        try? FileManager.default.removeItem(at: legacyURL)
                    }
                }
                Self.storeDominantColor(of: image, diskKey: diskKey, store: colorStore)
                return (image, fetchedLongEdge, fallbackLongEdge, false)
            }
            // fix222 面 C：封面获取失败分桶（传输失败 /
            // 非 2xx / 解码失败同记 failed，字节按实际
            // 收到记）。冷却跳过时无请求发出、不记
            // 分桶（fix223 B12）。
            let networkFailed = !skipNetwork && !Task.isCancelled
            if !skipNetwork {
                if let (data, _) = fetchedResponse {
                    BatteryUsageStore.shared.recordNetwork(
                        bucket: .cover, bytesIn: Int64(data.count), bytesOut: 0, failed: true)
                } else {
                    BatteryUsageStore.shared.recordNetwork(
                        bucket: .cover, bytesIn: 0, bytesOut: 0, failed: true)
                }
            }
            // 网络失败：退回磁盘小图数据（糊图好过无图）。
            if let storedData, let image = Self.decoded(data: storedData, maxPixelSize: bucket) {
                Self.storeDominantColor(of: image, diskKey: diskKey, store: colorStore)
                return (image, nil, storedLongEdge, networkFailed)
            }
            if let legacyData, let image = Self.decoded(data: legacyData, maxPixelSize: bucket) {
                Self.storeDominantColor(of: image, diskKey: diskKey, store: colorStore)
                return (image, nil, legacyLongEdge, networkFailed)
            }
            return (nil, nil, fallbackLongEdge, networkFailed)
        }
        inflight[inflightKey] = task
        let result = await task.value
        inflight[inflightKey] = nil
        // fix223 B12: a network failure (even one
        // masked by a disk fallback image) starts
        // the 5-minute cooldown; a successful
        // fetch clears it. Disk-only hits neither
        // start nor clear it.
        if result.networkFailed {
            if failureCooldownUntil.count >= 1024 {
                let now = Date()
                failureCooldownUntil = failureCooldownUntil.filter { $0.value > now }
                if failureCooldownUntil.count >= 1024 {
                    failureCooldownUntil.removeAll(keepingCapacity: true)
                }
            }
            failureCooldownUntil[diskKey] = Date().addingTimeInterval(Self.failureCooldownTTL)
        } else if result.fetchedLongEdge != nil {
            failureCooldownUntil[diskKey] = nil
        }
        // 拉到的原图不比磁盘已有更大：标记已达最大
        // 分辨率，后续请求直接用磁盘数据，不再为凑
        // 档位重复拉网络。
        if let fetched = result.fetchedLongEdge, fetched <= result.storedLongEdge {
            // 封顶（内存优化 B 组）：会话内备忘加 4096 条
            // 上限，与 CacheKeyMemo 的整表清空口径一致；
            // 该集合只作「已达磁盘上限」备忘，清空后至多
            // 多一次磁盘检查，行为等价。
            if maxedDiskKeys.count >= 4096 { maxedDiskKeys.removeAll(keepingCapacity: true) }
            maxedDiskKeys.insert(diskKey)
        }
        if let image = result.image {
            storeInMemory(image, memoryKey: key, diskKey: diskKey, bucket: bucket)
            // 磁盘修剪计数（build130）：磁盘命中也计
            // 数只会让检查略提前，修剪本身幂等。
            noteDiskWrite()
            return image
        }
        return nil
    }

    /// LRU 近似（build130 复核 P3-14）：磁盘命中时把
    /// 修改时间刷到现在（仅当已超过一天，避免每次
    /// 读都写元数据），按修改时间淘汰时常读旧图
    /// 不被误杀。
    private nonisolated static func touchDiskFile(_ fileURL: URL) {
        if let modified = (try? fileURL.resourceValues(
            forKeys: [.contentModificationDateKey]))?.contentModificationDate,
           Date().timeIntervalSince(modified) > 86_400 {
            try? FileManager.default.setAttributes(
                [.modificationDate: Date()], ofItemAtPath: fileURL.path)
        }
    }

    /// 图片数据长边像素（只读文件头，不解码位图）：
    /// 归一键下判断磁盘数据分辨率是否够请求档。
    private nonisolated static func pixelLongEdge(of data: Data) -> Int? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as NSDictionary?,
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else { return nil }
        return max(width.intValue, height.intValue)
    }

    /// 主色提取（#137）：已提取过直接跳过；新解码图
    /// 降采样到 8x8 取平均色，成本可忽略。
    private nonisolated static func storeDominantColor(
        of image: PlatformImage, diskKey: String, store: DominantColorStore
    ) {
        guard store.color(forKey: diskKey) == nil,
              let color = dominantColor(of: image) else { return }
        store.store(color, forKey: diskKey)
    }

    private nonisolated static func dominantColor(of image: PlatformImage) -> DominantColorRGB? {
        #if os(iOS)
        guard let cgImage = image.cgImage else { return nil }
        #else
        var rect = CGRect(x: 0, y: 0, width: image.size.width, height: image.size.height)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        #endif
        let width = 8
        let height = 8
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        var red = 0.0
        var green = 0.0
        var blue = 0.0
        var count = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Double(pixels[index + 3]) / 255
            guard alpha > 0.05 else { continue }
            // 预乘 alpha 还原（封面多为不透明图，alpha 为 1 时即原值）。
            red += min(Double(pixels[index]) / 255 / alpha, 1)
            green += min(Double(pixels[index + 1]) / 255 / alpha, 1)
            blue += min(Double(pixels[index + 2]) / 255 / alpha, 1)
            count += 1
        }
        guard count > 0 else { return nil }
        return DominantColorRGB(red: red / count, green: green / count, blue: blue / count)
    }

    /// 占位主色（内存）：解码时顺带提取，未提取过
    /// 返回 nil（占位走中性底色）。
    nonisolated func cachedDominantColor(for url: URL) -> Color? {
        guard let rgb = colorStore.color(forKey: Self.cacheKey(for: url, memo: keyMemo)) else { return nil }
        return Color(red: rgb.red, green: rgb.green, blue: rgb.blue)
    }

    /// 视图加载身份键：归一键 + 解码档。同封面换
    /// 尺寸 URL 但同档时身份不变，视图不重跑加载。
    nonisolated func identityKey(for url: URL, maxPixelSize: Int? = nil) -> String {
        let bucket = Self.bucket(maxPixelSize: maxPixelSize, url: url)
        return Self.memoryKey(diskKey: Self.cacheKey(for: url, memo: keyMemo), bucket: bucket)
    }

    private nonisolated static func pixelCost(of image: PlatformImage) -> Int {
        #if os(iOS)
        if let cgImage = image.cgImage {
            return cgImage.width * cgImage.height * 4
        }
        #endif
        return Int(image.size.width * image.size.height * 16)
    }

    /// 尺寸档：请求像素向上取最近档。1536 档供锁屏高清
    /// 喂图（NowPlayingManager 请求 1500px，系统展开态
    /// 按大图渲染）；其余调用方请求 ≤1024，档位不变。
    nonisolated static func bucket(maxPixelSize: Int?, url: URL) -> Int {
        let requested = maxPixelSize ?? declaredPixelSize(from: url) ?? 1024
        return sizeTiers.first { $0 >= requested } ?? 1536
    }

    private nonisolated static let sizeTiers = [96, 128, 160, 256, 384, 480, 512, 768, 1024, 1536]

    /// 大档驻留探查（fix223 F9）：按档位从大到小
    /// 探内存中同封面大于请求档的驻留位图。NSCache
    /// 探查为权威（登记表为尽力而为口径，不依赖）。
    private nonisolated func largerResidentImage(
        diskKey: String, bucket: Int
    ) -> (image: PlatformImage, memoryKey: String, longEdge: Int)? {
        for tier in Self.sizeTiers.reversed() where tier > bucket {
            let tierKey = Self.memoryKey(diskKey: diskKey, bucket: tier)
            if let hit = memory.object(forKey: tierKey as NSString) {
                return (hit, tierKey, Self.pixelLongEdge(of: hit))
            }
        }
        return nil
    }

    private nonisolated static func pixelLongEdge(of image: PlatformImage) -> Int {
        #if os(iOS)
        if let cgImage = image.cgImage {
            return max(cgImage.width, cgImage.height)
        }
        return Int(max(image.size.width, image.size.height) * image.scale)
        #else
        return Int(max(image.size.width, image.size.height))
        #endif
    }

    /// 已驻留位图降采样（fix223 F9）：逐级减半到
    /// 2 倍目标内再终缩放，近似 ImageIO 缩略图
    /// 的面积平均、避免单步大倍率缩小的锯齿；
    /// 与 decoded 同口径（长边封顶、保宽高比）。
    /// macOS 无 CGImage 直达路时返回 nil 回落
    /// 磁盘解码（行为不变）。
    private nonisolated static func downsampled(
        _ image: PlatformImage, maxPixelSize: Int
    ) -> PlatformImage? {
        #if os(iOS)
        guard var current = image.cgImage else { return nil }
        guard max(current.width, current.height) > maxPixelSize else {
            return image
        }
        while max(current.width, current.height) > maxPixelSize * 2 {
            guard let halved = resized(current, scale: 0.5) else {
                return nil
            }
            current = halved
        }
        let scale = CGFloat(maxPixelSize)
            / CGFloat(max(current.width, current.height))
        guard let final = resized(current, scale: scale) else {
            return nil
        }
        return UIImage(cgImage: final)
        #else
        return nil
        #endif
    }

    #if os(iOS)
    private nonisolated static func resized(
        _ cgImage: CGImage, scale: CGFloat
    ) -> CGImage? {
        let width = max(Int((CGFloat(cgImage.width) * scale).rounded()), 1)
        let height = max(Int((CGFloat(cgImage.height) * scale).rounded()), 1)
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.interpolationQuality = .high
        context.draw(
            cgImage,
            in: CGRect(x: 0, y: 0, width: width, height: height)
        )
        return context.makeImage()
    }
    #endif

    private nonisolated static let declaredSizeMemo = DeclaredSizeMemo()

    /// 从 resizedImageURL 产物里读声明尺寸：网易云
    /// param=WxH、模板图床的 WxH 路径段。结果按 URL
    /// 全串备忘（H40），正则只在首次见到该 URL 时跑。
    nonisolated static func declaredPixelSize(from url: URL) -> Int? {
        let string = url.absoluteString
        if let memoized = declaredSizeMemo.value(for: string) {
            return memoized > 0 ? memoized : nil
        }
        let resolved = parseDeclaredPixelSize(from: string)
        declaredSizeMemo.store(resolved ?? 0, for: string)
        return resolved
    }

    private nonisolated static func parseDeclaredPixelSize(from string: String) -> Int? {
        if let range = string.range(of: "param=([0-9]+)y[0-9]+", options: .regularExpression) {
            let digits = string[range].dropFirst("param=".count).prefix { $0.isNumber }
            if let value = Int(digits), value > 0 { return value }
        }
        // WxH 形态（QQ R300x300M、路径段 300x300 等）：
        // 取第一处等边尺寸，封面均为方形。
        var searchStart = string.startIndex
        while let range = string.range(of: "([0-9]{2,4})x([0-9]{2,4})",
                                       options: .regularExpression,
                                       range: searchStart..<string.endIndex) {
            let pair = string[range].split(separator: "x")
            if pair.count == 2, pair[0] == pair[1],
               let value = Int(pair[0]), value > 0 {
                return value
            }
            searchStart = range.upperBound
        }
        return nil
    }

    private nonisolated static func memoryKey(diskKey: String, bucket: Int) -> String {
        "\(diskKey)@\(bucket)"
    }

    /// Fire-and-forget warm-up for a batch of URLs (search first
    /// screen, #97): reuses the same in-flight merging and caches
    /// as `image(for:)`, capped concurrency so prefetch never
    /// floods the connection pool.
    ///
    /// 全局分批调度（fix223 F10）：所有预取入同一
    /// 队列由单 worker 按批（12 张/批、批间 60ms
    /// 让行、批内并发 4）排空，首页首屏多路预取
    /// 不再同毫秒叠加成请求+解码同峰；滚动窗口
    /// 预取走 urgent 车道插队到普通批之前，快速
    /// 滚动不被首页积压拖住。可见图加载
    /// （image(for:)）不经此队列、优先级不变。
    nonisolated static func prefetch(
        urls: [URL], maxPixelSize: Int? = nil, urgent: Bool = false
    ) {
        guard !urls.isEmpty else { return }
        // 内存已驻留（含大档可复用，fix223 F9）与
        // 批内重复（同封面多尺寸归一后同身份）直
        // 接跳过，滚动窗口高频调用不堆积无效任务。
        var seen = Set<String>()
        var items: [PrefetchItem] = []
        for url in urls {
            let identity = shared.identityKey(for: url, maxPixelSize: maxPixelSize)
            guard seen.insert(identity).inserted else { continue }
            guard !shared.hasReusableImage(for: url, maxPixelSize: maxPixelSize) else {
                continue
            }
            items.append(PrefetchItem(
                url: url, maxPixelSize: maxPixelSize, identity: identity))
        }
        guard !items.isEmpty else { return }
        PrefetchScheduler.shared.enqueue(items, urgent: urgent)
    }

    /// 内存可复用判定（fix223 F9/F10）：精确档或
    /// 更大档驻留即可复用，预取据此跳过。
    nonisolated func hasReusableImage(
        for url: URL, maxPixelSize: Int? = nil
    ) -> Bool {
        if cachedImage(for: url, maxPixelSize: maxPixelSize) != nil {
            return true
        }
        let bucket = Self.bucket(maxPixelSize: maxPixelSize, url: url)
        let diskKey = Self.cacheKey(for: url, memo: keyMemo)
        return largerResidentImage(diskKey: diskKey, bucket: bucket) != nil
    }

    /// Synchronous in-memory lookup — safe off the actor (`NSCache` is
    /// thread-safe). Returns nil unless the image is resident in memory; use
    /// `image(for:)` for disk/network loads.
    nonisolated func cachedImage(for url: URL, maxPixelSize: Int? = nil) -> PlatformImage? {
        let bucket = Self.bucket(maxPixelSize: maxPixelSize, url: url)
        let key = Self.memoryKey(diskKey: Self.cacheKey(for: url, memo: keyMemo), bucket: bucket)
        let hit = memory.object(forKey: key as NSString)
        if hit != nil {
            // fix222 面 C：命中刷新账本使用序（LRU）。
            byteLedger.touch(memoryKey: key)
        }
        return hit
    }

    /// 同步变体命中（#123 zoom 首帧）：详情页 Hero 请求
    /// 1024 档时，源卡片的 384 档位图已在内存——先拿任意
    /// 已驻留档位同帧上屏，形变全程有图，高清档随后替换。
    /// 只查内存、不触发加载。
    nonisolated func cachedImageVariant(for url: URL?) -> PlatformImage? {
        guard let url else { return nil }
        // 归一键后同封面各尺寸同键：只需按档位探查
        // 内存驻留档位，大档优先（zoom 首帧更清晰）。
        for bucketSize in [1536, 1024, 768, 512, 480, 384, 256, 160, 128, 96] {
            if let hit = cachedImage(for: url, maxPixelSize: bucketSize) {
                return hit
            }
        }
        return nil
    }

    /// 封面先行图（fix205）：内存变体未命中时读磁盘
    /// 已有数据（任意分辨率）解出 768 档，不走网络。
    /// 锁屏/灵动岛切歌先拿它发布，高清档随后替换，
    /// 无封面窗口从「等网络」缩到「读一次磁盘」。
    /// fix208 起视图层 CachedAsyncImage 同样先行
    /// 上屏磁盘小图，精确档随后替换。
    /// 解出的图入内存 768 档，后续同封面请求直接命中。
    func standInImage(for url: URL) async -> PlatformImage? {
        if let hit = cachedImageVariant(for: url) { return hit }
        let diskKey = Self.cacheKey(for: url, memo: keyMemo)
        let legacyKey = Self.legacyCacheKey(for: url)
        let task = Task.detached(priority: .userInitiated) { [diskURL] () -> PlatformImage? in
            for key in [diskKey, legacyKey] {
                let fileURL = diskURL.appendingPathComponent(key)
                if let data = try? Data(contentsOf: fileURL),
                   let image = Self.decoded(data: data, maxPixelSize: 768) {
                    return image
                }
            }
            return nil
        }
        guard let image = await task.value else { return nil }
        let key = Self.memoryKey(diskKey: diskKey, bucket: 768)
        storeInMemory(image, memoryKey: key, diskKey: diskKey, bucket: 768)
        return image
    }

    /// 档位 JPEG 产物（fix223 item X8）：Live Activity
    /// 与歌词通知的封面共用本缓存的档位解码——内存/
    /// 磁盘命中直接编码，冷图走同一条获取链（在途
    /// 合并、归一键、cover 分桶计数），不再各自直取
    /// 网络再独立解码一遍。编码在后台执行，字节上限
    /// 阶梯（降质→降像素）与原 LA 编码器同口径。
    func tierJPEGData(
        for url: URL,
        maximumPixelSize: Int,
        compressionQuality: Double = 0.82,
        maximumByteCount: Int? = nil
    ) async -> Data? {
        guard let image = await image(for: url, maxPixelSize: maximumPixelSize) else {
            return nil
        }
        return await Task.detached(priority: .utility) {
            Self.tierJPEGData(
                from: image, maximumPixelSize: maximumPixelSize,
                compressionQuality: compressionQuality,
                maximumByteCount: maximumByteCount)
        }.value
    }

    /// 已有图片数据（控制器喂入的封面字节）的档位
    /// JPEG：走本缓存的 ImageIO 缩略图直解（按目标
    /// 像素解码，不物化全图），与 URL 路径同一编码
    /// 阶梯（fix223 item X8）。
    nonisolated static func tierJPEGData(
        from data: Data,
        maximumPixelSize: Int,
        compressionQuality: Double = 0.82,
        maximumByteCount: Int? = nil
    ) -> Data? {
        guard let image = decoded(data: data, maxPixelSize: maximumPixelSize) else {
            return nil
        }
        return tierJPEGData(
            from: image, maximumPixelSize: maximumPixelSize,
            compressionQuality: compressionQuality,
            maximumByteCount: maximumByteCount)
    }

    nonisolated static func tierJPEGData(
        from image: PlatformImage,
        maximumPixelSize: Int,
        compressionQuality: Double = 0.82,
        maximumByteCount: Int? = nil
    ) -> Data? {
        #if os(iOS)
        let qualities = [
            compressionQuality,
            min(compressionQuality, 0.58),
            min(compressionQuality, 0.44),
            min(compressionQuality, 0.32),
            min(compressionQuality, 0.20),
        ]
        var pixelSize = maximumPixelSize
        while pixelSize >= 24 {
            let resized = resized(image, maximumPixelSize: pixelSize)
            for quality in qualities {
                guard let encoded = resized.jpegData(
                    compressionQuality: CGFloat(quality)) else {
                    continue
                }
                guard let maximumByteCount else { return encoded }
                if encoded.count <= maximumByteCount { return encoded }
            }
            pixelSize = Int((Double(pixelSize) * 0.78).rounded(.down))
        }
        return nil
        #else
        return nil
        #endif
    }

    #if os(iOS)
    private nonisolated static func resized(
        _ image: PlatformImage, maximumPixelSize: Int
    ) -> PlatformImage {
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        let longEdge = max(pixelWidth, pixelHeight)
        guard longEdge > CGFloat(maximumPixelSize), longEdge > 0 else {
            return image
        }
        let scale = CGFloat(maximumPixelSize) / longEdge
        let targetSize = CGSize(
            width: max(1, (pixelWidth * scale).rounded()),
            height: max(1, (pixelHeight * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: targetSize, format: format)
            .image { _ in
                image.draw(in: CGRect(origin: .zero, size: targetSize))
            }
    }
    #endif

    /// 内存层统一落点（fix222 面 C）：写 NSCache +
    /// 同封面大档互斥（fix166，行档 ≤160 保留）+
    /// 总字节账本硬顶淘汰（软上限 1.5 倍，当前/
    /// 下一首封面豁免）。三处淘汰同步账本与档位
    /// 登记。取图与
    /// 重试逻辑不变，只加内存上限。
    private nonisolated func storeInMemory(
        _ image: PlatformImage, memoryKey: String, diskKey: String, bucket: Int
    ) {
        let cost = Self.pixelCost(of: image)
        memory.setObject(image, forKey: memoryKey as NSString, cost: cost)
        for evictedBucket in bucketRegistry.record(diskKey: diskKey, bucket: bucket) {
            let evictedKey = Self.memoryKey(diskKey: diskKey, bucket: evictedBucket)
            memory.removeObject(forKey: evictedKey as NSString)
            byteLedger.remove(memoryKey: evictedKey)
        }
        let overCapKeys = byteLedger.record(
            memoryKey: memoryKey, diskKey: diskKey, cost: cost,
            hardCapBytes: Self.memoryHardCapBytes,
            protectedDiskKeys: protectedDiskFileNames())
        for evictedKey in overCapKeys {
            memory.removeObject(forKey: evictedKey as NSString)
            if let parsed = Self.parseMemoryKey(evictedKey) {
                bucketRegistry.forget(diskKey: parsed.diskKey, bucket: parsed.bucket)
            }
        }
    }

    /// 内存键反解（diskKey@bucket）：账本淘汰时同步
    /// 档位登记用。diskKey 为 MD5 十六进制串、不含
    /// @，按最后一个 @ 切分。
    private nonisolated static func parseMemoryKey(
        _ memoryKey: String
    ) -> (diskKey: String, bucket: Int)? {
        guard let separator = memoryKey.lastIndex(of: "@"),
              let bucket = Int(String(memoryKey[memoryKey.index(after: separator)...])) else {
            return nil
        }
        return (diskKey: String(memoryKey[..<separator]), bucket: bucket)
    }

    /// 账本口径的当前内存驻留字节（诊断/报告用，
    /// 上界口径，见 MemoryByteLedger 说明）。
    nonisolated var memoryResidentBytes: Int {
        byteLedger.residentBytes
    }

    // MARK: - 当前/下一首封面淘汰豁免（fix205）

    private nonisolated(unsafe) let protectedKeys = ProtectedDiskKeys()

    /// 登记当前曲与下一首的封面 URL：其磁盘文件在
    /// 数据缓存 LRU 淘汰与图片层自身修剪中豁免，
    /// 避免播放中把马上要用的封面清掉致切歌冷获取。
    /// 只记归一键与旧键的文件名，不记 URL 本身。
    nonisolated func setProtectedCoverURLs(_ urls: [URL]) {
        var names = Set<String>()
        for url in urls {
            names.insert(Self.cacheKey(for: url, memo: keyMemo))
            names.insert(Self.legacyCacheKey(for: url))
        }
        protectedKeys.replace(names)
    }

    nonisolated func protectedDiskFileNames() -> Set<String> {
        protectedKeys.snapshot()
    }

    /// 内存警告回收（内存优化 B 组）：只清内存层位图，
    /// 不取消在途请求、不动磁盘层与已达最大分辨率备忘
    /// ——滚动中的图片请求继续完成，之后按需从磁盘
    /// 重新解码。NSCache 线程安全，可从通知队列直调。
    nonisolated func handleMemoryWarning() {
        memory.removeAllObjects()
        bucketRegistry.clear()
        byteLedger.clear()
    }

    /// 进后台削大档（内存治理 fix166）：淘汰所有大于
    /// 上限的驻留档位（播放页 768、详情 Hero 1024、
    /// 锁屏 1536），行封面小档保留；回前台大图按需
    /// 从磁盘重解码。登记为空时为空操作。
    nonisolated func trimLargeBuckets(keepingAtMost limit: Int) {
        for entry in bucketRegistry.takeBuckets(above: limit) {
            let key = Self.memoryKey(diskKey: entry.diskKey, bucket: entry.bucket)
            memory.removeObject(forKey: key as NSString)
            byteLedger.remove(memoryKey: key)
        }
    }

    /// Drops the in-memory tier as well as any in-flight image requests. The
    /// disk tier is removed by AppCacheManager so cache clearing has one
    /// progress indicator for images and player/video temporary files.
    func removeAll() {
        memory.removeAllObjects()
        bucketRegistry.clear()
        byteLedger.clear()
        inflight.values.forEach { $0.cancel() }
        inflight.removeAll()
        failureCooldownUntil.removeAll()
        maxedDiskKeys.removeAll()
        // AppCacheManager may remove the now-empty disk directory while it
        // clears temporary files. Recreate it so the next image request can
        // write through the disk tier without waiting for a process restart.
        try? FileManager.default.createDirectory(at: diskURL, withIntermediateDirectories: true)
    }

    /// Decodes image data downsampled to the requested size
    /// bucket on the long edge (lock-screen artwork 1536, player
    /// artwork 1024, list rows 96–160). Server-side resizing covers most URLs, but hosts
    /// that ignore the size parameter used to hand back
    /// multi-megapixel originals whose full decode — and 30+ MB
    /// bitmap — landed in the memory cache. ImageIO thumbnails
    /// decode at the target size directly and off the main
    /// thread, so scrolling never pays for decompression either.
    private nonisolated static func decoded(data: Data, maxPixelSize: Int) -> PlatformImage? {
        #if os(iOS)
        if let source = CGImageSourceCreateWithData(data as CFData, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCacheImmediately: true
            ]
            if let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return UIImage(cgImage: thumbnail)
            }
        }
        guard let image = PlatformImage(data: data) else { return nil }
        return image.preparingForDisplay() ?? image
        #else
        return PlatformImage(data: data)
        #endif
    }

    /// 归一缓存键（#137）：同封面不同尺寸 URL 归一到
    /// 同一磁盘条目。去掉尺寸参数（网易云 param=WxH、
    /// 通用 w/h/width/height/size 数字参数）、QQ 路径
    /// 尺寸令牌（R300x300M）与整段 WxH 尺寸段；其余
    /// 路径与参数原样保留，图片身份不变。结果按 URL
    /// 全串备忘，行渲染期同步查缓存零重复处理。
    private nonisolated static func cacheKey(for url: URL, memo: CacheKeyMemo) -> String {
        if let cached = memo.value(for: url.absoluteString) { return cached }
        let digest = Insecure.MD5.hash(data: Data(normalizedKeyString(for: url).utf8))
        let key = digest.map { String(format: "%02x", $0) }.joined()
        memo.store(key, for: url.absoluteString)
        return key
    }

    /// 旧版键（全 URL MD5）：只供遗留磁盘文件迁移读取。
    private nonisolated static func legacyCacheKey(for url: URL) -> String {
        let digest = Insecure.MD5.hash(data: Data(url.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func normalizedKeyString(for url: URL) -> String {
        let absolute = url.absoluteString
        var main = absolute
        var fragment = ""
        if let hashIndex = absolute.firstIndex(of: "#") {
            main = String(absolute[..<hashIndex])
            fragment = String(absolute[hashIndex...])
        }
        var base = main
        var queryItems: [String] = []
        if let queryIndex = main.firstIndex(of: "?") {
            base = String(main[..<queryIndex])
            let query = main[main.index(after: queryIndex)...]
            queryItems = query.split(separator: "&", omittingEmptySubsequences: true)
                .map(String.init)
                .filter { !isSizeQueryItem($0) }
        }
        let path = normalizedPath(base)
        if queryItems.isEmpty {
            return path + fragment
        }
        return path + "?" + queryItems.joined(separator: "&") + fragment
    }

    private nonisolated static func isSizeQueryItem(_ item: String) -> Bool {
        guard let equals = item.firstIndex(of: "=") else { return false }
        let name = item[..<equals]
        let value = item[item.index(after: equals)...]
        if name == "param" {
            let parts = value.split(separator: "y")
            return parts.count == 2
                && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isNumber } }
        }
        if name == "w" || name == "h" || name == "width" || name == "height" || name == "size" {
            return !value.isEmpty && value.allSatisfy { $0.isNumber }
        }
        return false
    }

    private nonisolated static func normalizedPath(_ base: String) -> String {
        var result = base.replacingOccurrences(
            of: "R[0-9]+x[0-9]+M", with: "RM", options: .regularExpression)
        result = result.split(separator: "/", omittingEmptySubsequences: false)
            .map { segment -> String in
                let text = String(segment)
                if isSizeToken(text) { return "WxH" }
                if let dot = text.firstIndex(of: ".") {
                    let stem = text[..<dot]
                    if isSizeToken(String(stem)) {
                        return "WxH" + String(text[dot...])
                    }
                }
                return text
            }
            .joined(separator: "/")
        return result
    }

    private nonisolated static func isSizeToken(_ text: String) -> Bool {
        let parts = text.split(separator: "x")
        guard parts.count == 2 else { return false }
        return parts.allSatisfy { part in
            (2...4).contains(part.count) && part.allSatisfy { $0.isNumber }
        }
    }
}

/// AsyncImage replacement backed by `ImageCache`, with a crossfade reveal.
struct CachedAsyncImage<Placeholder: View>: View {
    let url: URL?
    var animated: Bool = true
    /// 显示尺寸对应的解码像素档；nil 时从 URL 尺寸参数
    /// 推导（见 ImageCache.bucket）。
    var maxPixelSize: Int? = nil
    var contentMode: ContentMode = .fill
    @ViewBuilder var placeholder: () -> Placeholder

    @State private var image: PlatformImage?
    /// 已加载的「URL#档」键：同 URL 换档也要重载。
    @State private var loadedKey: String?

    private var loadKey: String {
        url.map { ImageCache.shared.identityKey(for: $0, maxPixelSize: maxPixelSize) } ?? ""
    }
    /// 内存命中不播淡入（审计 #5c）：快速滚动时大量并发
    /// 淡入动画叠加是帧成本；只有网络/磁盘新解码才淡入。
    @State private var revealAnimated = false
    /// 内存警告重载计数（内存治理 fix166）：警告时
    /// 丢弃视图持有的位图并递增计数，task 以新身份
    /// 重跑、从磁盘重解码；否则 task 身份不变，
    /// 丢弃后占位图不再恢复。
    @State private var reloadNonce = 0

    init(url: URL?, animated: Bool = true, maxPixelSize: Int? = nil,
         contentMode: ContentMode = .fill,
         @ViewBuilder placeholder: @escaping () -> Placeholder) {
        self.url = url
        self.animated = animated
        self.maxPixelSize = maxPixelSize
        self.contentMode = contentMode
        self.placeholder = placeholder
        // Seed from the in-memory cache so a re-created view (for example the
        // iOS 26 tab accessory after a tab switch) shows artwork immediately.
        // Exact bucket first; any resident bucket seeds as a stand-in and
        // the task below upgrades it to the exact bucket without a
        // placeholder flash.
        let exact = url.flatMap { ImageCache.shared.cachedImage(for: $0, maxPixelSize: maxPixelSize) }
        let seeded = exact ?? url.flatMap { ImageCache.shared.cachedImageVariant(for: $0) }
        _image = State(initialValue: seeded)
        _loadedKey = State(initialValue: exact == nil
            ? nil
            : url.map { ImageCache.shared.identityKey(for: $0, maxPixelSize: maxPixelSize) })
    }

    var body: some View {
        // 图片就位后占位移出层级（审计 #5c）：不再双层常驻。
        Group {
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .transition(animated && revealAnimated
                                ? .opacity.animation(Theme.Animation.standard) : .identity)
            } else {
                placeholder()
            }
        }
        .onAppear {
            // 离屏释放后的同步回填（内存治理 fix166）：
            // 内存命中时同帧上屏，不闪占位；未命中由
            // 下方 task 走变体替身与磁盘/网络加载。
            if image == nil, let url,
               let hit = ImageCache.shared.cachedImage(for: url, maxPixelSize: maxPixelSize) {
                revealAnimated = false
                image = hit
                loadedKey = loadKey
            }
        }
        .onDisappear {
            // 离屏释放（内存治理 fix166）：行封面小档
            // 在视图离屏（滚动出懒加载缓冲、详情页被
            // 导航覆盖、切 tab）时丢弃视图持有的位图。
            // NSCache 淘汰管不到视图引用，被覆盖的
            // 详情页行图此前一直驻留；大图（播放页/
            // Hero）不丢，避免形变与展开时重解码。
            guard let url else { return }
            let bucket = ImageCache.bucket(maxPixelSize: maxPixelSize, url: url)
            if bucket <= 256 {
                image = nil
                loadedKey = nil
            }
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name("UIApplicationDidReceiveMemoryWarningNotification"))) { _ in
            image = nil
            loadedKey = nil
            reloadNonce += 1
        }
        #endif
        .task(id: "\(loadKey)#\(reloadNonce)") {
            guard let url else {
                image = nil
                loadedKey = nil
                return
            }
            guard loadKey != loadedKey else { return }
            // Synchronous memory hit first — no actor hop, no placeholder frame.
            if let memoryHit = ImageCache.shared.cachedImage(for: url, maxPixelSize: maxPixelSize) {
                revealAnimated = false
                image = memoryHit
                loadedKey = loadKey
                return
            }
            // Stand-in from another bucket while the exact bucket decodes:
            // size swaps and zoom first frames never flash the placeholder.
            if image == nil, let variant = ImageCache.shared.cachedImageVariant(for: url) {
                revealAnimated = false
                image = variant
            }
            // 磁盘小图先行（fix208）：内存无变体时读
            // 磁盘已有数据解码小图立即上屏，精确档
            // 随后替换。image() 对「磁盘有小图但
            // 分辨率不足档位」会先走网络拉大图才
            // 返回，冷启动/淘汰后视图层此前整段等
            // 网络（锁屏面 fix205 已先行，视图层补
            // 同口径）。
            if image == nil,
               let diskStandIn = await ImageCache.shared.standInImage(for: url) {
                guard !Task.isCancelled else { return }
                revealAnimated = false
                image = diskStandIn
            }
            if let cached = await ImageCache.shared.image(for: url, maxPixelSize: maxPixelSize) {
                guard !Task.isCancelled else { return }
                revealAnimated = image == nil
                image = cached
                loadedKey = loadKey
            }
        }
    }
}

extension CachedAsyncImage where Placeholder == AnyView {
    /// Default placeholder: a quiet neutral fill with a music note.
    init(url: URL?, animated: Bool = true, maxPixelSize: Int? = nil) {
        self.init(url: url, animated: animated, maxPixelSize: maxPixelSize) {
            AnyView(
                ZStack {
                    // 主色占位（#137）：提取过主色的封面
                    // 以柔和主色打底，滚动中不闪灰块；
                    // 未提取时走原中性底色。
                    if let color = url.flatMap({ ImageCache.shared.cachedDominantColor(for: $0) }) {
                        Rectangle().fill(color.opacity(0.45))
                    } else {
                        Rectangle().fill(.quaternary.opacity(0.5))
                    }
                    Image(systemName: "music.note")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.quaternary)
                }
            )
        }
    }
}
