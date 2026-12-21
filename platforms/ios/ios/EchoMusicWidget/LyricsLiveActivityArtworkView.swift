// SPDX-License-Identifier: GPL-3.0-only
// Copied from youshen2/MeloX, commit a41ea0e1e1fa69fb543d827b853fe3aff5420951.
// Source: MeloXLyricsWidget/LyricsLiveActivityArtworkView.swift
// Adapted for Echo Music system lyrics. See ThirdPartyNotices/MeloX.md.
import ImageIO
import SwiftUI

struct LyricsLiveActivityArtworkView: View {
    let state: LyricsLiveActivityAttributes.ContentState
    var cornerRadius: CGFloat

    var body: some View {
        Group {
            if state.presentation.showsArtwork {
                artwork
            } else {
                placeholder
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(.rect(cornerRadius: cornerRadius))
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var artwork: some View {
        if let image = decodedImage {
            image.resizable()
                .scaledToFill()
        } else {
            placeholder
        }
    }

    private var decodedImage: Image? {
        // fix223 item X8: thumbnail decode capped at
        // the display size (72pt policy size at 3x)
        // instead of a full-image decode with immediate
        // caching — the extension process no longer
        // materializes (or retains) a full-size bitmap
        // for a 72pt slot. The host already caps the
        // payload at the same policy size; this bound
        // also covers payloads from older hosts.
        let maximumPixelSize =
            LyricsLiveActivityArtworkPolicy.maximumPixelSize
            * Int(LyricsLiveActivityArtworkPolicy.imageScale)
        guard let data = state.artworkData,
              let source = CGImageSourceCreateWithData(
                data as CFData,
                nil
              ),
              let image = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
                    kCGImageSourceShouldCacheImmediately: true
                ] as CFDictionary
              )
        else {
            return nil
        }
        return Image(
            decorative: image,
            scale: CGFloat(
                LyricsLiveActivityArtworkPolicy
                    .imageScale
            ),
            orientation: .up
        )
    }

    private var placeholder: some View {
        ZStack {
            Color.white.opacity(0.12)
            Image(systemName: "music.note")
                .foregroundStyle(.white.opacity(0.8))
        }
    }
}
