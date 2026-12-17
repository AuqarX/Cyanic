// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Player-page backdrop, ported from MeloX's `NowPlayingBackground`.
///
/// Cyanic adaptation: artwork arrives as an in-memory image plus
/// its cache key (the player page already holds both), so every
/// style renders from `artworkImage` directly and the flowing
/// light palette is extracted from its CGImage. Style dispatch,
/// veil opacities, legibility gradients and the 0.55s style-switch
/// animation are MeloX's. The root is opaque from the first frame
/// (black underlay), matching Cyanic's #104 background rule.
struct MeloXPlayerBackgroundView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.accessibilityReduceMotion)
    private var accessibilityReduceMotion
    @Environment(\.displayScale) private var displayScale

    let artworkImage: PlatformImage?
    let artworkKey: String?
    let isBehindLyrics: Bool

    @State private var flowingLightPalette:
        ArtworkFlowingLightPalette

    init(
        artworkImage: PlatformImage?,
        artworkKey: String?,
        isBehindLyrics: Bool
    ) {
        self.artworkImage = artworkImage
        self.artworkKey = artworkKey
        self.isBehindLyrics = isBehindLyrics
        _flowingLightPalette = State(
            initialValue:
                FlowingLightPaletteExtractor
                    .cachedPalette(forKey: artworkKey)
                    ?? .fallback
        )
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black

                backgroundContent(in: proxy.size)
                    .transition(.opacity)

                if backgroundVeilOpacity > 0 {
                    Color.black.opacity(backgroundVeilOpacity)
                }

                if !legibilityGradientColors.isEmpty {
                    LinearGradient(
                        colors: legibilityGradientColors,
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            }
            .frame(
                width: proxy.size.width,
                height: proxy.size.height
            )
            .clipped()
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
        .animation(
            accessibilityReduceMotion
                ? nil
                : .easeInOut(duration: 0.55),
            value: settings.playerBackgroundStyle
        )
        .task(id: paletteTaskID) {
            await loadFlowingLightPalette()
        }
    }

    @ViewBuilder
    private func backgroundContent(
        in size: CGSize
    ) -> some View {
        switch settings.playerBackgroundStyle {
        case .appleMusicBackdrop:
            #if os(iOS)
            NowPlayingAppleMusicBackground(
                artworkImage: artworkImage,
                artworkKey: artworkKey,
                isBehindLyrics: isBehindLyrics,
                motionIntensity:
                    settings.playerBackgroundMotionIntensity,
                saturation:
                    settings.playerBackgroundSaturation,
                audioResponseEnabled:
                    settings
                        .playerBackgroundAudioResponseEnabled,
                renderQuality:
                    settings.playerBackgroundRenderQuality
            )
            .frame(
                width: size.width,
                height: size.height
            )
            #else
            blurredArtworkBackground(in: size)
            #endif

        case .flowingLight:
            NowPlayingFlowingLightBackground(
                size: size,
                palette: flowingLightPalette,
                motionIntensity:
                    settings.playerBackgroundMotionIntensity,
                saturation:
                    settings.playerBackgroundSaturation,
                beatEffectsEnabled:
                    settings
                        .playerBackgroundBeatEffectsEnabled,
                renderQuality:
                    settings.playerBackgroundRenderQuality
            )
            .frame(
                width: size.width,
                height: size.height
            )

        case .blurredArtwork:
            blurredArtworkBackground(in: size)
        }
    }

    @ViewBuilder
    private func blurredArtworkBackground(
        in size: CGSize
    ) -> some View {
        let blur = max(CGFloat(settings.playerBackgroundBlur), 0)
        let scale = max(displayScale, 1)
        let longestPixelEdge = max(size.width * scale, size.height * scale, 1)
        let downscale: CGFloat = blur > 2
            ? min(360 / longestPixelEdge, 1)
            : 1
        let renderWidth = max((size.width * downscale).rounded(.up), 1)
        let renderHeight = max((size.height * downscale).rounded(.up), 1)
        let effectiveBlur = blur * downscale

        if let artworkImage {
            let artworkLayer = Image(platformImage: artworkImage)
                .resizable()
                .scaledToFill()
                .frame(
                    width: renderWidth,
                    height: renderHeight
                )
                .clipped()
                .scaleEffect(1.35)
                .blur(radius: effectiveBlur, opaque: true)
                .saturation(settings.playerBackgroundSaturation)
                .frame(width: renderWidth, height: renderHeight)
                .clipped()

            if downscale < 0.999 {
                artworkLayer
                    .drawingGroup(opaque: true)
                    .scaleEffect(
                        x: size.width / renderWidth,
                        y: size.height / renderHeight
                    )
                    .frame(width: size.width, height: size.height)
            } else {
                artworkLayer
            }
        }
    }

    private var backgroundVeilOpacity: Double {
        switch settings.playerBackgroundStyle {
        case .appleMusicBackdrop:
            0
        case .flowingLight:
            0.02
        case .blurredArtwork:
            0.10
        }
    }

    private var legibilityGradientColors: [Color] {
        switch settings.playerBackgroundStyle {
        case .appleMusicBackdrop:
            []
        case .flowingLight:
            [
                .black.opacity(0.015),
                .black.opacity(0.05),
                .black.opacity(0.36),
            ]
        case .blurredArtwork:
            [
                .black.opacity(0.04),
                .black.opacity(0.12),
                .black.opacity(0.48),
            ]
        }
    }

    private var paletteTaskID:
        MeloXPlayerBackgroundPaletteTaskID {
        MeloXPlayerBackgroundPaletteTaskID(
            artworkKey: artworkKey,
            artworkIdentity: artworkImage.map {
                ObjectIdentifier($0)
            },
            usesFlowingLight:
                settings.playerBackgroundStyle
                    == .flowingLight
        )
    }

    private func loadFlowingLightPalette() async {
        guard settings.playerBackgroundStyle
            == .flowingLight else {
            return
        }
        let palette =
            await FlowingLightPaletteExtractor
                .shared
                .palette(
                    for: artworkCGImage,
                    key: artworkKey
                )
        guard !Task.isCancelled,
              palette != flowingLightPalette else {
            return
        }
        withAnimation(
            accessibilityReduceMotion
                ? nil
                : .easeInOut(duration: 0.8)
        ) {
            flowingLightPalette = palette
        }
    }

    private var artworkCGImage: CGImage? {
        #if os(iOS)
        artworkImage?.cgImage
        #else
        artworkImage?.cgImageRef
        #endif
    }
}

private struct MeloXPlayerBackgroundPaletteTaskID:
    Equatable {
    let artworkKey: String?
    /// Image instance identity, so a late-arriving or swapped
    /// image under an unchanged key still re-extracts.
    let artworkIdentity: ObjectIdentifier?
    let usesFlowingLight: Bool
}
