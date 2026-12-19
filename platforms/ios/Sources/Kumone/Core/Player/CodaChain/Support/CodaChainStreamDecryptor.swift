// Encrypted-stream injection point for the CodaChain port.
//
// Coda 0.1.7's `RemoteAudioSource` decrypts QMC and Qishui streams
// inline through `ContentDecryption` / `EncryptedAudio` /
// `QMCDecryptor` / `QishuiAudio`. The Cyanic engine talks to this
// protocol pair instead, which preserves every behavior the Coda
// code relied on:
//
// - synchronous resolution at source creation (clean URL, merged
//   headers, a decryptor, optional pre-fetched initial bytes);
// - asynchronous resolution before the first byte (Coda's Qishui
//   path), failing the stream when resolution fails;
// - byte-offset decryption of each chunk as it arrives;
// - a trailing-metadata probe that can shrink the audio byte count
//   (Coda's QMC QTag tail probe);
// - a file-type hint for the parser (QMC: sniff the decrypted
//   bytes; Qishui: M4A);
// - whole-file conversion for the parser-failure fallback.
//
// `CodaChainContentDecryptorProvider` below is the Coda behavior
// behind the pair, over `CodaChainEncryptedAudio`. The engine
// settings must install it (`decryptorProvider`); with no provider
// installed every URL takes the plain path, as Coda treats a
// non-encrypted URL.

import AudioToolbox
import Foundation

/// One stream's decryptor. Called from the source's serial queue
/// and from the tail-probe task; implementations must synchronize
/// any mutable state (hence `Sendable`).
protocol CodaChainStreamDecrypting: AnyObject, Sendable {
    /// Decrypts `data`, whose first byte sits at `offset` in the
    /// encrypted file. Returns the plain audio bytes.
    func decrypt(_ data: Data, offset: Int) -> Data
    /// Parser hint for the decrypted stream; 0 lets the parser sniff
    /// the first decrypted bytes (Coda's QMC choice).
    var fileHint: AudioFileTypeID { get }
    /// Given the file's last bytes, the exact audio byte count when
    /// trailing metadata (e.g. a QMC QTag block) must be excluded;
    /// nil when the whole file is audio.
    func audioByteLimit(tail: Data, fileSize: Int) -> Int?
}

/// The outcome of resolving one URL for decryption.
struct CodaChainDecryptorResolution {
    /// The URL to actually request (encryption markers stripped).
    let cleanURL: URL
    /// Headers merged under the caller's per-request headers.
    let headers: [String: String]
    let decryptor: any CodaChainStreamDecrypting
    /// Encrypted bytes already fetched during resolution, starting
    /// at file offset 0 (Coda's Qishui initial data). They pass
    /// through `decryptor` like streamed bytes; the stream then
    /// continues after them.
    let initialData: Data?
    /// Parser hint before the decryptor exists (async resolution);
    /// the decryptor's own hint wins once resolved.
    let fileHint: AudioFileTypeID

    init(cleanURL: URL, headers: [String: String],
         decryptor: any CodaChainStreamDecrypting,
         initialData: Data? = nil, fileHint: AudioFileTypeID = 0) {
        self.cleanURL = cleanURL
        self.headers = headers
        self.decryptor = decryptor
        self.initialData = initialData
        self.fileHint = fileHint
    }
}

/// Supplies decryptors for encrypted URLs. Consulted once per
/// stream, on the caller's queue for the synchronous hooks, and
/// from a detached task for `resolve(_:)` (hence `Sendable`).
protocol CodaChainDecryptorProviding: AnyObject, Sendable {
    /// Synchronous resolution, or nil when `url` is not an encrypted
    /// stream this provider handles synchronously.
    func synchronousResolution(for url: URL) -> CodaChainDecryptorResolution?
    /// Whether `url` needs `resolve(_:)` before its first byte.
    func requiresAsyncResolution(for url: URL) -> Bool
    /// Asynchronous resolution; nil fails the stream with
    /// `CodaChainDecryptorError.unresolvedEncryptedStream`.
    func resolve(_ url: URL) async -> CodaChainDecryptorResolution?
    /// Whole-file fallback: a playable local file for an encrypted
    /// URL, or nil when the provider cannot produce one.
    func playableFile(for url: URL) async -> URL?
}

extension CodaChainDecryptorProviding {
    func synchronousResolution(for url: URL) -> CodaChainDecryptorResolution? { nil }
    func requiresAsyncResolution(for url: URL) -> Bool { false }
    func resolve(_ url: URL) async -> CodaChainDecryptorResolution? { nil }
    func playableFile(for url: URL) async -> URL? { nil }
}

/// Coda's streaming decryption (`RemoteAudioSource` +
/// `ContentDecryption`) behind the injection pair: QMC resolves
/// synchronously from the address's key, its QTag tail shrinks
/// the audio byte count; Qishui resolves from the cached
/// fast-start header when one is warm and fetches `ftyp` +
/// `moov` otherwise, failing the stream when it cannot.
final class CodaChainContentDecryptorProvider: CodaChainDecryptorProviding, @unchecked Sendable {
    private final class QMCStream: CodaChainStreamDecrypting, @unchecked Sendable {
        let decryptor: CodaChainQMCDecryptor
        init(_ decryptor: CodaChainQMCDecryptor) { self.decryptor = decryptor }
        func decrypt(_ data: Data, offset: Int) -> Data { decryptor.decrypt(data, offset: offset) }
        var fileHint: AudioFileTypeID { 0 }
        func audioByteLimit(tail: Data, fileSize: Int) -> Int? {
            CodaChainQMCDecryptor.embeddedKey(tail: Array(tail), fileSize: fileSize)?.audioSize
        }
    }

    private final class QishuiStream: CodaChainStreamDecrypting, @unchecked Sendable {
        let decryptor: CodaChainQishuiAudio.StreamDecryptor
        init(_ decryptor: CodaChainQishuiAudio.StreamDecryptor) { self.decryptor = decryptor }
        func decrypt(_ data: Data, offset: Int) -> Data { decryptor.decrypt(data, offset: offset) }
        var fileHint: AudioFileTypeID { kAudioFileM4AType }
        func audioByteLimit(tail: Data, fileSize: Int) -> Int? { nil }
    }

    private func headers(for url: URL) -> [String: String] {
        var merged = CodaChainEncryptedAudio.downloadHeaders(for: url)
        merged["User-Agent"] = LXQualityToken.lxUserAgent
        return merged
    }

    private func qishuiResolution(for url: URL, context: CodaChainEncryptedAudio.QishuiStreamContext) -> CodaChainDecryptorResolution {
        CodaChainDecryptorResolution(
            cleanURL: CodaChainEncryptedAudio.remote(url),
            headers: headers(for: url),
            decryptor: QishuiStream(context.decryptor),
            initialData: context.initialData,
            fileHint: kAudioFileM4AType)
    }

    func synchronousResolution(for url: URL) -> CodaChainDecryptorResolution? {
        if let ekey = CodaChainEncryptedAudio.key(in: url), !ekey.isEmpty,
           let decryptor = try? CodaChainQMCDecryptor(ekey: ekey) {
            return CodaChainDecryptorResolution(
                cleanURL: CodaChainEncryptedAudio.remote(url),
                headers: headers(for: url),
                decryptor: QMCStream(decryptor))
        }
        if let context = CodaChainEncryptedAudio.cachedQishuiStream(for: url) {
            return qishuiResolution(for: url, context: context)
        }
        return nil
    }

    func requiresAsyncResolution(for url: URL) -> Bool {
        CodaChainEncryptedAudio.qishuiKey(in: url) != nil
            && CodaChainEncryptedAudio.cachedQishuiStream(for: url) == nil
    }

    func resolve(_ url: URL) async -> CodaChainDecryptorResolution? {
        guard let context = await CodaChainEncryptedAudio.resolveQishuiStream(for: url) else { return nil }
        return qishuiResolution(for: url, context: context)
    }

    func playableFile(for url: URL) async -> URL? {
        try? await CodaChainEncryptedAudio.playable(url)
    }
}

enum CodaChainDecryptorError: LocalizedError {
    /// The URL names an encrypted stream the installed provider
    /// could not resolve (missing key, refused probe, ...).
    case unresolvedEncryptedStream

    var errorDescription: String? {
        switch self {
        case .unresolvedEncryptedStream:
            return String(localized: "加密音频流无法解密")
        }
    }
}
