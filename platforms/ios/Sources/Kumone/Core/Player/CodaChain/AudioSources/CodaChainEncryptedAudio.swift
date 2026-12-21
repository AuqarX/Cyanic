#if os(iOS)
import CryptoKit
import Foundation

// Ported from Coda 0.1.7 `EncryptedAudio.swift` (Wow-CaiCai/Coda,
// AGPL-3.0; see COPYING in the Coda repository). Cyanic deleted
// the Qishui platform's account and catalogue code, but the
// decryption layer stays whole, as in Coda: an LX script may
// hand back a Qishui MP4 whose `spade_a` rides in the address
// fragment, and it is decrypted like any other scheme
// (`CodaChainQishuiAudio`). Playback prepares streams for
// on-the-fly decryption (`prepareForPlayback`); a whole-file
// decrypted copy is the fallback, kept for replays, three at
// most.

/// Encrypted audio files: those a source gives (QQ Music's
/// mflac/mgg, Qishui's encrypted MP4). The key travels with the
/// address in its fragment (`#coda-ekey=…`, `#coda-spade=…`),
/// which is never sent to the server: the script's own `ekey`,
/// an `ekey` in the address, a key at the end of the file, or
/// the one QQ Music gives for the file's name; for Qishui, the
/// script's `spade_a`.
enum CodaChainEncryptedAudio {
    static let fragmentName = "coda-ekey"
    static let qishuiFragmentName = "coda-spade"

    static let encryptedExtensions: Set<String> = [
        "mflac", "mflac0", "mflac1", "mgg", "mgg0", "mgg1", "mggl", "mmp4",
    ]

    enum Failure: LocalizedError {
        case noKey

        var errorDescription: String? {
            "返回的是加密文件，未能取得解密密钥"
        }
    }

    /// Encrypted audio schemes an address can carry a key for
    /// (Coda `ContentDecryption.AudioScheme`).
    enum Scheme: String, CaseIterable, Sendable {
        case qmc
        case qishui
    }

    static func key(in url: URL) -> String? { fragment(fragmentName, in: url) }

    /// Qishui's `spade_a`, from which its AES key is derived.
    static func qishuiKey(in url: URL) -> String? { fragment(qishuiFragmentName, in: url) }

    /// The scheme an address carries a key for, if any.
    static func scheme(of url: URL) -> Scheme? {
        if key(in: url) != nil { return .qmc }
        if qishuiKey(in: url) != nil { return .qishui }
        return nil
    }

    /// Whether the address carries a key, so plays from a decrypted copy.
    static func isEncrypted(_ url: URL) -> Bool { key(in: url) != nil || qishuiKey(in: url) != nil }

    /// Whether playing this address requires downloading and
    /// decrypting the whole file upfront. Both QMC and
    /// fast-start Qishui streams decrypt on the fly
    /// (non-fast-start Qishui falls back inside
    /// `prepareForPlayback`).
    static func requiresWholeFileDecryption(_ url: URL) -> Bool { false }

    static func looksEncrypted(_ url: URL) -> Bool {
        encryptedExtensions.contains(url.pathExtension.lowercased())
    }

    private static func fragment(_ name: String, in url: URL) -> String? {
        guard let fragment = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .percentEncodedFragment,
              fragment.hasPrefix(name + "=") else { return nil }
        return String(fragment.dropFirst(name.count + 1)).removingPercentEncoding
    }

    /// The address the server sees (fragment stripped).
    static func remote(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.fragment != nil else { return url }
        components.fragment = nil
        return components.url ?? url
    }

    static func carrying(_ key: String, _ url: URL, fragment name: String = fragmentName) -> URL {
        guard var components = URLComponents(url: remote(url), resolvingAgainstBaseURL: false)
        else { return url }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        components.percentEncodedFragment =
            name + "=" + (key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key)
        return components.url ?? url
    }

    /// `url` carrying `key` for `scheme`, for playback and
    /// downloads to decrypt later (Coda `ContentDecryption.carrying`).
    static func carrying(_ scheme: Scheme, key: String, _ url: URL) -> URL {
        switch scheme {
        case .qmc: return carrying(key, url)
        case .qishui: return carrying(key, url, fragment: qishuiFragmentName)
        }
    }

    static func downloadHeaders(for url: URL) -> [String: String] {
        guard let host = url.host?.lowercased(),
              host.contains("qq.com") || host.contains("qqmusic") else { return [:] }
        return ["Referer": "https://y.qq.com/", "Origin": "https://y.qq.com"]
    }

    // MARK: - Finding the key

    /// The address with its key, when it is an encrypted file;
    /// nil when it is not one, or when it is Qishui's, whose
    /// header is not encrypted (its key is checked here); throws
    /// when it is one whose key cannot be found.
    static func keyed(_ url: URL) async throws
        -> (url: URL, decryptor: CodaChainQMCDecryptor)? {
        if let spade = qishuiKey(in: url), !spade.isEmpty {
            _ = try CodaChainQishuiAudio.key(from: spade)
            return nil
        }
        if let key = key(in: url), !key.isEmpty {
            return (url, try CodaChainQMCDecryptor(ekey: key))
        }
        let plainURL = remote(url)
        if let key = URLComponents(url: plainURL, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name.lowercased() == "ekey" })?.value, !key.isEmpty {
            return (carrying(key, plainURL), try CodaChainQMCDecryptor(ekey: key))
        }
        guard key(in: url) != nil || looksEncrypted(plainURL) else { return nil }
        var found = await embeddedKey(plainURL)
        if found == nil { found = await qqKey(for: plainURL) }
        if let key = found {
            return (carrying(key, plainURL), try CodaChainQMCDecryptor(ekey: key))
        }
        CodaChainPlaybackDiagnostics.note("    encrypted .\(plainURL.pathExtension) from \(plainURL.host ?? "?"): no key")
        throw Failure.noKey
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 8
        return URLSession(configuration: configuration)
    }()

    private static func embeddedKey(_ url: URL) async -> String? {
        var request = URLRequest(url: url)
        request.setValue("bytes=-1024", forHTTPHeaderField: "Range")
        request.setValue(LXQualityToken.lxUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 206,
              let total = http.value(forHTTPHeaderField: "Content-Range")?
                .split(separator: "/").last.flatMap({ Int($0) })
        else { return nil }
        return CodaChainQMCDecryptor.embeddedKey(tail: [UInt8](data), fileSize: total)?.ekey
    }

    /// QQ Music hands out the key of a file by its name, without
    /// an account, as LX Music scripts ask for it.
    private static func qqKey(for url: URL) async -> String? {
        let name = url.lastPathComponent
        guard name.count > 4,
              url.host?.contains("qq.com") == true || url.host?.contains("qqmusic") == true
        else { return nil }
        let mid = String(name.dropFirst(4).split(separator: ".").first ?? "")
        let body: [String: Any] = [
            "comm": ["ct": 19, "cv": 0,
                     "guid": String(Int.random(in: 1_000_000_000...9_999_999_999)),
                     "tmeAppID": "qqmusic"],
            "ekey": ["module": "music.vkey.GetEVkey", "method": "GetEkey",
                     "param": ["finfo": [["filename": name, "mid": mid]]]],
        ]
        var request = URLRequest(url: URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!)
        request.httpMethod = "POST"
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        guard let (data, _) = try? await session.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = (json["ekey"] as? [String: Any])?["data"] as? [String: Any],
              let items = payload["ekeyinfo"] as? [[String: Any]],
              let key = items.first?["ekey"] as? String, !key.isEmpty else { return nil }
        return key
    }

    // MARK: - Playing

    private static var directory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let url = base.appendingPathComponent("CodaChainDecryptedPlayback", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Whether a local file is one of this layer's decrypted
    /// copies (as opposed to a download or a cache entry): the
    /// cache copies those in for keeps, since this directory
    /// prunes to `kept` on its own schedule.
    static func isDecryptedCopy(_ url: URL) -> Bool {
        url.isFileURL
            && url.deletingLastPathComponent().standardizedFileURL
                == directory.standardizedFileURL
    }

    private static let kept = 3
    /// 件数之外的字节上限（fix199）：母带级 FLAC 单首
    /// 可达 200MB，只按件数保留时三首即可占 600MB；
    /// 字节上限与件数上限同时生效，先到者为准。
    private static let maxKeptBytes: Int64 = 300 * 1024 * 1024

    struct QishuiStreamContext: Sendable {
        let decryptor: CodaChainQishuiAudio.StreamDecryptor
        let initialData: Data
    }

    private final class QishuiStreamCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(key: String, context: QishuiStreamContext)] = []
        private let capacity = 8

        func get(_ key: String) -> QishuiStreamContext? {
            lock.lock()
            defer { lock.unlock() }
            guard let idx = entries.firstIndex(where: { $0.key == key }) else { return nil }
            let item = entries.remove(at: idx)
            entries.append(item)
            return item.context
        }

        func set(_ key: String, context: QishuiStreamContext) {
            lock.lock()
            defer { lock.unlock() }
            entries.removeAll { $0.key == key }
            entries.append((key, context))
            if entries.count > capacity {
                entries.removeFirst(entries.count - capacity)
            }
        }
    }

    private static let qishuiStreamCache = QishuiStreamCache()

    private static func cacheIdentity(remote: URL, key: String) -> String {
        SHA256.hash(data: Data((remote.host ?? "").utf8) + Data(remote.path.utf8) + Data(key.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Synchronously retrieves a prepared Qishui streaming decryptor from the in-memory cache.
    static func cachedQishuiStream(for url: URL) -> QishuiStreamContext? {
        guard let spade = qishuiKey(in: url), !spade.isEmpty else { return nil }
        return qishuiStreamCache.get(cacheIdentity(remote: remote(url), key: spade))
    }

    /// Returns a prepared Qishui streaming decryptor (fetching `ftyp` + `moov` if not yet cached).
    static func resolveQishuiStream(for url: URL) async -> QishuiStreamContext? {
        guard let spade = qishuiKey(in: url), !spade.isEmpty,
              let key = try? CodaChainQishuiAudio.key(from: spade) else { return nil }
        let plainURL = remote(url)
        let id = cacheIdentity(remote: plainURL, key: spade)
        if let cached = qishuiStreamCache.get(id) { return cached }
        guard let header = await CodaChainQishuiAudio.fetchStreamHeader(plainURL, session: session, agent: LXQualityToken.lxUserAgent),
              let decryptor = try? CodaChainQishuiAudio.StreamDecryptor(header: header, key: key) else { return nil }
        let context = QishuiStreamContext(decryptor: decryptor, initialData: header.data)
        qishuiStreamCache.set(id, context: context)
        return context
    }

    /// The `ftyp` + `moov` of Qishui's encrypted MP4 (not encrypted), for its
    /// lossless tier and channel count; nil for any other address.
    static func qishuiHeader(_ url: URL) async -> Data? {
        guard scheme(of: url) == .qishui else { return nil }
        return await CodaChainQishuiAudio.fetchHeader(remote(url), session: session, agent: LXQualityToken.lxUserAgent)
    }

    /// Prepares an encrypted stream for playback:
    /// - QMC streams (`.mflac`/`.mgg`) verify the key against the first 4 KB and decrypt on the fly.
    /// - Qishui fast-start MP4 streams fetch only `ftyp` + `moov`, build the AES-CTR sample table,
    ///   and decrypt on the fly (falling back to whole-file download if non-fast-start).
    static func prepareForPlayback(_ url: URL) async throws -> URL {
        if let spade = qishuiKey(in: url), !spade.isEmpty {
            _ = try CodaChainQishuiAudio.key(from: spade)
            let plainURL = remote(url)
            let identity = cacheIdentity(remote: plainURL, key: spade)
            if let existing = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
                .first(where: { $0.deletingPathExtension().lastPathComponent == identity }) {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: existing.path)
                return existing
            }
            if await resolveQishuiStream(for: url) != nil {
                CodaChainPlaybackDiagnostics.note("    streaming qishui mp4 from \(plainURL.host ?? "?")")
                return url
            }
            CodaChainPlaybackDiagnostics.note("    qishui stream probe fell back to whole-file download (\(plainURL.host ?? "?"))")
            return try await playable(url)
        }
        guard key(in: url) != nil || looksEncrypted(remote(url)) else { return url }
        guard let resolved = try await keyed(url), let ekey = key(in: resolved.url), !ekey.isEmpty else {
            throw Failure.noKey
        }
        let plainURL = remote(resolved.url)
        let identity = cacheIdentity(remote: plainURL, key: ekey)
        if let existing = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
            .first(where: { $0.deletingPathExtension().lastPathComponent == identity }) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: existing.path)
            return existing
        }
        if let header = await probeQMCStart(plainURL, decryptor: resolved.decryptor) {
            guard CodaChainAudioContainer.sniff(header) != nil else {
                CodaChainPlaybackDiagnostics.note("    qmc stream probe \(plainURL.host ?? "?"): decrypted head=\(CodaChainAudioContainer.hex(header)) not audio")
                throw AudioSourceMiss.noStream("解密后仍不是音频文件，密钥可能不对")
            }
        }
        CodaChainPlaybackDiagnostics.note("    streaming .\(plainURL.pathExtension) from \(plainURL.host ?? "?")")
        return resolved.url
    }

    /// Fetches and decrypts the first 4 KB of a QMC stream for container/format inspection.
    static func probeQMCStart(_ url: URL, decryptor: CodaChainQMCDecryptor) async -> Data? {
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.setValue("bytes=0-4095", forHTTPHeaderField: "Range")
        request.setValue(LXQualityToken.lxUserAgent, forHTTPHeaderField: "User-Agent")
        for (field, value) in downloadHeaders(for: url) { request.setValue(value, forHTTPHeaderField: field) }
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              !data.isEmpty else { return nil }
        return decryptor.decrypt(data, offset: 0)
    }

    /// File-decrypt chunk size: one 256 KB buffer is read,
    /// decrypted in place, and written out, so the decrypt
    /// peak is one chunk regardless of file size. The
    /// keystream depends only on each byte's absolute file
    /// offset (the RC4 path re-aligns to its 5120-byte
    /// segments internally), so the chunk size needs no
    /// segment alignment and any size decrypts identically.
    private static let decryptChunkSize = 256 * 1024

    /// A playable address for one a custom source gave: an encrypted file is
    /// downloaded whole and decrypted to a local file (kept for replays);
    /// anything else is returned as it is.
    static func playable(_ url: URL) async throws -> URL {
        let lock: Lock
        let key: String
        if let ekey = self.key(in: url), !ekey.isEmpty {
            (lock, key) = (.qmc(try CodaChainQMCDecryptor(ekey: ekey)), ekey)
        } else if let spade = qishuiKey(in: url), !spade.isEmpty {
            (lock, key) = (.qishui(try CodaChainQishuiAudio.key(from: spade)), spade)
        } else if self.key(in: url) != nil || looksEncrypted(remote(url)) {
            guard let resolved = try await keyed(url), let found = self.key(in: resolved.url), !found.isEmpty else {
                throw Failure.noKey
            }
            (lock, key) = (.qmc(resolved.decryptor), found)
        } else {
            return url
        }
        let remote = remote(url)
        let identity = SHA256.hash(data: Data((remote.host ?? "").utf8) + Data(remote.path.utf8) + Data(key.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let manager = FileManager.default
        if let existing = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
            .first(where: { $0.deletingPathExtension().lastPathComponent == identity }) {
            try? manager.setAttributes([.modificationDate: Date()], ofItemAtPath: existing.path)
            prune(keepCount: kept)
            return existing
        }
        CodaChainPlaybackDiagnostics.note("    decrypting .\(remote.pathExtension) from \(remote.host ?? "?")")
        let download = try await downloadWhole(remote)
        defer { try? manager.removeItem(at: download) }
        try Task.checkCancellation()
        let staging = directory.appendingPathComponent(UUID().uuidString)
        let decrypt = Task.detached(priority: .userInitiated) { try lock.decryptFile(download, to: staging) }
        let container = try await withTaskCancellationHandler { try await decrypt.value } onCancel: { decrypt.cancel() }
        prune()
        let destination = directory.appendingPathComponent(identity).appendingPathExtension(container.fileExtension)
        try? manager.removeItem(at: destination)
        try manager.moveItem(at: staging, to: destination)
        return destination
    }

    /// A decryption ready to run over a whole downloaded file
    /// (Coda `EncryptedAudio.Lock`).
    enum Lock: Sendable {
        case qmc(CodaChainQMCDecryptor)
        /// Qishui's AES key; its files are MP4 with encrypted samples.
        case qishui(Data)

        init?(url: URL) throws {
            if let ekey = CodaChainEncryptedAudio.key(in: url) { self = .qmc(try CodaChainQMCDecryptor(ekey: ekey)) }
            else if let spade = CodaChainEncryptedAudio.qishuiKey(in: url) { self = .qishui(try CodaChainQishuiAudio.key(from: spade)) }
            else { return nil }
        }

        /// - Parameter keepsTrailer: see `CodaChainEncryptedAudio.decryptFile`.
        func decryptFile(_ source: URL, to destination: URL, keepsTrailer: Bool = false) throws -> CodaChainAudioContainer {
            switch self {
            case .qmc(let decryptor):
                return try CodaChainEncryptedAudio.decryptFile(source, to: destination, decryptor: decryptor, keepsTrailer: keepsTrailer)
            case .qishui(let key):
                try CodaChainQishuiAudio.decryptFile(source, to: destination, key: key)
                return .m4a
            }
        }
    }

    /// The decryption for an address that carries a key; nil
    /// when it carries none (Coda `ContentDecryption.fileLock`).
    static func fileLock(for url: URL) throws -> Lock? { try Lock(url: url) }

    /// The whole file, in four parts at once when it is large (a master-tier
    /// FLAC runs to 200 MB), else, or when the server refuses ranges, in one.
    private static func downloadWhole(_ url: URL) async throws -> URL {
        let agent = LXQualityToken.lxUserAgent
        let headers = downloadHeaders(for: url)
        var probe = URLRequest(url: url, timeoutInterval: 8)
        probe.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        probe.setValue(agent, forHTTPHeaderField: "User-Agent")
        for (field, value) in headers { probe.setValue(value, forHTTPHeaderField: field) }
        if let (_, response) = try? await session.data(for: probe), let http = response as? HTTPURLResponse, http.statusCode == 206,
           let size = http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap({ Int($0) }),
           size >= CodaChainQishuiAudio.parallelDownloadThreshold,
           let file = try await CodaChainQishuiAudio.parallelDownload(url, size: size, session: .shared, agent: agent,
                                                                        followsRedirects: true, headers: headers) {
            return file
        }
        var request = URLRequest(url: url)
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        let (download, response) = try await URLSession.shared.download(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: download)
            throw CodaChainWholeFileDownload.Failure.status(http.statusCode)
        }
        return download
    }

    /// Decrypts in chunks; a key at the end of the file is left
    /// out unless `keepsTrailer` (downloads keep the file size
    /// their size check expects; players ignore trailer bytes).
    /// A failure or cancellation removes the partial
    /// destination, so neither the playback cache nor a
    /// download ever keeps a truncated copy.
    static func decryptFile(_ source: URL, to destination: URL,
                            decryptor: CodaChainQMCDecryptor,
                            keepsTrailer: Bool = false) throws -> CodaChainAudioContainer {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard let size = Int(exactly: try input.seekToEnd()) else {
            throw AudioSourceMiss.noStream("加密文件过大，无法解密")
        }
        try input.seek(toOffset: UInt64(max(0, size - 1024)))
        let tail = [UInt8](try input.readToEnd() ?? Data())
        let audioSize = keepsTrailer
            ? size
            : CodaChainQMCDecryptor.embeddedKey(tail: tail, fileSize: size)?.audioSize ?? size
        try input.seek(toOffset: 0)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        do {
            let output = try FileHandle(forWritingTo: destination)
            defer { try? output.close() }
            var offset = 0
            var container: CodaChainAudioContainer?
            while offset < audioSize {
                try Task.checkCancellation()
                let count = min(Self.decryptChunkSize, audioSize - offset)
                guard var chunk = try input.read(upToCount: count), !chunk.isEmpty else { break }
                decryptor.decryptInPlace(&chunk, offset: offset)
                if offset == 0 {
                    container = CodaChainAudioContainer.sniff(Data(chunk.prefix(64)))
                    guard container != nil else {
                        throw AudioSourceMiss.noStream("解密后仍不是音频文件，密钥可能不对")
                    }
                }
                try output.write(contentsOf: chunk)
                offset += chunk.count
            }
            guard let container else { throw AudioSourceMiss.noStream("加密文件为空") }
            return container
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    /// 启动维护入口（CacheMaintenance 调用）。
    static func pruneForMaintenance() { prune(keepCount: kept) }

    /// Keeps the newest `keepCount` finished copies within
    /// the byte budget. The miss path prunes to `kept - 1`
    /// to leave room for the file about to land; hits and
    /// maintenance keep the full `kept`.
    private static func prune(keepCount: Int = kept - 1) {
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])
        else { return }
        let now = Date()
        var finished: [(url: URL, modified: Date, size: Int64)] = []
        for file in files {
            let values = try? file.resourceValues(
                forKeys: [.contentModificationDateKey, .fileSizeKey])
            let modified = values?.contentModificationDate ?? .distantPast
            if file.pathExtension.isEmpty {
                // Decrypt staging (UUID names, no extension):
                // owned by an in-flight decrypt for seconds.
                // The old prune filtered these out entirely,
                // so a killed process left full-size orphans
                // behind forever; anything older than an hour
                // is one of those orphans.
                if modified < now.addingTimeInterval(-3600) {
                    try? manager.removeItem(at: file)
                }
                continue
            }
            finished.append((file, modified, Int64(values?.fileSize ?? 0)))
        }
        finished.sort { $0.modified > $1.modified }
        var keptBytes: Int64 = 0
        for (index, entry) in finished.enumerated() {
            // The newest copy always survives: on the hit
            // path it is the file about to be played.
            if index == 0 || (index < keepCount && keptBytes + entry.size <= maxKeptBytes) {
                keptBytes += entry.size
            } else {
                try? manager.removeItem(at: entry.url)
            }
        }
    }
}
#endif
