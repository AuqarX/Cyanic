import Foundation

struct LyricsScrollInterfaceVisibilityTracker {
    private var downwardDistance: CGFloat = 0
    private var isInterfaceVisible = true
    private var lastActivityReport: Date?

    mutating func begin(isInterfaceVisible: Bool) {
        downwardDistance = 0
        self.isInterfaceVisible = isInterfaceVisible
        lastActivityReport = nil
    }

    /// 滚动活动节流回报（F4-07）：手动滚动期间至多每
    /// 0.5 秒回报一次活动，调用方据此重置播放页控件
    /// 收起计时（4 秒），使向下浏览全程控件不被计时
    /// 收起、布局不在指下跳动。begin 后首次回报立即
    /// 放行；end 后清零，下一次滚动重新立即回报。
    /// 与显隐信号（update）相互独立：活动回报不改变
    /// 显隐状态机，向上滚回显示控件的语义不变。
    mutating func noteScrollActivity(now: Date = Date()) -> Bool {
        if let lastActivityReport,
           now.timeIntervalSince(lastActivityReport) < 0.5 {
            return false
        }
        lastActivityReport = now
        return true
    }

    mutating func update(
        offsetDelta: CGFloat,
        hideThreshold: CGFloat
    ) -> Bool? {
        guard offsetDelta.isFinite, hideThreshold.isFinite else { return nil }
        if offsetDelta < 0 {
            downwardDistance = 0
            guard !isInterfaceVisible else { return nil }
            isInterfaceVisible = true
            return true
        }

        guard offsetDelta > 0, isInterfaceVisible else { return nil }
        downwardDistance += offsetDelta
        guard downwardDistance >= max(hideThreshold, 1) else { return nil }

        downwardDistance = 0
        isInterfaceVisible = false
        return false
    }

    mutating func end() {
        downwardDistance = 0
        lastActivityReport = nil
    }
}
