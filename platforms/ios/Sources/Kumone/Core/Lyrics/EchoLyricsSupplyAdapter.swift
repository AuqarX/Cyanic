// Echo integration glue: adapts Echo's NeteaseAPI lyric response to
// MeloX's NeteaseLyricPayload for injection into LyricsService.
// Stage 3: when the NetEase plugin is active (enabled or
// match-only), its normalized lyrics answer first through this
// seam; any plugin miss or failure falls back to the built-in
// `NeteaseAPI.lyric` in the same call. MeloX internals are not
// touched — only which supply fills the payload changes.
import Foundation

enum EchoLyricsSupplyAdapter {
    static func neteaseLyrics(id: Int) async throws -> NeteaseLyricPayload {
        if let pluginPayload = await pluginLyrics(id: id) {
            return pluginPayload
        }
        let response = try await NeteaseAPI.lyric(id: id)
        return payload(from: response)
    }

    /// The NetEase plugin's lyrics for the song, adapted to the
    /// payload. Nil when no plugin can answer, the plugin found
    /// no lyric text, or the plugin call failed — the caller then
    /// asks the built-in supply. The plugin's `LyricResponse` is
    /// already normalized by `PluginModels` (YRC word timing
    /// intact), so the field mapping is the built-in one.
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
            await journalFallback(id: id, error: error)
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

    /// Read-path fallback journal (stage 3 switching semantics).
    private static func journalFallback(id: Int, error: Error) async {
        await MainActor.run {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "插件",
                message: "网易云插件歌词失败，回退内置歌词",
                detail: "歌曲 id：\(id)\n插件原因：\(PlaybackFailure.describe(error))",
                runCategory: .lyrics)
        }
    }
}
