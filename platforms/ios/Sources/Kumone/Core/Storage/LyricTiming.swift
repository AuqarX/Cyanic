// Retired: lyric timing is owned by the Coda synchronization engine.
// PlayerService feeds `LyricsCursor.synchronize` with
// `advanceTime` (0.2 s line lead / 0 word-timed) and `timeOffset`
// (`PlayerService.lyricsTimeOffset`); views must read
// `lyricsCursor.playbackTime` and never add an offset of their own.
// This file is an intentional empty stub: the snapshot push cannot delete
// remote files, so the path is kept with no declarations until the unified
// push removes it.
