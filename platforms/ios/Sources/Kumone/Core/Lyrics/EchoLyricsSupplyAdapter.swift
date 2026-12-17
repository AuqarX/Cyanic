// Echo integration glue: adapts Echo's NeteaseAPI lyric response to
// MeloX's NeteaseLyricPayload for injection into LyricsService.
import Foundation

enum EchoLyricsSupplyAdapter {
    static func neteaseLyrics(id: Int) async throws -> NeteaseLyricPayload {
        let response = try await NeteaseAPI.lyric(id: id)
        return NeteaseLyricPayload(
            yrc: response.yrc?.lyric,
            lrc: response.lrc?.lyric,
            translatedYRC: response.ytlrc?.lyric,
            translatedLRC: response.tlyric?.lyric,
            romanizedYRC: response.yromalrc?.lyric,
            romanizedLRC: response.romalrc?.lyric,
            isPureMusic: response.pureMusic ?? false,
            neteaseNoLyrics: (response.nolyric ?? false)
                || (response.uncollected ?? false)
        )
    }
}
