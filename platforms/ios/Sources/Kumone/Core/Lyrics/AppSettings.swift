// Echo integration glue: AppSettings extracted verbatim from
// MeloX/Core/Settings/Application/AppSettings.swift (lyrics members, keys,
// defaults, init assignments and reset values), plus the player-appearance
// members (background style / render quality / motion / beat & audio
// response / blur / saturation / paused-artwork shrink, #131) under
// `cyanic.`-namespaced storage keys. Other non-lyrics MeloX settings are
// intentionally not carried over. Lyrics storage keys keep their original
// MeloX names. `resetLyrics()` mirrors the lyrics portion of MeloX's
// resetPlayerSettings() and also restores the player-appearance members,
// so the settings page's restore-defaults path covers them.
import Foundation
import Observation

@MainActor
@Observable
final class AppSettings {
    static let shared = AppSettings()

    static let defaultSystemNowPlayingLyricsEnabled = true
    static let defaultSystemFavoriteCommandEnabled = true
    static var defaultSystemNowPlayingLyricsTitleFormat: String {
        L10n.string("ui.lyrics.format.token.lyrics")
    }
    static var defaultSystemNowPlayingLyricsSubtitleFormat: String {
        L10n.format(
            "ui.lyrics.format.default.title_artist",
            L10n.string("ui.lyrics.format.token.title"),
            L10n.string("ui.lyrics.format.token.artist")
        )
    }
    static let defaultLyricsLiveActivityEnabled = false
    static var defaultLyricsLiveActivityTitleFormat: String {
        L10n.string("ui.lyrics.format.token.lyrics")
    }
    static var defaultLyricsLiveActivitySubtitleFormat: String {
        L10n.format(
            "ui.lyrics.format.default.title_artist",
            L10n.string("ui.lyrics.format.token.title"),
            L10n.string("ui.lyrics.format.token.artist")
        )
    }
    static var defaultLyricsLiveActivityCompactFormat: String {
        L10n.string("ui.lyrics.format.token.lyrics")
    }
    static let defaultLyricsLiveActivityShowsArtwork = true
    static let defaultLyricsLiveActivityShowsNextLyric = true
    static let defaultLyricsLiveActivityShowsProgress = true
    static let defaultLyricsLiveActivityScrollsCompactText = true
    static let defaultLyricsLiveActivityCompactTextSize:
        LyricsLiveActivityCompactTextSize = .standard
    static let defaultLyricsLiveActivityScrollSpeed = 52.0
    static let lyricsLiveActivityScrollSpeedRange = 8.0...80.0
    static let defaultLyricsLiveActivityScrollPause = 1.0
    static let lyricsLiveActivityScrollPauseRange = 0.0...3.0
    static let defaultAppleMusicLyricsInterfaceAutoHideDelay = 5.0
    static let appleMusicLyricsInterfaceAutoHideDelayRange = 3.0...15.0
    static let defaultAppleMusicLyricsScrollHideThreshold = 200.0
    static let appleMusicLyricsScrollHideThresholdRange = 40.0...240.0
    static let defaultLyricsFontSize = 34.0
    static let defaultLyricsFontWeight: LyricsFontWeight = .heavy
    static let defaultLyricsCurrentLineScale = 1.02
    static let defaultLyricsLineSpacing = 28.0
    static let defaultLyricsBlurIntensity = 0.8
    static let defaultLyricsUsesUniformDimmingWhileBrowsing = true
    static let defaultLyricsDimAmount = 1.0
    static let defaultLyricsFocusPosition = 0.25
    static let lyricsFocusPositionRange = 0.05...0.8
    static let lyricsCurrentLineScaleRange = 1.0...1.5
    static let defaultLyricsDistanceBlurScale = 1.05
    static let defaultLyricsHiddenInterfaceBlurScale = 0.85
    static let lyricsDistanceBlurScaleRange = 0.0...1.5
    static let defaultLyricsFocusCascadeDelay = 0.021
    static let lyricsFocusCascadeDelayRange = 0.0...0.1
    static let defaultLyricsFocusCascadeDelayIncrease = 0.005
    static let lyricsFocusCascadeDelayIncreaseRange = 0.0...0.1
    static let defaultLyricsFocusCascadeFollowingDelay = 0.030
    static let lyricsFocusCascadeFollowingDelayRange = 0.0...0.2
    static let defaultLyricsFocusCascadeCatchUpRatio = 0.97
    static let lyricsFocusCascadeCatchUpRatioRange = 0.5...1.0
    static let defaultLyricsFocusCascadeChaseSpeedGradient = 0.70
    static let lyricsFocusCascadeChaseSpeedGradientRange = 0.0...1.0
    static let defaultLyricsFocusCascadeDuration = 0.74
    static let lyricsFocusCascadeDurationRange = 0.2...1.2
    static let defaultLyricsFocusSnapThreshold = 0.26
    static let lyricsFocusSnapThresholdRange = 0.05...0.5
    static let defaultLyricsFocusCascadeBounceEnabled = true
    static let defaultLyricsFocusCascadeBounce = 0.26
    static let lyricsFocusCascadeBounceRange = 0.0...0.8
    static let defaultLyricsFocusCascadeBounceGradient = 0.85
    static let lyricsFocusCascadeBounceGradientRange = 0.0...1.0
    static let defaultLyricsFocusScaleBounceEnabled = true
    static let defaultLyricsFocusScaleBounce = 0.32
    static let lyricsFocusScaleBounceRange = 0.0...0.5
    static let defaultLyricsFocusScaleBounceDuration = 0.58
    static let lyricsFocusScaleBounceDurationRange = 0.15...0.8
    static let defaultLyricsFocusColorLeadTime = 0.0
    static let lyricsFocusColorLeadTimeRange = -0.3...0.3
    static let defaultLyricsRomanizationFontScale = 0.65
    static let defaultLyricsRomanizationOpacity = 0.9
    static let defaultLyricsTranslationFontScale = 0.65
    static let defaultLyricsTranslationOpacity = 0.9
    static let defaultLyricsLiftMode: LyricsLiftMode = .character
    static let defaultLyricsSourcePreference: LyricSourcePreference = .automatic
    static let defaultLyricsLongSyllableDetectionMode:
        LyricsLongSyllableDetectionMode = .character
    static let defaultLyricsGlowLongSyllablesOnly = true
    static let defaultLyricsLongSyllableDurationThreshold = 0.95
    static let lyricsLongSyllableDurationThresholdRange = 0.3...1.5
    static let defaultLyricsLongToneExpansionAmount = 0.05
    static let lyricsLongToneExpansionAmountRange = 0.0...0.15
    static let defaultLyricsHighlightGradientWidth = 0.7
    static let lyricsHighlightGradientWidthRange = 0.4...3.0
    static let defaultLyricsHighlightGradientReduction = 0.65
    static let lyricsHighlightGradientReductionRange = 0.0...1.0
    static let defaultPlayerBackgroundStyle: PlayerBackgroundStyle =
        .appleMusicBackdrop
    static let defaultPlayerBackgroundRenderQuality:
        PlayerBackgroundRenderQuality = .automatic
    static let defaultPlayerBackgroundMotionIntensity = 1.0
    static let playerBackgroundMotionIntensityRange = 0.4...1.4
    static let defaultPlayerBackgroundBeatEffectsEnabled = false
    static let defaultPlayerBackgroundAudioResponseEnabled = false
    static let defaultPlayerBackgroundBlur = 90.0
    static let playerBackgroundBlurRange = 0.0...140.0
    static let defaultPlayerBackgroundSaturation = 1.0
    static let playerBackgroundSaturationRange = 0.4...1.2
    static let defaultShrinksPausedArtwork = true
    static let defaultIslandRingEnabled = true
    static let defaultIslandRingCustomEnabled = false
    static let defaultIslandRingWidth = 129.0
    static let islandRingWidthRange = 90.0...220.0
    static let defaultIslandRingHeight = 41.0
    static let islandRingHeightRange = 24.0...72.0
    static let defaultIslandRingLineWidth = 2.5
    static let islandRingLineWidthRange = 1.0...6.0
    static let defaultIslandRingOffsetX = 0.0
    static let islandRingOffsetXRange = -40.0...40.0
    static let defaultIslandRingOffsetY = 0.0
    static let islandRingOffsetYRange = -24.0...32.0
    // #135: MelismaKit is the default Apple Music lyrics renderer.
    // Users who never touched the toggle have no stored value and
    // follow this default; an explicitly stored false is respected.
    static let defaultUsesMelismaRenderer = true
    // MelismaKit 全量接入（2026-12-18）：弹簧播放控件、歌词
    // 解析修复、单画布舞台的默认值与参数范围。
    static let defaultMelismaControlsEnabled = true
    static let defaultMelismaControlHaptics: MelismaControlHaptics =
        .automatic
    static let defaultMelismaControlSpringDuration = 0.45
    static let melismaControlSpringDurationRange = 0.2...0.8
    static let defaultMelismaControlSpringBounce = 0.40
    static let melismaControlSpringBounceRange = 0.0...0.6
    static let defaultMelismaFormatsRepairEnabled = true
    static let defaultMelismaStripCreditLines = true
    static let defaultMelismaStageEnabled = false
    // fix174 MelismaKit 补齐：对唱说话人推断默认开
    // （≥2 个说话人标签才生效）；敏感词过滤默认关
    // （Melisma 渲染器专属，开启后按档位遮罩）。
    static let defaultMelismaSpeakerDuetInferenceEnabled = true
    static let defaultMelismaObscenityFilter: MelismaObscenityFilterSetting =
        .disabled

    private enum Key {
        static let appleMusicLyricsInterfaceAutoHideDelay =
            "appleMusicLyricsInterfaceAutoHideDelay"
        static let appleMusicLyricsScrollHideThreshold =
            "appleMusicLyricsScrollHideThreshold"
        static let legacyLyricsFocusCascadeMinimumBounceDuration =
            "lyricsFocusCascadeMinimumBounceDuration"
        static let legacyLyricsKeepsScreenAwake = "lyricsKeepsScreenAwake"
        static let lyricsAMLLSourceEnabled = "lyricsAMLLSourceEnabled"
        static let lyricsAdvanceTime = "lyricsAdvanceTime"
        static let lyricsAdvanceTimeAppliesToWordByWord =
            "lyricsAdvanceTimeAppliesToWordByWord"
        static let lyricsAutoFollow = "lyricsAutoFollow"
        static let lyricsBlurIntensity = "lyricsBlurIntensity"
        static let lyricsCurrentLineScale = "lyricsCurrentLineScale"
        static let lyricsDimAmount = "lyricsDimAmount"
        static let lyricsDistanceBlurScale = "lyricsDistanceBlurScale"
        static let lyricsDuetLayoutEnabled = "lyricsDuetLayoutEnabled"
        static let lyricsFocusCascadeBounce = "lyricsFocusCascadeBounce"
        static let lyricsFocusCascadeBounceEnabled = "lyricsFocusCascadeBounceEnabled"
        static let lyricsFocusCascadeBounceGradient =
            "lyricsFocusCascadeBounceGradient"
        static let lyricsFocusCascadeCatchUpRatio =
            "lyricsFocusCascadeCatchUpRatio"
        static let lyricsFocusCascadeChaseSpeedGradient =
            "lyricsFocusCascadeChaseSpeedGradient"
        static let lyricsFocusCascadeDelay = "lyricsFocusCascadeDelay"
        static let lyricsFocusCascadeDelayIncrease =
            "lyricsFocusCascadeDelayIncrease"
        static let lyricsFocusCascadeDuration = "lyricsFocusCascadeDuration"
        static let lyricsFocusCascadeFollowingDelay =
            "lyricsFocusCascadeFollowingDelay"
        static let lyricsFocusColorLeadTime = "lyricsFocusColorLeadTime"
        static let lyricsFocusPosition = "lyricsFocusPosition"
        static let lyricsFocusScaleBounce = "lyricsFocusScaleBounce"
        static let lyricsFocusScaleBounceDuration =
            "lyricsFocusScaleBounceDuration"
        static let lyricsFocusScaleBounceEnabled = "lyricsFocusScaleBounceEnabled"
        static let lyricsFocusSnapThreshold = "lyricsFocusSnapThreshold"
        static let lyricsFollowDelay = "lyricsFollowDelay"
        static let lyricsFontSize = "lyricsFontSize"
        static let lyricsFontWeight = "lyricsFontWeight"
        static let lyricsGlowEnabled = "lyricsGlowEnabled"
        static let lyricsGlowIntensity = "lyricsGlowIntensity"
        static let lyricsGlowLongSyllablesOnly =
            "lyricsGlowLongSyllablesOnly"
        static let lyricsHiddenInterfaceBlurScale = "lyricsHiddenInterfaceBlurScale"
        static let lyricsHighlightGradientReduction =
            "lyricsHighlightGradientReduction"
        static let lyricsHighlightGradientWidth =
            "lyricsHighlightGradientWidth"
        static let lyricsLiftMode = "lyricsLiftMode"
        static let lyricsLineSpacing = "lyricsLineSpacing"
        static let lyricsLiveActivityCompactFormat =
            "lyricsLiveActivityCompactFormat"
        static let lyricsLiveActivityCompactTextSize =
            "lyricsLiveActivityCompactTextSize"
        static let lyricsLiveActivityEnabled =
            "lyricsLiveActivityEnabled"
        static let lyricsLiveActivityScrollPause =
            "lyricsLiveActivityScrollPause"
        static let lyricsLiveActivityScrollSpeed =
            "lyricsLiveActivityScrollSpeed"
        static let lyricsLiveActivityScrollsCompactText =
            "lyricsLiveActivityScrollsCompactText"
        static let lyricsLiveActivityShowsArtwork =
            "lyricsLiveActivityShowsArtwork"
        static let lyricsLiveActivityShowsNextLyric =
            "lyricsLiveActivityShowsNextLyric"
        static let lyricsLiveActivityShowsProgress =
            "lyricsLiveActivityShowsProgress"
        static let lyricsLiveActivitySubtitleFormat =
            "lyricsLiveActivitySubtitleFormat"
        static let lyricsLiveActivityTitleFormat =
            "lyricsLiveActivityTitleFormat"
        static let lyricsLongPressToShare = "lyricsLongPressToShare"
        static let lyricsLongSyllableDetectionMode =
            "lyricsLongSyllableDetectionMode"
        static let lyricsLongSyllableDurationThreshold =
            "lyricsLongSyllableDurationThreshold"
        static let lyricsLongToneExpansionAmount =
            "lyricsLongToneExpansionAmount"
        static let lyricsPseudoWordByWord = "lyricsPseudoWordByWord"
        static let lyricsKugouSourceEnabled = "lyricsKugouSourceEnabled"
        static let lyricsLRCLIBSourceEnabled = "lyricsLRCLIBSourceEnabled"
        static let lyricsQQMusicSourceEnabled = "lyricsQQMusicSourceEnabled"
        static let lyricsRefreshRate = "lyricsRefreshRate"
        static let lyricsRefreshRate120RestoredV1 =
            "lyricsRefreshRate120RestoredV1"
        static let lyricsStaticFrameSkipEnabled =
            "lyricsStaticFrameSkipEnabled"
        static let lyricsRomanizationDisplayMode =
            "lyricsRomanizationDisplayMode"
        static let lyricsRomanizationEnabled = "lyricsRomanizationEnabled"
        static let lyricsRomanizationFontScale =
            "lyricsRomanizationFontScale"
        static let lyricsRomanizationOpacity =
            "lyricsRomanizationOpacity"
        static let lyricsSourcePreference = "lyricsSourcePreference"
        static let lyricsStyle = "lyricsStyle"
        static let lyricsTapToSeek = "lyricsTapToSeek"
        static let lyricsTranslationDisplayMode = "lyricsTranslationDisplayMode"
        static let lyricsTranslationEnabled = "lyricsTranslationEnabled"
        static let lyricsTranslationFontScale = "lyricsTranslationFontScale"
        static let lyricsTranslationOpacity = "lyricsTranslationOpacity"
        static let lyricsUsesUniformDimmingWhileBrowsing =
            "lyricsUsesUniformDimmingWhileBrowsing"
        static let lyricsWordByWord = "lyricsWordByWord"
        static let playerBackgroundAudioResponseEnabled =
            "cyanic.playerBackgroundAudioResponseEnabled"
        static let playerBackgroundBeatEffectsEnabled =
            "cyanic.playerBackgroundBeatEffectsEnabled"
        static let playerBackgroundBlur = "cyanic.playerBackgroundBlur"
        static let playerBackgroundMotionIntensity =
            "cyanic.playerBackgroundMotionIntensity"
        static let playerBackgroundRenderQuality =
            "cyanic.playerBackgroundRenderQuality"
        static let globalPowerSavingEnabled =
            "cyanic.globalPowerSavingEnabled"
        static let powerSavingRenderEnabled =
            "cyanic.powerSavingRenderEnabled"
        static let playerBackgroundSaturation =
            "cyanic.playerBackgroundSaturation"
        static let playerBackgroundStyle = "cyanic.playerBackgroundStyle"
        static let playerScreenAwakeMode = "playerScreenAwakeMode"
        static let shrinksPausedArtwork = "cyanic.shrinksPausedArtwork"
        static let islandRingEnabled = "cyanic.islandRingEnabled"
        static let islandRingCustomEnabled = "cyanic.islandRingCustomEnabled"
        static let islandRingWidth = "cyanic.islandRingWidth"
        static let islandRingHeight = "cyanic.islandRingHeight"
        static let islandRingLineWidth = "cyanic.islandRingLineWidth"
        static let islandRingOffsetX = "cyanic.islandRingOffsetX"
        static let islandRingOffsetY = "cyanic.islandRingOffsetY"
        static let systemFavoriteCommandEnabled = "systemFavoriteCommandEnabled"
        static let systemNowPlayingLyricsEnabled =
            "systemNowPlayingLyricsEnabled"
        static let systemNowPlayingLyricsSubtitleFormat =
            "systemNowPlayingLyricsSubtitleFormat"
        static let systemNowPlayingLyricsTitleFormat =
            "systemNowPlayingLyricsTitleFormat"
        static let usesMelismaRenderer = "lyrics.useMelisma"
        static let melismaControlsEnabled = "cyanic.melismaControlsEnabled"
        static let melismaControlHaptics = "cyanic.melismaControlHaptics"
        static let melismaControlSpringDuration =
            "cyanic.melismaControlSpringDuration"
        static let melismaControlSpringBounce =
            "cyanic.melismaControlSpringBounce"
        static let melismaFormatsRepairEnabled =
            "cyanic.melismaFormatsRepairEnabled"
        static let melismaStripCreditLines =
            "cyanic.melismaStripCreditLines"
        static let melismaStageEnabled = "cyanic.melismaStageEnabled"
        static let melismaSpeakerDuetInferenceEnabled =
            "cyanic.melismaSpeakerDuetInferenceEnabled"
        static let melismaObscenityFilter =
            "cyanic.melismaObscenityFilter"
    }

    var systemFavoriteCommandEnabled: Bool {
        didSet { defaults.set(systemFavoriteCommandEnabled, forKey: Key.systemFavoriteCommandEnabled) }
    }

    var systemNowPlayingLyricsEnabled: Bool {
        didSet {
            defaults.set(
                systemNowPlayingLyricsEnabled,
                forKey: Key.systemNowPlayingLyricsEnabled
            )
        }
    }

    var systemNowPlayingLyricsTitleFormat: String {
        didSet {
            defaults.set(
                systemNowPlayingLyricsTitleFormat,
                forKey: Key.systemNowPlayingLyricsTitleFormat
            )
        }
    }

    var systemNowPlayingLyricsSubtitleFormat: String {
        didSet {
            defaults.set(
                systemNowPlayingLyricsSubtitleFormat,
                forKey: Key.systemNowPlayingLyricsSubtitleFormat
            )
        }
    }

    var lyricsLiveActivityEnabled: Bool {
        didSet {
            defaults.set(
                lyricsLiveActivityEnabled,
                forKey: Key.lyricsLiveActivityEnabled
            )
        }
    }

    var lyricsLiveActivityTitleFormat: String {
        didSet {
            defaults.set(
                lyricsLiveActivityTitleFormat,
                forKey: Key.lyricsLiveActivityTitleFormat
            )
        }
    }

    var lyricsLiveActivitySubtitleFormat: String {
        didSet {
            defaults.set(
                lyricsLiveActivitySubtitleFormat,
                forKey: Key.lyricsLiveActivitySubtitleFormat
            )
        }
    }

    var lyricsLiveActivityCompactFormat: String {
        didSet {
            defaults.set(
                lyricsLiveActivityCompactFormat,
                forKey: Key.lyricsLiveActivityCompactFormat
            )
        }
    }

    var lyricsLiveActivityShowsArtwork: Bool {
        didSet {
            defaults.set(
                lyricsLiveActivityShowsArtwork,
                forKey: Key.lyricsLiveActivityShowsArtwork
            )
        }
    }

    var lyricsLiveActivityShowsNextLyric: Bool {
        didSet {
            defaults.set(
                lyricsLiveActivityShowsNextLyric,
                forKey: Key.lyricsLiveActivityShowsNextLyric
            )
        }
    }

    var lyricsLiveActivityShowsProgress: Bool {
        didSet {
            defaults.set(
                lyricsLiveActivityShowsProgress,
                forKey: Key.lyricsLiveActivityShowsProgress
            )
        }
    }

    var lyricsLiveActivityScrollsCompactText: Bool {
        didSet {
            defaults.set(
                lyricsLiveActivityScrollsCompactText,
                forKey: Key.lyricsLiveActivityScrollsCompactText
            )
        }
    }

    var lyricsLiveActivityCompactTextSize:
        LyricsLiveActivityCompactTextSize {
        didSet {
            defaults.set(
                lyricsLiveActivityCompactTextSize.rawValue,
                forKey: Key.lyricsLiveActivityCompactTextSize
            )
        }
    }

    var lyricsLiveActivityScrollSpeed: Double {
        didSet {
            defaults.set(
                lyricsLiveActivityScrollSpeed,
                forKey: Key.lyricsLiveActivityScrollSpeed
            )
        }
    }

    var lyricsLiveActivityScrollPause: Double {
        didSet {
            defaults.set(
                lyricsLiveActivityScrollPause,
                forKey: Key.lyricsLiveActivityScrollPause
            )
        }
    }


    var usesMelismaRenderer: Bool {
        didSet { defaults.set(usesMelismaRenderer, forKey: Key.usesMelismaRenderer) }
    }

    /// MelismaKit 物理弹簧播放控件（形变播放/暂停、三箭头
    /// 接力上一曲/下一曲）。关闭时回退经典 SF 字形按钮。
    var melismaControlsEnabled: Bool {
        didSet {
            defaults.set(
                melismaControlsEnabled,
                forKey: Key.melismaControlsEnabled
            )
        }
    }

    var melismaControlHaptics: MelismaControlHaptics {
        didSet {
            defaults.set(
                melismaControlHaptics.rawValue,
                forKey: Key.melismaControlHaptics
            )
        }
    }

    /// 弹簧控件的感知时长（秒），经 ControlMotionConfiguration
    /// .tuned 按比例缩放各弹簧。
    var melismaControlSpringDuration: Double {
        didSet {
            defaults.set(
                melismaControlSpringDuration,
                forKey: Key.melismaControlSpringDuration
            )
        }
    }

    var melismaControlSpringBounce: Double {
        didSet {
            defaults.set(
                melismaControlSpringBounce,
                forKey: Key.melismaControlSpringBounce
            )
        }
    }

    /// 取词输出经 MelismaFormats 管线做时间/结构修复与双语
    /// 辅轨合并；关闭或修复失败时用现行管线原样输出。
    var melismaFormatsRepairEnabled: Bool {
        didSet {
            defaults.set(
                melismaFormatsRepairEnabled,
                forKey: Key.melismaFormatsRepairEnabled
            )
        }
    }

    /// 修复管线是否清洗制作信息行（作词/作曲/编曲等）。
    var melismaStripCreditLines: Bool {
        didSet {
            defaults.set(
                melismaStripCreditLines,
                forKey: Key.melismaStripCreditLines
            )
        }
    }

    /// MelismaStage 单画布舞台：流体背景与歌词同画布渲染。
    /// 仅在 MelismaKit 渲染器开启时生效，默认关。
    var melismaStageEnabled: Bool {
        didSet {
            defaults.set(
                melismaStageEnabled,
                forKey: Key.melismaStageEnabled
            )
        }
    }

    /// 对唱说话人推断（fix174）：无 TTML agent 声明的
    /// 歌词按说话人前缀推断对唱声部，修复管线读取。
    var melismaSpeakerDuetInferenceEnabled: Bool {
        didSet {
            defaults.set(
                melismaSpeakerDuetInferenceEnabled,
                forKey: Key.melismaSpeakerDuetInferenceEnabled
            )
        }
    }

    /// 敏感词过滤档位（fix174）：Melisma 渲染器按
    /// 档位遮罩歌词中的敏感词。
    var melismaObscenityFilter: MelismaObscenityFilterSetting {
        didSet {
            defaults.set(
                melismaObscenityFilter.rawValue,
                forKey: Key.melismaObscenityFilter
            )
        }
    }

    var lyricsStyle: LyricsStyle {
        didSet { defaults.set(lyricsStyle.rawValue, forKey: Key.lyricsStyle) }
    }

    var appleMusicLyricsInterfaceAutoHideDelay: Double {
        didSet {
            defaults.set(
                appleMusicLyricsInterfaceAutoHideDelay,
                forKey: Key.appleMusicLyricsInterfaceAutoHideDelay
            )
        }
    }

    var appleMusicLyricsScrollHideThreshold: Double {
        didSet {
            defaults.set(
                appleMusicLyricsScrollHideThreshold,
                forKey: Key.appleMusicLyricsScrollHideThreshold
            )
        }
    }

    var lyricsFontSize: Double {
        didSet { defaults.set(lyricsFontSize, forKey: Key.lyricsFontSize) }
    }

    var lyricsFontWeight: LyricsFontWeight {
        didSet {
            defaults.set(
                lyricsFontWeight.rawValue,
                forKey: Key.lyricsFontWeight
            )
        }
    }

    var lyricsCurrentLineScale: Double {
        didSet { defaults.set(lyricsCurrentLineScale, forKey: Key.lyricsCurrentLineScale) }
    }

    var lyricsLineSpacing: Double {
        didSet { defaults.set(lyricsLineSpacing, forKey: Key.lyricsLineSpacing) }
    }

    var lyricsBlurIntensity: Double {
        didSet { defaults.set(lyricsBlurIntensity, forKey: Key.lyricsBlurIntensity) }
    }

    var lyricsUsesUniformDimmingWhileBrowsing: Bool {
        didSet {
            defaults.set(
                lyricsUsesUniformDimmingWhileBrowsing,
                forKey: Key.lyricsUsesUniformDimmingWhileBrowsing
            )
        }
    }

    var lyricsDistanceBlurScale: Double {
        didSet {
            defaults.set(
                lyricsDistanceBlurScale,
                forKey: Key.lyricsDistanceBlurScale
            )
        }
    }

    var lyricsHiddenInterfaceBlurScale: Double {
        didSet {
            defaults.set(
                lyricsHiddenInterfaceBlurScale,
                forKey: Key.lyricsHiddenInterfaceBlurScale
            )
        }
    }

    var lyricsDimAmount: Double {
        didSet { defaults.set(lyricsDimAmount, forKey: Key.lyricsDimAmount) }
    }

    var lyricsTapToSeek: Bool {
        didSet { defaults.set(lyricsTapToSeek, forKey: Key.lyricsTapToSeek) }
    }

    var lyricsLongPressToShare: Bool {
        didSet {
            defaults.set(
                lyricsLongPressToShare,
                forKey: Key.lyricsLongPressToShare
            )
        }
    }

    var lyricsWordByWord: Bool {
        didSet { defaults.set(lyricsWordByWord, forKey: Key.lyricsWordByWord) }
    }

    var lyricsPseudoWordByWord: Bool {
        didSet { defaults.set(lyricsPseudoWordByWord, forKey: Key.lyricsPseudoWordByWord) }
    }

    var lyricsDuetLayoutEnabled: Bool {
        didSet {
            defaults.set(
                lyricsDuetLayoutEnabled,
                forKey: Key.lyricsDuetLayoutEnabled
            )
        }
    }

    var lyricsAMLLSourceEnabled: Bool {
        didSet {
            defaults.set(
                lyricsAMLLSourceEnabled,
                forKey: Key.lyricsAMLLSourceEnabled
            )
        }
    }

    var lyricsQQMusicSourceEnabled: Bool {
        didSet {
            defaults.set(
                lyricsQQMusicSourceEnabled,
                forKey: Key.lyricsQQMusicSourceEnabled
            )
        }
    }

    /// Cyanic lyric pipeline source toggles (fix175):
    /// whether the Kugou / LRCLIB legs join the automatic
    /// five-source race. Explicit single-source preferences
    /// ignore these switches.
    var lyricsKugouSourceEnabled: Bool {
        didSet {
            defaults.set(
                lyricsKugouSourceEnabled,
                forKey: Key.lyricsKugouSourceEnabled
            )
        }
    }

    var lyricsLRCLIBSourceEnabled: Bool {
        didSet {
            defaults.set(
                lyricsLRCLIBSourceEnabled,
                forKey: Key.lyricsLRCLIBSourceEnabled
            )
        }
    }

    var lyricsSourcePreference: LyricSourcePreference {
        didSet {
            defaults.set(
                lyricsSourcePreference.rawValue,
                forKey: Key.lyricsSourcePreference
            )
        }
    }

    var lyricsLiftMode: LyricsLiftMode {
        didSet {
            defaults.set(
                lyricsLiftMode.rawValue,
                forKey: Key.lyricsLiftMode
            )
        }
    }

    var lyricsHighlightGradientWidth: Double {
        didSet {
            defaults.set(
                lyricsHighlightGradientWidth,
                forKey: Key.lyricsHighlightGradientWidth
            )
        }
    }

    var lyricsHighlightGradientReduction: Double {
        didSet {
            defaults.set(
                lyricsHighlightGradientReduction,
                forKey: Key.lyricsHighlightGradientReduction
            )
        }
    }

    var lyricsGlowEnabled: Bool {
        didSet { defaults.set(lyricsGlowEnabled, forKey: Key.lyricsGlowEnabled) }
    }

    var lyricsLongSyllableDetectionMode:
        LyricsLongSyllableDetectionMode {
        didSet {
            defaults.set(
                lyricsLongSyllableDetectionMode.rawValue,
                forKey: Key.lyricsLongSyllableDetectionMode
            )
        }
    }

    var lyricsGlowLongSyllablesOnly: Bool {
        didSet {
            defaults.set(
                lyricsGlowLongSyllablesOnly,
                forKey: Key.lyricsGlowLongSyllablesOnly
            )
        }
    }

    var lyricsLongSyllableDurationThreshold: Double {
        didSet {
            defaults.set(
                lyricsLongSyllableDurationThreshold,
                forKey: Key.lyricsLongSyllableDurationThreshold
            )
        }
    }

    var lyricsLongToneExpansionAmount: Double {
        didSet {
            defaults.set(
                lyricsLongToneExpansionAmount,
                forKey: Key.lyricsLongToneExpansionAmount
            )
        }
    }

    var lyricsGlowIntensity: Double {
        didSet { defaults.set(lyricsGlowIntensity, forKey: Key.lyricsGlowIntensity) }
    }

    var lyricsRomanizationEnabled: Bool {
        didSet {
            defaults.set(
                lyricsRomanizationEnabled,
                forKey: Key.lyricsRomanizationEnabled
            )
        }
    }

    var lyricsRomanizationFontScale: Double {
        didSet {
            defaults.set(
                lyricsRomanizationFontScale,
                forKey: Key.lyricsRomanizationFontScale
            )
        }
    }

    var lyricsRomanizationOpacity: Double {
        didSet {
            defaults.set(
                lyricsRomanizationOpacity,
                forKey: Key.lyricsRomanizationOpacity
            )
        }
    }

    var lyricsRomanizationDisplayMode: LyricsTranslationDisplayMode {
        didSet {
            defaults.set(
                lyricsRomanizationDisplayMode.rawValue,
                forKey: Key.lyricsRomanizationDisplayMode
            )
        }
    }

    var lyricsTranslationEnabled: Bool {
        didSet { defaults.set(lyricsTranslationEnabled, forKey: Key.lyricsTranslationEnabled) }
    }

    var lyricsTranslationDisplayMode: LyricsTranslationDisplayMode {
        didSet {
            defaults.set(
                lyricsTranslationDisplayMode.rawValue,
                forKey: Key.lyricsTranslationDisplayMode
            )
        }
    }

    var lyricsTranslationFontScale: Double {
        didSet { defaults.set(lyricsTranslationFontScale, forKey: Key.lyricsTranslationFontScale) }
    }

    var lyricsTranslationOpacity: Double {
        didSet { defaults.set(lyricsTranslationOpacity, forKey: Key.lyricsTranslationOpacity) }
    }

    var lyricsAutoFollow: Bool {
        didSet { defaults.set(lyricsAutoFollow, forKey: Key.lyricsAutoFollow) }
    }

    var lyricsFollowDelay: Double {
        didSet { defaults.set(lyricsFollowDelay, forKey: Key.lyricsFollowDelay) }
    }

    var lyricsFocusPosition: Double {
        didSet { defaults.set(lyricsFocusPosition, forKey: Key.lyricsFocusPosition) }
    }

    var lyricsFocusCascadeDelay: Double {
        didSet {
            defaults.set(
                lyricsFocusCascadeDelay,
                forKey: Key.lyricsFocusCascadeDelay
            )
        }
    }

    var lyricsFocusCascadeDelayIncrease: Double {
        didSet {
            defaults.set(
                lyricsFocusCascadeDelayIncrease,
                forKey: Key.lyricsFocusCascadeDelayIncrease
            )
        }
    }

    var lyricsFocusCascadeFollowingDelay: Double {
        didSet {
            defaults.set(
                lyricsFocusCascadeFollowingDelay,
                forKey: Key.lyricsFocusCascadeFollowingDelay
            )
        }
    }

    var lyricsFocusCascadeCatchUpRatio: Double {
        didSet {
            defaults.set(
                lyricsFocusCascadeCatchUpRatio,
                forKey: Key.lyricsFocusCascadeCatchUpRatio
            )
        }
    }

    var lyricsFocusCascadeChaseSpeedGradient: Double {
        didSet {
            defaults.set(
                lyricsFocusCascadeChaseSpeedGradient,
                forKey: Key.lyricsFocusCascadeChaseSpeedGradient
            )
        }
    }

    var lyricsFocusCascadeBounceEnabled: Bool {
        didSet {
            defaults.set(
                lyricsFocusCascadeBounceEnabled,
                forKey: Key.lyricsFocusCascadeBounceEnabled
            )
        }
    }

    var lyricsFocusCascadeBounce: Double {
        didSet {
            defaults.set(
                lyricsFocusCascadeBounce,
                forKey: Key.lyricsFocusCascadeBounce
            )
        }
    }

    var lyricsFocusCascadeBounceGradient: Double {
        didSet {
            defaults.set(
                lyricsFocusCascadeBounceGradient,
                forKey: Key.lyricsFocusCascadeBounceGradient
            )
        }
    }

    var lyricsFocusScaleBounceEnabled: Bool {
        didSet {
            defaults.set(
                lyricsFocusScaleBounceEnabled,
                forKey: Key.lyricsFocusScaleBounceEnabled
            )
        }
    }

    var lyricsFocusScaleBounce: Double {
        didSet {
            defaults.set(
                lyricsFocusScaleBounce,
                forKey: Key.lyricsFocusScaleBounce
            )
        }
    }

    var lyricsFocusScaleBounceDuration: Double {
        didSet {
            defaults.set(
                lyricsFocusScaleBounceDuration,
                forKey: Key.lyricsFocusScaleBounceDuration
            )
        }
    }

    var lyricsFocusCascadeDuration: Double {
        didSet {
            defaults.set(
                lyricsFocusCascadeDuration,
                forKey: Key.lyricsFocusCascadeDuration
            )
        }
    }

    var lyricsFocusSnapThreshold: Double {
        didSet {
            defaults.set(
                lyricsFocusSnapThreshold,
                forKey: Key.lyricsFocusSnapThreshold
            )
        }
    }

    var lyricsFocusColorLeadTime: Double {
        didSet {
            defaults.set(
                lyricsFocusColorLeadTime,
                forKey: Key.lyricsFocusColorLeadTime
            )
        }
    }

    var lyricsAdvanceTime: Double {
        didSet { defaults.set(lyricsAdvanceTime, forKey: Key.lyricsAdvanceTime) }
    }

    var lyricsAdvanceTimeAppliesToWordByWord: Bool {
        didSet {
            defaults.set(
                lyricsAdvanceTimeAppliesToWordByWord,
                forKey: Key.lyricsAdvanceTimeAppliesToWordByWord
            )
        }
    }

    // Current output route only. Keep the listener’s manual offset independent of hardware.
    var airPlayLyricsLatency: TimeInterval = 0

    var wordByWordLyricsAdvanceTime: TimeInterval {
        (lyricsAdvanceTimeAppliesToWordByWord ? lyricsAdvanceTime : 0) - airPlayLyricsLatency
    }

    func effectiveLyricsAdvanceTime(
        hasSyllableSyncedLyrics: Bool
    ) -> TimeInterval {
        let usesWordByWordPresentation = hasSyllableSyncedLyrics
            ? lyricsWordByWord
            : lyricsPseudoWordByWord
        return usesWordByWordPresentation
            ? wordByWordLyricsAdvanceTime
            : lyricsAdvanceTime - airPlayLyricsLatency
    }

    func effectiveLyricsAdvanceTime(
        for lyrics: [LyricLine]
    ) -> TimeInterval {
        effectiveLyricsAdvanceTime(
            hasSyllableSyncedLyrics:
                lyrics.contains(where: \.isSyllableSynced)
        )
    }

    var lyricsRefreshRate: LyricsRefreshRate {
        didSet { defaults.set(lyricsRefreshRate.rawValue, forKey: Key.lyricsRefreshRate) }
    }

    /// 静止帧跳过（fix225）：逐字歌词字间静止段
    /// 把渲染降到事件驱动，事件时刻恢复连续帧。
    /// 默认开；关时恢复连续帧率行为（默认
    /// 120fps / Melisma fpsCap 0 原生节拍、长
    /// 间奏仍 15）。
    var lyricsStaticFrameSkipEnabled: Bool {
        didSet {
            defaults.set(
                lyricsStaticFrameSkipEnabled,
                forKey: Key.lyricsStaticFrameSkipEnabled
            )
        }
    }

    var playerScreenAwakeMode: PlayerScreenAwakeMode {
        didSet {
            defaults.set(
                playerScreenAwakeMode.rawValue,
                forKey: Key.playerScreenAwakeMode
            )
        }
    }

    var playerBackgroundStyle: PlayerBackgroundStyle {
        didSet {
            defaults.set(
                playerBackgroundStyle.rawValue,
                forKey: Key.playerBackgroundStyle
            )
        }
    }

    var playerBackgroundRenderQuality: PlayerBackgroundRenderQuality {
        didSet {
            defaults.set(
                playerBackgroundRenderQuality.rawValue,
                forKey: Key.playerBackgroundRenderQuality
            )
        }
    }

    /// 应用内省电开关（fix227-B）：开时与系统低
    /// 电量、热状态 serious 同列受限判定
    /// （`PowerConstraintPolicy` 单一来源）——渲
    /// 染面降档（背景 12fps、歌词 30fps、像素
    /// 全局省电（「我的」页「省电与温控」开关）：控制
    /// Cyanic 全局受限分档（分析/预取延迟、进度条/高刷
    /// 降档、LA/JS/网络节流及播放页渲染）。默认关。
    var globalPowerSavingEnabled: Bool {
        didSet {
            defaults.set(
                globalPowerSavingEnabled,
                forKey: Key.globalPowerSavingEnabled
            )
        }
    }

    /// 播放页省电渲染（设置页「省电渲染」开关）：仅控
    /// 制播放页背景帧率与像素预算封顶，不影响全局其它
    /// 模块。默认关。
    var powerSavingRenderEnabled: Bool {
        didSet {
            defaults.set(
                powerSavingRenderEnabled,
                forKey: Key.powerSavingRenderEnabled
            )
        }
    }

    var playerBackgroundMotionIntensity: Double {
        didSet {
            defaults.set(
                playerBackgroundMotionIntensity,
                forKey: Key.playerBackgroundMotionIntensity
            )
        }
    }

    var playerBackgroundBeatEffectsEnabled: Bool {
        didSet {
            defaults.set(
                playerBackgroundBeatEffectsEnabled,
                forKey: Key.playerBackgroundBeatEffectsEnabled
            )
        }
    }

    var playerBackgroundAudioResponseEnabled: Bool {
        didSet {
            defaults.set(
                playerBackgroundAudioResponseEnabled,
                forKey: Key.playerBackgroundAudioResponseEnabled
            )
        }
    }

    var playerBackgroundBlur: Double {
        didSet {
            defaults.set(
                playerBackgroundBlur,
                forKey: Key.playerBackgroundBlur
            )
        }
    }

    var playerBackgroundSaturation: Double {
        didSet {
            defaults.set(
                playerBackgroundSaturation,
                forKey: Key.playerBackgroundSaturation
            )
        }
    }

    var shrinksPausedArtwork: Bool {
        didSet {
            defaults.set(
                shrinksPausedArtwork,
                forKey: Key.shrinksPausedArtwork
            )
        }
    }

    var islandRingEnabled: Bool {
        didSet { defaults.set(islandRingEnabled, forKey: Key.islandRingEnabled) }
    }

    var islandRingCustomEnabled: Bool {
        didSet { defaults.set(islandRingCustomEnabled, forKey: Key.islandRingCustomEnabled) }
    }

    var islandRingWidth: Double {
        didSet { defaults.set(islandRingWidth, forKey: Key.islandRingWidth) }
    }

    var islandRingHeight: Double {
        didSet { defaults.set(islandRingHeight, forKey: Key.islandRingHeight) }
    }

    var islandRingLineWidth: Double {
        didSet { defaults.set(islandRingLineWidth, forKey: Key.islandRingLineWidth) }
    }

    var islandRingOffsetX: Double {
        didSet { defaults.set(islandRingOffsetX, forKey: Key.islandRingOffsetX) }
    }

    var islandRingOffsetY: Double {
        didSet { defaults.set(islandRingOffsetY, forKey: Key.islandRingOffsetY) }
    }


    let appleMusicLyrics: AppleMusicLyricsPreferences
    let lyricsInterlude: LyricsInterludePreferences
    let floatingLyrics: FloatingLyricsPreferences
    let lyricsNotifications: LyricsNotificationPreferences

    @ObservationIgnored
    private let defaults: UserDefaults


    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        appleMusicLyrics = AppleMusicLyricsPreferences(defaults: defaults)
        lyricsInterlude = LyricsInterludePreferences(defaults: defaults)
        floatingLyrics = FloatingLyricsPreferences(defaults: defaults)
        lyricsNotifications = LyricsNotificationPreferences(
            defaults: defaults
        )
        systemFavoriteCommandEnabled = defaults.object(forKey: Key.systemFavoriteCommandEnabled) as? Bool
            ?? Self.defaultSystemFavoriteCommandEnabled
        systemNowPlayingLyricsEnabled = defaults.object(
            forKey: Key.systemNowPlayingLyricsEnabled
        ) as? Bool
            ?? defaults.object(
                forKey: "dynamicIslandLyricsEnabled"
            ) as? Bool
            ?? Self.defaultSystemNowPlayingLyricsEnabled
        systemNowPlayingLyricsTitleFormat = defaults.string(
            forKey: Key.systemNowPlayingLyricsTitleFormat
        )
            ?? defaults.string(forKey: "dynamicIslandLyricsTitleFormat")
            ?? Self.defaultSystemNowPlayingLyricsTitleFormat
        systemNowPlayingLyricsSubtitleFormat = defaults.string(
            forKey: Key.systemNowPlayingLyricsSubtitleFormat
        )
            ?? defaults.string(forKey: "dynamicIslandLyricsSubtitleFormat")
            ?? Self.defaultSystemNowPlayingLyricsSubtitleFormat
        lyricsLiveActivityEnabled = defaults.object(
            forKey: Key.lyricsLiveActivityEnabled
        ) as? Bool ?? Self.defaultLyricsLiveActivityEnabled
        lyricsLiveActivityTitleFormat = defaults.string(
            forKey: Key.lyricsLiveActivityTitleFormat
        ) ?? Self.defaultLyricsLiveActivityTitleFormat
        lyricsLiveActivitySubtitleFormat = defaults.string(
            forKey: Key.lyricsLiveActivitySubtitleFormat
        ) ?? Self.defaultLyricsLiveActivitySubtitleFormat
        lyricsLiveActivityCompactFormat = defaults.string(
            forKey: Key.lyricsLiveActivityCompactFormat
        ) ?? Self.defaultLyricsLiveActivityCompactFormat
        lyricsLiveActivityShowsArtwork = defaults.object(
            forKey: Key.lyricsLiveActivityShowsArtwork
        ) as? Bool ?? Self.defaultLyricsLiveActivityShowsArtwork
        lyricsLiveActivityShowsNextLyric = defaults.object(
            forKey: Key.lyricsLiveActivityShowsNextLyric
        ) as? Bool ?? Self.defaultLyricsLiveActivityShowsNextLyric
        lyricsLiveActivityShowsProgress = defaults.object(
            forKey: Key.lyricsLiveActivityShowsProgress
        ) as? Bool ?? Self.defaultLyricsLiveActivityShowsProgress
        lyricsLiveActivityScrollsCompactText = defaults.object(
            forKey: Key.lyricsLiveActivityScrollsCompactText
        ) as? Bool ?? Self.defaultLyricsLiveActivityScrollsCompactText
        lyricsLiveActivityCompactTextSize =
            LyricsLiveActivityCompactTextSize(
                rawValue: defaults.string(
                    forKey: Key.lyricsLiveActivityCompactTextSize
                ) ?? ""
            ) ?? Self.defaultLyricsLiveActivityCompactTextSize
        lyricsLiveActivityScrollSpeed = defaults.object(
            forKey: Key.lyricsLiveActivityScrollSpeed
        ) as? Double ?? Self.defaultLyricsLiveActivityScrollSpeed
        lyricsLiveActivityScrollPause = defaults.object(
            forKey: Key.lyricsLiveActivityScrollPause
        ) as? Double ?? Self.defaultLyricsLiveActivityScrollPause
        // #135 migration: object(forKey:) distinguishes "never set"
        // (nil, follows the new default) from an explicit toggle-off
        // (stored false, respected). No register(defaults:) feeds
        // this key, so nil reliably means the user never chose.
        // The init assignment does not fire didSet, so an unset key
        // stays unset and this stays idempotent across launches.
        usesMelismaRenderer = defaults.object(
            forKey: Key.usesMelismaRenderer
        ) as? Bool ?? Self.defaultUsesMelismaRenderer
        melismaControlsEnabled = defaults.object(
            forKey: Key.melismaControlsEnabled
        ) as? Bool ?? Self.defaultMelismaControlsEnabled
        melismaControlHaptics = MelismaControlHaptics(
            rawValue: defaults.string(forKey: Key.melismaControlHaptics) ?? ""
        ) ?? Self.defaultMelismaControlHaptics
        melismaControlSpringDuration = min(
            max(
                defaults.object(
                    forKey: Key.melismaControlSpringDuration
                ) as? Double ?? Self.defaultMelismaControlSpringDuration,
                Self.melismaControlSpringDurationRange.lowerBound
            ),
            Self.melismaControlSpringDurationRange.upperBound
        )
        melismaControlSpringBounce = min(
            max(
                defaults.object(
                    forKey: Key.melismaControlSpringBounce
                ) as? Double ?? Self.defaultMelismaControlSpringBounce,
                Self.melismaControlSpringBounceRange.lowerBound
            ),
            Self.melismaControlSpringBounceRange.upperBound
        )
        melismaFormatsRepairEnabled = defaults.object(
            forKey: Key.melismaFormatsRepairEnabled
        ) as? Bool ?? Self.defaultMelismaFormatsRepairEnabled
        melismaStripCreditLines = defaults.object(
            forKey: Key.melismaStripCreditLines
        ) as? Bool ?? Self.defaultMelismaStripCreditLines
        melismaStageEnabled = defaults.object(
            forKey: Key.melismaStageEnabled
        ) as? Bool ?? Self.defaultMelismaStageEnabled
        melismaSpeakerDuetInferenceEnabled = defaults.object(
            forKey: Key.melismaSpeakerDuetInferenceEnabled
        ) as? Bool ?? Self.defaultMelismaSpeakerDuetInferenceEnabled
        melismaObscenityFilter = MelismaObscenityFilterSetting(
            rawValue: defaults.string(forKey: Key.melismaObscenityFilter) ?? ""
        ) ?? Self.defaultMelismaObscenityFilter
        // Retired style raw values fall back to .appleMusic via the
        // nil-coalescing below.
        let storedLyricsStyle = defaults.string(forKey: Key.lyricsStyle) ?? ""
        lyricsStyle = LyricsStyle(rawValue: storedLyricsStyle) ?? .appleMusic
        let storedAppleMusicInterfaceAutoHideDelay = defaults.object(
            forKey: Key.appleMusicLyricsInterfaceAutoHideDelay
        ) as? Double ?? Self.defaultAppleMusicLyricsInterfaceAutoHideDelay
        appleMusicLyricsInterfaceAutoHideDelay = min(
            max(
                storedAppleMusicInterfaceAutoHideDelay,
                Self.appleMusicLyricsInterfaceAutoHideDelayRange.lowerBound
            ),
            Self.appleMusicLyricsInterfaceAutoHideDelayRange.upperBound
        )
        let storedAppleMusicScrollHideThreshold = defaults.object(
            forKey: Key.appleMusicLyricsScrollHideThreshold
        ) as? Double ?? Self.defaultAppleMusicLyricsScrollHideThreshold
        appleMusicLyricsScrollHideThreshold = min(
            max(
                storedAppleMusicScrollHideThreshold,
                Self.appleMusicLyricsScrollHideThresholdRange.lowerBound
            ),
            Self.appleMusicLyricsScrollHideThresholdRange.upperBound
        )
        lyricsFontSize = defaults.object(
            forKey: Key.lyricsFontSize
        ) as? Double ?? Self.defaultLyricsFontSize
        lyricsFontWeight = LyricsFontWeight(
            rawValue: defaults.string(forKey: Key.lyricsFontWeight) ?? ""
        ) ?? Self.defaultLyricsFontWeight
        let storedLyricsCurrentLineScale = defaults.object(
            forKey: Key.lyricsCurrentLineScale
        ) as? Double ?? Self.defaultLyricsCurrentLineScale
        lyricsCurrentLineScale = min(
            max(
                storedLyricsCurrentLineScale,
                Self.lyricsCurrentLineScaleRange.lowerBound
            ),
            Self.lyricsCurrentLineScaleRange.upperBound
        )
        lyricsLineSpacing = defaults.object(
            forKey: Key.lyricsLineSpacing
        ) as? Double ?? Self.defaultLyricsLineSpacing
        lyricsBlurIntensity = defaults.object(forKey: Key.lyricsBlurIntensity) as? Double
            ?? Self.defaultLyricsBlurIntensity
        lyricsUsesUniformDimmingWhileBrowsing = defaults.object(
            forKey: Key.lyricsUsesUniformDimmingWhileBrowsing
        ) as? Bool ?? Self.defaultLyricsUsesUniformDimmingWhileBrowsing
        let storedLyricsDistanceBlurScale = defaults.object(
            forKey: Key.lyricsDistanceBlurScale
        ) as? Double ?? Self.defaultLyricsDistanceBlurScale
        lyricsDistanceBlurScale = min(
            max(
                storedLyricsDistanceBlurScale,
                Self.lyricsDistanceBlurScaleRange.lowerBound
            ),
            Self.lyricsDistanceBlurScaleRange.upperBound
        )
        let storedLyricsHiddenInterfaceBlurScale = defaults.object(
            forKey: Key.lyricsHiddenInterfaceBlurScale
        ) as? Double ?? Self.defaultLyricsHiddenInterfaceBlurScale
        lyricsHiddenInterfaceBlurScale = min(
            max(
                storedLyricsHiddenInterfaceBlurScale,
                Self.lyricsDistanceBlurScaleRange.lowerBound
            ),
            Self.lyricsDistanceBlurScaleRange.upperBound
        )
        lyricsDimAmount = defaults.object(forKey: Key.lyricsDimAmount) as? Double
            ?? Self.defaultLyricsDimAmount
        lyricsTapToSeek = defaults.object(forKey: Key.lyricsTapToSeek) as? Bool ?? true
        lyricsLongPressToShare = defaults.object(
            forKey: Key.lyricsLongPressToShare
        ) as? Bool ?? true
        lyricsWordByWord = defaults.object(forKey: Key.lyricsWordByWord) as? Bool ?? true
        lyricsPseudoWordByWord = defaults.object(forKey: Key.lyricsPseudoWordByWord) as? Bool ?? false
        lyricsDuetLayoutEnabled = defaults.object(
            forKey: Key.lyricsDuetLayoutEnabled
        ) as? Bool ?? true
        lyricsAMLLSourceEnabled = defaults.object(
            forKey: Key.lyricsAMLLSourceEnabled
        ) as? Bool ?? true
        lyricsQQMusicSourceEnabled = defaults.object(
            forKey: Key.lyricsQQMusicSourceEnabled
        ) as? Bool ?? true
        lyricsKugouSourceEnabled = defaults.object(
            forKey: Key.lyricsKugouSourceEnabled
        ) as? Bool ?? true
        lyricsLRCLIBSourceEnabled = defaults.object(
            forKey: Key.lyricsLRCLIBSourceEnabled
        ) as? Bool ?? true
        // fix175: the QQ lyric preference is a real supply
        // again — the Cyanic pipeline carries its own QQ leg
        // (plugin search + lyrics), so a stored `.qqMusic`
        // preference stands as chosen. fix178: the former
        // custom-template preference no longer decodes, so
        // a stored `"custom"` value loads as automatic.
        lyricsSourcePreference = LyricSourcePreference(
            rawValue: defaults.string(
                forKey: Key.lyricsSourcePreference
            ) ?? ""
        ) ?? Self.defaultLyricsSourcePreference
        lyricsLiftMode = LyricsLiftMode(
            rawValue: defaults.string(forKey: Key.lyricsLiftMode) ?? ""
        ) ?? Self.defaultLyricsLiftMode
        let storedLyricsHighlightGradientWidth = defaults.object(
            forKey: Key.lyricsHighlightGradientWidth
        ) as? Double ?? Self.defaultLyricsHighlightGradientWidth
        lyricsHighlightGradientWidth = min(
            max(
                storedLyricsHighlightGradientWidth,
                Self.lyricsHighlightGradientWidthRange.lowerBound
            ),
            Self.lyricsHighlightGradientWidthRange.upperBound
        )
        let storedLyricsHighlightGradientReduction = defaults.object(
            forKey: Key.lyricsHighlightGradientReduction
        ) as? Double ?? Self.defaultLyricsHighlightGradientReduction
        lyricsHighlightGradientReduction = min(
            max(
                storedLyricsHighlightGradientReduction,
                Self.lyricsHighlightGradientReductionRange.lowerBound
            ),
            Self.lyricsHighlightGradientReductionRange.upperBound
        )
        lyricsGlowEnabled = defaults.object(forKey: Key.lyricsGlowEnabled) as? Bool ?? true
        lyricsLongSyllableDetectionMode =
            LyricsLongSyllableDetectionMode(
                rawValue: defaults.string(
                    forKey: Key.lyricsLongSyllableDetectionMode
                ) ?? ""
            ) ?? Self.defaultLyricsLongSyllableDetectionMode
        lyricsGlowLongSyllablesOnly = defaults.object(
            forKey: Key.lyricsGlowLongSyllablesOnly
        ) as? Bool ?? Self.defaultLyricsGlowLongSyllablesOnly
        let storedLongSyllableDurationThreshold = defaults.object(
            forKey: Key.lyricsLongSyllableDurationThreshold
        ) as? Double ?? Self.defaultLyricsLongSyllableDurationThreshold
        lyricsLongSyllableDurationThreshold = min(
            max(
                storedLongSyllableDurationThreshold,
                Self.lyricsLongSyllableDurationThresholdRange.lowerBound
            ),
            Self.lyricsLongSyllableDurationThresholdRange.upperBound
        )
        let storedLyricsLongToneExpansionAmount = defaults.object(
            forKey: Key.lyricsLongToneExpansionAmount
        ) as? Double ?? Self.defaultLyricsLongToneExpansionAmount
        lyricsLongToneExpansionAmount = min(
            max(
                storedLyricsLongToneExpansionAmount,
                Self.lyricsLongToneExpansionAmountRange.lowerBound
            ),
            Self.lyricsLongToneExpansionAmountRange.upperBound
        )
        lyricsGlowIntensity = defaults.object(forKey: Key.lyricsGlowIntensity) as? Double ?? 1
        lyricsRomanizationEnabled = defaults.object(
            forKey: Key.lyricsRomanizationEnabled
        ) as? Bool ?? true
        lyricsRomanizationFontScale = defaults.object(
            forKey: Key.lyricsRomanizationFontScale
        ) as? Double ?? Self.defaultLyricsRomanizationFontScale
        lyricsRomanizationOpacity = defaults.object(
            forKey: Key.lyricsRomanizationOpacity
        ) as? Double ?? Self.defaultLyricsRomanizationOpacity
        lyricsRomanizationDisplayMode = LyricsTranslationDisplayMode(
            rawValue: defaults.string(
                forKey: Key.lyricsRomanizationDisplayMode
            ) ?? ""
        ) ?? .allLines
        lyricsTranslationEnabled = defaults.object(forKey: Key.lyricsTranslationEnabled) as? Bool ?? true
        lyricsTranslationDisplayMode = LyricsTranslationDisplayMode(
            rawValue: defaults.string(forKey: Key.lyricsTranslationDisplayMode) ?? ""
        ) ?? .focusedLine
        lyricsTranslationFontScale = defaults.object(
            forKey: Key.lyricsTranslationFontScale
        ) as? Double ?? Self.defaultLyricsTranslationFontScale
        lyricsTranslationOpacity = defaults.object(
            forKey: Key.lyricsTranslationOpacity
        ) as? Double ?? Self.defaultLyricsTranslationOpacity
        lyricsAutoFollow = defaults.object(forKey: Key.lyricsAutoFollow) as? Bool ?? true
        lyricsFollowDelay = defaults.object(forKey: Key.lyricsFollowDelay) as? Double ?? 3
        let storedLyricsFocusPosition = defaults.object(
            forKey: Key.lyricsFocusPosition
        ) as? Double ?? Self.defaultLyricsFocusPosition
        lyricsFocusPosition = min(
            max(
                storedLyricsFocusPosition,
                Self.lyricsFocusPositionRange.lowerBound
            ),
            Self.lyricsFocusPositionRange.upperBound
        )
        let storedFocusCascadeDelay = defaults.object(
            forKey: Key.lyricsFocusCascadeDelay
        ) as? Double ?? Self.defaultLyricsFocusCascadeDelay
        lyricsFocusCascadeDelay = min(
            max(
                storedFocusCascadeDelay,
                Self.lyricsFocusCascadeDelayRange.lowerBound
            ),
            Self.lyricsFocusCascadeDelayRange.upperBound
        )
        let storedFocusCascadeDelayIncrease = defaults.object(
            forKey: Key.lyricsFocusCascadeDelayIncrease
        ) as? Double ?? Self.defaultLyricsFocusCascadeDelayIncrease
        lyricsFocusCascadeDelayIncrease = min(
            max(
                storedFocusCascadeDelayIncrease,
                Self.lyricsFocusCascadeDelayIncreaseRange.lowerBound
            ),
            Self.lyricsFocusCascadeDelayIncreaseRange.upperBound
        )
        let storedFocusCascadeFollowingDelay = defaults.object(
            forKey: Key.lyricsFocusCascadeFollowingDelay
        ) as? Double ?? Self.defaultLyricsFocusCascadeFollowingDelay
        lyricsFocusCascadeFollowingDelay = min(
            max(
                storedFocusCascadeFollowingDelay,
                Self.lyricsFocusCascadeFollowingDelayRange.lowerBound
            ),
            Self.lyricsFocusCascadeFollowingDelayRange.upperBound
        )
        let storedFocusCascadeCatchUpRatio = defaults.object(
            forKey: Key.lyricsFocusCascadeCatchUpRatio
        ) as? Double ?? Self.defaultLyricsFocusCascadeCatchUpRatio
        lyricsFocusCascadeCatchUpRatio = min(
            max(
                storedFocusCascadeCatchUpRatio,
                Self.lyricsFocusCascadeCatchUpRatioRange.lowerBound
            ),
            Self.lyricsFocusCascadeCatchUpRatioRange.upperBound
        )
        let storedFocusCascadeChaseSpeedGradient = defaults.object(
            forKey: Key.lyricsFocusCascadeChaseSpeedGradient
        ) as? Double ?? Self.defaultLyricsFocusCascadeChaseSpeedGradient
        lyricsFocusCascadeChaseSpeedGradient = min(
            max(
                storedFocusCascadeChaseSpeedGradient,
                Self.lyricsFocusCascadeChaseSpeedGradientRange.lowerBound
            ),
            Self.lyricsFocusCascadeChaseSpeedGradientRange.upperBound
        )
        lyricsFocusCascadeBounceEnabled = defaults.object(
            forKey: Key.lyricsFocusCascadeBounceEnabled
        ) as? Bool ?? Self.defaultLyricsFocusCascadeBounceEnabled
        let storedFocusCascadeBounce = defaults.object(
            forKey: Key.lyricsFocusCascadeBounce
        ) as? Double ?? Self.defaultLyricsFocusCascadeBounce
        lyricsFocusCascadeBounce = min(
            max(
                storedFocusCascadeBounce,
                Self.lyricsFocusCascadeBounceRange.lowerBound
            ),
            Self.lyricsFocusCascadeBounceRange.upperBound
        )
        let storedFocusCascadeBounceGradient = defaults.object(
            forKey: Key.lyricsFocusCascadeBounceGradient
        ) as? Double ?? Self.defaultLyricsFocusCascadeBounceGradient
        lyricsFocusCascadeBounceGradient = min(
            max(
                storedFocusCascadeBounceGradient,
                Self.lyricsFocusCascadeBounceGradientRange.lowerBound
            ),
            Self.lyricsFocusCascadeBounceGradientRange.upperBound
        )
        lyricsFocusScaleBounceEnabled = defaults.object(
            forKey: Key.lyricsFocusScaleBounceEnabled
        ) as? Bool ?? Self.defaultLyricsFocusScaleBounceEnabled
        let storedFocusScaleBounce = defaults.object(
            forKey: Key.lyricsFocusScaleBounce
        ) as? Double ?? Self.defaultLyricsFocusScaleBounce
        lyricsFocusScaleBounce = min(
            max(
                storedFocusScaleBounce,
                Self.lyricsFocusScaleBounceRange.lowerBound
            ),
            Self.lyricsFocusScaleBounceRange.upperBound
        )
        let storedFocusScaleBounceDuration = defaults.object(
            forKey: Key.lyricsFocusScaleBounceDuration
        ) as? Double ?? Self.defaultLyricsFocusScaleBounceDuration
        lyricsFocusScaleBounceDuration = min(
            max(
                storedFocusScaleBounceDuration,
                Self.lyricsFocusScaleBounceDurationRange.lowerBound
            ),
            Self.lyricsFocusScaleBounceDurationRange.upperBound
        )
        let storedFocusCascadeDuration = defaults.object(
            forKey: Key.lyricsFocusCascadeDuration
        ) as? Double
            ?? defaults.object(
                forKey: Key.legacyLyricsFocusCascadeMinimumBounceDuration
            ) as? Double
            ?? Self.defaultLyricsFocusCascadeDuration
        lyricsFocusCascadeDuration = min(
            max(
                storedFocusCascadeDuration,
                Self.lyricsFocusCascadeDurationRange.lowerBound
            ),
            Self.lyricsFocusCascadeDurationRange.upperBound
        )
        let storedFocusSnapThreshold = defaults.object(
            forKey: Key.lyricsFocusSnapThreshold
        ) as? Double ?? Self.defaultLyricsFocusSnapThreshold
        lyricsFocusSnapThreshold = min(
            max(
                storedFocusSnapThreshold,
                Self.lyricsFocusSnapThresholdRange.lowerBound
            ),
            Self.lyricsFocusSnapThresholdRange.upperBound
        )
        let storedFocusColorLeadTime = defaults.object(
            forKey: Key.lyricsFocusColorLeadTime
        ) as? Double ?? Self.defaultLyricsFocusColorLeadTime
        lyricsFocusColorLeadTime = min(
            max(
                storedFocusColorLeadTime,
                Self.lyricsFocusColorLeadTimeRange.lowerBound
            ),
            Self.lyricsFocusColorLeadTimeRange.upperBound
        )
        lyricsAdvanceTime = defaults.object(forKey: Key.lyricsAdvanceTime) as? Double ?? 0.2
        lyricsAdvanceTimeAppliesToWordByWord =
            defaults.object(
                forKey: Key.lyricsAdvanceTimeAppliesToWordByWord
            ) as? Bool ?? false
        // fix254 一次性存量迁移：fix223 把默认降到
        // 60 后，点过刷新率 Picker 或跑过恢复默认的
        // 存量值是 60，只改 defaultValue 对他们无效。
        // 未迁移且存量 == 60 时抬回 120 一次；存量
        // 30/90/120 视为显式选择、不动。标记置位后
        // 用户再选 60 不会被二次迁移。init 内赋值
        // 不触发 didSet，故显式写盘。
        let storedLyricsRefreshRate = LyricsRefreshRate(
            rawValue: defaults.object(forKey: Key.lyricsRefreshRate) as? Int ?? 0
        )
        if defaults.bool(forKey: Key.lyricsRefreshRate120RestoredV1) {
            lyricsRefreshRate = storedLyricsRefreshRate ?? .defaultValue
        } else {
            // 先落局部值再赋值/写盘：init 中段读
            // self.lyricsRefreshRate 会因其后存储属性
            // 尚未初始化被编译器拒绝（build #189）。
            let resolvedLyricsRefreshRate: LyricsRefreshRate =
                storedLyricsRefreshRate == .fps60
                ? .fps120
                : (storedLyricsRefreshRate ?? .defaultValue)
            lyricsRefreshRate = resolvedLyricsRefreshRate
            defaults.set(
                resolvedLyricsRefreshRate.rawValue,
                forKey: Key.lyricsRefreshRate
            )
            defaults.set(
                true,
                forKey: Key.lyricsRefreshRate120RestoredV1
            )
        }
        lyricsStaticFrameSkipEnabled =
            defaults.object(
                forKey: Key.lyricsStaticFrameSkipEnabled
            ) as? Bool ?? true
        if let storedScreenAwakeMode = defaults.string(
            forKey: Key.playerScreenAwakeMode
        ), let screenAwakeMode = PlayerScreenAwakeMode(
            rawValue: storedScreenAwakeMode
        ) {
            playerScreenAwakeMode = screenAwakeMode
        } else {
            let legacyLyricsKeepsScreenAwake = defaults.object(
                forKey: Key.legacyLyricsKeepsScreenAwake
            ) as? Bool ?? true
            playerScreenAwakeMode = legacyLyricsKeepsScreenAwake
                ? .lyrics
                : .disabled
        }
        playerBackgroundStyle = PlayerBackgroundStyle(
            rawValue: defaults.string(
                forKey: Key.playerBackgroundStyle
            ) ?? ""
        ) ?? Self.defaultPlayerBackgroundStyle
        playerBackgroundRenderQuality = PlayerBackgroundRenderQuality(
            rawValue: defaults.string(
                forKey: Key.playerBackgroundRenderQuality
            ) ?? ""
        ) ?? Self.defaultPlayerBackgroundRenderQuality
        globalPowerSavingEnabled = defaults.object(
            forKey: Key.globalPowerSavingEnabled
        ) as? Bool ?? false
        powerSavingRenderEnabled = defaults.object(
            forKey: Key.powerSavingRenderEnabled
        ) as? Bool ?? false
        let storedPlayerBackgroundMotionIntensity = defaults.object(
            forKey: Key.playerBackgroundMotionIntensity
        ) as? Double ?? Self.defaultPlayerBackgroundMotionIntensity
        playerBackgroundMotionIntensity = min(
            max(
                storedPlayerBackgroundMotionIntensity,
                Self.playerBackgroundMotionIntensityRange.lowerBound
            ),
            Self.playerBackgroundMotionIntensityRange.upperBound
        )
        playerBackgroundBeatEffectsEnabled = defaults.object(
            forKey: Key.playerBackgroundBeatEffectsEnabled
        ) as? Bool ?? Self.defaultPlayerBackgroundBeatEffectsEnabled
        playerBackgroundAudioResponseEnabled = defaults.object(
            forKey: Key.playerBackgroundAudioResponseEnabled
        ) as? Bool ?? Self.defaultPlayerBackgroundAudioResponseEnabled
        let storedPlayerBackgroundBlur = defaults.object(
            forKey: Key.playerBackgroundBlur
        ) as? Double ?? Self.defaultPlayerBackgroundBlur
        playerBackgroundBlur = min(
            max(
                storedPlayerBackgroundBlur,
                Self.playerBackgroundBlurRange.lowerBound
            ),
            Self.playerBackgroundBlurRange.upperBound
        )
        let storedPlayerBackgroundSaturation = defaults.object(
            forKey: Key.playerBackgroundSaturation
        ) as? Double ?? Self.defaultPlayerBackgroundSaturation
        playerBackgroundSaturation = min(
            max(
                storedPlayerBackgroundSaturation,
                Self.playerBackgroundSaturationRange.lowerBound
            ),
            Self.playerBackgroundSaturationRange.upperBound
        )
        shrinksPausedArtwork = defaults.object(
            forKey: Key.shrinksPausedArtwork
        ) as? Bool ?? Self.defaultShrinksPausedArtwork
        islandRingEnabled = defaults.object(
            forKey: Key.islandRingEnabled
        ) as? Bool ?? Self.defaultIslandRingEnabled
        islandRingCustomEnabled = defaults.object(
            forKey: Key.islandRingCustomEnabled
        ) as? Bool ?? Self.defaultIslandRingCustomEnabled
        let storedIslandRingWidth = defaults.object(
            forKey: Key.islandRingWidth
        ) as? Double ?? Self.defaultIslandRingWidth
        islandRingWidth = min(
            max(storedIslandRingWidth, Self.islandRingWidthRange.lowerBound),
            Self.islandRingWidthRange.upperBound
        )
        let storedIslandRingHeight = defaults.object(
            forKey: Key.islandRingHeight
        ) as? Double ?? Self.defaultIslandRingHeight
        islandRingHeight = min(
            max(storedIslandRingHeight, Self.islandRingHeightRange.lowerBound),
            Self.islandRingHeightRange.upperBound
        )
        let storedIslandRingLineWidth = defaults.object(
            forKey: Key.islandRingLineWidth
        ) as? Double ?? Self.defaultIslandRingLineWidth
        islandRingLineWidth = min(
            max(storedIslandRingLineWidth, Self.islandRingLineWidthRange.lowerBound),
            Self.islandRingLineWidthRange.upperBound
        )
        let storedIslandRingOffsetX = defaults.object(
            forKey: Key.islandRingOffsetX
        ) as? Double ?? Self.defaultIslandRingOffsetX
        islandRingOffsetX = min(
            max(storedIslandRingOffsetX, Self.islandRingOffsetXRange.lowerBound),
            Self.islandRingOffsetXRange.upperBound
        )
        let storedIslandRingOffsetY = defaults.object(
            forKey: Key.islandRingOffsetY
        ) as? Double ?? Self.defaultIslandRingOffsetY
        islandRingOffsetY = min(
            max(storedIslandRingOffsetY, Self.islandRingOffsetYRange.lowerBound),
            Self.islandRingOffsetYRange.upperBound
        )
    }

    func resetIslandRing() {
        islandRingEnabled = Self.defaultIslandRingEnabled
        islandRingCustomEnabled = Self.defaultIslandRingCustomEnabled
        islandRingWidth = Self.defaultIslandRingWidth
        islandRingHeight = Self.defaultIslandRingHeight
        islandRingLineWidth = Self.defaultIslandRingLineWidth
        islandRingOffsetX = Self.defaultIslandRingOffsetX
        islandRingOffsetY = Self.defaultIslandRingOffsetY
    }

    /// MeloX name kept for callers ported from MeloX's player settings;
    /// in Echo this resets only the lyrics settings carried here.
    func resetPlayerSettings() {
        resetLyrics()
    }

    func resetLyrics() {
        systemFavoriteCommandEnabled = Self.defaultSystemFavoriteCommandEnabled
        systemNowPlayingLyricsEnabled =
            Self.defaultSystemNowPlayingLyricsEnabled
        systemNowPlayingLyricsTitleFormat =
            Self.defaultSystemNowPlayingLyricsTitleFormat
        systemNowPlayingLyricsSubtitleFormat =
            Self.defaultSystemNowPlayingLyricsSubtitleFormat
        lyricsLiveActivityEnabled =
            Self.defaultLyricsLiveActivityEnabled
        lyricsLiveActivityTitleFormat =
            Self.defaultLyricsLiveActivityTitleFormat
        lyricsLiveActivitySubtitleFormat =
            Self.defaultLyricsLiveActivitySubtitleFormat
        lyricsLiveActivityCompactFormat =
            Self.defaultLyricsLiveActivityCompactFormat
        lyricsLiveActivityShowsArtwork =
            Self.defaultLyricsLiveActivityShowsArtwork
        lyricsLiveActivityShowsNextLyric =
            Self.defaultLyricsLiveActivityShowsNextLyric
        lyricsLiveActivityShowsProgress =
            Self.defaultLyricsLiveActivityShowsProgress
        lyricsLiveActivityScrollsCompactText =
            Self.defaultLyricsLiveActivityScrollsCompactText
        lyricsLiveActivityCompactTextSize =
            Self.defaultLyricsLiveActivityCompactTextSize
        lyricsLiveActivityScrollSpeed =
            Self.defaultLyricsLiveActivityScrollSpeed
        lyricsLiveActivityScrollPause =
            Self.defaultLyricsLiveActivityScrollPause
        usesMelismaRenderer = Self.defaultUsesMelismaRenderer
        melismaControlsEnabled = Self.defaultMelismaControlsEnabled
        melismaControlHaptics = Self.defaultMelismaControlHaptics
        melismaControlSpringDuration =
            Self.defaultMelismaControlSpringDuration
        melismaControlSpringBounce = Self.defaultMelismaControlSpringBounce
        melismaFormatsRepairEnabled =
            Self.defaultMelismaFormatsRepairEnabled
        melismaStripCreditLines = Self.defaultMelismaStripCreditLines
        melismaStageEnabled = Self.defaultMelismaStageEnabled
        melismaSpeakerDuetInferenceEnabled =
            Self.defaultMelismaSpeakerDuetInferenceEnabled
        melismaObscenityFilter = Self.defaultMelismaObscenityFilter
        lyricsStyle = .appleMusic
        lyricsInterlude.reset()
        appleMusicLyricsInterfaceAutoHideDelay =
            Self.defaultAppleMusicLyricsInterfaceAutoHideDelay
        appleMusicLyricsScrollHideThreshold =
            Self.defaultAppleMusicLyricsScrollHideThreshold
        lyricsFontSize = Self.defaultLyricsFontSize
        lyricsFontWeight = Self.defaultLyricsFontWeight
        lyricsCurrentLineScale = Self.defaultLyricsCurrentLineScale
        lyricsLineSpacing = Self.defaultLyricsLineSpacing
        lyricsBlurIntensity = Self.defaultLyricsBlurIntensity
        lyricsUsesUniformDimmingWhileBrowsing =
            Self.defaultLyricsUsesUniformDimmingWhileBrowsing
        lyricsDistanceBlurScale = Self.defaultLyricsDistanceBlurScale
        lyricsHiddenInterfaceBlurScale = Self.defaultLyricsHiddenInterfaceBlurScale
        lyricsDimAmount = Self.defaultLyricsDimAmount
        lyricsTapToSeek = true
        lyricsLongPressToShare = true
        lyricsWordByWord = true
        lyricsPseudoWordByWord = false
        lyricsDuetLayoutEnabled = true
        lyricsAMLLSourceEnabled = true
        lyricsQQMusicSourceEnabled = true
        lyricsKugouSourceEnabled = true
        lyricsLRCLIBSourceEnabled = true
        lyricsSourcePreference = Self.defaultLyricsSourcePreference
        lyricsLiftMode = Self.defaultLyricsLiftMode
        lyricsHighlightGradientWidth =
            Self.defaultLyricsHighlightGradientWidth
        lyricsHighlightGradientReduction =
            Self.defaultLyricsHighlightGradientReduction
        lyricsGlowEnabled = true
        lyricsLongSyllableDetectionMode =
            Self.defaultLyricsLongSyllableDetectionMode
        lyricsGlowLongSyllablesOnly =
            Self.defaultLyricsGlowLongSyllablesOnly
        lyricsLongSyllableDurationThreshold =
            Self.defaultLyricsLongSyllableDurationThreshold
        lyricsLongToneExpansionAmount =
            Self.defaultLyricsLongToneExpansionAmount
        lyricsGlowIntensity = 1
        lyricsRomanizationEnabled = true
        lyricsRomanizationFontScale =
            Self.defaultLyricsRomanizationFontScale
        lyricsRomanizationOpacity =
            Self.defaultLyricsRomanizationOpacity
        lyricsRomanizationDisplayMode = .allLines
        lyricsTranslationEnabled = true
        lyricsTranslationDisplayMode = .focusedLine
        lyricsTranslationFontScale = Self.defaultLyricsTranslationFontScale
        lyricsTranslationOpacity = Self.defaultLyricsTranslationOpacity
        lyricsAutoFollow = true
        lyricsFollowDelay = 3
        lyricsFocusPosition = Self.defaultLyricsFocusPosition
        lyricsFocusCascadeDelay = Self.defaultLyricsFocusCascadeDelay
        lyricsFocusCascadeDelayIncrease =
            Self.defaultLyricsFocusCascadeDelayIncrease
        lyricsFocusCascadeFollowingDelay =
            Self.defaultLyricsFocusCascadeFollowingDelay
        lyricsFocusCascadeCatchUpRatio =
            Self.defaultLyricsFocusCascadeCatchUpRatio
        lyricsFocusCascadeChaseSpeedGradient =
            Self.defaultLyricsFocusCascadeChaseSpeedGradient
        lyricsFocusCascadeBounceEnabled = Self.defaultLyricsFocusCascadeBounceEnabled
        lyricsFocusCascadeBounce = Self.defaultLyricsFocusCascadeBounce
        lyricsFocusCascadeBounceGradient =
            Self.defaultLyricsFocusCascadeBounceGradient
        lyricsFocusScaleBounceEnabled = Self.defaultLyricsFocusScaleBounceEnabled
        lyricsFocusScaleBounce = Self.defaultLyricsFocusScaleBounce
        lyricsFocusScaleBounceDuration =
            Self.defaultLyricsFocusScaleBounceDuration
        lyricsFocusCascadeDuration = Self.defaultLyricsFocusCascadeDuration
        lyricsFocusSnapThreshold = Self.defaultLyricsFocusSnapThreshold
        lyricsFocusColorLeadTime = Self.defaultLyricsFocusColorLeadTime
        lyricsAdvanceTime = 0.2
        lyricsAdvanceTimeAppliesToWordByWord = false
        lyricsRefreshRate = .defaultValue
        lyricsStaticFrameSkipEnabled = true
        floatingLyrics.reset()
        lyricsNotifications.reset()
        playerScreenAwakeMode = .lyrics
        playerBackgroundStyle =
            Self.defaultPlayerBackgroundStyle
        playerBackgroundRenderQuality =
            Self.defaultPlayerBackgroundRenderQuality
        globalPowerSavingEnabled = false
        powerSavingRenderEnabled = false
        playerBackgroundMotionIntensity =
            Self.defaultPlayerBackgroundMotionIntensity
        playerBackgroundBeatEffectsEnabled =
            Self.defaultPlayerBackgroundBeatEffectsEnabled
        playerBackgroundAudioResponseEnabled =
            Self.defaultPlayerBackgroundAudioResponseEnabled
        playerBackgroundBlur = Self.defaultPlayerBackgroundBlur
        playerBackgroundSaturation =
            Self.defaultPlayerBackgroundSaturation
        shrinksPausedArtwork = Self.defaultShrinksPausedArtwork
        resetIslandRing()
        appleMusicLyrics.reset()
    }
}

// Echo integration glue: verbatim from
// MeloX/Core/Settings/Playback/PlayerScreenAwakeMode.swift (referenced by
// the lyrics reset above, which restores `.lyrics`).
enum PlayerScreenAwakeMode: String, CaseIterable, Identifiable {
    case disabled
    case player
    case lyrics
    case hiddenLyricsInterface

    var id: String { rawValue }

    var title: String {
        switch self {
        case .disabled:
            L10n.string("ui.common.off")
        case .player:
            L10n.string("ui.settings.screen_awake.player")
        case .lyrics:
            L10n.string("ui.settings.screen_awake.lyrics")
        case .hiddenLyricsInterface:
            L10n.string("ui.settings.screen_awake.hidden_lyrics_ui")
        }
    }
}

// Verbatim from MeloX/Core/Settings/Playback/PlayerBackgroundStyle.swift
// (#131 player-appearance settings).
enum PlayerBackgroundStyle: String, CaseIterable, Identifiable {
    case appleMusicBackdrop
    case flowingLight
    case blurredArtwork
    /// MelismaBackground 流体背景（封面驱动的 Metal 流体洗，
    /// 2026-12-18 MelismaKit 全量接入新增）。
    case melismaFluid

    var id: String { rawValue }

    var title: String {
        switch self {
        case .appleMusicBackdrop:
            L10n.string("ui.settings.player_background.apple_music")
        case .flowingLight:
            L10n.string("ui.settings.player_background.flowing_light")
        case .blurredArtwork:
            L10n.string("ui.settings.player_background.blurred_artwork")
        case .melismaFluid:
            L10n.string("ui.settings.player_background.melisma_fluid")
        }
    }
}

/// MelismaControls 触觉反馈档位（设置面镜像
/// ControlHapticFeedback，避免设置层直接依赖控件模块类型）。
enum MelismaControlHaptics: String, CaseIterable, Identifiable {
    case automatic
    case none
    case light
    case medium
    case selection

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic:
            L10n.string("ui.settings.melisma_controls.haptics.automatic")
        case .none:
            L10n.string("ui.settings.melisma_controls.haptics.none")
        case .light:
            L10n.string("ui.settings.melisma_controls.haptics.light")
        case .medium:
            L10n.string("ui.settings.melisma_controls.haptics.medium")
        case .selection:
            L10n.string("ui.settings.melisma_controls.haptics.selection")
        }
    }
}

/// Melisma 敏感词过滤档位（设置面镜像
/// `LyricsObscenityFilter`，fix174）。
enum MelismaObscenityFilterSetting: String, CaseIterable, Identifiable {
    case disabled
    case partial
    case full

    var id: String { rawValue }

    var title: String {
        switch self {
        case .disabled:
            L10n.string("ui.settings.melisma_obscenity.disabled")
        case .partial:
            L10n.string("ui.settings.melisma_obscenity.partial")
        case .full:
            L10n.string("ui.settings.melisma_obscenity.full")
        }
    }
}

// Verbatim from
// MeloX/Core/Settings/Playback/PlayerBackgroundRenderQuality.swift
// (#131 player-appearance settings).
enum PlayerBackgroundRenderQuality: String, CaseIterable, Identifiable {
    case automatic
    case high
    case standard
    case low

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic:
            L10n.string("ui.settings.player_appearance.render_quality.automatic")
        case .high:
            L10n.string("ui.settings.player_appearance.render_quality.high")
        case .standard:
            L10n.string("ui.settings.player_appearance.render_quality.standard")
        case .low:
            L10n.string("ui.settings.player_appearance.render_quality.low")
        }
    }

    var detail: String {
        switch self {
        case .automatic:
            L10n.string("ui.settings.player_appearance.render_quality.automatic.detail")
        case .high:
            L10n.string("ui.settings.player_appearance.render_quality.high.detail")
        case .standard:
            L10n.string("ui.settings.player_appearance.render_quality.standard.detail")
        case .low:
            L10n.string("ui.settings.player_appearance.render_quality.low.detail")
        }
    }
}
