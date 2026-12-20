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
    static let stateRelativePath = "NowPlayingWidget/state.json"
    static let probeRelativePath = "NowPlayingWidget/probe.txt"
    static let literalGroupID = "group.xiaxia.Auqarx.cyanic"

    // MARK: - App Group 候选与解析（fix189 多候选探测）

    /// 候选 group id（去重保序）：ALTAppGroups（自身与宿主 App 两处、
    /// 数组/字符串两形态）→ bundle id 团队后缀推导 → 字面 id。
    /// 重签工具形态各异（AltStore 写 ALTAppGroups、证书直签可能只
    /// 改写 entitlement 不写键），单候选解析会在改写形态下全灭；
    /// 主 App 发布侧以同一算法生成候选并冗余写入，读取侧逐候选
    /// 试读，两边不依赖解析结果恰好一致。
    static let candidateGroupIDs: [String] = {
        var result: [String] = []
        func append(_ id: String) {
            if id.hasPrefix("group."), !result.contains(id) {
                result.append(id)
            }
        }
        for id in NowPlayingWidgetStore.altAppGroups(in: Bundle.main.infoDictionary) {
            append(id)
        }
        #if WIDGET_EXTENSION
        for id in NowPlayingWidgetStore.altAppGroups(
            in: NowPlayingWidgetStore.hostAppInfoDictionary()) {
            append(id)
        }
        #endif
        if let suffix = NowPlayingWidgetStore.bundleTeamSuffix() {
            append(NowPlayingWidgetStore.literalGroupID + "." + suffix)
        }
        append(NowPlayingWidgetStore.literalGroupID)
        return result
    }()

    /// 首选 group：第一个容器可用的候选；全不可用时取首候选
    /// （诊断日志会报出每候选的容器可用性）。
    static let groupID: String = {
        for id in NowPlayingWidgetStore.candidateGroupIDs
        where FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: id) != nil {
            return id
        }
        return NowPlayingWidgetStore.candidateGroupIDs.first
            ?? NowPlayingWidgetStore.literalGroupID
    }()

    static var groupIDSource: String {
        if candidateGroupIDs.contains(where: { $0 != literalGroupID }) {
            return "候选探测"
        }
        return "字面"
    }

    static func containerURL(for id: String) -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
    }

    static var containerURL: URL? {
        containerURL(for: groupID)
    }

    static var sharedDefaults: UserDefaults? {
        UserDefaults(suiteName: groupID)
    }

    /// ALTAppGroups 容错解析：数组、字符串、异构数组三形态都收。
    private static func altAppGroups(in info: [String: Any]?) -> [String] {
        guard let raw = info?["ALTAppGroups"] else { return [] }
        if let list = raw as? [String] {
            return list
        }
        if let single = raw as? String {
            return [single]
        }
        if let mixed = raw as? [Any] {
            return mixed.compactMap { $0 as? String }
        }
        return []
    }

    #if WIDGET_EXTENSION
    /// 宿主 App 的 Info.plist：appex 位于 App.app/PlugIns 下，
    /// 宿主 plist 在上两级。个别重签工具只给宿主写 ALTAppGroups。
    private static func hostAppInfoDictionary() -> [String: Any]? {
        let hostPlist = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Info.plist")
        return NSDictionary(contentsOf: hostPlist) as? [String: Any]
    }
    #endif

    /// bundle id 团队后缀：重签常把 bundle id 改写为
    /// `<原id>.<TEAMID>`、group 同步改写为 `<原group>.<TEAMID>`；
    /// 从自身 bundle id 剥已知前缀，余下单段字母数字即候选后缀。
    private static func bundleTeamSuffix() -> String? {
        guard let bundleID = Bundle.main.bundleIdentifier else { return nil }
        let knownPrefixes = ["xiaxia.Auqarx.cyanic.widget", "xiaxia.Auqarx.cyanic"]
        for prefix in knownPrefixes where bundleID.hasPrefix(prefix + ".") {
            let suffix = String(bundleID.dropFirst(prefix.count + 1))
            let allowed = CharacterSet.alphanumerics
            if suffix.count >= 6,
               suffix.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
                return suffix
            }
        }
        return nil
    }

    // MARK: - 读取（逐候选试读：容器文件优先，defaults 兜底）

    static func loadState() -> NowPlayingWidgetState? {
        // 收集全部候选两通道的状态、按 updatedEpoch 取最新，
        // 防某通道部分写失败后陈旧文件长期遮蔽 defaults 新值。
        var newest: NowPlayingWidgetState?
        func consider(_ state: NowPlayingWidgetState?) {
            guard let state else { return }
            if let current = newest, current.updatedEpoch >= state.updatedEpoch {
                return
            }
            newest = state
        }
        for id in candidateGroupIDs {
            if let container = containerURL(for: id),
               let data = try? Data(contentsOf: container
                    .appendingPathComponent(stateRelativePath)) {
                consider(try? JSONDecoder()
                    .decode(NowPlayingWidgetState.self, from: data))
            }
            if let data = UserDefaults(suiteName: id)?.data(forKey: defaultsKey) {
                consider(try? JSONDecoder()
                    .decode(NowPlayingWidgetState.self, from: data))
            }
        }
        return newest
    }

    static func loadArtworkData() -> Data? {
        for id in candidateGroupIDs {
            guard let container = containerURL(for: id) else { continue }
            let url = container.appendingPathComponent(artworkRelativePath)
            if let data = try? Data(contentsOf: url) {
                return data
            }
        }
        return nil
    }

    /// 读取侧探针：把解析结果与读到的曲目写进首个可写容器，
    /// 主 App 下次发布时读回并写入诊断日志（扩展进程无日志通道）。
    /// 内容未变不重复写。
    static func writeProbe(state: NowPlayingWidgetState?) {
        let probe = "group=\(groupID) candidates=\(candidateGroupIDs.joined(separator: ",")) title=\(state?.title ?? "nil")"
        // 写全部可写候选：扩展与 App 候选集不一致时探针仍可见。
        for id in candidateGroupIDs {
            guard let container = containerURL(for: id) else { continue }
            let url = container.appendingPathComponent(probeRelativePath)
            if let existing = try? String(contentsOf: url, encoding: .utf8),
               existing == probe {
                continue
            }
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try? probe.write(to: url, atomically: true, encoding: .utf8)
        }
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
