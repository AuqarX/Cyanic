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

    private init() {
        memory.countLimit = 300
        memory.totalCostLimit = 64 * 1024 * 1024
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        diskURL = caches.appendingPathComponent("im.missuo.Kumone/images", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskURL, withIntermediateDirectories: true)
    }

    func image(for url: URL) async -> PlatformImage? {
        let key = Self.cacheKey(for: url)
        if let cached = memory.object(forKey: key as NSString) {
            return cached
        }
        if let existing = inflight[key] {
            return await existing.value
        }
        // Detached: disk reads and bitmap decoding must not serialise on this actor, and the
        // image is decoded here so scrolling never pays for decompression on the main thread.
        let task = Task.detached(priority: .userInitiated) { [diskURL] () -> PlatformImage? in
            let fileURL = diskURL.appendingPathComponent(key)
            if let data = try? Data(contentsOf: fileURL), let image = Self.decoded(data: data) {
                return image
            }
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
                  let image = Self.decoded(data: data) else { return nil }
            try? data.write(to: fileURL, options: .atomic)
            return image
        }
        inflight[key] = task
        let result = await task.value
        inflight[key] = nil
        if let result {
            let width = result.size.width
            let height = result.size.height
            memory.setObject(result, forKey: key as NSString,
                             cost: Int(width * height * 4))
        }
        return result
    }

    /// Fire-and-forget warm-up for a batch of URLs (search first
    /// screen, #97): reuses the same in-flight merging and caches
    /// as `image(for:)`, capped concurrency so prefetch never
    /// floods the connection pool.
    nonisolated static func prefetch(urls: [URL]) {
        guard !urls.isEmpty else { return }
        Task.detached(priority: .utility) {
            await withTaskGroup(of: Void.self) { group in
                var iterator = urls.makeIterator()
                func enqueueNext() {
                    guard let url = iterator.next() else { return }
                    group.addTask { _ = await shared.image(for: url) }
                }
                for _ in 0..<min(4, urls.count) { enqueueNext() }
                for await _ in group { enqueueNext() }
            }
        }
    }

    /// Synchronous in-memory lookup — safe off the actor (`NSCache` is
    /// thread-safe). Returns nil unless the image is resident in memory; use
    /// `image(for:)` for disk/network loads.
    nonisolated func cachedImage(for url: URL) -> PlatformImage? {
        memory.object(forKey: Self.cacheKey(for: url) as NSString)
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

    /// Decodes image data downsampled to at most 1024 px on the
    /// long edge (the largest surface any cover is shown at:
    /// player artwork requests 1024 from the CDN, list rows
    /// 96–160). Server-side resizing covers most URLs, but hosts
    /// that ignore the size parameter used to hand back
    /// multi-megapixel originals whose full decode — and 30+ MB
    /// bitmap — landed in the memory cache. ImageIO thumbnails
    /// decode at the target size directly and off the main
    /// thread, so scrolling never pays for decompression either.
    private nonisolated static func decoded(data: Data) -> PlatformImage? {
        #if os(iOS)
        if let source = CGImageSourceCreateWithData(data as CFData, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1024,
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
    @ViewBuilder var placeholder: () -> Placeholder

    @State private var image: PlatformImage?
    @State private var loadedURL: URL?

    init(url: URL?, animated: Bool = true,
         @ViewBuilder placeholder: @escaping () -> Placeholder) {
        self.url = url
        self.animated = animated
        self.placeholder = placeholder
        // Seed from the in-memory cache so a re-created view (for example the
        // iOS 26 tab accessory after a tab switch) shows artwork immediately.
        let seeded = url.flatMap { ImageCache.shared.cachedImage(for: $0) }
        _image = State(initialValue: seeded)
        _loadedURL = State(initialValue: seeded == nil ? nil : url)
    }

    var body: some View {
        ZStack {
            placeholder()
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(animated ? .opacity.animation(.easeIn(duration: 0.22)) : .identity)
            }
        }
        .task(id: url) {
            guard let url else {
                image = nil
                loadedURL = nil
                return
            }
            guard url != loadedURL else { return }
            // Synchronous memory hit first — no actor hop, no placeholder frame.
            if let memoryHit = ImageCache.shared.cachedImage(for: url) {
                image = memoryHit
                loadedURL = url
                return
            }
            if let cached = await ImageCache.shared.image(for: url) {
                guard !Task.isCancelled else { return }
                image = cached
                loadedURL = url
            }
        }
    }
}

extension CachedAsyncImage where Placeholder == AnyView {
    /// Default placeholder: a quiet neutral fill with a music note.
    init(url: URL?, animated: Bool = true) {
        self.init(url: url, animated: animated) {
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
