#if os(iOS)
import AVFoundation
import CryptoKit
import MediaPlayer
import OSLog
import UIKit

/// Static immersive lock-screen cover: the "锁屏沉浸式封面" switch
/// with the animated cover off.
///
/// iOS 26 only switches the Lock Screen player to its full-screen
/// immersive layout for animated artwork (the 3x4
/// `MPMediaItemAnimatedArtwork` slot); a static
/// `MPMediaItemArtwork` — square or 3:4 — always renders as the
/// square card (Apple's animated-artwork guide ties the immersive
/// presentation to the animated keys, and shows the preview image
/// inside that layout when the video cannot play). So the static
/// immersive cover travels the same system channel with a visually
/// frozen video: every frame is the same framed still, the layout
/// is immersive and the picture never moves.
///
/// This component is deliberately independent of
/// `DynamicCoverResolver`: the dynamic cover's export, cache and
/// delivery paths are untouched. Only the framing *policy* is
/// mirrored (aspect-fill crop, switching to blurred-extension
/// fill with a feathered boundary when the crop would cut away
/// more than ~18% of the cover), reimplemented here on
/// CoreGraphics so the dynamic pipeline's behavior cannot drift.
/// Files live in their own cache directory under their own IDs,
/// and the low-resolution switch (a dynamic-cover setting) is
/// not read here — static immersive always renders at the
/// standard 720×960 / 960×960 sizes.
@available(iOS 26.0, *)
enum StaticImmersiveArtwork {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Kumone", category: "StaticImmersive")
    private static let cache = Cache()

    /// Frozen-loop shape: long enough for the system's looper,
    /// identical frames at an unremarkable frame rate so the
    /// clip is a perfectly ordinary looping video whose picture
    /// simply never changes.
    private static let frozenDurationSeconds = 3
    private static let frozenFPS: Int32 = 12

    /// Identity version: bump when the rendered framing changes
    /// so stale frozen loops get fresh artwork IDs.
    private static let renderVersion = "static-immersive-v1"

    private static var cacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StaticImmersiveArtwork", isDirectory: true)
    }

    struct VariantSpec: Sendable {
        let name: String
        let infoKey: String
        let size: CGSize
    }

    private static let allVariants: [VariantSpec] = [
        VariantSpec(name: "3x4", infoKey: MPNowPlayingInfoProperty3x4AnimatedArtwork,
                    size: CGSize(width: 720, height: 960)),
        VariantSpec(name: "1x1", infoKey: MPNowPlayingInfoProperty1x1AnimatedArtwork,
                    size: CGSize(width: 960, height: 960)),
    ]

    /// What one delivery produced, for the caller's diagnostic log.
    struct Delivery {
        let artworks: [String: MPMediaItemAnimatedArtwork]
        /// Variant name ("3x4") → framing label ("裁切填充" /
        /// "模糊延展填充（羽化融合）").
        let framingByVariant: [String: String]
        /// Variant name → exported pixel size.
        let sizeByVariant: [String: CGSize]
    }

    /// Frozen immersive artworks for the system-supported keys,
    /// rendered from the track's static cover. Nil when nothing
    /// could be produced (render failure or cancellation); the
    /// caller then keeps the plain static artwork.
    static func artworks(for image: UIImage, trackKey: String,
                         supportedKeys: Set<String>) async -> Delivery? {
        let specs = allVariants.filter { supportedKeys.contains($0.infoKey) }
        guard !specs.isEmpty, !Task.isCancelled,
              let cgImage = uprightCGImage(image),
              let pixels = UIImage(cgImage: cgImage).pngData() else { return nil }
        let contentID = sha256Hex(pixels)
        let resourceID = "\(renderVersion)-\(sha256Hex(Data(trackKey.utf8)))-\(contentID)"

        var artworks: [String: MPMediaItemAnimatedArtwork] = [:]
        var framingByVariant: [String: String] = [:]
        var sizeByVariant: [String: CGSize] = [:]
        var publishedIDs: Set<String> = []
        for spec in specs {
            guard !Task.isCancelled else { return nil }
            guard let framed = framedStill(cgImage: cgImage, size: spec.size) else { continue }
            let identifier = "\(resourceID)-\(spec.name)"
            guard let fileURL = await frozenVideo(framed: framed.image, size: spec.size,
                                                  identifier: identifier) else { continue }
            // Box the preview: the handlers are @Sendable and
            // UIImage's Sendable conformance is SDK-dependent.
            let preview = PreviewBox(image: UIImage(cgImage: framed.image))
            artworks[spec.infoKey] = MPMediaItemAnimatedArtwork(
                artworkID: identifier,
                previewImageRequestHandler: { _ in
                    logger.info("System preview request id=\(identifier, privacy: .public)")
                    return preview.image
                },
                videoAssetFileURLRequestHandler: { _ in
                    logger.info("System video request id=\(identifier, privacy: .public)")
                    return fileURL
                }
            )
            framingByVariant[spec.name] = framed.framingLabel
            sizeByVariant[spec.name] = spec.size
            publishedIDs.insert(identifier)
        }
        guard !artworks.isEmpty, !Task.isCancelled else { return nil }
        await cache.markPublished(publishedIDs)
        logger.info("Static immersive artwork ready variants=\(artworks.count)")
        return Delivery(artworks: artworks, framingByVariant: framingByVariant,
                        sizeByVariant: sizeByVariant)
    }

    // MARK: - Framing (mirrors the dynamic pipeline's policy)

    private struct FramedStill {
        let image: CGImage
        let framingLabel: String
    }

    /// Frames the cover into one variant size: aspect-fill
    /// center-crop, or — when that crop would cut away more than
    /// ~18% of the cover (a square cover into 3:4 loses 25%) —
    /// the whole cover aspect-fit over a blurred aspect-filled
    /// copy of itself, feather-blended at the fit boundary so no
    /// seam line shows. Pure CoreGraphics (CPU), safe while the
    /// app is backgrounded behind the lock screen.
    private static func framedStill(cgImage: CGImage, size: CGSize) -> FramedStill? {
        let width = Int(size.width), height = Int(size.height)
        guard width > 0, height > 0, cgImage.width > 0, cgImage.height > 0 else { return nil }
        let contentAspect = Double(cgImage.width) / Double(cgImage.height)
        let targetAspect = Double(width) / Double(height)
        let cropLoss = 1 - min(contentAspect, targetAspect) / max(contentAspect, targetAspect)
        if cropLoss > 0.18 {
            guard let image = extensionFilledStill(cgImage: cgImage, width: width, height: height) else { return nil }
            return FramedStill(image: image, framingLabel: "模糊延展填充（羽化融合）")
        }
        guard let image = cropFilledStill(cgImage: cgImage, width: width, height: height) else { return nil }
        return FramedStill(image: image, framingLabel: "裁切填充")
    }

    private static func makeContext(width: Int, height: Int,
                                    data: UnsafeMutableRawPointer? = nil,
                                    bytesPerRow: Int = 0) -> CGContext? {
        CGContext(
            data: data, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )
    }

    /// Aspect-fill draw of the whole image, centered (the crop
    /// keeps the full extent on the relatively shorter axis).
    private static func drawAspectFill(_ cgImage: CGImage, into context: CGContext,
                                       width: Int, height: Int) {
        let imageWidth = CGFloat(cgImage.width), imageHeight = CGFloat(cgImage.height)
        let scale = max(CGFloat(width) / imageWidth, CGFloat(height) / imageHeight)
        let drawWidth = imageWidth * scale, drawHeight = imageHeight * scale
        context.setFillColor(UIColor.black.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        // Preserve the existing correct orientation; do not flip the context.
        context.draw(cgImage, in: CGRect(x: (CGFloat(width) - drawWidth) / 2,
                                         y: (CGFloat(height) - drawHeight) / 2,
                                         width: drawWidth, height: drawHeight))
    }

    private static func cropFilledStill(cgImage: CGImage, width: Int, height: Int) -> CGImage? {
        guard let context = makeContext(width: width, height: height) else { return nil }
        drawAspectFill(cgImage, into: context, width: width, height: height)
        return context.makeImage()
    }

    /// Blurred-extension fill: background is the cover
    /// aspect-filled through a tiny downscale/upscale round trip
    /// (a smooth blur without convolution buffers); foreground is
    /// the whole cover aspect-fit, composited with a smoothstep
    /// feather across the fit boundary (edge-clamped samples, so
    /// color and sharpness cross the boundary continuously and
    /// no seam line shows — the same blend geometry the dynamic
    /// pipeline uses, reimplemented on the still).
    private static func extensionFilledStill(cgImage: CGImage, width: Int, height: Int) -> CGImage? {
        // Background.
        let tinyWidth = 18
        let tinyHeight = max(2, Int((Double(tinyWidth) * Double(height) / Double(width)).rounded()))
        guard let tinyContext = makeContext(width: tinyWidth, height: tinyHeight) else { return nil }
        drawAspectFill(cgImage, into: tinyContext, width: tinyWidth, height: tinyHeight)
        guard let tiny = tinyContext.makeImage(),
              let backgroundContext = makeContext(width: width, height: height) else { return nil }
        backgroundContext.interpolationQuality = .high
        backgroundContext.draw(tiny, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let background = backgroundContext.makeImage() else { return nil }

        // Foreground: whole cover aspect-fit.
        let fitScale = min(Double(width) / Double(cgImage.width),
                           Double(height) / Double(cgImage.height))
        let fitWidth = max(1, Int((Double(cgImage.width) * fitScale).rounded()))
        let fitHeight = max(1, Int((Double(cgImage.height) * fitScale).rounded()))
        guard let foregroundContext = makeContext(width: fitWidth, height: fitHeight) else { return nil }
        foregroundContext.interpolationQuality = .high
        foregroundContext.draw(cgImage, in: CGRect(x: 0, y: 0, width: fitWidth, height: fitHeight))
        guard let foreground = foregroundContext.makeImage() else { return nil }

        // Feathered composite in a BGRA buffer (channel order
        // does not affect the per-channel blend).
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        let drew = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = makeContext(width: width, height: height,
                                            data: buffer.baseAddress,
                                            bytesPerRow: bytesPerRow) else { return false }
            context.draw(background, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else { return nil }
        let foregroundBytesPerRow = fitWidth * 4
        var foregroundPixels = [UInt8](repeating: 0, count: foregroundBytesPerRow * fitHeight)
        let foregroundDrew = foregroundPixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = makeContext(width: fitWidth, height: fitHeight,
                                            data: buffer.baseAddress,
                                            bytesPerRow: foregroundBytesPerRow) else { return false }
            context.draw(foreground, in: CGRect(x: 0, y: 0, width: fitWidth, height: fitHeight))
            return true
        }
        guard foregroundDrew else { return nil }

        let offsetX = (width - fitWidth) / 2
        let offsetY = (height - fitHeight) / 2
        // Feather half-width: ~72 px at the 720-wide tier (a
        // 144 px transition), scaled down with the variant and
        // never wider than the fill band it softens or a third
        // of the fitted extent.
        func featherHalf(fillBand: Int, fitLength: Int) -> Int {
            guard fillBand > 0 else { return 0 }
            let base = max(16, min(72, min(width, height) / 10))
            return max(8, min(base, max(fillBand, 8), max(fitLength / 3, 8)))
        }
        // Per-axis foreground weight: 1 deep inside the fit
        // rect, 0 in the fill band, smoothstep across the
        // feather band centered on the fit edge.
        func axisAlpha(length: Int, offset: Int, fitLength: Int, half: Int) -> [Float] {
            guard half > 0 else { return [Float](repeating: 1, count: length) }
            let lastInside = offset + fitLength - 1
            return (0..<length).map { index in
                let depth = min(index - offset, lastInside - index)
                let t = min(1, max(0, (Float(depth) + Float(half)) / Float(2 * half)))
                return t * t * (3 - 2 * t)
            }
        }
        let alphaX = axisAlpha(length: width, offset: offsetX, fitLength: fitWidth,
                               half: featherHalf(fillBand: offsetX, fitLength: fitWidth))
        let alphaY = axisAlpha(length: height, offset: offsetY, fitLength: fitHeight,
                               half: featherHalf(fillBand: offsetY, fitLength: fitHeight))
        for y in 0..<height {
            let rowAlpha = alphaY[y]
            if rowAlpha <= 0 { continue }
            let sourceY = min(max(y - offsetY, 0), fitHeight - 1)
            for x in 0..<width {
                let alpha = rowAlpha * alphaX[x]
                if alpha <= 0 { continue }
                let sourceX = min(max(x - offsetX, 0), fitWidth - 1)
                let di = y * bytesPerRow + x * 4
                let si = sourceY * foregroundBytesPerRow + sourceX * 4
                if alpha >= 1 {
                    pixels[di] = foregroundPixels[si]
                    pixels[di + 1] = foregroundPixels[si + 1]
                    pixels[di + 2] = foregroundPixels[si + 2]
                } else {
                    let inverse = 1 - alpha
                    pixels[di] = UInt8(min(255, Float(foregroundPixels[si]) * alpha + Float(pixels[di]) * inverse + 0.5))
                    pixels[di + 1] = UInt8(min(255, Float(foregroundPixels[si + 1]) * alpha + Float(pixels[di + 1]) * inverse + 0.5))
                    pixels[di + 2] = UInt8(min(255, Float(foregroundPixels[si + 2]) * alpha + Float(pixels[di + 2]) * inverse + 0.5))
                }
                pixels[di + 3] = 255
            }
        }
        // Copy into a system-owned context before makeImage: an
        // image taken from an external-data context may reference
        // the caller's buffer, which does not outlive this scope.
        guard let context = makeContext(width: width, height: height),
              let destination = context.data else { return nil }
        let destinationRowBytes = context.bytesPerRow
        pixels.withUnsafeBytes { source in
            guard let base = source.baseAddress else { return }
            if destinationRowBytes == bytesPerRow {
                destination.copyMemory(from: base, byteCount: pixels.count)
            } else {
                for y in 0..<height {
                    destination.advanced(by: y * destinationRowBytes)
                        .copyMemory(from: base.advanced(by: y * bytesPerRow),
                                    byteCount: bytesPerRow)
                }
            }
        }
        return context.makeImage()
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

    // MARK: - Frozen video

    /// The variant's frozen loop: a cached file when a valid one
    /// exists, otherwise a fresh render of identical frames.
    /// Only a completed, validated video is published into the
    /// cache, so a cancelled render never leaves a truncated
    /// file behind.
    private static func frozenVideo(framed: CGImage, size: CGSize,
                                    identifier: String) async -> URL? {
        let fm = FileManager.default
        let url = cacheDirectory.appendingPathComponent("\(identifier).mp4")
        if fm.fileExists(atPath: url.path), await isValidFrozenVideo(at: url, size: size) {
            logger.info("Static immersive cache hit id=\(identifier, privacy: .public)")
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return Task.isCancelled ? nil : url
        }
        guard !Task.isCancelled else { return nil }
        try? fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let temporaryURL = cacheDirectory.appendingPathComponent("\(identifier)-\(UUID().uuidString).tmp.mp4")
        var completed = false
        defer {
            try? fm.removeItem(at: temporaryURL)
            logger.info("Static immersive render finished id=\(identifier, privacy: .public) complete=\(completed) cancelled=\(Task.isCancelled)")
        }
        do {
            let writer = try AVAssetWriter(outputURL: temporaryURL, fileType: .mp4)
            defer { if writer.status == .writing { writer.cancelWriting() } }
            let width = Int(size.width), height = Int(size.height)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 1_000_000,
                    AVVideoExpectedSourceFrameRateKey: frozenFPS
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
            let frames = frozenDurationSeconds * Int(frozenFPS)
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
                    guard let context = makeContext(
                        width: width, height: height,
                        data: CVPixelBufferGetBaseAddress(buffer),
                        bytesPerRow: CVPixelBufferGetBytesPerRow(buffer)) else { return false }
                    // Every frame is the same framed still: the
                    // system loops a picture that never moves.
                    context.draw(framed, in: CGRect(x: 0, y: 0, width: width, height: height))
                    return true
                }()
                guard drewFrame,
                      adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: frozenFPS)) else { return nil }
                writtenFrames += 1
            }
            guard writtenFrames == frames, !Task.isCancelled else { return nil }
            input.markAsFinished()
            writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: frozenFPS))
            await writer.finishWriting()
            guard writer.status == .completed, !Task.isCancelled else { return nil }
            guard await isValidFrozenVideo(at: temporaryURL, size: size), !Task.isCancelled else { return nil }
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: temporaryURL)
            } else {
                try fm.moveItem(at: temporaryURL, to: url)
            }
            completed = true
            return url
        } catch {
            logger.error("Static immersive render failed id=\(identifier, privacy: .public) error=\(String(describing: error), privacy: .public)")
            return nil
        }
    }

    private static func isValidFrozenVideo(at url: URL, size: CGSize) async -> Bool {
        do {
            let asset = AVURLAsset(url: url)
            guard try await asset.load(.isPlayable) else { return false }
            let duration = try await asset.load(.duration)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard let track = tracks.first else { return false }
            let naturalSize = try await track.load(.naturalSize)
            return duration.seconds.isFinite
                && abs(duration.seconds - Double(frozenDurationSeconds)) < 0.2
                && naturalSize == size
        } catch {
            return false
        }
    }

    // MARK: - Cache bookkeeping

    /// Tracks which frozen loops the system may currently be
    /// showing so trim never deletes one from under it; older
    /// loops age out LRU-style under a small count cap. This
    /// cache is separate from the dynamic cover's directory and
    /// budget.
    private actor Cache {
        private var publishedIDs: Set<String> = []
        /// The previous delivery stays protected through one
        /// more publish: the system may still be reading its
        /// files while the replacement artwork takes over.
        private var previousPublishedIDs: Set<String> = []

        func markPublished(_ ids: Set<String>) {
            previousPublishedIDs = publishedIDs
            publishedIDs = ids
            trim()
        }

        private func trim() {
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(
                at: cacheDirectory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
            // Orphaned render temporaries (fix199): a killed
            // process never runs the renderer's defer, and
            // the finished-file filter below skips .tmp.mp4
            // forever. Renders finish in seconds, so anything
            // older than an hour is a dead process's residue.
            let tmpCutoff = Date().addingTimeInterval(-3600)
            for file in files where file.lastPathComponent.hasSuffix(".tmp.mp4") {
                let modified = (try? file.resourceValues(
                    forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if modified < tmpCutoff {
                    try? fm.removeItem(at: file)
                }
            }
            let finished = files.filter {
                $0.pathExtension == "mp4" && !$0.lastPathComponent.hasSuffix(".tmp.mp4")
            }
            let protected = publishedIDs.union(previousPublishedIDs)
            let evictable = finished
                .filter { !protected.contains($0.deletingPathExtension().lastPathComponent) }
                .sorted {
                    let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return a > b
                }
            for file in evictable.dropFirst(8) {
                try? fm.removeItem(at: file)
            }
        }
    }

    // MARK: - Helpers

    private struct PreviewBox: @unchecked Sendable {
        let image: UIImage
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
#endif
