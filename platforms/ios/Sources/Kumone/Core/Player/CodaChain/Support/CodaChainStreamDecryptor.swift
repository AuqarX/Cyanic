// Encrypted-stream injection point for the CodaChain port.
//
// Coda 0.1.7's `RemoteAudioSource` decrypts QMC (and Qishui) streams
// inline through `ContentDecryption` / `EncryptedAudio` /
// `QMCDecryptor`. Cyanic carries no QMC decryption today — its
// NetEase, QQ and LX sources resolve to plain direct links — and
// Qishui was removed from Cyanic by user decision, so neither
// decryptor is ported. Instead the source talks to this protocol
// pair, which preserves every behavior the Coda code relied on:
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
// With no provider installed (`CodaChainEngineSettings.
// decryptorProvider == nil`) every URL takes the plain path, exactly
// as Coda treats a non-encrypted URL. An integration-stage QMC
// provider only has to conform here; no engine code changes.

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
