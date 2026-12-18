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
                get: { store.enabled },
                set: { player.setAutoMixEnabled($0) }))
                .settingFeedback(of: store.enabled, name: "AutoMix")
            caption("在歌曲之间平滑过渡，不再生硬切歌。播放页的自动过渡胶囊与此开关同步。")
            Toggle("自动过渡", isOn: $store.transitionsEnabled)
                .settingFeedback(of: store.transitionsEnabled, name: "自动过渡")
            caption("关闭后只做智能顺序与响度均衡，歌曲之间无缝直切、不做重叠过渡。")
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
            Toggle("乐谱手势", isOn: $store.scoreEnabled)
                .settingFeedback(of: store.scoreEnabled, name: "乐谱手势")
            caption("条件合适时用预渲染片段做切点、静默蓄势等 DJ 手势；关闭后只做平滑重叠。")
            Toggle("意图层", isOn: $store.intentEnabled)
                .settingFeedback(of: store.intentEnabled, name: "意图层")
            caption("按两首歌的素材性格选择过渡方式（克制、落点对齐等）；关闭后用基础规则。")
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
            caption("在上一首结束前多久开始分析并预备下一首；时间越长衔接越稳，耗电略高。短歌或出点较早时会自动留足预备时间，不会因调低而赶不上衔接。")
        }
    }

    /// Coda's listening-test surface, minimal iOS form:
    /// jump to just before the next seam so it can be
    /// heard on demand, and mark the last executed seam
    /// good/bad into the feedback corpus
    /// (`AutoMixFeedbackLog`).
    private var auditionGroup: some View {
        groupCard("试听与反馈") {
            Button("试听下一过渡") {
                player.auditionNextSeam()
            }
            .frame(minHeight: 44)
            caption("跳到下一过渡开始前，留足预备时间，方便当场听衔接效果。")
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
            Toggle("强制节拍对齐", isOn: $store.forceBeatMatch)
                .settingFeedback(of: store.forceBeatMatch, name: "强制节拍对齐")
            caption("推开节拍对齐的准入门限，让更多曲对可以试听对齐效果；没有分析的曲对仍如实降级，不会编造节拍。")
            Toggle("关闭主导 deck 混合", isOn: $store.disableDominantDeckBlend)
                .settingFeedback(of: store.disableDominantDeckBlend, name: "关闭主导 deck 混合")
            caption("过渡中段改回两首歌对称交叠，不再由一首歌主导。")
            Toggle("关闭双时钟交换", isOn: $store.disableTwoClockExchange)
                .settingFeedback(of: store.disableTwoClockExchange, name: "关闭双时钟交换")
            caption("人声交接不再分开走两条时钟，改回整段混合的交接方式。")
            Toggle("固定拼接延迟补偿", isOn: Binding(
                get: { store.headLatencyPinMS != nil },
                set: { store.headLatencyPinMS = $0 ? 19 : nil }))
                .settingFeedback(of: store.headLatencyPinMS != nil, name: "固定拼接延迟补偿")
            if let pin = store.headLatencyPinMS {
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    HStack {
                        Text("补偿量")
                        Spacer()
                        Text("\(Int(pin.rounded())) ms")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: Binding(
                        get: { store.headLatencyPinMS ?? 19 },
                        set: { store.headLatencyPinMS = $0 }),
                           in: 0...80, step: 1,
                           onEditingChanged: { editing in
                               guard !editing else { return }
                               FeedbackCenter.shared.show(
                                   "拼接延迟补偿已固定为 \(Int((store.headLatencyPinMS ?? 19).rounded())) ms",
                                   kind: .success)
                           })
                        .accessibilityLabel("拼接延迟补偿量")
                        .accessibilityValue("\(Int(pin.rounded())) ms")
                }
                .frame(minHeight: 44)
            }
            caption("关闭时用引擎自己测量的补偿（自动）；开启后固定为所设毫秒数，不再学习。")
            Toggle("记录引擎轨迹", isOn: $store.engineTraceEnabled)
                .settingFeedback(of: store.engineTraceEnabled, name: "记录引擎轨迹")
            caption("记录每次过渡的增益与速率写入并落盘，供排查衔接问题；默认关，不改变听感。")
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
