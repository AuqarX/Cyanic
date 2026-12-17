# MelismaKit

Source: https://github.com/kmgcc/melismakit
Version: 1.1.1 (Swift Package Manager, exact pin in `platforms/ios/Package.swift`)
Copyright: Copyright (C) 2026 the MelismaKit contributors.
License: GNU Affero General Public License v3.0 only (AGPL-3.0-only); the
complete license text ships with the upstream package (`LICENSE`), and the
upstream `NOTICE` file carries the copyright and third-party notices.

Cyanic links the `MelismaKit` product for Apple Music-style word-timed lyric
rendering (Core Text layout, Metal glyph rendering, spring scrolling, tap /
long-press / scroll interaction) in the Apple Music lyrics style when the
MelismaKit renderer toggle is on. The integration lives in
`Sources/Kumone/Features/Player/MeloXLyrics/MelismaLyricsSurface.swift` and
`MelismaDocument.swift`: Cyanic's own multi-source lyric pipeline (NetEase
YRC, QQ QRC, Kugou KRC, AMLL TTML and fallbacks) produces the document model,
and Cyanic's lyric settings are mapped onto `LyricsConfiguration`. No
MelismaKit source is modified; the package is consumed unmodified via SPM.

MelismaKit's lyric layout, motion curves and format rules reference AMLL
(Apple Music-like Lyrics, https://github.com/amll-dev/applemusic-like-lyrics,
AGPL-3.0-only, Copyright (C) AMLL contributors), reimplemented natively in
Swift by the MelismaKit contributors; that attribution is preserved in the
upstream `NOTICE`.

AGPL-3.0-only obligations apply to distribution of builds that include
MelismaKit: recipients must be offered the corresponding source of the
combined work under AGPL-3.0-only, with copyright and license notices
preserved.
