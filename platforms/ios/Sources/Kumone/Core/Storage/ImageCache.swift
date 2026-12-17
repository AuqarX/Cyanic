import CryptoKit
import Foundation
import SwiftUI
#if os(iOS)
import ImageIO
#endif

/// Two-tier (memory + disk) image cache with in-flight request coalescing.
actor ImageCache {
    static let shared = ImageCache()

    private nonisolated(unsafe) let memory = NSCache<NSString, PlatformImage>()
    private let diskURL: URL
    private var inflight: [String: Task<PlatformImage?, Never>] = [:]
    /// 磁盘层预算（build130 长时退化治理）：此前磁盘
    /// 缓存只进不出、无上限，长时使用目录无限增长。
    /// 上限 300MB，超限按修改时间从旧到新淘汰；
    /// 每 50 次落盘检查一次（后台队列枚举，滚动
    /// 路径零负担）。
    private static let diskBudgetBytes: Int64 = 300 * 1024 * 1024
    private var writesSinceTrim = 0

    private init() {
        memory.countLimit = 800
        memory.totalCostLimit = 64 * 1024 * 1024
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
        entries.sort { $0.modified < $1.modified }
        for entry in entries {
            if total <= diskBudgetBytes { break }
            try? fileManager.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    /// 落盘计数：每 50 次写触发一次后台修剪检查。
    private func noteDiskWrite() {
        writesSinceTrim += 1
        guard writesSinceTrim >= 50 else { return }
        writesSinceTrim = 0
        let directory = diskURL
        Task.detached(priority: .utility) {
            Self.trimDiskCache(in: directory)
        }
    }

    /// 按显示尺寸分档解码（性能治理，审计 #5）：内存缓存键
    /// 带尺寸档，48pt 行封面不再解出 1024px 位图挤爆
    /// 64MB 缓存；磁盘层仍存原始数据一份，各档从同一份
    /// 数据降采样。maxPixelSize 为 nil 时从 URL 的尺寸
    /// 参数推导（resizedImageURL 的 param=/WxH 形态），
    /// 推导不出按 1024 档（播放页大图口径）。
    func image(for url: URL, maxPixelSize: Int? = nil) async -> PlatformImage? {
        let bucket = Self.bucket(maxPixelSize: maxPixelSize, url: url)
        let diskKey = Self.cacheKey(for: url)
        let key = Self.memoryKey(diskKey: diskKey, bucket: bucket)
        if let cached = memory.object(forKey: key as NSString) {
            return cached
        }
        if let existing = inflight[key] {
            return await existing.value
        }
        // Detached: disk reads and bitmap decoding must not serialise on this actor, and the
        // image is decoded here so scrolling never pays for decompression on the main thread.
        let task = Task.detached(priority: .userInitiated) { [diskURL] () -> PlatformImage? in
            let fileURL = diskURL.appendingPathComponent(diskKey)
            if let data = try? Data(contentsOf: fileURL),
               let image = Self.decoded(data: data, maxPixelSize: bucket) {
                // LRU 近似（build130 复核 P3-14）：磁盘
                // 命中时把修改时间刷到现在（仅当已
                // 超过一天，避免每次读都写元数据），
                // 按修改时间淘汰时常读旧图不被误杀。
                if let modified = (try? fileURL.resourceValues(
                    forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                   Date().timeIntervalSince(modified) > 86_400 {
                    try? FileManager.default.setAttributes(
                        [.modificationDate: Date()], ofItemAtPath: fileURL.path)
                }
                return image
            }
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
                  let image = Self.decoded(data: data, maxPixelSize: bucket) else { return nil }
            try? data.write(to: fileURL, options: .atomic)
            return image
        }
        inflight[key] = task
        let result = await task.value
        inflight[key] = nil
        if let result {
            memory.setObject(result, forKey: key as NSString,
                             cost: Self.pixelCost(of: result))
            // 磁盘修剪计数（build130）：磁盘命中也计
            // 数只会让检查略提前，修剪本身幂等。
            noteDiskWrite()
        }
        return result
    }

    private nonisolated static func pixelCost(of image: PlatformImage) -> Int {
        #if os(iOS)
        if let cgImage = image.cgImage {
            return cgImage.width * cgImage.height * 4
        }
        #endif
        return Int(image.size.width * image.size.height * 16)
    }

    /// 尺寸档：请求像素向上取最近档，封顶 1024（与原
    /// 解码上限一致，播放页大图清晰度不变）。
    nonisolated static func bucket(maxPixelSize: Int?, url: URL) -> Int {
        let requested = maxPixelSize ?? declaredPixelSize(from: url) ?? 1024
        let tiers = [96, 128, 160, 256, 384, 480, 512, 768, 1024]
        return tiers.first { $0 >= requested } ?? 1024
    }

    /// 从 resizedImageURL 产物里读声明尺寸：网易云
    /// param=WxH、模板图床的 WxH 路径段。
    nonisolated static func declaredPixelSize(from url: URL) -> Int? {
        let string = url.absoluteString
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
    nonisolated static func prefetch(urls: [URL], maxPixelSize: Int? = nil) {
        guard !urls.isEmpty else { return }
        Task.detached(priority: .utility) {
            await withTaskGroup(of: Void.self) { group in
                var iterator = urls.makeIterator()
                func enqueueNext() {
                    guard let url = iterator.next() else { return }
                    group.addTask { _ = await shared.image(for: url, maxPixelSize: maxPixelSize) }
                }
                for _ in 0..<min(4, urls.count) { enqueueNext() }
                for await _ in group { enqueueNext() }
            }
        }
    }

    /// Synchronous in-memory lookup — safe off the actor (`NSCache` is
    /// thread-safe). Returns nil unless the image is resident in memory; use
    /// `image(for:)` for disk/network loads.
    nonisolated func cachedImage(for url: URL, maxPixelSize: Int? = nil) -> PlatformImage? {
        let bucket = Self.bucket(maxPixelSize: maxPixelSize, url: url)
        let key = Self.memoryKey(diskKey: Self.cacheKey(for: url), bucket: bucket)
        return memory.object(forKey: key as NSString)
    }

    /// 同步变体命中（#123 zoom 首帧）：详情页 Hero 请求
    /// 1024 档时，源卡片的 384 档位图已在内存——先拿任意
    /// 已驻留档位同帧上屏，形变全程有图，高清档随后替换。
    /// 只查内存、不触发加载。
    nonisolated func cachedImageVariant(for url: URL?) -> PlatformImage? {
        guard let url else { return nil }
        // 内存键为 MD5(全串)@bucket：卡片以 384 声明 URL +
        // maxPixelSize 480 加载，驻留键是 @480，只按 URL 声明
        // 尺寸推导 bucket 必 miss——变体 × 档位小矩阵探查。
        let base = url.absoluteString
        var candidates = [url]
        for size in [384, 256, 512, 160, 96] {
            if let variant = base.resizedImageURL(size), variant != url {
                candidates.append(variant)
            }
        }
        for candidate in candidates {
            for bucketSize in [480, 384, 256, 512, 160, 96] {
                if let hit = cachedImage(for: candidate, maxPixelSize: bucketSize) {
                    return hit
                }
            }
        }
        return nil
    }

    /// Drops the in-memory tier as well as any in-flight image requests. The
    /// disk tier is removed by AppCacheManager so cache clearing has one
    /// progress indicator for images and player/video temporary files.
    func removeAll() {
        memory.removeAllObjects()
        inflight.values.forEach { $0.cancel() }
        inflight.removeAll()
        // AppCacheManager may remove the now-empty disk directory while it
        // clears temporary files. Recreate it so the next image request can
        // write through the disk tier without waiting for a process restart.
        try? FileManager.default.createDirectory(at: diskURL, withIntermediateDirectories: true)
    }

    /// Decodes image data downsampled to the requested size
    /// bucket on the long edge (player artwork 1024, list rows
    /// 96–160). Server-side resizing covers most URLs, but hosts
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

    private nonisolated static func cacheKey(for url: URL) -> String {
        let digest = Insecure.MD5.hash(data: Data(url.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// AsyncImage replacement backed by `ImageCache`, with a crossfade reveal.
struct CachedAsyncImage<Placeholder: View>: View {
    let url: URL?
    var animated: Bool = true
    /// 显示尺寸对应的解码像素档；nil 时从 URL 尺寸参数
    /// 推导（见 ImageCache.bucket）。
    var maxPixelSize: Int? = nil
    @ViewBuilder var placeholder: () -> Placeholder

    @State private var image: PlatformImage?
    /// 已加载的「URL#档」键：同 URL 换档也要重载。
    @State private var loadedKey: String?

    private var loadKey: String {
        "\(url?.absoluteString ?? "")#\(maxPixelSize ?? 0)"
    }
    /// 内存命中不播淡入（审计 #5c）：快速滚动时大量并发
    /// 淡入动画叠加是帧成本；只有网络/磁盘新解码才淡入。
    @State private var revealAnimated = false

    init(url: URL?, animated: Bool = true, maxPixelSize: Int? = nil,
         @ViewBuilder placeholder: @escaping () -> Placeholder) {
        self.url = url
        self.animated = animated
        self.maxPixelSize = maxPixelSize
        self.placeholder = placeholder
        // Seed from the in-memory cache so a re-created view (for example the
        // iOS 26 tab accessory after a tab switch) shows artwork immediately.
        let seeded = url.flatMap { ImageCache.shared.cachedImage(for: $0, maxPixelSize: maxPixelSize) }
        _image = State(initialValue: seeded)
        _loadedKey = State(initialValue: seeded == nil ? nil : "\(url?.absoluteString ?? "")#\(maxPixelSize ?? 0)")
    }

    var body: some View {
        // 图片就位后占位移出层级（审计 #5c）：不再双层常驻。
        Group {
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(animated && revealAnimated
                                ? .opacity.animation(.easeIn(duration: 0.22)) : .identity)
            } else {
                placeholder()
            }
        }
        .task(id: loadKey) {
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
            if let cached = await ImageCache.shared.image(for: url, maxPixelSize: maxPixelSize) {
                guard !Task.isCancelled else { return }
                revealAnimated = true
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
                    Rectangle().fill(.quaternary.opacity(0.5))
                    Image(systemName: "music.note")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.quaternary)
                }
            )
        }
    }
}
