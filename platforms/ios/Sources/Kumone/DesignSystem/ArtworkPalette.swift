import CoreGraphics
import CoreImage
import SwiftUI

/// Dominant-color extraction for artwork-driven backgrounds
/// (kaset's ColorExtractor approach: tiny bitmap, saturation-weighted averages).
struct ArtworkColors: Equatable {
    var primary: Color
    var secondary: Color
    /// 封面原始平均亮度（0–1，未钳制），沉浸背景据此判断明暗。
    var brightness: Double = 0.18
    var hue: Double = 0
    var saturation: Double = 0
    /// 封面底部条带（下 18%）实际色的 HSB：详情页
    /// 交界融合的渐变衔接色，与封面下边缘同源，
    /// 不是整图加权色。取不到时 hasBottomColor 为
    /// false，背景回退整图色相口径。
    var bottomHue: Double = 0
    var bottomSaturation: Double = 0
    var bottomBrightness: Double = 0
    var hasBottomColor: Bool = false

    /// 浅色封面：文字转深色。
    var isLight: Bool { brightness > 0.60 }

    static let fallback = ArtworkColors(
        primary: Color(red: 0.16, green: 0.16, blue: 0.20),
        secondary: Color(red: 0.09, green: 0.09, blue: 0.12)
    )
}

enum ArtworkPalette {
    private static var cache: [String: ArtworkColors] = [:]
    private static var cacheOrder: [String] = []

    /// 条数上限（fix223 item X9）：512 条 LRU。原
    /// 实现超 200 条整表清空（长时浏览时周期性全
    /// 失效重算）；现按使用序逐条淘汰最旧，命中刷
    /// 新序。每条约百字节量级，512 条驻留可忽略，
    /// 上限只为长时会话封顶。
    private static let cacheCapacity = 512

    @MainActor
    static func extract(from image: PlatformImage, cacheKey: String) -> ArtworkColors {
        if let cached = cache[cacheKey] {
            cacheOrder.removeAll { $0 == cacheKey }
            cacheOrder.append(cacheKey)
            return cached
        }
        let colors = compute(from: image)
        cache[cacheKey] = colors
        cacheOrder.append(cacheKey)
        while cacheOrder.count > cacheCapacity {
            let evicted = cacheOrder.removeFirst()
            cache[evicted] = nil
        }
        return colors
    }

    /// 内存警告回收入口（fix223 item X11）：歌手页
    /// 背景取色缓存与图片主缓存同口径清空，按需
    /// 重新提取。
    @MainActor
    static func clearCache() {
        cache.removeAll()
        cacheOrder.removeAll()
    }

    private static func compute(from image: PlatformImage) -> ArtworkColors {
        guard let cgImage = image.cgImageRef else { return .fallback }
        let size = 10
        let bytesPerPixel = 4
        let bytesPerRow = bytesPerPixel * size
        let bitsPerComponent = 8
        var rawData = [UInt8](repeating: 0, count: size * size * bytesPerPixel)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let context = CGContext(
            data: &rawData,
            width: size,
            height: size,
            bitsPerComponent: bitsPerComponent,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return .fallback }

        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        var samples: [(h: CGFloat, s: CGFloat, b: CGFloat, weight: CGFloat)] = []
        for y in 0..<size {
            for x in 0..<size {
                let offset = (y * size + x) * bytesPerPixel
                let r = CGFloat(rawData[offset]) / 255.0
                let g = CGFloat(rawData[offset + 1]) / 255.0
                let b_val = CGFloat(rawData[offset + 2]) / 255.0
                let a = CGFloat(rawData[offset + 3]) / 255.0
                guard a > 0.1 else { continue }

                // Convert RGB to HSB
                let maxC = max(r, max(g, b_val))
                let minC = min(r, min(g, b_val))
                let delta = maxC - minC

                var h: CGFloat = 0
                let s: CGFloat = maxC == 0 ? 0 : delta / maxC
                let b: CGFloat = maxC

                if delta > 0.00001 {
                    if r == maxC {
                        h = (g - b_val) / delta
                    } else if g == maxC {
                        h = 2 + (b_val - r) / delta
                    } else {
                        h = 4 + (r - g) / delta
                    }
                    h /= 6.0
                    if h < 0 { h += 1.0 }
                }

                // Weight vivid mid-brightness pixels highest.
                let weight = s * (1 - abs(b - 0.55))
                samples.append((h, s, b, max(weight, 0.01)))
            }
        }
        guard !samples.isEmpty else { return .fallback }

        // Dominant hue = weighted circular mean.
        var sinSum: CGFloat = 0, cosSum: CGFloat = 0, weightSum: CGFloat = 0
        var satSum: CGFloat = 0, brightSum: CGFloat = 0
        var rawBrightSum: CGFloat = 0
        for sample in samples {
            let angle = sample.h * 2 * .pi
            sinSum += sin(angle) * sample.weight
            cosSum += cos(angle) * sample.weight
            satSum += sample.s * sample.weight
            brightSum += sample.b * sample.weight
            rawBrightSum += sample.b
            weightSum += sample.weight
        }
        let rawBrightness = rawBrightSum / CGFloat(samples.count)
        var hue = atan2(sinSum, cosSum) / (2 * .pi)
        if hue < 0 { hue += 1 }
        let saturation = min(satSum / weightSum * 1.15, 0.72)
        let brightness = brightSum / weightSum

        let primary = Color(hue: hue, saturation: saturation,
                            brightness: min(max(brightness, 0.32), 0.5))
        let secondary = Color(hue: (hue + 0.06).truncatingRemainder(dividingBy: 1),
                              saturation: min(saturation * 1.1, 0.8),
                              brightness: min(max(brightness * 0.5, 0.12), 0.26))
        let bottom = bottomStripHSB(from: image)
        return ArtworkColors(primary: primary, secondary: secondary,
                             brightness: Double(rawBrightness),
                             hue: Double(hue), saturation: Double(saturation),
                             bottomHue: bottom?.h ?? 0,
                             bottomSaturation: bottom?.s ?? 0,
                             bottomBrightness: bottom?.b ?? 0,
                             hasBottomColor: bottom != nil)
    }

    /// 封面底部条带平均色（下 18%）：CIImage 坐标
    /// 原点在左下，条带取 extent 的 minY 侧即视觉
    /// 底部，与位图行序无关。CIAreaAverage 输出整
    /// 幅同色，裁 1×1 读像素即可。失败返回 nil，
    /// 调用方回退整图色相。
    /// 条带平均共用上下文（extract 在 MainActor 上
    /// 同步调用，静态复用避免每次新建 CIContext）。
    private static let stripContext = CIContext(options: [.cacheIntermediates: false])

    private static func bottomStripHSB(
        from image: PlatformImage
    ) -> (h: Double, s: Double, b: Double)? {
        guard let cgImage = image.cgImageRef else { return nil }
        var ciImage = CIImage(cgImage: cgImage)
        #if os(iOS)
        ciImage = ciImage.oriented(image.imageOrientation.cgOrientation)
        #endif
        let extent = ciImage.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        let stripRect = CGRect(
            x: extent.minX, y: extent.minY,
            width: extent.width, height: extent.height * 0.18)
        let strip = ciImage.cropped(to: stripRect)
        guard let filter = CIFilter(name: "CIAreaAverage") else { return nil }
        filter.setValue(strip, forKey: kCIInputImageKey)
        filter.setValue(CIVector(cgRect: stripRect), forKey: kCIInputExtentKey)
        guard let output = filter.outputImage else { return nil }
        let pixelRect = CGRect(
            x: output.extent.minX, y: output.extent.minY, width: 1, height: 1)
        guard let cgPixel = stripContext.createCGImage(output, from: pixelRect) else {
            return nil
        }
        var rgba: [UInt8] = [0, 0, 0, 0]
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue
        guard let bitmap = CGContext(
            data: &rgba, width: 1, height: 1,
            bitsPerComponent: 8, bytesPerRow: 4,
            space: colorSpace, bitmapInfo: bitmapInfo) else { return nil }
        bitmap.draw(cgPixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let r = CGFloat(rgba[0]) / 255.0
        let g = CGFloat(rgba[1]) / 255.0
        let bVal = CGFloat(rgba[2]) / 255.0
        let maxC = max(r, max(g, bVal))
        let minC = min(r, min(g, bVal))
        let delta = maxC - minC
        var h: CGFloat = 0
        let s: CGFloat = maxC == 0 ? 0 : delta / maxC
        if delta > 0.00001 {
            if r == maxC {
                h = (g - bVal) / delta
            } else if g == maxC {
                h = 2 + (bVal - r) / delta
            } else {
                h = 4 + (r - g) / delta
            }
            h /= 6.0
            if h < 0 { h += 1.0 }
        }
        return (Double(h), Double(s), Double(maxC))
    }
}
