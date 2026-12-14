import SwiftUI

/// Compatibility shell for the retired 收藏 page. Collection data now
/// lives in the library (资料库）: followed artists in the 歌手
/// segment, collected albums in 专辑， collected playlists in 歌单.
/// The macOS sidebar and the legacy `.collections` route land here
/// and see the library instead of a duplicate collections page.
/// Official sync logic (`OfficialCollectionsService`) is unchanged;
/// only the presentation moved.
struct CollectionsView: View {
    var body: some View {
        LibraryView(isTabRoot: false)
    }
}
