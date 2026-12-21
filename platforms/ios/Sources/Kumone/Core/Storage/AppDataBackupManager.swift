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
    /// 自动备份最小间隔（发热治理 H25：60 秒 → 15 分钟）。
    private static let minimumBackupInterval: TimeInterval = 900

    @ObservationIgnored private var backupTask: Task<Void, Never>?
    @ObservationIgnored private var foregroundObserver: NSObjectProtocol?
    /// 后台期间排队的备份：回前台再执行（发热治理
    /// H25）。后台播放整夜不再每分钟全库编码+KVS 同步。
    @ObservationIgnored private var backupPendingWhileBackground = false

    private init() {
        automaticICloudBackup = UserDefaults.standard.object(forKey: Self.automaticKey) as? Bool ?? true
        lastBackupDate = UserDefaults.standard.object(forKey: Self.lastBackupKey) as? Date

        // 发热治理 H25：不再观察 UserDefaults 全量变更。
        // 旧实现任何 defaults 写都排备份，播放中听歌
        // 统计每 15–60 秒写一次 → 全库 JSON 编码 +
        // KVS set/synchronize 约每分钟一次，后台同样。
        // 库数据变更已有显式 scheduleAutomaticBackup
        // 调用（FavoritesStore/LocalPlaylistStore），
        // 设置类变更由回前台的过期检查与启动排程兜底。
        #if os(iOS)
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.automaticICloudBackup else { return }
                if self.backupPendingWhileBackground {
                    self.backupPendingWhileBackground = false
                    self.scheduleAutomaticBackup()
                } else if self.lastBackupDate.map({
                    Date().timeIntervalSince($0) >= Self.minimumBackupInterval
                }) ?? true {
                    self.scheduleAutomaticBackup()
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
        backupTask?.cancel()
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

    func scheduleAutomaticBackup() {
        guard automaticICloudBackup else { return }
        #if os(iOS)
        // 后台只记待办、不跑编码与 KVS 同步：回前台
        // 由 didBecomeActive 观察者补排（H25）。
        guard UIApplication.shared.applicationState != .background else {
            backupPendingWhileBackground = true
            backupTask?.cancel()
            backupTask = nil
            return
        }
        #endif
        backupTask?.cancel()
        // Minimum 15-minute interval between automatic
        // backups on top of the 0.85s debounce (H25;
        // was 60s when any defaults write could schedule
        // one). The encode itself runs off the main
        // thread (below).
        let elapsed = lastBackupDate.map { Date().timeIntervalSince($0) } ?? .infinity
        let delay = max(0.85, Self.minimumBackupInterval - elapsed)
        backupTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            await self.performICloudBackup()
        }
    }

    private func performICloudBackup() async {
        refreshAvailability()
        guard automaticICloudBackup, isICloudAvailable else { return }
        #if os(iOS)
        // 排程后转入后台的：延到回前台再备（H25）。
        guard UIApplication.shared.applicationState != .background else {
            backupPendingWhileBackground = true
            return
        }
        #endif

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
            try? Self.encodeBackupData(
                tracks: tracks, items: items, playlists: playlists,
                dayCovers: dayCovers, pretty: false)
        }.value
        let encodeMilliseconds = Int(Date().timeIntervalSince(startedAt) * 1000)
        if encodeMilliseconds >= 100 {
            DiagnosticLogStore.shared.append(
                level: .info, category: "备份",
                message: "自动备份编码耗时 \(encodeMilliseconds)ms（收藏 \(tracks.count) · 歌单 \(playlists.count)）", runCategory: .system)
        }
        guard let data = encoded else {
            statusMessage = "iCloud 自动备份失败：编码失败"
            return
        }
        guard data.count <= Self.maxKVSBytes else {
            statusMessage = "备份超过 iCloud 快速同步容量，请使用文件导出"
            return
        }

        NSUbiquitousKeyValueStore.default.set(data, forKey: Self.iCloudKey)
        NSUbiquitousKeyValueStore.default.synchronize()
        let now = Date()
        lastBackupDate = now
        UserDefaults.standard.set(now, forKey: Self.lastBackupKey)
        statusMessage = "已自动备份到 iCloud"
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
        return try encoder.encode(payload)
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
