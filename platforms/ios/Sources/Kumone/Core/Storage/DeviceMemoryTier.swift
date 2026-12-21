import Foundation
#if os(iOS)
import UIKit
#endif

/// 设备内存分档（内存优化 B 组，2026-12-19）：按物理内存
/// 分三档，统一供图片缓存上限与扩展缓冲回落判定。
/// 高档数值与分档前完全一致（用户设备 iPhone 16 Pro Max
/// 为 8GB，属高档，行为不变）；中低档只收缓存上限与
/// 扩展缓冲，不改取图、解码、磁盘层与设置面口径。
/// physicalMemory 为标称内存的实际可用量级（8GB 设备
/// 约 7.6GiB、6GB 约 5.8GiB、4GB 约 3.7GiB），三档
/// 边界按 GiB 切分与标称档位一一对应。
enum DeviceMemoryTier: String, Sendable {
    case low
    case medium
    case high

    /// 进程内定档一次：物理内存运行期不变，各缓存
    /// 初始化时按此档定上限。
    static let current: DeviceMemoryTier = {
        let gibibytes = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        if gibibytes < 4 { return .low }
        if gibibytes <= 6 { return .medium }
        return .high
    }()

    var label: String {
        switch self {
        case .low: return "低"
        case .medium: return "中"
        case .high: return "高"
        }
    }

    // MARK: 图片主缓存（ImageCache）

    var imageCacheCostLimit: Int {
        switch self {
        case .low: return 32 * 1024 * 1024
        case .medium: return 40 * 1024 * 1024
        // 内存治理 fix166：高档 64MB → 44MB。真机长时
        // 采样 311MB 时主缓存已饱和（磁盘层 1460 个/
        // 60.1MB）；44MB 仍可驻留约 430 张 160 档行
        // 封面，淘汰后按需从磁盘重解码（160 档解码
        // 为毫秒级），滚动窗口预取不变。
        // fix173 能耗/内存：169 段长时采样 528MB、
        // 峰值 599.6MB，主缓存 44MB 饱和驻留是常驻
        // 大项之一；高档再收至 36MB（约 350 张 160
        // 档行封面，播放页 1500 档单张约 9MB 由大档
        // 互斥只留最新一张），淘汰后磁盘重解码毫秒级。
        case .high: return 36 * 1024 * 1024
        }
    }

    var imageCacheCountLimit: Int {
        switch self {
        case .low: return 400
        case .medium: return 520
        // fix173：高档 560 → 480，与 36MB 成本上限同收。
        case .high: return 480
        }
    }

    // MARK: 背景渲染缓存（ArtworkBackdropRenderer）

    var backdropCacheCostLimit: Int {
        switch self {
        case .low: return 4 * 1024 * 1024
        case .medium: return 6 * 1024 * 1024
        // 内存治理 fix166：背景纹理为 256px（约
        // 256KB/张），高档 12 张实际约 3MB，成本
        // 上限 6MB 不绑手，只收驻留张数。
        case .high: return 6 * 1024 * 1024
        }
    }

    var backdropCacheCountLimit: Int {
        switch self {
        case .low: return 8
        case .medium: return 12
        case .high: return 12
        }
    }

    // MARK: 取色缓存（FlowingLightPaletteExtractor）

    var paletteCacheCostLimit: Int {
        switch self {
        case .low: return 6 * 1024 * 1024
        case .medium: return 9 * 1024 * 1024
        case .high: return 12 * 1024 * 1024
        }
    }

    var paletteCacheCountLimit: Int {
        switch self {
        case .low: return 40
        case .medium: return 60
        case .high: return 80
        }
    }

    /// 扩展缓冲分档上限：低档回落默认档 8 秒（双 deck
    /// 解压缓冲约 23MB → 约 6MB），中高档不设上限、
    /// 请求值原样生效。设置里的扩展档开关状态不变，
    /// 只封实际交给 deck 的生效值。
    func cappedBufferDuration(_ requested: TimeInterval) -> TimeInterval {
        switch self {
        case .low: return min(requested, 8)
        case .medium, .high: return requested
        }
    }
}

/// 内存警告主动回收（内存优化 B 组）：收到系统内存警告
/// 时主动清空图片三级内存缓存（主缓存、背景渲染、
/// 取色），不等 NSCache 自行回收。磁盘层不动，回收后
/// 图片按需从磁盘重新解码；不取消在途请求，滚动中的
/// 图片加载继续完成。监听只注册一次（静态 token 持有，
/// 进程级生命周期，不重复注册、不泄漏），回收走各缓存
/// 的线程安全入口。macOS 无此通知，install 为空操作。
enum MemoryWarningReclaimer {
    /// 注册监听（幂等）：由 ImageCache 初始化时调用。
    static func install() {
        _ = observerToken
        _ = backgroundToken
    }

    private static let observerToken: NSObjectProtocol? = {
        #if os(iOS)
        return NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            reclaim()
        }
        #else
        return nil
        #endif
    }()

    /// 进后台监听（内存治理 fix166）：后台只削大图档
    /// （播放页/锁屏大图），行封面小档保留，回前台
    /// 列表不冷启动；降低后台驻留被系统回收的概率。
    private static let backgroundToken: NSObjectProtocol? = {
        #if os(iOS)
        return NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            ImageCache.shared.trimLargeBuckets(keepingAtMost: 384)
        }
        #else
        return nil
        #endif
    }()

    private static func reclaim() {
        ImageCache.shared.handleMemoryWarning()
        #if os(iOS)
        ArtworkBackdropRenderer.clearCache()
        #endif
        FlowingLightPaletteExtractor.clearCache()
        // fix223 item X11: render caches beyond the
        // image trio — the artist-detail backdrop's
        // palette cache (ArtworkPalette, the color
        // source behind ArtistFusedBackground; its
        // bitmaps already ride ImageCache above) and
        // the lyric layout caches (synchronized layout,
        // ruby plans/widths, timed text). All rebuild
        // on demand; the playing surface re-derives
        // its current line's layout on next render.
        Task { @MainActor in
            ArtworkPalette.clearCache()
            SynchronizedLyricTextLayout.clearCache()
            LyricRubyLayoutPlanner.clearCaches()
            TimedLyricTextBuilder.clearCache()
        }
        let tierLabel = DeviceMemoryTier.current.label
        Task { @MainActor in
            // 内存治理 fix166：回收面扩到详情会话缓存与
            // LX 预解析暂存。详情缓存清掉后重进详情页
            // 走网络重拉（警告罕见，可接受）；预解析
            // 暂存清掉后下一次交接重新解析，不影响
            // 正在播放的流。
            NeteasePlaylistDetailCache.shared.clear()
            LXPlaylistDetailCache.shared.clear()
            AccountPlaylistTracksCache.shared.clear()
            // fix173：歌手页短时快照缓存（LX/网易云）
            // 同属详情会话缓存面，警告时一并清空，
            // 重进歌手页走网络重拉。
            LXArtistSnapshotCacheReclaimer.clearAll()
            NetEaseArtistPageCache.clear()
            #if os(iOS)
            LXHostCoordinator.shared.handleMemoryWarning()
            #endif
            DiagnosticLogStore.shared.append(
                level: .warning, category: "内存",
                message: "内存警告回收：图片缓存已清空（档位 \(tierLabel)）",
                runCategory: .system)
        }
    }
}
