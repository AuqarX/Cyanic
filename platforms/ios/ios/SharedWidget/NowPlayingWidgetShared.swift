import Foundation
import AppIntents
#if !WIDGET_EXTENSION
import KumoneIOSFeature
#endif

/// 桌面播放器小组件共享层（fix187）：主 App 与小组件扩展双目标编译。
/// 状态模型与 App Group 解析在此定义；写入方是主 App 侧
/// `HomeWidgetStatePublisher`（KumoneIOSFeature 内，以同名键写 JSON，
/// 两侧键名须保持一致），读取方是小组件扩展。

/// 小组件播放状态快照（单键 JSON 整写，避免多键撕裂）。
struct NowPlayingWidgetState: Codable, Sendable {
    var trackKey: String
    var title: String
    var artist: String
    var album: String
    var isPlaying: Bool
    /// 曲目总时长（秒），0 表示未知。
    var duration: Double
    /// 进度锚点：anchorEpoch 时刻的已播秒数。小组件以
    /// timerInterval 从锚点自外推，不逐秒刷新。
    var anchorElapsed: Double
    var anchorEpoch: Double
    /// 封面指纹（曲目 key + 内容哈希），扩展据此判封面新旧。
    var artworkFingerprint: String
    var nextTitle: String?
    var nextArtist: String?
    var updatedEpoch: Double

    var anchorDate: Date { Date(timeIntervalSince1970: anchorEpoch) }

    /// 虚拟起播时刻：进度自走区间下界。
    var virtualStartDate: Date { anchorDate.addingTimeInterval(-anchorElapsed) }

    var progressFraction: Double {
        guard duration > 0 else { return 0 }
        return min(max(anchorElapsed / duration, 0), 1)
    }

    /// 播放中的自走进度区间；暂停或时长未知时为 nil（静态显示）。
    var progressRange: ClosedRange<Date>? {
        guard isPlaying, duration > 0 else { return nil }
        let start = virtualStartDate
        let end = start.addingTimeInterval(duration)
        guard end > start else { return nil }
        return start...end
    }
}

enum NowPlayingWidgetStore {
    static let kind = "CyanicNowPlayingWidget"
    static let defaultsKey = "widget.nowPlaying.v1"
    static let artworkRelativePath = "NowPlayingWidget/artwork.jpg"
    static let literalGroupID = "group.xiaxia.Auqarx.cyanic"

    /// App Group 运行时解析：AltStore/SideStore 重签会把 group 改写为
    /// `group.<原id>.<TEAMID>` 并记录在 Info.plist 的 ALTAppGroups；
    /// 直签时无此键，回退字面 id。主 App 与扩展共用同一逻辑。
    static var groupID: String {
        if let groups = Bundle.main.infoDictionary?["ALTAppGroups"] as? [String],
           let rewritten = groups.first(where: { $0.hasPrefix("group.") }) {
            return rewritten
        }
        return literalGroupID
    }

    static var groupIDSource: String {
        if let groups = Bundle.main.infoDictionary?["ALTAppGroups"] as? [String],
           groups.contains(where: { $0.hasPrefix("group.") }) {
            return "ALTAppGroups"
        }
        return "字面"
    }

    static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
    }

    static var sharedDefaults: UserDefaults? {
        UserDefaults(suiteName: groupID)
    }

    static func loadState() -> NowPlayingWidgetState? {
        guard let data = sharedDefaults?.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(NowPlayingWidgetState.self, from: data)
    }

    static func loadArtworkData() -> Data? {
        guard let container = containerURL else { return nil }
        let url = container.appendingPathComponent(artworkRelativePath)
        return try? Data(contentsOf: url)
    }
}

// MARK: - 播放控制 intents（AudioPlaybackIntent）

/// 系统在 App 进程执行 perform（App 未运行时后台拉起、不打开界面）；
/// 扩展侧的 perform 永不执行，以编译条件置空。
struct TogglePlayPauseWidgetIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "播放/暂停"
    static let isDiscoverable: Bool = false

    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await HomeWidgetPlaybackBridge.togglePlayPause()
        #endif
        return .result()
    }
}

struct NextTrackWidgetIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "下一首"
    static let isDiscoverable: Bool = false

    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await HomeWidgetPlaybackBridge.next()
        #endif
        return .result()
    }
}

struct PreviousTrackWidgetIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "上一首"
    static let isDiscoverable: Bool = false

    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await HomeWidgetPlaybackBridge.previous()
        #endif
        return .result()
    }
}
