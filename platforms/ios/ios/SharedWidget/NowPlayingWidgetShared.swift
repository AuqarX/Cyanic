import Foundation
import AppIntents
import Security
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
    /// fix245：锚点推进速率，与本体 timelineEffectiveRate
    /// 同口径——真正出声时为倍速（0.5–2.0），缓冲/加载/
    /// seek 未落地/暂停时为 0。旧口径状态无速率字段，
    /// 小组件恒按 1x 外推：缓冲时本体冻结小组件假跑、
    /// 倍速时两边分叉（用户 2026-12-22 11:45 定版：
    /// 播放页多少进度小组件就多少）。
    var rate: Double
    /// 封面指纹（曲目 key + 内容哈希），扩展据此判封面新旧。
    var artworkFingerprint: String
    var nextTitle: String?
    var nextArtist: String?
    var updatedEpoch: Double
    /// 歌曲平台来源键（wy/tx/kg/kw，fix192）；本地/LX 无平台
    /// 归属时为 nil，小组件不显示平台图标。
    var platform: String?
    /// 当前曲目收藏态（fix192，大尺寸星星真按钮显示）。
    var isFavorite: Bool
    /// 当前音频输出路由（fix192，大尺寸输出胶囊）：
    /// airplay/bluetooth/headphones/speaker/other + 显示名。
    var routeKind: String
    var routeName: String
    /// 系统输出音量 0...1（fix192 超大尺寸显示型音量条；
    /// 主屏小组件无可拖滑杆，见报告能力缺口）。
    var volume: Double

    var anchorDate: Date { Date(timeIntervalSince1970: anchorEpoch) }

    /// 有效推进速率：播放态且 rate>0 才推进。
    var effectiveRate: Double { isPlaying ? max(rate, 0) : 0 }

    /// 虚拟起播时刻：进度自走区间下界（按速率折算，
    /// rate=0 时无自走区间、返回锚点时刻）。
    var virtualStartDate: Date {
        guard effectiveRate > 0 else { return anchorDate }
        return anchorDate.addingTimeInterval(-anchorElapsed / effectiveRate)
    }

    /// 投影曲终时刻（按速率折算）；不推进时为 nil。
    var projectedEndDate: Date? {
        guard effectiveRate > 0, duration > 0 else { return nil }
        return anchorDate.addingTimeInterval(
            max(duration - anchorElapsed, 0) / effectiveRate)
    }

    var progressFraction: Double {
        guard duration > 0 else { return 0 }
        return min(max(anchorElapsed / duration, 0), 1)
    }

    /// 播放中的自走进度区间；暂停/缓冲冻结（rate=0）或
    /// 时长未知时为 nil（静态显示，与本体同冻结）。
    var progressRange: ClosedRange<Date>? {
        guard effectiveRate > 0, duration > 0,
              let end = projectedEndDate else { return nil }
        let start = virtualStartDate
        guard end > start else { return nil }
        return start...end
    }

    /// 某时刻的进度分数（fix192 弧形进度按 timeline entry
    /// 日期取数）：播放中按虚拟起播时刻外推，暂停取锚点。
    func fraction(at date: Date) -> Double {
        guard duration > 0 else { return 0 }
        let elapsed = anchorElapsed
            + date.timeIntervalSince(anchorDate) * effectiveRate
        return min(max(elapsed / duration, 0), 1)
    }

    /// 某时刻的已播秒数（fix192 大尺寸时间标签按 entry 日期）。
    func elapsedSeconds(at date: Date) -> Double {
        guard duration > 0 else { return anchorElapsed }
        let value = anchorElapsed
            + date.timeIntervalSince(anchorDate) * effectiveRate
        return min(max(value, 0), duration)
    }

    // MARK: - 状态新鲜度（fix221）

    /// App 播放中心跳刷新周期（秒）：发布器每 10 秒重写
    /// 状态刷新 updatedEpoch（不触发 timeline 重载）。
    /// 与 HomeWidgetStatePublisher.heartbeatInterval 同口径，
    /// 两侧须同步修改。fix234：30→15，配合新鲜度窗收紧，
    /// 划掉后台后冻结时限由约 75 秒降到约 40 秒。
    static let heartbeatInterval: TimeInterval = 10
    /// 新鲜度窗（秒）：播放中状态的 updatedEpoch 距今达到
    /// 此值即判过期（约 4 个心跳周期，容两次漏拍）。
    /// fix234：75→40。旧窗下划掉后台后进度最长假跑
    /// 75 秒、叠加截止重读竞态可达约 105 秒（用户
    /// 2026-12-22 09:30 实测仍在跑）。
    static let freshnessWindow: TimeInterval = 40
    /// 曲终宽限（秒）：投影曲终后 app 应已发布下一首或
    /// 暂停态，宽限内不判过期。
    static let endGrace: TimeInterval = 15
    /// fix244：续走宽限（秒）。timeline 在新鲜度
    /// 截止先预置一枚播放续走 entry、宽限后再落
    /// 暂停 entry：policy 重读被 WidgetKit 预算
    /// 延迟时进度继续自走不误闪暂停；App 已死
    /// 时最迟截止+宽限冻结（40+20=60 秒，明示
    /// 较 fix234 的约 40 秒放宽 20 秒换不误判）。
    static let continuationGrace: TimeInterval = 20

    var updatedDate: Date { Date(timeIntervalSince1970: updatedEpoch) }

    /// 新鲜度截止时刻：心跳窗与曲终+宽限取早者。小组件
    /// timeline 时域收紧到此时刻重读，不再自走到曲终。
    var freshnessDeadline: Date {
        var deadline = updatedDate.addingTimeInterval(Self.freshnessWindow)
        if let end = projectedEndDate {
            deadline = min(deadline, end.addingTimeInterval(Self.endGrace))
        }
        return deadline
    }

    /// 状态是否已过期（fix221）：App 被划掉后台后心跳停
    /// 止，updatedEpoch 不再推进；超新鲜度窗判过期。
    /// 曲终+宽限已过且最近一个心跳周期内无刷新同样判
    /// 过期（心跳刚刷新时以 app 存活为准，不误判时长
    /// 元数据略短的流）。非播放态不判过期。
    func isStale(at now: Date) -> Bool {
        guard isPlaying else { return false }
        let age = now.timeIntervalSince(updatedDate)
        // fix234：边界改 ≥。旧口径严格大于时，timeline
        // policy 在新鲜度截止时刻重读、age 恰约等于窗长
        // 未判过期，重读生成的播放 entry 覆盖预置暂停
        // entry，进度再假跑一个 30 秒重读周期。
        if age >= Self.freshnessWindow {
            return true
        }
        if let end = projectedEndDate, age > Self.heartbeatInterval,
           now >= end.addingTimeInterval(Self.endGrace) {
            return true
        }
        return false
    }

    /// 冻结为暂停渲染（fix221）：播放态改暂停，进度停在
    /// `date` 时刻的投影位置（过期判定取最后心跳时刻、
    /// 预置 entry 取新鲜度截止时刻），播放键随 isPlaying
    /// 显示播放字形。
    func frozenPaused(at date: Date) -> NowPlayingWidgetState {
        var copy = self
        copy.anchorElapsed = elapsedSeconds(at: date)
        copy.anchorEpoch = date.timeIntervalSince1970
        copy.isPlaying = false
        copy.rate = 0
        return copy
    }

    /// fix244：播放续走投影——锚点推进到 `date`
    /// 仍为播放态，供 timeline 续走 entry 使用；
    /// updatedEpoch 不动，过期判定口径不变。
    func projectedPlaying(at date: Date) -> NowPlayingWidgetState {
        var copy = self
        copy.anchorElapsed = elapsedSeconds(at: date)
        copy.anchorEpoch = date.timeIntervalSince1970
        copy.isPlaying = true
        return copy
    }

    /// 容错解码：fix192 新增字段在旧版状态 JSON 里不存在，
    /// 缺键取默认值，避免升级后首帧整包解码失败落空态。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        trackKey = try container.decode(String.self, forKey: .trackKey)
        title = try container.decode(String.self, forKey: .title)
        artist = try container.decode(String.self, forKey: .artist)
        album = try container.decode(String.self, forKey: .album)
        isPlaying = try container.decode(Bool.self, forKey: .isPlaying)
        duration = try container.decode(Double.self, forKey: .duration)
        anchorElapsed = try container.decode(Double.self, forKey: .anchorElapsed)
        anchorEpoch = try container.decode(Double.self, forKey: .anchorEpoch)
        artworkFingerprint = try container.decode(String.self, forKey: .artworkFingerprint)
        nextTitle = try container.decodeIfPresent(String.self, forKey: .nextTitle)
        nextArtist = try container.decodeIfPresent(String.self, forKey: .nextArtist)
        updatedEpoch = try container.decode(Double.self, forKey: .updatedEpoch)
        // fix245：旧版状态无 rate 键，播放态按 1x、
        // 暂停按 0 兜底（升级首帧不落空态）。
        rate = try container.decodeIfPresent(Double.self, forKey: .rate)
            ?? (isPlaying ? 1 : 0)
        platform = try container.decodeIfPresent(String.self, forKey: .platform)
        isFavorite = try container.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        routeKind = try container.decodeIfPresent(String.self, forKey: .routeKind) ?? "speaker"
        routeName = try container.decodeIfPresent(String.self, forKey: .routeName) ?? "iPhone"
        volume = try container.decodeIfPresent(Double.self, forKey: .volume) ?? 0
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(trackKey, forKey: .trackKey)
        try container.encode(title, forKey: .title)
        try container.encode(artist, forKey: .artist)
        try container.encode(album, forKey: .album)
        try container.encode(isPlaying, forKey: .isPlaying)
        try container.encode(duration, forKey: .duration)
        try container.encode(anchorElapsed, forKey: .anchorElapsed)
        try container.encode(anchorEpoch, forKey: .anchorEpoch)
        try container.encode(artworkFingerprint, forKey: .artworkFingerprint)
        try container.encodeIfPresent(nextTitle, forKey: .nextTitle)
        try container.encodeIfPresent(nextArtist, forKey: .nextArtist)
        try container.encode(updatedEpoch, forKey: .updatedEpoch)
        try container.encode(rate, forKey: .rate)
        try container.encodeIfPresent(platform, forKey: .platform)
        try container.encode(isFavorite, forKey: .isFavorite)
        try container.encode(routeKind, forKey: .routeKind)
        try container.encode(routeName, forKey: .routeName)
        try container.encode(volume, forKey: .volume)
    }

    private enum CodingKeys: String, CodingKey {
        case trackKey, title, artist, album, isPlaying, duration
        case anchorElapsed, anchorEpoch, artworkFingerprint
        case nextTitle, nextArtist, updatedEpoch, rate
        case platform, isFavorite, routeKind, routeName, volume
    }
}

enum NowPlayingWidgetStore {
    static let kind = "CyanicNowPlayingWidget"
    static let defaultsKey = "widget.nowPlaying.v1"
    static let artworkRelativePath = "NowPlayingWidget/artwork.jpg"
    static let stateRelativePath = "NowPlayingWidget/state.json"
    static let probeRelativePath = "NowPlayingWidget/probe.txt"
    static let literalGroupID = "group.xiaxia.Auqarx.cyanic"

    // MARK: - App Group 候选与解析（fix189 多候选探测 + fix191 profile 真值发现）

    /// 签名形态终局（fix191）：容器全不可用时按 profile 证据
    /// 分三类，用户侧处置各不相同（对照 CodaTweak 签名矩阵：
    /// Zeus 型 ID 签不开通共享组、LCSign「移除 embedded」删
    /// 描述文件、appex entitlement 不一致）。
    enum GroupTerminalState: Sendable {
        /// 至少一个候选容器可用，共享链通。
        case ok
        /// embedded.mobileprovision 不存在（被签名工具移除）。
        case profileMissing
        /// profile 在但无 application-groups entitlement（未开通共享组）。
        case profileNoGroupEntitlement
        /// profile 有 group id 但容器全 nil（appex entitlement 与主 App 不一致）。
        case profileGroupContainerNil

        var shortGuidance: String {
            switch self {
            case .ok:
                return ""
            case .profileMissing:
                return "签名描述文件缺失（LCSign 移除 embedded）：请关掉「移除 embedded」重签，或换 SideStore/AltStore 签名"
            case .profileNoGroupEntitlement:
                return "签名未开通共享组：请换 SideStore/AltStore 签名"
            case .profileGroupContainerNil:
                return "appex entitlement 不一致：请确认扩展一同签名、不要导入 entitlements 文件，改包名时小组件 ID 同步改为主包名 + .widget"
            }
        }

        var logName: String {
            switch self {
            case .ok: return "ok"
            case .profileMissing: return "profileMissing"
            case .profileNoGroupEntitlement: return "profileNoGroupEntitlement"
            case .profileGroupContainerNil: return "profileGroupContainerNil"
            }
        }
    }

    /// profile 解析结论（fix191）：宿主 embedded.mobileprovision
    /// 的 Entitlements 真值。profilePresent=false 表示文件不存在
    /// 或不可解析；groups 为 application-groups 原文列表。
    struct ProfileDiscovery: Sendable {
        var profilePresent: Bool
        var groups: [String]
        var teamID: String?
    }

    static let profileDiscovery: ProfileDiscovery = {
        NowPlayingWidgetStore.discoverProfile()
    }()

    static var terminalState: GroupTerminalState {
        if candidateGroupIDs.contains(where: { containerURL(for: $0) != nil }) {
            return .ok
        }
        if !profileDiscovery.profilePresent {
            return .profileMissing
        }
        if profileDiscovery.groups.isEmpty {
            return .profileNoGroupEntitlement
        }
        return .profileGroupContainerNil
    }

    /// 候选 group id（去重保序）：profile 真值（fix191 首选，
    /// 重签改写后的真实 group id 只在 profile 里可发现）→
    /// ALTAppGroups（自身与宿主 App 两处、数组/字符串两形态）
    /// → 钥匙串/profile 团队 id 推导 → bundle id 团队后缀
    /// 推导 → 字面 id。主 App 发布侧以同一算法生成候选并
    /// 冗余写入，读取侧逐候选试读，两边不依赖解析结果
    /// 恰好一致。
    static let candidateGroupIDs: [String] = {
        var result: [String] = []
        func append(_ id: String) {
            if id.hasPrefix("group."), !result.contains(id) {
                result.append(id)
            }
        }
        for id in NowPlayingWidgetStore.profileDiscovery.groups {
            append(id)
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
        if let teamID = NowPlayingWidgetStore.discoveredTeamID() {
            append(NowPlayingWidgetStore.literalGroupID + "." + teamID)
            if let bundleID = Bundle.main.bundleIdentifier {
                let appBundleID = bundleID.hasSuffix(".widget")
                    ? String(bundleID.dropLast(".widget".count)) : bundleID
                append("group." + appBundleID + "." + teamID)
            }
        }
        if let suffix = NowPlayingWidgetStore.bundleTeamSuffix() {
            append(NowPlayingWidgetStore.literalGroupID + "." + suffix)
        }
        append(NowPlayingWidgetStore.literalGroupID)
        return result
    }()

    /// 解析宿主 embedded.mobileprovision（CMS 包裹的 plist）：
    /// 截取 XML 段读 Entitlements.application-groups 与
    /// TeamIdentifier。扩展侧读宿主 App 的同一文件（appex
    /// 自身无 profile）；App 侧读自身。文件不存在（LCSign
    /// 「移除 embedded」）时 profilePresent=false。
    private static func discoverProfile() -> ProfileDiscovery {
        let urls: [URL]
        #if WIDGET_EXTENSION
        let host = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("embedded.mobileprovision")
        urls = [host, Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")]
        #else
        urls = [Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")]
        #endif
        for url in urls {
            guard let data = try? Data(contentsOf: url),
                  let parsed = parseProfile(data) else { continue }
            return parsed
        }
        return ProfileDiscovery(profilePresent: false, groups: [], teamID: nil)
    }

    private static func parseProfile(_ data: Data) -> ProfileDiscovery? {
        guard let xmlStart = data.range(of: Data("<?xml".utf8)),
              let plistEnd = data.range(of: Data("</plist>".utf8)) else {
            return nil
        }
        let xml = data.subdata(in: xmlStart.lowerBound..<plistEnd.upperBound)
        guard let object = try? PropertyListSerialization.propertyList(
            from: xml, options: [], format: nil),
              let root = object as? [String: Any] else {
            return nil
        }
        var groups: [String] = []
        if let entitlements = root["Entitlements"] as? [String: Any],
           let raw = entitlements["com.apple.security.application-groups"] {
            if let list = raw as? [String] {
                groups = list
            } else if let single = raw as? String {
                groups = [single]
            }
        }
        var teamID: String?
        if let teams = root["TeamIdentifier"] as? [String] {
            teamID = teams.first
        }
        if teamID == nil,
           let entitlements = root["Entitlements"] as? [String: Any],
           let appID = entitlements["application-identifier"] as? String,
           let dot = appID.firstIndex(of: ".") {
            teamID = String(appID[..<dot])
        }
        return ProfileDiscovery(profilePresent: true, groups: groups, teamID: teamID)
    }

    /// 团队 id 发现：profile 优先；profile 缺失时钥匙串反查
    /// （默认 access group 形如 <teamid>.<bundleid>）。
    private static func discoveredTeamID() -> String? {
        if let teamID = profileDiscovery.teamID, !teamID.isEmpty {
            return teamID
        }
        return keychainTeamID()
    }

    private static func keychainTeamID() -> String? {
        let account = "cyanic.widget.teamprobe"
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: "cyanic.widget",
        ]
        SecItemDelete(baseQuery as CFDictionary)
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = Data([0x01])
        addQuery[kSecReturnAttributes as String] = true
        var item: CFTypeRef?
        let status = SecItemAdd(addQuery as CFDictionary, &item)
        defer { SecItemDelete(baseQuery as CFDictionary) }
        guard status == errSecSuccess,
              let attributes = item as? [String: Any],
              let accessGroup = attributes[kSecAttrAccessGroup as String] as? String,
              let dot = accessGroup.firstIndex(of: ".") else {
            return nil
        }
        let teamID = String(accessGroup[..<dot])
        return teamID.isEmpty ? nil : teamID
    }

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

    // MARK: - 电池用量计数（fix204）

    /// 扩展侧只增的刷新/解码计数，写全部候选组；主 App
    /// 读最大值增量入账（BatteryUsageStore）。只记数。
    static let batteryRefreshKey = "battery.widgetRefreshCount.v1"
    static let batteryDecodeKey = "battery.widgetDecodeCount.v1"

    static func noteBatteryWidgetRefresh() {
        bumpBatteryCounter(batteryRefreshKey)
    }

    static func noteBatteryWidgetDecode() {
        bumpBatteryCounter(batteryDecodeKey)
    }

    private static func bumpBatteryCounter(_ key: String) {
        for id in candidateGroupIDs {
            guard let defaults = UserDefaults(suiteName: id) else { continue }
            defaults.set(defaults.integer(forKey: key) + 1, forKey: key)
        }
    }

    static func batteryWidgetCounters() -> (refresh: Int, decode: Int) {
        var refresh = 0
        var decode = 0
        for id in candidateGroupIDs {
            guard let defaults = UserDefaults(suiteName: id) else { continue }
            refresh = max(refresh, defaults.integer(forKey: batteryRefreshKey))
            decode = max(decode, defaults.integer(forKey: batteryDecodeKey))
        }
        return (refresh, decode)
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
    static func writeProbe(state: NowPlayingWidgetState?,
                           families: String = "") {
        // fix221：探针带播放态与新鲜度判定，真机日志可核
        // 划掉后台后扩展是否落暂停渲染。
        let staleText = state.map { String($0.isStale(at: Date())) } ?? "nil"
        // fix234：探针带状态年龄（秒），真机可核心跳是否
        // 在推进 updatedEpoch、过期判定是否触发。
        // fix249-C ③：age 量化到 15 秒桶。旧口径
        // 整秒 age 每 timeline 刷新必变，探针串
        // 恒不同、下方 existing == probe 去重永不
        // 生效，每刷新全候选写探针文件；量化后
        // 同桶同串去重生效，诊断粒度 15 秒
        // （stale 布尔仍精确报过期判定）。
        let ageText = state.map {
            let age = Date().timeIntervalSince($0.updatedDate)
            return String(Int((age / 15).rounded(.down)) * 15)
        } ?? "nil"
        let rateText = state.map { String(format: "%.2f", $0.rate) } ?? "nil"
        let probe = "group=\(groupID) candidates=\(candidateGroupIDs.joined(separator: ",")) title=\(state?.title ?? "nil") playing=\(state?.isPlaying ?? false) rate=\(rateText) stale=\(staleText) age=\(ageText) terminal=\(terminalState.logName) profilePresent=\(profileDiscovery.profilePresent) profileGroups=\(profileDiscovery.groups.joined(separator: ",")) families=\(families)"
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

/// 大尺寸星星收藏（fix192）：与三键同走 AudioPlaybackIntent
/// 通道（系统在 App 进程执行 perform；普通 AppIntent 在
/// 扩展进程执行、桥调用会被 WIDGET_EXTENSION 剔除成空转）。
/// 本地优先落盘 + 异步官方同步复用 TrackFavoriteAction。
struct ToggleFavoriteWidgetIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "收藏/取消收藏"
    static let isDiscoverable: Bool = false

    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await HomeWidgetPlaybackBridge.toggleFavorite()
        #endif
        return .result()
    }
}
