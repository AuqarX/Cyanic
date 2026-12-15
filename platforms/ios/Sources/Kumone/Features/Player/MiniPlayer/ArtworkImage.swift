import SwiftUI

#if os(iOS)

// ArtworkImage — port of MeloX's component
// (youshen2/MeloX, commit
// 0b5ee73a9d0adfc4e35620059c90db033efa0460,
// MeloX/Shared/Media/ArtworkImage.swift), licensed
// under GPL-3.0 (see MeloX LICENSE). Structure,
// placeholder, loading state, transition and load
// animation are MeloX's. The image pipeline differs:
// MeloX loads through Nuke's LazyImage with a
// thumbnail request sized to the view; Cyanic has no
// Nuke dependency, so loads go through Cyanic's
// ImageCache (memory + disk, in-flight coalescing)
// with the NetEase resize query applied at the view's
// pixel size. The pixel size floors at 128 so the
// bar's cached variant matches the 128px fallback
// NowPlayingView's synchronous artwork seed reads
// (#112); Nuke shares its cache across thumbnail
// sizes, Cyanic's cache keys by URL. The memory tier
// is consulted synchronously on appear, so a cached
// artwork shows on the first frame with no placeholder
// flash, as Nuke's memory cache does for LazyImage.
// MeloX's `.onDisappear(.lowerPriority)` has no
// ImageCache equivalent; the load task is cancelled
// on disappear by SwiftUI's `.task` instead.

struct ArtworkImage: View {
    let url: URL?
    var cornerRadius: CGFloat = 10
    var aspectRatio: CGFloat = 1

    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.displayScale) private var displayScale

    @State private var image: PlatformImage?
    @State private var hasError = false
    @State private var loadedURL: URL?

    var body: some View {
        GeometryReader { proxy in
            content(image: contentImage, hasError: hasError)
                .frame(
                    width: proxy.size.width,
                    height: proxy.size.height
                )
                .task(id: thumbnailURL(for: proxy.size)) {
                    await load(thumbnailURL(for: proxy.size))
                }
        }
        .aspectRatio(aspectRatio, contentMode: .fit)
        .clipShape(.rect(cornerRadius: cornerRadius))
        .accessibilityHidden(true)
    }

    private func thumbnailURL(for size: CGSize) -> URL? {
        guard let url else { return nil }
        let pixels = max(
            Int(ceil(max(size.width, size.height) * displayScale)),
            128
        )
        return url.absoluteString.resizedImageURL(pixels) ?? url
    }

    private func load(_ thumbnailURL: URL?) async {
        guard let thumbnailURL else {
            image = nil
            hasError = false
            loadedURL = nil
            return
        }
        guard thumbnailURL != loadedURL else { return }
        // Synchronous memory hit first — no placeholder frame.
        if let memoryHit = ImageCache.shared.cachedImage(for: thumbnailURL) {
            image = memoryHit
            hasError = false
            loadedURL = thumbnailURL
            return
        }
        let fetched = await ImageCache.shared.image(for: thumbnailURL)
        guard !Task.isCancelled else { return }
        withAnimation(imageLoadAnimation) {
            image = fetched
            hasError = fetched == nil
            loadedURL = thumbnailURL
        }
    }

    private var imageLoadAnimation: Animation? {
        accessibilityReduceMotion ? nil : .easeOut(duration: 0.18)
    }

    @ViewBuilder
    private func content(image: Image?, hasError: Bool) -> some View {
        if let image {
            image
                .resizable()
                .scaledToFill()
                .transition(.opacity)
        } else if url == nil || hasError {
            placeholder
        } else {
            ZStack {
                Color.secondary.opacity(0.12)
                ProgressView()
            }
        }
    }

    private var contentImage: Image? {
        image.map { Image(platformImage: $0) }
    }

    private var placeholder: some View {
        ZStack {
            Color.secondary.opacity(0.12)
            Image(systemName: "music.note")
                .font(.title2)
                .foregroundStyle(.secondary)
        }
    }
}

#endif
