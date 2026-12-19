// SPDX-License-Identifier: GPL-3.0-only
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// Extracts the 3×3 flowing-light palette from artwork the player
/// already holds in memory. The sampling algorithm (160px Lanczos
/// downsample, then one `areaAverage` per grid cell) is MeloX's
/// `ArtworkAccentColorProvider.makeFlowingLightPalette`, rehomed
/// from a URL-fetching provider to a CGImage-in actor so Cyanic's
/// backdrop never re-downloads artwork it already has.
actor FlowingLightPaletteExtractor {
    static let shared = FlowingLightPaletteExtractor()

    private nonisolated static let paletteCache = FlowingLightPaletteCache()

    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    nonisolated static func cachedPalette(
        forKey artworkKey: String?
    ) -> ArtworkFlowingLightPalette? {
        guard let artworkKey else { return nil }
        return paletteCache.palette(forKey: artworkKey)
    }

    /// 内存警告回收入口（内存优化 B 组）：与背景渲染
    /// 缓存的 clearCache 同口径，取色按需重新提取。
    nonisolated static func clearCache() {
        paletteCache.removeAll()
    }

    func palette(
        for cgImage: CGImage?,
        key artworkKey: String?
    ) -> ArtworkFlowingLightPalette {
        if let artworkKey,
           let cached = Self.paletteCache.palette(forKey: artworkKey) {
            return cached
        }
        guard let cgImage else { return .fallback }

        let preparedImage = downsampled(CIImage(cgImage: cgImage))
        let palette = makeFlowingLightPalette(from: preparedImage)
        if let artworkKey {
            Self.paletteCache.insert(palette, forKey: artworkKey)
        }
        return palette
    }

    private func downsampled(_ image: CIImage) -> CIImage {
        let maximumDimension = max(image.extent.width, image.extent.height)
        guard maximumDimension > 160 else { return image }

        let scale = 160 / maximumDimension
        let filter = CIFilter.lanczosScaleTransform()
        filter.inputImage = image
        filter.scale = Float(scale)
        filter.aspectRatio = 1
        return filter.outputImage ?? image
    }

    private func makeFlowingLightPalette(
        from image: CIImage
    ) -> ArtworkFlowingLightPalette {
        let extent = image.extent.integral
        guard !extent.isEmpty, !extent.isInfinite else {
            return .fallback
        }

        let dimension =
            ArtworkFlowingLightPalette.gridDimension
        let cellWidth = extent.width / CGFloat(dimension)
        let cellHeight = extent.height / CGFloat(dimension)
        let colors: [SIMD3<Double>] = (0..<dimension).flatMap { row in
            (0..<dimension).map { column in
                let cell = CGRect(
                    x: extent.minX
                        + CGFloat(column) * cellWidth,
                    y: extent.minY
                        + CGFloat(dimension - row - 1)
                            * cellHeight,
                    width: cellWidth,
                    height: cellHeight
                )
                return averageColor(
                    of: image,
                    extent: cell
                )
            }
        }
        return ArtworkFlowingLightPalette(
            colorsRGB: colors
        )
    }

    private func averageColor(
        of image: CIImage,
        extent: CGRect
    ) -> SIMD3<Double> {
        let filter = CIFilter.areaAverage()
        filter.inputImage = image
        filter.extent = extent
        guard let outputImage = filter.outputImage else {
            return SIMD3<Double>(repeating: 0.86)
        }

        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(
            outputImage,
            toBitmap: &pixel,
            rowBytes: 4,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: colorSpace
        )

        return SIMD3<Double>(
            Double(pixel[0]) / 255,
            Double(pixel[1]) / 255,
            Double(pixel[2]) / 255
        )
    }
}

private nonisolated final class FlowingLightPaletteBox:
    NSObject, @unchecked Sendable {
    let palette: ArtworkFlowingLightPalette

    init(_ palette: ArtworkFlowingLightPalette) {
        self.palette = palette
    }
}

private nonisolated final class FlowingLightPaletteCache: @unchecked Sendable {
    private let storage = NSCache<NSString, FlowingLightPaletteBox>()

    init() {
        // 内存分档上限（内存优化 B 组）：高档与分档前
        // 一致（12MB/80），低档减半。
        let tier = DeviceMemoryTier.current
        storage.countLimit = tier.paletteCacheCountLimit
        storage.totalCostLimit = tier.paletteCacheCostLimit
    }

    func palette(forKey key: String) -> ArtworkFlowingLightPalette? {
        storage.object(forKey: key as NSString)?.palette
    }

    func insert(_ palette: ArtworkFlowingLightPalette, forKey key: String) {
        let cost = palette.colorsRGB.count
            * MemoryLayout<SIMD3<Double>>.stride
        storage.setObject(
            FlowingLightPaletteBox(palette),
            forKey: key as NSString,
            cost: cost
        )
    }

    func removeAll() {
        storage.removeAllObjects()
    }
}
