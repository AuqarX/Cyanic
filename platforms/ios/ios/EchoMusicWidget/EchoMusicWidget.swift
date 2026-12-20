import SwiftUI
import WidgetKit

/// 本扩展目标承载歌词 Live Activity 与桌面播放器小组件
/// （fix187 恢复桌面小组件，与 Live Activity 同住一个扩展，
/// 不新增 App ID）。
@main
struct EchoWidgetBundle: WidgetBundle {
    var body: some Widget {
        LyricsLiveActivityWidget()
        NowPlayingHomeWidget()
    }
}
