import SwiftUI

/// The liquid-glass quality capsule centred under the scrubber
/// (Coda `NowPlayingQualityControl`, material per the user's
/// 2026-12-18 call): the tier actually served,
/// with the wave mark from lossless up. A source that does not
/// report its encoding shows 「音质」 — the control stays
/// available without presenting the preference as fact. Tapping
/// opens 音源优选.
struct NowPlayingQualityCapsule: View {
    let onTap: () -> Void

    private var player: PlayerService { PlayerService.shared }

    private var servedQuality: AudioQuality? {
        player.currentServedQuality
    }

    private var isTrial: Bool {
        player.currentTrack != nil && player.servedQuality == "preview"
    }

    private var title: String {
        if isTrial { return "试听" }
        if let servedQuality { return servedQuality.displayName }
        return player.currentTrack != nil ? "音质" : ""
    }

    /// A source switch is landing: the capsule spins and
    /// refuses another tap until the new stream settles.
    private var isSwitching: Bool {
        player.isSwitchingSource
    }

    private var showsWaveMark: Bool {
        guard let servedQuality else { return false }
        // `qualityTierRank` is smaller-is-better and cross-platform
        // (the capsule also renders on macOS, where the CodaChain
        // tier table is iOS-only).
        return PlayerService.qualityTierRank(servedQuality) <= PlayerService.qualityTierRank(.lossless)
    }

    var body: some View {
        if player.autoMixTransition.isActive {
            AutoMixStatusPill(status: player.autoMixTransition)
        } else if !title.isEmpty {
            Button {
                guard !player.autoMixTransition.isActive else { return }
                onTap()
            } label: {
                HStack(spacing: 4) {
                    if isSwitching {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white.opacity(0.70))
                    } else if showsWaveMark {
                        QualityWaveMark()
                            .stroke(style: StrokeStyle(lineWidth: 0.85, lineCap: .round, lineJoin: .round))
                            .frame(width: 15, height: 11)
                    }
                    Text(title)
                        .lineLimit(1)
                }
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.70))
                .padding(.horizontal, 7)
                .frame(height: 21)
                // System liquid glass (`.glassEffect` through the
                // project wrapper, as on the mini player): only
                // the material changed — text, layout and hit
                // area are the outlined capsule's.
                .compatGlass(interactive: true, flattenOnWallpaper: false, in: Capsule())
                .fixedSize(horizontal: true, vertical: false)
                // Taps count only on the drawn capsule, not the
                // wider 44pt row slot (iOS 16 finger-radius note
                // in Coda's AGENTS.md: the capsule's own shape is
                // the hit area; the scrubber track's drag is a
                // sibling, not an ancestor, in Cyanic's layout).
                .contentShape(Capsule())
                .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .disabled(player.currentTrack == nil || isSwitching)
            .accessibilityLabel("当前音质")
            .accessibilityValue(Text(verbatim: title))
            .accessibilityHint("打开音源优选，选择音质或音源")
            .accessibilityIdentifier("nowPlayingAudioQuality")
        }
    }
}

/// Three flowing strokes identify lossless/high-resolution audio
/// without a disclosure arrow (Coda `QualityWaveMark`).
private struct QualityWaveMark: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let width = rect.width * 0.72
        for wave in 0..<3 {
            let offset = CGFloat(wave) * rect.width * 0.14
            for step in 0...32 {
                let t = CGFloat(step) / 32
                let point = CGPoint(
                    x: rect.minX + offset + width * t,
                    y: rect.midY - sin(t * .pi * 2) * rect.height * 0.38
                )
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
        }
        return path
    }
}


/// The capsule's AutoMix face (Coda `AutoMixStatusPill`):
/// while a transition runs the quality capsule gives its
/// place to the mix progress and refuses to open.
private struct AutoMixStatusPill: View {
    let status: AutoMixTransitionStatus

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "waveform")
                .symbolEffect(.pulse)
            Text("混音中")
            ProgressView(value: Double(status.percent ?? 0), total: 100)
                .frame(width: 44)
            Text("\(status.percent ?? 0)%")
                .monospacedDigit()
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(.white.opacity(0.70))
        .padding(.horizontal, 7)
        .frame(height: 21)
        .compatGlass(interactive: false, flattenOnWallpaper: false, in: Capsule())
        .fixedSize(horizontal: true, vertical: false)
        .frame(minHeight: 44)
        .allowsHitTesting(false)
        .accessibilityLabel("正在过渡到\(status.incomingTitle ?? "下一首")，\(status.percent ?? 0)%")
    }
}
