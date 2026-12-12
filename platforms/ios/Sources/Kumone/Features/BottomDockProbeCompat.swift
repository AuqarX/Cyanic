#if !os(iOS)
import SwiftUI

/// 非 iOS 平台没有这套悬浮底栏，探针退化成空操作，
/// 让共用页面（详情、资料库等）照样能编。
extension View {
    func bottomDockScrollProbe() -> some View { self }

    /// 大标题折叠是 iOS 顶栏效果，非 iOS 只保留静态大标题。
    func echoTitleCollapseBar(title: String, offset: CGFloat) -> some View { self }
    func echoTitleCollapseScroll(offset: Binding<CGFloat>) -> some View { self }
    func echoTitleCollapseContent(offset: Binding<CGFloat>) -> some View { self }
}

/// 非 iOS 的静态大标题：只出字，不做滚动折叠。
struct EchoLargeTitleHeader: View {
    let title: String
    var offset: CGFloat = 0
    var leadingPadding: CGFloat = 0

    var body: some View {
        Text(title)
            .font(.largeTitle.bold())
            .foregroundStyle(.primary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, leadingPadding)
            .accessibilityAddTraits(.isHeader)
    }
}
#endif
