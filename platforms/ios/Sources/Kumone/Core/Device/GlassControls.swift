#if os(iOS)
import SwiftUI

/// Card used by the feedback / developer sheets: the app's own glass card.
typealias GlassCard = MouGlassCard

/// Capsule button used by the feedback / developer sheets.
struct GlassButton: View {
    let title: String
    var systemName: String?
    var prominent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let systemName {
                    // SF Symbol 字形保留系统字体（图标豁免）；
                    // 文字走 AppFont（G4），不再整行套 .system。
                    Image(systemName: systemName)
                        .font(.system(size: 15, weight: .semibold))
                }
                Text(LocalizedStringKey(title))
                    .font(AppFont.font(size: 15, weight: .semibold))
            }
            .foregroundStyle(prominent ? Color.white : Color.primary)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background {
                if prominent {
                    Capsule().fill(Theme.accent)
                } else {
                    Capsule().fill(.thinMaterial)
                }
            }
        }
        .buttonStyle(.plain)
    }
}
#endif
