import CoreImage
import SwiftUI

/// 预烘焙磨砂玻璃衬底（#139 路径 3）：交互玻璃面
/// （音质胶囊、人声分离面板）不再逐帧采样动态
/// Metal 背景，改用按曲目预渲染的模糊封面纹理
/// 作采样源——背景变化（切歌）时更新一次，帧间
/// 零采样成本。视觉为磨砂玻璃（模糊封面 +
/// ultraThinMaterial + 描边），展开菜单仍走系统
/// Menu 液态玻璃呈现，不受影响。
final class PrebakedArtworkBlurCache: @unchecked Sendable {
    static let shared = PrebakedArtworkBlurCache()

    private let cache = NSCache<NSString, PlatformImage>()
    private let lock = NSLock()
    private var inflight: [String: Task<PlatformImage?, Never>] = [:]
    private let context = CIContext(options: [.cacheIntermediates: false])

    private init() {
        cache.totalCostLimit = 8 * 1024 * 1024
        cache.countLimit = 8
    }

    /// 按封面身份键取预烘焙模糊图：命中直接返回，
    /// 未命中后台 utility 渲染（同键在途合并）。
    /// 无封面图或无键时返回 nil，调用方回落纯材质。
    func blurredImage(
        for image: PlatformImage?,
        key: String?
    ) async -> PlatformImage? {
        guard let image, let key else { return nil }
        if let hit = cache.object(forKey: key as NSString) {
            return hit
        }
        let task: Task<PlatformImage?, Never> = lock.withLock {
            if let existing = inflight[key] { return existing }
            let created = Task.detached(priority: .utility) { [self] in
                render(image: image, key: key)
            }
            inflight[key] = created
            return created
        }
        let rendered = await task.value
        lock.withLock { inflight[key] = nil }
        return rendered
    }

    private func render(
        image: PlatformImage,
        key: String
    ) -> PlatformImage? {
        guard let cgSource = image.cgImageRef else { return nil }
        var ciImage = CIImage(cgImage: cgSource)
        #if os(iOS)
        ciImage = ciImage.oriented(image.imageOrientation.cgOrientation)
        #endif
        let extent = ciImage.extent
        let longEdge = max(extent.width, extent.height)
        guard longEdge > 0 else { return nil }
        // 烘焙档位：长边 256px、半径 18px（等效全屏
        // 磨砂强度），小面采样足够且渲染便宜。
        let targetLongEdge: CGFloat = 256
        if longEdge > targetLongEdge {
            let factor = targetLongEdge / longEdge
            ciImage = ciImage.transformed(
                by: CGAffineTransform(scaleX: factor, y: factor)
            )
        }
        let blurred = ciImage.clampedToExtent()
            .applyingFilter(
                "CIGaussianBlur",
                parameters: [kCIInputRadiusKey: NSNumber(value: 18.0)]
            )
            .cropped(to: ciImage.extent)
        guard let cgOutput = context.createCGImage(
            blurred,
            from: ciImage.extent
        ) else { return nil }
        #if os(iOS)
        let output = PlatformImage(
            cgImage: cgOutput,
            scale: 1,
            orientation: .up
        )
        #else
        let output = PlatformImage(
            cgImage: cgOutput,
            size: NSSize(width: cgOutput.width, height: cgOutput.height)
        )
        #endif
        cache.setObject(
            output,
            forKey: key as NSString,
            cost: cgOutput.width * cgOutput.height * 4
        )
        return output
    }
}

/// 磨砂玻璃面：预烘焙模糊封面（静态纹理）+
/// ultraThinMaterial + 描边。烘焙未就绪或无封面
/// 时回落纯材质（与星星/••• 材质圆同口径）。
struct PrebakedFrostedGlass<S: InsettableShape>: ViewModifier {
    let artworkImage: PlatformImage?
    let artworkKey: String?
    let shape: S

    @State private var baked: PlatformImage?

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    if let baked {
                        Image(platformImage: baked)
                            .resizable()
                            .scaledToFill()
                    }
                    shape.fill(Theme.Glass.staticMaterial)
                    shape.fill(Color.black.opacity(0.08))
                }
                .clipShape(shape)
            }
            .overlay {
                shape.strokeBorder(
                    .white.opacity(0.16),
                    lineWidth: 0.8
                )
            }
            .task(id: artworkKey) {
                // 切歌竞态守卫：旧任务的共享渲染可能在
                // 新键渲染之后才返回，赋值前复核任务
                // 未取消且键仍为当前键，防旧纹理写回。
                let requestedKey = artworkKey
                let image = await PrebakedArtworkBlurCache.shared
                    .blurredImage(for: artworkImage, key: requestedKey)
                guard !Task.isCancelled, requestedKey == artworkKey
                else { return }
                baked = image
            }
    }
}

extension View {
    func prebakedFrostedGlass(
        artworkImage: PlatformImage?,
        artworkKey: String?,
        in shape: some InsettableShape
    ) -> some View {
        modifier(
            PrebakedFrostedGlass(
                artworkImage: artworkImage,
                artworkKey: artworkKey,
                shape: shape
            )
        )
    }
}
