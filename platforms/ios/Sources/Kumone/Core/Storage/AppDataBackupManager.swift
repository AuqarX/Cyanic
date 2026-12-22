import CryptoKit
import Foundation
import Observation
import Combine
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// The portable part of Moumusic's library.  Provider cookies and account
/// credentials are intentionally not part of this document: they remain in
/// the Keychain and never enter an exported file or iCloud KVS.
private struct MoumusicBackupPayload: Codable {
    let schemaVersion: Int
    let exportedAt: Date
    // 分区字段全部可选（fix210）：缺失分区导入时跳过
    // 不替换，支持只带单个分区的救援文件（例如只补
    // 月历封面）而不清空收藏/歌单/设置。旧备份各
    // 分区齐全，行为不变；旧版本读新备份会忽略
    // 未知字段 dayCovers。
    let settingsPlist: Data?
    let favoriteTracks: [Track]?
    let favoriteCollections: [FavoriteCollection]?
    let localPlaylists: [LocalPlaylist]?
    /// 按天代表封面补图表（yyyyMMdd → picUrl，与
    /// ListeningStatsStore 落盘同格式，fix210）。
    let dayCovers: [String: String]?
}

/// JSON document used by the system Files importer/exporter.
struct MoumusicBackupFileDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    static let writableContentTypes: [UTType] = [.json]

    var data: Data

    init(data: Data = Data()) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration _: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Coordinates explicit JSON export/import with an optional iCloud KVS copy.
/// KVS is used instead of an iCloud document container so the feature remains
/// usable for a locally signed build; the app still enforces the small KVS
/// payload limit and always keeps Files export as the lossless fallback.
@MainActor
@Observable
final class AppDataBackupManager {
    static let shared = AppDataBackupManager()

    var automaticICloudBackup: Bool {
        didSet {
            UserDefaults.standard.set(automaticICloudBackup, forKey: Self.automaticKey)
            if automaticICloudBackup {
                scheduleAutomaticBackup()
            } else {
                backupTask?.cancel()
                statusMessage = "iCloud 自动备份已关闭"
            }
        }
    }
    private(set) var lastBackupDate: Date?
    private(set) var isICloudAvailable = false
    private(set) var statusMessage = ""

    private static let automaticKey = "moumusic.backup.automaticICloud"
    private static let lastBackupKey = "moumusic.backup.lastICloudDate"
    private static let iCloudKey = "moumusic.backup.payload.v1"
    private static let currentSchema = 1
    private static let maxKVSBytes = 900_000
    /// 非库数据变更（设置类）触发的自动备份最小间隔
    /// （fix223 B1：60 秒 → 600 秒）。库数据变更
    /// （收藏/本地歌单的显式排程）走即时路径、不受
    /// 此间隔约束，保证改收藏后 1 分钟内完成备份；
    /// 后台播放期统计类写入不再触发排程（见
    /// `relevantSettingsFingerprint`），后台触发量
    /// 由约 200 次/日降至 ≤12 次/日量级。
    private static let minimumBackupInterval: TimeInterval = 600
    /// 上次实际写入 KVS 的内容哈希落盘键（fix223
    /// B1 去重）：内容未变时跳过 set/synchronize。
    private static let contentHashKey = "moumusic.backup.contentHash.v1"

    @ObservationIgnored private var backupTask: Task<Void, Never>?
    /// Fingerprint-check debounce (fix223 B1):
    /// defaults-change notifications arrive per
    /// write (several per stats flush); coalesce
    /// them into one fingerprint computation.
    @ObservationIgnored private var fingerprintTask: Task<Void, Never>?
    @ObservationIgnored private var foregroundObserver: NSObjectProtocol?
    @ObservationIgnored private var defaultsObserver: NSObjectProtocol?
    /// 上次备份尝试（编码）时刻：600 秒间隔按尝试
    /// 计而非按成功写入计，去重跳过同样占用间隔，
    /// 避免设置连改时反复编码。
    @ObservationIgnored private var lastBackupAttemptDate: Date?
    /// 备份相关设置指纹基线（fix223 B1）：defaults
    /// 变更通知只比对相关子集指纹，听歌统计类键
    /// 变更不排程。nil 表示尚未建立基线（init 时
    /// 同步建立）。
    @ObservationIgnored private var lastRelevantFingerprint: String?

    private init() {
        automaticICloudBackup = UserDefaults.standard.object(forKey: Self.automaticKey) as? Bool ?? true
        lastBackupDate = UserDefaults.standard.object(forKey: Self.lastBackupKey) as? Date

        // fix223 B1：只对备份相关键变更排程。defaults
        // 变更通知本身不带键名，故以相关子集指纹
        // （设置相关键 + 按天封面表，排除听歌统计
        // 类键）做廉价预筛：指纹未变直接返回，不
        // 编码、不排程。播放期统计每 60 秒 flush
        // 写 defaults 不再触发全库编码+KVS 同步。
        // 库数据变更仍走 FavoritesStore /
        // LocalPlaylistStore 的显式即时排程。
        lastRelevantFingerprint = Self.relevantSettingsFingerprint()
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.automaticICloudBackup else { return }
                self.fingerprintTask?.cancel()
                self.fingerprintTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(0.85))
                    guard !Task.isCancelled, let self,
                          self.automaticICloudBackup else { return }
                    let fingerprint = Self.relevantSettingsFingerprint()
                    guard fingerprint != self.lastRelevantFingerprint else { return }
                    self.lastRelevantFingerprint = fingerprint
                    self.scheduleSettingsBackup()
                }
            }
        }
        #if os(iOS)
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.automaticICloudBackup else { return }
                // 回前台只做指纹核对：相关设置在后台
                // 被改（罕见）或上次尝试已过 600 秒
                // 且指纹变化时才排程；内容去重在
                // perform 内兜底。
                let fingerprint = Self.relevantSettingsFingerprint()
                if fingerprint != self.lastRelevantFingerprint {
                    self.lastRelevantFingerprint = fingerprint
                    self.scheduleSettingsBackup()
                }
            }
        }
        #endif

        NSUbiquitousKeyValueStore.default.synchronize()
        refreshAvailability()
    }

    deinit {
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
        backupTask?.cancel()
        fingerprintTask?.cancel()
    }

    func startAutomaticBackup() {
        refreshAvailability()
        guard automaticICloudBackup else { return }
        // The favorites/local-playlist stores decode off the main
        // actor at launch; wait for those loads before judging
        // whether local data exists, or a still-decoding library
        // would look empty and trigger a cloud restore over it.
        // build130: await the background decode instead of
        // forcing it synchronously onto the main thread at
        // startup (the root task runs so early that the sync
        // finish decoded the whole library on the main thread
        // every launch, growing with library size).
        Task { @MainActor [weak self] in
            await FavoritesStore.shared.awaitLoaded()
            await LocalPlaylistStore.shared.awaitLoaded()
            guard let self, self.automaticICloudBackup else { return }
            // On a new device, restore first.  Otherwise the first scheduled
            // write could replace an existing cloud snapshot with an empty local
            // library before the user has had a chance to open Settings.
            if self.isICloudAvailable, !self.hasLocalLibraryData, self.restoreFromICloud() {
                return
            }
            self.scheduleAutomaticBackup()
        }
    }

    func refreshAvailability() {
        isICloudAvailable = FileManager.default.ubiquityIdentityToken != nil
        if !isICloudAvailable, automaticICloudBackup {
            statusMessage = "iCloud 不可用；可继续使用文件导出"
        }
    }

    func setStatusMessage(_ message: String) {
        statusMessage = message
    }

    func prepareExportDocument() -> MoumusicBackupFileDocument? {
        do {
            return MoumusicBackupFileDocument(data: try makeBackupData())
        } catch {
            statusMessage = "备份导出失败：\(error.localizedDescription)"
            return nil
        }
    }

    func importBackup(data: Data) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let payload = try decoder.decode(MoumusicBackupPayload.self, from: data)
        guard payload.schemaVersion <= Self.currentSchema else {
            throw BackupError.unsupportedVersion
        }

        // 分区缺失即跳过（fix210）：救援文件可只带
        // dayCovers，导入不清空收藏/歌单/设置。
        var restoredSections: [String] = []
        if let settingsPlist = payload.settingsPlist {
            restoreSettings(from: settingsPlist)
            SettingsManager.shared.reloadFromDefaults()
            restoredSections.append("应用设置")
        }
        if let favoriteTracks = payload.favoriteTracks {
            FavoritesStore.shared.replaceTracks(favoriteTracks)
            restoredSections.append("收藏歌曲")
        }
        if let favoriteCollections = payload.favoriteCollections {
            FavoritesStore.shared.replaceCollections(favoriteCollections)
            restoredSections.append("收藏合集")
        }
        if let localPlaylists = payload.localPlaylists {
            LocalPlaylistStore.shared.replacePlaylists(localPlaylists)
            restoredSections.append("本地歌单")
        }
        var addedDayCovers = 0
        #if os(iOS)
        if let dayCovers = payload.dayCovers {
            addedDayCovers = ListeningStatsStore.shared.mergeImportedDayCovers(dayCovers)
        }
        #endif
        if addedDayCovers > 0 {
            restoredSections.append("月历封面 \(addedDayCovers) 天")
        }
        statusMessage = restoredSections.isEmpty
            ? "备份文件没有可恢复的内容"
            : "已恢复：\(restoredSections.joined(separator: "、"))"
        NotificationCenter.default.post(name: .moumusicBackupDidRestore, object: nil)
    }

    @discardableResult
    func restoreFromICloud() -> Bool {
        refreshAvailability()
        guard let data = NSUbiquitousKeyValueStore.default.data(forKey: Self.iCloudKey) else {
            statusMessage = "iCloud 中暂无 Echo Music 备份"
            return false
        }

        do {
            try importBackup(data: data)
            statusMessage = "已从 iCloud 恢复数据"
            return true
        } catch {
            statusMessage = "iCloud 备份无法读取：\(error.localizedDescription)"
            return false
        }
    }

    /// 库数据变更的即时排程（收藏/本地歌单显式
    /// 调用）：只做 0.85 秒防抖，不受 600 秒间隔
    /// 约束，保证改收藏后 1 分钟内完成备份
    /// （fix223 B1 验收口径）。后台时同样即时
    /// 排程——编码在 detached utility 执行、KVS
    /// 同步为小写入；进程被挂起时睡眠任务顺延
    /// 到下次唤醒，不丢待办（内容哈希去重兜底
    /// 重复执行）。
    func scheduleAutomaticBackup() {
        scheduleAutomaticBackup(reason: "库数据变更")
    }

    private func scheduleAutomaticBackup(reason: String) {
        guard automaticICloudBackup else { return }
        backupTask?.cancel()
        backupTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(0.85))
            guard !Task.isCancelled, let self else { return }
            await self.performICloudBackup(reason: reason)
        }
    }

    /// 设置类变更的节流排程（fix223 B1）：距上次
    /// 备份尝试不足 600 秒时延后到间隔届满，
    /// 期间的连改合并为一次。后台最小间隔同为
    /// 600 秒（任务口径 60s→600s）。
    private func scheduleSettingsBackup() {
        guard automaticICloudBackup else { return }
        backupTask?.cancel()
        let elapsed = lastBackupAttemptDate.map { Date().timeIntervalSince($0) } ?? .infinity
        let delay = max(0.85, Self.minimumBackupInterval - elapsed)
        backupTask = Task { @MainActor [weak self] in
            // fix227-C ⑧ 备份排程加 tolerance（延迟 10%，
            // 上限 30s）：备份晚数秒无语义变化，系统可
            // 把唤醒与其他维护唤醒合并。
            try? await Task.sleep(
                for: .seconds(delay),
                tolerance: .milliseconds(Int64(min(delay * 100, 30_000))))
            guard !Task.isCancelled, let self else { return }
            await self.performICloudBackup(reason: "设置变更")
        }
    }

    private func performICloudBackup(reason: String) async {
        refreshAvailability()
        // fix241-C ⑦ 备份触发可见性：每次实际尝试
        // 记一行触发原因与结果（此前日志零备份行，
        // 治理后是否真零触发不可证）；排程防抖/
        // 节流已合并触发量，本行量级与尝试同频。
        guard automaticICloudBackup, isICloudAvailable else {
            DiagnosticLogStore.shared.append(
                level: .info, category: "备份",
                message: "备份触发（\(reason)）：已跳过",
                detail: "自动备份=\(automaticICloudBackup ? "开" : "关") iCloud=\(isICloudAvailable ? "可用" : "不可用")",
                runCategory: .system)
            return
        }
        DiagnosticLogStore.shared.append(
            level: .info, category: "备份",
            message: "备份触发（\(reason)）：开始编码",
            runCategory: .system)
        // fix223 B1：后台不再整段延后到回前台——
        // 排程侧已用 600 秒间隔+指纹预筛把后台
        // 触发压到 ≤12 次/日量级，编码 detached
        // utility、KVS 为小同步，后台播放期可直接
        // 完成；进程挂起时任务顺延至下次唤醒。
        lastBackupAttemptDate = Date()

        // Capture value-type snapshots on the main actor,
        // then encode off it (build130): the full-library
        // JSON + defaults plist encode used to run on the
        // main thread on every defaults change, stalling
        // scroll frames in proportion to library size.
        await FavoritesStore.shared.awaitLoaded()
        await LocalPlaylistStore.shared.awaitLoaded()
        guard automaticICloudBackup, isICloudAvailable else { return }
        let tracks = FavoritesStore.shared.tracks
        let items = FavoritesStore.shared.items
        let playlists = LocalPlaylistStore.shared.playlists
        #if os(iOS)
        let dayCovers: [String: String]? = ListeningStatsStore.shared.backfilledDayCovers
        #else
        let dayCovers: [String: String]? = nil
        #endif
        let startedAt = Date()
        let encoded = await Task.detached(priority: .utility) {
            try? Self.encodeBackupDataWithHash(
                tracks: tracks, items: items, playlists: playlists,
                dayCovers: dayCovers, pretty: false)
        }.value
        let encodeMilliseconds = Int(Date().timeIntervalSince(startedAt) * 1000)
        if encodeMilliseconds >= 100 {
            DiagnosticLogStore.shared.append(
                level: .info, category: "备份",
                message: "自动备份编码耗时 \(encodeMilliseconds)ms（收藏 \(tracks.count) · 歌单 \(playlists.count)）", runCategory: .system)
        }
        guard let encoded else {
            statusMessage = "iCloud 自动备份失败：编码失败"
            DiagnosticLogStore.shared.append(
                level: .warning, category: "备份",
                message: "备份触发（\(reason)）：编码失败",
                runCategory: .system)
            return
        }
        let (data, contentHash) = encoded
        guard data.count <= Self.maxKVSBytes else {
            statusMessage = "备份超过 iCloud 快速同步容量，请使用文件导出"
            DiagnosticLogStore.shared.append(
                level: .warning, category: "备份",
                message: "备份触发（\(reason)）：超过 KVS 容量已跳过（\(data.count) 字节）",
                runCategory: .system)
            return
        }
        // fix223 B1 编码哈希去重：内容（设置相关
        // 子集+收藏+歌单+按天封面，不含 exportedAt
        // 时间戳）与上次写入一致时跳过 set 与
        // synchronize，不产生 KVS 同步射频唤醒；
        // lastBackupDate 只记实际写入时刻。
        if contentHash == UserDefaults.standard.string(forKey: Self.contentHashKey),
           NSUbiquitousKeyValueStore.default.data(forKey: Self.iCloudKey) != nil {
            DiagnosticLogStore.shared.append(
                level: .info, category: "备份",
                message: "自动备份内容未变，已跳过 iCloud 同步",
                runCategory: .system)
            return
        }

        NSUbiquitousKeyValueStore.default.set(data, forKey: Self.iCloudKey)
        NSUbiquitousKeyValueStore.default.synchronize()
        UserDefaults.standard.set(contentHash, forKey: Self.contentHashKey)
        let now = Date()
        lastBackupDate = now
        UserDefaults.standard.set(now, forKey: Self.lastBackupKey)
        statusMessage = "已自动备份到 iCloud"
        DiagnosticLogStore.shared.append(
            level: .info, category: "备份",
            message: "备份已写入 iCloud（\(reason)，\(data.count) 字节）",
            runCategory: .system)
    }

    private var hasLocalLibraryData: Bool {
        !FavoritesStore.shared.tracks.isEmpty
            || !FavoritesStore.shared.items.isEmpty
            || !LocalPlaylistStore.shared.playlists.isEmpty
    }

    private func makeBackupData() throws -> Data {
        // Never snapshot the stores' pre-load empty state.
        // Manual export path (user-initiated, rare): keeps
        // the synchronous finish and pretty-printed JSON.
        FavoritesStore.shared.ensureLoaded()
        LocalPlaylistStore.shared.ensureLoaded()
        #if os(iOS)
        let dayCovers: [String: String]? = ListeningStatsStore.shared.backfilledDayCovers
        #else
        let dayCovers: [String: String]? = nil
        #endif
        return try Self.encodeBackupData(
            tracks: FavoritesStore.shared.tracks,
            items: FavoritesStore.shared.items,
            playlists: LocalPlaylistStore.shared.playlists,
            dayCovers: dayCovers,
            pretty: true)
    }

    /// Pure encode step (build130): takes value snapshots
    /// so the automatic path can run it detached. The
    /// defaults snapshot is read here too — UserDefaults
    /// is thread-safe — keeping dictionaryRepresentation
    /// off the main thread as well.
    private nonisolated static func encodeBackupData(
        tracks: [Track], items: [FavoriteCollection],
        playlists: [LocalPlaylist], dayCovers: [String: String]?,
        pretty: Bool
    ) throws -> Data {
        try encodeBackupDataWithHash(
            tracks: tracks, items: items, playlists: playlists,
            dayCovers: dayCovers, pretty: pretty).data
    }

    /// Encode plus content hash (fix223 B1). The hash
    /// covers the backup-relevant content only — the
    /// relevant settings subset (statistics keys
    /// excluded, see `isStatisticsKey`), favorites,
    /// playlists and day covers — and deliberately
    /// excludes `exportedAt`, so an unchanged library
    /// hashes identically across encodes and the KVS
    /// write can be skipped. The payload itself still
    /// carries the full portable settings (statistics
    /// included) exactly as before; only the dedup
    /// fingerprint ignores them, so statistics-only
    /// churn never forces a sync, and the next real
    /// backup carries the then-current statistics.
    private nonisolated static func encodeBackupDataWithHash(
        tracks: [Track], items: [FavoriteCollection],
        playlists: [LocalPlaylist], dayCovers: [String: String]?,
        pretty: Bool
    ) throws -> (data: Data, contentHash: String) {
        let defaults = UserDefaults.standard.dictionaryRepresentation()
        let portableSettings = defaults.filter {
            !isSensitiveKey($0.key) && !isBackupInternalKey($0.key)
        }
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: portableSettings,
            format: .binary,
            options: 0
        )

        let payload = MoumusicBackupPayload(
            schemaVersion: currentSchema,
            exportedAt: Date(),
            settingsPlist: plistData,
            favoriteTracks: tracks,
            favoriteCollections: items,
            localPlaylists: playlists,
            dayCovers: dayCovers
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        let data = try encoder.encode(payload)

        var hasher = SHA256()
        let relevantSettings = portableSettings.filter { !isStatisticsKey($0.key) }
        if let relevantPlist = try? PropertyListSerialization.data(
            fromPropertyList: relevantSettings, format: .binary, options: 0) {
            hasher.update(data: relevantPlist)
        }
        let sectionEncoder = JSONEncoder()
        sectionEncoder.outputFormatting = [.sortedKeys]
        if let section = try? sectionEncoder.encode(tracks) { hasher.update(data: section) }
        if let section = try? sectionEncoder.encode(items) { hasher.update(data: section) }
        if let section = try? sectionEncoder.encode(playlists) { hasher.update(data: section) }
        if let dayCovers, let section = try? sectionEncoder.encode(dayCovers) {
            hasher.update(data: section)
        }
        let contentHash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (data, contentHash)
    }

    /// Cheap scheduling fingerprint (fix223 B1): hash
    /// of the backup-relevant defaults subset plus the
    /// day-covers table. Runs on the main actor from
    /// the defaults-change observer, so it stays at
    /// dictionary-filter + small-plist scale — the
    /// expensive library JSON encode only happens
    /// after this fingerprint actually moves (or on
    /// an explicit library-change schedule).
    private nonisolated static func relevantSettingsFingerprint() -> String {
        let defaults = UserDefaults.standard.dictionaryRepresentation()
        let relevant = defaults.filter {
            !isSensitiveKey($0.key) && !isBackupInternalKey($0.key)
                && !isStatisticsKey($0.key)
        }
        var hasher = SHA256()
        if let plist = try? PropertyListSerialization.data(
            fromPropertyList: relevant, format: .binary, options: 0) {
            hasher.update(data: plist)
        }
        if let dayCovers = UserDefaults.standard.data(
            forKey: "moumusic.listening.dayCovers.v1") {
            hasher.update(data: dayCovers)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Listening-statistics keys (fix223 B1): written
    /// every minute during playback (stats flush,
    /// NCBL/QQ daily ledgers, sync mirror). They are
    /// not backup triggers and stay out of the dedup
    /// fingerprint; the day-covers table is backup
    /// content and is fingerprinted separately above.
    private nonisolated static func isStatisticsKey(_ key: String) -> Bool {
        if key == "moumusic.listening.dayCovers.v1" { return false }
        return key.hasPrefix("moumusic.listening.")
            || key == "beans.playback.listeningDuration.v1"
            || key.hasPrefix("account.sync.")
            || key.hasPrefix("netease.ncblDaily")
            || key.hasPrefix("qq.reportDaily")
            || key.hasPrefix("qq.reportSession")
            || key.hasPrefix("qq.deviceQIMEI")
            || key.hasPrefix("battery.")
    }

    private func restoreSettings(from data: Data) {
        guard !data.isEmpty else { return }
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let values = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: &format
        ) as? [String: Any] else { return }

        for (key, value) in values
            where !Self.isSensitiveKey(key) && !Self.isBackupInternalKey(key) {
            UserDefaults.standard.set(value, forKey: key)
        }
    }

    private nonisolated static func isSensitiveKey(_ key: String) -> Bool {
        let lowercased = key.lowercased()
        return ["cookie", "token", "password", "credential", "secret", "session", "p12"]
            .contains { lowercased.contains($0) }
    }

    /// These values are either duplicated in the typed payload or are local
    /// caches that do not belong in iCloud KVS. In particular, the wallpaper
    /// fallback can be hundreds of KB of Base64 and would make a valid backup
    /// exceed the KVS limit even though the actual library is small.
    private nonisolated static func isBackupInternalKey(_ key: String) -> Bool {
        switch key {
        case "moumusic.favoriteCollections.v1",
             "moumusic.favoriteTracks.v1",
             "moumusic.localPlaylists.v1",
             "moumusic.backup.automaticICloud",
             "moumusic.backup.lastICloudDate",
             "moumusic.backup.payload.v1",
             "moumusic.backup.contentHash.v1",
             // 按天封面补图表由 typed 字段 dayCovers 承载
             // （fix210）：settingsPlist 不再带此键，避免
             // 恢复设置整表覆盖后与内存合并互相踩。
             "moumusic.listening.dayCovers.v1",
             "moumusic.background.data.v1",
             "moumusic.background.path.v1",
             // 自定义封面功能已删除（2026-12-17）：旧备份
             // 含此二键时恢复跳过，不复活已删功能的存量数据。
             "moumusic.customCover.entries.v1",
             "moumusic.customCover.videoSound":
            return true
        default:
            return false
        }
    }

    enum BackupError: LocalizedError {
        case unsupportedVersion

        var errorDescription: String? {
            switch self {
            case .unsupportedVersion: return "备份来自更新版本，当前版本无法恢复"
            }
        }
    }
}

extension Notification.Name {
    static let moumusicBackupDidRestore = Notification.Name("moumusic.backup.didRestore")
}
