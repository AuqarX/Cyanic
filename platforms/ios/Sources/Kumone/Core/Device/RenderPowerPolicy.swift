import Foundation

/// 受限判定单一来源（fix227-B 上游省电移植⑤）：
/// 系统低电量、热状态 serious/critical、应用内
/// 省电开关三者任一成立即受限。fix222 的分析/
/// 预取延迟与本轮渲染面降档共用此判定，避免各
/// 面口径漂移（91vrvd `DisplayRefreshPolicy`
/// 的 `isConstrained` 同口径）。
///
/// 应用内开关的存储键与 `AppSettings` 共用：设置
/// 面经 `AppSettings.powerSavingRenderEnabled`
/// 读写（didSet 落盘同键），非 MainActor 的调用
/// 方（预取器、PlayerService 门控）经本策略直读
/// UserDefaults，任一隔离域都读到同一真值。
enum PowerConstraintPolicy {
    static let appPowerSavingDefaultsKey =
        "cyanic.powerSavingRenderEnabled"

    static func isConstrained(
        lowPower: Bool,
        thermalState: ProcessInfo.ThermalState,
        appPowerSaving: Bool
    ) -> Bool {
        lowPower
            || appPowerSaving
            || thermalState.rawValue
                >= ProcessInfo.ThermalState.serious.rawValue
    }

    static var appPowerSavingEnabled: Bool {
        UserDefaults.standard.bool(
            forKey: appPowerSavingDefaultsKey
        )
    }

    /// 实时受限判定：门控点每次读实时状态，状态
    /// 恢复后下一次门控自然放行；需要即时补跑的
    /// 调用方另行监听电源/热状态/开关变化通知。
    static var isConstrainedNow: Bool {
        let info = ProcessInfo.processInfo
        return isConstrained(
            lowPower: info.isLowPowerModeEnabled,
            thermalState: info.thermalState,
            appPowerSaving: appPowerSavingEnabled
        )
    }

    static var isCriticalNow: Bool {
        ProcessInfo.processInfo.thermalState == .critical
    }

    // MARK: - 热降载分档（fix241-C ⑤）

    /// 热降载四档：fair 档即开始动作（此前 fair
    /// 零动作、设备烫手仍全速），serious/低电量/
    /// 应用内省电为受限档，critical 再加强一档。
    /// `isConstrainedNow` 口径不变（受限档及以上，
    /// 渲染降档表不动）；分析/预取/LA/JS/自动
    /// 网络整轮按本分档逐级收，播放本体、下一首
    /// 预备与接缝头尾分析永不延迟（播放底线）。
    enum Tier: Int, Comparable, Sendable {
        case normal = 0
        case fair = 1
        case constrained = 2
        case critical = 3

        static func < (lhs: Tier, rhs: Tier) -> Bool {
            lhs.rawValue < rhs.rawValue
        }

        var logName: String {
            switch self {
            case .normal: return "normal"
            case .fair: return "fair"
            case .constrained: return "constrained"
            case .critical: return "critical"
            }
        }

        /// 非必要分析（智能重排 pick 的新分析）延迟：
        /// fair 起只读缓存分析，恢复到 normal 后补跑。
        var defersNonEssentialAnalysis: Bool { self >= .fair }

        /// 下下首及以后的预取/预解析延迟：fair 起
        /// 只暖下一首（衔接必需），其余等恢复。
        var defersBeyondNextPrefetch: Bool { self >= .fair }

        /// 自动网络整轮暂停（QQ 官方读侧整轮、冷
        /// 启动/回前台自动搜索等非用户发起的整轮）：
        /// fair 起暂停，用户手动搜索/刷新不经此门。
        var pausesAutomaticNetworkRounds: Bool { self >= .fair }

        /// Live Activity 歌词行合并窗（秒）：normal
        /// 沿用 1 秒，fair 起逐级加宽；窗尾尾随推送
        /// 恒带最新行，锁屏行不丢、只晚到窗尾。
        var liveActivityCoalesceWindow: TimeInterval {
            switch self {
            case .normal: return 1
            case .fair: return 1.5
            case .constrained: return 2.5
            case .critical: return 4
            }
        }

        /// LA 锚点漂移强制发布的最小间隔（秒，
        /// fix241-C ⑥）：缓冲停滞时漂移单调增大，
        /// 封顶后至多按此间隔重锚，不逐调用推。
        var liveActivityDriftMinInterval: TimeInterval {
            switch self {
            case .normal, .fair: return 4
            case .constrained: return 6
            case .critical: return 8
            }
        }

        /// 空闲 JS 定时器下限（毫秒）：解析在飞时
        /// 调用方照旧抬升下限保解析时延，只压空闲
        /// 定时器（脚本心跳/轮询）。normal 为 0，
        /// 沿用各运行时现行后台 1 秒下限；fair 起
        /// 逐级抬高，消费方取两者较大值。
        var idleJSTimerFloorMilliseconds: Double {
            switch self {
            case .normal: return 0
            case .fair: return 2_000
            case .constrained: return 5_000
            case .critical: return 10_000
            }
        }
    }

    static func tier(
        lowPower: Bool,
        thermalState: ProcessInfo.ThermalState,
        appPowerSaving: Bool
    ) -> Tier {
        if thermalState == .critical {
            return .critical
        }
        if isConstrained(
            lowPower: lowPower,
            thermalState: thermalState,
            appPowerSaving: appPowerSaving
        ) {
            return .constrained
        }
        if thermalState == .fair {
            return .fair
        }
        return .normal
    }

    /// 实时分档：与 `isConstrainedNow` 同源三输入
    /// （低电量、热状态、应用内省电开关），各面
    /// 门控每次读实时值，恢复后自然放行。
    static var tierNow: Tier {
        let info = ProcessInfo.processInfo
        return tier(
            lowPower: info.isLowPowerModeEnabled,
            thermalState: info.thermalState,
            appPowerSaving: appPowerSavingEnabled
        )
    }

    /// 热状态日志名（fix241-C ⑦ 可见性）。
    static func thermalLogName(
        _ state: ProcessInfo.ThermalState
    ) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown(\(state.rawValue))"
        }
    }
}

/// 渲染面受限降档表与像素预算（fix227-B ⑤⑥）：
/// 正常态全部沿用现行帧率与像素量（观感不变），
/// 受限态统一降档——背景帧率封顶 12fps（标准
/// 档 20→12）、转场档 30fps、像素预算按设备类
/// ×温控封顶。歌词帧率经 `LyricsRefreshRate`
/// 同一受限判定封顶 30fps，Melisma fpsCap 由
/// 有效刷新率派生、同步降档；fix225 静止帧跳过
/// 在其上叠加（静止段停链路、活动段按本表帧率
/// 推进），两机制不冲突。
enum RenderPowerPolicy {
    /// 受限态背景帧率上限：流体/着色器背景的慢
    /// 速形变在 12fps 无肉眼顿挫（现行 critical
    /// 档同值），GPU 与时间线唤醒随之阶梯下降。
    static let constrainedBackgroundFPS: Double = 12
    /// 受限态转场帧率上限：0.4 秒捏合转场保
    /// 30fps 顺滑（91vrvd 流体背景过渡受限档
    /// 同口径），转场结束即回 12fps。
    static let constrainedTransitionFPS: Double = 30

    /// 受限时返回背景时间线间隔（0.85 的 vsync
    /// 安全系数与现行各背景同口径）；非受限返回
    /// nil，调用方走各自现行阶梯、正常态不变。
    static func backgroundFrameInterval(
        constrained: Bool,
        isTransition: Bool = false
    ) -> TimeInterval? {
        guard constrained else { return nil }
        let fps = isTransition
            ? constrainedTransitionFPS
            : constrainedBackgroundFPS
        return 0.85 / fps
    }

    // MARK: - 像素预算 DPR（⑥）

    /// 设备类：物理内存 <5GB 为老机类；屏幕像素
    /// 量 ≥4.0M（iPad Pro 类大屏；Pro Max 的
    /// 3.79M 归手机类）为大屏类；其余为手机类。
    /// 91vrvd `FoliaThermalBudget` 同三分法
    /// （老机/大屏/现代手机）。
    enum DeviceClass {
        case compact
        case large
        case legacy
    }

    static func deviceClass(
        screenPixelArea: Double,
        physicalMemory: UInt64
    ) -> DeviceClass {
        if physicalMemory < 5_000_000_000 {
            return .legacy
        }
        if screenPixelArea >= 4_000_000 {
            return .large
        }
        return .compact
    }

    /// 全幅像素量（点尺寸 × 显示缩放的面积）。
    static func fullPixelArea(
        size: CGSize,
        displayScale: CGFloat
    ) -> Double {
        let scale = max(displayScale, 1)
        return Double(size.width * scale)
            * Double(size.height * scale)
    }

    /// 现行长边像素上限等价的像素预算：长边取
    /// 上限、短边按实际宽高比折算。正常态以此
    /// 为预算时 `sqrt(budget/area)` 与现行长边
    /// 封顶逐像素等价，渲染分辨率不变。
    static func budget(
        forLongEdgeCap cap: CGFloat,
        size: CGSize,
        displayScale: CGFloat
    ) -> Double {
        let scale = max(displayScale, 1)
        let pixelWidth = Double(size.width * scale)
        let pixelHeight = Double(size.height * scale)
        let longest = max(pixelWidth, pixelHeight)
        guard longest > 0 else { return 0 }
        let shortest = min(pixelWidth, pixelHeight)
        let cappedShortest = Double(cap) * shortest / longest
        return Double(cap) * cappedShortest
    }

    /// 受限态像素预算：正常预算 ×0.44（长边
    /// ×0.663，480→318、420→278，与现行低电量
    /// 长边档 320/280 对齐、降一档），critical
    /// ×0.30 再降一档；再与设备类绝对上限取
    /// 小，大屏与高画质档受限时不突破上限（手
    /// 机类上限 110K ≈ 现行高画质低电量档
    /// 480 长边的像素量）。
    static func constrainedBudget(
        normalBudget: Double,
        deviceClass: DeviceClass,
        critical: Bool
    ) -> Double {
        let factor: Double = critical ? 0.30 : 0.44
        let ceiling: Double
        switch deviceClass {
        case .compact:
            ceiling = 110_000
        case .large:
            ceiling = 160_000
        case .legacy:
            ceiling = 70_000
        }
        return min(
            normalBudget * factor,
            critical ? ceiling * 0.7 : ceiling
        )
    }

    /// 像素预算反推渲染缩放 `sqrt(budget/area)`：
    /// 封顶 1（预算够全幅时不降），长边保底
    /// 160px 防极端宽高比糊成色块（预算本身已
    /// 保证长边在 260px 量级以上，保底仅兜底）。
    static func renderScale(
        size: CGSize,
        displayScale: CGFloat,
        budget: Double
    ) -> CGFloat {
        let area = fullPixelArea(
            size: size,
            displayScale: displayScale
        )
        guard area > 0, budget > 0 else { return 1 }
        if budget >= area { return 1 }
        let scale = (budget / area).squareRoot()
        let pixelScale = max(displayScale, 1)
        let longest = Double(
            max(size.width, size.height) * pixelScale
        )
        let floorScale = longest > 0 ? 160.0 / longest : 0
        return CGFloat(min(1, max(scale, floorScale)))
    }

    /// 预算下的渲染点尺寸：缩放后向上取整到整
    /// 点，与现行长边封顶的取整口径一致。
    static func renderPointSize(
        for size: CGSize,
        displayScale: CGFloat,
        budget: Double
    ) -> CGSize {
        guard size.width > 0, size.height > 0 else {
            return CGSize(width: 1, height: 1)
        }
        let scale = renderScale(
            size: size,
            displayScale: displayScale,
            budget: budget
        )
        if scale >= 0.999 { return size }
        return CGSize(
            width: max((size.width * scale).rounded(.up), 1),
            height: max((size.height * scale).rounded(.up), 1)
        )
    }

    /// 舞台背景像素吞吐预算：舞台画布的 drawable
    /// 由 Melisma 包持有、宿主无空间分辨率旋钮，
    /// 预算以有效帧率落地——受限时背景有效帧率
    /// 封顶 12fps（与流体背景受限档同值），
    /// critical 封顶 10fps（现行 30÷3 同值）。
    /// 返回 (preferred 上限, 有效帧率上限)；调用
    /// 方以 stride = ceil(preferred/有效上限)
    /// 反推隔帧数（下限 3、现行值），低画质档
    /// preferred 30 时 stride 保持 3、有效 10。
    static func stageBackdropBudget(
        constrained: Bool,
        critical: Bool
    ) -> (preferredCap: Int, effectiveFPSCap: Int)? {
        if critical {
            return (preferredCap: 30, effectiveFPSCap: 10)
        }
        guard constrained else { return nil }
        return (preferredCap: 60, effectiveFPSCap: 12)
    }
}
