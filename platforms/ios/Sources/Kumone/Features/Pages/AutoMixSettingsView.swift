import SwiftUI

/// AutoMix settings page (Coda borrow #9), following the
/// Coda layout the user specified. Every control writes
/// through `AutoMix017Preferences` (the `automix.*` keys are
/// unchanged from the retired store) and takes effect on the
/// next transition; the master switch is the same state
/// the playback-page capsule toggles.
struct AutoMixSettingsView: View {
    @Environment(PlayerService.self) private var player
    @ObservedObject private var prefs = AutoMix017Preferences.shared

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
                auditionGroup
                advancedGroup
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
                get: { prefs.isEnabled },
                set: { player.setAutoMixEnabled($0) }))
                .settingFeedback(of: prefs.isEnabled, name: "AutoMix")
            caption("在歌曲之间平滑过渡，不再生硬切歌。播放页的自动过渡胶囊与此开关同步。")
            SettingsItemDivider()
            Toggle("自动过渡", isOn: $prefs.transitionsEnabled)
                .settingFeedback(of: prefs.transitionsEnabled, name: "自动过渡")
            caption("关闭后只做智能顺序与响度均衡，歌曲之间无缝直切、不做重叠过渡。")
        }
    }

    private var modeGroup: some View {
        groupCard("模式") {
            HStack {
                Text("混音方式")
                Spacer()
                Picker("混音方式", selection: $prefs.mode) {
                    ForEach(AutoMixMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .settingFeedback(of: prefs.mode, message: { (mode: AutoMixMode) in
                    "混音方式已切换为\(mode.title)"
                })
            }
            caption(prefs.mode.description)
        }
    }

    private var transitionGroup: some View {
        groupCard("过渡") {
            HStack {
                Text("过渡长度")
                Spacer()
                Picker("过渡长度", selection: $prefs.transitionBars) {
                    ForEach(AutoMixTransitionBars.allCases) { bars in
                        Text(bars.title).tag(bars)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .settingFeedback(of: prefs.transitionBars, message: { (bars: AutoMixTransitionBars) in
                    "过渡长度已设置为 \(bars.rawValue) 小节"
                })
            }
            SettingsItemDivider()
            HStack {
                Text("提前结束")
                Spacer()
                Picker("提前结束", selection: $prefs.tailCutBars) {
                    ForEach(AutoMixTailCutBars.allCases) { bars in
                        Text(bars.title).tag(bars)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .settingFeedback(of: prefs.tailCutBars, message: { (bars: AutoMixTailCutBars) in
                    bars == .none ? "上一首将播放到结尾" : "上一首提前 \(bars.rawValue) 小节结束"
                })
            }
            SettingsItemDivider()
            Toggle("专辑顺序播放不过渡", isOn: $prefs.albumOrderNoTransition)
                .settingFeedback(of: prefs.albumOrderNoTransition, name: "专辑顺序播放不过渡")
            caption("过渡在上一首结束前开始：先提前结束尾部，再用过渡长度的小节数完成重叠。按专辑顺序连播时不做过渡，保留专辑本身的衔接。")
        }
    }

    private var tempoGroup: some View {
        groupCard("速度") {
            Toggle("速度匹配", isOn: $prefs.tempoMatchingEnabled)
                .settingFeedback(of: prefs.tempoMatchingEnabled, name: "速度匹配")
            caption("过渡期间微调速度，让两首歌的节拍对齐。")
            if prefs.tempoMatchingEnabled {
                SettingsItemDivider()
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    HStack {
                        Text("最大速度调整")
                        Spacer()
                        Text("\(Int(prefs.maximumTempoAdjustmentPercent.rounded()))%")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: $prefs.maximumTempoAdjustmentPercent, in: 1...8, step: 1,
                           onEditingChanged: { editing in
                               guard !editing else { return }
                               FeedbackCenter.shared.show(
                                   "最大速度调整已设置为 \(Int(prefs.maximumTempoAdjustmentPercent.rounded()))%",
                                   kind: .success)
                           })
                        .accessibilityLabel("最大速度调整")
                        .accessibilityValue("\(Int(prefs.maximumTempoAdjustmentPercent.rounded()))%")
                }
                .frame(minHeight: 44)
            }
        }
    }

    private var analysisGroup: some View {
        groupCard("智能分析") {
            Toggle("跳过安静的开头", isOn: $prefs.skipsQuietOpening)
                .settingFeedback(of: prefs.skipsQuietOpening, name: "跳过安静的开头")
            SettingsItemDivider()
            Toggle("分析在线歌曲", isOn: $prefs.analyzesStreamingTracks)
                .settingFeedback(of: prefs.analyzesStreamingTracks, name: "分析在线歌曲")
            caption("关闭后只分析已缓存或已下载的歌曲，可节省流量。")
            SettingsItemDivider()
            Toggle("智能顺序", isOn: $prefs.orderEnabled)
                .settingFeedback(of: prefs.orderEnabled, name: "智能顺序")
            caption("按过渡兼容度重排后续歌曲，让相邻两首更容易自然衔接；不改变「接下来播放」与手动顺序。")
            SettingsItemDivider()
            Toggle("响度均衡", isOn: $prefs.loudnessCompensationEnabled)
                .settingFeedback(of: prefs.loudnessCompensationEnabled, name: "响度均衡")
            caption("按每首歌的母带响度做恒定增益补偿，避免切歌时音量突变。")
            SettingsItemDivider()
            Toggle("乐谱手势", isOn: $prefs.scoreEnabled)
                .settingFeedback(of: prefs.scoreEnabled, name: "乐谱手势")
            caption("条件合适时用预渲染片段做切点、静默蓄势等 DJ 手势；关闭后只做平滑重叠。")
            SettingsItemDivider()
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack {
                    Text("最低分析置信度")
                    Spacer()
                    Text("\(Int((prefs.minimumAnalysisConfidence * 100).rounded()))%")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: Binding(
                    get: { prefs.minimumAnalysisConfidence * 100 },
                    set: { prefs.minimumAnalysisConfidence = $0 / 100 }),
                       in: 20...80, step: 1,
                       onEditingChanged: { editing in
                           guard !editing else { return }
                           FeedbackCenter.shared.show(
                               "最低分析置信度已设置为 \(Int((prefs.minimumAnalysisConfidence * 100).rounded()))%",
                               kind: .success)
                       })
                    .accessibilityLabel("最低分析置信度")
                    .accessibilityValue("\(Int((prefs.minimumAnalysisConfidence * 100).rounded()))%")
            }
            .frame(minHeight: 44)
            caption("低于此置信度的分析不参与智能混音，按下方失败策略处理。")
        }
    }

    private var fallbackGroup: some View {
        groupCard("失败策略") {
            HStack {
                Text("分析失败")
                Spacer()
                Picker("分析失败时", selection: $prefs.fallbackBehavior) {
                    ForEach(AutoMixFallbackBehavior.allCases) { fallback in
                        Text(fallback.title).tag(fallback)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .settingFeedback(of: prefs.fallbackBehavior, message: { (fallback: AutoMixFallbackBehavior) in
                    "分析失败时已设置为\(fallback.title)"
                })
            }
            caption(prefs.fallbackBehavior.description)
            SettingsItemDivider()
            HStack {
                Text("淡化曲线")
                Spacer()
                Picker("淡化曲线", selection: $prefs.fadeCurve) {
                    ForEach(AutoMixFadeCurve.allCases) { curve in
                        Text(curve.title).tag(curve)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .settingFeedback(of: prefs.fadeCurve, message: { (curve: AutoMixFadeCurve) in
                    "淡化曲线已切换为\(curve.title)"
                })
            }
            caption(prefs.fadeCurve.description)
        }
    }

    private var prepareGroup: some View {
        groupCard("准备") {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack {
                    Text("提前准备")
                    Spacer()
                    Text("结束前 \(Int(prefs.preloadLeadTime.rounded())) 秒")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $prefs.preloadLeadTime, in: 30...180, step: 5,
                       onEditingChanged: { editing in
                           guard !editing else { return }
                           FeedbackCenter.shared.show(
                               "提前准备已设置为结束前 \(Int(prefs.preloadLeadTime.rounded())) 秒",
                               kind: .success)
                       })
                    .accessibilityLabel("提前准备")
                    .accessibilityValue("结束前 \(Int(prefs.preloadLeadTime.rounded())) 秒")
            }
            .frame(minHeight: 44)
            caption("在上一首结束前多久开始分析并预备下一首；时间越长衔接越稳，耗电略高。短歌或出点较早时会自动留足预备时间，不会因调低而赶不上衔接。")
        }
    }

    /// Coda's listening-test surface, minimal iOS form:
    /// jump to just before the next seam so it can be
    /// heard on demand, and mark the last executed seam
    /// good/bad into the feedback corpus
    /// (`AutoMix017Feedback`).
    private var auditionGroup: some View {
        groupCard("试听与反馈") {
            Button("试听下一过渡") {
                player.auditionNextSeam()
            }
            .frame(minHeight: 44)
            caption("跳到下一过渡开始前，留足预备时间，方便当场听衔接效果。")
            SettingsItemDivider()
            HStack(spacing: Theme.Spacing.lg) {
                Button("上一过渡好") {
                    player.markLastSeam(verdict: .good)
                }
                .frame(minHeight: 44)
                Button("上一过渡不好") {
                    player.markLastSeam(verdict: .bad)
                }
                .frame(minHeight: 44)
            }
            caption("把刚听到的过渡记入反馈语料，供后续校准复盘。")
        }
    }

    /// Coda's debug-override data layer, minimal iOS
    /// form: the four overrides that change what plays
    /// (or what is recorded), all defaulting to the
    /// shipped behaviour. The macOS panel window itself
    /// is not ported.
    private var advancedGroup: some View {
        groupCard("高级") {
            Toggle("强制节拍对齐", isOn: $prefs.forceBeatMatch)
                .settingFeedback(of: prefs.forceBeatMatch, name: "强制节拍对齐")
            caption("推开节拍对齐的准入门限，让更多曲对可以试听对齐效果；没有分析的曲对仍如实降级，不会编造节拍。")
            SettingsItemDivider()
            Toggle("关闭过渡 EQ 包络", isOn: $prefs.disableEQEnvelope)
                .settingFeedback(of: prefs.disableEQEnvelope, name: "关闭过渡 EQ 包络")
            caption("过渡期间不再用 EQ 包络给两首歌让频段，改回纯增益交叠。")
            SettingsItemDivider()
            Toggle("关闭速度弯曲", isOn: $prefs.disableTempoRamp)
                .settingFeedback(of: prefs.disableTempoRamp, name: "关闭速度弯曲")
            caption("过渡期间两首歌都保持原速，不再微调速度对齐节拍。")
            SettingsItemDivider()
            Toggle("固定拼接延迟补偿", isOn: Binding(
                get: { prefs.headLatencyPinMS != nil },
                set: { prefs.headLatencyPinMS = $0 ? 19 : nil }))
                .settingFeedback(of: prefs.headLatencyPinMS != nil, name: "固定拼接延迟补偿")
            if let pin = prefs.headLatencyPinMS {
                SettingsItemDivider()
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    HStack {
                        Text("补偿量")
                        Spacer()
                        Text("\(Int(pin.rounded())) ms")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: Binding(
                        get: { prefs.headLatencyPinMS ?? 19 },
                        set: { prefs.headLatencyPinMS = $0 }),
                           in: 0...80, step: 1,
                           onEditingChanged: { editing in
                               guard !editing else { return }
                               FeedbackCenter.shared.show(
                                   "拼接延迟补偿已固定为 \(Int((prefs.headLatencyPinMS ?? 19).rounded())) ms",
                                   kind: .success)
                           })
                        .accessibilityLabel("拼接延迟补偿量")
                        .accessibilityValue("\(Int(pin.rounded())) ms")
                }
                .frame(minHeight: 44)
            }
            caption("关闭时用引擎自己测量的补偿（自动）；开启后固定为所设毫秒数，不再学习。")
            SettingsItemDivider()
            Toggle("记录引擎轨迹", isOn: $prefs.engineTraceEnabled)
                .settingFeedback(of: prefs.engineTraceEnabled, name: "记录引擎轨迹")
            caption("记录每次过渡的增益与速率写入并落盘，供排查衔接问题；默认关，不改变听感。")
        }
    }

    private var resetGroup: some View {
        groupCard("还原") {
            Button("恢复默认设置", role: .destructive) {
                prefs.reset()
                player.setAutoMixEnabled(prefs.isEnabled)
                FeedbackCenter.shared.show("AutoMix 已恢复默认设置", kind: .success)
            }
            .frame(minHeight: 44)
        }
    }
}
