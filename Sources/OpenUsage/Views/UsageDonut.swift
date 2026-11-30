import Charts
import SwiftUI

/// A labeled slice for `UsageDonut`. `value` is the raw weight (tokens, cost, or used-percent);
/// the chart and legends convert it to a share of the visible total.
struct DonutSlice: Identifiable {
    var id: String
    var label: String
    var value: Double
    var color: Color
    var detail: String? = nil
    /// When set, the legend uses this instead of formatting `value` / `detail`.
    var legendTrailing: String? = nil
}

/// Compact donut (SectorMark) sized for the 320pt popover.
struct UsageDonut: View {
    var slices: [DonutSlice]
    var size: CGFloat
    var innerRatio: CGFloat = 0.58
    var inset: CGFloat = 1.1

    private var chartSlices: [DonutSlice] {
        let positive = slices.filter { $0.value > 0 }
        if positive.isEmpty {
            return [DonutSlice(id: "_empty", label: "", value: 1, color: Color.primary.opacity(0.08))]
        }
        return positive
    }

    var body: some View {
        Chart(chartSlices) { slice in
            SectorMark(
                angle: .value("Value", slice.value),
                innerRadius: .ratio(innerRatio),
                angularInset: inset
            )
            .foregroundStyle(slice.color)
            .cornerRadius(1.8)
        }
        .chartLegend(.hidden)
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    /// Share of `value` in `total`, compact enough for a 320pt legend.
    static func share(_ value: Double, of total: Double) -> String {
        guard total > 0 else { return "0%" }
        let percent = value / total * 100
        if percent > 0, percent < 1 { return "<1%" }
        if percent > 0, percent < 10 { return String(format: "%.1f%%", percent) }
        return "\(Int((percent).rounded()))%"
    }
}

/// Compact horizontal meter for an account's session or weekly row. `color` is the
/// account's palette color; the unused remainder is a quiet rounded track.
struct UsageBar: View {
    var percent: Double
    var color: Color
    var height: CGFloat = 6

    var body: some View {
        let used = min(max(percent, 0), 100)
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(color)
                    .frame(width: Self.fillWidth(track: proxy.size.width, percent: used, height: height))
            }
        }
        .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
        .accessibilityHidden(true)
    }

    /// Non-zero fills are at least a capsule-end wide so 1–2% doesn't vanish; 100% uses the full track.
    static func fillWidth(track: CGFloat, percent: Double, height: CGFloat) -> CGFloat {
        guard percent > 0, track > 0 else { return 0 }
        return min(track, max(height, track * percent / 100))
    }
}

/// Donut + wrapped legend used by the 30-day card and provider sections.
struct DonutLegendRow: View {
    var slice: DonutSlice
    var total: Double
    var trailing: String? = nil

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(slice.color).frame(width: 7, height: 7)
            Text(slice.label)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(UsageDonut.share(slice.value, of: total))
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer(minLength: 2)
            if let trailing, !trailing.isEmpty {
                Text(trailing)
                    .font(.system(size: 9).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
    }
}
