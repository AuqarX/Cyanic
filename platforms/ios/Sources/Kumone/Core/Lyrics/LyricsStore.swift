import Foundation
import Observation

@MainActor
@Observable
final class LyricsStore {
    private(set) var songID: Int?
    private(set) var lyrics: [LyricLine] = []
    private(set) var plainText: String?
    private(set) var source: LyricSource?
    /// fix178: the manually pinned source that yielded
    /// nothing for the displayed lyrics, when the
    /// automatic race supplied them instead. The source
    /// menu names it so a fallback never passes as the
    /// pinned source's own result.
    private(set) var manualFallbackFrom: LyricSource?
    private(set) var isLoading = false
    private(set) var errorMessage: String?

    @ObservationIgnored
    private let service: LyricsService

    @ObservationIgnored
    private var loadGeneration = 0

    @ObservationIgnored
    private var currentSong: Song?

    init(service: LyricsService) {
        self.service = service
    }

    func load(for song: Song?) async {
        await load(for: song, preservingExisting: false)
    }

    /// Re-runs the full lyric race for the playing track when
    /// its background load deferred supplemental sources. The
    /// currently shown (own-platform) lyrics stay on screen
    /// until the completed ranking publishes, so the upgrade
    /// never blanks the lyric view.
    func refreshDeferredLyricsIfNeeded() {
        guard service.lastLoadDeferredSupplemental,
              let song = currentSong else { return }
        Task { @MainActor [weak self] in
            guard let self,
                  self.currentSong == song,
                  self.service.lastLoadDeferredSupplemental else { return }
            await self.load(for: song, preservingExisting: true)
        }
    }

    private func load(for song: Song?, preservingExisting: Bool) async {
        loadGeneration += 1
        let generation = loadGeneration

        currentSong = song
        songID = song?.id
        if !preservingExisting {
            lyrics = []
            plainText = nil
            source = nil
            manualFallbackFrom = nil
        }
        errorMessage = nil
        isLoading = song != nil && !preservingExisting

        guard let song else { return }

        // Echo integration seam: MeloX's design-preview simulator
        // branch is removed.

        do {
            let loaded = try await service.load(
                for: LyricsSongMetadata(song: song)
            ) { [weak self] update in
                guard let self, generation == self.loadGeneration else {
                    return
                }
                self.lyrics = self.repaired(update.lines, for: song)
                self.plainText = update.plainText
                self.source = update.source
                self.manualFallbackFrom = update.manualFallbackFrom
                self.errorMessage = nil
                self.isLoading = false
            }
            try Task.checkCancellation()
            guard generation == loadGeneration else { return }

            lyrics = repaired(loaded.lines, for: song)
            plainText = loaded.plainText
            source = loaded.source
            manualFallbackFrom = loaded.manualFallbackFrom
            errorMessage = loaded.lines.isEmpty && loaded.plainText == nil
                ? L10n.string("ui.error.lyrics.unavailable")
                : nil
            isLoading = false
        } catch is CancellationError {
            return
        } catch {
            guard generation == loadGeneration else { return }
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }

    // Echo integration glue: lets the Echo supply layer (e.g. LX
    // native lyrics resolved outside LyricsService) publish into the
    // store for the song currently loaded.
    func publishExternal(
        lines: [LyricLine],
        plainText: String?,
        source: LyricSource,
        songID: Int
    ) {
        guard songID == self.songID else { return }
        lyrics = currentSong.map { repaired(lines, for: $0) } ?? lines
        self.plainText = plainText
        self.source = source
        manualFallbackFrom = nil
        errorMessage = nil
        isLoading = false
    }

    func fetch(for song: Song) async throws -> [LyricLine] {
        let resolved = try await service.load(
            for: LyricsSongMetadata(song: song),
            onUpdate: { _ in }
        )
        return repaired(resolved.lines, for: song)
    }

    /// MelismaFormats 修复（2026-12-18 全量接入）：取词
    /// 输出发布前经 MelismaFormats 管线修复时间/结构并
    /// 合并双语辅轨。设置关闭时原样发布；修复失败在桥
    /// 内回退原行。纯音乐占位行不经修复（占位判定在
    /// 取词层，修复层不改其语义）。
    private func repaired(_ lines: [LyricLine], for song: Song) -> [LyricLine] {
        let settings = AppSettings.shared
        guard settings.melismaFormatsRepairEnabled,
              !lines.isEmpty,
              !CyanicLyricsRanking.isPureMusicPlaceholder(lines) else {
            return lines
        }
        return MelismaFormatsBridge.repairedLines(
            lines,
            duration: TimeInterval(max(song.durationMS, 0)) / 1000,
            stripCreditLines: settings.melismaStripCreditLines,
            titleHint: song.name,
            artistHint: song.artistText
        )
    }
}
