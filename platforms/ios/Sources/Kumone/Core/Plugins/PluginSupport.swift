// PluginSupport.swift
// Cyanic 插件宿主兼容层（阶段1：低层宿主文件的最小支撑）
//
// 本文件补齐阶段1七个移植文件在 Cyanic 中缺失的外部依赖（经 orig 与
// AuqarX/Cyanic 远端 search_code 核对，2026-12-19）：
// - `JSONValue` / `PluginData`：Cyanic 构建目标内无同名类型（仅 ios-compat
//   有不相关的 DynamicJSONValue），按 Coda 0.1.7 Models/JSONValue.swift 字面移植。
// - `MusicProvider` 与 Provider* 模型 / Platform*Reference：Cyanic 无同名类型，
//   按 Coda 0.1.7 Storage/MusicProvider.swift、Platform/Models/ProviderModels.swift
//   与 PlatformReferences.swift 的相关子集移植（只含七个文件实际用到的成员与
//   PluginModels.legacyFields 依赖的扁平 Codable 键形）。
// - `CyanicIdentity` / `CyanicDirectories` / `CyanicCredentialDefaults`：
//   对应 Coda 的 CodaIdentity / CodaDirectories / ProviderCredentialDefaults，
//   命名空间改为 Cyanic（目录 Application Support/Cyanic，钥匙串 service
//   为 bundle 前缀 xiaxia.Auqarx.cyanic，与 Cyanic 现行 Logger 子系统一致；
//   旧会话的 com.moumusic.* service 不动，见 PluginStores.legacy 交接说明）。
// - `ContentDecryption`（仅歌词方案）/ `KRCDecryptor` / `LRCXTiming`：
//   按 Coda 0.1.7 Decryption/ContentDecryption.swift 与 LyricDecryption.swift
//   的歌词子集移植；QRC 解密复用 Cyanic 现行 QQMusicLyricDecoder。
// - `PluginLyricSupport`：Coda AlternativeLyricsAPI 中 PluginModels 用到的
//   三个格式辅助（instrumentalResponse / isQQInstrumental / parseKRC），
//   按 Coda 字面移植并适配 Cyanic 的 LyricParser / LyricResponse。
//
// Coda 以 AGPL-3.0 发布（Wow-CaiCai/Coda，提交 1e8deb6）；源自 Coda 的
// 部分保留该许可声明，分发时须遵守 AGPL-3.0（保留声明、源码可得）。
// Cyanic 现行等价符号直接复用、不在此重复定义：QRCLyricNormalizer、
// LyricParser、QQMusicLyricDecoder、LXScriptRuntime.url、LyricResponse。
// Data(hex:) / Data.hexString 由 PluginCrypto.swift 自带，Cyanic 无同名冲突。

import Foundation
import Security
import zlib

// MARK: - Identity, directories, credential defaults

/// All persistent plugin state is scoped to Cyanic's bundle identity.
enum CyanicIdentity {
    static let releaseBundleIdentifier = "xiaxia.Auqarx.cyanic"

    static var namespace: String { Bundle.main.bundleIdentifier ?? releaseBundleIdentifier }

    static func keychainService(_ purpose: String) -> String { namespace + "." + purpose }
}

/// The app's on-disk homes for plugin state, so every store spells the
/// `Cyanic/…` folder once: `Application Support/Cyanic/<sub>`.
enum CyanicDirectories {
    /// `~/Library/Application Support/Cyanic/<sub>`, created on first use.
    static func applicationSupport(_ sub: String? = nil) -> URL {
        directory(for: .applicationSupportDirectory, sub: sub)
    }

    /// `~/Library/Caches/Cyanic/<sub>`, created on first use.
    static func caches(_ sub: String? = nil) -> URL {
        directory(for: .cachesDirectory, sub: sub)
    }

    private static func directory(for base: FileManager.SearchPathDirectory, sub: String?) -> URL {
        var url = FileManager.default.urls(for: base, in: .userDomainMask)[0]
            .appendingPathComponent("Cyanic", isDirectory: true)
        if let sub { url.appendPathComponent(sub, isDirectory: true) }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// Saved account sessions handed to plugins live in this app's keychain
/// (service `…music-accounts`, one item per key). No cookies or tokens are
/// written to UserDefaults or logs. Mirrors Coda's ProviderCredentialDefaults.
final class CyanicCredentialDefaults {
    static let shared = CyanicCredentialDefaults()
    private let service = CyanicIdentity.keychainService("music-accounts")
    private var query: [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] }
    private(set) var lastError: OSStatus?
    // Providers repeatedly read their defaults during request signing. Ask for
    // each credential once per process, including after cancelled authorization.
    // Successful writes replace this cache so a new login takes effect at once.
    private let credentialLock = NSRecursiveLock()
    private var cachedCredentials: [String: Data] = [:]
    private var attemptedReads: Set<String> = []

    func data(forKey key: String) -> Data? {
        credentialLock.lock()
        defer { credentialLock.unlock() }
        if attemptedReads.contains(key) { return cachedCredentials[key] }
        var q = query
        q[kSecAttrAccount as String] = key
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        lastError = status == errSecSuccess ? nil : status
        let data = status == errSecSuccess ? result as? Data : nil
        attemptedReads.insert(key)
        cachedCredentials[key] = data
        return data
    }

    func dictionary(forKey key: String) -> [String: Any]? {
        guard let data = data(forKey: key) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    func string(forKey key: String) -> String? { data(forKey: key).flatMap { String(data: $0, encoding: .utf8) } }

    @discardableResult func set(_ value: Any, forKey key: String) -> Bool {
        credentialLock.lock()
        defer { credentialLock.unlock() }
        let data: Data?
        if let bytes = value as? Data { data = bytes }
        else if let text = value as? String { data = Data(text.utf8) }
        else { data = try? JSONSerialization.data(withJSONObject: value) }
        guard let data else { return false }
        // Launch re-saves sessions and accounts that did not change; a keychain
        // write is a blocking round trip to securityd on the main thread.
        if attemptedReads.contains(key), cachedCredentials[key] == data {
            lastError = nil
            return true
        }
        var q = query
        q[kSecAttrAccount as String] = key
        let attributes = [kSecValueData as String: data]
        var status = SecItemUpdate(q as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(q as CFDictionary, nil)
        }
        lastError = status == errSecSuccess ? nil : status
        if status == errSecSuccess {
            attemptedReads.insert(key)
            cachedCredentials[key] = data
        }
        return status == errSecSuccess
    }

    func removeObject(forKey key: String) {
        credentialLock.lock()
        defer { credentialLock.unlock() }
        var q = query; q[kSecAttrAccount as String] = key
        let status = SecItemDelete(q as CFDictionary)
        lastError = status == errSecSuccess || status == errSecItemNotFound ? nil : status
        if status == errSecSuccess || status == errSecItemNotFound {
            attemptedReads.insert(key)
            cachedCredentials[key] = nil
        }
    }
}

// MARK: - JSONValue

/// Any JSON value, kept as it is: a plugin's private data on a song or a
/// playlist, handed back to it unchanged.
enum JSONValue: Hashable, Sendable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value):
            if value.rounded() == value, abs(value) < 1e15 { try container.encode(Int64(value)) } else { try container.encode(value) }
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    /// From a `JSONSerialization` value; nil for anything JSON cannot hold.
    init?(any value: Any?) {
        switch value {
        case nil, is NSNull: self = .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { self = .bool(number.boolValue) } else { self = .number(number.doubleValue) }
        case let string as String: self = .string(string)
        case let array as [Any]:
            var items: [JSONValue] = []
            for item in array { guard let mapped = JSONValue(any: item) else { return nil }; items.append(mapped) }
            self = .array(items)
        case let object as [String: Any]:
            var items: [String: JSONValue] = [:]
            for (key, item) in object { guard let mapped = JSONValue(any: item) else { return nil }; items[key] = mapped }
            self = .object(items)
        default: return nil
        }
    }

    /// As a `JSONSerialization` value.
    var any: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .number(let value): return value.rounded() == value && abs(value) < 1e15 ? Int(value) as Any : value
        case .string(let value): return value
        case .array(let value): return value.map(\.any)
        case .object(let value): return value.mapValues(\.any)
        }
    }

    var string: String? {
        switch self {
        case .string(let value): return value
        case .number(let value): return value.rounded() == value ? String(Int64(value)) : String(value)
        default: return nil
        }
    }

    var object: [String: JSONValue]? { if case .object(let value) = self { value } else { nil } }
}

/// A plugin's private data on an item.
typealias PluginData = [String: JSONValue]

extension JSONValue {
    var array: [JSONValue]? { if case .array(let value) = self { value } else { nil } }
    var bool: Bool? { if case .bool(let value) = self { value } else { nil } }
    var double: Double? {
        switch self {
        case .number(let value): value
        case .string(let value): Double(value)
        default: nil
        }
    }
    var int: Int? { double.flatMap { $0.isFinite ? Int($0) : nil } }
    var isNull: Bool { self == .null }

    subscript(key: String) -> JSONValue? { object?[key] }

    /// Encodes a Swift value through JSONSerialization.
    static func from(_ value: Any?) -> JSONValue { JSONValue(any: value) ?? .null }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral {
    init(stringLiteral value: String) { self = .string(value) }
    init(integerLiteral value: Int) { self = .number(Double(value)) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    init(dictionaryLiteral elements: (String, JSONValue)...) { self = .object(Dictionary(elements, uniquingKeysWith: { $1 })) }
    init(nilLiteral: ()) { self = .null }
}

extension PluginData {
    /// Where a plugin item keeps the plugin's own id for it.
    static let handleKey = "_id"
}

// MARK: - MusicProvider

/// A music platform, by its stable id. Any installed plugin can bring one;
/// the ids below are the platforms Cyanic's data already names. Encodes as
/// its id.
struct MusicProvider: RawRepresentable, Hashable, Codable, Identifiable, Sendable, CustomStringConvertible {
    let rawValue: String

    /// Nil for an id no platform could have: empty, or outside `[a-z0-9._-]`.
    init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    private init(known rawValue: String) { self.rawValue = rawValue }

    static func isValid(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_" || $0 == "."
        }
    }

    static let netease = MusicProvider(known: "netease")
    static let qq = MusicProvider(known: "qq")
    static let kugou = MusicProvider(known: "kugou")
    static let qishui = MusicProvider(known: "qishui")
    static let bodian = MusicProvider(known: "bodian")

    /// Platforms whose saved Cyanic account session a plugin may be handed.
    /// NetEase/QQ are the original account platforms; Qishui joined as the
    /// third login platform (2026-12-31) so its plugin's declared legacy
    /// handover (`qishui.session.v1`) validates at install instead of
    /// failing with 没有可承接的旧平台 qishui. Kugou/Kuwo are search-only
    /// sources with no saved session to hand over.
    static let legacy: [MusicProvider] = [.netease, .qq, .qishui]

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let value = MusicProvider(rawValue: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid platform id \(raw)"))
        }
        self = value
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    var id: String { rawValue }
    var description: String { rawValue }
}

extension MusicProvider {
    /// LX catalogue code (`wy` / `tx` / `kg` / `kw`) for this
    /// provider, nil when Cyanic has no catalogue slot for it.
    /// Stage 3 batches map plugin platforms onto catalogue legs,
    /// cache keys and circuit-breaker legs through this (the
    /// mapping itself lives in `PluginModelBridge`).
    var lxCatalogCode: String? { PluginModelBridge.platformCode(for: rawValue) }

    /// The LX catalogue platform for this provider, when it has one.
    var lxCatalogPlatform: LXCatalogPlatform? {
        lxCatalogCode.flatMap { LXCatalogPlatform(rawValue: $0) }
    }

    /// The provider serving an LX catalogue code, when one is named.
    static func fromLXCatalogCode(_ code: String) -> MusicProvider? {
        MusicProvider(rawValue: PluginModelBridge.pluginSourceID(forPlatformCode: code))
    }

    /// The provider serving an LX catalogue platform, when one is named.
    static func fromLXCatalogPlatform(_ platform: LXCatalogPlatform) -> MusicProvider? {
        fromLXCatalogCode(platform.rawValue)
    }
}

/// 歌曲来源：发出它的平台。
typealias ProviderSongSource = MusicProvider

// MARK: - Platform references

// A song's or playlist's handles on the platform it comes from. Shared code
// keeps one reference per item instead of every platform's fields; the
// platform the reference names is the item's source.

struct QQTrackReference: Hashable, Sendable {
    /// songmid: playback URLs and lyrics.
    var mid: String?
    /// The audio file's media_mid; differs from `mid` for some songs and wins when requesting a vkey.
    var mediaMid: String?
    var albumMID: String?
    var artists: [ProviderArtist]?
}

struct KugouTrackReference: Hashable, Sendable {
    /// The file hash: playback URLs and lyrics.
    var hash: String?
    var albumAudioID: String?
    /// Account history/CSCC identifier. Search can return AlbumAudioID and
    /// MixSongID together; playback resource handles are not reporting IDs.
    var mixSongID: String?
    var albumID: String?
    var qualityHashes: [String: String]?
    /// Set for songs in the account's KuGou cloud drive.
    var cloud: KugouCloudReference?
}

struct KugouCloudReference: Hashable, Codable, Sendable {
    let ownerID: String
    let fileID: String
    let audioID: String
    let name: String
    let byteCount: Int64
}

struct QishuiTrackReference: Codable, Hashable, Sendable {
    let trackID: String
    var albumID: String? = nil
    var artists: [ProviderArtist]? = nil
}

struct QishuiPlaylistReference: Codable, Hashable, Sendable {
    let playlistID: String
    let type: Int
    var radio: QishuiRadioReference? = nil
}

struct QishuiRadioReference: Codable, Hashable, Sendable {
    let flowType: Int
    let triggerInfo: String
}

struct BodianTrackReference: Codable, Hashable, Sendable {
    let musicID: String
    var freeSign: String? = nil
    var albumID: String? = nil
    var artists: [ProviderArtist]? = nil
}

struct BodianPlaylistReference: Codable, Hashable, Sendable {
    let playlistID: String
    /// Bodian's playlist source: 4 public, 5 the account's own lists, 6 album.
    let source: Int
    /// A home-page AI playlist (个性化歌单 / 主题歌单), opened by position.
    var aiIndex: Int? = nil
    var passRecName: String? = nil
    /// A 波波排行榜 chart, whose tracks come from `service/bang/{id}/musics`.
    var isChart: Bool? = nil

    static func ai(index: Int, passRecName: String) -> Self {
        .init(playlistID: "ai:\(index):\(passRecName)", source: 0, aiIndex: index, passRecName: passRecName)
    }
}

enum PlatformTrackReference: Hashable, Sendable {
    case netease
    case qq(QQTrackReference)
    case kugou(KugouTrackReference)
    case qishui(QishuiTrackReference?)
    case bodian(BodianTrackReference?)
    /// A song of any other platform: its plugin's private data, handed back unchanged.
    case plugin(MusicProvider, PluginData)

    var source: ProviderSongSource {
        switch self {
        case .netease: .netease
        case .qq: .qq
        case .kugou: .kugou
        case .qishui: .qishui
        case .bodian: .bodian
        case .plugin(let source, _): source
        }
    }

    /// An empty reference on `source`.
    init(source: ProviderSongSource) {
        switch source {
        case .netease: self = .netease
        case .qq: self = .qq(.init())
        case .kugou: self = .kugou(.init())
        case .qishui: self = .qishui(nil)
        case .bodian: self = .bodian(nil)
        default: self = .plugin(source, [:])
        }
    }

    var pluginData: PluginData? { if case .plugin(_, let data) = self { data } else { nil } }
}

struct QQPlaylistReference: Hashable, Sendable {
    var directoryID: Int?
    var isRadio: Bool?
}

struct KugouPlaylistReference: Hashable, Sendable {
    // Cloud-list IDs belong to an account; public collection IDs identify the source.
    var globalCollectionID: String?
    var createUserID: String?
    var createListID: String?
    var createGID: String?
    /// Sent back unchanged by modify_list, which rewrites every listed field.
    var intro: String?
    var tags: String?
    var sort: Int?
}

enum PlatformPlaylistReference: Hashable, Sendable {
    case netease
    case qq(QQPlaylistReference)
    case kugou(KugouPlaylistReference)
    case qishui(QishuiPlaylistReference?)
    case bodian(BodianPlaylistReference?)
    /// A playlist of any other platform: its plugin's private data.
    case plugin(MusicProvider, PluginData)

    var source: ProviderSongSource {
        switch self {
        case .netease: .netease
        case .qq: .qq
        case .kugou: .kugou
        case .qishui: .qishui
        case .bodian: .bodian
        case .plugin(let source, _): source
        }
    }

    /// An empty reference on `source`.
    init(source: ProviderSongSource) {
        switch source {
        case .netease: self = .netease
        case .qq: self = .qq(.init())
        case .kugou: self = .kugou(.init())
        case .qishui: self = .qishui(nil)
        case .bodian: self = .bodian(nil)
        default: self = .plugin(source, [:])
        }
    }

    var pluginData: PluginData? { if case .plugin(_, let data) = self { data } else { nil } }
}

// MARK: - Provider models

struct ProviderSong: Identifiable, Hashable, Codable, Sendable {
    let id: Int
    let name: String
    let artists: String
    let album: String
    let coverURL: URL?
    let duration: TimeInterval
    /// The song's handles on its platform, which is its source.
    let reference: PlatformTrackReference
    /// 付费/VIP 标记（网易云：0 免费、1 VIP、4 付费单曲；QQ：0 免费、非 0 付费）
    let fee: Int

    /// 歌曲来源
    var source: ProviderSongSource { reference.source }
    var qq: QQTrackReference? { if case .qq(let value) = reference { value } else { nil } }
    var kugou: KugouTrackReference? { if case .kugou(let value) = reference { value } else { nil } }
    var qishui: QishuiTrackReference? { if case .qishui(let value) = reference { value } else { nil } }
    var bodian: BodianTrackReference? { if case .bodian(let value) = reference { value } else { nil } }

    /// 跨平台唯一标识（避免网易云与 QQ 音乐歌曲 id 撞车）
    var identityKey: String {
        switch reference {
        case .qq(let qq): "qq-\(qq.mid ?? String(id))"
        case .qishui(let qishui): "qishui-\(qishui?.trackID ?? String(id))"
        case .bodian(let bodian): "bodian-\(bodian?.musicID ?? String(id))"
        case .kugou: "kugou-\(id)"
        case .netease: "netease-\(id)"
        case .plugin(let source, _): "\(source.rawValue)-\(platformHandle)"
        }
    }

    init(id: Int, name: String, artists: String, album: String, coverURL: URL?, duration: TimeInterval,
         reference: PlatformTrackReference, fee: Int = 0) {
        self.id = id
        self.name = name
        self.artists = artists
        self.album = album
        self.coverURL = coverURL
        self.duration = duration
        self.reference = reference
        self.fee = fee
    }

    /// Builds the reference for `source` from the platform fields given;
    /// fields of other platforms are ignored.
    init(id: Int, name: String, artists: String, album: String, coverURL: URL?, duration: TimeInterval, source: ProviderSongSource = .netease, qqMid: String? = nil, qqMediaMid: String? = nil, qqAlbumMID: String? = nil, qqArtistReferences: [ProviderArtist]? = nil, kugouHash: String? = nil, kugouAlbumAudioId: String? = nil, kugouMixSongID: String? = nil, kugouAlbumId: String? = nil, kugouQualityHashes: [String: String]? = nil, kugouCloud: KugouCloudReference? = nil, qishui: QishuiTrackReference? = nil, bodian: BodianTrackReference? = nil, fee: Int = 0) {
        let reference: PlatformTrackReference = switch source {
        case .netease: .netease
        case .qq: .qq(.init(mid: qqMid, mediaMid: qqMediaMid, albumMID: qqAlbumMID, artists: qqArtistReferences))
        case .kugou: .kugou(.init(hash: kugouHash, albumAudioID: kugouAlbumAudioId, mixSongID: kugouMixSongID,
                                  albumID: kugouAlbumId, qualityHashes: kugouQualityHashes, cloud: kugouCloud))
        case .qishui: .qishui(qishui)
        case .bodian: .bodian(bodian)
        default: .plugin(source, [:])
        }
        self.init(id: id, name: name, artists: artists, album: album, coverURL: coverURL, duration: duration,
                  reference: reference, fee: fee)
    }

    /// The same song with another cover.
    func with(coverURL: URL?) -> ProviderSong {
        ProviderSong(id: id, name: name, artists: artists, album: album, coverURL: coverURL, duration: duration,
                     reference: reference, fee: fee)
    }

    // The flat keys older versions read and write.
    private enum CodingKeys: String, CodingKey { case id, name, artists, album, coverURL, duration, source, qqMid, qqMediaMid, qqAlbumMID, qqArtistReferences, kugouHash, kugouAlbumAudioId, kugouMixSongID, kugouAlbumId, kugouQualityHashes, kugouCloud, qishui, bodian, pluginData, fee }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(Int.self, forKey: .id),
            name: try c.decode(String.self, forKey: .name),
            artists: try c.decodeIfPresent(String.self, forKey: .artists) ?? "",
            album: try c.decodeIfPresent(String.self, forKey: .album) ?? "",
            coverURL: try c.decodeIfPresent(URL.self, forKey: .coverURL),
            duration: try c.decodeIfPresent(TimeInterval.self, forKey: .duration) ?? 0,
            source: try c.decodeIfPresent(ProviderSongSource.self, forKey: .source) ?? .netease,
            qqMid: try c.decodeIfPresent(String.self, forKey: .qqMid),
            qqMediaMid: try c.decodeIfPresent(String.self, forKey: .qqMediaMid),
            qqAlbumMID: try c.decodeIfPresent(String.self, forKey: .qqAlbumMID),
            qqArtistReferences: try c.decodeIfPresent([ProviderArtist].self, forKey: .qqArtistReferences),
            kugouHash: try c.decodeIfPresent(String.self, forKey: .kugouHash),
            kugouAlbumAudioId: try c.decodeIfPresent(String.self, forKey: .kugouAlbumAudioId),
            kugouMixSongID: try c.decodeIfPresent(String.self, forKey: .kugouMixSongID),
            kugouAlbumId: try c.decodeIfPresent(String.self, forKey: .kugouAlbumId),
            kugouQualityHashes: try c.decodeIfPresent([String: String].self, forKey: .kugouQualityHashes),
            kugouCloud: try c.decodeIfPresent(KugouCloudReference.self, forKey: .kugouCloud),
            qishui: try c.decodeIfPresent(QishuiTrackReference.self, forKey: .qishui),
            bodian: try c.decodeIfPresent(BodianTrackReference.self, forKey: .bodian),
            fee: try c.decodeIfPresent(Int.self, forKey: .fee) ?? 0)
        if case .plugin(let source, _) = reference {
            self = with(reference: .plugin(source, try c.decodeIfPresent(PluginData.self, forKey: .pluginData) ?? [:]))
        }
    }

    /// The same song with another reference.
    func with(reference: PlatformTrackReference) -> ProviderSong {
        ProviderSong(id: id, name: name, artists: artists, album: album, coverURL: coverURL, duration: duration,
                     reference: reference, fee: fee)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(artists, forKey: .artists)
        try c.encode(album, forKey: .album)
        try c.encodeIfPresent(coverURL, forKey: .coverURL)
        try c.encode(duration, forKey: .duration)
        try c.encode(source, forKey: .source)
        switch reference {
        case .netease: break
        case .qq(let qq):
            try c.encodeIfPresent(qq.mid, forKey: .qqMid)
            try c.encodeIfPresent(qq.mediaMid, forKey: .qqMediaMid)
            try c.encodeIfPresent(qq.albumMID, forKey: .qqAlbumMID)
            try c.encodeIfPresent(qq.artists, forKey: .qqArtistReferences)
        case .kugou(let kugou):
            try c.encodeIfPresent(kugou.hash, forKey: .kugouHash)
            try c.encodeIfPresent(kugou.albumAudioID, forKey: .kugouAlbumAudioId)
            try c.encodeIfPresent(kugou.mixSongID, forKey: .kugouMixSongID)
            try c.encodeIfPresent(kugou.albumID, forKey: .kugouAlbumId)
            try c.encodeIfPresent(kugou.qualityHashes, forKey: .kugouQualityHashes)
            try c.encodeIfPresent(kugou.cloud, forKey: .kugouCloud)
        case .qishui(let qishui): try c.encodeIfPresent(qishui, forKey: .qishui)
        case .bodian(let bodian): try c.encodeIfPresent(bodian, forKey: .bodian)
        case .plugin(_, let data): if !data.isEmpty { try c.encode(data, forKey: .pluginData) }
        }
        try c.encode(fee, forKey: .fee)
    }
}

extension ProviderSong {
    /// The platform's own handle for the song: the basis of its catalog ID.
    var platformHandle: String {
        func first(_ values: String?...) -> String? { values.compactMap { $0 }.first { !$0.isEmpty } }
        switch reference {
        case .netease: return String(id)
        case .qq(let qq): return first(qq.mid) ?? String(id)
        case .kugou(let kugou): return first(kugou.hash?.lowercased(), kugou.albumAudioID) ?? String(id)
        case .qishui(let qishui): return qishui?.trackID ?? String(id)
        case .bodian(let bodian): return bodian?.musicID ?? String(id)
        case .plugin(_, let data): return data[PluginData.handleKey]?.string ?? String(id)
        }
    }
}

/// 歌手搜索结果（网易云 / QQ音乐通用）
struct ProviderArtist: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let name: String
    let coverURL: URL?
    let source: ProviderSongSource
}

/// 专辑搜索结果（网易云 / QQ音乐通用）
struct ProviderAlbum: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let name: String
    let artistName: String
    let coverURL: URL?
    let source: ProviderSongSource
    var trackCount: Int?
    var releaseType: String? = nil
    var releaseDateMS: Int? = nil
}

struct ProviderPlaylist: Identifiable, Hashable, Codable, Sendable {
    /// The playlist's handles on its platform, which is its source.
    var reference: PlatformPlaylistReference
    var ownerID: String? = nil
    var isOwned: Bool? = nil
    var isSubscribed: Bool? = nil
    let id: Int
    var name: String
    var coverURL: URL?
    let trackCount: Int
    let creatorName: String
    let specialType: Int

    /// 歌单来源，非网易云歌单用对应接口加载
    var source: ProviderSongSource { reference.source }

    // Setters apply only on the playlist's own platform.
    var qq: QQPlaylistReference? {
        get { if case .qq(let value) = reference { value } else { nil } }
        set { if case .qq = reference, let newValue { reference = .qq(newValue) } }
    }
    var kugou: KugouPlaylistReference? {
        get { if case .kugou(let value) = reference { value } else { nil } }
        set { if case .kugou = reference, let newValue { reference = .kugou(newValue) } }
    }
    var qishui: QishuiPlaylistReference? {
        get { if case .qishui(let value) = reference { value } else { nil } }
        set { if case .qishui = reference { reference = .qishui(newValue) } }
    }
    var bodian: BodianPlaylistReference? {
        get { if case .bodian(let value) = reference { value } else { nil } }
        set { if case .bodian = reference { reference = .bodian(newValue) } }
    }

    init(id: Int, name: String, coverURL: URL?, trackCount: Int = 0, source: ProviderSongSource = .netease) {
        self.id = id
        self.name = name
        self.coverURL = coverURL
        self.trackCount = trackCount
        self.creatorName = ""
        self.specialType = 0
        self.reference = .init(source: source)
    }

    // The flat keys older versions read and write.
    private enum CodingKeys: String, CodingKey {
        case qqDirectoryID, isQQRadio, qishui, bodian, kugouGlobalCollectionID, kugouCreateUserID, kugouCreateListID,
             kugouCreateGID, kugouIntro, kugouTags, kugouSort, ownerID, isOwned, isSubscribed, id, name, coverURL,
             trackCount, creatorName, specialType, source, pluginData
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        coverURL = try c.decodeIfPresent(URL.self, forKey: .coverURL)
        trackCount = try c.decode(Int.self, forKey: .trackCount)
        creatorName = try c.decode(String.self, forKey: .creatorName)
        specialType = try c.decode(Int.self, forKey: .specialType)
        ownerID = try c.decodeIfPresent(String.self, forKey: .ownerID)
        isOwned = try c.decodeIfPresent(Bool.self, forKey: .isOwned)
        isSubscribed = try c.decodeIfPresent(Bool.self, forKey: .isSubscribed)
        let source = try c.decode(ProviderSongSource.self, forKey: .source)
        switch source {
        case .netease: reference = .netease
        case .qq:
            reference = .qq(.init(directoryID: try c.decodeIfPresent(Int.self, forKey: .qqDirectoryID),
                                  isRadio: try c.decodeIfPresent(Bool.self, forKey: .isQQRadio)))
        case .kugou:
            reference = .kugou(.init(
                globalCollectionID: try c.decodeIfPresent(String.self, forKey: .kugouGlobalCollectionID),
                createUserID: try c.decodeIfPresent(String.self, forKey: .kugouCreateUserID),
                createListID: try c.decodeIfPresent(String.self, forKey: .kugouCreateListID),
                createGID: try c.decodeIfPresent(String.self, forKey: .kugouCreateGID),
                intro: try c.decodeIfPresent(String.self, forKey: .kugouIntro),
                tags: try c.decodeIfPresent(String.self, forKey: .kugouTags),
                sort: try c.decodeIfPresent(Int.self, forKey: .kugouSort)))
        case .qishui: reference = .qishui(try c.decodeIfPresent(QishuiPlaylistReference.self, forKey: .qishui))
        case .bodian: reference = .bodian(try c.decodeIfPresent(BodianPlaylistReference.self, forKey: .bodian))
        default: reference = .plugin(source, try c.decodeIfPresent(PluginData.self, forKey: .pluginData) ?? [:])
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch reference {
        case .netease: break
        case .qq(let qq):
            try c.encodeIfPresent(qq.directoryID, forKey: .qqDirectoryID)
            try c.encodeIfPresent(qq.isRadio, forKey: .isQQRadio)
        case .kugou(let kugou):
            try c.encodeIfPresent(kugou.globalCollectionID, forKey: .kugouGlobalCollectionID)
            try c.encodeIfPresent(kugou.createUserID, forKey: .kugouCreateUserID)
            try c.encodeIfPresent(kugou.createListID, forKey: .kugouCreateListID)
            try c.encodeIfPresent(kugou.createGID, forKey: .kugouCreateGID)
            try c.encodeIfPresent(kugou.intro, forKey: .kugouIntro)
            try c.encodeIfPresent(kugou.tags, forKey: .kugouTags)
            try c.encodeIfPresent(kugou.sort, forKey: .kugouSort)
        case .qishui(let qishui): try c.encodeIfPresent(qishui, forKey: .qishui)
        case .bodian(let bodian): try c.encodeIfPresent(bodian, forKey: .bodian)
        case .plugin(_, let data): if !data.isEmpty { try c.encode(data, forKey: .pluginData) }
        }
        try c.encodeIfPresent(ownerID, forKey: .ownerID)
        try c.encodeIfPresent(isOwned, forKey: .isOwned)
        try c.encodeIfPresent(isSubscribed, forKey: .isSubscribed)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(coverURL, forKey: .coverURL)
        try c.encode(trackCount, forKey: .trackCount)
        try c.encode(creatorName, forKey: .creatorName)
        try c.encode(specialType, forKey: .specialType)
        try c.encode(source, forKey: .source)
    }
}

// MARK: - Lyric decryption

/// The entry for decrypting encrypted lyrics for the plugin host, and the
/// scheme list plugins read. Encrypted audio itself is decrypted by
/// Cyanic's playback chain (`CodaChainEncryptedAudio`, QMC); this seam only
/// names the schemes, as Coda's `ContentDecryption.schemes` did.
enum ContentDecryption {
    /// Encrypted audio the host can play.
    enum AudioScheme: String, CaseIterable, Sendable {
        /// QQ Music's mflac / mgg / qmc family, decrypted by the playback chain.
        case qmc
    }

    /// Encrypted lyrics the host can read.
    enum LyricScheme: String, CaseIterable, Sendable {
        /// QQ Music QRC: hex → modified triple DES → zlib.
        case qrc
        /// KuGou KRC: base64 → `krc1` → XOR → zlib.
        case krc
    }

    enum Failure: LocalizedError, Equatable {
        case unsupportedScheme(String)
        case invalidPayload(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedScheme(let scheme): return String(localized: "不支持的解密方案：\(scheme)")
            case .invalidPayload(let scheme): return String(localized: "无法解密的内容（\(scheme)）")
            }
        }
    }

    /// The lyric text of an encrypted payload.
    static func lyrics(_ scheme: LyricScheme, _ payload: String) throws -> String {
        let text: String?
        switch scheme {
        case .qrc: text = QQMusicLyricDecoder.decode(payload)
        case .krc: text = KRCDecryptor.decrypt(payload)
        }
        guard let text else { throw Failure.invalidPayload(scheme.rawValue) }
        return text
    }

    /// `lyrics(scheme, payload)` for a scheme named by a plugin.
    static func lyrics(scheme name: String, _ payload: String) throws -> String {
        guard let scheme = LyricScheme(rawValue: name) else { throw Failure.unsupportedScheme(name) }
        return try lyrics(scheme, payload)
    }

    /// The factors of a Kuwo / Bodian `lrcx` lyric, from its `[kuwo:NN]` tag.
    static func lrcxFactors(in content: String) -> Int { LRCXTiming.factors(in: content) }

    /// A word's real start and duration in a Kuwo / Bodian `lrcx` lyric.
    static func lrcxWordTiming(_ a: Int, _ b: Int, factors: Int) -> (start: Int, duration: Int)? {
        LRCXTiming.decode(a, b, factors: factors)
    }

    /// Every scheme, by kind, for `coda.decrypt.schemes()`.
    static var schemes: [String: [String]] {
        ["audio": AudioScheme.allCases.map(\.rawValue), "lyrics": LyricScheme.allCases.map(\.rawValue) + ["lrcx"]]
    }
}

/// KuGou's KRC lyric container: base64 → `krc1` magic → fixed-key XOR → zlib.
enum KRCDecryptor {
    private static let magic: [UInt8] = [0x6b, 0x72, 0x63, 0x31]
    private static let key: [UInt8] = [0x40, 0x47, 0x61, 0x77, 0x5e, 0x32, 0x74, 0x47, 0x51, 0x36, 0x31, 0x2d, 0xce, 0xd2, 0x6e, 0x69]

    /// The KRC text, or nil when `base64` is not a KRC container.
    static func decrypt(_ base64: String) -> String? {
        guard let data = Data(base64Encoded: base64), data.starts(with: magic) else { return nil }
        let compressed = data.dropFirst(4).enumerated().map { $0.element ^ key[$0.offset % key.count] }
        var output = [UInt8](repeating: 0, count: 4 * 1024 * 1024)
        var size = uLongf(output.count)
        let status = compressed.withUnsafeBufferPointer { input in
            output.withUnsafeMutableBufferPointer { out in
                uncompress(out.baseAddress!, &size, input.baseAddress!, uLong(compressed.count))
            }
        }
        guard status == Z_OK else { return nil }
        return String(bytes: output.prefix(Int(size)), encoding: .utf8)
    }
}

/// Kuwo / Bodian `lrcx` word timing: each word's `<a,b>` pair is obfuscated
/// with factors stored as an octal `[kuwo:NN]` tag:
/// start = |a+b|/(2·s), duration = |a−b|/(2·d).
enum LRCXTiming {
    /// The factors of a lyric, from its `[kuwo:NN]` tag (11 when absent).
    static func factors(in content: String) -> Int {
        content.firstMatch(of: #/\[kuwo:([0-7]+)\]/#).flatMap { Int($0.output.1, radix: 8) } ?? 11
    }

    static func decode(_ a: Int, _ b: Int, factors: Int) -> (start: Int, duration: Int)? {
        let startFactor = factors / 10, durationFactor = factors % 10
        guard startFactor != 0, durationFactor != 0 else { return nil }
        return (abs((a + b) / (2 * startFactor)), abs((a - b) / (2 * durationFactor)))
    }

    static func lyricResponse(_ content: String) -> LyricResponse {
        let factors = factors(in: content)
        var lrc: [String] = [], translation: [String] = [], yrc: [String] = []
        var seenTimes = Set<Int>()
        var wordTiming = true
        for raw in content.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let head = line.firstMatch(of: #/^\[(\d+):(\d+(?:\.\d+)?)\]/#),
                  let minutes = Int(head.output.1), let seconds = Double(head.output.2) else { continue }
            let start = minutes * 60_000 + Int((seconds * 1000).rounded())
            let body = String(line[head.range.upperBound...])
            let words = body.matches(of: #/<(-?\d+),(-?\d+)>([^<]*)/#)
            let plain = words.isEmpty ? body : words.map { String($0.output.3) }.joined()
            let stamp = String(line[head.range])
            // A repeated timestamp carries that line's translation.
            if !seenTimes.insert(start).inserted {
                if !plain.trimmingCharacters(in: .whitespaces).isEmpty { translation.append(stamp + plain) }
                continue
            }
            lrc.append(stamp + plain)
            guard wordTiming, !words.isEmpty else { if words.isEmpty && !plain.isEmpty { wordTiming = false }; continue }
            var timed: [String] = []
            var end = start
            for word in words {
                guard let a = Int(word.output.1), let b = Int(word.output.2),
                      let timing = decode(a, b, factors: factors) else { wordTiming = false; break }
                timed.append("(\(start + timing.start),\(timing.duration),0)\(word.output.3)")
                end = max(end, start + timing.start + timing.duration)
            }
            if wordTiming, !timed.isEmpty { yrc.append("[\(start),\(end - start)]\(timed.joined())") }
        }
        let text = lrc.joined(separator: "\n")
        let empty = LyricParser.parseLRC(text).allSatisfy { $0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        return LyricResponse(lrc: .init(lyric: text), tlyric: translation.isEmpty ? nil : .init(lyric: translation.joined(separator: "\n")),
                             romalrc: nil, yrc: wordTiming && !yrc.isEmpty ? .init(lyric: yrc.joined(separator: "\n")) : nil,
                             ytlrc: nil, yromalrc: nil, lyricUser: nil, transUser: nil, nolyric: empty, uncollected: nil,
                             pureMusic: nil)
    }
}

// MARK: - Plugin lyric format helpers

/// The lyric format helpers `PluginModels` needs, from Coda's
/// AlternativeLyricsAPI format section, adapted to Cyanic's lyric model.
enum PluginLyricSupport {
    enum Failure: LocalizedError, Equatable {
        case noMatch
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .noMatch: return String(localized: "未找到匹配歌词")
            case .invalidResponse: return String(localized: "歌词响应无效")
            }
        }
    }

    static func response(lrc: String, translation: String? = nil, yrc: String? = nil) throws -> LyricResponse {
        guard !LyricParser.parseLRC(lrc).isEmpty else { throw Failure.noMatch }
        return LyricResponse(lrc: .init(lyric: lrc), tlyric: translation.map { .init(lyric: $0) },
                             romalrc: nil, yrc: yrc.map { .init(lyric: $0) }, ytlrc: nil, yromalrc: nil,
                             lyricUser: nil, transUser: nil, nolyric: nil, uncollected: nil, pureMusic: nil)
    }

    /// The shared instrumental marker, for platforms that flag instrumentals
    /// outside the lyric text or in their own wording (QQ Music).
    static func instrumentalResponse() -> LyricResponse {
        LyricResponse(lrc: .init(lyric: "[00:00.00]纯音乐，请欣赏"), tlyric: nil, romalrc: nil, yrc: nil,
                      ytlrc: nil, yromalrc: nil, lyricUser: nil, transUser: nil, nolyric: nil, uncollected: nil,
                      pureMusic: true)
    }

    static func isQQInstrumental(_ lyric: String) -> Bool {
        let lines = lyric.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return lines.count <= 10 && lines.contains { $0.contains("没有填词的纯音乐") || $0.contains("纯音乐，请欣赏") }
    }

    static func parseKRC(_ text: String) throws -> LyricResponse {
        let translations = krcTranslations(text)
        var lrc: [String] = [], yrc: [String] = [], translatedLRC: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\u{feff}", with: "")
            guard let head = line.firstMatch(of: #/^\[(\d+),(\d+)\]/#), let start = Int(head.output.1) else { continue }
            let words = line.matches(of: #/<(\d+),(\d+),\d+>(.*?)(?=<\d+,\d+,\d+>|$)/#)
            guard !words.isEmpty else { continue }
            let plain = words.map { String($0.output.3) }.joined()
            let timestamp = String(format: "[%02d:%02d.%03d]", start / 60000, start / 1000 % 60, start % 1000)
            // KRC translations align by lyric-line index, including empty or
            // “//” placeholders. Never compact them before matching timestamps.
            let lineIndex = lrc.count
            if lineIndex < translations.count,
               let translation = translations[lineIndex], !translation.isEmpty, translation != "//" {
                translatedLRC.append(timestamp + translation)
            }
            lrc.append(timestamp + plain)
            let timed = words.compactMap { word -> String? in
                guard let offset = Int(word.output.1), offset <= Int.max - start else { return nil }
                return "(\(start + offset),\(word.output.2),0)\(word.output.3)"
            }
            guard timed.count == words.count else { continue }
            yrc.append("[\(start),\(head.output.2)]\(timed.joined())")
        }
        return try response(lrc: lrc.joined(separator: "\n"),
                            translation: translatedLRC.isEmpty ? nil : translatedLRC.joined(separator: "\n"),
                            yrc: yrc.joined(separator: "\n"))
    }

    private static func krcTranslations(_ text: String) -> [String?] {
        guard let tag = text.range(of: "[language:"),
              let end = text[tag.upperBound...].firstIndex(of: "]"),
              let data = Data(base64Encoded: String(text[tag.upperBound..<end])),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]],
              // Type 0 contains pronunciation; type 1 contains translations.
              let translation = content.first(where: { ($0["type"] as? Int) == 1 }),
              let rows = translation["lyricContent"] as? [Any] else { return [] }
        return rows.map { row in
            ((row as? [Any])?.first as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

extension LyricResponse {
    /// The same response with another translation track. Cyanic's
    /// `LyricResponse` fields are immutable, so callers rebuild instead of
    /// assigning `tlyric` as Coda's mutable model allowed.
    func replacingTlyric(_ lyric: String) -> LyricResponse {
        LyricResponse(lrc: lrc, tlyric: .init(lyric: lyric), romalrc: romalrc, yrc: yrc,
                      ytlrc: ytlrc, yromalrc: yromalrc, lyricUser: lyricUser, transUser: transUser,
                      nolyric: nolyric, uncollected: uncollected, pureMusic: pureMusic)
    }
}
