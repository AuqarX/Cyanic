import SwiftUI

/// AutoMix settings page (Coda borrow #9), following the
/// Coda layout the user specified. Every control writes
/// through AutoMixSettingsStore and takes effect on the
/// next transition; the master switch is the same state
/// the playback-page capsule toggles.
struct AutoMixSettingsView: View {
    @Environment(PlayerService.self) private var player
    @Bindable private var store = AutoMixSettingsStore.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                masterGroup
                modeGroup
                transitionGroup
                tempoGroup
                analysisGroup
                fallbackGroup
                prepareGroup
                resetGroup
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.top, Theme.Spacing.page)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .background(pageFill.ignoresSafeArea())
        .navigationTitle("AutoMix")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var pageFill: Color {
        #if os(iOS)
        Color(uiColor: .systemGroupedBackground)
        #else
        Color.clear
        #endif
    }

    private var cardFill: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color.primary.opacity(0.05)
        #endif
    }

    @ViewBuilder
    private func groupCard<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            Text(title)
                .font(AppFont.font(.headline))
                .foregroundStyle(.secondary)
                .padding(.horizontal, Theme.Spacing.xxl)
            VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
                content()
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.vertical, Theme.Spacing.page)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(cardFill, in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(AppFont.font(.caption))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Groups

    private var masterGroup: some View {
        groupCard("自动混音") {
            Toggle("AutoMix", isOn: Binding(
                get: { store.enabled },
                set: { player.setAutoMixEnabled($0) }))
                .settingFeedback(of: store.enabled, name: "AutoMix")
            caption("在歌曲之间平滑过渡，不再生硬切歌。播放页的自动过渡胶囊与此开关同步。")
        }
    }

    private var modeGroup: some View {
        groupCard("模式") {
            Picker("混音方式", selection: $store.mode) {
                ForEach(AutoMixSettingsStore.Mode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.menu)
            .settingFeedback(of: store.mode, message: { (mode: AutoMixSettingsStore.Mode) in
                "混音方式已切换为\(mode.displayName)"
            })
            caption(store.mode.detail)
        }
    }

    private var transitionGroup: some View {
        groupCard("过渡") {
            Picker("过渡长度", selection: $store.transitionBars) {
                ForEach(AutoMixSettingsStore.transitionBarOptions, id: \.self) { bars in
                    Text("\(bars) 小节").tag(bars)
                }
            }
            .pickerStyle(.menu)
            .settingFeedback(of: store.transitionBars, message: { (bars: Int) in
                "过渡长度已设置为 \(bars) 小节"
            })
            Picker("提前结束", selection: $store.earlyEndBars) {
                ForEach(AutoMixSettingsStore.earlyEndBarOptions, id: \.self) { bars in
                    Text(bars == 0 ? "播放到结尾" : "提前 \(bars) 小节").tag(bars)
                }
            }
            .pickerStyle(.menu)
            .settingFeedback(of: store.earlyEndBars, message: { (bars: Int) in
                bars == 0 ? "上一首将播放到结尾" : "上一首提前 \(bars) 小节结束"
            })
            Toggle("专辑顺序播放不过渡", isOn: $store.albumOrderNoTransition)
                .settingFeedback(of: store.albumOrderNoTransition, name: "专辑顺序播放不过渡")
            caption("过渡在上一首结束前开始：先提前结束尾部，再用过渡长度的小节数完成重叠。按专辑顺序连播时不做过渡，保留专辑本身的衔接。")
        }
    }

    private var tempoGroup: some View {
        groupCard("速度") {
            Toggle("速度匹配", isOn: $store.tempoMatch)
                .settingFeedback(of: store.tempoMatch, name: "速度匹配")
            caption("过渡期间微调速度，让两首歌的节拍对齐。")
            if store.tempoMatch {
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    HStack {
                        Text("最大速度调整")
                        Spacer()
                        Text("\(Int(store.maxTempoAdjustPercent.rounded()))%")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: $store.maxTempoAdjustPercent, in: 0...10, step: 1,
                           onEditingChanged: { editing in
                               guard !editing else { return }
                               FeedbackCenter.shared.show(
                                   "最大速度调整已设置为 \(Int(store.maxTempoAdjustPercent.rounded()))%",
                                   kind: .success)
                           })
                        .accessibilityLabel("最大速度调整")
                        .accessibilityValue("\(Int(store.maxTempoAdjustPercent.rounded()))%")
                }
                .frame(minHeight: 44)
            }
        }
    }

    private var analysisGroup: some View {
        groupCard("智能分析") {
            Toggle("跳过安静的开头", isOn: $store.skipQuietIntro)
                .settingFeedback(of: store.skipQuietIntro, name: "跳过安静的开头")
            Toggle("分析在线歌曲", isOn: $store.analyzeOnline)
                .settingFeedback(of: store.analyzeOnline, name: "分析在线歌曲")
            caption("关闭后只分析已缓存或已下载的歌曲，可节省流量。")
            Toggle("智能顺序", isOn: $store.orderEnabled)
                .settingFeedback(of: store.orderEnabled, name: "智能顺序")
            caption("按过渡兼容度重排后续歌曲，让相邻两首更容易自然衔接；不改变「接下来播放」与手动顺序。")
            Toggle("响度均衡", isOn: $store.loudnessCompensationEnabled)
                .settingFeedback(of: store.loudnessCompensationEnabled, name: "响度均衡")
            caption("按每首歌的母带响度做恒定增益补偿，避免切歌时音量突变。")
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack {
                    Text("最低分析置信度")
                    Spacer()
                    Text("\(Int(store.minConfidencePercent.rounded()))%")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $store.minConfidencePercent, in: 0...100, step: 1,
                       onEditingChanged: { editing in
                           guard !editing else { return }
                           FeedbackCenter.shared.show(
                               "最低分析置信度已设置为 \(Int(store.minConfidencePercent.rounded()))%",
                               kind: .success)
                       })
                    .accessibilityLabel("最低分析置信度")
                    .accessibilityValue("\(Int(store.minConfidencePercent.rounded()))%")
            }
            .frame(minHeight: 44)
            caption("低于此置信度的分析不参与智能混音，按下方失败策略处理。")
        }
    }

    private var fallbackGroup: some View {
        groupCard("失败策略") {
            Picker("分析失败时", selection: $store.fallback) {
                ForEach(AutoMixSettingsStore.Fallback.allCases) { fallback in
                    Text(fallback.displayName).tag(fallback)
                }
            }
            .pickerStyle(.menu)
            .settingFeedback(of: store.fallback, message: { (fallback: AutoMixSettingsStore.Fallback) in
                "分析失败时已设置为\(fallback.displayName)"
            })
            caption(store.fallback.detail)
            Picker("淡化曲线", selection: $store.fadeCurve) {
                ForEach(AutoMixSettingsStore.FadeCurve.allCases) { curve in
                    Text(curve.displayName).tag(curve)
                }
            }
            .pickerStyle(.menu)
            .settingFeedback(of: store.fadeCurve, message: { (curve: AutoMixSettingsStore.FadeCurve) in
                "淡化曲线已切换为\(curve.displayName)"
            })
            caption(store.fadeCurve.detail)
        }
    }

    private var prepareGroup: some View {
        groupCard("准备") {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack {
                    Text("提前准备")
                    Spacer()
                    Text("结束前 \(Int(store.prepareLeadSeconds.rounded())) 秒")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $store.prepareLeadSeconds, in: 30...180, step: 5,
                       onEditingChanged: { editing in
                           guard !editing else { return }
                           FeedbackCenter.shared.show(
                               "提前准备已设置为结束前 \(Int(store.prepareLeadSeconds.rounded())) 秒",
                               kind: .success)
                       })
                    .accessibilityLabel("提前准备")
                    .accessibilityValue("结束前 \(Int(store.prepareLeadSeconds.rounded())) 秒")
            }
            .frame(minHeight: 44)
            caption("在上一首结束前多久开始分析并预备下一首；时间越长衔接越稳，耗电略高。")
        }
    }

    private var resetGroup: some View {
        groupCard("还原") {
            Button("恢复默认设置", role: .destructive) {
                store.resetToDefaults()
                player.setAutoMixEnabled(store.enabled)
                FeedbackCenter.shared.show("AutoMix 已恢复默认设置", kind: .success)
            }
            .frame(minHeight: 44)
        }
    }
}
