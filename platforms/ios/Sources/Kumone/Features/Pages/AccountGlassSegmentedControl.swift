#if os(iOS)
import SwiftUI

/// 液态玻璃滑块分段条（fix211 账号详情「关注与粉丝」
/// 分类条）：玻璃轨道 + 可滑动玻璃滑块，点按与横拖
/// 都切换（拖动松手吸附最近段），材质口径与歌单广场
/// 分类条同族（compatGlass 轨道 + 静态材质滑块）。
/// 段数由调用方给（网易云 2 段、QQ 4 段），计数为
/// nil 时不显示数字（计数以列表接口 total 为准，
/// 未落地不编数）。
struct AccountGlassSegmentedControl: View {
    let titles: [String]
    var counts: [Int?] = []
    @Binding var selection: Int
    var onSelect: (Int) -> Void = { _ in }

    @State private var dragTranslation: CGFloat = 0
    @State private var dragCancelled = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let trackPadding: CGFloat = 4
    private let segmentHeight: CGFloat = 36

    var body: some View {
        GeometryReader { geometry in
            let count = max(titles.count, 1)
            let segmentWidth = max(
                (geometry.size.width - trackPadding * 2) / CGFloat(count), 1)
            let thumbOffset = clampedThumbOffset(
                segmentWidth: segmentWidth, count: count)
            let displayIndex = nearestIndex(
                thumbOffset: thumbOffset, segmentWidth: segmentWidth, count: count)
            ZStack(alignment: .leading) {
                Color.clear
                    .frame(width: geometry.size.width,
                           height: segmentHeight + trackPadding * 2)
                    .compatGlass(in: Capsule())
                Capsule()
                    .fill(Theme.Glass.staticMaterial)
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
                    .frame(width: segmentWidth, height: segmentHeight)
                    .offset(x: trackPadding + thumbOffset)
                HStack(spacing: Theme.Spacing.none) {
                    ForEach(Array(titles.enumerated()), id: \.offset) { index, title in
                        segmentButton(
                            index: index, title: title,
                            selected: displayIndex == index,
                            width: segmentWidth)
                    }
                }
                .padding(.horizontal, trackPadding)
            }
            .contentShape(Capsule())
            .simultaneousGesture(dragGesture(segmentWidth: segmentWidth, count: count))
        }
        .frame(height: segmentHeight + trackPadding * 2)
    }

    private func segmentButton(
        index: Int, title: String, selected: Bool, width: CGFloat
    ) -> some View {
        let label = counts.indices.contains(index) && counts[index] != nil
            ? "\(title) \(counts[index] ?? 0)" : title
        return Button {
            select(index)
        } label: {
            Text(label)
                .font(AppFont.font(size: 13, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: width, height: segmentHeight)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : [.isButton])
    }

    private func dragGesture(segmentWidth: CGFloat, count: Int) -> some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                // 纵向占优的拖动让给页面滚动：不跟手、
                // 松手不切换。
                if abs(value.translation.height) > abs(value.translation.width) {
                    dragCancelled = true
                    dragTranslation = 0
                    return
                }
                dragCancelled = false
                dragTranslation = value.translation.width
            }
            .onEnded { _ in
                let target = nearestIndex(
                    thumbOffset: clampedThumbOffset(
                        segmentWidth: segmentWidth, count: count),
                    segmentWidth: segmentWidth, count: count)
                let cancelled = dragCancelled
                dragTranslation = 0
                dragCancelled = false
                if !cancelled {
                    select(target)
                }
            }
    }

    private func clampedThumbOffset(segmentWidth: CGFloat, count: Int) -> CGFloat {
        let base = CGFloat(min(max(selection, 0), count - 1)) * segmentWidth
        let raw = base + dragTranslation
        return min(max(raw, 0), CGFloat(count - 1) * segmentWidth)
    }

    private func nearestIndex(
        thumbOffset: CGFloat, segmentWidth: CGFloat, count: Int
    ) -> Int {
        guard segmentWidth > 0 else { return 0 }
        let index = Int((thumbOffset / segmentWidth).rounded())
        return min(max(index, 0), count - 1)
    }

    private func select(_ index: Int) {
        guard titles.indices.contains(index) else { return }
        if index != selection {
            Haptics.tap()
        }
        withAnimation(Theme.Animation.gated(
            Theme.Animation.springStandard, reduceMotion: reduceMotion)) {
            selection = index
        }
        onSelect(index)
    }
}
#endif
