#if !os(iOS)
import SwiftUI

/// 非 iOS 平台没有这套悬浮底栏，探针退化成空操作，
/// 让共用页面（详情、资料库等）照样能编。
extension View {
    func bottomDockScrollProbe() -> some View { self }
}
#endif
