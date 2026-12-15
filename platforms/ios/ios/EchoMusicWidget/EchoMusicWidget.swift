import SwiftUI
import WidgetKit

/// 桌面/锁屏小组件已按用户要求移除（2026-12-15）；本扩展目标
/// 仅承载歌词 Live Activity（锁屏活动/灵动岛），功能不变。
@main
struct EchoWidgetBundle: WidgetBundle {
    var body: some Widget {
        LyricsLiveActivityWidget()
    }
}
