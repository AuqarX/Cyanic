import Foundation
import Observation

@MainActor
@Observable
final class LyricsStore {
    private(set) var songID: Int?
    private(set) var lyrics: [LyricLine] = []
    private(set) var plainText: String?
    private(set) var source: LyricSource?
    private(set) var isLoading = false
    private(set) var errorMessage: String?

    @ObservationIgnored
    private let service: LyricsService

    @ObservationIgnored
    private var loadGeneration = 0

    init(service: LyricsService) {
        self.service = service
    }

    func load(for song: Song?) async {
        loadGeneration += 1
        let generation = loadGeneration

        songID = song?.id
        lyrics = []
        plainText = nil
        source = nil
        errorMessage = nil
        isLoading = song != nil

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
                self.lyrics = update.lines
                self.plainText = update.plainText
                self.source = update.source
                self.errorMessage = nil
                self.isLoading = false
            }
            try Task.checkCancellation()
            guard generation == loadGeneration else { return }

            lyrics = loaded.lines
            plainText = loaded.plainText
            source = loaded.source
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

    // Echo integration glue: lets the Echo supply layer (e.g. LX/Qishui
    // native lyrics resolved outside LyricsService) publish into the
    // store for the song currently loaded.
    func publishExternal(
        lines: [LyricLine],
        plainText: String?,
        source: LyricSource,
        songID: Int
    ) {
        guard songID == self.songID else { return }
        lyrics = lines
        self.plainText = plainText
        self.source = source
        errorMessage = nil
        isLoading = false
    }

    func fetch(for song: Song) async throws -> [LyricLine] {
        let resolved = try await service.load(
            for: LyricsSongMetadata(song: song),
            onUpdate: { _ in }
        )
        return resolved.lines
    }
}
