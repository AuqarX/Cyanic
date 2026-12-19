#if os(iOS)
import Foundation

// Ported from Coda 0.1.7 `CustomAudioSource.measureLatency`
// (Wow-CaiCai/Coda, AGPL-3.0; see COPYING in the Coda
// repository), adapted to Cyanic's chain: the song lookup
// goes through `LXHostCoordinator.musicInfo(platform:query:)`
// (Coda's own `musicInfo`, search included and untimed), the
// ask token through `LXQualityToken.token(for:declared:)`,
// and the first-bytes probe through
// `CodaChainAudioQualityCheck.checked` (the same probe the
// playback race judges answers with; `reached == false` is
// Coda's `audioFile == nil`). Platforms are the LX core six
// (wy / tx / kg / kw / mg / qs) the script declares.

/// The settings page's per-script latency check: a real `musicUrl`
/// ask for a long-standing song, timed until the first audio bytes.
enum CodaChainCustomSourceLatency {
    /// A long-standing song on every platform, asked for when
    /// measuring latency: 《海阔天空》 by Beyond, on NetEase
    /// as 347230, on Kuwo as 5886682 (Coda's `latencyQuery`,
    /// whose bodian reference carries the Kuwo id).
    static let latencyQuery: AudioSourceQuery = {
        let track = Track(
            id: 347_230,
            name: "海阔天空",
            artists: [ArtistRef(id: 0, name: "Beyond")],
            album: AlbumRef(id: 0, name: "海阔天空", picUrl: nil),
            durationMS: 326_000,
            source: "wy",
            sourceMetadata: ["id": "347230", "songmid": "347230"])
        var query = AudioSourceQuery(track: track)
        query.kuwoID = "5886682"
        return query
    }()

    /// Milliseconds from asking the script for an address to the first audio
    /// bytes, on the first platform that answers. Includes the audio server
    /// because some scripts build the address without any request of their own.
    static func measureLatency(runtime: LXScriptRuntime, capabilities: LXScriptRuntime.Capabilities) async throws -> Int {
        let platforms = LXQualityToken.searchablePlatforms.filter { capabilities[$0] != nil }
        guard !platforms.isEmpty else {
            throw AudioSourceMiss.noStream(String(localized: "脚本不支持可匹配的平台"))
        }
        var firstError: Error?
        for platform in platforms {
            try Task.checkCancellation()
            do {
                // Finding the song is Cyanic's own request, so it is not timed.
                guard let info = try await LXHostCoordinator.musicInfo(platform: platform, query: latencyQuery) else {
                    throw AudioSourceMiss.noMatch
                }
                let token = LXQualityToken.token(for: .standard, declared: capabilities[platform] ?? [])
                let clock = ContinuousClock()
                let start = clock.now
                let address = try await runtime.musicURL(
                    platform: platform, quality: token, musicInfo: info)
                guard let url = LXScriptRuntime.url(address), url.host != nil else {
                    throw AudioSourceMiss.noStream(String(localized: "返回的播放地址无效"))
                }
                let checked = try await CodaChainAudioQualityCheck.checked(
                    url: url, durationMS: latencyQuery.durationMS, token: token)
                guard checked.reached else {
                    throw AudioSourceMiss.noStream(String(localized: "音频服务器没有返回数据"))
                }
                let elapsed = (clock.now - start).components
                return max(1, Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                firstError = firstError ?? AudioSourceMiss.noStream(
                    "\(CustomSourcePin.platformName(platform)) \(PlaybackFailure.describe(error))")
                // A server that does not answer will not answer for another platform.
                if case LXScriptRuntime.RuntimeError.requestTimedOut = error { break }
            }
        }
        throw firstError ?? AudioSourceMiss.noMatch
    }
}
#endif
