// SPDX-License-Identifier: AGPL-3.0-only
// Adapted from Coda AppleMusicLyricsColumn.swift; see Coda-COPYING and MeloX-NOTICE.
import SwiftUI
#if os(iOS)
import UIKit
#endif
fileprivate struct CodaLyricScrollMovement {
    private struct Row {
        let initialOffset: CGFloat
        let lag: CGFloat
    }

    func hasArrived(at offset: CGFloat) -> Bool {
        (origin > destination ? offset - destination : destination - offset) <= 0.5
    }

    private let origin: CGFloat
    private let destination: CGFloat
    private let rows: [Int: Row]
    let animation: Animation

    init(
        origin: CGFloat, destination: CGFloat, rows: [Int], delayStep: TimeInterval, spring: CodaLyricScrollSpring,
        maximumDuration: TimeInterval?, initialOffset: (Int) -> CGFloat
    ) {
        self.origin = origin
        self.destination = destination
        self.rows = Dictionary(uniqueKeysWithValues: rows.enumerated().map { order, index in
            let delay = Double(max(order - 1, 0)) * delayStep
            return (index, Row(initialOffset: initialOffset(index), lag: min(delay / spring.duration, 0.8)))
        })
        let fullDuration = spring.duration + Double(max(rows.count - 2, 0)) * delayStep
        let duration = min(fullDuration, maximumDuration ?? fullDuration)
        animation = spring.animation(duration: duration)
    }

    func offset(for index: Int, scrollOffset: CGFloat?) -> CGFloat {
        guard let row = rows[index], let scrollOffset else { return 0 }
        let distance = origin - destination
        let progress = min(max((origin - scrollOffset) / distance, 0), 1)
        guard progress > 0 else { return row.initialOffset }
        guard progress < 1 else { return 0 }
        // Remap native progress so trailing rows start slower and catch up.
        // The correction is zero at the destination, even when the platform
        // applies its own scroll curve or finishes early.
        let rowProgress = progress * progress / (progress + row.lag * (1 - progress))
        return distance * (progress - rowProgress) + row.initialOffset * (1 - rowProgress)
    }
}

/// MeloX's line-change and timed-word spring parameters, used by the native
/// scroll animation on both platforms.
struct CodaLyricScrollSpring {
    static let lineChange = Self(frequency: 10, dampingRatio: 0.9)

    private let attenuation: Double
    private let frequency: Double
    let duration: TimeInterval

    private init(frequency: Double, dampingRatio: Double) {
        self.frequency = frequency
        attenuation = frequency * dampingRatio
        let oscillation = frequency * sqrt(1 - dampingRatio * dampingRatio)
        let envelope = hypot(1, attenuation / oscillation)
        duration = log(envelope / 0.005) / attenuation
    }

    static func timedWord(gap: TimeInterval) -> Self {
        guard gap.isFinite else { return .lineChange }
        let progress = min(max((gap - 0.20) / 0.55, 0), 1)
        let period = 0.48 + progress * 0.27
        return Self(frequency: 2 * .pi / period, dampingRatio: 0.90 - progress * 0.12)
    }

    func animation(duration: TimeInterval) -> Animation {
        let speed = self.duration / duration
        let scaledFrequency = frequency * speed
        return .interpolatingSpring(
            mass: 1, stiffness: scaledFrequency * scaledFrequency, damping: 2 * attenuation * speed
        )
    }
}


private struct CodaFrameKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, rhs in rhs })
    }
}
final class CodaLyricGeometry: ObservableObject {
    @Published var offset: CGFloat = 0
    fileprivate var frames: [Int: CGRect] = [:]
    @Published fileprivate var movement: CodaLyricScrollMovement?
    fileprivate var height: CGFloat = 0
    #if os(iOS)
    fileprivate weak var offsetProbe: CodaOffsetProbe.Probe?
    #endif
    fileprivate var active: Int?
    @MainActor func follow(_ index: Int) {
        guard active != index else { return }; active = index
        guard let target = frames[index], height.isFinite, height > 0,
              offset.isFinite, target.minY.isFinite, target.height.isFinite,
              target.height > 0 else { movement = nil; return }
        let destination = (height - target.height) * 0.36 - target.minY
        let distance = offset - destination
        guard abs(distance) >= 1, abs(distance) < height * 0.75 else { movement = nil; return }
        let visible = frames.keys.filter {
            guard let f = frames[$0] else { return false }
            return (f.minY + offset < height && f.maxY + offset > 0)
                || (f.minY + destination < height && f.maxY + destination > 0)
        }.sorted()
        let previous = movement
        movement = CodaLyricScrollMovement(origin: offset, destination: destination,
            rows: distance < 0 ? Array(visible.reversed()) : visible,
            delayStep: distance < 0 ? 0.025 : 0.05,
            spring: CodaLyricsTiming.spring(to: index), maximumDuration: nil) {
                previous?.offset(for: $0, scrollOffset: self.offset) ?? 0
            }
    }
}
@MainActor enum CodaLyricsLayout {
    static var spacing: CGFloat {
        #if os(iOS)
        return PlayerLayoutStore.shared.lyricsLineSpacing
            * PlayerLayoutStore.shared.lyricsCurrentLineFontSize / 36
        #else
        return 25 * 30 / 36
        #endif
    }
}
@MainActor enum CodaLyricsTiming {
    static func spring(to index: Int?) -> CodaLyricScrollSpring {
        guard let index, let lines = PlayerService.shared.lyrics?.lines,
              index > 0, lines.indices.contains(index),
              lines[index].hasVerbatimTimings, lines[index - 1].hasVerbatimTimings,
              let end = lines[index - 1].words?.map(\.end).max() else { return .lineChange }
        return .timedWord(gap: lines[index].time - end)
    }
    static func animation(to index: Int?) -> Animation {
        let spring = spring(to: index)
        // Coda 的关键点：滚动动画必须在下一句到来之前结束，时长跟着
        // 「距离下一句还有多久」缩放，而不是固定用弹簧的自然时长（约 0.68s）。
        // 固定时长会让快歌的歌词一直追着唱，看起来就是「不够丝滑」。
        let player = PlayerService.shared
        guard let index, let lines = player.lyrics?.lines, index + 1 < lines.count else {
            return spring.animation(duration: 0.30)
        }
        // Remaining time is measured on the lyric timeline: the cursor's
        // playbackTime already carries the user offset (and excludes the
        // line-mode advance), so it compares directly with line times.
        let remaining = lines[index + 1].time - player.lyricsCursor.playbackTime
        let duration = remaining.isFinite ? min(0.38, max(0.16, remaining)) : 0.30
        return spring.animation(duration: duration)
    }
}
private struct CodaGeometryEnvironment: EnvironmentKey {
    static var defaultValue: CodaLyricGeometry? { nil }
}
private extension EnvironmentValues {
    var codaLyricsGeometry: CodaLyricGeometry? {
        get { self[CodaGeometryEnvironment.self] }
        set { self[CodaGeometryEnvironment.self] = newValue }
    }
}
private struct CodaColumnModifier: ViewModifier {
    let active: Int?
    @StateObject private var geometry = CodaLyricGeometry()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        ScrollViewReader { scroll in
            content.environment(\.codaLyricsGeometry, geometry)
                .background(GeometryReader { proxy in
                    Color.clear.onAppear { geometry.height = proxy.size.height }
                        .onChange(of: proxy.size) { size in
                            geometry.height = size.height.isFinite ? max(size.height, 0) : 0
                            realign(scroll)
                        }
                })
                .onPreferenceChange(CodaFrameKey.self) { frames in
                    let valid = frames.filter { _, frame in
                        !frame.isNull && !frame.isInfinite
                            && frame.minX.isFinite && frame.minY.isFinite
                            && frame.width.isFinite && frame.height.isFinite
                            && frame.width > 0 && frame.height > 0
                    }
                    guard geometry.frames != valid else { return }
                    let layoutChanged = valid.contains { index, frame in
                        guard let previous = geometry.frames[index] else { return false }
                        return previous != frame
                    }
                    let activeArrived = active.map {
                        geometry.frames[$0] == nil && valid[$0] != nil
                    } ?? false
                    geometry.frames = valid
                    if layoutChanged || activeArrived { realign(scroll) }
                }
                .onChange(of: active) { index in
                    if !reduceMotion, let index { geometry.follow(index) }
                    else { geometry.active = index; geometry.movement = nil }
                }
        }
    }

    private func realign(_ scroll: ScrollViewProxy) {
        geometry.movement = nil
        geometry.active = active
        guard geometry.height > 0, let active, geometry.frames[active] != nil else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            scroll.scrollTo(active, anchor: UnitPoint(x: 0.5, y: 0.36))
        }
    }
}
private struct CodaRowModifier: ViewModifier {
    let index: Int
    let active: Int?
    let browsing: Bool
    @Environment(\.codaLyricsGeometry) private var geometry
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        if let geometry {
            CodaMeasuredRow(index: index, active: active, browsing: browsing,
                reduceMotion: reduceMotion, geometry: geometry, content: content)
        } else { content }
    }
}
private struct CodaMeasuredRow<Content: View>: View {
    let index: Int
    let active: Int?
    let browsing: Bool
    let reduceMotion: Bool
    @ObservedObject var geometry: CodaLyricGeometry
    let content: Content
    var body: some View {
        let distance = index - (active ?? index)
        let selected = distance == 0
        content
            .background(GeometryReader { proxy in
                Color.clear.preference(key: CodaFrameKey.self,
                    value: [index: proxy.frame(in: .named("coda.lyrics.content"))])
            })
            .scaleEffect(selected || browsing || reduceMotion ? 1 : 0.98, anchor: .leading)
            .opacity(selected ? 1 : browsing ? 0.72 : distance < 0 ? 0.30 : max(0.30, 0.58 - Double(abs(distance)) * 0.055))
            .blur(radius: selected || browsing || reduceMotion ? 0 : min(3.5, CGFloat(abs(distance)) * 0.65))
            .offset(y: reduceMotion || browsing ? 0 : geometry.movement?.offset(for: index, scrollOffset: geometry.offset) ?? 0)
            .animation(reduceMotion ? nil : .interpolatingSpring(mass: 1, stiffness: 100, damping: 18), value: selected)
    }
}
private struct CodaContentModifier: ViewModifier {
    @Environment(\.codaLyricsGeometry) private var geometry
    func body(content: Content) -> some View {
        content.coordinateSpace(name: "coda.lyrics.content")
            .background {
                #if os(iOS)
                if let geometry { CodaOffsetProbe(geometry: geometry) }
                #endif
            }
    }
}
extension View {
    func codaLyricsContent() -> some View { modifier(CodaContentModifier()) }
    func codaLyricsColumn(active: Int?) -> some View { modifier(CodaColumnModifier(active: active)) }
    func codaLyricRow(_ index: Int, active: Int?, browsing: Bool) -> some View {
        modifier(CodaRowModifier(index: index, active: active, browsing: browsing))
    }
}
#if os(iOS)
private struct CodaOffsetProbe: UIViewRepresentable {
    let geometry: CodaLyricGeometry
    func makeUIView(context: Context) -> Probe { let v = Probe(); v.geometry = geometry; return v }
    func updateUIView(_ view: Probe, context: Context) { view.connect() }
    static func dismantleUIView(_ view: Probe, coordinator: ()) { view.observation = nil }
    final class Probe: UIView {
        weak var geometry: CodaLyricGeometry?
        var observation: NSKeyValueObservation?
        override func didMoveToWindow() { super.didMoveToWindow(); connect() }
        func connect() {
            guard observation == nil, let geometry else { return }
            guard geometry.offsetProbe == nil || geometry.offsetProbe === self else { return }
            var ancestor = superview
            while let v = ancestor {
                if let scroll = v as? UIScrollView {
                    geometry.offsetProbe = self
                    geometry.offset = -scroll.contentOffset.y
                    observation = scroll.observe(\.contentOffset, options: [.new]) { [weak self] scroll, _ in
                        guard let geometry = self?.geometry else { return }
                        let offset = -scroll.contentOffset.y
                        if geometry.offset != offset { geometry.offset = offset }
                    }
                    return
                }
                ancestor = v.superview
            }
        }
    }
}
#endif
