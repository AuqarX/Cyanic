import Foundation
import MelismaKit

extension LyricsDocument {
    init(lines: [LyricLine], duration: TimeInterval) {
        let groups = lines.enumerated().map { index, line in
            let nextStart = index + 1 < lines.count ? lines[index + 1].time : duration
            func makeLine(_ lyric: LyricLine, background: Bool = false) -> MelismaKit.LyricLine {
                // 作者标注的结束（行时长或末音节尾）为可靠尾；其余情况
                // 结束由下一行起点/媒体时长推算，标估算。时长未知且无
                // 下一行时发开区间，让 1.x 在 setMediaDuration 补时长后
                // 重建末行结束（闭区间烘焙的 start+0.01 不会被重建）。
                let authoredEnd = lyric.duration.map { lyric.time + $0 } ?? lyric.syllables.last?.endTime
                let range: LyricRange
                let isEndEstimated: Bool
                if let authoredEnd {
                    range = LyricRange(lyric.time, max(lyric.time + 0.01, authoredEnd))
                    isEndEstimated = lyric.timingKind == .lineSynchronized
                } else if nextStart > lyric.time {
                    range = LyricRange(lyric.time, nextStart)
                    isEndEstimated = true
                } else {
                    range = LyricRange(lyric.time, nil)
                    isEndEstimated = true
                }
                let words = lyric.syllables.enumerated().map { i, word in
                    LyricWord(
                        sourceID: String(i),
                        text: word.text,
                        range: LyricRange(word.startTime, word.endTime),
                        // Ruby 注音逐词喂入（fix174）：此前
                        // 文档构建丢弃注音，Melisma 的
                        // Ruby 渲染无数据可显。
                        ruby: word.ruby.map {
                            RubySyllable(
                                text: $0.text,
                                range: LyricRange($0.startTime, $0.endTime)
                            )
                        }
                    )
                }
                // MelismaKit 1.x 用 sourceID 标识源行；主行写入 Cyanic
                // 行下标，长按/点击事件据此映射回原 LyricLine（1.x
                // 预处理会重排行序，groupIndex 不可直接索引原数组）。
                // 罗马音逐字层（fix174）：有逐字罗马音时
                // 以 timed 层喂入，Melisma 按词对齐渲染
                // 罗马音；此前只喂整行纯文本，逐字对齐
                // 罗马音在 Melisma 路径不生效。
                let romanizationLayers: [LyricTextLayer]
                if !lyric.romanizationSyllables.isEmpty {
                    romanizationLayers = [
                        LyricTextLayer(
                            language: "",
                            words: lyric.romanizationSyllables.enumerated().map { i, syllable in
                                LyricWord(
                                    sourceID: String(i),
                                    text: syllable.text,
                                    range: LyricRange(syllable.startTime, syllable.endTime)
                                )
                            }
                        )
                    ]
                } else {
                    romanizationLayers = lyric.romanization.map {
                        [LyricTextLayer(language: "", text: $0)]
                    } ?? []
                }
                return MelismaKit.LyricLine(sourceID: background ? "\(index)-bg" : "\(index)", range: range,
                                            words: words.isEmpty ? [LyricWord(sourceID: "0", text: lyric.text, range: range)] : words,
                                            translations: lyric.translation.map { [LyricTextLayer(language: "zh-Hans", text: $0)] } ?? [],
                                            romanizations: romanizationLayers,
                                            isWordTimed: !words.isEmpty, isBackground: background,
                                            isDuet: lyric.agent?.alignment == .flipped, agent: lyric.agent?.identifier ?? "",
                                            isEndEstimated: isEndEstimated)
            }
            let backing = line.backgroundVocal.map { vocal in
                // 背景行继承主行 timingKind，避免无时长背景行被误标可靠尾。
                makeLine(LyricLine(time: vocal.time, duration: vocal.duration, timingKind: line.timingKind, text: vocal.text,
                                   syllables: vocal.syllables, translation: vocal.translation, agent: line.agent), background: true)
            }
            return LyricGroup(main: makeLine(line), background: backing)
        }
        self.init(groups: groups, title: "",
                  mediaDuration: duration > 0 ? duration : nil,
                  declaredTimingMode: lines.contains(where: \.isSyllableSynced) ? .word : .line,
                  diagnostics: [])
    }
}
