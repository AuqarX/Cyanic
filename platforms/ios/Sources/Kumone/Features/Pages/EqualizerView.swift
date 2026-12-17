import SwiftUI
import Foundation

/// Beans-Music-style equalizer page.  It is intentionally a separate page so
/// the source manager remains focused on source selection and import.
struct EqualizerView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var equalizer = MoumusicEqualizer.shared
    @State private var presetName = ""
    @State private var isShowingPresetName = false

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: Theme.Spacing.xxl) {
                    previewCard
                    enableCard
                    presetsCard
                    bandsCard
                }
                .padding(Theme.Spacing.page)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .background(Color.primary.opacity(0.03).ignoresSafeArea())
            .navigationTitle("均衡器")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .alert("保存自定义预设", isPresented: $isShowingPresetName) {
            TextField("预设名称", text: $presetName)
            Button("保存") {
                let savedName = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard equalizer.saveCustomPreset(name: presetName) else {
                    FeedbackCenter.shared.show("请输入预设名称", kind: .failure)
                    return
                }
                FeedbackCenter.shared.show("已保存预设「\(savedName)」", kind: .success)
                presetName = ""
            }
            Button("取消", role: .cancel) { presetName = "" }
        } message: {
            Text("保存当前十段频响和前级增益")
        }
    }

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            HStack {
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    Text("频响预览")
                        .font(AppFont.font(.headline, weight: .semibold))
                    Text("调整下方频段，实时塑造声音")
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "waveform.path.ecg")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Theme.accent)
            }

            EqualizerCurveView(gains: equalizer.bandGains)
                .frame(height: 150)
                .padding(Theme.Spacing.lg)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))

            HStack {
                Text("31 Hz")
                Spacer()
                Text("1 kHz")
                Spacer()
                Text("16 kHz")
            }
            .font(AppFont.font(.caption))
            .foregroundStyle(.secondary)
        }
        .glassContainer()
    }

    private var enableCard: some View {
        VStack(spacing: Theme.Spacing.none) {
            HStack(spacing: Theme.Spacing.xl) {
                Image(systemName: "waveform.path.ecg.rectangle.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    Text("启用均衡器")
                        .font(AppFont.font(.body, weight: .semibold))
                    Text(equalizer.isEnabled ? "正在对播放音频实时处理" : "关闭后保持原始音频")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { equalizer.isEnabled },
                    set: { enabled in
                        equalizer.setEnabled(enabled)
                        #if os(iOS)
                        // 处理开启后切到引擎链，按所选音质播放并让均衡器立即生效。
                        if enabled { PlayerService.shared.restartCurrentForAudioProcessing() }
                        #endif
                    }
                ))
                .settingFeedback(of: equalizer.isEnabled, name: "均衡器")
                .labelsHidden()
                .tint(Theme.accent)
            }
            .frame(minHeight: 44)
            Text("均衡器与左右声道对任意音质生效（无损、母带均可处理）。")
                .font(AppFont.font(.caption2))
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)

            Divider().padding(.vertical, Theme.Spacing.lg)

            HStack {
                Text("前级增益")
                Spacer()
                Text(String(format: "%+.1f dB", equalizer.preampGain))
                    .foregroundStyle(equalizer.preampGain == 0 ? .secondary : Theme.accent)
                    .monospacedDigit()
            }
            Slider(
                value: Binding(
                    get: { equalizer.preampGain },
                    set: { equalizer.setPreampGain($0) }
                ),
                in: -12...12,
                step: 0.5
            ) { editing in
                if !editing {
                    FeedbackCenter.shared.show(
                        "前级增益：\(String(format: "%+.1f dB", equalizer.preampGain))",
                        kind: .success
                    )
                }
            }
            .tint(Theme.accent)
            HStack {
                Text("-12")
                Spacer()
                Text("不增益")
                Spacer()
                Text("+12")
            }
            .font(AppFont.font(.caption))
            .foregroundStyle(.secondary)
        }
        .glassContainer()
    }

    private var presetsCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
            HStack {
                Text("预设")
                    .font(AppFont.font(.headline, weight: .semibold))
                Spacer()
                Button {
                    isShowingPresetName = true
                } label: {
                    Label("保存当前", systemImage: "square.and.arrow.down")
                        .font(AppFont.font(.subheadline, weight: .medium))
                }
                .buttonStyle(.bordered)
            }

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: Theme.Spacing.lg) {
                ForEach(MoumusicEqualizerPreset.allCases.filter { $0 != .custom }) { preset in
                    presetButton(title: preset.displayName, selected: equalizer.selectedPreset == preset) {
                        equalizer.applyPreset(preset)
                        FeedbackCenter.shared.show("已应用预设「\(preset.displayName)」", kind: .success)
                    }
                }
            }

            ForEach(equalizer.customPresets) { preset in
                HStack(spacing: Theme.Spacing.md) {
                    Button {
                        equalizer.applyCustomPreset(preset)
                        FeedbackCenter.shared.show("已应用预设「\(preset.name)」", kind: .success)
                    } label: {
                        HStack {
                            Text(preset.name)
                            Spacer()
                            if equalizer.selectedCustomPresetName == preset.name {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    Button(role: .destructive) {
                        equalizer.deleteCustomPreset(preset)
                        FeedbackCenter.shared.show("已删除预设「\(preset.name)」", kind: .success)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.plain)
                    .frame(width: 44, height: 44)
                }
                .padding(.horizontal, Theme.Spacing.xl)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            }
        }
        .glassContainer()
    }

    private func presetButton(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(AppFont.font(.subheadline, weight: .medium))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(selected ? Theme.accent.opacity(0.18) : Color.primary.opacity(0.045), in: Capsule())
                .overlay {
                    Capsule().strokeBorder(selected ? Theme.accent.opacity(0.55) : Color.primary.opacity(0.08), lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
        .foregroundStyle(selected ? Theme.accent : .primary)
    }

    private var bandsCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.none) {
            Text("自定义调节")
                .font(AppFont.font(.headline, weight: .semibold))
            Text("范围 −12 dB 至 +12 dB")
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
                .padding(.top, Theme.Spacing.micro)

            ForEach(Array(MoumusicEqualizer.bandFrequencies.enumerated()), id: \.offset) { index, frequency in
                VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                    HStack {
                        Text(formatFrequency(frequency))
                        Spacer()
                        Text(String(format: "%+.1f dB", equalizer.bandGains[index]))
                            .foregroundStyle(equalizer.bandGains[index] == 0 ? .secondary : Theme.accent)
                            .monospacedDigit()
                    }
                    Slider(
                        value: Binding(
                            get: { equalizer.bandGains[index] },
                            set: { equalizer.setBandGain(at: index, to: $0) }
                        ),
                        in: -12...12,
                        step: 0.5
                    ) { editing in
                        if !editing {
                            FeedbackCenter.shared.show(
                                "\(formatFrequency(frequency))：\(String(format: "%+.1f dB", equalizer.bandGains[index]))",
                                kind: .success
                            )
                        }
                    }
                    .tint(Theme.accent)
                }
                .padding(.vertical, Theme.Spacing.lg)
                if index < MoumusicEqualizer.bandFrequencies.count - 1 {
                    Divider()
                }
            }
        }
        .glassContainer()
    }

    private func formatFrequency(_ value: Double) -> String {
        value >= 1_000 ? "\(Int(value / 1_000)) kHz" : "\(Int(value)) Hz"
    }
}

private struct EqualizerCurveView: View {
    let gains: [Double]

    var body: some View {
        GeometryReader { proxy in
            Canvas { context, size in
                let centerY = size.height / 2
                var grid = Path()
                for step in 1..<5 {
                    let y = size.height * CGFloat(step) / 5
                    grid.move(to: CGPoint(x: 0, y: y))
                    grid.addLine(to: CGPoint(x: size.width, y: y))
                }
                context.stroke(grid, with: .color(.secondary.opacity(0.18)), lineWidth: 1)

                guard !gains.isEmpty else { return }
                var line = Path()
                for (index, gain) in gains.enumerated() {
                    let x = size.width * CGFloat(index) / CGFloat(max(gains.count - 1, 1))
                    let y = centerY - CGFloat(gain / 12) * (size.height * 0.42)
                    if index == 0 { line.move(to: CGPoint(x: x, y: y)) }
                    else { line.addLine(to: CGPoint(x: x, y: y)) }
                }
                context.stroke(line, with: .color(Theme.accent), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }
}

private extension View {
    func glassContainer() -> some View {
        padding(16)
            .background(Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8)
            }
            .shadow(color: .black.opacity(0.03), radius: 8, y: 3)
    }
}
