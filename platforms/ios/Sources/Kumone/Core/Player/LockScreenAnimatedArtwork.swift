#if os(iOS)
import AVFoundation
import CryptoKit
import MediaPlayer
import OSLog
import UIKit

/// Still covers become seamless 3:4 and 1:1 loops for the system lock screen.
@available(iOS 26.0, *)
enum LockScreenAnimatedArtwork {
    // v4: the preview image now renders the video's first frame exactly
    // (fill × 1.05 zoom, zero drift) instead of a plain aspect-fill, so the
    // system crossfade from preview to video has no visible jump. The bump
    // also gives the corrected preview a fresh artworkID.
    private static let renderVersion = "v4-firstframe"
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Kumone", category: "AnimatedArtwork")
    private static let cache = VideoCache()

    /// Zoom factor of frame 0 relative to aspect-fill. `renderVideo` derives
    /// every frame from this same value (frame 0 has phase 0 and drift 0),
    /// and the preview image is rendered with it, so preview and first video
    /// frame are pixel-identical in framing.
    private static let firstFrameZoom: CGFloat = 1.05
    /// Total on-disk budget for rendered loops, enforced alongside the
    /// 16-file count cap (whichever binds first).
    private static let maxCacheBytes: Int64 = 64 * 1024 * 1024

    private struct Variant {
        let name: String
        /// The official Now Playing info key this variant is published under.
        let infoKey: String
        let size: CGSize
    }

    private static func variants(lowResolution: Bool) -> [Variant] {
        lowResolution
            ? [Variant(name: "3x4", infoKey: MPNowPlayingInfoProperty3x4AnimatedArtwork, size: CGSize(width: 480, height: 640)),
               Variant(name: "1x1", infoKey: MPNowPlayingInfoProperty1x1AnimatedArtwork, size: CGSize(width: 720, height: 720))]
            : [Variant(name: "3x4", infoKey: MPNowPlayingInfoProperty3x4AnimatedArtwork, size: CGSize(width: 720, height: 960)),
               Variant(name: "1x1", infoKey: MPNowPlayingInfoProperty1x1AnimatedArtwork, size: CGSize(width: 960, height: 960))]
    }

    static func artworks(for image: UIImage, key: String,
                         lowResolution: Bool) async -> [String: MPMediaItemAnimatedArtwork] {
        let started = ProcessInfo.processInfo.systemUptime
        guard !Task.isCancelled, let cgImage = uprightCGImage(image),
              let pixels = UIImage(cgImage: cgImage).pngData() else { return [:] }
        // The normalized image content distinguishes a placeholder from its replacement.
        let contentID = digest(pixels)
        let resourceID = "\(renderVersion)-\(digest(Data(key.utf8)))-\(contentID)-\(lowResolution ? "lo" : "hi")"
        logger.info("Image identity prepared id=\(resourceID, privacy: .public) ms=\(elapsed(since: started))")
        guard !Task.isCancelled else { return [:] }
        let source = RenderSource(image: cgImage)
        let variants = self.variants(lowResolution: lowResolution)
        async let first = cache.video(source: source, size: variants[0].size,
                                      identifier: "\(resourceID)-\(variants[0].name)", lowResolution: lowResolution)
        async let second = cache.video(source: source, size: variants[1].size,
                                       identifier: "\(resourceID)-\(variants[1].name)", lowResolution: lowResolution)
        let leases = await [first, second]
        guard !Task.isCancelled else { return [:] }
        // Keyed by the official Now Playing info constants; the caller
        // publishes each entry only if the system lists that key in
        // `MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys`.
        var result: [String: MPMediaItemAnimatedArtwork] = [:]
        for (variant, lease) in zip(variants, leases) {
            guard let lease else { continue }
            let identifier = "\(resourceID)-\(variant.name)"
            let preview = firstFramePreview(cgImage, size: variant.size)
            result[variant.infoKey] = MPMediaItemAnimatedArtwork(
                artworkID: identifier,
                previewImageRequestHandler: { _ in
                    // Both handlers retain the lease as long as the system retains the artwork.
                    logger.info("System preview request id=\(identifier, privacy: .public) file=\(lease.url.lastPathComponent, privacy: .public)")
                    return preview
                },
                videoAssetFileURLRequestHandler: { _ in
                    logger.info("System video request id=\(identifier, privacy: .public)")
                    return lease.url
                }
            )
        }
        logger.info("Artwork ready variants=\(result.count) ms=\(elapsed(since: started))")
        return result
    }

    // MARK: - Real dynamic covers

    /// One lock-screen variant a real dynamic cover must be produced for.
    struct RealVariantSpec: Sendable {
        let name: String
        let infoKey: String
        let size: CGSize
    }

    static func realVariantSpecs(lowResolution: Bool) -> [RealVariantSpec] {
        variants(lowResolution: lowResolution).map {
            RealVariantSpec(name: $0.name, infoKey: $0.infoKey, size: $0.size)
        }
    }

    /// A finished real-cover variant file plus its first-frame preview,
    /// ready to be leased and published. `artworkID` is the variant's
    /// cache key, so changed cover content naturally gets a fresh ID.
    struct RealVariant: @unchecked Sendable {
        let infoKey: String
        let fileURL: URL
        let artworkID: String
        let preview: UIImage
    }

    /// Directory real-cover exports share with the synthetic loops, so
    /// one trim policy bounds both.
    static var artworkCacheDirectory: URL { directory }

    /// Publishes real dynamic-cover files under the same official keys
    /// and lease discipline as the synthetic loops: each file is leased
    /// through `VideoCache`, so trim can never delete a cover the system
    /// is currently showing.
    static func realArtworks(from variants: [RealVariant]) async -> [String: MPMediaItemAnimatedArtwork] {
        var result: [String: MPMediaItemAnimatedArtwork] = [:]
        for variant in variants {
            guard !Task.isCancelled,
                  let lease = await cache.leaseExisting(url: variant.fileURL) else { continue }
            let identifier = variant.artworkID
            let preview = variant.preview
            result[variant.infoKey] = MPMediaItemAnimatedArtwork(
                artworkID: identifier,
                previewImageRequestHandler: { _ in
                    logger.info("System preview request id=\(identifier, privacy: .public) file=\(lease.url.lastPathComponent, privacy: .public)")
                    return preview
                },
                videoAssetFileURLRequestHandler: { _ in
                    logger.info("System video request id=\(identifier, privacy: .public)")
                    return lease.url
                }
            )
        }
        logger.info("Real artwork ready variants=\(result.count)")
        return result
    }

    /// Eviction never removes files retained by an artwork or an active renderer.
    static func clearCache() {
        Task { await cache.clear() }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func elapsed(since start: TimeInterval) -> Int {
        Int((ProcessInfo.processInfo.systemUptime - start) * 1_000)
    }

    private static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LockScreenArtwork", isDirectory: true)
    }

    private struct RenderSource: @unchecked Sendable {
        let image: CGImage
    }

    private final class VideoLease: @unchecked Sendable {
        let url: URL
        init(url: URL) { self.url = url }
        deinit {
            let url = url
            Task { await cache.release(url) }
        }
    }

    private actor VideoCache {
        private struct Flight {
            let id: UUID
            let task: Task<URL?, Never>
            var waiters: Set<UUID>
        }
        private var flights: [String: Flight] = [:]
        private var retained: [URL: Int] = [:]

        func video(source: RenderSource, size: CGSize, identifier: String,
                   lowResolution: Bool) async -> VideoLease? {
            guard !Task.isCancelled else { return nil }
            let waiter = UUID()
            let flight: Flight
            if var existing = flights[identifier] {
                if existing.task.isCancelled {
                    _ = await existing.task.value
                    if flights[identifier]?.id == existing.id { flights[identifier] = nil }
                    return await video(source: source, size: size, identifier: identifier, lowResolution: lowResolution)
                }
                existing.waiters.insert(waiter)
                flights[identifier] = existing
                flight = existing
                logger.info("Render joined id=\(identifier, privacy: .public)")
            } else {
                let task = Task.detached(priority: .utility) {
                    await renderVideo(source: source, size: size, identifier: identifier,
                                      lowResolution: lowResolution)
                }
                flight = Flight(id: UUID(), task: task, waiters: [waiter])
                flights[identifier] = flight
            }
            let url = await withTaskCancellationHandler {
                await flight.task.value
            } onCancel: {
                Task { await self.cancel(identifier: identifier, flightID: flight.id, waiter: waiter) }
            }
            guard var current = flights[identifier], current.id == flight.id,
                  current.waiters.remove(waiter) != nil else { return nil }
            if current.waiters.isEmpty { flights[identifier] = nil }
            else { flights[identifier] = current }
            guard !Task.isCancelled, let url else { return nil }
            retained[url, default: 0] += 1
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            trim(keeping: 16, maxBytes: maxCacheBytes)
            return VideoLease(url: url)
        }

        private func cancel(identifier: String, flightID: UUID, waiter: UUID) async {
            guard var flight = flights[identifier], flight.id == flightID,
                  flight.waiters.remove(waiter) != nil else { return }
            flights[identifier] = flight
            if flight.waiters.isEmpty {
                flight.task.cancel()
                logger.info("Obsolete render cancelled id=\(identifier, privacy: .public)")
                // Keep the slot protected until its writer has stopped before allowing a retry.
                _ = await flight.task.value
                if flights[identifier]?.id == flightID { flights[identifier] = nil }
            }
        }

        /// Leases a file that already exists in the cache directory (a
        /// real dynamic-cover export) so trim treats it exactly like a
        /// rendered loop: retained while an artwork holds it, LRU-bounded
        /// afterwards.
        func leaseExisting(url: URL) -> VideoLease? {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            retained[url, default: 0] += 1
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            trim(keeping: 16, maxBytes: maxCacheBytes)
            return VideoLease(url: url)
        }

        func release(_ url: URL) {
            if let count = retained[url], count > 1 { retained[url] = count - 1 }
            else { retained[url] = nil }
            trim(keeping: 16, maxBytes: maxCacheBytes)
        }

        func clear() { trim(keeping: 0, maxBytes: 0) }

        /// Keeps the newest `keep` unretained files within a total byte
        /// budget, evicting least-recently-used first. Files held by a live
        /// lease or an in-flight render are never deleted, but their bytes
        /// still count against the budget so the directory stays bounded.
        private func trim(keeping keep: Int, maxBytes: Int64) {
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(at: directory,
                                                          includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
            // Temporary files belong to their renderer and are removed by its defer.
            let finished = files.filter {
                $0.pathExtension == "mp4" && !$0.lastPathComponent.hasSuffix(".tmp.mp4")
            }
            func size(of url: URL) -> Int64 {
                Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
            var totalBytes: Int64 = 0
            var eligible: [URL] = []
            for file in finished {
                if retained[file] == nil && flights[file.deletingPathExtension().lastPathComponent] == nil {
                    eligible.append(file)
                } else {
                    totalBytes += size(of: file)
                }
            }
            eligible.sort {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
            var kept = 0
            for file in eligible {
                let fileSize = size(of: file)
                if kept < keep && totalBytes + fileSize <= maxBytes {
                    kept += 1
                    totalBytes += fileSize
                } else {
                    try? fm.removeItem(at: file)
                }
            }
        }
    }

    /// Draws one loop frame: aspect-fill scaled by `zoomFactor`, centered,
    /// shifted vertically by `drift`. Both the video renderer and the
    /// preview image go through here so their framing cannot drift apart.
    private static func drawFrame(into context: CGContext, cgImage: CGImage, size: CGSize,
                                  zoomFactor: CGFloat, drift: CGFloat) {
        let imageWidth = CGFloat(cgImage.width), imageHeight = CGFloat(cgImage.height)
        let fill = max(size.width / imageWidth, size.height / imageHeight)
        let zoom = fill * zoomFactor
        let drawWidth = imageWidth * zoom, drawHeight = imageHeight * zoom
        context.setFillColor(UIColor.black.cgColor)
        context.fill(CGRect(origin: .zero, size: size))
        context.interpolationQuality = .high
        // Preserve the existing correct orientation; do not flip the context.
        context.draw(cgImage, in: CGRect(x: (size.width - drawWidth) / 2,
                                         y: (size.height - drawHeight) / 2 + drift,
                                         width: drawWidth, height: drawHeight))
    }

    /// The preview the system shows before (and between) video frames.
    /// Apple requires it to match the video's first frame, so it renders
    /// frame 0's exact transform — zoom `firstFrameZoom`, drift 0 — through
    /// the same bitmap format the encoder consumes. Falls back to a plain
    /// aspect-fill only if the bitmap context cannot be created.
    private static func firstFramePreview(_ cgImage: CGImage, size: CGSize) -> UIImage {
        let width = Int(size.width), height = Int(size.height)
        if let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) {
            drawFrame(into: context, cgImage: cgImage, size: size,
                      zoomFactor: firstFrameZoom, drift: 0)
            if let rendered = context.makeImage() { return UIImage(cgImage: rendered) }
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            let image = UIImage(cgImage: cgImage)
            let ratio = max(size.width / image.size.width, size.height / image.size.height) * firstFrameZoom
            let drawSize = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
            image.draw(in: CGRect(x: (size.width - drawSize.width) / 2, y: (size.height - drawSize.height) / 2,
                                  width: drawSize.width, height: drawSize.height))
        }
    }

    private static func uprightCGImage(_ image: UIImage) -> CGImage? {
        if image.imageOrientation == .up, let cgImage = image.cgImage { return cgImage }
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }.cgImage
    }

    private static func validVideo(at url: URL, size: CGSize) async -> Bool {
        do {
            let asset = AVURLAsset(url: url)
            guard try await asset.load(.isPlayable) else { return false }
            let duration = try await asset.load(.duration)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard let track = tracks.first else { return false }
            let naturalSize = try await track.load(.naturalSize)
            return duration.seconds.isFinite && abs(duration.seconds - 6) < 0.1 && naturalSize == size
        } catch {
            return false
        }
    }

    private static func renderVideo(source: RenderSource, size: CGSize, identifier: String,
                                    lowResolution: Bool) async -> URL? {
        let started = ProcessInfo.processInfo.systemUptime
        let fm = FileManager.default
        let url = directory.appendingPathComponent("\(identifier).mp4")
        if fm.fileExists(atPath: url.path), await validVideo(at: url, size: size) {
            logger.info("Cache hit id=\(identifier, privacy: .public) ms=\(elapsed(since: started))")
            return Task.isCancelled ? nil : url
        }
        guard !Task.isCancelled else { return nil }
        let temporaryURL = directory.appendingPathComponent("\(identifier)-\(UUID().uuidString).tmp.mp4")
        var completed = false
        defer {
            try? fm.removeItem(at: temporaryURL)
            logger.info("Render finished id=\(identifier, privacy: .public) complete=\(completed) cancelled=\(Task.isCancelled) ms=\(elapsed(since: started))")
        }
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let writer = try AVAssetWriter(outputURL: temporaryURL, fileType: .mp4)
            defer { if writer.status == .writing { writer.cancelWriting() } }
            let width = Int(size.width), height = Int(size.height)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: lowResolution ? 1_200_000 : 3_000_000,
                    AVVideoExpectedSourceFrameRateKey: 24
                ]
            ])
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height
                ])
            guard writer.canAdd(input) else { return nil }
            writer.add(input)
            guard writer.startWriting() else { return nil }
            writer.startSession(atSourceTime: .zero)
            let fps: Int32 = 24
            let frames = 144
            let cgImage = source.image
            var writtenFrames = 0
            for index in 0..<frames {
                let waitingSince = ProcessInfo.processInfo.systemUptime
                while !input.isReadyForMoreMediaData {
                    guard !Task.isCancelled, writer.status == .writing,
                          ProcessInfo.processInfo.systemUptime - waitingSince < 2 else { return nil }
                    try await Task.sleep(nanoseconds: 4_000_000)
                }
                guard !Task.isCancelled, writer.status == .writing,
                      let pool = adaptor.pixelBufferPool else { return nil }
                var buffer: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                      let buffer else { return nil }
                guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
                let drewFrame: Bool = {
                    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                    guard let context = CGContext(
                        data: CVPixelBufferGetBaseAddress(buffer),
                        width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                    ) else { return false }
                    let angle = 2 * Double.pi * Double(index) / Double(frames)
                    let phase = 0.5 - 0.5 * cos(angle)
                    // Frame 0: phase 0, drift 0, zoom firstFrameZoom — the
                    // exact transform firstFramePreview renders. The 5%
                    // overscan exceeds the 2% vertical drift at every phase.
                    let zoomFactor = firstFrameZoom + CGFloat(0.14 * phase)
                    let drift = CGFloat(height) * 0.02 * CGFloat(sin(angle))
                    drawFrame(into: context, cgImage: cgImage, size: size,
                              zoomFactor: zoomFactor, drift: drift)
                    return true
                }()
                guard drewFrame, adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: fps)) else { return nil }
                writtenFrames += 1
            }
            guard writtenFrames == frames, !Task.isCancelled else { return nil }
            input.markAsFinished()
            writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: fps))
            await writer.finishWriting()
            logger.info("Encode finished id=\(identifier, privacy: .public) frames=\(writtenFrames) ms=\(elapsed(since: started))")
            guard writer.status == .completed, !Task.isCancelled else { return nil }
            let validationStarted = ProcessInfo.processInfo.systemUptime
            guard await validVideo(at: temporaryURL, size: size), !Task.isCancelled else { return nil }
            logger.info("Validation finished id=\(identifier, privacy: .public) ms=\(elapsed(since: validationStarted))")
            // The temporary file is on the same volume: only a completed video is published.
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: temporaryURL)
            } else {
                try fm.moveItem(at: temporaryURL, to: url)
            }
            completed = true
            return url
        } catch {
            logger.error("Render failed id=\(identifier, privacy: .public) error=\(String(describing: error), privacy: .public)")
            return nil
        }
    }
}
#endif
