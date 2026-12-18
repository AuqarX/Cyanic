import Foundation
import os

/// 冷启动分段打点：进程启动 → 首屏首帧 → 首屏数据就绪。
///
/// 打点本身零阻塞：只读 `ProcessInfo.processInfo.systemUptime` 并写一行
/// 统一日志（`Logger`），诊断日志的落盘走 fire-and-forget 的
/// `@MainActor` Task，不占用调用方的执行时间。真机对比时在
/// Console / 诊断日志里过滤「启动耗时」即可读到三段耗时。
///
/// t0 的锚点：`PlayerService.init` 在场景搭建期最早被触达（根视图的
/// `@StateObject` 初始化），在那里调用 `anchorProcessStart()` 把
/// systemUptime 记为进程启动时刻的近似值。dyld 与 SwiftUI 场景搭建
/// 的前置时间不计入，但每次启动的锚点位置一致，分段值可横向对比。
@MainActor
enum StartupTiming {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Kumone",
        category: "StartupTiming")

    /// 进程启动锚点（systemUptime 域）；首次 anchor/mark 时落定。
    private static var processStartUptime: TimeInterval?
    private static var firstFrameUptime: TimeInterval?
    private static var homeDataReadyUptime: TimeInterval?
    private static var firstFrameWaiters: [CheckedContinuation<Void, Never>] = []

    /// 在最早的单例初始化处调用一次，落定 t0。重复调用无副作用。
    static func anchorProcessStart() {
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
    }

    /// 通用分段打点（如续播状态恢复完成），每次调用都记一行。
    static func mark(_ label: String) {
        anchorProcessStart()
        logSegment(label, uptime: ProcessInfo.processInfo.systemUptime)
    }

    /// 等到首屏首帧上屏后再继续；首帧已上屏则立即返回。
    /// 带 600ms 兜底：首帧标记迟迟不来（如冷启动落在非首页
    /// 场景）时也不让等待方永久挂起。
    static func waitForFirstFrame() async {
        guard firstFrameUptime == nil else { return }
        await withCheckedContinuation { continuation in
            firstFrameWaiters.append(continuation)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                MainActor.assumeIsolated {
                    resumeFirstFrameWaiters()
                }
            }
        }
    }

    private static func resumeFirstFrameWaiters() {
        let waiters = firstFrameWaiters
        firstFrameWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
    }

    private static func logSegment(_ label: String, uptime: TimeInterval?) {
        guard let processStartUptime, let uptime else { return }
        let elapsedMS = Int(((uptime - processStartUptime) * 1000).rounded())
        logger.info("[启动耗时] \(label, privacy: .public) +\(elapsedMS, privacy: .public)ms")
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: .info, category: "启动耗时",
                message: "\(label) +\(elapsedMS)ms",
                detail: "segment=\(label) elapsed_ms=\(elapsedMS)", runCategory: .system)
        }
    }
}
