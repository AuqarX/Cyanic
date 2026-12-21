import CoreImage
import CoreText
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// 辉光预渲染字形（fix223 F4）：逐字文本与时序，
/// 由 SynchronizedLyricText 按构建器同口径展开；
/// 渲染器按时序属性反查字形、取缓存纹理。
nonisolated struct LyricGlowGlyph: Equatable, Sendable {
    let text: String
    let startTime: TimeInterval
    let endTime: TimeInterval
    let syllableStartTime: TimeInterval
    let syllableEndTime: TimeInterval
    let characterIndex: Int
    let characterCount: Int
}

/// 辉光纹理字形颜色（主行 foreground 解析值）。
nonisolated struct LyricGlowGlyphColor: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double
}

/// 字形反查键：时序属性与字形表同字段精确匹配
/// （两边时序算术同口径，Double 相等可靠）。
fileprivate struct GlyphKey: Hashable {
    let startTime: TimeInterval
    let endTime: TimeInterval
    let syllableStartTime: TimeInterval
    let syllableEndTime: TimeInterval
    let characterIndex: Int
    let characterCount: Int

    init(_ timing: LyricTimingTextAttribute) {
        startTime = timing.startTime
        endTime = timing.endTime
        syllableStartTime = timing.syllableStartTime
        syllableEndTime = timing.syllableEndTime
        characterIndex = timing.characterIndex
        characterCount = timing.characterCount
    }

    init(_ glyph: LyricGlowGlyph) {
        startTime = glyph.startTime
        endTime = glyph.endTime
        syllableStartTime = glyph.syllableStartTime
        syllableEndTime = glyph.syllableEndTime
        characterIndex = glyph.characterIndex
        characterCount = glyph.characterCount
    }
}

nonisolated struct LyricTimingTextAttribute: TextAttribute, Hashable, Sendable {
    let startTime: TimeInterval
    let endTime: TimeInterval
    let syllableStartTime: TimeInterval
    let syllableEndTime: TimeInterval
    let characterIndex: Int
    let characterCount: Int
    let wordStartTime: TimeInterval
    let wordEndTime: TimeInterval
    let wordCharacterIndex: Int
    let wordCharacterCount: Int
    let usesWordTimingForLongTone: Bool
    let isWhitespace: Bool
}

/// Absolute alpha endpoints used while a lyric line gains focus. Apple Music
/// animates the played and upcoming glyph colors on the same line-change
/// spring. The upcoming renderer sits inside the line's outer opacity, so it
/// must compensate for that parent alpha instead of multiplying a second
/// independent fade onto it.
struct LyricFocusOpacityEndpoints: Equatable, Sendable {
    let deselected: Double
    let selected: Double
    let selectedUpcoming: Double

    func relativeUpcomingOpacity(at progress: Double) -> Double {
        let progress = Self.unitProgress(progress)
        let outerOpacity = Self.interpolate(
            from: deselected,
            to: selected,
            progress: progress
        )
        let absoluteUpcomingOpacity = Self.interpolate(
            from: deselected,
            to: selectedUpcoming,
            progress: progress
        )
        guard outerOpacity > 0 else { return 0 }
        return Self.unitProgress(absoluteUpcomingOpacity / outerOpacity)
    }

    private static func interpolate(
        from start: Double,
        to end: Double,
        progress: Double
    ) -> Double {
        start + (end - start) * progress
    }

    private static func unitProgress(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }
}

/// Renders timed lyric runs in the coordinates supplied by SwiftUI.
/// Each glyph keeps its unplayed style while the played style is revealed
/// horizontally across it. Long tones use a staggered per-character emphasis
/// envelope: every glyph expands around its own center, blooms, then settles
/// while the following glyphs enter the same animation. Glow and text stay
/// composited through all transforms.
struct LyricGlowTextRenderer: TextRenderer {
    struct Style: Equatable, Sendable {
        let glowRadius: CGFloat
        let glowOpacity: Double
        let glowsLongSyllablesOnly: Bool
        let longSyllableDetectionMode:
            LyricsLongSyllableDetectionMode
        let longSyllableDurationThreshold: TimeInterval
        let unplayedOpacity: Double
        let focusOpacityEndpoints: LyricFocusOpacityEndpoints?
        let maximumUnplayedBlurRadius: CGFloat
        let playedRise: CGFloat
        let maximumLongSyllableScale: CGFloat
        let longSyllableExpansionPadding: CGFloat
        let highlightGradientWidth: CGFloat
        let lineProgressionGradientFeather: CGFloat?
        let highlightGradientReduction: CGFloat
        let lineFinishProgressAnimationDuration: TimeInterval?
        let liftMode: LyricsLiftMode
        /// 辉光预渲染字形参数（fix223 F4）：与主行
        /// 实际渲染字体/颜色一致，纹理按此光栅化。
        /// 带默认值：未传参的既有构造点保持源兼容，
        /// 字号 0 时纹理路自动禁用、回退滤镜路。
        var glyphFontSize: CGFloat = 0
        var glyphFontWeight: LyricsFontWeight = .bold
        var glyphColor: LyricGlowGlyphColor = LyricGlowGlyphColor(
            red: 1, green: 1, blue: 1, alpha: 1)

        fileprivate var drawsGlow: Bool {
            glowRadius > 0 && glowOpacity > 0
        }
    }

    struct LayoutConfiguration: Equatable, Sendable {
        let width: CGFloat?
        let centersLines: Bool
        let trailingVisualOverflow: CGFloat

        init(
            width: CGFloat?,
            centersLines: Bool,
            trailingVisualOverflow: CGFloat = 0
        ) {
            self.width = width
            self.centersLines = centersLines
            self.trailingVisualOverflow = trailingVisualOverflow
        }

        fileprivate var constrainedWidth: CGFloat? {
            guard let width, width.isFinite, width > 0 else { return nil }
            return width
        }
    }

    static let glowTailDuration: TimeInterval = 0.55

    var playbackTime: TimeInterval
    let style: Style
    let layoutConfiguration: LayoutConfiguration
    let appliesTimingEffects: Bool
    var timingEffectsStrength: Double
    /// 辉光预渲染字形表（fix223 F4）；为空时辉光
    /// 与未唱模糊回退逐帧滤镜路（行为与旧版一致）。
    var glowGlyphs: [LyricGlowGlyph] = []

    var animatableData: AnimatablePair<Double, Double> {
        get {
            AnimatablePair(
                playbackTime,
                timingEffectsStrength
            )
        }
        set {
            playbackTime = newValue.first
            timingEffectsStrength = newValue.second
        }
    }

    var displayPadding: EdgeInsets {
        let padding = style.glowRadius * Metrics.displayPaddingMultiplier
        let expansionPadding = max(style.longSyllableExpansionPadding, 0)
        return EdgeInsets(
            top: padding + max(style.playedRise, 0) + expansionPadding,
            leading: padding + expansionPadding,
            bottom: padding + expansionPadding,
            trailing:
                padding
                + expansionPadding
                + max(layoutConfiguration.trailingVisualOverflow, 0)
        )
    }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        let effectsStrength = effectiveTimingEffectsStrength
        if layoutConfiguration.centersLines {
            // TextRenderer offsets drawing by its leading display padding.
            // Left-aligned lyrics have their own inset, but centered
            // lyrics need that rasterization-only padding removed so the
            // visible glyph bounds stay on the SwiftUI layout center.
            context.translateBy(x: -displayPadding.leading, y: 0)
        }

        let drawingScale = LyricLineFitting.drawingScale(
            for: layout,
            constrainedWidth: layoutConfiguration.constrainedWidth,
            trailingSafety: style.longSyllableExpansionPadding
        )
        let gradientCache = RevealGradientCache(
            reduction: resolvedHighlightGradientReduction
        )
        // 辉光字形反查表（fix223 F4）：仅在有效果
        // 强度且确有辉光/未唱模糊面时构建。
        let glyphLookup: [GlyphKey: LyricGlowGlyph] =
            effectsStrength > 0
                && (style.drawsGlow || style.maximumUnplayedBlurRadius > 0)
            ? Self.makeGlyphLookup(glowGlyphs)
            : [:]
        for line in layout {
            var lineContext = context
            if let transform = LyricLineFitting.drawingTransform(
                for: line,
                scale: drawingScale,
                centersLine: layoutConfiguration.centersLines
            ) {
                lineContext.concatenate(transform)
            }

            let lineBounds = line.typographicBounds.rect
            for run in line {
                let horizontalOffset =
                    run[LyricRubyPlacementTextAttribute.self]?
                        .horizontalOffset ?? 0
                var runContext = lineContext
                if horizontalOffset != 0 {
                    runContext.translateBy(
                        x: horizontalOffset,
                        y: 0
                    )
                }
                if effectsStrength > 0 {
                    draw(
                        run,
                        lineBounds: lineBounds,
                        effectsStrength: effectsStrength,
                        gradientCache: gradientCache,
                        glyphLookup: glyphLookup,
                        in: &runContext
                    )
                } else {
                    runContext.draw(
                        run,
                        options: .disablesSubpixelQuantization
                    )
                }
            }
        }
    }

    private func revealState(
        for run: Text.Layout.Run,
        timing: LyricTimingTextAttribute,
        gradientCache: RevealGradientCache
    ) -> RunRevealState {
        guard !timing.isWhitespace,
              playbackTime >= timing.startTime else {
            return .unplayed
        }

        let bounds = run.typographicBounds.rect
        guard bounds.width.isFinite,
              bounds.width > 0 else {
            return .unplayed
        }

        let progress = LyricHighlightRevealProgress.progress(
            playbackTime: playbackTime,
            timing: timing,
            detectionMode: style.longSyllableDetectionMode,
            durationThreshold: style.longSyllableDurationThreshold,
            lineFinishProgressAnimationDuration:
                style.lineFinishProgressAnimationDuration
        )
        guard progress > 0 else { return .unplayed }
        if progress >= 1 {
            return .fullyRevealed
        }

        let gradientWidth = style.highlightGradientWidth.isFinite
            ? max(style.highlightGradientWidth, 0.1)
            : Metrics.defaultHighlightGradientWidth
        let featherWidth: CGFloat
        if let profileFeather = style.lineProgressionGradientFeather,
           profileFeather.isFinite,
           profileFeather > 0 {
            featherWidth = max(
                profileFeather,
                Metrics.minimumRevealFeatherWidth
            )
        } else {
            featherWidth = max(
                bounds.width * gradientWidth,
                Metrics.minimumRevealFeatherWidth
            )
        }
        let direction = run.layoutDirection
        let frontX: CGFloat
        if direction == .rightToLeft {
            frontX = bounds.maxX + featherWidth
                - (bounds.width + featherWidth) * CGFloat(progress)
        } else {
            frontX = bounds.minX - featherWidth
                + (bounds.width + featherWidth) * CGFloat(progress)
        }

        return .partial(
            RevealMask(
                frontX: frontX,
                featherWidth: featherWidth,
                gradient: gradientCache.gradient(for: direction),
                layoutDirection: direction
            )
        )
    }

    private var resolvedHighlightGradientReduction: Double {
        let reduction = style.highlightGradientReduction.isFinite
            ? min(max(style.highlightGradientReduction, 0), 1)
            : Metrics.defaultHighlightGradientReduction
        return Double(reduction)
    }

    private static func makeHighlightGradient(
        reduction: Double,
        layoutDirection: LayoutDirection
    ) -> Gradient {
        let reduction = min(max(reduction, 0), 1)
        let stopCount = Metrics.highlightGradientStopCount
        let stops = (0...stopCount).map { index in
            let location = Double(index) / Double(stopCount)
            let distanceFromFront = layoutDirection == .rightToLeft
                ? 1 - location
                : location
            let remainingHighlight = 1 - distanceFromFront
            let opacity = remainingHighlight
                * (1 - reduction * distanceFromFront)

            return Gradient.Stop(
                color: .white.opacity(opacity),
                location: CGFloat(location)
            )
        }
        return Gradient(stops: stops)
    }

    private func draw(
        _ run: Text.Layout.Run,
        lineBounds: CGRect,
        effectsStrength: Double,
        gradientCache: RevealGradientCache,
        glyphLookup: [GlyphKey: LyricGlowGlyph],
        in context: inout GraphicsContext
    ) {
        guard let timing = run[LyricTimingTextAttribute.self] else {
            context.draw(run, options: .disablesSubpixelQuantization)
            return
        }

        let state = visualState(for: timing)
        let bounds = run.typographicBounds.rect
        var runContext = context
        applyGlyphTransform(
            to: &runContext,
            runBounds: bounds,
            lineBounds: lineBounds,
            layoutDirection: run.layoutDirection,
            state: state,
            effectsStrength: effectsStrength
        )

        let revealState = revealState(
            for: run,
            timing: timing,
            gradientCache: gradientCache
        )
        let glowStrength = state.glowStrength * effectsStrength
        switch revealState {
        case .unplayed:
            drawUnplayed(
                run,
                timing: timing,
                glyphLookup: glyphLookup,
                blurRadius:
                    state.unplayedBlurRadius
                    * CGFloat(effectsStrength),
                effectsStrength: effectsStrength,
                in: &runContext
            )
        case .fullyRevealed:
            if glowStrength > 0 {
                drawFullGlow(
                    for: run,
                    timing: timing,
                    glyphLookup: glyphLookup,
                    strength: glowStrength,
                    in: &runContext
                )
            }
            runContext.draw(run, options: .disablesSubpixelQuantization)
        case let .partial(revealMask):
            drawUnplayed(
                run,
                timing: timing,
                glyphLookup: glyphLookup,
                blurRadius:
                    state.unplayedBlurRadius
                    * CGFloat(effectsStrength),
                effectsStrength: effectsStrength,
                in: &runContext
            )
            if glowStrength > 0 {
                drawPartialGlow(
                    for: run,
                    timing: timing,
                    glyphLookup: glyphLookup,
                    revealMask: revealMask,
                    strength: glowStrength,
                    in: &runContext
                )
            }
            var textContext = runContext
            drawRevealed(
                run,
                revealMask: revealMask,
                in: &textContext
            )
        }
    }

    private func visualState(
        for timing: LyricTimingTextAttribute
    ) -> RunVisualState {
        let rawProgress = playedProgress(for: timing)
        let emphasis = LyricLongToneEmphasis.state(
            playbackTime: playbackTime,
            timing: timing,
            detectionMode: style.longSyllableDetectionMode,
            durationThreshold: style.longSyllableDurationThreshold
        )
        let glowStrength: Double
        if style.drawsGlow, emphasis.isLongTone {
            glowStrength = emphasis.envelope * emphasis.glowAmount
        } else if style.drawsGlow,
                  !style.glowsLongSyllablesOnly,
                  rawProgress > 0 {
            glowStrength = ordinaryGlowStrength(
                for: timing,
                rawProgress: rawProgress
            )
        } else {
            glowStrength = 0
        }

        return RunVisualState(
            liftProgress: liftProgress(for: timing),
            expansionScale: 1
                + (max(style.maximumLongSyllableScale, 1) - 1)
                    * CGFloat(
                        emphasis.envelope
                            * emphasis.expansionAmount
                    ),
            emphasis: emphasis,
            unplayedBlurRadius: unplayedBlurRadius(for: timing),
            glowStrength: glowStrength
        )
    }

    private func liftProgress(
        for timing: LyricTimingTextAttribute
    ) -> Double {
        let liftStartTime = style.liftMode == .word
            ? timing.wordStartTime
            : timing.startTime
        let liftEndTime = style.liftMode == .word
            ? timing.wordEndTime
            : timing.endTime
        guard playbackTime > liftStartTime else { return 0 }

        let transitionEndTime = liftEndTime
            + Metrics.liftContinuationDuration
        let transitionDuration = transitionEndTime - liftStartTime
        guard transitionDuration > 0 else { return 1 }
        return smootherStep(
            (playbackTime - liftStartTime) / transitionDuration
        )
    }

    private func expansionOffset(
        layoutDirection: LayoutDirection,
        bounds: CGRect,
        emphasis: LyricLongToneEmphasis.State
    ) -> CGSize {
        emphasis.expansionOffset(
            layoutDirection: layoutDirection,
            glyphBounds: bounds
        )
    }

    private func drawUnplayed(
        _ run: Text.Layout.Run,
        timing: LyricTimingTextAttribute,
        glyphLookup: [GlyphKey: LyricGlowGlyph],
        blurRadius: CGFloat,
        effectsStrength: Double,
        in context: inout GraphicsContext
    ) {
        var unplayedContext = context
        if let focusOpacityEndpoints = style.focusOpacityEndpoints {
            unplayedContext.opacity =
                focusOpacityEndpoints.relativeUpcomingOpacity(
                    at: effectsStrength
                )
        } else {
            let unplayedOpacity = min(
                max(style.unplayedOpacity, 0),
                1
            )
            unplayedContext.opacity =
                1
                - (1 - unplayedOpacity) * effectsStrength
        }
        if blurRadius > 0 {
            // 未唱模糊预渲染（fix223 F4）：半径按
            // 0.25pt 量化取缓存纹理，每帧只变
            // alpha；字形反查或光栅化失败回退逐帧
            // 滤镜（原半径、原观感）。
            let quantizedRadius = max(
                0.25,
                (blurRadius / 0.25).rounded() * 0.25
            )
            if let box = glyphImage(
                for: timing,
                runBounds: run.typographicBounds,
                blurRadius: quantizedRadius,
                glyphLookup: glyphLookup
            ) {
                unplayedContext.draw(
                    Image(decorative: box.image, scale: box.scale),
                    in: glyphImageRect(
                        runBounds: run.typographicBounds.rect,
                        box: box
                    )
                )
                return
            }
            unplayedContext.addFilter(.blur(radius: blurRadius))
        }
        unplayedContext.draw(run, options: .disablesSubpixelQuantization)
    }

    /// 辉光/模糊纹理反查（fix223 F4）：按时序
    /// 属性精确键找字形，再按（字形、字体、颜色、
    /// 半径）取缓存纹理。任一环失败返回 nil，
    /// 调用方回退逐帧滤镜路。
    private func glyphImage(
        for timing: LyricTimingTextAttribute,
        runBounds: Text.Layout.TypographicBounds,
        blurRadius: CGFloat,
        glyphLookup: [GlyphKey: LyricGlowGlyph]
    ) -> LyricGlowImageCache.Box? {
        guard blurRadius > 0,
              style.glyphFontSize.isFinite,
              style.glyphFontSize > 0,
              let glyph = glyphLookup[GlyphKey(timing)],
              let box = LyricGlowImageCache.shared.blurredGlyph(
                text: glyph.text,
                fontSize: style.glyphFontSize,
                weight: style.glyphFontWeight,
                color: style.glyphColor,
                blurRadius: blurRadius
              ) else {
            return nil
        }
        // 度量校验（fix223 F4）：纹理字形独立排版
        // 的步进/升降部须与 run 实际排版一致才用
        // 纹理；连字/合字/上下文塑形不一致时回退
        // 逐帧滤镜路，不以近似字形顶替真字形。
        guard abs(box.advance - runBounds.rect.width) <= 1,
              abs(box.ascent - runBounds.ascent) <= 1,
              abs(box.descent - runBounds.descent) <= 1 else {
            return nil
        }
        return box
    }

    /// 纹理落位：纹理内字形排版盒左上位于
    /// (pad, pad)，与 run 排版盒左上对齐；升降/
    /// 扩张变换已在 runContext 上，纹理随变换走，
    /// 与逐帧滤镜路同几何。
    private func glyphImageRect(
        runBounds: CGRect,
        box: LyricGlowImageCache.Box
    ) -> CGRect {
        CGRect(
            x: runBounds.minX - box.pad,
            y: runBounds.minY - box.pad,
            width: box.pointSize.width,
            height: box.pointSize.height
        )
    }

    /// 辉光单层纹理绘制（fix223 F4）：plusLighter
    /// + 层 alpha 与逐帧滤镜路同口径，模糊在纹理
    /// 里预渲染；partial 时同款渐变裁剪。返回
    /// false 时调用方回退滤镜层。
    private func drawGlowLayerImage(
        for run: Text.Layout.Run,
        timing: LyricTimingTextAttribute,
        glyphLookup: [GlyphKey: LyricGlowGlyph],
        radius: CGFloat,
        opacity: Double,
        revealMask: RevealMask?,
        in context: inout GraphicsContext
    ) -> Bool {
        guard radius > 0, opacity > 0,
              let box = glyphImage(
                for: timing,
                runBounds: run.typographicBounds,
                blurRadius: radius,
                glyphLookup: glyphLookup
              ) else {
            return false
        }
        let rect = glyphImageRect(
            runBounds: run.typographicBounds.rect,
            box: box
        )
        var glowContext = context
        glowContext.opacity = opacity
        glowContext.blendMode = .plusLighter
        if let revealMask {
            glowContext.drawLayer { layer in
                applyRevealMask(
                    revealMask,
                    bounds: run.typographicBounds.rect,
                    in: &layer
                )
                layer.draw(
                    Image(decorative: box.image, scale: box.scale),
                    in: rect
                )
            }
        } else {
            glowContext.draw(
                Image(decorative: box.image, scale: box.scale),
                in: rect
            )
        }
        return true
    }

    private func applyGlyphTransform(
        to context: inout GraphicsContext,
        runBounds: CGRect,
        lineBounds: CGRect,
        layoutDirection: LayoutDirection,
        state: RunVisualState,
        effectsStrength: Double
    ) {
        let verticalOffset =
            liftOffset(at: state.liftProgress)
            * CGFloat(effectsStrength)
        let expansionScale = max(
            1
                + (state.expansionScale - 1)
                    * CGFloat(effectsStrength),
            1
        )
        let referenceHeight =
            lineBounds.height.isFinite && lineBounds.height > 0
                ? lineBounds.height
                : runBounds.height
        let referenceBounds = CGRect(
            x: runBounds.minX,
            y: lineBounds.minY,
            width: runBounds.width,
            height: referenceHeight
        )
        let rawExpansionOffset = expansionOffset(
            layoutDirection: layoutDirection,
            bounds: referenceBounds,
            emphasis: state.emphasis
        )
        let expansionOffset = CGSize(
            width: rawExpansionOffset.width * CGFloat(effectsStrength),
            height: rawExpansionOffset.height * CGFloat(effectsStrength)
        )
        let totalOffsetY = verticalOffset + expansionOffset.height
        guard expansionScale != 1
                || expansionOffset.width != 0
                || totalOffsetY != 0 else {
            return
        }

        let anchorY = lineBounds.midY.isFinite
            ? lineBounds.midY
            : runBounds.midY
        let anchor = CGPoint(x: runBounds.midX, y: anchorY)
        // Use direct CTM concatenation paired with `.disablesSubpixelQuantization`
        // rather than stacked `.projectionTransform` filters so animated glyphs
        // neither rasterize into mismatched pixel-snapped filter boxes nor jump
        // when emphasis starts and ends.
        context.concatenate(
            CGAffineTransform(
                a: expansionScale,
                b: 0,
                c: 0,
                d: expansionScale,
                tx: anchor.x * (1 - expansionScale) + expansionOffset.width,
                ty: anchor.y * (1 - expansionScale) + totalOffsetY
            )
        )
    }

    private func liftOffset(
        at progress: Double
    ) -> CGFloat {
        -max(style.playedRise, 0)
            * CGFloat(unitProgress(progress))
    }

    private func drawFullGlow(
        for run: Text.Layout.Run,
        timing: LyricTimingTextAttribute,
        glyphLookup: [GlyphKey: LyricGlowGlyph],
        strength: Double,
        in context: inout GraphicsContext
    ) {
        let baseOpacity = style.glowOpacity * strength
        let outerRadius = style.glowRadius
            * Metrics.outerGlowRadiusMultiplier
        let outerOpacity = min(
            baseOpacity * Metrics.outerGlowOpacityMultiplier,
            1
        )
        let innerRadius = style.glowRadius
            * Metrics.innerGlowRadiusMultiplier
        let innerOpacity = min(baseOpacity, 1)

        // 双层辉光优先走预渲染纹理（fix223 F4）；
        // 单层纹理不可用时该层回退逐帧滤镜，
        // 不双绘、不缺层。
        if !drawGlowLayerImage(
            for: run,
            timing: timing,
            glyphLookup: glyphLookup,
            radius: outerRadius,
            opacity: outerOpacity,
            revealMask: nil,
            in: &context
        ) {
            drawFullGlowLayer(
                for: run,
                radius: outerRadius,
                opacity: outerOpacity,
                in: &context
            )
        }
        if !drawGlowLayerImage(
            for: run,
            timing: timing,
            glyphLookup: glyphLookup,
            radius: innerRadius,
            opacity: innerOpacity,
            revealMask: nil,
            in: &context
        ) {
            drawFullGlowLayer(
                for: run,
                radius: innerRadius,
                opacity: innerOpacity,
                in: &context
            )
        }
    }

    private func drawFullGlowLayer(
        for run: Text.Layout.Run,
        radius: CGFloat,
        opacity: Double,
        in context: inout GraphicsContext
    ) {
        guard radius > 0, opacity > 0 else { return }

        var glowContext = context
        glowContext.opacity = opacity
        glowContext.blendMode = .plusLighter
        glowContext.addFilter(.blur(radius: radius))
        glowContext.draw(run, options: .disablesSubpixelQuantization)
    }

    private func drawPartialGlow(
        for run: Text.Layout.Run,
        timing: LyricTimingTextAttribute,
        glyphLookup: [GlyphKey: LyricGlowGlyph],
        revealMask: RevealMask,
        strength: Double,
        in context: inout GraphicsContext
    ) {
        let baseOpacity = style.glowOpacity * strength
        let outerRadius = style.glowRadius
            * Metrics.outerGlowRadiusMultiplier
        let outerOpacity = min(
            baseOpacity * Metrics.outerGlowOpacityMultiplier,
            1
        )
        let innerRadius = style.glowRadius
            * Metrics.innerGlowRadiusMultiplier
        let innerOpacity = min(baseOpacity, 1)

        if !drawGlowLayerImage(
            for: run,
            timing: timing,
            glyphLookup: glyphLookup,
            radius: outerRadius,
            opacity: outerOpacity,
            revealMask: revealMask,
            in: &context
        ) {
            drawPartialGlowLayer(
                for: run,
                revealMask: revealMask,
                radius: outerRadius,
                opacity: outerOpacity,
                in: &context
            )
        }
        if !drawGlowLayerImage(
            for: run,
            timing: timing,
            glyphLookup: glyphLookup,
            radius: innerRadius,
            opacity: innerOpacity,
            revealMask: revealMask,
            in: &context
        ) {
            drawPartialGlowLayer(
                for: run,
                revealMask: revealMask,
                radius: innerRadius,
                opacity: innerOpacity,
                in: &context
            )
        }
    }

    private func drawPartialGlowLayer(
        for run: Text.Layout.Run,
        revealMask: RevealMask,
        radius: CGFloat,
        opacity: Double,
        in context: inout GraphicsContext
    ) {
        guard radius > 0, opacity > 0 else { return }

        var glowContext = context
        glowContext.opacity = opacity
        glowContext.blendMode = .plusLighter
        glowContext.addFilter(.blur(radius: radius))
        glowContext.drawLayer { layer in
            drawRevealed(
                run,
                revealMask: revealMask,
                in: &layer
            )
        }
    }

    /// 揭示渐变裁剪（字形与辉光纹理共用）：按
    /// 揭示前沿在 run 排版盒内装线性渐变遮罩。
    private func applyRevealMask(
        _ revealMask: RevealMask,
        bounds: CGRect,
        in context: inout GraphicsContext
    ) {
        guard bounds.width > 0, bounds.height > 0 else { return }

        let startPoint: CGPoint
        let endPoint: CGPoint

        if revealMask.layoutDirection == .rightToLeft {
            startPoint = CGPoint(
                x: revealMask.frontX - revealMask.featherWidth,
                y: bounds.midY
            )
            endPoint = CGPoint(
                x: revealMask.frontX,
                y: bounds.midY
            )
        } else {
            startPoint = CGPoint(
                x: revealMask.frontX,
                y: bounds.midY
            )
            endPoint = CGPoint(
                x: revealMask.frontX + revealMask.featherWidth,
                y: bounds.midY
            )
        }

        context.clipToLayer { maskContext in
            maskContext.fill(
                Path(bounds),
                with: .linearGradient(
                    revealMask.gradient,
                    startPoint: startPoint,
                    endPoint: endPoint
                )
            )
        }
    }

    private func drawRevealed(
        _ run: Text.Layout.Run,
        revealMask: RevealMask,
        in context: inout GraphicsContext
    ) {
        let bounds = run.typographicBounds.rect
        guard bounds.width > 0, bounds.height > 0 else { return }
        applyRevealMask(revealMask, bounds: bounds, in: &context)
        context.draw(run, options: .disablesSubpixelQuantization)
    }

    private func unplayedBlurRadius(
        for timing: LyricTimingTextAttribute
    ) -> CGFloat {
        guard style.maximumUnplayedBlurRadius > 0,
              playbackTime < timing.startTime else {
            return 0
        }

        let leadTime = timing.startTime - playbackTime
        let distance = smootherStep(
            leadTime / Metrics.unplayedBlurLeadDuration
        )
        let blurFraction = Metrics.minimumUnplayedBlurFraction
            + (1 - Metrics.minimumUnplayedBlurFraction) * distance
        return style.maximumUnplayedBlurRadius * CGFloat(blurFraction)
    }

    private func playedProgress(
        for timing: LyricTimingTextAttribute
    ) -> Double {
        guard playbackTime >= timing.startTime else { return 0 }
        guard playbackTime < timing.endTime else { return 1 }

        let duration = timing.endTime - timing.startTime
        guard duration > 0 else { return 1 }
        return unitProgress((playbackTime - timing.startTime) / duration)
    }

    private func ordinaryGlowStrength(
        for timing: LyricTimingTextAttribute,
        rawProgress: Double
    ) -> Double {
        if playbackTime <= timing.endTime {
            let attack = smootherStep(
                rawProgress / Metrics.glowAttackProgress
            )
            let breath = Metrics.minimumGlowStrength
                + (1 - Metrics.minimumGlowStrength)
                    * sin(.pi * rawProgress)
            return attack
                * breath
                * Metrics.ordinaryGlowStrengthMultiplier
        }

        let tailProgress = (playbackTime - timing.endTime)
            / Self.glowTailDuration
        guard tailProgress < 1 else { return 0 }
        return (1 - smootherStep(tailProgress))
            * Metrics.minimumGlowStrength
            * Metrics.ordinaryGlowStrengthMultiplier
    }

    private func smootherStep(_ value: Double) -> Double {
        let progress = unitProgress(value)
        return progress * progress * progress
            * (progress * (progress * 6 - 15) + 10)
    }

    private func unitProgress(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }

    private var effectiveTimingEffectsStrength: Double {
        guard appliesTimingEffects else { return 0 }
        return unitProgress(timingEffectsStrength)
    }

    private static func makeGlyphLookup(
        _ glyphs: [LyricGlowGlyph]
    ) -> [GlyphKey: LyricGlowGlyph] {
        var lookup: [GlyphKey: LyricGlowGlyph] = [:]
        lookup.reserveCapacity(glyphs.count)
        for glyph in glyphs {
            lookup[GlyphKey(glyph)] = glyph
        }
        return lookup
    }
}

/// 辉光/模糊字形纹理缓存（fix223 F4）：单字形
/// 按（文本、字号、字重、颜色、模糊半径）光栅
/// 化一次并缓存，逐帧绘制只做纹理贴图 + alpha
/// /裁剪，不再逐帧跑 GraphicsContext 模糊滤镜
/// 与字形光栅化。纹理 2x 光栅（模糊晕面 2x 与
/// 3x 无肉眼差）；NSCache 32MB 上限，长时驻留
/// 由系统按压力回收。光栅化失败返回 nil，调用
/// 方回退逐帧滤镜路。
private final class LyricGlowImageCache: @unchecked Sendable {
    static let shared = LyricGlowImageCache()

    final class Box {
        let image: CGImage
        let pad: CGFloat
        let scale: CGFloat
        let pointSize: CGSize
        /// 独立排版度量（fix223 F4）：与 run 实际
        /// 排版比对，不一致时调用方回退滤镜路。
        let advance: CGFloat
        let ascent: CGFloat
        let descent: CGFloat

        init(
            image: CGImage,
            pad: CGFloat,
            scale: CGFloat,
            pointSize: CGSize,
            advance: CGFloat,
            ascent: CGFloat,
            descent: CGFloat
        ) {
            self.image = image
            self.pad = pad
            self.scale = scale
            self.pointSize = pointSize
            self.advance = advance
            self.ascent = ascent
            self.descent = descent
        }
    }

    private let cache = NSCache<NSString, Box>()
    private let ciContext = CIContext(
        options: [.cacheIntermediates: false]
    )

    private init() {
        cache.totalCostLimit = 32 * 1024 * 1024
        cache.countLimit = 2048
    }

    func blurredGlyph(
        text: String,
        fontSize: CGFloat,
        weight: LyricsFontWeight,
        color: LyricGlowGlyphColor,
        blurRadius: CGFloat
    ) -> Box? {
        let key = "\(text)|\(fontSize)|\(weight.rawValue)|\(color.red),\(color.green),\(color.blue),\(color.alpha)|\(blurRadius)" as NSString
        if let hit = cache.object(forKey: key) {
            return hit
        }
        guard let box = render(
            text: text,
            fontSize: fontSize,
            weight: weight,
            color: color,
            blurRadius: blurRadius
        ) else {
            return nil
        }
        cache.setObject(
            box,
            forKey: key,
            cost: box.image.width * box.image.height * 4
        )
        return box
    }

    private func render(
        text: String,
        fontSize: CGFloat,
        weight: LyricsFontWeight,
        color: LyricGlowGlyphColor,
        blurRadius: CGFloat
    ) -> Box? {
        guard fontSize.isFinite, fontSize > 0,
              blurRadius.isFinite, blurRadius > 0,
              !text.isEmpty else {
            return nil
        }
        let font = Self.ctFont(fontSize: fontSize, weight: weight)
        let cgColor = CGColor(
            red: CGFloat(min(max(color.red, 0), 1)),
            green: CGFloat(min(max(color.green, 0), 1)),
            blue: CGFloat(min(max(color.blue, 0), 1)),
            alpha: CGFloat(min(max(color.alpha, 0), 1))
        )
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): cgColor,
            NSAttributedString.Key(kCTLigatureAttributeName as String): 0,
        ]
        let attributed = NSAttributedString(
            string: text,
            attributes: attributes
        )
        let line = CTLineCreateWithAttributedString(attributed)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let advance = CTLineGetTypographicBounds(
            line,
            &ascent,
            &descent,
            &leading
        )
        guard advance > 0, ascent + descent > 0 else { return nil }
        // 模糊晕面留 3 倍半径边距（高斯尾巴 3σ 外
        // 不可见），与滤镜路的 displayPadding 口径
        // 内收敛，不裁晕。
        let pad = (blurRadius * 3).rounded(.up) + 2
        let pointSize = CGSize(
            width: advance.rounded(.up) + pad * 2,
            height: (ascent + descent + leading).rounded(.up) + pad * 2
        )
        let scale: CGFloat = 2
        let pixelWidth = Int(pointSize.width * scale)
        let pixelHeight = Int(pointSize.height * scale)
        guard pixelWidth > 0, pixelHeight > 0,
              let context = CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        context.scaleBy(x: scale, y: scale)
        // CG 坐标 y 向上：基线距底 = 总高 - (pad + ascent)，
        // 字形排版盒左上落在 (pad, pad)（y 向下口径）。
        context.textPosition = CGPoint(
            x: pad,
            y: pointSize.height - pad - ascent
        )
        CTLineDraw(line, context)
        guard let sharp = context.makeImage() else { return nil }
        let input = CIImage(cgImage: sharp)
        guard let filter = CIFilter(
            name: "CIGaussianBlur",
            parameters: [
                kCIInputImageKey: input,
                kCIInputRadiusKey: blurRadius * scale,
            ]
        ),
              let output = filter.outputImage?
                .cropped(to: input.extent),
              let blurred = ciContext.createCGImage(
                output,
                from: input.extent
              ) else {
            return nil
        }
        return Box(
            image: blurred,
            pad: pad,
            scale: scale,
            pointSize: pointSize,
            advance: advance,
            ascent: ascent,
            descent: descent
        )
    }

    /// 与主行实际渲染同字体：iOS 走系统字体名
    /// （TimedLyricTextBuilder 测量同口径），macOS
    /// 走系统字体 + 粗体字形特征近似字重。
    private static func ctFont(
        fontSize: CGFloat,
        weight: LyricsFontWeight
    ) -> CTFont {
        #if os(iOS)
        let uiFont = UIFont.systemFont(
            ofSize: fontSize,
            weight: weight.uiKitWeight
        )
        return CTFontCreateWithName(
            uiFont.fontName as CFString,
            fontSize,
            nil
        )
        #else
        let nsWeight: NSFont.Weight
        switch weight {
        case .light: nsWeight = .light
        case .regular: nsWeight = .regular
        case .medium: nsWeight = .medium
        case .semibold: nsWeight = .semibold
        case .bold: nsWeight = .bold
        case .heavy: nsWeight = .heavy
        }
        let nsFont = NSFont.systemFont(
            ofSize: fontSize,
            weight: nsWeight
        )
        return CTFontCreateWithName(
            nsFont.fontName as CFString,
            fontSize,
            nil
        )
        #endif
    }
}

private extension LyricGlowTextRenderer {
    enum RunRevealState {
        case unplayed
        case fullyRevealed
        case partial(RevealMask)
    }

    struct RevealGradientCache {
        let reduction: Double
        let leftToRight: Gradient

        init(reduction: Double) {
            self.reduction = reduction
            leftToRight = LyricGlowTextRenderer.makeHighlightGradient(
                reduction: reduction,
                layoutDirection: .leftToRight
            )
        }

        func gradient(for layoutDirection: LayoutDirection) -> Gradient {
            switch layoutDirection {
            case .leftToRight:
                leftToRight
            case .rightToLeft:
                LyricGlowTextRenderer.makeHighlightGradient(
                    reduction: reduction,
                    layoutDirection: .rightToLeft
                )
            @unknown default:
                leftToRight
            }
        }
    }

    struct RevealMask {
        let frontX: CGFloat
        let featherWidth: CGFloat
        let gradient: Gradient
        let layoutDirection: LayoutDirection
    }

    struct RunVisualState {
        let liftProgress: Double
        let expansionScale: CGFloat
        let emphasis: LyricLongToneEmphasis.State
        let unplayedBlurRadius: CGFloat
        let glowStrength: Double
    }

    enum Metrics {
        static let displayPaddingMultiplier: CGFloat = 6
        static let unplayedBlurLeadDuration: TimeInterval = 2.4
        static let minimumUnplayedBlurFraction = 0.12
        static let glowAttackProgress = 0.24
        static let minimumGlowStrength = 0.82
        static let ordinaryGlowStrengthMultiplier = 0.55
        static let liftContinuationDuration: TimeInterval = 0.32
        static let outerGlowRadiusMultiplier: CGFloat = 1
        static let outerGlowOpacityMultiplier = 0.55
        static let innerGlowRadiusMultiplier: CGFloat = 0.35
        static let defaultHighlightGradientWidth: CGFloat = 0.7
        static let defaultHighlightGradientReduction: CGFloat = 0.65
        static let highlightGradientStopCount = 8
        static let minimumRevealFeatherWidth: CGFloat = 2
    }
}
