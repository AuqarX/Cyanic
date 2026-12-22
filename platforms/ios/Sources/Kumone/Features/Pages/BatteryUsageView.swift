import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// fix204 电池用量详情页（用户 2026-12-21 定版，照示意图
// 实现）：设置「电池用量」入口行点进的二级页。总览 +
// 7 天后台播放趋势 + 四组归因卡 + 导出文本报告。数据
// 每分钟刷新；深浅两态同布局，卡片与底色跟随设置
// sheet 的分组样式。

struct BatteryUsageView: View {
    @State private var report: BatteryUsageReport?
    @State private var expandedRowID: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.huge) {
                if let report {
                    boundaryText
                    overviewCard(report)
                    trendCard(report)
                    ForEach(BatteryMetricGroup.allCases, id: \.self) { group in
                        groupCard(report, group: group)
                    }
                    exportCard(report)
                    footerText(report)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                }
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.top, Theme.Spacing.xxl)
            .padding(.bottom, 88)
        }
        .scrollIndicators(.hidden)
        .background(pageFill)
        .tint(Theme.accent)
        .navigationTitle("电池用量")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            refresh()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                refresh()
            }
        }
    }

    private func refresh() {
        report = BatteryUsageStore.shared.makeReport()
    }

    // MARK: - Sections

    private var boundaryText: some View {
        Text("App 自身能耗归因 · 系统不提供全天电量占比")
            .font(AppFont.font(.caption))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func overviewCard(_ report: BatteryUsageReport) -> some View {
        card {
            VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                        Text(BatteryUsageStore.formatDuration(report.today.totalPlaySeconds))
                            .font(AppFont.font(size: 34, weight: .bold))
                            .foregroundStyle(.primary)
                        Text("今日播放")
                            .font(AppFont.font(.caption))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: Theme.Spacing.md)
                    if report.abnormalCount > 0 {
                        Text("\(report.abnormalCount) 项超参考线")
                            .font(AppFont.font(.caption, weight: .semibold))
                            .foregroundStyle(.red)
                            .padding(.horizontal, Theme.Spacing.md)
                            .padding(.vertical, Theme.Spacing.xs)
                            .background(Color.red.opacity(0.12), in: Capsule())
                    }
                }
                HStack(spacing: Theme.Spacing.wide) {
                    overviewStat("前台", BatteryUsageStore.formatDuration(report.today.foregroundPlaySeconds))
                    overviewStat("后台", BatteryUsageStore.formatDuration(report.today.backgroundPlaySeconds))
                    overviewStat("缓冲", BatteryUsageStore.formatSeconds(report.today.bufferingSeconds))
                }
                HStack {
                    Text("每播放小时电量")
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: Theme.Spacing.md)
                    Text(report.estimateText)
                        .font(AppFont.font(.subheadline, weight: .semibold))
                        .foregroundStyle(.primary)
                }
            }
        }
    }

    private func overviewStat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Text(value)
                .font(AppFont.font(.headline))
                .foregroundStyle(.primary)
            Text(title)
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
        }
    }

    private func trendCard(_ report: BatteryUsageReport) -> some View {
        card {
            VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                Text("近 7 天后台播放")
                    .font(AppFont.font(.headline))
                    .foregroundStyle(.primary)
                let peak = max(0.1, report.trend.map(\.backgroundHours).max() ?? 0.1)
                HStack(alignment: .bottom, spacing: Theme.Spacing.md) {
                    ForEach(report.trend) { day in
                        VStack(spacing: Theme.Spacing.xs) {
                            Text(String(format: "%.1f", day.backgroundHours))
                                .font(AppFont.font(.caption2))
                                .foregroundStyle(day.isAbnormal ? .red : .secondary)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(trendColor(day))
                                .frame(height: CGFloat(max(4, 64 * day.backgroundHours / peak)))
                            Text(day.isToday ? "今天" : day.label)
                                .font(AppFont.font(.caption2))
                                .foregroundStyle(day.isToday ? Theme.accent : .secondary)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .frame(height: 96, alignment: .bottom)
                ForEach(report.trend.filter(\.isAbnormal)) { day in
                    Text("\(day.label) 封面墙钟占比 \(String(format: "%.1f%%", day.coverRatioPercent ?? 0))，超参考线 6%")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func trendColor(_ day: BatteryTrendDay) -> Color {
        if day.isAbnormal { return .red }
        if day.isToday { return Theme.accent }
        return Theme.accent.opacity(0.35)
    }

    private func groupCard(_ report: BatteryUsageReport, group: BatteryMetricGroup) -> some View {
        card {
            VStack(alignment: .leading, spacing: Theme.Spacing.none) {
                HStack {
                    Text(group.rawValue)
                        .font(AppFont.font(.headline))
                        .foregroundStyle(.primary)
                    Spacer(minLength: Theme.Spacing.md)
                    let abnormal = report.abnormalCount(in: group)
                    if abnormal > 0 {
                        Text("\(abnormal) 项超线")
                            .font(AppFont.font(.caption, weight: .semibold))
                            .foregroundStyle(.red)
                    }
                }
                .padding(.bottom, Theme.Spacing.md)
                let rows = report.rows(in: group)
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 {
                        SettingsItemDivider()
                    }
                    metricRow(row)
                }
            }
        }
    }

    private func metricRow(_ row: BatteryMetricRow) -> some View {
        Button {
            withAnimation(Theme.Animation.standard) {
                expandedRowID = expandedRowID == row.id ? nil : row.id
            }
        } label: {
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                HStack(spacing: Theme.Spacing.md) {
                    Circle()
                        .fill(statusColor(row.status))
                        .frame(width: 8, height: 8)
                    Text(row.name)
                        .font(AppFont.font(.subheadline, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: Theme.Spacing.md)
                    Text(row.valueText)
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(row.status == .critical ? .red : .secondary)
                        .multilineTextAlignment(.trailing)
                    Image(systemName: expandedRowID == row.id ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                fractionBar(row)
                if let reason = row.reason {
                    Text(reason)
                        .font(AppFont.font(.caption))
                        .foregroundStyle(row.status == .critical ? .red : .orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if expandedRowID == row.id {
                    dailyMiniChart(row)
                }
            }
            .padding(.vertical, Theme.Spacing.md)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func fractionBar(_ row: BatteryMetricRow) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.18))
                Capsule()
                    .fill(statusColor(row.status))
                    .frame(width: max(4, width * row.fraction))
                if let reference = row.referenceFraction {
                    Rectangle()
                        .fill(Color.primary.opacity(0.55))
                        .frame(width: 1.5, height: 10)
                        .offset(x: width * reference - 0.75)
                }
            }
        }
        .frame(height: 10)
    }

    private func dailyMiniChart(_ row: BatteryMetricRow) -> some View {
        let peak = max(0.0001, row.dailyValues.max() ?? 0.0001)
        return VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(alignment: .bottom, spacing: Theme.Spacing.sm) {
                ForEach(Array(row.dailyValues.enumerated()), id: \.offset) { index, value in
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(index == row.dailyValues.count - 1
                              ? Theme.accent : Theme.accent.opacity(0.35))
                        .frame(height: CGFloat(max(3, 36 * value / peak)))
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 40, alignment: .bottom)
            Text(row.dailyPeakText)
                .font(AppFont.font(.caption2))
                .foregroundStyle(.secondary)
        }
        .padding(.top, Theme.Spacing.xs)
    }

    private func exportCard(_ report: BatteryUsageReport) -> some View {
        card {
            Button {
                copyExport(report)
            } label: {
                HStack {
                    Image(systemName: "doc.on.clipboard")
                    Text("导出用量报告（文本）")
                        .font(AppFont.font(.body, weight: .semibold))
                    Spacer(minLength: Theme.Spacing.md)
                }
                .foregroundStyle(Theme.accent)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func copyExport(_ report: BatteryUsageReport) {
        #if os(iOS)
        UIPasteboard.general.string = report.exportText
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report.exportText, forType: .string)
        #endif
        FeedbackCenter.shared.show("已复制用量报告", kind: .success)
    }

    private func footerText(_ report: BatteryUsageReport) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Text(report.overheadText)
            Text("数据每分钟刷新 · 日快照保留 30 天 · JS 与三环速率为后台峰值口径")
        }
        .font(AppFont.font(.caption))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Chrome

    private func statusColor(_ status: BatteryMetricStatus) -> Color {
        switch status {
        case .normal: return .green
        case .warning: return .orange
        case .critical: return .red
        }
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Spacing.xl)
            .background(cardFill, in: RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
    }

    private var cardFill: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color.primary.opacity(0.05)
        #endif
    }

    private var pageFill: Color {
        #if os(iOS)
        Color(uiColor: .systemGroupedBackground)
        #else
        Color.clear
        #endif
    }
}
