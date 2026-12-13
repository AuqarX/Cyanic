// Echo seam support for the MeloX lyrics port.
//
// MeloX resolves artwork through Album.artworkURL / Artist.artworkURL
// computed URLs. Echo's Song contract exposes the raw NetEase `picUrl`
// strings instead, so the ported views resolve artwork through this
// helper: album picture first, then the first artist's picture, nil
// (placeholder) when neither exists.

import Foundation

extension Song {
    var meloXArtworkURL: URL? {
        if let picUrl = album?.picUrl, let url = URL(string: picUrl) {
            return url
        }
        if let picUrl = artists.first?.picUrl {
            return URL(string: picUrl)
        }
        return nil
    }
}

#if os(macOS)
// The ported lyric text builders measure with UIFont. On macOS, NSFont
// provides the same systemFont(ofSize:weight:) / preferredFont(forTextStyle:)
// surface used by those files.
import AppKit

typealias UIFont = NSFont
#endif
