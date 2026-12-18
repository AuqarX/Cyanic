import SwiftUI

struct SleepTimerMenu: View {
    /// 只读低频播放属性与睡眠定时器本身（#136）：
    /// 进度/歌词发布不再牵连本菜单重算。
    private var player = PlayerService.shared
    private var sleepTimer = PlayerService.shared.sleepTimer

    var body: some View {
        Menu {
            if let activeStatus {
                Label(activeStatus, systemImage: "timer")
                    .disabled(true)
                Divider()
            }

            ForEach([15, 30, 45, 60, 90], id: \.self) { minutes in
                Button("\(minutes) 分钟") {
                    sleepTimer.schedule(afterMinutes: minutes)
                }
                .disabled(!player.hasCurrentTrack)
            }

            Button {
                sleepTimer.scheduleAtEndOfCurrentTrack()
            } label: {
                Label("当前歌曲结束时停止", systemImage: "music.note")
            }
            .disabled(!player.hasCurrentTrack)

            if sleepTimer.state.isActive {
                Divider()
                Button("取消睡眠定时", role: .destructive) {
                    sleepTimer.cancel()
                }
            }
        } label: {
            // Heat fix H07: only a running countdown
            // needs the 1 s timeline; inactive and
            // end-of-track states render statically
            // instead of re-evaluating every second.
            if case .countdown = sleepTimer.state {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Label(menuTitle, systemImage: "timer.circle.fill")
                }
            } else {
                Label(menuTitle, systemImage: sleepTimer.state.isActive ? "timer.circle.fill" : "timer")
            }
        }
        .disabled(!player.hasCurrentTrack && !sleepTimer.state.isActive)
    }

    private var menuTitle: String {
        switch sleepTimer.state {
        case .inactive:
            return String(localized: "睡眠定时")
        case .countdown:
            return String.localizedStringWithFormat(
                String(localized: "睡眠定时（剩余 %@）"),
                remainingDuration
            )
        case .endOfCurrentTrack:
            return String(localized: "睡眠定时（本曲结束）")
        }
    }

    private var activeStatus: String? {
        switch sleepTimer.state {
        case .inactive:
            return nil
        case .countdown:
            return String.localizedStringWithFormat(
                String(localized: "剩余 %@"),
                remainingDuration
            )
        case .endOfCurrentTrack:
            return String(localized: "将在当前歌曲结束时停止")
        }
    }

    private var remainingDuration: String {
        guard case .countdown(let deadline) = sleepTimer.state else { return "" }
        return Formatters.duration(max(0, deadline.timeIntervalSinceNow))
    }
}
