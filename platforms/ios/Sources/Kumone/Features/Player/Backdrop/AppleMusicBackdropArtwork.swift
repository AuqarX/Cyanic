// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import SwiftUI
import UIKit

private struct AppleMusicBackdropArtworkKey: Hashable {
    let artworkKey: String?
    let blurRadius: Double
    let isLowPower: Bool
}

/// Manages pre-blurred artwork baking and smooth song-switch
/// crossfades outside the backdrop's per-frame `TimelineView`.
///
/// Cyanic adaptation of MeloX's view: the source artwork arrives
/// as an in-memory image plus its cache key (Cyanic's player page
/// already holds both), so the URL download layer is gone and the
/// bake runs straight from the provided image. The crossfade
/// state machine is MeloX's, with artwork identity tracked by key
/// instead of URL.
struct AppleMusicBackdropArtwork<ArtworkContent: View>: View {
    @Environment(\.accessibilityReduceMotion)
    private var accessibilityReduceMotion

    let artworkImage: UIImage?
    let artworkKey: String?
    let blurRadius: Double
    let isLowPower: Bool
    private let artworkContent: (UIImage) -> ArtworkContent

    @State private var displayedKey: String?
    @State private var displayedBlurRadius: Double = 0
    @State private var displayedIsLowPower = false
    @State private var displayedImage: UIImage?
    @State private var outgoingImage: UIImage?
    @State private var hasOutgoingSource = false
    @State private var incomingOpacity = 1.0
    @State private var transitionGeneration: UInt = 0

    init(
        artworkImage: UIImage?,
        artworkKey: String?,
        blurRadius: Double,
        isLowPower: Bool,
        @ViewBuilder artworkContent: @escaping (UIImage) -> ArtworkContent
    ) {
        self.artworkImage = artworkImage
        self.artworkKey = artworkKey
        self.blurRadius = blurRadius
        self.isLowPower = isLowPower
        self.artworkContent = artworkContent

        if let artworkKey,
           let cached = ArtworkBackdropRenderer.cachedImage(
               forKey: artworkKey,
               blurRadius: blurRadius,
               isLowPower: isLowPower
           ) {
            _displayedKey = State(initialValue: artworkKey)
            _displayedBlurRadius = State(initialValue: blurRadius)
            _displayedIsLowPower = State(initialValue: isLowPower)
            _displayedImage = State(initialValue: cached)
        } else if let artworkImage {
            // No baked cache yet: seed the sharp artwork so
            // the first frame shows the cover instead of the
            // gray placeholder. `displayedKey` stays nil, so
            // `loadCurrentArtwork` still bakes and then
            // crossfades from this seed (it becomes the
            // outgoing layer) to the blurred result.
            _displayedImage = State(initialValue: artworkImage)
        }
    }

    var body: some View {
        ZStack {
            ForEach(artworkLayers) { layer in
                artworkContent(layer.image)
                    .opacity(layer.opacity)
            }
            if artworkLayers.isEmpty {
                Color(red: 0.18, green: 0.18, blue: 0.18)
            }
        }
        .task(id: artworkTaskID) {
            await loadCurrentArtwork()
        }
    }

    private var artworkLayers: [ArtworkLayer] {
        var layers: [ArtworkLayer] = []
        if hasOutgoingSource, let outgoingImage {
            layers.append(ArtworkLayer(image: outgoingImage, opacity: 1))
        }
        if let displayedImage {
            layers.append(
                ArtworkLayer(
                    image: displayedImage,
                    opacity: hasOutgoingSource ? incomingOpacity : 1
                )
            )
        }
        return layers
    }

    private struct ArtworkLayer: Identifiable {
        let image: UIImage
        let opacity: Double

        var id: ObjectIdentifier { ObjectIdentifier(image) }
    }

    /// Cache identity for the current artwork. Callers pass a
    /// stable key; an unkeyed image falls back to its instance
    /// identity so a swap still re-bakes.
    private var resolvedArtworkKey: String? {
        if let artworkKey { return artworkKey }
        guard let artworkImage else { return nil }
        return "unkeyed-\(ObjectIdentifier(artworkImage))"
    }

    private var artworkTaskID: AppleMusicBackdropArtworkKey {
        AppleMusicBackdropArtworkKey(
            artworkKey: resolvedArtworkKey,
            blurRadius: blurRadius,
            isLowPower: isLowPower
        )
    }

    @MainActor
    private func loadCurrentArtwork() async {
        let newKey = resolvedArtworkKey
        if newKey == displayedKey,
           blurRadius == displayedBlurRadius,
           isLowPower == displayedIsLowPower,
           displayedImage != nil {
            if hasOutgoingSource, incomingOpacity < 1 {
                startCrossfade(for: newKey)
            }
            return
        }

        let isSameArtwork = newKey == displayedKey
        transitionGeneration &+= 1
        let generation = transitionGeneration

        guard let newKey, let sourceImage = artworkImage else {
            outgoingImage = nil
            hasOutgoingSource = false
            displayedKey = nil
            displayedImage = nil
            incomingOpacity = 1
            return
        }

        if let cached = ArtworkBackdropRenderer.cachedImage(
            forKey: newKey,
            blurRadius: blurRadius,
            isLowPower: isLowPower
        ) {
            applyLoadedImage(
                cached,
                key: newKey,
                crossfade: !isSameArtwork && displayedImage != nil
            )
            return
        }

        let previousImage = displayedImage
        if !isSameArtwork {
            outgoingImage = previousImage
            hasOutgoingSource = previousImage != nil
            displayedImage = nil
            incomingOpacity = previousImage != nil ? 0 : 1
        }
        displayedKey = newKey
        displayedBlurRadius = blurRadius
        displayedIsLowPower = isLowPower

        let baked = await ArtworkBackdropRenderer.shared.bakedImage(
            from: sourceImage,
            cacheKey: newKey,
            blurRadius: blurRadius,
            isLowPower: isLowPower
        )
        let loaded = baked ?? sourceImage
        guard !Task.isCancelled,
              generation == transitionGeneration,
              displayedKey == newKey else {
            return
        }

        if isSameArtwork {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                displayedImage = loaded
                outgoingImage = nil
                hasOutgoingSource = false
                incomingOpacity = 1
            }
        } else {
            displayedImage = loaded
            startCrossfade(for: newKey)
        }
    }

    private func applyLoadedImage(
        _ image: UIImage,
        key: String,
        crossfade: Bool
    ) {
        if crossfade {
            outgoingImage = displayedImage
            hasOutgoingSource = displayedImage != nil
            displayedKey = key
            displayedBlurRadius = blurRadius
            displayedIsLowPower = isLowPower
            displayedImage = image
            incomingOpacity = 0
            startCrossfade(for: key)
        } else {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                outgoingImage = nil
                hasOutgoingSource = false
                displayedKey = key
                displayedBlurRadius = blurRadius
                displayedIsLowPower = isLowPower
                displayedImage = image
                incomingOpacity = 1
            }
        }
    }

    private func startCrossfade(for readyKey: String?) {
        guard hasOutgoingSource,
              readyKey == displayedKey,
              incomingOpacity < 1 else {
            return
        }

        let generation = transitionGeneration
        withAnimation(
            accessibilityReduceMotion
                ? nil
                : .timingCurve(0, 0, 0.3, 1, duration: 0.65)
        ) {
            incomingOpacity = 1
        }

        Task { @MainActor in
            if !accessibilityReduceMotion {
                do {
                    try await Task.sleep(for: .seconds(0.65))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled,
                  generation == transitionGeneration,
                  readyKey == displayedKey else {
                return
            }

            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                outgoingImage = nil
                hasOutgoingSource = false
            }
        }
    }
}
#endif
