import AVKit
import SwiftUI

/// System AirPlay / output-route picker (`AVRoutePickerView`), styled to sit
/// among the transport controls. Because playback is audio-only (AVPlayer with
/// no video track), selecting a route sends audio to the device — it does not
/// mirror the screen.
struct RoutePickerButton: View {
    var diameter: CGFloat = 40
    var glyphSize: CGFloat = 15
    var request = 0
    /// White-on-glass (now-playing) vs. accent-aware (player bar).
    var tint: Color = .white.opacity(0.8)
    var background: Color = .clear
    /// 点按回调（播放页重置控件收起计时；系统选路
    /// 弹窗锚点在本按钮上，收起移除会带走弹窗）。
    var onInteraction: (() -> Void)? = nil

    var body: some View {
        RoutePickerRepresentable(
            tint: PlatformColor(tint), glyphSize: glyphSize, request: request,
            onInteraction: onInteraction
        )
            .frame(width: diameter, height: diameter)
            .background(background, in: Circle())
            .help("AirPlay")
    }
}

#if os(iOS)
private struct RoutePickerRepresentable: UIViewRepresentable {
    let tint: UIColor
    let glyphSize: CGFloat
    let request: Int
    var onInteraction: (() -> Void)? = nil

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var request: Int
        var onInteraction: (() -> Void)?
        init(request: Int) { self.request = request }

        @objc func handleTap() {
            onInteraction?()
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(request: request) }

    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.backgroundColor = .clear
        view.clipsToBounds = false
        view.tintColor = tint
        view.activeTintColor = UIColor(Theme.accent)
        view.prioritizesVideoDevices = false // audio routing, not screen mirroring
        let scale = max(glyphSize / 18.0, 0.5)
        view.transform = CGAffineTransform(scaleX: scale, y: scale)
        // 只观察不取消的点按识别器：重置收起计时，
        // 不干扰内部按钮的 touchUpInside 选路。
        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap)
        )
        tap.cancelsTouchesInView = false
        tap.delaysTouchesEnded = false
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {
        view.tintColor = tint
        let scale = max(glyphSize / 18.0, 0.5)
        view.transform = CGAffineTransform(scaleX: scale, y: scale)
        context.coordinator.onInteraction = onInteraction
        guard request != context.coordinator.request else { return }
        context.coordinator.request = request
        DispatchQueue.main.async {
            view.subviews.compactMap { $0 as? UIButton }.first?
                .sendActions(for: .touchUpInside)
        }
    }
}
#elseif os(macOS)
private struct RoutePickerRepresentable: NSViewRepresentable {
    let tint: NSColor
    let glyphSize: CGFloat
    let request: Int
    var onInteraction: (() -> Void)? = nil

    func makeNSView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.isRoutePickerButtonBordered = false
        view.setRoutePickerButtonColor(tint, for: .normal)
        view.setRoutePickerButtonColor(NSColor(Theme.accent), for: .active)
        return view
    }

    func updateNSView(_ view: AVRoutePickerView, context: Context) {
        view.setRoutePickerButtonColor(tint, for: .normal)
    }
}
#endif
