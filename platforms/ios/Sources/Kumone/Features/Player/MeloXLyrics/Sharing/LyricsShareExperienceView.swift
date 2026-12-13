// MeloX lyrics port: iOS-only (UIKit/AVKit). Wrapped for the macOS slice of KumoneCore.
#if os(iOS)

import SwiftUI
import UIKit

struct LyricsShareExperienceView: View {
    @State private var store: LyricShareSelectionStore

    init(presentation: LyricSharePresentation) {
        _store = State(
            initialValue: LyricShareSelectionStore(
                presentation: presentation
            )
        )
    }

    var body: some View {
        LyricsSelectionView(store: store)
        .task(id: store.presentation.song.meloXArtworkURL) {
            await loadArtwork()
        }
    }

    // Echo seam: MeloX loads the thumbnail through Nuke's ImagePipeline.
    // Echo has no Nuke dependency; load with URLSession and downscale to
    // the same 104pt thumbnail instead.
    private func loadArtwork() async {
        guard store.artwork == nil,
              let url = store.presentation.song.meloXArtworkURL else {
            return
        }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            try Task.checkCancellation()
            guard let response = response as? HTTPURLResponse,
                  (200..<300).contains(response.statusCode),
                  let image = UIImage(data: data) else {
                return
            }
            store.artwork = Self.thumbnail(of: image)
        } catch {
            return
        }
    }

    private static func thumbnail(of image: UIImage) -> UIImage {
        let targetSize = CGSize(width: 104, height: 104)
        let scale = max(
            targetSize.width / max(image.size.width, 1),
            targetSize.height / max(image.size.height, 1)
        )
        let drawSize = CGSize(
            width: image.size.width * scale,
            height: image.size.height * scale
        )
        let origin = CGPoint(
            x: (targetSize.width - drawSize.width) / 2,
            y: (targetSize.height - drawSize.height) / 2
        )
        return UIGraphicsImageRenderer(size: targetSize).image { _ in
            image.draw(in: CGRect(origin: origin, size: drawSize))
        }
    }
}

#endif
