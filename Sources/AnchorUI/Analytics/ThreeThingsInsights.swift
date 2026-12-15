#if !os(watchOS)
import AnchorCore
import Charts
import SwiftUI

struct ThreeThingsInsights: View {
    @Environment(\.anchorTheme) private var theme
    let days: [ThreeThingsHistoryDay]?
    let notice: String?
    let monthly: Bool
    let openHistory: () -> Void

    private struct Bucket: Identifiable {
        let date: Date
        let done: Int
        let open: Int
        var id: Date { date }
    }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: Space.sm) {
                SectionHeader("Three Things") {
                    Button("History", action: openHistory)
                        .buttonStyle(.plain)
                        .font(AnchorTypography.control)
                        .accessibilityLabel("Three Things history")
                }
                if let days, !days.isEmpty {
                    let totals = ThreeThingsSummary(days)
                    Text("\(totals.done) of \(totals.set) priorities done")
                        .font(.title2.weight(.semibold).monospacedDigit())
                        .accessibilityIdentifier("anchor.analysis.priorities-total")
                    Text("\(totals.daysPlanned) days planned · \(totals.allThreeDone) days with all three done")
                        .font(AnchorTypography.detail)
                        .foregroundStyle(theme.textSecondary)

                    let bins = buckets(days)
                    Chart(bins) { bin in
                        BarMark(x: .value("Date", bin.date, unit: monthly ? .month : .day),
                                y: .value("Priorities", bin.done))
                            .foregroundStyle(by: .value("Completion", "Done"))
                        BarMark(x: .value("Date", bin.date, unit: monthly ? .month : .day),
                                y: .value("Priorities", bin.open))
                            .foregroundStyle(by: .value("Completion", "Open"))
                    }
                    .chartForegroundStyleScale(["Done": theme.accent, "Open": theme.accentDeep])
                    .chartYScale(domain: 0...max(3, bins.map { $0.done + $0.open }.max() ?? 0))
                    .frame(height: 126)
                    .accessibilityLabel(monthly ? "Priorities set and completed by month" : "Priorities set and completed by day")
                } else if days != nil {
                    Text("No priorities set in this period.")
                        .font(AnchorTypography.detail)
                        .foregroundStyle(theme.textSecondary)
                } else if notice == nil {
                    ProgressView().accessibilityLabel("Loading Three Things history")
                }
                if let notice {
                    Text(notice).font(AnchorTypography.detail).foregroundStyle(theme.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func buckets(_ days: [ThreeThingsHistoryDay]) -> [Bucket] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: days) { day in
            monthly ? calendar.dateInterval(of: .month, for: day.date)?.start ?? day.date : day.date
        }
        return grouped.map { date, days in
            let totals = ThreeThingsSummary(days)
            return Bucket(date: date, done: totals.done, open: totals.set - totals.done)
        }.sorted { $0.date < $1.date }
    }
}
#endif
