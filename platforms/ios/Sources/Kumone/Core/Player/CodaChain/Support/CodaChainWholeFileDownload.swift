// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/WholeFileDownload.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
import Foundation

/// Downloads a stream the streaming parser could not read into a local file,
/// named for what its first bytes say it is, so the player can open it as a
/// file. Only the few newest downloads are kept; the one playing is among them.
enum CodaChainWholeFileDownload {
    private static let kept = 3
    /// 件数之外的字节上限（fix199）：母带级 FLAC 单首
    /// 可达 200MB，只按件数保留时三首即可占 600MB；
    /// 字节上限与件数上限同时生效，先到者为准。
    private static let maxKeptBytes: Int64 = 300 * 1024 * 1024

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        // A server silent this long will not send the file
        // (Coda `StreamAttempts.noDataTimeout`, 12 s — the one
        // definition every whole-file path reads).
        configuration.timeoutIntervalForRequest = StreamAttempts.noDataTimeout
        return URLSession(configuration: configuration)
    }()

    private static var directory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let url = base.appendingPathComponent("CodaChainWholeFilePlayback", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Downloads `url` to a local file. An encrypted address is
    /// decrypted to a playable file instead (Coda
    /// `ContentDecryption.playable`); `headers` ride on the
    /// request (Cyanic port: NetEase/QQ CDN links refuse
    /// headerless downloads).
    static func fetch(_ url: URL,
                      headers: [String: String] = [:],
                      settings: CodaChainEngineSettings = .default) async throws -> URL {
        if CodaChainEncryptedAudio.isEncrypted(url)
            || CodaChainEncryptedAudio.looksEncrypted(url) {
            return try await CodaChainEncryptedAudio.playable(url)
        }
        var request = URLRequest(url: url)
        request.setValue(settings.userAgent, forHTTPHeaderField: "User-Agent")
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        let (temporary, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Failure.status(http.statusCode)
        }
        let header = try audioHeader(of: temporary)
        guard let fileExtension = fileExtension(header: header) ?? knownExtension(url) else {
            throw Failure.unknownFormat(header.prefix(12).map { String(format: "%02x", $0) }.joined(),
                                        (response as? HTTPURLResponse)?.mimeType ?? "?")
        }
        prune()
        let destination = directory.appendingPathComponent("\(UUID().uuidString).\(fileExtension)")
        try FileManager.default.moveItem(at: temporary, to: destination)
        return destination
    }

    enum Failure: LocalizedError {
        case status(Int)
        case unknownFormat(String, String)

        var errorDescription: String? {
            switch self {
            case .status(let code): return String(localized: "下载失败（HTTP \(code)）")
            case .unknownFormat(let header, let type): return String(localized: "无法识别的文件格式（\(header)，\(type)）")
            }
        }
    }

    /// The first bytes of the audio itself: an ID3 tag in front (common on
    /// FLAC and MP3 files from QQ Music) is looked past.
    static func audioHeader(of file: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let start = try handle.read(upToCount: 12) ?? Data()
        guard let tagEnd = CodaChainAudioContainer.id3End([UInt8](start)) else { return start }
        try handle.seek(toOffset: UInt64(tagEnd))
        let inner = try handle.read(upToCount: 12) ?? Data()
        return CodaChainAudioContainer.sniff(inner) == nil ? start : inner
    }

    /// The container the first bytes announce.
    static func fileExtension(header: Data) -> String? {
        CodaChainAudioContainer.sniff(header)?.fileExtension
    }

    private static func knownExtension(_ url: URL) -> String? {
        let value = url.pathExtension.lowercased()
        return ["mp3", "m4a", "mp4", "aac", "flac", "ogg", "wav"].contains(value) ? value : nil
    }

    /// 启动维护入口（CacheMaintenance 调用）：按完整
    /// 保留量修剪（fetch 路径修剪到 kept - 1 给新文件
    /// 让位，维护时没有新文件入场）。
    static func pruneForMaintenance() { prune(keepCount: kept) }

    private static func prune(keepCount: Int = kept - 1) {
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
        let sorted = files.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        var keptBytes: Int64 = 0
        for (index, file) in sorted.enumerated() {
            let size = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            // The newest download always survives: it may be
            // the file currently playing.
            if index == 0 || (index < keepCount && keptBytes + size <= maxKeptBytes) {
                keptBytes += size
            } else {
                try? manager.removeItem(at: file)
            }
        }
    }
}
