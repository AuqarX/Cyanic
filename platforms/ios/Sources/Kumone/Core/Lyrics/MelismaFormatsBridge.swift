import Foundation
import MelismaFormats
import MelismaKit

/// MelismaFormats 接入桥（2026-12-18 MelismaKit 全量接入）：
/// Cyanic 取词管线（MeloX LyricsService，禁区不改）输出的
/// `[LyricLine]` 在发布前经 MelismaFormats 管线做时间/结构
/// 修复与双语辅轨合并；原始文本入口（自定义歌词）经
/// MelismaFormats 八格式解析（TTML/LRC/LRC-A2/YRC/QRC/
/// LYS/LYL/LQE）。任一步失败或结果为空一律回退现行路径
/// 原样输出，不改变取词与排名逻辑。
enum MelismaFormatsBridge {

    /// 制作信息清洗偏好的非隔离读取（与 AppSettings 的
    /// `melismaStripCreditLines` 同键同默认）：自定义歌词
    /// 解析在非隔离上下文运行，不能直读 @MainActor 的
    /// AppSettings。
    nonisolated static var stripCreditLinesPreference: Bool {
        UserDefaults.standard.object(
            forKey: "cyanic.melismaStripCreditLines"
        ) as? Bool ?? true
    }

    /// 歌词解析修复开关的非隔离读取（与 AppSettings 的
    /// `melismaFormatsRepairEnabled` 同键同默认）：关闭时
    /// 自定义歌词也不走 Melisma 解析，回退现行路径。
    nonisolated static var repairEnabledPreference: Bool {
        UserDefaults.standard.object(
            forKey: "cyanic.melismaFormatsRepairEnabled"
        ) as? Bool ?? true
    }

    /// 对唱说话人推断开关的非隔离读取（与 AppSettings 的
    /// `melismaSpeakerDuetInferenceEnabled` 同键同默认，
    /// fix174）：开启时无 TTML agent 声明的歌词按
    /// 「男：/女：」式说话人前缀推断对唱声部。
    nonisolated static var speakerDuetInferencePreference: Bool {
        UserDefaults.standard.object(
            forKey: "cyanic.melismaSpeakerDuetInferenceEnabled"
        ) as? Bool ?? true
    }

    /// 修复管线配置：结构修复全开；清洗开双语折叠与间奏
    /// 截断，制作信息清洗跟随设置；纯音乐占位只检测不
    /// 清空（Cyanic 纯音乐判定在取词层，见 LyricSourceMerger
    /// 的 hasPureMusicEvidence，修复层不越权删行）。
    private static func pipelineConfiguration(
        stripCreditLines: Bool,
        applyOffsetMetadata: Bool,
        titleHint: String? = nil,
        artistHint: String? = nil
    ) -> LyricsPipelineConfiguration {
        var repair = LyricsRepairOptions.standard
        // Cyanic 行已是应用过偏移的媒体时间，文档无 offset
        // 元数据；修复路径关掉偏移应用避免双重平移。原始
        // 文本解析路径保留偏移应用（[offset:] 标签）。
        repair.applyOffsetMetadata = applyOffsetMetadata
        var clean = LyricsCleanOptions.playback
        clean.stripCreditLines = stripCreditLines
        clean.pairedBilingualTranslationLanguage = "zh-Hans"
        clean.dropInstrumentalPlaceholder = false
        // 标题/歌手提示收紧制作信息清洗的首行启发式：
        // 有提示时「歌名 - 歌手」式首行按提示判定，
        // 避免误伤真实歌词行。
        clean.trackTitleHint = titleHint.flatMap {
            $0.isEmpty ? nil : $0
        }
        clean.trackArtistHint = artistHint.flatMap {
            $0.isEmpty ? nil : $0
        }
        // 括号背景推断：行内（…）段拆为背景行（独立
        // 整行括号不拆）。
        clean.inferBracketBackground = true
        // 对唱推断（fix174 全量接入，用户定版「都接
        // 过来」）：说话人前缀推断要求全文 ≥2 个不同
        // 非制作信息说话人标签才生效，TTML 已声明
        // agent 的文档不被覆盖（原行 agent 在回写时
        // 优先保留，见 agent(for:)）；整行括号对唱
        // 推断与背景推断同开。推断总开关跟随设置。
        let inferDuet = speakerDuetInferencePreference
        clean.inferSpeakerDuet = inferDuet
        clean.inferBracketDuet = inferDuet
        return LyricsPipelineConfiguration(
            parse: LyricsParseOptions(),
            repair: repair,
            clean: clean
        )
    }

    /// 对取词输出做修复。`duration` 为媒体时长（秒，0 表示
    /// 未知）。返回修复后的行；失败/为空时返回原行。
    static func repairedLines(
        _ lines: [LyricLine],
        duration: TimeInterval,
        stripCreditLines: Bool,
        titleHint: String? = nil,
        artistHint: String? = nil
    ) -> [LyricLine] {
        guard !lines.isEmpty else { return lines }
        let document = LyricsDocument(lines: lines, duration: duration)
        let pipeline = LyricsPipeline(
            pipelineConfiguration(
                stripCreditLines: stripCreditLines,
                applyOffsetMetadata: false,
                titleHint: titleHint,
                artistHint: artistHint
            )
        )
        guard let result = try? pipeline.process(document),
              !result.document.groups.isEmpty else {
            return lines
        }
        let converted = cyanicLines(
            from: result.document,
            originals: lines
        )
        return converted.isEmpty ? lines : converted
    }

    /// 原始歌词文本的八格式解析（自定义歌词入口）。解析
    /// 成功返回修复后的行；格式不可识别或结果为空返回 nil，
    /// 调用方回退现行 LRC/TTML 路径。
    static func parseAnyFormat(
        _ text: String,
        stripCreditLines: Bool,
        titleHint: String? = nil,
        artistHint: String? = nil
    ) -> [LyricLine]? {
        let pipeline = LyricsPipeline(
            pipelineConfiguration(
                stripCreditLines: stripCreditLines,
                applyOffsetMetadata: true,
                titleHint: titleHint,
                artistHint: artistHint
            )
        )
        guard let result = try? pipeline.process(text),
              !result.document.groups.isEmpty else {
            return nil
        }
        let converted = cyanicLines(from: result.document, originals: [])
        return converted.isEmpty ? nil : converted
    }

    /// 导出当前歌词为 LRC / LRC-A2 / TTML 文本（设置页
    /// 复制导出用）。失败返回 nil。
    static func exportText(
        lines: [LyricLine],
        duration: TimeInterval,
        format: LyricsExportFormat
    ) -> String? {
        guard !lines.isEmpty else { return nil }
        let document = LyricsDocument(lines: lines, duration: duration)
        var options = LyricsExportOptions()
        options.defaultTranslationLanguage = "zh-Hans"
        guard let result = try? LyricsExporter().export(
            document,
            as: format,
            options: options
        ), !result.text.isEmpty else {
            return nil
        }
        return result.text
    }

    // MARK: - Melisma 文档 → Cyanic 行

    /// 把修复后的文档转回 Cyanic 行。文档由
    /// `LyricsDocument(lines:duration:)` 构建时 sourceID 写
    /// 的是原行下标，据此保留原行 id/agent/罗马音逐字
    /// 等修复层不承载的字段；修复新建/合并的行走新建
    /// 路径。原行下标越界或缺失时按新行处理。
    private static func cyanicLines(
        from document: LyricsDocument,
        originals: [LyricLine]
    ) -> [LyricLine] {
        document.groups.compactMap { group in
            cyanicLine(
                from: group,
                originals: originals,
                metadata: document.metadata
            )
        }
    }

    private static func cyanicLine(
        from group: LyricGroup,
        originals: [LyricLine],
        metadata: [String: [String]]
    ) -> LyricLine? {
        let main = group.main
        let text = main.text.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !text.isEmpty, main.range.isValid else { return nil }

        let original = originalLine(for: main, in: originals)
        let convertedSyllables = cyanicSyllables(from: main)
        // 修复未改动原行起点且转换无逐字时（如单音节行
        // 被合成词吞掉），保留原行逐字，避免逐字信息丢失。
        let syllables: [LyricSyllable]
        if convertedSyllables.isEmpty,
           let original,
           abs(original.time - main.range.start) < 0.001 {
            syllables = original.syllables
        } else if let original,
                  convertedSyllables.count == original.syllables.count,
                  convertedSyllables.allSatisfy({ $0.ruby.isEmpty }),
                  original.syllables.contains(where: { !$0.ruby.isEmpty }) {
            // 管线重建词时注音可能被丢弃（fix174）：
            // 音节数未变时按下标从原行恢复 Ruby，
            // 注音时间随音节平移量同步并钳制在
            // 音节区间内，防重定时后注音错位。
            syllables = restoredRubySyllables(
                converted: convertedSyllables,
                original: original.syllables
            )
        } else {
            syllables = convertedSyllables
        }
        let translation = layerText(
            in: main.translations,
            preferredLanguage: "zh-Hans"
        ) ?? original?.translation
        let romanizationLayer = main.romanizations.first
        let romanization = romanizationLayer?.text
            ?? original?.romanization
        // 罗马音层为纯文本时无逐字词，保留原行罗马音逐字。
        let romanizationSyllables: [LyricSyllable]
        if let romanizationLayer, !romanizationLayer.words.isEmpty {
            romanizationSyllables = romanizationLayer.words.map {
                LyricSyllable(
                    text: $0.text,
                    startTime: $0.range.start,
                    endTime: $0.range.end ?? $0.range.start
                )
            }
        } else {
            romanizationSyllables =
                original?.romanizationSyllables ?? []
        }

        let timing = timingFields(for: main, original: original)
        return LyricLine(
            id: original?.id,
            time: main.range.start,
            duration: timing.duration,
            timingKind: timing.kind,
            text: main.text,
            syllables: syllables,
            romanization: romanization,
            romanizationSyllables: romanizationSyllables,
            translation: translation,
            agent: agent(
                for: main,
                original: original,
                metadata: metadata
            ),
            backgroundVocal: backgroundVocal(
                from: group.background,
                mainStart: main.range.start,
                original: original
            )
        )
    }

    /// Ruby 恢复（fix174）：管线重建词丢弃注音时，
    /// 按下标从原音节恢复，注音时间随音节平移并
    /// 钳制在音节区间内。
    private static func restoredRubySyllables(
        converted: [LyricSyllable],
        original: [LyricSyllable]
    ) -> [LyricSyllable] {
        zip(converted, original).map { converted, source in
            var merged = converted
            let shift = converted.startTime - source.startTime
            merged.ruby = source.ruby.map { ruby in
                LyricRubySyllable(
                    text: ruby.text,
                    startTime: min(
                        max(ruby.startTime + shift, converted.startTime),
                        converted.endTime
                    ),
                    endTime: min(
                        max(ruby.endTime + shift, converted.startTime),
                        converted.endTime
                    )
                )
            }
            return merged
        }
    }

    private static func originalLine(
        for line: MelismaKit.LyricLine,
        in originals: [LyricLine]
    ) -> LyricLine? {
        guard let sourceID = line.sourceID,
              let index = Int(sourceID),
              originals.indices.contains(index) else {
            return nil
        }
        return originals[index]
    }

    /// 逐字音节：仅当行声明逐字且词数 ≥2 时转音节；
    /// 单词整行（行同步歌词的合成词）不冒充逐字。
    private static func cyanicSyllables(
        from line: MelismaKit.LyricLine
    ) -> [LyricSyllable] {
        guard line.isWordTimed, line.words.count >= 2 else {
            return []
        }
        let syllables: [LyricSyllable] = line.words.compactMap {
            (word: LyricWord) -> LyricSyllable? in
            guard word.range.isValid else { return nil }
            return LyricSyllable(
                text: word.text,
                startTime: word.range.start,
                endTime: word.range.end ?? word.range.start,
                // Ruby 注音随词回写（fix174）：此前在桥
                // 处被丢弃，Melisma 渲染永远拿不到注音。
                ruby: word.ruby.map {
                    LyricRubySyllable(
                        text: $0.text,
                        startTime: $0.range.start,
                        endTime: $0.range.end ?? $0.range.start
                    )
                }
            )
        }
        return syllables
    }

    private static func layerText(
        in layers: [LyricTextLayer],
        preferredLanguage: String
    ) -> String? {
        let preferred = layers.first {
            $0.language == preferredLanguage
        }
        let text = (preferred ?? layers.first)?.text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let text, !text.isEmpty else { return nil }
        return text
    }

    /// 时长/时序种类映射：修复未改动原行时间时原样保留
    /// 原行口径；改动后按修复结果重算——可靠闭区间给
    /// precise 时长，估算尾给 lineSynchronized 且时长取
    /// 闭区间差（与现行 LRC 推断时长口径一致）。
    private static func timingFields(
        for line: MelismaKit.LyricLine,
        original: LyricLine?
    ) -> (duration: TimeInterval?, kind: LyricLineTimingKind) {
        // 原行开区间（时长未知）且起点未变：修复合成的
        // 媒体尾时长不回写，保持开区间语义（渲染层按
        // 媒体时长重建末行尾，元数据时长偏差不拖尾）。
        if let original, original.duration == nil,
           abs(original.time - line.range.start) < 0.001 {
            return (nil, original.timingKind)
        }
        if let original,
           abs(original.time - line.range.start) < 0.001 {
            let originalEnd = original.duration.map {
                original.time + $0
            }
            switch (originalEnd, line.range.end) {
            case (nil, nil):
                return (original.duration, original.timingKind)
            case let (lhs?, rhs?) where abs(lhs - rhs) < 0.001:
                return (original.duration, original.timingKind)
            default:
                break
            }
        }
        guard let duration = line.range.duration, duration > 0 else {
            return (nil, .lineSynchronized)
        }
        return (
            duration,
            line.isEndEstimated ? .lineSynchronized : .precise
        )
    }

    private static func agent(
        for line: MelismaKit.LyricLine,
        original: LyricLine?,
        metadata: [String: [String]]
    ) -> LyricAgent? {
        if let original, original.agent != nil {
            return original.agent
        }
        guard line.isDuet || !line.agent.isEmpty else {
            return original?.agent
        }
        // 无 agent 声明的文档被 Melisma 默认赋 "v1"：
        // 文档元数据无任何 agent 声明时不建 agent，
        // 与 Cyanic 原解析（无 agent 属性为 nil）一致。
        let hasAgentDeclarations = metadata.keys.contains {
            $0.hasPrefix("agent.") && $0.hasSuffix(".type")
        }
        if !line.isDuet, line.agent == "v1",
           !hasAgentDeclarations {
            return original?.agent
        }
        let identifier = line.agent.isEmpty ? "duet" : line.agent
        // TTML 解析把 agent 显示名/类型存入文档元数据
        // （agent.<id>.name / .type），据此还原显示名与
        // group 类型，不退化为 agent id。
        let declaredName = metadata["agent.\(identifier).name"]?
            .first
        let declaredType = metadata["agent.\(identifier).type"]?
            .first
        let displayName: String
        if let declaredName, !declaredName.isEmpty {
            displayName = declaredName
        } else if line.agent.isEmpty {
            displayName = line.isDuet ? "合唱" : "歌手"
        } else if line.agent.hasPrefix("v"),
                  line.agent.dropFirst().allSatisfy(\.isNumber),
                  line.agent.count > 1 {
            // 推断/无声明名的 v1、v2 标识不直接露给
            // 界面（fix174）：显示为「歌手 N」。
            displayName = "歌手 \(line.agent.dropFirst())"
        } else {
            displayName = line.agent
        }
        return LyricAgent(
            identifier: identifier,
            displayName: displayName,
            kind: declaredType == "group" ? .group : .person,
            alignment: line.isDuet ? .flipped : .normal
        )
    }

    private static func backgroundVocal(
        from background: MelismaKit.LyricLine?,
        mainStart: TimeInterval,
        original: LyricLine?
    ) -> LyricBackgroundVocal? {
        guard let background else { return original?.backgroundVocal }
        let text = background.text.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !text.isEmpty, background.range.isValid else {
            return original?.backgroundVocal
        }
        // 解析路径无原行 position：按背景行 authored
        // 起点与主行先后推断前后置。
        let inferredPosition: LyricBackgroundVocalsPosition =
            background.range.start < mainStart
                ? .beforePrimary
                : .afterPrimary
        let position: LyricBackgroundVocalsPosition =
            original?.backgroundVocal?.position ?? inferredPosition
        // 背景行 Ruby 恢复与主行同口径（fix174）。
        let convertedSyllables = cyanicSyllables(from: background)
        let backgroundSyllables: [LyricSyllable]
        if let originalSyllables = original?.backgroundVocal?.syllables,
           convertedSyllables.count == originalSyllables.count,
           convertedSyllables.allSatisfy({ $0.ruby.isEmpty }),
           originalSyllables.contains(where: { !$0.ruby.isEmpty }) {
            backgroundSyllables = restoredRubySyllables(
                converted: convertedSyllables,
                original: originalSyllables
            )
        } else {
            backgroundSyllables = convertedSyllables
        }
        return LyricBackgroundVocal(
            time: background.range.start,
            duration: background.range.duration,
            text: background.text,
            syllables: backgroundSyllables,
            translation: layerText(
                in: background.translations,
                preferredLanguage: "zh-Hans"
            ),
            position: position
        )
    }
}
