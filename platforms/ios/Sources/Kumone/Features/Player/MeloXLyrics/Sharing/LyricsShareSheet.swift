// MeloX lyrics port: iOS-only (UIKit/AVKit). Wrapped for the macOS slice of KumoneCore.
#if os(iOS)

import SwiftUI
import UIKit

struct LyricsShareSheet: View {
    let payload: LyricSharePayload
    let artwork: UIImage?
    let onComplete: (Bool) -> Void

    var body: some View {
        LyricShareSystemSheet(
            activityItems: activityItems,
            onComplete: onComplete
        )
    }

    private var activityItems: [Any] {
        [
            LyricShareURLActivityItemSource(
                payload: payload,
                artwork: artwork
            ),
            LyricShareTextActivityItemSource(payload: payload),
        ]
    }
}

// Echo seam: MeloX's SystemShareSheet (Features/Sharing, not ported)
// inlined under a lyrics-local name. Standard UIActivityViewController.
private struct LyricShareSystemSheet: UIViewControllerRepresentable {
    let activityItems: [Any]
    var onComplete: ((Bool) -> Void)?

    init(
        activityItems: [Any],
        onComplete: ((Bool) -> Void)? = nil
    ) {
        self.activityItems = activityItems
        self.onComplete = onComplete
    }

    func makeUIViewController(
        context: Context
    ) -> UIActivityViewController {
        let viewController = UIActivityViewController(
            activityItems: activityItems,
            applicationActivities: nil
        )
        viewController.completionWithItemsHandler = {
            _, completed, _, _ in
            onComplete?(completed)
        }
        return viewController
    }

    func updateUIViewController(
        _ uiViewController: UIActivityViewController,
        context: Context
    ) {}
}

#endif
