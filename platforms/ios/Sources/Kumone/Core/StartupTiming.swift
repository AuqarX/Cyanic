import Foundation
import os

/// 冷启动分段打点：进程启动 → 首屏首帧 → 首屏数据就绪。
///
/// 打点本身零阻塞：只读 `ProcessInfo.processInfo.systemUptime` 并写一行
/// 统一日志（`Logger`），诊断日志的落盘走 fire-and-forget 的
/// `@MainActor` Task，不占用调用方的执行时间。真机对比时在
/// Console / 诊断日志里过滤「启动耗时」即可读到三段耗时。
///
/// t0 的锚点：App 入口 `didFinishLaunching` 首行调用
/// `anchorProcessStart()`（`PlayerService.init` 的调用保留、
/// 幂等兜底），场景搭建与单例 init 段从此入账。dyld
/// pre-main 段进程内仍不可测，不计入。
@MainActor
public enum StartupTiming {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Kumone",
        category: "StartupTiming")

    /// 进程启动锚点（systemUptime 域）；首次 anchor/mark 时落定。
    private static var processStartUptime: TimeInterval?

    /// 首次访问时刻（启动入口 anchor 时落定，近似进程
    /// 启动点）；非隔离，供后台任务做启动窗口门控。
    nonisolated static let firstAccessUptime = ProcessInfo.processInfo.systemUptime

    /// 距进程启动的秒数（近似，误差为入口前段）。
    nonisolated static var secondsSinceProcessStart: TimeInterval {
        ProcessInfo.processInfo.systemUptime - firstAccessUptime
    }
    private static var firstFrameUptime: TimeInterval?
    private static var homeDataReadyUptime: TimeInterval?
    private static var pluginReadyUptime: TimeInterval?
    private static var accountReadyUptime: TimeInterval?
    private static var sectionsReadyUptime: TimeInterval?
    private static var summaryEmitted = false
    private struct FirstFrameWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Never>
    }

    private static var firstFrameWaiters: [FirstFrameWaiter] = []

    /// 在最早的单例初始化处调用一次，落定 t0。重复调用无副作用。
    public static func anchorProcessStart() {
        guard processStartUptime == nil else { return }
        processStartUptime = ProcessInfo.processInfo.systemUptime
    }

    /// 首屏首帧已提交渲染后调用（HomeView 首次 onAppear）。
    /// 实际打点推迟到下一轮主 runloop，确保首帧真正上屏、
    /// 等待方（首页网络加载）也确实在首帧之后才启动。
    static func markFirstFrame() {
        guard firstFrameUptime == nil else { return }
        anchorProcessStart()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard firstFrameUptime == nil else { return }
                firstFrameUptime = ProcessInfo.processInfo.systemUptime
                logSegment("首帧渲染完成", uptime: firstFrameUptime)
                resumeFirstFrameWaiters()
            }
        }
    }

    /// 首屏数据就绪（首页核心分区已上屏、骨架消失）时调用，只记第一次。
    static func markHomeDataReady() {
        guard homeDataReadyUptime == nil else { return }
        anchorProcessStart()
        homeDataReadyUptime = ProcessInfo.processInfo.systemUptime
        logSegment("首屏数据就绪", uptime: homeDataReadyUptime)
        emitSummaryIfComplete()
    }

    /// 首屏数据整页失败收尾时调用：落 home 段使汇总行
    /// 在失败启动时也能发出（fix165 复核建议 4）。
    static func markHomeDataFailed() {
        guard homeDataReadyUptime == nil else { return }
        anchorProcessStart()
        homeDataReadyUptime = ProcessInfo.processInfo.systemUptime
        logSegment("首屏数据失败", uptime: homeDataReadyUptime)
        emitSummaryIfComplete()
    }

    /// 插件宿主 bootstrap 落定（插件就绪）时调用，只记第一次。
    static func markPluginReady() {
        guard pluginReadyUptime == nil else { return }
        anchorProcessStart()
        pluginReadyUptime = ProcessInfo.processInfo.systemUptime
        logSegment("插件就绪", uptime: pluginReadyUptime)
        emitSummaryIfComplete()
    }

    /// 账号 bootstrap 落定（登录态恢复完成）时调用，只记第一次。
    static func markAccountReady() {
        guard accountReadyUptime == nil else { return }
        anchorProcessStart()
        accountReadyUptime = ProcessInfo.processInfo.systemUptime
        logSegment("账号恢复完成", uptime: accountReadyUptime)
        emitSummaryIfComplete()
    }

    /// 分区齐：核心与补充全部分区首次全部落地时调用，只记第一次。
    static func markSectionsReady() {
        guard sectionsReadyUptime == nil else { return }
        anchorProcessStart()
        sectionsReadyUptime = ProcessInfo.processInfo.systemUptime
        logSegment("分区齐", uptime: sectionsReadyUptime)
        emitSummaryIfComplete()
    }

    /// 六段齐全后落一行汇总（重要级，默认筛选可见）；
    /// 任一 mark 后都尝试，分段到达次序颠倒时由守卫兜底。
    private static func emitSummaryIfComplete() {
        guard !summaryEmitted,
              let t0 = processStartUptime, let frame = firstFrameUptime,
              let plugin = pluginReadyUptime, let account = accountReadyUptime,
              let home = homeDataReadyUptime, let sections = sectionsReadyUptime
        else { return }
        summaryEmitted = true
        func ms(_ from: TimeInterval, _ to: TimeInterval) -> Int {
            Int(((to - from) * 1000).rounded())
        }
        let detail = "锚点→首帧=\(ms(t0, frame))ms 首帧→插件就绪=\(ms(frame, plugin))ms "
            + "插件→账号恢复=\(ms(plugin, account))ms 账号→首屏数据=\(ms(account, home))ms "
            + "首屏→分区齐=\(ms(home, sections))ms 总计=\(ms(t0, sections))ms"
        DiagnosticLogStore.shared.append(
            level: .info, category: "启动耗时",
            message: "冷启动分段汇总", detail: detail,
            runCategory: .system, importance: .important)
    }

    /// 通用分段打点（如续播状态恢复完成），每次调用都记一行。
    static func mark(_ label: String) {
        anchorProcessStart()
        logSegment(label, uptime: ProcessInfo.processInfo.systemUptime)
    }

    /// 等到首屏首帧上屏后再继续；首帧已上屏则立即返回。
    /// fix223 item X6：每位等待者自带 600ms 超时兜底——
    /// 首帧标记迟迟不来（如冷启动落在非首页场景、后台
    /// 拉起无首帧）时只释放该等待者，不让其永久挂起，
    /// 也不误放行其他等待者。超时按 id 摘除后 resume，
    /// 与首帧到达的批量 resume 互斥（摘除先行者胜），
    /// 不存在双 resume。
    static func waitForFirstFrame() async {
        guard firstFrameUptime == nil else { return }
        let waiterID = UUID()
        await withCheckedContinuation { continuation in
            firstFrameWaiters.append(
                FirstFrameWaiter(id: waiterID, continuation: continuation))
            // 低内存档首帧可达 1.8 秒（2027-01-02 日志），
            // 600ms 超时把插件/账号/首页档位提前放行与
            // 首帧布局叠峰，疑似 jetsam 闪退放大器。低档
            // 等满 3 秒、中档 1.5 秒，高档保持 600ms 不变；
            // 首帧真到时仍立即放行，超时只兜底无首帧场景。
            let timeout: TimeInterval
            switch DeviceMemoryTier.current {
            case .low: timeout = 3.0
            case .medium: timeout = 1.5
            case .high: timeout = 0.6
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                MainActor.assumeIsolated {
                    resumeFirstFrameWaiter(id: waiterID)
                }
            }
        }
    }

    private static func resumeFirstFrameWaiter(id: UUID) {
        guard let index = firstFrameWaiters.firstIndex(
            where: { $0.id == id }) else { return }
        let waiter = firstFrameWaiters.remove(at: index)
        waiter.continuation.resume()
    }

    private static func resumeFirstFrameWaiters() {
        let waiters = firstFrameWaiters
        firstFrameWaiters = []
        for waiter in waiters {
            waiter.continuation.resume()
        }
    }

    private static func logSegment(_ label: String, uptime: TimeInterval?) {
        guard let processStartUptime, let uptime else { return }
        let elapsedMS = Int(((uptime - processStartUptime) * 1000).rounded())
        logger.info("[启动耗时] \(label, privacy: .public) +\(elapsedMS, privacy: .public)ms")
#if os(iOS)
        // 同步面包屑：进程在启动窗口消失时，下次启动
        // 的运行现场能定位到最后完成的启动段。
        CrashCatcher.mark("启动段 \(label) +\(elapsedMS)ms")
#endif
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: .info, category: "启动耗时",
                message: "\(label) +\(elapsedMS)ms",
                detail: "segment=\(label) elapsed_ms=\(elapsedMS)", runCategory: .system)
        }
    }
}
