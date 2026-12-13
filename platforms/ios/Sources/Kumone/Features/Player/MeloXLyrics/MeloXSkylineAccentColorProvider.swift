// Echo seam: minimal replacement for MeloX's ArtworkAccentColorProvider
// (Core/Artwork, not ported). SkylineLyricsView only needs the fallback
// color and accentColor(for:); this keeps MeloX's average-color sampling
// and readable-accent shaping, without the detail-asset / flowing-light
// machinery the rest of MeloX uses.

import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

actor MeloXSkylineAccentColorProvider {
    static let shared = MeloXSkylineAccentColorProvider()
    nonisolated static let fallback = SIMD3<Double>(repeating: 0.86)

    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private var cache: [URL: SIMD3<Double>] = [:]

    func accentColor(for artworkURL: URL?) async -> SIMD3<Double> {
        guard let artworkURL else { return Self.fallback }
        if let cached = cache[artworkURL] {
            return cached
        }

        let accent: SIMD3<Double>
        do {
            let requestURL = optimizedArtworkURL(for: artworkURL)
            let (data, _) = try await URLSession.shared.data(from: requestURL)
            try Task.checkCancellation()
            guard let image = CIImage(
                data: data,
                options: [.applyOrientationProperty: true]
            ) else {
                return Self.fallback
            }
            accent = readableAccent(averageColor(of: downsampled(image)))
        } catch {
            return Self.fallback
        }

        cache[artworkURL] = accent
        return accent
    }

    private func optimizedArtworkURL(for artworkURL: URL) -> URL {
        guard artworkURL.host?.hasSuffix(".music.126.net") == true,
              var components = URLComponents(
                url: artworkURL,
                resolvingAgainstBaseURL: false
              ) else {
            return artworkURL
        }

        var queryItems = components.queryItems ?? []
        queryItems.removeAll { $0.name.caseInsensitiveCompare("param") == .orderedSame }
        queryItems.append(URLQueryItem(name: "param", value: "160y160"))
        components.queryItems = queryItems
        return components.url ?? artworkURL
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

    private func averageColor(of image: CIImage) -> SIMD3<Double> {
        let filter = CIFilter.areaAverage()
        filter.inputImage = image
        filter.extent = image.extent
        guard let outputImage = filter.outputImage else { return Self.fallback }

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

    private func readableAccent(_ source: SIMD3<Double>) -> SIMD3<Double> {
        let sourcePeak = max(source.x, source.y, source.z)
        guard sourcePeak > 0.04 else { return Self.fallback }

        let luminance = relativeLuminance(source)
        var accent = SIMD3<Double>(
            luminance + (source.x - luminance) * 1.35,
            luminance + (source.y - luminance) * 1.35,
            luminance + (source.z - luminance) * 1.35
        )

        let peak = max(accent.x, accent.y, accent.z)
        if peak < 0.76 {
            accent *= 0.76 / max(peak, 0.01)
        }

        let spread = max(accent.x, accent.y, accent.z)
            - min(accent.x, accent.y, accent.z)
        if spread < 0.08 {
            let neutral = min(max(luminance + 0.28, 0.74), 0.92)
            return SIMD3<Double>(repeating: neutral)
        }

        return SIMD3<Double>(
            min(max(accent.x, 0), 1),
            min(max(accent.y, 0), 1),
            min(max(accent.z, 0), 1)
        )
    }

    private func relativeLuminance(_ color: SIMD3<Double>) -> Double {
        color.x * 0.2126 + color.y * 0.7152 + color.z * 0.0722
    }
}

#if os(iOS)
import SwiftUI
import UIKit

// Echo seam: minimal replacement for MeloX's ScreenAwakeCoordinator-backed
// `keepsScreenAwake` modifier (Core/System, not ported). MeloX refcounts
// requests across views; Skyline is the only user here, so this drives
// UIApplication.isIdleTimerDisabled directly while visible and active.
extension View {
    func meloXKeepsScreenAwake(_ isEnabled: Bool) -> some View {
        modifier(MeloXKeepsScreenAwakeModifier(isEnabled: isEnabled))
    }
}

private struct MeloXKeepsScreenAwakeModifier: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase

    let isEnabled: Bool

    @State private var isVisible = false

    func body(content: Content) -> some View {
        content
            .onAppear {
                isVisible = true
                updateRequest()
            }
            .onDisappear {
                isVisible = false
                UIApplication.shared.isIdleTimerDisabled = false
            }
            .onChange(of: isEnabled) { _, _ in
                updateRequest()
            }
            .onChange(of: scenePhase) { _, _ in
                updateRequest()
            }
    }

    private func updateRequest() {
        UIApplication.shared.isIdleTimerDisabled =
            isEnabled && isVisible && scenePhase == .active
    }
}
#endif
