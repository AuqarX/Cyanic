import Foundation

#if os(iOS)
@MainActor
public final class MusicSessionRefreshCoordinator {
    public static let shared = MusicSessionRefreshCoordinator()

    private let interval: TimeInterval = 12 * 60 * 60
    private let lastRefreshKey = "moumusic.provider-sessions.last-refresh"
    private var isRefreshing = false

    private init() {}

    /// Refreshes only when the last silent check is older than 12 hours.
    /// iOS may suspend arbitrary background network work, so this is invoked
    /// both when the scene becomes active and from any permitted background
    /// refresh entry point in the app shell.
    public func refreshIfNeeded(force: Bool = false) async {
        guard !isRefreshing else { return }
        let last = UserDefaults.standard.double(forKey: lastRefreshKey)
        guard force || last == 0 || Date().timeIntervalSince1970 - last >= interval else { return }

        isRefreshing = true
        defer { isRefreshing = false }
        // Stage 4: session renewal belongs to the plugins'
        // `auth@1.refreshSession`. The coordinator only makes
        // sure each plugin's maintenance loop is running again
        // (it ends when the plugin stops answering a next-check
        // delay) and triggers one immediate renewal check, then
        // refreshes the account facades.
        await PluginAccountBridge.shared.maintainSessionsIfNeeded()
        // The store's refresh is single-flight, so a launch
        // restore already in progress is shared, not duplicated.
        await QQMusicSessionStore.shared.refreshProfile()
        // NetEase profile refresh already runs on scene-active
        // (`refreshForOpen`); only the membership read is
        // topped up here so the two paths do not pull the
        // library twice.
        await AccountStore.shared.ensureVIPInfo()
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastRefreshKey)
    }
}
#endif
