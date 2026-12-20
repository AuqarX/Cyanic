#if os(iOS)
import Foundation
import WidgetKit

/// 桌面播放器小组件状态发布器（fix187）。
///
/// 挂在 PlayerService 现有系统面同步点（播放态翻转、系统面推送、
/// seek 重锚、曲目封面管线、冷启动恢复落定），签名变化才写共享区
/// 并刷新 timeline，不新开高频路径、不动播放链。共享 JSON 键名与
/// `NowPlayingWidgetShared.swift` 的 `NowPlayingWidgetState` 一一对应，
/// 两侧须同步修改。
@MainActor
final class HomeWidgetStatePublisher {
    static let shared = HomeWidgetStatePublisher()

    private var lastSignature: String?
    private var lastTrackKey: String?
    private var lastIsPlaying = false
    private var lastArtworkFingerprint: String?
    private var anchorElapsed: TimeInterval = 0
    private var anchorDate = Date.distantPast
    private var didLogGroupResolution = false

    private init() {}

    /// 发布当前播放状态。`track` 为 nil 时保留上一份快照
    /// （小组件空态显示上次那首、点按续播）。
    func publish(track: Track?, isPlaying: Bool, duration: TimeInterval,
                 elapsed: TimeInterval, artworkData: Data?,
                 next: Track?, reanchor: Bool) {
        guard let track else { return }
        let now = Date()
        let effectiveDuration = duration > 0 ? duration : track.duration
        let clampedElapsed = min(max(elapsed, 0),
                                 effectiveDuration > 0 ? effectiveDuration : elapsed)

        if reanchor || track.playbackKey != lastTrackKey || isPlaying != lastIsPlaying {
            anchorElapsed = clampedElapsed
            anchorDate = now
        }
        lastTrackKey = track.playbackKey
        lastIsPlaying = isPlaying

        let fingerprint = Self.artworkFingerprint(trackKey: track.playbackKey,
                                                  data: artworkData)
        let signature = [
            track.playbackKey,
            isPlaying ? "1" : "0",
            fingerprint,
            next?.playbackKey ?? "",
            String(format: "%.1f", anchorElapsed),
            String(Int(anchorDate.timeIntervalSince1970)),
            String(format: "%.1f", effectiveDuration)
        ].joined(separator: "|")
        guard signature != lastSignature else { return }
        lastSignature = signature

        writeArtworkIfNeeded(fingerprint: fingerprint, data: artworkData)

        var payload: [String: Any] = [
            "trackKey": track.playbackKey,
            "title": track.name,
            "artist": track.artistNames,
            "album": track.album.name,
            "isPlaying": isPlaying,
            "duration": effectiveDuration,
            "anchorElapsed": anchorElapsed,
            "anchorEpoch": anchorDate.timeIntervalSince1970,
            "artworkFingerprint": fingerprint,
            "updatedEpoch": now.timeIntervalSince1970
        ]
        if let next {
            payload["nextTitle"] = next.name
            payload["nextArtist"] = next.artistNames
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        logGroupResolutionOnce()
        Self.sharedDefaults?.set(data, forKey: Self.defaultsKey)
        WidgetCenter.shared.reloadTimelines(ofKind: Self.widgetKind)
    }

    // MARK: - 共享区（与 NowPlayingWidgetStore 同口径）

    private static let widgetKind = "CyanicNowPlayingWidget"
    private static let defaultsKey = "widget.nowPlaying.v1"
    private static let artworkRelativePath = "NowPlayingWidget/artwork.jpg"
    private static let literalGroupID = "group.xiaxia.Auqarx.cyanic"

    private static var groupID: String {
        if let groups = Bundle.main.infoDictionary?["ALTAppGroups"] as? [String],
           let rewritten = groups.first(where: { $0.hasPrefix("group.") }) {
            return rewritten
        }
        return literalGroupID
    }

    private static var groupIDSource: String {
        if let groups = Bundle.main.infoDictionary?["ALTAppGroups"] as? [String],
           groups.contains(where: { $0.hasPrefix("group.") }) {
            return "ALTAppGroups"
        }
        return "字面"
    }

    private static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
    }

    private static var sharedDefaults: UserDefaults? {
        UserDefaults(suiteName: groupID)
    }

    private func logGroupResolutionOnce() {
        guard !didLogGroupResolution else { return }
        didLogGroupResolution = true
        let containerState = Self.containerURL == nil ? "容器 nil（小组件将显示占位态）" : "容器可用"
        DiagnosticLogStore.shared.append(
            level: Self.containerURL == nil ? .warning : .info,
            category: "桌面小组件",
            message: "App Group 解析：\(Self.groupID)（来源 \(Self.groupIDSource)），\(containerState)",
            runCategory: .playback)
    }

    private func writeArtworkIfNeeded(fingerprint: String, data: Data?) {
        guard fingerprint != lastArtworkFingerprint else { return }
        lastArtworkFingerprint = fingerprint
        guard let container = Self.containerURL else { return }
        let url = container.appendingPathComponent(Self.artworkRelativePath)
        if let data {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        } else {
            // 新曲封面未到：删旧封面，小组件先显示占位，不串上一首的图。
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func artworkFingerprint(trackKey: String, data: Data?) -> String {
        guard let data else { return "none-\(trackKey)" }
        // FNV-1a 64 位：跨启动稳定，仅作变化令牌。
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return "\(trackKey)-\(data.count)-\(String(hash, radix: 16))"
    }
}

// MARK: - 小组件命令桥（供 App 目标的 AudioPlaybackIntent 与深链调用）

public enum HomeWidgetPlaybackBridge {
    public static func togglePlayPause() async {
        await PlayerService.shared.widgetTogglePlayPause()
    }

    public static func next() async {
        await PlayerService.shared.widgetNext()
    }

    public static func previous() async {
        await PlayerService.shared.widgetPrevious()
    }

    /// 小组件本体点按深链：打开播放页；冷启动未加载的会话
    /// （上次那首、引擎无曲）顺带续播，暂停中的会话只开页不自动放。
    public static func openNowPlayingPage() {
        Task { @MainActor in
            await PlayerService.shared.openNowPlayingFromWidget()
        }
    }
}

extension PlayerService {
    /// 小组件播放/暂停：冷启动续播路径（引擎未加载）先等完整
    /// 队列恢复落定再起播，避免抢跑使队列永不合并、播完即停；
    /// 暖路径（引擎已加载）零延迟直达 toggle。
    func widgetTogglePlayPause() async {
        activateRuntimeIfNeeded()
        if !hasLoadedBackendItem {
            await waitForLaunchRestoreSettled()
        }
        togglePlayPause()
    }

    /// 小组件下一首：冷启动时完整队列恢复是异步解码，先有界
    /// 等待恢复落定再推进，避免在未合并队列上切歌。
    func widgetNext() async {
        await waitForLaunchRestoreSettled()
        next()
    }

    func widgetPrevious() async {
        await waitForLaunchRestoreSettled()
        previous()
    }

    func openNowPlayingFromWidget() async {
        activateRuntimeIfNeeded()
        guard currentTrack != nil else { return }
        // 播放页先开（点封面即达），冷启动续播等队列恢复
        // 落定后再起播，避免抢跑使完整队列永不合并。
        showNowPlaying = true
        if !isPlaying, !hasLoadedBackendItem {
            await waitForLaunchRestoreSettled()
            if !isPlaying, !hasLoadedBackendItem {
                _ = resumeLastPlayback()
            }
        }
    }

    private func waitForLaunchRestoreSettled() async {
        // 落定要求运行时激活与后台解码双真：等待前必须先同步
        // 激活（startRuntime 启动解码、activateRuntimeIfNeeded
        // 绕过首帧门控），否则后台拉起时等待必然超时。
        activateRuntimeIfNeeded()
        guard !launchRestoreSettled else { return }
        let deadline = Date().addingTimeInterval(3)
        while !launchRestoreSettled, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if !launchRestoreSettled {
            DiagnosticLogStore.shared.append(
                level: .warning,
                category: "桌面小组件",
                message: "冷启动切歌等待队列恢复超时（3s），按当前快照执行",
                runCategory: .playback)
        }
    }
}
#endif
