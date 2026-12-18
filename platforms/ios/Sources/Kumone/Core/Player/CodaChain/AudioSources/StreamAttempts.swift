#if os(iOS)
import Foundation

// 移植自 Coda 0.1.7 `StreamAttempts.swift`。适配点：
// - Coda 的 `AudioPlayerError` / `NetworkError` 在 Cyanic 不存在；
//   状态码提取改为遍历 NSError 树（AVFoundation -11800 包裹
//   NSURLError / CFNetwork 的形态）+ 契约错误分类。
// - pin 作废走 `CodaChainCustomSourceResults`（invalidate /
//   markUnplayable），语义与 Coda 一致。

/// The sources already used up for the song that is playing, and
/// how a stream that would not play is retried. The playback layer
/// feeds failures here so both decks fall back the same way.
@MainActor
final class StreamAttempts {
    /// How many custom-source streams of one song may fail before
    /// the custom sources are dropped for it. Each script on each
    /// platform is a separate candidate, so a song can have several
    /// worth trying.
    nonisolated static let customRetryLimit = 6
    /// A stream that delivers no audio for this long will not play:
    /// fail it and move to the next source instead of waiting for
    /// the system's 60 s.
    nonisolated static let noDataTimeout: TimeInterval = 12

    /// Whether a stream that failed can still play once the whole
    /// file is downloaded: the address answered, but the streaming
    /// parser could not read it (an MP4 whose index sits at the
    /// end, an odd header). Network failures and refusals are not:
    /// those move on to the next source.
    ///
    /// Cyanic's player surfaces AVFoundation errors; the parse
    /// family is -11828 (cannot parse) / -11829 (cannot open) and
    /// the media-services reset codes under AVFoundationErrorDomain,
    /// plus CoreMedia file-format rejections (-12700 family).
    nonisolated static func playsAsWholeFile(_ error: Error?) -> Bool {
        guard let error else { return false }
        if let chain = error as? CodaChainResolveError {
            return chain.kind == .decryptFailed
        }
        var queue = [error as NSError]
        var visited = 0
        while !queue.isEmpty, visited < 16 {
            let current = queue.removeFirst()
            visited += 1
            if current.domain == "AVFoundationErrorDomain",
               [-11828, -11829, -11800].contains(current.code) {
                // -11800 alone is generic; only a parse-shaped
                // underlying error counts (checked below), so keep
                // walking unless the code is a parse code.
                if current.code != -11800 { return true }
            }
            if current.domain == "CoreMediaErrorDomain",
               (-12700...(-12600)).contains(current.code) {
                return true
            }
            if let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError {
                queue.append(underlying)
            }
            if let several = current.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] {
                queue.append(contentsOf: several)
            }
        }
        return false
    }

    /// The HTTP status a stream's server refused with, when the
    /// error tree carries one (a status in userInfo, an HTTP-shaped
    /// URLError, or a contract error that already classified it).
    nonisolated static func refusalStatus(_ error: Error?) -> Int? {
        guard let error else { return nil }
        if let chain = error as? CodaChainResolveError {
            switch chain.kind {
            case .signatureExpired: return 403
            case .noPermission: return 403
            case .timeout: return 408
            case .network: return 503
            default: return nil
            }
        }
        var queue = [error as NSError]
        var visited = 0
        while !queue.isEmpty, visited < 16 {
            let current = queue.removeFirst()
            visited += 1
            for key in ["HTTPStatusCode", "statusCode", "StatusCode"] {
                if let status = current.userInfo[key] as? Int, (100...599).contains(status) {
                    return status
                }
            }
            if current.domain == NSURLErrorDomain {
                switch current.code {
                case NSURLErrorTimedOut: return 408
                case NSURLErrorBadServerResponse: return 502
                case NSURLErrorUserAuthenticationRequired: return 401
                default: break
                }
            }
            if let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError {
                queue.append(underlying)
            }
            if let several = current.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] {
                queue.append(contentsOf: several)
            }
        }
        return nil
    }

    /// A refusal that may not repeat: some script servers answer
    /// 400 or 5xx at random. LX Music asks the script once more
    /// when a song fails to play; so does CodaChain, before ruling
    /// the tier out. An expired signature is the same shape: the
    /// address died, not the tier.
    nonisolated static func asksAgain(_ error: Error?) -> Bool {
        if let chain = error as? CodaChainResolveError, chain.kind == .signatureExpired {
            return true
        }
        guard let code = refusalStatus(error) else { return false }
        return code == 400 || code == 408 || code == 429 || code >= 500
    }

    /// Excluded from the next resolution of this song.
    private(set) var excluded: Set<AudioSourceID> = []
    private var customRetries = 0
    /// Script tiers already asked again after a refusal, for this song.
    private var askedAgain: Set<String> = []

    /// A new song starts with every source available.
    func reset() {
        excluded = []
        customRetries = 0
        askedAgain = []
    }

    /// A resolution's sources: those that failed and the one about to play.
    func resolved(_ attempted: Set<AudioSourceID>) {
        excluded.formUnion(attempted)
    }

    /// The stream `source` gave would not open or stopped. A custom
    /// source only loses that script on that platform — one tier
    /// when the address did not answer, every tier when the player
    /// could not read the file — so the next resolution steps down
    /// a tier or uses another platform or script; after a few
    /// failures, or for any other source, the whole source is
    /// excluded.
    func streamFailed(_ source: AudioSourceID, pin: CustomSourcePin?,
                      track: Track, error: Error?) async {
        if source == .custom, let pin, customRetries < Self.customRetryLimit {
            customRetries += 1
            let key = "\(pin.sourceID)|\(pin.platform)|\(pin.token)"
            let query = AudioSourceQuery(track: track)
            if Self.asksAgain(error), askedAgain.insert(key).inserted {
                // The address itself expired: the same tier is asked for again.
                await CodaChainCustomSourceResults.shared.invalidate(query, pin)
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "音源解析",
                    message: "流失败，同档再问一次",
                    detail: "\(pin.sourceName)/\(pin.platform)/\(pin.token) HTTP \(Self.refusalStatus(error) ?? 0)（\(customRetries)/\(Self.customRetryLimit)）", runCategory: .source)
                excluded.remove(.custom)
                return
            }
            let wholePlatform = Self.playsAsWholeFile(error)
            DiagnosticLogStore.shared.append(
                level: .warning, category: "音源解析",
                message: "流失败，排除该候选",
                detail: "\(pin.sourceName)/\(pin.platform)/\(wholePlatform ? "*" : pin.token)（\(customRetries)/\(Self.customRetryLimit)）", runCategory: .source)
            excluded.remove(.custom)
            await CodaChainCustomSourceResults.shared.markUnplayable(
                query, pin, wholePlatform: wholePlatform)
        } else {
            excluded.insert(source)
            DiagnosticLogStore.shared.append(
                level: .warning, category: "音源解析",
                message: "流失败，排除该音源",
                detail: "《\(track.name)》不再问 \(source.rawValue)", runCategory: .source)
        }
    }
}
#endif
