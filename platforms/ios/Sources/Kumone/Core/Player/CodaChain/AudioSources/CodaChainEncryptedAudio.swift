#if os(iOS)
import CryptoKit
import Foundation

// Ported from Coda 0.1.7 `EncryptedAudio.swift` (Wow-CaiCai/Coda,
// AGPL-3.0; see COPYING in the Coda repository), QMC subset only:
// Cyanic deleted the Qishui platform, so `spade` streams are
// refused outright instead of decrypted. Cyanic's engine has no
// streaming-decrypt hook, so `playable` always lands a whole-file
// decrypted copy (Coda streams QMC on the fly); the copy is kept
// for replays, three at most.

/// Tencent Music encrypted audio (QQ Music mflac/mgg): the key
/// travels in the address fragment (`#coda-ekey=…`, never sent to
/// the server), in an `ekey` query item, at the end of the file,
/// or from QQ Music by file name.
enum CodaChainEncryptedAudio {
    static let fragmentName = "coda-ekey"
    static let qishuiFragmentName = "coda-spade"

    static let encryptedExtensions: Set<String> = [
        "mflac", "mflac0", "mflac1", "mgg", "mgg0", "mgg1", "mggl", "mmp4",
    ]

    enum Failure: LocalizedError {
        case noKey
        case spadeUnsupported

        var errorDescription: String? {
            switch self {
            case .noKey: return "返回的是加密文件，未能取得解密密钥"
            case .spadeUnsupported: return "返回的是汽水加密流，当前链路不支持"
            }
        }
    }

    static func key(in url: URL) -> String? { fragment(fragmentName, in: url) }

    static func spadeKey(in url: URL) -> String? { fragment(qishuiFragmentName, in: url) }

    /// Whether the address carries a QMC key.
    static func isEncrypted(_ url: URL) -> Bool { key(in: url) != nil }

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

    static func carrying(_ key: String, _ url: URL) -> URL {
        guard var components = URLComponents(url: remote(url), resolvingAgainstBaseURL: false)
        else { return url }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        components.percentEncodedFragment =
            fragmentName + "=" + (key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key)
        return components.url ?? url
    }

    static func downloadHeaders(for url: URL) -> [String: String] {
        guard let host = url.host?.lowercased(),
              host.contains("qq.com") || host.contains("qqmusic") else { return [:] }
        return ["Referer": "https://y.qq.com/", "Origin": "https://y.qq.com"]
    }

    // MARK: - Finding the key

    /// The address with its key and a ready decryptor, when the
    /// file is QMC-encrypted; nil when it is not encrypted at
    /// all; throws when it is encrypted but no key can be found,
    /// or when it is a Qishui spade stream.
    static func keyed(_ url: URL) async throws
        -> (url: URL, decryptor: CodaChainQMCDecryptor)? {
        if let spade = spadeKey(in: url), !spade.isEmpty {
            throw Failure.spadeUnsupported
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

    private static let kept = 3

    /// File-decrypt chunk size: one 256 KB buffer is read,
    /// decrypted in place, and written out, so the decrypt
    /// peak is one chunk regardless of file size. The
    /// keystream depends only on each byte's absolute file
    /// offset (the RC4 path re-aligns to its 5120-byte
    /// segments internally), so the chunk size needs no
    /// segment alignment and any size decrypts identically.
    private static let decryptChunkSize = 256 * 1024

    /// A playable address: an encrypted file is downloaded whole
    /// and decrypted to a local file (kept for replays); anything
    /// else is returned as it is.
    static func playable(_ url: URL) async throws -> URL {
        guard let resolved = try await keyed(url) else { return url }
        guard let ekey = key(in: resolved.url), !ekey.isEmpty else {
            throw Failure.noKey
        }
        let plainURL = remote(resolved.url)
        let identity = SHA256.hash(
            data: Data((plainURL.host ?? "").utf8) + Data(plainURL.path.utf8) + Data(ekey.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let manager = FileManager.default
        if let existing = (try? manager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil))?
            .first(where: { $0.deletingPathExtension().lastPathComponent == identity }) {
            try? manager.setAttributes(
                [.modificationDate: Date()], ofItemAtPath: existing.path)
            return existing
        }
        let download = try await downloadWhole(plainURL)
        defer { try? manager.removeItem(at: download) }
        try Task.checkCancellation()
        let staging = directory.appendingPathComponent(UUID().uuidString)
        let decryptor = resolved.decryptor
        let decrypt = Task.detached(priority: .userInitiated) {
            try decryptFile(download, to: staging, decryptor: decryptor)
        }
        let container = try await withTaskCancellationHandler {
            try await decrypt.value
        } onCancel: {
            decrypt.cancel()
        }
        prune()
        let destination = directory.appendingPathComponent(identity)
            .appendingPathExtension(container.fileExtension)
        try? manager.removeItem(at: destination)
        try manager.moveItem(at: staging, to: destination)
        return destination
    }

    private static func downloadWhole(_ url: URL) async throws -> URL {
        var request = URLRequest(url: url)
        request.setValue(LXQualityToken.lxUserAgent, forHTTPHeaderField: "User-Agent")
        for (field, value) in downloadHeaders(for: url) {
            request.setValue(value, forHTTPHeaderField: field)
        }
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
                guard var chunk = try input.read(upToCount: count), !chunk.isEmpty else {
                    throw AudioSourceMiss.noStream("加密文件读取中断，解密未完成")
                }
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

    private static func prune() {
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        let sorted = files.filter { !$0.pathExtension.isEmpty }.sorted {
            let a = (try? $0.resourceValues(
                forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(
                forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        for file in sorted.dropFirst(kept - 1) { try? manager.removeItem(at: file) }
    }
}
#endif
