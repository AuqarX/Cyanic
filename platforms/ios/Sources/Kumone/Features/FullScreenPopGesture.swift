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

private enum FullScreenPopGesture {
    private static var coordinatorKey: UInt8 = 0

    /// 系统 interactive pop 的转场处理选择器（私有接口）。
    private static let transitionSelector = Selector(("handleNavigationTransition:"))

    static func install(on navigationController: UINavigationController) {
        let recognizers = navigationController.view.gestureRecognizers ?? []
        if recognizers.contains(where: { $0 is FullScreenPopPanGestureRecognizer }) {
            // 已安装：SwiftUI 可能重新启用系统边缘手势，
            // 每次巡检都重申禁用，防双驱动转场（G12）。
            navigationController.interactivePopGestureRecognizer?.isEnabled = false
            return
        }

        // 取系统 interactive pop 的转场处理目标，让全屏 pan 驱动同一条
        // 系统转场。私有接口失效（targets 取不到、目标不响应
        // 选择器）时回退系统边缘手势：明确启用它且不安装
        // 全屏 pan，侧滑返回退化为系统左边缘手势而非失效（G12）。
        guard let systemPop = navigationController.interactivePopGestureRecognizer,
              let targets = systemPop.value(forKey: "targets") as? [NSObject],
              let target = targets.first?.value(forKey: "target") as? NSObject,
              target.responds(to: transitionSelector) else {
            navigationController.interactivePopGestureRecognizer?.isEnabled = true
            return
        }

        let coordinator = Coordinator(navigationController: navigationController)
        objc_setAssociatedObject(navigationController, &coordinatorKey, coordinator, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let pan = FullScreenPopPanGestureRecognizer(
            target: target,
            action: transitionSelector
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

        /// 系统底栏与 accessory 迷你播放器在导航控制器视图
        /// 之外（TabView 的 chrome 层），触摸根本落不到这个
        /// pan 上，不需要再按 dock frame 排除。
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldReceive touch: UITouch) -> Bool {
            true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let navigationController,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            // 根页面无处可退；转场进行中不重复接管。
            guard navigationController.viewControllers.count > 1,
                  navigationController.transitionCoordinator == nil else { return false }

            // 横向意图明确才接管：向右且横向占主导，竖滑留给滚动。
            // 快速拖动看速度；慢速拖动瞬时速度可能接近 0，
            // 退而看已累积位移的方向（G12：慢速侧滑不被
            // 滚动先接管）。两路都要求向右。
            let velocity = pan.velocity(in: navigationController.view)
            let translation = pan.translation(in: navigationController.view)
            let velocityDominant = velocity.x > 0 && abs(velocity.x) > abs(velocity.y)
            let translationDominant = translation.x > 4
                && abs(translation.x) > abs(translation.y)
            guard velocityDominant || translationDominant else { return false }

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
