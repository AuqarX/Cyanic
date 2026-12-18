import SwiftUI
import Observation
import Network
#if os(macOS)
import AppKit
#endif

enum AudioQuality: String, CaseIterable, Identifiable, Sendable {
    // allCases is used by the player and download pickers. Keep the order
    // highest-to-lowest so the best declared source tier appears first.
    case master
    case atmos
    case dolby
    case surround
    case hires
    case lossless
    case exhigh
    case higher
    case standard

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .master: return "超清母带"
        case .atmos: return "高清环绕声"
        case .dolby: return "杜比全景声"
        case .surround: return "沉浸环绕声"
        case .hires: return "Hi-Res"
        case .lossless: return "无损"
        case .exhigh: return "极高"
        case .higher: return "较高"
        case .standard: return "标准"
        }
    }

    var badge: String {
        switch self {
        case .master: return "超清母带"
        case .atmos: return "高清环绕声"
        case .dolby: return "杜比全景声"
        case .surround: return "沉浸环绕声"
        case .hires: return "高解析"
        case .lossless: return "无损"
        case .exhigh: return "极高"
        case .higher: return "较高"
        case .standard: return "标准"
        }
    }

    var lxType: String {
        switch self {
        case .master: return "jymaster"
        case .atmos: return "atmos"
        case .dolby: return "dolby"
        case .surround: return "surround"
        case .hires: return "flac24bit"
        case .lossless: return "flac"
        case .exhigh, .higher: return "320k"
        case .standard: return "128k"
        }
    }

    /// The unified tier name the quality panel lists every
    /// source's rows under (Coda's eight-tier table), so a tier
    /// reads the same whichever platform serves it.
    var unifiedName: String {
        switch self {
        case .master: return "母带"
        case .atmos: return "全景声"
        case .dolby: return "杜比全景声"
        case .surround: return "沉浸环绕声"
        case .hires: return "Hi-Res"
        case .lossless: return "无损"
        case .exhigh: return "极高"
        case .higher: return "较高"
        case .standard: return "标准"
        }
    }

    /// The tier's nominal bitrate for panel titles when the
    /// source reported none; spatial and hi-res tiers have no
    /// single nominal rate and show the name alone.
    var nominalBitrate: Int? {
        switch self {
        case .standard: return 128_000
        case .higher: return 192_000
        case .exhigh: return 320_000
        case .lossless: return 1_411_000
        case .master, .atmos, .dolby, .surround, .hires: return nil
        }
    }

    /// Technical label shown in the picker. It never claims a tier that the
    /// active source did not advertise.
    var sourceDisplayName: String {
        switch self {
        case .master: return "超清母带 / Master"
        case .atmos: return "高清环绕声 / Spatial"
        case .dolby: return "杜比全景声 / Dolby Atmos"
        case .surround: return "沉浸环绕声 / Surround"
        case .hires: return "Hi-Res / FLAC 24-bit"
        case .lossless: return "无损 FLAC"
        case .exhigh, .higher: return "320 kbps"
        case .standard: return "128 kbps"
        }
    }

    /// The tier's name on the song's own platform (QQ 臻品 ...); NetEase and
    /// anything else keep the app's generic names.
    func platformLabel(_ source: String?) -> String {
        switch (source ?? "").lowercased() {
        case "tx", "qq", "qqmusic", "qq-music":
            switch self {
            case .master: return "臻品母带"
            case .atmos: return "臻品全景声"
            case .dolby: return "杜比全景声"
            case .surround: return "臻品全景声 5.1"
            case .hires: return "Hi-Res 臻品音质"
            case .lossless: return "SQ 无损品质"
            case .exhigh, .higher: return "HQ 高品质"
            case .standard: return "标准音质"
            }
        default:
            return sourceDisplayName
        }
    }

    init?(lxType: String) {        switch lxType.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
        case "master", "jymaster", "master_quality", "master-quality": self = .master
        case "atmos", "immersive": self = .atmos
        case "dolby", "dolby-atmos", "dolbyatmos": self = .dolby
        case "surround", "spatial", "spatial-audio": self = .surround
        case "128", "128k", "m4a", "mp3": self = .standard
        case "320", "320k": self = .exhigh
        case "flac", "lossless", "ape": self = .lossless
        case "flac24bit", "flac24", "hires", "highres": self = .hires
        default: return nil
        }
    }

    var isPlatformSpecific: Bool {
        switch self {
        case .master, .atmos, .dolby, .surround: return true
        default: return false
        }
    }

    /// The tier as the menus and sliders represent it: `.higher`
    /// is the legacy 320k alias and shares its stop with `.exhigh`.
    /// Stored selections are normalized to this form so a checkmark
    /// or slider position always matches the actual selection.
    var menuTier: AudioQuality {
        self == .higher ? .exhigh : self
    }

    /// Selectable tiers low-to-high, deduplicated by LX type
    /// (`.higher` shares the 320k type with `.exhigh` and is not a
    /// separate stop). Used by the quality menu and the settings
    /// sliders, which both list tiers from lowest to highest.
    static var tiersLowToHigh: [AudioQuality] {
        [.standard, .exhigh, .lossless, .hires, .surround, .dolby, .atmos, .master]
    }

    /// Short label that fits under a slider stop.
    var shortName: String {
        switch self {
        case .master: return "母带"
        case .atmos: return "全景声"
        case .dolby: return "杜比"
        case .surround: return "环绕声"
        case .hires: return "Hi-Res"
        case .lossless: return "无损"
        case .exhigh, .higher: return "320k"
        case .standard: return "128k"
        }
    }

    /// These tiers are not treated as available NetEase account privileges
    /// for a non-VIP account. A third-party LX source may still advertise one
    /// of them, but the player must label that route explicitly.
    var requiresNeteaseVIP: Bool {
        switch self {
        case .master, .atmos, .dolby, .surround, .hires: return true
        default: return false
        }
    }

    /// NetEase's official account endpoint uses different level names from
    /// LX User API. Keep this mapping in one place so the player can request
    /// an account URL without changing the third-party source protocol.
    var neteaseLevel: String {
        switch self {
        case .master: return "jymaster"
        case .atmos: return "jyeffect"
        case .dolby: return "dolby"
        case .surround: return "sky"
        case .hires: return "hires"
        case .lossless: return "lossless"
        case .exhigh, .higher: return "exhigh"
        case .standard: return "standard"
        }
    }

    init?(neteaseLevel: String) {
        switch neteaseLevel.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
        case "jymaster", "master": self = .master
        case "jyeffect", "atmos", "immersive": self = .atmos
        case "dolby", "dolby_atmos": self = .dolby
        case "sky", "surround", "spatial": self = .surround
        case "hires", "highres": self = .hires
        case "lossless", "flac": self = .lossless
        case "exhigh", "higher": self = .exhigh
        case "standard", "128k": self = .standard
        default: return nil
        }
    }

    /// Converts a provider response into a display label. This is deliberately
    /// separate from `displayName`: that property describes a requested tier,
    /// while this helper describes what the provider actually reported.
    static func resolvedDisplayName(_ rawValue: String?) -> String {
        guard let rawValue = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawValue.isEmpty else {
            return "未知"
        }
        if rawValue.lowercased() == "unknown" {
            return "未知（音源未返回音质字段）"
        }
        if let quality = AudioQuality(lxType: rawValue) {
            return quality.sourceDisplayName
        }
        if let bitrate = Int(rawValue.lowercased()
            .replacingOccurrences(of: "kbps", with: "")
            .replacingOccurrences(of: "k", with: "")) {
            return "\(bitrate) kbps"
        }
        return rawValue.uppercased()
    }

    static func isUnknownResolvedQuality(_ rawValue: String?) -> Bool {
        rawValue?.lowercased() == "unknown" || rawValue == nil
    }

    /// Returns a comparable rank for a provider-reported result.  This is
    /// intentionally separate from the request enum because providers may
    /// return a concrete bitrate such as 192k that is not a selectable tier.
    static func resolvedRank(_ rawValue: String?) -> Int? {
        guard let rawValue = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawValue.isEmpty,
              rawValue.lowercased() != "unknown" else {
            return nil
        }
        if let quality = AudioQuality(lxType: rawValue) {
            switch quality {
            case .master: return 900
            case .atmos: return 850
            case .dolby: return 840
            case .surround: return 830
            case .hires: return 800
            case .lossless: return 700
            case .exhigh, .higher: return 320
            case .standard: return 128
            }
        }
        let numeric = rawValue.lowercased()
            .replacingOccurrences(of: "kbps", with: "")
            .replacingOccurrences(of: "k", with: "")
        return Int(numeric)
    }
}

/// Selects which authorized playback route is attempted first on iOS.
/// `automatic` is the safe default: prefer a logged-in account source for the
/// matching catalogue, then fall back to enabled LX sources when it cannot
/// provide a full-length URL.
enum PlaybackSourceMode: String, CaseIterable, Identifiable {
    case automatic
    case official
    case thirdParty

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .automatic: return String(localized: "自动（账号优先，三方备用）")
        case .official: return String(localized: "账号音源（官方）")
        case .thirdParty: return String(localized: "第三方音源")
        }
    }

    var explanation: String {
        switch self {
        case .automatic:
            return String(localized: "优先使用已登录账号的完整音频；账号不可用时按已启用的 LX 音源顺序回退")
        case .official:
            return String(localized: "网易云、QQ 音乐按对应平台使用已登录账号的官方播放；未登录或不可用时不会偷偷换源")
        case .thirdParty:
            return String(localized: "只使用已导入并启用的 LX 音源")
        }
    }
}

/// The expected quality on one kind of network (Coda
/// `PlaybackQualityLevel`, adapted to Cyanic's tiers): the stops of
/// the 音源优选 slider. `.master` asks for the master tier and
/// degrades only when none is on offer; `.highest` takes the best
/// tier any source serves. Spatial mixes are not a stop of their
/// own — `SettingsManager.preferSpatialAudio` asks for them first,
/// the way Coda separates 优先全景声 from the slider.
enum DesiredQualityTier: String, CaseIterable, Identifiable, Sendable {
    case standard, higher, exhigh, lossless, hires, master, highest

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "标准"
        case .higher: return "较高"
        case .exhigh: return "极高"
        case .lossless: return "无损"
        case .hires: return "Hi-Res"
        case .master: return "母带"
        case .highest: return "最高"
        }
    }

    /// What the stop asks for, for the label under the slider.
    var detail: String {
        switch self {
        case .standard: return "128 kbps"
        case .higher: return "192 kbps"
        case .exhigh: return "320 kbps"
        case .lossless: return "16 bit / 44.1 kHz"
        case .hires: return "24 bit 及以上"
        case .master: return "母带音质，没有时取最好的一档"
        case .highest: return "取能播放的最高一档"
        }
    }

    /// The fixed tier, or nil for "always the highest".
    var quality: AudioQuality? {
        switch self {
        case .standard: return .standard
        case .higher: return .higher
        case .exhigh: return .exhigh
        case .lossless: return .lossless
        case .hires: return .hires
        case .master: return .master
        case .highest: return nil
        }
    }

    /// The tier playback requests for this stop (`.highest` resolves
    /// through the master tier, the race's non-strict goal).
    var requestedQuality: AudioQuality { quality ?? .master }

    /// Maps a legacy per-network tier onto the slider. Spatial tiers
    /// land on Hi-Res; the caller records `preferSpatialAudio` so
    /// the spatial preference survives the migration.
    init(legacyQuality quality: AudioQuality, alwaysHighest: Bool) {
        if alwaysHighest { self = .highest; return }
        switch quality {
        case .standard: self = .standard
        case .higher: self = .higher
        case .exhigh: self = .exhigh
        case .lossless: self = .lossless
        case .hires, .surround, .dolby, .atmos: self = .hires
        case .master: self = .master
        }
    }

    /// Whether a legacy tier was a spatial mix.
    static func isSpatial(_ quality: AudioQuality) -> Bool {
        QualityRaceSpatialTiers.contains(quality)
    }
}

/// The tiers that count as a spatial mix, shared by the desired-
/// quality migration and `QualityRace.Goal`.
enum QualityRaceSpatialTiers {
    static let all: Set<AudioQuality> = [.surround, .dolby, .atmos]
    static func contains(_ quality: AudioQuality) -> Bool { all.contains(quality) }
}

enum AppAppearance: String, CaseIterable, Identifiable {
    case auto, light, dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return String(localized: "跟随系统")
        case .light: return String(localized: "浅色")
        case .dark: return String(localized: "深色")
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .auto: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

#if os(iOS)
/// 播放器样式只剩 Apple Music/AMLL 一套（原沉浸模式改名，
/// rawValue 保持 "immersive" 以兼容已存偏好）。经典模式、
/// 简洁模式、旧 Apple Music/AMLL 样式与唱片模式、唱片架
/// （classic / minimal / lyrics / amll / vinyl / shelf）均已
/// 删除，旧存量一律经 `migrated(rawValue:)` 落到
/// Apple Music/AMLL。枚举与持久化键保留：备份恢复带回的
/// 旧值同样经迁移落到唯一现行样式，不崩、不回退。
enum NowPlayingMode: String, CaseIterable, Identifiable {
    case immersive

    var id: String { rawValue }

    /// 持久化迁移：任何旧 rawValue（classic / minimal /
    /// lyrics / amll / vinyl / shelf）与未知值一律落到
    /// Apple Music/AMLL。
    static func migrated(rawValue: String?) -> NowPlayingMode {
        .immersive
    }

    var displayName: String {
        switch self {
        case .immersive: return String(localized: "Apple Music/AMLL")
        }
    }

    /// 播放页排布说明文案，与实际排布保持一致。
    var summary: String {
        switch self {
        case .immersive:
            return String(localized: "官方 Apple Music 播放页排布：大封面居中、歌名与歌手居左、进度与播放控件、音量条，底部是歌词与播放队列；背景为封面模糊延展。")
        }
    }
}
#endif

enum HomeRecommendationMode: String, CaseIterable, Identifiable {
    case lx
    case netease

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .lx: return "LX 推荐"
        case .netease: return "网易云推荐"
        }
    }
}

@MainActor
@Observable
final class SettingsManager {
    static let shared = SettingsManager()

    private enum Keys {
        /// Legacy quality keys (pre-期望音质）: read once by the
        /// migration in `init` / `reloadFromDefaults`, then removed.
        static let quality = "settings.audioQuality"
        static let wifiQuality = "settings.wifiAudioQuality"
        static let cellularQuality = "settings.cellularAudioQuality"
        static let alwaysHighestQuality = "settings.alwaysHighestQuality"
        static let desiredQualityTierWifi = "settings.desiredQualityTier.wifi"
        static let desiredQualityTierCellular = "settings.desiredQualityTier.cellular"
        static let preferSpatialAudio = "settings.preferSpatialAudio"
        static let playbackSourceMode = "settings.playbackSourceMode"
        static let appearance = "settings.appearance"
        #if os(iOS)
        static let nowPlayingMode = "settings.nowPlayingMode"
        static let lockScreenImmersiveArtwork = "settings.lockScreenImmersiveArtwork"
        static let lockScreenAnimatedAutoPlay = "settings.lockScreenAnimatedAutoPlay"
        static let lockScreenAnimatedLowResolution = "settings.lockScreenAnimatedLowResolution"
        static let profileImmersiveBackground = "settings.profileImmersiveBackground"
        #endif
        static let volume = "settings.volume"
        static let fmMode = "settings.fmMode"
        static let unblock = "settings.enableUnblock"
        static let desktopLyrics = "settings.showDesktopLyrics"
        static let desktopLyricsCentered = "settings.desktopLyricsCentered"
        static let homeRecommendationMode = "settings.homeRecommendationMode"
        static let homeRecommendationPlatform = "settings.homeRecommendationPlatform"
        static let sourcePlatformFallback = "settings.sourcePlatformFallback"
        static let autoPauseOnRouteChange = "settings.autoPauseOnRouteChange"
        static let resumePlaybackPosition = "settings.resumePlaybackPosition"
        static let vocalSeparation = "settings.vocalSeparation"
    }

    /// 期望音质 on Wi-Fi / wired / unknown networks: the slider stop
    /// the 音源优选 panel edits. Stored under the desired-quality
    /// keys; the legacy per-network keys migrate into these once.
    var desiredQualityTierWifi: DesiredQualityTier {
        didSet { UserDefaults.standard.set(desiredQualityTierWifi.rawValue, forKey: Keys.desiredQualityTierWifi) }
    }

    /// 期望音质 on cellular data.
    var desiredQualityTierCellular: DesiredQualityTier {
        didSet { UserDefaults.standard.set(desiredQualityTierCellular.rawValue, forKey: Keys.desiredQualityTierCellular) }
    }

    /// 优先全景声： look for a spatial mix first, then fall back to
    /// the desired tier (Coda's toggle beside the slider).
    var preferSpatialAudio: Bool {
        didSet { UserDefaults.standard.set(preferSpatialAudio, forKey: Keys.preferSpatialAudio) }
    }

    /// The desired tier for the network currently in use.
    var desiredQualityTier: DesiredQualityTier {
        isCellularConnection ? desiredQualityTierCellular : desiredQualityTierWifi
    }

    func setDesiredQualityTier(_ tier: DesiredQualityTier, metered: Bool) {
        if metered {
            desiredQualityTierCellular = tier
        } else {
            desiredQualityTierWifi = tier
        }
        QualitySupport.rememberChoice(tier.requestedQuality)
    }

    // MARK: - Legacy quality accessors (compatibility shims)
    //
    // Readers that predate 期望音质 (downloads, the retired quality
    // menu's helpers) still name the old tiers; they now read and
    // write through the desired tiers, and the old defaults keys
    // are never written again.

    /// Legacy single-tier preference: the Wi-Fi desired tier.
    var audioQuality: AudioQuality {
        get { desiredQualityTierWifi.requestedQuality }
        set { desiredQualityTierWifi = DesiredQualityTier(legacyQuality: newValue, alwaysHighest: false) }
    }

    /// Playback tier on Wi-Fi / wired / unknown networks.
    var wifiAudioQuality: AudioQuality {
        get { desiredQualityTierWifi.requestedQuality }
        set { desiredQualityTierWifi = DesiredQualityTier(legacyQuality: newValue, alwaysHighest: false) }
    }

    /// Playback tier on cellular data.
    var cellularAudioQuality: AudioQuality {
        get { desiredQualityTierCellular.requestedQuality }
        set { desiredQualityTierCellular = DesiredQualityTier(legacyQuality: newValue, alwaysHighest: false) }
    }

    /// 「总是最高」: both networks at the `.highest` stop.
    var alwaysHighestQuality: Bool {
        get { desiredQualityTierWifi == .highest && desiredQualityTierCellular == .highest }
        set {
            if newValue {
                desiredQualityTierWifi = .highest
                desiredQualityTierCellular = .highest
            } else {
                if desiredQualityTierWifi == .highest { desiredQualityTierWifi = .master }
                if desiredQualityTierCellular == .highest { desiredQualityTierCellular = .master }
            }
        }
    }

    /// True only when the current path is cellular without Wi-Fi.
    /// Anything unjudged (no path yet, wired, Wi-Fi) counts as the
    /// wireless tier, per the settings copy.
    private(set) var isCellularConnection = false

    /// No usable network path right now (the quality panel
    /// saves preferences offline instead of switching streams).
    private(set) var isOffline = false

    @ObservationIgnored private let pathMonitor = NWPathMonitor()

    /// The tier playback should request right now: the current
    /// network's desired tier (`.highest` requests through master).
    var effectiveAudioQuality: AudioQuality {
        desiredQualityTier.requestedQuality
    }

    /// The tier stored for the network currently in use.
    var currentNetworkQuality: AudioQuality {
        desiredQualityTier.requestedQuality
    }

    /// Applies a concrete tier picked for the current song: writes
    /// it to the current network's desired tier (a spatial pick
    /// lands on Hi-Res with 优先全景声 on).
    func applyQualityChoice(_ quality: AudioQuality) {
        let tier = quality.menuTier
        if DesiredQualityTier.isSpatial(tier) { preferSpatialAudio = true }
        setDesiredQualityTier(DesiredQualityTier(legacyQuality: tier, alwaysHighest: false),
                              metered: isCellularConnection)
    }

    /// Restores a legacy preferred tier only when the desired
    /// tiers were never stored (first migration); afterwards the
    /// desired tiers are the source of truth and must not be
    /// clobbered.
    func restoreLegacyPreferredQuality(_ quality: AudioQuality) {
        let defaults = UserDefaults.standard
        let tier = DesiredQualityTier(legacyQuality: quality.menuTier, alwaysHighest: false)
        if defaults.object(forKey: Keys.desiredQualityTierWifi) == nil {
            desiredQualityTierWifi = tier
        }
        if defaults.object(forKey: Keys.desiredQualityTierCellular) == nil {
            desiredQualityTierCellular = tier
        }
    }

    /// One-time migration of the legacy quality keys into the
    /// desired-quality keys: 总是最高 becomes the `.highest` stop
    /// on both networks, a spatial per-network tier becomes Hi-Res
    /// with 优先全景声 on, everything else maps tier for tier. The
    /// legacy keys are removed once read, so a later backup restore
    /// that brings them back migrates again instead of reviving
    /// the old model.
    private static func migratedDesiredQuality(
        defaults: UserDefaults
    ) -> (wifi: DesiredQualityTier, cellular: DesiredQualityTier, spatial: Bool) {
        let storedWifi = defaults.string(forKey: Keys.desiredQualityTierWifi)
            .flatMap(DesiredQualityTier.init(rawValue:))
        let storedCellular = defaults.string(forKey: Keys.desiredQualityTierCellular)
            .flatMap(DesiredQualityTier.init(rawValue:))
        let storedSpatial = defaults.object(forKey: Keys.preferSpatialAudio) as? Bool
        if let storedWifi, let storedCellular {
            return (storedWifi, storedCellular, storedSpatial ?? false)
        }
        let alwaysHighest = defaults.object(forKey: Keys.alwaysHighestQuality) as? Bool ?? false
        let legacySingle = defaults.string(forKey: Keys.quality)
            .flatMap(AudioQuality.init(rawValue:))?.menuTier ?? .exhigh
        let legacyWifi = defaults.string(forKey: Keys.wifiQuality)
            .flatMap(AudioQuality.init(rawValue:))?.menuTier ?? legacySingle
        let legacyCellular = defaults.string(forKey: Keys.cellularQuality)
            .flatMap(AudioQuality.init(rawValue:))?.menuTier ?? legacySingle
        let spatial = storedSpatial
            ?? (DesiredQualityTier.isSpatial(legacyWifi) || DesiredQualityTier.isSpatial(legacyCellular))
        let wifi = storedWifi ?? DesiredQualityTier(legacyQuality: legacyWifi, alwaysHighest: alwaysHighest)
        let cellular = storedCellular ?? DesiredQualityTier(legacyQuality: legacyCellular, alwaysHighest: alwaysHighest)
        defaults.set(wifi.rawValue, forKey: Keys.desiredQualityTierWifi)
        defaults.set(cellular.rawValue, forKey: Keys.desiredQualityTierCellular)
        defaults.set(spatial, forKey: Keys.preferSpatialAudio)
        defaults.removeObject(forKey: Keys.quality)
        defaults.removeObject(forKey: Keys.wifiQuality)
        defaults.removeObject(forKey: Keys.cellularQuality)
        defaults.removeObject(forKey: Keys.alwaysHighestQuality)
        return (wifi, cellular, spatial)
    }

    var playbackSourceMode: PlaybackSourceMode {
        didSet { UserDefaults.standard.set(playbackSourceMode.rawValue, forKey: Keys.playbackSourceMode) }
    }

    var appearance: AppAppearance {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: Keys.appearance) }
    }

    /// 强调色 rawValue（#139 批 2）：旧实现靠设置页
    /// objectWillChange.send() 强制刷新读 Theme.accent
    /// 的视图；@Observable 下改为追踪属性，根镜像
    /// 订阅后重渲染，强调色切换全 App 即时生效。
    /// 存储键与 AppAccent.current 同源（AppAppearanceKeys.accent）。
    var accentRawValue: String {
        didSet { UserDefaults.standard.set(accentRawValue, forKey: AppAppearanceKeys.accent) }
    }

    #if os(iOS)
    var nowPlayingMode: NowPlayingMode {
        didSet { UserDefaults.standard.set(nowPlayingMode.rawValue, forKey: Keys.nowPlayingMode) }
    }

    /// 锁屏沉浸式封面（静态）：supplies a high-resolution artwork
    /// representation so the expanded Lock Screen player can use
    /// immersive album art. Only governs the static cover; the
    /// animated cover has its own switch below and works on its own.
    var lockScreenImmersiveArtwork: Bool {
        didSet {
            UserDefaults.standard.set(lockScreenImmersiveArtwork, forKey: Keys.lockScreenImmersiveArtwork)
            NowPlayingManager.shared.applyImmersiveSettingNow()
        }
    }

    /// 锁屏动态封面：对应网易云 / QQ 音乐里的「自动播放动态图片」。
    /// 单独开启即可生效（不依赖沉浸式开关）；开启动态时静态面
    /// 同样走沉浸大图。关闭后不生成也不交给系统循环视频，
    /// 省电且完全不耗 GPU，静态面由沉浸式开关决定。
    var lockScreenAnimatedArtworkAutoPlay: Bool {
        didSet {
            UserDefaults.standard.set(lockScreenAnimatedArtworkAutoPlay,
                                      forKey: Keys.lockScreenAnimatedAutoPlay)
            NowPlayingManager.shared.applyImmersiveSettingNow()
        }
    }

    /// 低分辨率：动态封面按 480×640 / 720×720 生成，生成更快、缓存更小。
    var lockScreenAnimatedArtworkLowResolution: Bool {
        didSet {
            UserDefaults.standard.set(lockScreenAnimatedArtworkLowResolution,
                                      forKey: Keys.lockScreenAnimatedLowResolution)
            NowPlayingManager.shared.applyImmersiveSettingNow()
        }
    }

    /// 「我的」页沉浸背景（#123 定版）：以当前歌曲封面为
    /// 整页背景，前景色按封面明暗自适应；默认开，关时
    /// 「我的」页回到系统底色与常规深浅配色。设置入口在
    /// 设置「页面与标签栏」。
    var profileImmersiveBackground: Bool {
        didSet {
            UserDefaults.standard.set(profileImmersiveBackground,
                                      forKey: Keys.profileImmersiveBackground)
        }
    }

    #endif

    /// Resolve gray tracks from third-party sources (UnblockNeteaseMusic-style).
    var enableUnblock: Bool {
        didSet { UserDefaults.standard.set(enableUnblock, forKey: Keys.unblock) }
    }

    /// Floating desktop lyrics window (LyricsX-style).
    var showDesktopLyrics: Bool {
        didSet { UserDefaults.standard.set(showDesktopLyrics, forKey: Keys.desktopLyrics) }
    }

    /// Keep desktop lyrics horizontally centered while retaining the saved
    /// vertical position. When disabled, the user can freely place the box.
    var desktopLyricsCentered: Bool {
        didSet { UserDefaults.standard.set(desktopLyricsCentered, forKey: Keys.desktopLyricsCentered) }
    }

    var homeRecommendationMode: HomeRecommendationMode {
        didSet { UserDefaults.standard.set(homeRecommendationMode.rawValue, forKey: Keys.homeRecommendationMode) }
    }

    /// A single LX catalogue provider for the home page. `.aggregate` is
    /// deliberately not a valid value here; it belongs to Search only.
    var homeRecommendationPlatform: LXCatalogPlatform {
        didSet { UserDefaults.standard.set(homeRecommendationPlatform.rawValue, forKey: Keys.homeRecommendationPlatform) }
    }

    /// Try other LX platform adapters when the selected playback source cannot
    /// resolve a track. This is enabled by default for uninterrupted playback.
    var enableSourcePlatformFallback: Bool {
        didSet { UserDefaults.standard.set(enableSourcePlatformFallback, forKey: Keys.sourcePlatformFallback) }
    }

    /// Pause playback when iOS reports that headphones or another output
    /// route was disconnected.  This mirrors the behavior users expect from
    /// a native music player, while keeping an explicit opt-out for speakers,
    /// Bluetooth adapters, and accessibility setups.
    var autoPauseOnRouteChange: Bool {
        didSet { UserDefaults.standard.set(autoPauseOnRouteChange, forKey: Keys.autoPauseOnRouteChange) }
    }

    /// 划掉后台再进来时，从上次进度继续还是从头播放。
    var resumePlaybackPosition: Bool {
        didSet { UserDefaults.standard.set(resumePlaybackPosition, forKey: Keys.resumePlaybackPosition) }
    }

    /// 人声分离：打开后播放器右侧出现人声 / 原声 / 伴奏推子。
    var vocalSeparationEnabled: Bool {
        didSet {
            UserDefaults.standard.set(vocalSeparationEnabled, forKey: Keys.vocalSeparation)
            // 关闭时回到原声，避免下次打开还残留上次的分离程度。
            if !vocalSeparationEnabled {
                MoumusicEqualizer.clearVocalSteps()
            }
        }
    }

    private init() {
        let defaults = UserDefaults.standard
        // 期望音质： legacy per-network tiers and 总是最高 migrate
        // into the desired-quality keys once (see
        // `migratedDesiredQuality`); the legacy keys are removed.
        let migratedQuality = Self.migratedDesiredQuality(defaults: defaults)
        desiredQualityTierWifi = migratedQuality.wifi
        desiredQualityTierCellular = migratedQuality.cellular
        preferSpatialAudio = migratedQuality.spatial
        playbackSourceMode = defaults.string(forKey: Keys.playbackSourceMode)
            .flatMap(PlaybackSourceMode.init(rawValue:)) ?? .automatic
        appearance = defaults.string(forKey: Keys.appearance).flatMap(AppAppearance.init) ?? .auto
        accentRawValue = defaults.string(forKey: AppAppearanceKeys.accent) ?? AppAccent.red.rawValue
        #if os(iOS)
        // 已删除样式（classic / minimal / lyrics / amll /
        // vinyl / shelf）的存量一律迁移到 Apple Music/AMLL，
        // 并把迁移结果写回，
        // 保证下次启动与设置页读到的都是新样式。
        let storedRawMode = defaults.string(forKey: Keys.nowPlayingMode)
        let migratedMode = NowPlayingMode.migrated(rawValue: storedRawMode)
        nowPlayingMode = migratedMode
        if storedRawMode != migratedMode.rawValue {
            defaults.set(migratedMode.rawValue, forKey: Keys.nowPlayingMode)
        }
        // 简洁模式的封面/歌词切换偏好随样式删除一并清理。
        defaults.removeObject(forKey: "nowPlaying.minimalShowsLyrics")
        // 自定义封面功能已删除（2026-12-17）：存量索引与
        // 视频声音开关一并清理，封面文件目录后台删除；
        // 删除后封面恒走官方/合成口径，旧数据不再被读取。
        // 每次启动执行均幂等（键与目录不存在时为空操作），
        // 旧备份恢复写入的存量键也会在下次启动被清掉。
        defaults.removeObject(forKey: "moumusic.customCover.entries.v1")
        defaults.removeObject(forKey: "moumusic.customCover.videoSound")
        Task.detached(priority: .utility) {
            let base = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask).first
            if let base {
                try? FileManager.default.removeItem(
                    at: base.appendingPathComponent("CustomCovers", isDirectory: true))
            }
        }
        lockScreenImmersiveArtwork = defaults.object(forKey: Keys.lockScreenImmersiveArtwork) as? Bool ?? true
        lockScreenAnimatedArtworkAutoPlay = defaults.object(forKey: Keys.lockScreenAnimatedAutoPlay) as? Bool ?? true
        lockScreenAnimatedArtworkLowResolution = defaults.object(forKey: Keys.lockScreenAnimatedLowResolution) as? Bool ?? false
        profileImmersiveBackground = defaults.object(forKey: Keys.profileImmersiveBackground) as? Bool ?? true
        #endif
        enableUnblock = defaults.object(forKey: Keys.unblock) as? Bool ?? false
        showDesktopLyrics = defaults.object(forKey: Keys.desktopLyrics) as? Bool ?? false
        desktopLyricsCentered = defaults.object(forKey: Keys.desktopLyricsCentered) as? Bool ?? false
        homeRecommendationMode = defaults.string(forKey: Keys.homeRecommendationMode)
            .flatMap(HomeRecommendationMode.init) ?? .lx
        // 数据兼容：存量平台值若已不在枚举内（已移除平台）
        // 或为聚合，一律回退网易云并写回，保证下次启动与
        // 设置页读到的都是现行平台。
        let storedPlatformRaw = defaults.string(forKey: Keys.homeRecommendationPlatform)
        let migratedPlatform = Self.migratedHomePlatform(rawValue: storedPlatformRaw)
        homeRecommendationPlatform = migratedPlatform
        if storedPlatformRaw != migratedPlatform.rawValue {
            defaults.set(migratedPlatform.rawValue, forKey: Keys.homeRecommendationPlatform)
        }
        enableSourcePlatformFallback = defaults.object(forKey: Keys.sourcePlatformFallback) as? Bool ?? true
        autoPauseOnRouteChange = defaults.object(forKey: Keys.autoPauseOnRouteChange) as? Bool ?? true
        resumePlaybackPosition = defaults.object(forKey: Keys.resumePlaybackPosition) as? Bool ?? true
        let storedVocalSeparation = defaults.object(forKey: Keys.vocalSeparation) as? Bool ?? false
        vocalSeparationEnabled = storedVocalSeparation
        // 关闭状态下把音频侧的分量也归零，避免残留上次的分离程度。
        // 只清持久化值/已存在的实例，不为此在启动路径上实例化均衡器。
        if !storedVocalSeparation { MoumusicEqualizer.clearVocalSteps() }
        // Start path monitoring only after every stored property is
        // initialized: the handler captures self, which is illegal
        // mid-initialization. Defer the monitor start itself past
        // init as well — `isCellularConnection` reads as the
        // wireless tier until the first path update lands, which
        // is exactly what it did while the monitor was starting.
        Task { @MainActor [weak self] in
            self?.startPathMonitor()
        }
    }

    /// 首页推荐平台的存量迁移：只接受现行单平台值
    /// （网易云 / QQ）；聚合、已移除平台与未知值一律
    /// 回退网易云。
    private static func migratedHomePlatform(rawValue: String?) -> LXCatalogPlatform {
        switch rawValue.flatMap(LXCatalogPlatform.init(rawValue:)) {
        case .wy: return .wy
        case .tx: return .tx
        default: return .wy
        }
    }

    private func startPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let cellular = path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi)
            let offline = path.status != .satisfied
            Task { @MainActor [weak self] in
                self?.isCellularConnection = cellular
                self?.isOffline = offline
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "moumusic.network-path"))
    }

    /// Reloads the published values after an app-data backup has restored
    /// UserDefaults. Without this, the file is restored correctly but an
    /// already-running view would keep showing the old settings until restart.
    func reloadFromDefaults() {
        let defaults = UserDefaults.standard
        // A restored backup may carry the legacy quality keys:
        // migrate them again instead of reviving the old model.
        let migratedQuality = Self.migratedDesiredQuality(defaults: defaults)
        desiredQualityTierWifi = migratedQuality.wifi
        desiredQualityTierCellular = migratedQuality.cellular
        preferSpatialAudio = migratedQuality.spatial
        playbackSourceMode = defaults.string(forKey: Keys.playbackSourceMode)
            .flatMap(PlaybackSourceMode.init(rawValue:)) ?? .automatic
        appearance = defaults.string(forKey: Keys.appearance)
            .flatMap(AppAppearance.init) ?? .auto
        accentRawValue = defaults.string(forKey: AppAppearanceKeys.accent) ?? AppAccent.red.rawValue
#if os(iOS)
        // 备份恢复带回的旧样式同样迁移到 Apple Music/AMLL
        // （赋值触发 didSet，迁移结果随即写回）。
        nowPlayingMode = NowPlayingMode.migrated(
            rawValue: defaults.string(forKey: Keys.nowPlayingMode)
        )
        lockScreenImmersiveArtwork = defaults.object(forKey: Keys.lockScreenImmersiveArtwork) as? Bool ?? true
        lockScreenAnimatedArtworkAutoPlay = defaults.object(forKey: Keys.lockScreenAnimatedAutoPlay) as? Bool ?? true
        lockScreenAnimatedArtworkLowResolution = defaults.object(forKey: Keys.lockScreenAnimatedLowResolution) as? Bool ?? false
        profileImmersiveBackground = defaults.object(forKey: Keys.profileImmersiveBackground) as? Bool ?? true
#endif
        enableUnblock = defaults.object(forKey: Keys.unblock) as? Bool ?? false
        showDesktopLyrics = defaults.object(forKey: Keys.desktopLyrics) as? Bool ?? false
        desktopLyricsCentered = defaults.object(forKey: Keys.desktopLyricsCentered) as? Bool ?? false
        homeRecommendationMode = defaults.string(forKey: Keys.homeRecommendationMode)
            .flatMap(HomeRecommendationMode.init) ?? .lx
        // 备份恢复带回的已移除平台值同样回退网易云
        // （赋值触发 didSet，迁移结果随即写回）。
        homeRecommendationPlatform = Self.migratedHomePlatform(
            rawValue: defaults.string(forKey: Keys.homeRecommendationPlatform)
        )
        enableSourcePlatformFallback = defaults.object(forKey: Keys.sourcePlatformFallback) as? Bool ?? true
        autoPauseOnRouteChange = defaults.object(forKey: Keys.autoPauseOnRouteChange) as? Bool ?? true
        resumePlaybackPosition = defaults.object(forKey: Keys.resumePlaybackPosition) as? Bool ?? true
        let storedVocalSeparation = defaults.object(forKey: Keys.vocalSeparation) as? Bool ?? false
        vocalSeparationEnabled = storedVocalSeparation
        // 关闭状态下把音频侧的分量也归零，避免残留上次的分离程度。
        if !storedVocalSeparation { MoumusicEqualizer.clearVocalSteps() }
    }
}

extension Color {
    /// 解析 `#RRGGBB` / `#RRGGBBAA`。
    init?(hexString: String) {
        var text = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6 || text.count == 8,
              let value = UInt64(text, radix: 16) else { return nil }
        let red, green, blue, alpha: Double
        if text.count == 8 {
            red = Double((value >> 24) & 0xFF) / 255
            green = Double((value >> 16) & 0xFF) / 255
            blue = Double((value >> 8) & 0xFF) / 255
            alpha = Double(value & 0xFF) / 255
        } else {
            red = Double((value >> 16) & 0xFF) / 255
            green = Double((value >> 8) & 0xFF) / 255
            blue = Double(value & 0xFF) / 255
            alpha = 1
        }
        self.init(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    /// 转成 `#RRGGBB`，供设置持久化。
    var hexString: String {
        #if os(iOS)
        let color = UIColor(self)
        #else
        let color = NSColor(self)
        #endif
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return String(format: "#%02X%02X%02X",
                      Int(round(red * 255)), Int(round(green * 255)), Int(round(blue * 255)))
    }
}
