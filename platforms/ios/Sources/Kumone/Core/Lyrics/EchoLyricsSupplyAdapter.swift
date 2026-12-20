// Echo integration glue: adapts the NetEase plugin's normalized
// lyric response to MeloX's NeteaseLyricPayload for injection
// into LyricsService. Stage 4: the plugin is the only supply
// behind this seam — when no plugin can answer, the seam
// returns an empty payload (`neteaseNoLyrics: true`,
// `isPureMusic: false`) instead of throwing, so the merger
// reads "the NetEase source has no supply" and the pure-music
// verdict gate stays open for the other sources. MeloX
// internals are not touched — only which supply fills the
// payload changes.
import Foundation

enum EchoLyricsSupplyAdapter {
    static func neteaseLyrics(id: Int) async throws -> NeteaseLyricPayload {
        if let pluginPayload = await pluginLyrics(id: id) {
            return pluginPayload
        }
        return NeteaseLyricPayload(
            yrc: nil, lrc: nil,
            translatedYRC: nil, translatedLRC: nil,
            romanizedYRC: nil, romanizedLRC: nil,
            isPureMusic: false, neteaseNoLyrics: true)
    }

    /// The NetEase plugin's lyrics for the song, adapted to the
    /// payload. Nil when no plugin can answer, the plugin found
    /// no lyric text, or the plugin call failed — the caller then
    /// returns the empty payload. The plugin's `LyricResponse`
    /// is already normalized by `PluginModels` (YRC word timing
    /// intact), so the field mapping is a plain field copy.
    private static func pluginLyrics(id: Int) async -> NeteaseLyricPayload? {
        let song = ProviderSong(
            id: id, name: "", artists: "", album: "",
            coverURL: nil, duration: 0, reference: .netease)
        do {
            let manager = await MainActor.run { PluginManager.shared }
            let canFetch = await MainActor.run {
                PluginManager.shared.canFetchLyrics(provider: .netease)
            }
            guard canFetch else { return nil }
            let response = try await manager.lyrics(provider: .netease, song: song)
            guard let response,
                  response.yrc?.lyric != nil || response.lrc?.lyric != nil
            else { return nil }
            return payload(from: response)
        } catch {
            if error is CancellationError || Task.isCancelled { return nil }
            await journalPluginFailure(id: id, error: error)
            return nil
        }
    }

    private static func payload(from response: LyricResponse) -> NeteaseLyricPayload {
        NeteaseLyricPayload(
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

    /// Plugin failure journal: the NetEase lyric source has no
    /// supply for this song; the merger proceeds with the other
    /// sources.
    private static func journalPluginFailure(id: Int, error: Error) async {
        await MainActor.run {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "插件",
                message: "网易云插件歌词失败，网易云歌词源无供给",
                detail: "歌曲 id：\(id)\n插件原因：\(PlaybackFailure.describe(error))",
                runCategory: .lyrics)
        }
    }
}
