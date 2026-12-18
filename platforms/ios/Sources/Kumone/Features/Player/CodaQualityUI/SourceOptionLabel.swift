import SwiftUI

/// A source row in 音源优选 (Coda `SourceOptionLabel`): title, a
/// detail line, its warning in red, and its state on the trailing
/// edge — the best badge, the playing checkmark, or the chevron.
struct SourceOptionLabel: View {
    let title: String
    let detail: String
    /// In red under the detail: no permission, or a tier the file
    /// does not hold.
    var warning: String? = nil
    var isCurrent = false
    var isBest = false
    var isLoading = false
    var isAvailable = true
    /// This row's switch (or probe) failed: the red warning
    /// triangle takes the trailing edge.
    var isFailed = false

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.lg) {
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                HStack(spacing: Theme.Spacing.sm) {
                    Text(title)
                        .font(AppFont.font(.body))
                        .foregroundStyle(isAvailable || isLoading ? .primary : .secondary)
                    if isBest {
                        Text("最佳")
                            .font(AppFont.font(.caption2, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Theme.accent.opacity(0.12), in: Capsule())
                    }
                }
                if !detail.isEmpty {
                    Text(detail)
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if let warning, !warning.isEmpty {
                    Text(warning)
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.red)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: Theme.Spacing.md)
            if isLoading {
                ProgressView().controlSize(.small)
            } else if isCurrent {
                Image(systemName: "checkmark")
                    .font(AppFont.font(.body, weight: .semibold))
                    .foregroundStyle(Theme.accent)
            } else if isFailed {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(AppFont.font(.body, weight: .semibold))
                    .foregroundStyle(.red)
                    .accessibilityLabel("切换失败")
            } else if false {
                Image(systemName: "checkmark")
                    .font(AppFont.font(.body, weight: .semibold))
                    .foregroundStyle(Theme.accent)
            } else if isAvailable {
                Image(systemName: "chevron.right")
                    .font(AppFont.font(.caption, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}
