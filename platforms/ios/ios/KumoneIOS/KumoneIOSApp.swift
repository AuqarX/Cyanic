import SwiftUI
import KumoneIOSFeature
import BackgroundTasks
import UIKit

@main
struct MoumusicIOSApp: App {
    @UIApplicationDelegateAdaptor(MoumusicAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            IOSMainWindow()
                .scrollIndicators(.hidden)
                .onOpenURL { url in
                    // 桌面小组件本体点按深链（fix187）：直达播放页。
                    guard url.scheme == "cyanic", url.host == "nowplaying" else { return }
                    HomeWidgetPlaybackBridge.openNowPlayingPage()
                }
        }
    }
}

/// Requests an iOS-managed refresh window. iOS decides the actual execution
/// time; the coordinator still enforces the 12-hour limit and performs the
/// same check when the app returns to the foreground.
final class MoumusicAppDelegate: NSObject, UIApplicationDelegate {
    static let providerRefreshIdentifier = "xiaxia.Auqarx.cyanic.provider-refresh"

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // 冷启动 t0 锚点前移至 App 入口首行：场景搭建与
        // 单例 init 段入账（didFinishLaunching 系统保证
        // 主线程调用，assumeIsolated 安全）。
        MainActor.assumeIsolated { StartupTiming.anchorProcessStart() }
        UIScrollView.appearance().showsVerticalScrollIndicator = false
        UIScrollView.appearance().showsHorizontalScrollIndicator = false
        CrashCatcher.install()
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.providerRefreshIdentifier,
            using: nil
        ) { task in
            guard let task = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            self.handleProviderRefresh(task)
        }
        scheduleProviderRefresh()
        return true
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        scheduleProviderRefresh()
    }

    private func handleProviderRefresh(_ task: BGAppRefreshTask) {
        scheduleProviderRefresh()
        let work = Task { @MainActor in
            // fix223 B5: respect the coordinator's
            // 12-hour gate — the BG wake itself is
            // not a reason to refresh; the previous
            // force:true refreshed on every wake.
            await MusicSessionRefreshCoordinator.shared.refreshIfNeeded(force: false)
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = { work.cancel() }
    }

    private func scheduleProviderRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Self.providerRefreshIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 12 * 60 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}
