// SPDX-License-Identifier: GPL-3.0-only
// Copied from youshen2/MeloX, commit a41ea0e1e1fa69fb543d827b853fe3aff5420951.
// Source: MeloXLiveActivityShared/LyricsLiveActivityArtworkPolicy.swift
// Adapted for Echo Music system lyrics. See ThirdPartyNotices/MeloX.md.
#if os(iOS)
enum LyricsLiveActivityArtworkPolicy {
    // ActivityKit limits attributes plus content state to 4 KB.
    // These caps leave room for lyrics and presentation metadata.
    nonisolated static let maximumPixelSize = 72
    nonisolated static let maximumJPEGByteCount = 1_300
    nonisolated static let maximumTextCharacterCount = 48
    nonisolated static let imageScale = 3.0
}
#endif
