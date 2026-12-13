import SwiftUI

#if os(iOS)
// MeloX TextPVSettingsView 移植：Form 分组改为 Echo 卡片等价呈现
// （MeloXSettingsCard），绑定与逻辑原样。样式 Picker 原为
// .navigationLink（依赖 Form 列表），卡片内改为 .menu 等价呈现。
struct TextPVSettingsView: View {
    @Environment(AppSettings.self) private var settings

    @State private var showsResetConfirmation = false

    var body: some View {
        @Bindable var preferences = settings.textPV

        MeloXSettingsScaffold(title: "ui.settings.lyrics.style.text_pv") {
            MeloXSettingsCard(
                title: "ui.settings.text_pv.template.section",
                footerText: preferences.style.description
            ) {
                Picker("ui.settings.text_pv.style", selection: $preferences.style) {
                    ForEach(TextPVStyle.allCases) { style in
                        Label(style.title, systemImage: style.systemImage)
                            .tag(style)
                    }
                }
                .pickerStyle(.menu)
            }

            MeloXSettingsCard(
                title: "ui.settings.text_pv.playback.section",
                footerText: L10n.string("ui.settings.text_pv.playback.footer")
            ) {
                valueSlider(
                    title: L10n.string("ui.settings.text_pv.intensity"),
                    value: $preferences.motionIntensity,
                    range: TextPVPreferences.motionIntensityRange
                )

                valueSlider(
                    title: L10n.string("ui.settings.text_pv.speed"),
                    value: $preferences.animationSpeed,
                    range: TextPVPreferences.animationSpeedRange
                )
            }

            MeloXSettingsCard {
                Button("ui.settings.text_pv.reset", role: .destructive) {
                    showsResetConfirmation = true
                }
                .frame(minHeight: 44)
            }
        }
        .confirmationDialog("ui.settings.text_pv.reset.confirmation", isPresented: $showsResetConfirmation) {
            Button("ui.settings.reset.action", role: .destructive) {
                settings.textPV.reset()
            }
        }
    }

    private func valueSlider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>
    ) -> some View {
        let valueText = L10n.percent(value.wrappedValue)

        return VStack(alignment: .leading, spacing: 8) {
            LabeledContent(title, value: valueText)
            Slider(value: value, in: range, step: 0.1)
                .accessibilityLabel(title)
                .accessibilityValue(valueText)
        }
    }
}
#endif
