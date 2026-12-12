import SwiftUI

#if os(iOS)
import UIKit

/// 全页面侧滑返回：把系统边缘 interactive pop 扩展成全屏跟手 pan。
///
/// 挂在每个 NavigationStack 的根页面上（`.background`）。手势只在栈内
/// 有可退页面、且横向意图明确时接管，驱动系统自己的 interactive pop
/// 转场：页面跟手右移、露出上一页并带视差，松手由系统按位移与速度
/// 判定完成或弹回。纵向滚动、横向货架、嵌套导航栈内不触发。
struct FullScreenPopGestureInstaller: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> InstallerViewController {
        InstallerViewController()
    }

    func updateUIViewController(_ viewController: InstallerViewController, context: Context) {
        viewController.installIfNeeded()
    }

    final class InstallerViewController: UIViewController {
        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            installIfNeeded()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            installIfNeeded()
        }

        func installIfNeeded() {
            guard let navigationController else { return }
            FullScreenPopGesture.install(on: navigationController)
        }
    }
}

private final class FullScreenPopPanGestureRecognizer: UIPanGestureRecognizer {}

/// 底栏 + 迷你播放器在窗口坐标系中的实际 frame，由 dock 布局实时
/// 上报（见 EchoBottomDock），dock 隐藏（设置页/锻炼模式）时
/// `isVisible` 为 false。全屏返回手势据此排除这块区域：落在
/// dock 上的触摸归迷你播放器滑切歌和底栏横滑，祖先 pan 不
/// 接管、不取消它们的手势。
final class BottomDockFrameStore {
    static let shared = BottomDockFrameStore()

    var frame: CGRect?
    var isVisible = false

    private init() {}

    /// 窗口坐标点是否落在 dock 区域内（外扩 8pt 边距，盖住
    /// dock 底部 padding 和三态之间的高度差）。
    func contains(_ windowPoint: CGPoint) -> Bool {
        guard isVisible, let frame else { return false }
        return frame.insetBy(dx: -8, dy: -8).contains(windowPoint)
    }
}

private enum FullScreenPopGesture {
    private static var coordinatorKey: UInt8 = 0

    static func install(on navigationController: UINavigationController) {
        let recognizers = navigationController.view.gestureRecognizers ?? []
        guard !recognizers.contains(where: { $0 is FullScreenPopPanGestureRecognizer }) else { return }

        // 取系统 interactive pop 的转场处理目标，让全屏 pan 驱动同一条
        // 系统转场。取不到就保持系统边缘手势原样，不做任何改动。
        guard let systemPop = navigationController.interactivePopGestureRecognizer,
              let targets = systemPop.value(forKey: "targets") as? [NSObject],
              let target = targets.first?.value(forKey: "target") else { return }

        let coordinator = Coordinator(navigationController: navigationController)
        objc_setAssociatedObject(navigationController, &coordinatorKey, coordinator, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let pan = FullScreenPopPanGestureRecognizer(
            target: target,
            action: Selector(("handleNavigationTransition:"))
        )
        pan.delegate = coordinator
        pan.maximumNumberOfTouches = 1
        navigationController.view.addGestureRecognizer(pan)
        // 全屏 pan 已覆盖左边缘，关掉系统边缘手势避免双驱动；再让它
        // 必须等全屏 pan 失败才生效，防 SwiftUI 重新启用时双驱动转场。
        systemPop.isEnabled = false
        systemPop.require(toFail: pan)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private weak var navigationController: UINavigationController?

        init(navigationController: UINavigationController) {
            self.navigationController = navigationController
        }

        /// dock 区域（迷你播放器 + 底栏）的触摸根本不进这个
        /// 手势：触摸一落下就排除，迷你播放器的滑切歌和底栏
        /// 横滑在自己的手势里完整走完，不会被祖先 pan 抢走
        /// 或取消。坐标取窗口系，与 dock 上报的全局 frame 对齐。
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldReceive touch: UITouch) -> Bool {
            // 播放器形变活跃时左边缘归形变侧滑收回，全屏返回不接管。
            guard !NowPlayingMorphStore.shared.isActive else { return false }
            return !BottomDockFrameStore.shared.contains(touch.location(in: nil))
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            // 播放器形变活跃（p>0）直接让位；播放器关闭后详情页
            // 全屏返回照常。
            guard !NowPlayingMorphStore.shared.isActive else { return false }
            guard let navigationController,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            // 根页面无处可退；转场进行中不重复接管。
            guard navigationController.viewControllers.count > 1,
                  navigationController.transitionCoordinator == nil else { return false }

            // 双保险：shouldReceive 已排除 dock 触摸，这里再按
            // 当前位置拦一次（手势候选期间 dock 刚显形等情况）。
            guard !BottomDockFrameStore.shared.contains(pan.location(in: nil)) else { return false }

            // 横向意图明确才接管：向右且横向速度占主导，竖滑留给滚动。
            let velocity = pan.velocity(in: navigationController.view)
            guard velocity.x > 0, abs(velocity.x) > abs(velocity.y) else { return false }

            let location = pan.location(in: navigationController.view)
            guard let hitView = navigationController.view.hitTest(location, with: nil) else { return false }

            // 触摸落在嵌套导航栈（如 sheet 内的独立栈）时不接管外层返回，
            // 内层栈由它自己的全屏手势负责。
            if let viewController = hitView.echoNearestViewController,
               viewController.navigationController !== navigationController {
                return false
            }

            // 横向滚动区（歌单/专辑货架）内不触发，横滑留给货架。
            var current: UIView? = hitView
            while let view = current, view !== navigationController.view {
                if let scrollView = view as? UIScrollView, scrollView.echoIsHorizontalScrollRegion {
                    return false
                }
                current = view.superview
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            false
        }
    }
}

private extension UIView {
    var echoNearestViewController: UIViewController? {
        var responder: UIResponder? = self
        while let current = responder {
            if let viewController = current as? UIViewController {
                return viewController
            }
            responder = current.next
        }
        return nil
    }
}

private extension UIScrollView {
    /// 内容只在横向超出可视区（货架类横滚区）。
    var echoIsHorizontalScrollRegion: Bool {
        contentSize.width > bounds.width + 1 && contentSize.height <= bounds.height + 1
    }
}
#else
/// 非 iOS 平台无此手势，空实现保证调用点不用写条件编译。
struct FullScreenPopGestureInstaller: View {
    var body: some View { EmptyView() }
}
#endif
