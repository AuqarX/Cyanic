import SwiftUI
#if os(iOS)
import QuartzCore
#endif
import MelismaKit
import MelismaBackground
import MelismaStage

extension Notification.Name {
    /// 播放页收回开始信号（F4-10）：手柄点按、边缘
    /// 手势、手柄起手下滑与程序收回（关闭按钮/
    /// close()）发出；Melisma 表面收到后装转场模糊
    /// 门，交互式收回全程不带全量模糊+辉光。系统
    /// .resizes 从非手柄区起手的下滑无钩子，不发
    /// 本信号（残余，见 NowPlayingPresentation）。
    static let cyanicNowPlayingDismissalBegan = Notification.Name("cyanic.nowPlayingDismissalBegan")
}

struct MelismaLyricsSurface {
    @Environment(\.self) private var environment
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.effectiveLyricsRefreshRate) private var effectiveLyricsRefreshRate
    let lines: [LyricLine]
    let player: PlayerStore
    let settings: AppSettings
    let active: Bool
    let foreground: Color
    var allowsBlur = true
    var horizontalPadding: Double? = nil
    var isInterfaceHidden = false
    /// 滚动活动回调（F4-07）：手动滚动期间节流触发，
    /// 播放页据此重置控件收起计时；与显隐信号分开，
    /// 收起状态下向下浏览不触发（不顶回控件）。
    var onInterfaceInteraction: (() -> Void)? = nil
    var onInterfaceVisibilityChange: ((Bool) -> Void)? = nil
    var onShareLyric: ((LyricLine) -> Void)? = nil

    final class Coordinator: NSObject {
        var lines: [LyricLine] = []
        var hasWordTiming = false
        var duration: TimeInterval = 0
        var seekRevision: Int?
        var lyricTapRevision: Int?
        var advance: Double = 0
        var reduceMotion = false
        var player: PlayerStore?
        var hasLineTapHandler = false
        // Transition blur gate (Coda's LyricBlurGate, host-side):
        // while the player page is expanding/collapsing, a track
        // change installs a new document, or the app is not
        // active, depth blur and glow are shed and the frame cap
        // drops to 60 so the transition never stacks the lyric
        // surface's heaviest passes on the zoom animation. The
        // gate expires on a timer and restores through the 0.12 s
        // blur transition, so recovery fades instead of popping.
        weak var lyricsView: LyricsView?
        var gateUntil: Date?
        var gateTask: Task<Void, Never>?
        var restoreConfiguration: LyricsConfiguration?
        var wasGated = false
        /// Previous `active` value, for wake-entry
        /// detection that does not retrigger on
        /// scenePhase returns (heat fix H19).
        var previousActive: Bool?
        /// End of the post-gate window during which the short
        /// 0.12 s blur transition stays written: Melisma reads
        /// `blurTransition` per frame, so a single restored
        /// frame would hand the fade back to the 0.40 s steady
        /// value almost immediately.
        var restoreBlurUntil: Date?
        var lastScenePhase: ScenePhase = .active
        /// 静止帧跳过（fix225）：静止段内停显示
        /// 链路（automaticDisplayUpdates=false），
        /// 唤醒任务在下一歌词事件时刻恢复；update()
        /// 每次重估，状态变化（滚动/暂停/切歌/门
        /// 控）即取消唤醒并恢复显示链路。
        var staticHoldWakeTask: Task<Void, Never>?
        var staticHoldUntil: TimeInterval?
        var staticHoldRate: Double = 1
        /// 静止预排重估（fix241）：未静止时按门控
        /// 计划在下一落定时刻定时主动重跑 update()
        /// 进入静止段，不等 2Hz 进度发布 tick；
        /// 重估动作由每次 update() 刷新（捕获当次
        /// 更新器快照，设置/播放器为引用类型读现
        /// 值，歌词文档变化必经 update() 换新）。
        var staticReevaluateTask: Task<Void, Never>?
        var staticReevaluateAt: TimeInterval?
        var staticReevaluateRate: Double = 1
        var staticReevaluateAction: (@MainActor () -> Void)?
        // onLineTap 闭包在双端引用这两项（macOS 恒为默认 false/nil），
        // 故不放进 iOS 条件编译块。
        var isInterfaceHidden = false
        var onInterfaceInteraction: (() -> Void)?
        var onInterfaceVisibilityChange: ((Bool) -> Void)?
        #if os(iOS)
        var scrollTracker = LyricsScrollInterfaceVisibilityTracker()
        var hideThreshold: CGFloat = 18
        var onShareLyric: ((LyricLine) -> Void)?
        var hasUserScrollHandler = false
        var hasLongPressHandler = false
        #endif

        override init() {
            super.init()
            // 收回信号（F4-10）：装门并把门控配置直写
            // 表面，不等下一次 SwiftUI 更新——交互式
            // 转场期间 updateUIView 可能不来，update()
            // 里的门控分支等不到应用时机。selector
            // 形式避免 Sendable 闭包捕获非 Sendable
            // 协调器；通知由主线程发出，处理再跳
            // MainActor 与 update() 同域。
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleDismissalSignal),
                name: .cyanicNowPlayingDismissalBegan,
                object: nil
            )
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
            #if os(iOS)
            frameProbeLink?.invalidate()
            #endif
        }

        #if os(iOS)
        /// fix204 电池用量逐字帧探针：表面可见、播放中且
        /// 逐字歌词时挂 CADisplayLink 采样帧间隔。只记
        /// 数不记内容；表面不可见即停，不进后台路径。
        /// fix241 降采样：原探针未设帧率范围、以原生
        /// 120Hz 逐 vsync 回调主线程，且静止停链路段
        /// 不停、自身维持一条显示链路唤醒。现封顶
        /// 10Hz 采样（诊断计数不需要逐帧），静止段
        /// 随显示链路一并停、事件唤醒时恢复。采样口
        /// 径随之变化：异常帧改判采样间隔 >250ms
        /// （显示链路级停滞），不再能分辨 33ms 级单
        /// 帧抖动——电池报告的异常帧数与 fix241 前
        /// 不可直接同口径比较。
        private var frameProbeLink: CADisplayLink?
        private var lastFrameTimestamp: CFTimeInterval = 0
        /// 探针期望态（update() 按可见/播放/逐字置
        /// 位）与静止段停探针标志分开记：静止进入/
        /// 唤醒发生在 update() 之外（定时任务），
        /// 两路都经 refreshFrameProbe 落地。
        private var frameProbeWanted = false
        private var frameProbeStaticHold = false

        @MainActor func updateFrameProbe(active: Bool) {
            frameProbeWanted = active
            refreshFrameProbe()
        }

        @MainActor func setFrameProbeStaticHold(_ holding: Bool) {
            frameProbeStaticHold = holding
            refreshFrameProbe()
        }

        @MainActor private func refreshFrameProbe() {
            if frameProbeWanted && !frameProbeStaticHold {
                guard frameProbeLink == nil else { return }
                let link = CADisplayLink(target: self, selector: #selector(frameProbeTick(_:)))
                link.preferredFrameRateRange = CAFrameRateRange(
                    minimum: 5, maximum: 10, preferred: 10)
                link.add(to: .main, forMode: .common)
                frameProbeLink = link
                lastFrameTimestamp = 0
            } else {
                frameProbeLink?.invalidate()
                frameProbeLink = nil
                lastFrameTimestamp = 0
            }
        }

        @objc private func frameProbeTick(_ link: CADisplayLink) {
            let timestamp = link.timestamp
            if lastFrameTimestamp > 0 {
                let interval = timestamp - lastFrameTimestamp
                let threshold = max(0.25, link.duration * 2.5)
                BatteryUsageStore.shared.noteLyricFrame(abnormal: interval > threshold)
            }
            lastFrameTimestamp = timestamp
        }
        #endif

        @objc private func handleDismissalSignal() {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.armTransitionGate(duration: 0.55)
                self.applyGateNow()
            }
        }

        /// Arms the transition blur gate for `duration`
        /// seconds and schedules the restore. Repeated
        /// arming extends the gate; the restore applies
        /// the latest stored ungated configuration
        /// through the short blur transition.
        @MainActor func armTransitionGate(duration: TimeInterval) {
            let until = Date().addingTimeInterval(duration)
            if let existing = gateUntil, existing > until { return }
            gateUntil = until
            gateTask?.cancel()
            gateTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(duration))
                guard !Task.isCancelled, let self,
                      let until = self.gateUntil, Date() >= until,
                      let view = self.lyricsView,
                      var restore = self.restoreConfiguration else { return }
                self.gateUntil = nil
                self.wasGated = false
                self.restoreBlurUntil = Date().addingTimeInterval(0.12)
                restore.effects.blurTransition = 0.12
                if view.configuration != restore { view.configuration = restore }
            }
        }

        /// 把门控配置立即直写表面（F4-10）：用最近
        /// 一份未门控配置套用与 update() 门控分支
        /// 相同的削减（关模糊、模糊过渡 0.12、辉光
        /// ×0.35、帧率封顶 60）；恢复由 arm 的定时
        /// 任务负责，update() 后续也会按 gateUntil
        /// 维持门控。尚无未门控配置（表面未更新过）
        /// 时只留 gateUntil，下一次 update() 应用。
        @MainActor func applyGateNow() {
            guard let view = lyricsView,
                  var config = restoreConfiguration else { return }
            config.effects.isBlurEnabled = false
            config.effects.blurTransition = 0.12
            config.effects.glowExposure = min(6, max(0, config.effects.glowExposure * 0.35))
            config.performance.fpsCap = config.performance.fpsCap == 0
                ? 60 : min(config.performance.fpsCap, 60)
            wasGated = true
            if view.configuration != config { view.configuration = config }
        }

        func hasSameLines(as candidate: [LyricLine]) -> Bool {
            guard lines.count == candidate.count else { return false }
            let sameStorage = lines.withUnsafeBufferPointer { lhs in
                candidate.withUnsafeBufferPointer { rhs in
                    lhs.baseAddress == rhs.baseAddress
                }
            }
            if sameStorage { return true }
            return lines == candidate
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// 共享更新路径入口：普通表面以自身环境值组装
    /// 更新器；舞台表面以舞台的环境值组装同一更新器。
    @MainActor func update(
        _ view: LyricsView,
        state: Coordinator,
        hostBlend: Bool = true,
        edgeFades: Bool = false
    ) {
        MelismaSurfaceUpdater(
            environment: environment,
            reduceMotion: reduceMotion,
            scenePhase: scenePhase,
            effectiveLyricsRefreshRate: effectiveLyricsRefreshRate,
            lines: lines,
            player: player,
            settings: settings,
            active: active,
            foreground: foreground,
            allowsBlur: allowsBlur,
            horizontalPadding: horizontalPadding,
            isInterfaceHidden: isInterfaceHidden,
            onInterfaceInteraction: onInterfaceInteraction,
            onInterfaceVisibilityChange: onInterfaceVisibilityChange,
            onShareLyric: onShareLyric
        ).update(
            view,
            state: state,
            hostBlend: hostBlend,
            edgeFades: edgeFades
        )
    }
}

/// Melisma 歌词表面更新器：环境值显式注入，普通表面
/// 与单画布舞台表面共用同一更新逻辑（转场门控/配置/
/// 滚动与点按回调）。舞台表面不是 SwiftUI 注入的
/// Representable 本体，无法靠 @Environment 拿到宿主
/// 环境，故环境值走显式参数。
struct MelismaSurfaceUpdater {
    let environment: EnvironmentValues
    let reduceMotion: Bool
    let scenePhase: ScenePhase
    let effectiveLyricsRefreshRate: LyricsRefreshRate
    let lines: [LyricLine]
    let player: PlayerStore
    let settings: AppSettings
    let active: Bool
    let foreground: Color
    var allowsBlur = true
    var horizontalPadding: Double? = nil
    var isInterfaceHidden = false
    var onInterfaceInteraction: (() -> Void)? = nil
    var onInterfaceVisibilityChange: ((Bool) -> Void)? = nil
    var onShareLyric: ((LyricLine) -> Void)? = nil

    typealias Coordinator = MelismaLyricsSurface.Coordinator

    /// Melisma frame cap from the effective lyric rate
    /// (0 = native ProMotion at 120), with a critical
    /// thermal state pulling the Metal surface to 15 FPS.
    /// The unified power constraint (fix227-B) already
    /// rides in through `effectiveRate` (30 FPS cap), so
    /// the fpsCap degrades in sync with the SwiftUI
    /// timelines; the fix225 static-frame hold overlays
    /// on top of this cap. The default lyric rate
    /// is 120 (fix254 restored the ProMotion
    /// default), so the surface defaults to the
    /// native-rate 0; only an explicit lower user
    /// setting or the constraint cap lowers it.
    private static func energyCappedFPSCap(
        effectiveRate: LyricsRefreshRate
    ) -> Int {
        if ProcessInfo.processInfo.thermalState == .critical {
            return 15
        }
        return effectiveRate == .fps120 ? 0 : effectiveRate.rawValue
    }

    /// 长间奏判定（fix223 F5）：无逐字推进的长
    /// 空白段（前奏、行间长间奏、尾奏）返回真，
    /// 宿主据此把 fpsCap 降到 15。保守口径：
    /// 行间间奏须空白 >3s、且距下一行开始 >1s
    /// （下一行弹簧启动前恢复全帧）、距上一行
    /// 唱完 >0.6s（弹簧落定后才降）；背景和声
    /// 唱段计入唱完时刻。MelismaKit 1.1.1 包内
    /// 无「静止帧跳过」开关（Performance 仅
    /// fpsCap/cacheBudget/overscan/renderScale）；
    /// fix225 起宿主层以 LyricsStaticFrameGate
    /// 判定字间静止段并停启显示链路（见下方静
    /// 止停启段），长间奏仍走本判定降 15fps 保
    /// 间奏点呼吸动画。
    private static func isInLongInterlude(
        lines: [LyricLine],
        time: TimeInterval
    ) -> Bool {
        guard !lines.isEmpty else { return false }
        var active: LyricLine?
        var nextStart: TimeInterval?
        for line in lines {
            if line.time <= time {
                if active == nil || line.time > active!.time {
                    active = line
                }
            } else if nextStart == nil || line.time < nextStart! {
                nextStart = line.time
            }
        }
        guard let active else {
            // 前奏：首行开始尚远才算间奏，贴近首行
            // 时保持全帧迎接第一行弹簧。
            return (nextStart ?? 0) - time > 3.0
        }
        var sungEnd = active.syllables.last?.endTime
            ?? active.duration.map { active.time + $0 }
            ?? nextStart
            ?? active.time
        if let background = active.backgroundVocal {
            let backgroundEnd = background.syllables.last?.endTime
                ?? background.duration.map { background.time + $0 }
                ?? background.time
            sungEnd = max(sungEnd, backgroundEnd)
        }
        guard time > sungEnd + 0.6 else { return false }
        guard let nextStart else {
            // 尾奏：末行唱完且弹簧落定后降帧，
            // 末行停留画面静态、15fps 无观感差。
            return true
        }
        return nextStart - sungEnd > 3.0 && time < nextStart - 1.0
    }

    #if os(iOS)
    private static func melismaFontWeight(for weight: LyricsFontWeight) -> MelismaKit.LyricsFontWeight {
        switch weight {
        case .light: .light
        case .regular: .regular
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        }
    }
    #endif

    /// 共享更新路径：普通表面与单画布舞台表面共用
    /// （舞台表面把同一更新作用在 MelismaStageView 的
    /// lyricsView 上）。hostBlend 为真时混合交给宿主
    /// SwiftUI .plusLighter（普通表面）；舞台内部合成
    /// 时传 false 并启用内置边缘羽化（edgeFades）。
    @MainActor func update(
        _ view: LyricsView,
        state: Coordinator,
        hostBlend: Bool = true,
        edgeFades: Bool = false
    ) {
        // Heat fix H19: display updates stop whenever
        // the scene is not active, not only when the
        // surface itself is inactive — background
        // playback must not keep the Metal surface
        // presenting. Wake-entry detection keys off
        // `active` flips only, so returning to the
        // foreground resumes rendering without
        // replaying the entry animation.
        let displayActive = active && scenePhase == .active
        let becameVisible: Bool
        if let previousActive = state.previousActive {
            becameVisible = active && !previousActive
        } else {
            becameVisible = active && !view.automaticDisplayUpdates
        }
        state.previousActive = active
        // fix241：静止停链路期间不由本处把显示链
        // 路重新打开——原先每次 2Hz update() 先置
        // true、静止段再置 false，停链路段每 0.5s
        // 仍呈现一帧。静止解除由下方静止段 else
        // 分支与事件唤醒任务负责恢复；displayActive
        // 为假（不可见/非前台）时照常关闭。
        if displayActive != view.automaticDisplayUpdates,
           !(displayActive && state.staticHoldUntil != nil) {
            view.automaticDisplayUpdates = displayActive
        }
        guard active else {
            // 表面不可见：静止预排/唤醒任务与帧探
            // 针一并停（原先直接 return，探针与唤醒
            // 任务残留到 dismantle 才清）；回可见时
            // update() 按当时歌词时刻重新预排。
            state.staticHoldWakeTask?.cancel()
            state.staticHoldWakeTask = nil
            state.staticHoldUntil = nil
            state.staticReevaluateTask?.cancel()
            state.staticReevaluateTask = nil
            state.staticReevaluateAt = nil
            #if os(iOS)
            state.setFrameProbeStaticHold(false)
            state.updateFrameProbe(active: false)
            #endif
            return
        }
        state.lyricsView = view
        if becameVisible {
            view.prepareWakeEntryAnimation()
            // Player-page expand transition: shed blur/glow
            // until the zoom settles.
            state.armTransitionGate(duration: 0.55)
        }
        if scenePhase != state.lastScenePhase {
            let returning = scenePhase == .active
            state.lastScenePhase = scenePhase
            if returning { state.armTransitionGate(duration: 0.3) }
        }
        let linesChanged = !state.hasSameLines(as: lines)
        if linesChanged {
            // Track-change document install: the first frames
            // re-layout every row; keep heavy effects off until
            // the new document settles.
            state.armTransitionGate(duration: 0.4)
        }
        if let until = state.gateUntil, Date() >= until { state.gateUntil = nil }
        let gated = scenePhase != .active || state.gateUntil != nil
        if view.reduceMotionOverride != reduceMotion { view.reduceMotionOverride = reduceMotion }
        // 翻译/罗马音开关由 Cyanic 设置单一事实源驱动，关闭 1.x
        // 内置菜单的副行开关项，避免菜单切换后被宿主配置覆盖回旧值。
        if view.showsRowVisibilityMenuItems { view.showsRowVisibilityMenuItems = false }
        let copyTitle = L10n.string("ui.lyrics.copy")
        if view.copyLyricsMenuTitle != copyTitle { view.copyLyricsMenuTitle = copyTitle }
        // 宿主层已施加 .plusLighter（NowPlayingLyricsPage），让
        // 1.x 表面混合交给宿主，避免 Metal 管线与 SwiftUI 双重混合。
        // 舞台模式内部合成（hostBlend=false），混合不交给宿主。
        if view.defersSurfaceBlendToHost != hostBlend {
            view.defersSurfaceBlendToHost = hostBlend
        }

        let color = foreground.resolve(in: environment)
        func ink(_ alpha: Double) -> LyricsColor {
            LyricsColor(Double(color.red), Double(color.green), Double(color.blue), alpha: alpha * Double(color.opacity))
        }
        var config = LyricsConfiguration()
        let profile = settings.appleMusicLyricsMotionProfile
        #if os(iOS)
        // The player already applies the lyric advance to the playback clock,
        // so MelismaKit's own lead-in preprocessing stays off (1.x
        // `isLeadInEnabled`); `bridgeShortGap` still applies. Follow the
        // authored intervals and release each voice when it ends, while
        // bridging brief inter-line breaths (<= 2.0s) so outgoing rows
        // transition directly into the next line instead of shrinking/blurring
        // in place before scrolling away.
        config.behavior.timing.isLeadInEnabled = false
        config.behavior.timing.bridgeShortGap = 1.8
        config.behavior.timing.preservesCompletedParallelHighlight = false
        config.layout.horizontalPadding = horizontalPadding
        config.layout.lineWrapping = .automatic
        config.behavior.interaction.showsTapHighlight = true
        config.typography.fontSize = max(20, (settings.effectiveAppleMusicLyricsPrimaryFontSize * 0.92).rounded())
        config.typography.fontWeight = profile != nil ? MelismaKit.LyricsFontWeight.bold : Self.melismaFontWeight(for: settings.lyricsFontWeight)
        // Melisma 歌词字体恒为苹方（用户 2026-12-20
        // 18:05 定版）：主行/副行/背景行同族，拉丁
        // 与 CJK 同喂 PingFang SC；导入全局字体不
        // 影响歌词字体（fix174 的导入字体喂入按
        // 此定版撤销，AppFont.importedFamilyName
        // 不再喂 Melisma）。
        config.typography.fontFamily = "PingFang SC"
        config.typography.cjkFontFamily = "PingFang SC"
        config.typography.secondaryFontFamily = "PingFang SC"
        config.typography.backgroundFontFamily = "PingFang SC"
        // 0.5.2 的 translationFontWeight 0.55 按 css = 400 + w * 500 换算。
        config.typography.secondaryFontWeight = .css(675)
        // Match Apple Music's ~15pt interlude dots (rendered diameter is
        // `fontSize * 0.3 * interludeDotScale * 0.7`) and promote mid-song
        // interludes into the top focus slot.
        config.layout.interludeDotScale = 2.25
        // 背景行按自身首词时序排位（可位于主行之前），不恒排主行之后。
        config.layout.alwaysPostpositionsBackground = false
        config.motion.focusesInterludeSlot = true
        config.layout.focusAnchor = .top
        config.layout.focusPosition = 0.075
        // 1.x 默认 focusOffset 64pt 会把焦点行再上移；0.5.2 只有
        // alignPosition，归零以保持原焦点几何。
        config.layout.focusOffset = 0
        // Spring cadence cross-checked against Coda/MeloX
        // (gap 0.20–0.75 s → period 0.48–0.75 s, damping ratio
        // 0.90→0.78): Melisma's dynamic cadence uses the same
        // gap window and scales duration 0.82–1.20×, so base
        // 0.50 s lands at period 0.51–0.75 s. Bounce 0.55 maps
        // to damping ratio ≈0.81 at the slow end and ≈0.93 at
        // the fast end (cadence damping scale 1.00–1.15),
        // bracketing Coda's range; the previous 0.34 sat at
        // 0.83–0.96, visibly deader on slow lines.
        // F4-09：自定义动画预设下把 MeloX 滑杆映射到
        // Melisma 弹簧（默认滑杆值恰好回到调校值
        // 0.50/0.55，非自定义预设保持调校值不变）：
        // 落定时间按比例缩放 springDuration；回弹
        // 开关关→0，开→按比例缩放 springBounce 并
        // 钳制。级联延迟类参数 MelismaKit 无对应
        // 接口，设置页已标注仅作用于内置渲染器。
        if profile == nil {
            let durationRatio = settings.lyricsFocusCascadeDuration
                / AppSettings.defaultLyricsFocusCascadeDuration
            config.motion.springDuration = min(1.2, max(0.2, 0.50 * durationRatio))
            if settings.lyricsFocusCascadeBounceEnabled {
                let bounceRatio = settings.lyricsFocusCascadeBounce
                    / AppSettings.defaultLyricsFocusCascadeBounce
                config.motion.springBounce = min(0.9, max(0, 0.55 * bounceRatio))
            } else {
                config.motion.springBounce = 0
            }
        } else {
            config.motion.springDuration = 0.50
            config.motion.springBounce = 0.55
        }
        config.motion.dynamicSpringDuration = true
        // Lower overall intensity slightly for `.plusLighter` additive blending
        // and recess non-focused rows to match Apple Music's depth hierarchy.
        config.appearance.contentOpacity = 0.88
        config.appearance.inactiveRowOpacity = 0.90
        // Give the progressive blur ladder enough duration to show
        // visible optical intermediate states on mobile.
        config.effects.blurTransition = 0.40
        #else
        config.typography.fontSize = settings.lyricsFontSize
        // 同 iOS 口径：Melisma 歌词字体恒为苹方。
        config.typography.fontFamily = "PingFang SC"
        config.typography.cjkFontFamily = "PingFang SC"
        config.typography.secondaryFontFamily = "PingFang SC"
        config.typography.backgroundFontFamily = "PingFang SC"
        config.effects.blurTransition = profile?.focusBlurTransitionDuration ?? 0.12
        #endif
        let blurRadius = profile?.nonFocusedBlurRadius ?? settings.lyricsBlurIntensity
        let maxBlurRadius = profile?.maximumNonFocusedBlurRadius ?? (2 * settings.lyricsBlurIntensity)
        config.effects.blurRadius = blurRadius
        config.effects.maxBlurRadius = maxBlurRadius
        // 1.x 逐行模糊为 base + rowStep * 距离行数（钳制到 max）；
        // 取 step = max - base 复刻 0.5.2 的两档渐进（邻行 base、
        // 次行起达 max），并按距离模糊系数缩放。
        config.effects.blurRowStep = min(8, max(0, (maxBlurRadius - blurRadius) * settings.lyricsDistanceBlurScale))
        config.effects.inactiveRowScale = profile?.deselectedScale
            ?? min(1, max(0.8, 1 / max(1, settings.lyricsCurrentLineScale)))
        config.effects.wordFadeWidth = settings.lyricsHighlightGradientWidth
        config.effects.groupsEmphasisByWord = settings.lyricsLongSyllableDetectionMode == .word
        config.effects.glowExposure = min(6, max(0, settings.lyricsGlowIntensity * 5))
        // 宿主已在 NowPlayingLyricsPage 套了 viewportMask 羽化，
        // 关闭 1.x 内置上下边缘羽化避免双重裁淡。舞台模式
        // 无宿主遮罩，启用内置羽化（近似宿主遮罩口径）。
        config.effects.topEdgeFadeFraction = edgeFades ? 0.06 : 0
        // 底羽化跟随控件显隐：收起态歌词扩展占满，
        // 羽化收窄到 0.08 与宿主遮罩收起口径一致。
        config.effects.bottomEdgeFadeFraction = edgeFades
            ? (isInterfaceHidden ? 0.08 : 0.18)
            : 0
        config.content.showsTranslation = settings.lyricsTranslationEnabled
        config.content.showsRomanization = settings.lyricsRomanizationEnabled
        // Ruby 注音与罗马音同属注音层显隐（fix174）：
        // 跟随罗马音开关，与内置渲染器口径一致。
        config.content.showsRuby = settings.lyricsRomanizationEnabled
        config.content.preferredTranslationLanguage = "zh-Hans"
        // 敏感词过滤（fix174）：设置档位直映射
        // Melisma 的 obscenityFilter。
        config.content.obscenityFilter = switch settings.melismaObscenityFilter {
        case .disabled: .disabled
        case .partial: .partial
        case .full: .full
        }
        config.effects.forcesLineTiming = !settings.lyricsWordByWord
        config.motion.isSpringEnabled = !reduceMotion
        config.effects.isInactiveRowScaleEnabled = !reduceMotion
        config.effects.isBlurEnabled = allowsBlur && !reduceMotion && blurRadius > 0
        config.effects.isGlowEnabled = settings.lyricsGlowEnabled && !reduceMotion
        #if os(iOS)
        config.typography.secondaryFontSize = (config.typography.fontSize ?? 30) * min(settings.lyricsTranslationFontScale * 0.89, 0.58)
        #else
        config.typography.secondaryFontSize = (config.typography.fontSize ?? 30) * settings.lyricsTranslationFontScale
        #endif
        // 手动浏览后恢复跟随的等待与 Cyanic 歌词设置同口径；
        // 长尾奏自动退场为 1.x 新增行为，保持 0.5.2 的末行停留。
        config.behavior.interaction.browseResumeDelay = settings.lyricsAutoFollow ? settings.lyricsFollowDelay : nil
        config.behavior.outro.autoHide = false
        // fps120 走设备原生 ProMotion（1.x fpsCap 0 = 跟随原生刷新率）。
        // The effective rate already folds in the user's setting
        // plus Low Power / serious-thermal caps; a critical
        // thermal state pulls the Metal surface to 15 FPS.
        var fpsCap = Self.energyCappedFPSCap(
            effectiveRate: effectiveLyricsRefreshRate
        )
        // 间奏降帧（fix223 F5）：长间奏段无逐字推进，
        // fpsCap 降至 15（间奏点动画为秒级呼吸、
        // 15fps 无顿挫）；转场门控期与手动浏览期
        // 不降（门控自有 60 封顶、浏览滚动需全帧，
        // isFollowing 为假即用户在手动浏览）。本
        // 更新随播放进度发布节拍到达（约 10Hz），
        // 间奏起止的帧率切换延迟 ≤100ms，下一行
        // 开始前 1s 已恢复全帧、弹簧不受影响。
        if !gated, player.isPlaying, view.isFollowing,
           Self.isInLongInterlude(
            lines: lines,
            time: max(0, player.estimatedProgress() + state.advance)
           ) {
            fpsCap = fpsCap == 0 ? 15 : min(fpsCap, 15)
        }
        config.performance.fpsCap = fpsCap
        var palette = LyricsPalette()
        palette.mainActive = ink(1)
        #if os(iOS)
        palette.mainInactive = ink(0.26)
        palette.lineTimingInactive = ink(0.26)
        palette.secondary = ink(0.26)
        #else
        palette.mainInactive = ink(0.58)
        palette.lineTimingInactive = ink(0.58)
        palette.secondary = ink(settings.lyricsTranslationOpacity)
        #endif
        palette.lineTimingSecondary = ink(0.56)
        palette.backgroundActive = ink(0.86)
        palette.backgroundInactive = ink(0.55)
        palette.backgroundKaraoke = ink(0.9)
        palette.emphasisGlow = ink(1)
        config.appearance.palette = palette
        // Transition blur gate: keep the ungated configuration
        // for the timer restore, then shed the heavy passes
        // while gated. Blur fades through the 0.12 s transition
        // in both directions (Coda's restore timing), glow is
        // scaled down rather than cut, and the frame cap drops
        // to 60 for the transition's duration.
        state.restoreConfiguration = config
        if gated {
            config.effects.isBlurEnabled = false
            config.effects.blurTransition = 0.12
            config.effects.glowExposure = min(6, max(0, config.effects.glowExposure * 0.35))
            config.performance.fpsCap = config.performance.fpsCap == 0
                ? 60 : min(config.performance.fpsCap, 60)
        } else {
            if state.wasGated {
                state.restoreBlurUntil = Date().addingTimeInterval(0.12)
            }
            if let restoreUntil = state.restoreBlurUntil {
                if Date() < restoreUntil {
                    config.effects.blurTransition = 0.12
                } else {
                    state.restoreBlurUntil = nil
                }
            }
        }
        state.wasGated = gated
        if view.configuration != config { view.configuration = config }
        // 静止帧跳过（fix225，fix241 改事件预排）：
        // 字间已落定的静止段停显示链路，下一歌词
        // 事件时刻由唤醒任务恢复，事件帧零延迟呈
        // 现（渲染器按时钟样本插值，恢复首帧即事
        // 件时刻画面）；未静止时按门控计划在下一
        // 落定时刻定时主动重估进入静止段，不等
        // 2Hz 进度发布 tick（原判定窗口被 2Hz 节
        // 拍漏检 1s 级字间间隙）。长间奏不进静止
        // 停启——间奏点呼吸动画走 fix223 的
        // 15fps；手动浏览、转场门控、暂停与非逐
        // 字歌词不进。开关关时恒不进，行为与
        // fix223 一致。静止解除（滚动/暂停/切歌/
        // 门控/开关关）经 update() 重估取消唤醒与
        // 预排并恢复显示链路；seek/变速同理由计
        // 划时刻变化触发重排。
        let lyricTimeNow = max(0, player.estimatedProgress() + state.advance)
        let staticPlan: LyricsStaticFrameGate.Plan = {
            guard settings.lyricsStaticFrameSkipEnabled,
                  displayActive,
                  !gated,
                  player.isPlaying,
                  view.isFollowing,
                  state.hasWordTiming,
                  !Self.isInLongInterlude(
                    lines: lines,
                    time: lyricTimeNow
                  ) else { return LyricsStaticFrameGate.Plan() }
            return LyricsStaticFrameGate.plan(
                lines: lines,
                time: lyricTimeNow
            )
        }()
        // 预排/唤醒后的重估动作：以当次更新器快
        // 照重跑 update()（环境值为快照、仅供颜
        // 色解析；设置与播放器为引用类型读现值；
        // 文档变化必经 update() 刷新本动作）。
        state.staticReevaluateAction = { [weak state, weak view] in
            guard let state, let view,
                  state.previousActive == true,
                  state.lastScenePhase == .active else { return }
            self.update(
                view,
                state: state,
                hostBlend: hostBlend,
                edgeFades: edgeFades
            )
        }
        if let staticUntil = staticPlan.holdUntil {
            if view.automaticDisplayUpdates {
                view.automaticDisplayUpdates = false
            }
            #if os(iOS)
            state.setFrameProbeStaticHold(true)
            #endif
            if state.staticReevaluateAt != nil {
                state.staticReevaluateAt = nil
                state.staticReevaluateTask?.cancel()
                state.staticReevaluateTask = nil
            }
            let rate = max(player.playbackRate, 0.1)
            if state.staticHoldUntil != staticUntil
                || state.staticHoldRate != rate {
                state.staticHoldUntil = staticUntil
                state.staticHoldRate = rate
                state.staticHoldWakeTask?.cancel()
                let delay = max((staticUntil - lyricTimeNow) / rate, 0.01)
                state.staticHoldWakeTask = Task { @MainActor [weak state, weak view] in
                    try? await Task.sleep(
                        for: .seconds(delay)
                    )
                    guard !Task.isCancelled,
                          let state, let view else { return }
                    state.staticHoldUntil = nil
                    state.staticHoldWakeTask = nil
                    #if os(iOS)
                    state.setFrameProbeStaticHold(false)
                    #endif
                    if state.previousActive == true,
                       state.lastScenePhase == .active {
                        view.automaticDisplayUpdates = true
                        // 事件时刻立即重估：预排下一静
                        // 止段的落定重估，链式事件驱动
                        // 不靠 2Hz tick 补挂。
                        state.staticReevaluateAction?()
                    }
                }
            }
        } else {
            if state.staticHoldUntil != nil {
                state.staticHoldUntil = nil
                state.staticHoldWakeTask?.cancel()
                state.staticHoldWakeTask = nil
                #if os(iOS)
                state.setFrameProbeStaticHold(false)
                #endif
                if view.automaticDisplayUpdates != displayActive {
                    view.automaticDisplayUpdates = displayActive
                }
            }
            if let reevaluateAt = staticPlan.reevaluateAt {
                let rate = max(player.playbackRate, 0.1)
                if state.staticReevaluateAt != reevaluateAt
                    || state.staticReevaluateRate != rate {
                    state.staticReevaluateAt = reevaluateAt
                    state.staticReevaluateRate = rate
                    state.staticReevaluateTask?.cancel()
                    // +15ms 余量确保重估时刻已越过落
                    // 定点（时钟漂移下不提前判负）。
                    let delay = max((reevaluateAt - lyricTimeNow) / rate, 0.01) + 0.015
                    state.staticReevaluateTask = Task { @MainActor [weak state] in
                        try? await Task.sleep(
                            for: .seconds(delay)
                        )
                        guard !Task.isCancelled,
                              let state else { return }
                        // 先清预排登记再重估：漂移下计
                        // 划仍为同一时刻时能重新挂任务，
                        // 不因登记相等而漏挂。
                        state.staticReevaluateAt = nil
                        state.staticReevaluateTask = nil
                        state.staticReevaluateAction?()
                    }
                }
            } else if state.staticReevaluateAt != nil {
                state.staticReevaluateAt = nil
                state.staticReevaluateTask?.cancel()
                state.staticReevaluateTask = nil
            }
        }
        // The renderer interpolates between the player's published clock samples.
        _ = player.progress
        let changed = linesChanged
        if changed { state.hasWordTiming = lines.contains(where: \.isSyllableSynced) }
        let advance = settings.effectiveLyricsAdvanceTime(hasSyllableSyncedLyrics: state.hasWordTiming)
        state.advance = advance
        state.reduceMotion = reduceMotion
        state.player = player
        #if os(iOS)
        state.updateFrameProbe(
            active: displayActive && player.isPlaying && state.hasWordTiming)
        #endif
        #if os(iOS)
        state.hideThreshold = CGFloat(settings.appleMusicLyricsScrollHideThreshold)
        state.isInterfaceHidden = isInterfaceHidden
        state.onInterfaceInteraction = onInterfaceInteraction
        state.onInterfaceVisibilityChange = onInterfaceVisibilityChange
        state.onShareLyric = onShareLyric
        let wantsUserScroll = onInterfaceVisibilityChange != nil
            || onInterfaceInteraction != nil
        if wantsUserScroll != state.hasUserScrollHandler {
            state.hasUserScrollHandler = wantsUserScroll
            view.onUserScroll = wantsUserScroll ? { [weak state] event in
                guard let state else { return }
                switch event.phase {
                case .began:
                    state.scrollTracker.begin(isInterfaceVisible: !state.isInterfaceHidden)
                    // F4-07：手指落下即重置收起计时，后续
                    // 位移在 .changed 节流续喂。控件已收起
                    // 时不喂，向下浏览不顶回控件。
                    if !state.isInterfaceHidden {
                        state.onInterfaceInteraction?()
                    }
                case .changed:
                    if !state.isInterfaceHidden,
                       state.scrollTracker.noteScrollActivity() {
                        state.onInterfaceInteraction?()
                    }
                    if let shows = state.scrollTracker.update(
                        offsetDelta: CGFloat(event.delta),
                        hideThreshold: state.hideThreshold
                    ) {
                        state.onInterfaceVisibilityChange?(shows)
                    }
                case .ended:
                    state.scrollTracker.end()
                }
            } : nil
        }
        let wantsLongPress = settings.lyricsLongPressToShare && onShareLyric != nil
        if wantsLongPress != state.hasLongPressHandler {
            state.hasLongPressHandler = wantsLongPress
            view.onLongPress = wantsLongPress ? { [weak state] event in
                // 1.x 预处理会重排行序，groupIndex 不可直接索引原数组；
                // 用文档构建时写入的 sourceID（Cyanic 行下标）映射回原行。
                guard let state, let sourceID = event.sourceID,
                      let index = Int(sourceID), state.lines.indices.contains(index) else { return }
                let line = state.lines[index]
                guard line.text.count <= LyricsSelectionManager.defaultCharacterLimit else { return }
                state.onShareLyric?(line)
            } : nil
        }
        #endif
        // 行点按处理器恒装：tapToSeek 关时点按只
        // 恢复控件/重置计时，不 seek（开关在点按
        // 时刻读现行设置，不靠装载时捕获）。
        if !state.hasLineTapHandler {
            state.hasLineTapHandler = true
            view.onLineTap = { [weak view, weak state] event in
                guard let state, let player = state.player else { return }
                // 控件收起状态下点按只恢复控件，不 seek。
                if state.isInterfaceHidden {
                    state.onInterfaceVisibilityChange?(true)
                    return
                }
                guard AppSettings.shared.lyricsTapToSeek else {
                    state.onInterfaceInteraction?()
                    return
                }
                state.onInterfaceInteraction?()
                // Capture playing intent before `player.seek(to:)` transitions the
                // engine into `.loading` (which transiently flips `isPlaying` false).
                let wasPlaying = player.isPlaying || player.isLoading
                // seekTime 为源媒体时间（seekOffset 为 0，宿主自理提前量）。
                player.seek(to: event.seekTime)
                state.lyricTapRevision = player.seekRevision
                state.seekRevision = player.seekRevision
                let targetTime = max(0, event.seekTime + state.advance)
                if let view {
                    _ = view.synchronize(
                        time: targetTime,
                        playing: wasPlaying,
                        rate: player.playbackRate,
                        seek: true,
                        motion: state.reduceMotion ? .immediate : .cascade
                    )
                    if !wasPlaying && !view.bounds.isEmpty {
                        view.render(at: CACurrentMediaTime())
                    }
                }
            }
        }
        let time = max(0, player.estimatedProgress() + advance)
        // Keep the lyric surface in playing presentation during the brief
        // `.loading` seek buffer after tapping a lyric so rows do not briefly
        // unscale/expand and snap back.
        let playing = player.isPlaying || (player.isLoading && state.lyricTapRevision == player.seekRevision)
        let duration = Double(player.currentSong?.durationMS ?? 0) / 1000
        if changed {
            state.lines = lines
            state.duration = duration
            view.install(document: LyricsDocument(lines: lines, duration: duration),
                         mediaDuration: duration > 0 ? duration : nil, time: time, playing: playing)
            if !playing && !view.bounds.isEmpty {
                _ = view.synchronize(time: time, playing: false, rate: player.playbackRate, seek: true, motion: .immediate)
                view.render(at: CACurrentMediaTime())
            }
        } else {
            if state.duration != duration {
                // 1.x 可单独补总时长，不重装文档、不重置滚动位置。
                state.duration = duration
                view.setMediaDuration(duration > 0 ? duration : nil)
            }
            let seek = becameVisible || state.seekRevision != player.seekRevision
            let lyricTap = !becameVisible && seek && state.lyricTapRevision == player.seekRevision
            _ = view.synchronize(time: time, playing: playing, rate: player.playbackRate, seek: seek, motion: lyricTap && !reduceMotion ? .cascade : .immediate)
            if seek && !playing && !view.bounds.isEmpty {
                view.render(at: CACurrentMediaTime())
            }
        }
        state.seekRevision = player.seekRevision
    }
}

#if os(iOS)
extension MelismaLyricsSurface: UIViewRepresentable {
    func makeUIView(context: Context) -> LyricsView { LyricsView(frame: .zero) }
    func updateUIView(_ view: LyricsView, context: Context) { update(view, state: context.coordinator) }
    static func dismantleUIView(_ view: LyricsView, coordinator: Coordinator) {
        coordinator.gateTask?.cancel()
        coordinator.staticHoldWakeTask?.cancel()
        coordinator.staticReevaluateTask?.cancel()
        #if os(iOS)
        MainActor.assumeIsolated { coordinator.updateFrameProbe(active: false) }
        #endif
        view.releaseRenderingResources()
    }
}

/// MelismaStage 单画布舞台表面（2026-12-18 全量接入）：
/// 流体背景与歌词在同一 Metal 画布合成（单 drawable、
/// 单命令缓冲），歌词驱动复用 MelismaLyricsSurface 的
/// 共享更新路径（转场门控/配置/滚动与点按回调全保留），
/// 仅混合改内部合成、边缘羽化改内置。舞台铺满播放页，
/// 歌词布局区由 lyricsFrame 指定（歌词页占位经偏好键
/// 上报的全局帧；舞台原点为屏幕原点，两坐标系一致）。
struct MelismaStageSurface {
    @Environment(\.self) private var environment
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.effectiveLyricsRefreshRate) private var effectiveLyricsRefreshRate
    let lines: [LyricLine]
    let player: PlayerStore
    let settings: AppSettings
    let active: Bool
    let isPlaying: Bool
    let artwork: CGImage?
    /// 歌词布局区（舞台坐标）；零矩形表示尚未量测，
    /// 舞台按全幅布局兜底。
    let lyricsFrame: CGRect
    /// 歌词水平内边距（与普通表面同口径：竖屏 32、
    /// 横屏 20），由歌词页占位随帧一并上报。
    var horizontalPadding: Double = 32
    var isInterfaceHidden = false
    var onInterfaceInteraction: (() -> Void)? = nil
    var onInterfaceVisibilityChange: ((Bool) -> Void)? = nil
    var onShareLyric: ((LyricLine) -> Void)? = nil

    func makeCoordinator() -> MelismaLyricsSurface.Coordinator {
        MelismaLyricsSurface.Coordinator()
    }

    @MainActor func updateStage(
        _ view: MelismaStageView,
        state: MelismaLyricsSurface.Coordinator
    ) {
        let updater = MelismaSurfaceUpdater(
            environment: environment,
            reduceMotion: reduceMotion,
            scenePhase: scenePhase,
            effectiveLyricsRefreshRate: effectiveLyricsRefreshRate,
            lines: lines,
            player: player,
            settings: settings,
            active: active,
            foreground: .white,
            horizontalPadding: horizontalPadding,
            isInterfaceHidden: isInterfaceHidden,
            onInterfaceInteraction: onInterfaceInteraction,
            onInterfaceVisibilityChange: onInterfaceVisibilityChange,
            onShareLyric: onShareLyric
        )
        // 先落封面/舞台配置再更新歌词，避免首帧以旧
        // 封面渲染一帧后修正。
        if view.artwork !== artwork {
            view.artwork = artwork
        }
        let configuration = stageConfiguration
        if view.stageConfiguration != configuration {
            view.stageConfiguration = configuration
        }
        if view.isPlaying != isPlaying {
            view.isPlaying = isPlaying
        }
        // 音乐响应电平（fix174）：舞台此前只设
        // audioReactivity 灵敏度、从未喂电平，响应
        // 恒为零。provider 逐帧读播放链三频段频谱
        // 快照（原子读、无分配），映射到 Melisma
        // 四频段；频谱观察的启停由舞台背景视图的
        // 生命周期管理。仅在 nil 态变化时赋值，
        // 避免每次更新重挂 willRenderFrame。
        let wantsEnergy = settings.playerBackgroundAudioResponseEnabled
        if wantsEnergy != (view.audioEnergyProvider != nil) {
            if wantsEnergy {
                let store = player
                view.audioEnergyProvider = {
                    let spectrum = store.currentAudioSpectrum
                    return BackdropAudioEnergy(
                        bass: spectrum.low,
                        lowMid: spectrum.mid,
                        midHigh: (spectrum.mid + spectrum.high) / 2,
                        presence: spectrum.high
                    )
                }
            } else {
                view.audioEnergyProvider = nil
                view.audioEnergy = .zero
            }
        }
        updater.update(
            view.lyricsView,
            state: state,
            hostBlend: false,
            edgeFades: true
        )
    }

    /// 舞台背景参数映射与流体背景样式同口径（色彩/
    /// 动态速度/画质/音乐响应）；背景隔帧渲染（stride
    /// 3，fix223 F6：歌词沉浸时背景大面积被遮，
    /// 有效帧率 standard 20 / high 40 / 热档封顶
    /// 后 10–20）与歌词帧率分工。减少动态效果
    /// 时流动归零。
    @MainActor private var stageConfiguration: MelismaStageConfiguration {
        var backdrop = BackdropConfiguration.standard
        backdrop.saturation =
            Float(settings.playerBackgroundSaturation) * 1.8
        backdrop.flowSpeed = reduceMotion
            ? 0
            : Float(settings.playerBackgroundMotionIntensity)
        backdrop.audioReactivity =
            settings.playerBackgroundAudioResponseEnabled ? 0.85 : 0
        switch settings.playerBackgroundRenderQuality {
        case .automatic, .standard:
            backdrop.preferredFramesPerSecond = 60
        case .high:
            backdrop.preferredFramesPerSecond = 120
        case .low:
            backdrop.preferredFramesPerSecond = 30
        }
        // Heat fix H18: the stage backdrop joins the
        // thermal/low-power caps (it previously read
        // neither). fix227-B unifies the constraint
        // (Low Power, serious-or-worse thermal, or the
        // in-app power-saving switch) and lands the
        // pixel budget as throughput: the stage drawable
        // is package-owned with no host spatial knob, so
        // the constrained budget caps the effective
        // backdrop rate at 12 FPS (critical 10, as
        // before) and the stride is derived from it.
        // Normal state keeps stride 3 and the quality
        // rates untouched. The backdrop view's
        // thermal/low-power state (and the settings
        // switch read above) drives the SwiftUI update
        // that recomputes this configuration.
        let processInfo = ProcessInfo.processInfo
        var backdropFrameStride = 3
        if let budget = RenderPowerPolicy.stageBackdropBudget(
            constrained: PowerConstraintPolicy.isConstrained(
                lowPower: processInfo.isLowPowerModeEnabled,
                thermalState: processInfo.thermalState,
                appPowerSaving: settings.powerSavingRenderEnabled
            ),
            critical: processInfo.thermalState == .critical
        ) {
            backdrop.preferredFramesPerSecond = min(
                backdrop.preferredFramesPerSecond,
                budget.preferredCap
            )
            backdropFrameStride = max(
                3,
                Int(
                    (
                        Double(backdrop.preferredFramesPerSecond)
                            / Double(budget.effectiveFPSCap)
                    ).rounded(.up)
                )
            )
        }
        return MelismaStageConfiguration(
            backdrop: backdrop,
            backdropFrameStride: backdropFrameStride,
            isPlaying: isPlaying,
            lyricsFrame: lyricsFrame == .zero ? nil : lyricsFrame
        )
    }
}

extension MelismaStageSurface: UIViewRepresentable {
    func makeUIView(context: Context) -> MelismaStageView {
        let view = MelismaStageView(frame: .zero)
        updateStage(view, state: context.coordinator)
        return view
    }

    func updateUIView(_ view: MelismaStageView, context: Context) {
        updateStage(view, state: context.coordinator)
    }

    static func dismantleUIView(
        _ view: MelismaStageView,
        coordinator: MelismaLyricsSurface.Coordinator
    ) {
        coordinator.gateTask?.cancel()
        coordinator.staticHoldWakeTask?.cancel()
        coordinator.staticReevaluateTask?.cancel()
        #if os(iOS)
        MainActor.assumeIsolated { coordinator.updateFrameProbe(active: false) }
        #endif
        view.releaseRenderingResources()
    }
}
#else
extension MelismaLyricsSurface: NSViewRepresentable {
    func makeNSView(context: Context) -> LyricsView { LyricsView(frame: .zero) }
    func updateNSView(_ view: LyricsView, context: Context) { update(view, state: context.coordinator) }
    static func dismantleNSView(_ view: LyricsView, coordinator: Coordinator) {
        coordinator.gateTask?.cancel()
        coordinator.staticHoldWakeTask?.cancel()
        coordinator.staticReevaluateTask?.cancel()
        view.releaseRenderingResources()
    }
}
#endif
