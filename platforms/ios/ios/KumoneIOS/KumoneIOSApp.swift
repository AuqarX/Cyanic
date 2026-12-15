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
        }
    }
}

/// Requests an iOS-managed refresh window. iOS decides the actual execution
/// time; the coordinator still enforces the 12-hour limit and performs the
/// same check when the app returns to the foreground.
final class MoumusicAppDelegate: NSObject, UIApplicationDelegate {
    static let providerRefreshIdentifier = "com.motrolrea.echomusic.provider-refresh"
    static let sourceUpdateIdentifier = "com.motrolrea.echomusic.source-update"

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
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
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.sourceUpdateIdentifier,
            using: nil
        ) { task in
            guard let task = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            self.handleSourceUpdate(task)
        }
        scheduleProviderRefresh()
        scheduleSourceUpdate()
        return true
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        Task { @MainActor in
            await LXGitHubSubscriptionStore.shared.autoUpdateIfNeeded()
        }
    }

    func application(
        _ app: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        guard url.scheme?.lowercased() == "moumusic" else { return false }
        Task { @MainActor in
            EchoWidgetCommands.handle(url)
        }
        return true
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        scheduleProviderRefresh()
        scheduleSourceUpdate()
    }

    private func handleProviderRefresh(_ task: BGAppRefreshTask) {
        scheduleProviderRefresh()
        let work = Task { @MainActor in
            await MusicSessionRefreshCoordinator.shared.refreshIfNeeded(force: true)
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = { work.cancel() }
    }

    private func scheduleProviderRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Self.providerRefreshIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 12 * 60 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Daily GitHub source-subscription sync. The task only does
    /// work when the user enabled 定时自动更新音源; the same 24h
    /// gate runs on foreground via `autoUpdateIfNeeded`.
    private func handleSourceUpdate(_ task: BGAppRefreshTask) {
        scheduleSourceUpdate()
        let work = Task { @MainActor in
            if LXGitHubSubscriptionStore.shared.autoUpdateEnabled {
                _ = await LXGitHubSubscriptionStore.shared.syncNow()
            }
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = { work.cancel() }
    }

    private func scheduleSourceUpdate() {
        let request = BGAppRefreshTaskRequest(identifier: Self.sourceUpdateIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 24 * 60 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}
