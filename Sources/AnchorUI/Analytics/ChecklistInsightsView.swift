#if !os(watchOS)
import AnchorCore
import Charts
import SwiftData
import SwiftUI

struct ChecklistInsightsView: View {
    @Environment(\.anchorTheme) private var theme
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase

    let periodStart: Date
    let chartDays: Int
    var onOpenDetails: (() -> Void)? = nil
    @State private var checklist: DailyChecklist?
    @State private var loadFailed = false
    @State private var textStorageUnavailable = false

    var body: some View {
        TimelineView(.everyMinute) { clock in
            if context.plannerSidecarURL == nil {
                Text("Checklist history is unavailable while Anchor is using a temporary planner.")
                    .font(.subheadline)
                    .foregroundStyle(theme.textSecondary)
            } else if let checklist {
                let history = checklist.history(in: DateInterval(start: periodStart, end: max(periodStart, clock.date)))
                VStack(alignment: .leading, spacing: Space.lg) {
                    ChecklistActivityChart(history: history, now: clock.date, dayCount: chartDays, onOpenDetails: onOpenDetails)
                    if textStorageUnavailable {
                        Text("Checklist history is missing text answers because their storage couldn’t be opened.")
                            .font(.footnote)
                            .foregroundStyle(theme.caution)
                    }
                    if onOpenDetails == nil {
                        summary(checklist, now: clock.date)
                        datedHistory(history)
                    }
                }
            } else if loadFailed {
                Label("Couldn’t open checklist history.", systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(theme.caution)
            }
        }
        .accessibilityIdentifier("anchor.analysis.checklist")
        .onAppear(perform: reload)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reload() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dailyChecklistChanged)) { _ in reload() }
    }

    private static let numberFormat = FloatingPointFormatStyle<Double>.number.precision(.significantDigits(1...8))

    private struct SummaryRow: Identifiable {
        let title: String
        let week: String
        let month: String
        var id: String { title.lowercased() }
    }

    @ViewBuilder
    private func summary(_ checklist: DailyChecklist, now: Date) -> some View {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let week = checklist.history(in: DateInterval(start: calendar.date(byAdding: .day, value: -6, to: today) ?? today, end: now))
        let month = checklist.history(in: DateInterval(start: calendar.date(byAdding: .day, value: -29, to: today) ?? today, end: now))
        let weeklyNumbers = Dictionary(uniqueKeysWithValues: week.numbers.map { ($0.id, $0.average) })
        let monthlyNumbers = Dictionary(uniqueKeysWithValues: month.numbers.map { ($0.id, $0.average) })
        let weeklyChecks = Dictionary(uniqueKeysWithValues: week.itemTotals.map { ($0.id, $0.count) })
        let monthlyChecks = Dictionary(uniqueKeysWithValues: month.itemTotals.map { ($0.id, $0.count) })

        let numbers = Self.summaryTitles(checklist, kind: .number, recent: month.numbers.map(\.title)).map { title in
            let key = title.lowercased()
            return SummaryRow(
                title: title,
                week: weeklyNumbers[key]?.formatted(Self.numberFormat) ?? "—",
                month: monthlyNumbers[key]?.formatted(Self.numberFormat) ?? "—"
            )
        }
        let checks = Self.summaryTitles(checklist, kind: .checkbox, recent: month.itemTotals.map(\.title)).map { title in
            let key = title.lowercased()
            return SummaryRow(
                title: title,
                week: (weeklyChecks[key] ?? 0).formatted(),
                month: (monthlyChecks[key] ?? 0).formatted()
            )
        }

        if !numbers.isEmpty || !checks.isEmpty {
            Card {
                VStack(alignment: .leading, spacing: Space.sm) {
                    summaryLine("Checklist summary", week: "7 days", month: "30 days", header: true)
                    if !numbers.isEmpty {
                        summarySection("Average per reading", rows: numbers)
                    }
                    if !checks.isEmpty {
                        summarySection("Days checked", rows: checks)
                    }
                }
            }
        }
    }

    private static func summaryTitles(_ checklist: DailyChecklist, kind: DailyChecklist.Item.Kind, recent: [String]) -> [String] {
        var seen: Set<String> = []
        return (checklist.items.filter { $0.kind == kind }.map(\.title) + recent)
            .filter { seen.insert($0.lowercased()).inserted }
    }

    private func summarySection(_ title: String, rows: [SummaryRow]) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Divider()
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(theme.textSecondary)
                .accessibilityAddTraits(.isHeader)
            ForEach(rows) { row in
                summaryLine(row.title, week: row.week, month: row.month)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(row.title)
                    .accessibilityValue("\(row.week == "—" ? "No readings" : row.week) in the last 7 days, \(row.month == "—" ? "no readings" : row.month) in the last 30 days")
            }
        }
    }

    private func summaryLine(_ title: String, week: String, month: String, header: Bool = false) -> some View {
        HStack(spacing: Space.xs) {
            Text(title)
                .font(header ? .headline : .subheadline)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(week).modifier(SummaryValue(header: header))
            Text(month).modifier(SummaryValue(header: header))
        }
    }

    private struct SummaryValue: ViewModifier {
        @Environment(\.anchorTheme) private var theme
        let header: Bool

        func body(content: Content) -> some View {
            content
                .font(header ? .caption.weight(.medium) : .subheadline.weight(.medium).monospacedDigit())
                .foregroundStyle(header ? theme.textSecondary : theme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(width: 64, alignment: .trailing)
        }
    }

    private func datedHistory(_ history: DailyChecklist.History) -> some View {
        LazyVStack(alignment: .leading, spacing: Space.xs) {
            Text("Logged history").font(.headline).accessibilityAddTraits(.isHeader)
            if history.days.isEmpty {
                Text("No checklist entries in the selected period.")
                    .font(.subheadline)
                    .foregroundStyle(theme.textSecondary)
            }
            ForEach(history.days) { day in
                Card {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        Text(day.date, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day().year())
                            .font(.subheadline.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        ForEach(day.items) { item in
                            if let text = item.text {
                                VStack(alignment: .leading, spacing: Space.xxs) {
                                    Text(item.title).font(.subheadline.weight(.medium))
                                    Text(text)
                                        .font(.subheadline)
                                        .foregroundStyle(theme.textSecondary)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityElement(children: .combine)
                            } else {
                                HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                                    Text(item.title)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    if let number = item.number {
                                        Text(number, format: Self.numberFormat).monospacedDigit()
                                    } else {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(theme.positive)
                                            .accessibilityLabel("Checked")
                                    }
                                }
                                .font(.subheadline)
                                .foregroundStyle(theme.textSecondary)
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                }
            }
        }
    }

    private func reload() {
        guard let url = context.plannerSidecarURL else { return }
        do {
            let store = DailyChecklistStore(storeURL: url)
            #if os(macOS)
            let available = try AnchorDiagnostics.shared.measure(.checklistAnalysisLoad) { try store.loadAvailable() }
            #else
            let available = try store.loadAvailable()
            #endif
            checklist = available.checklist
            textStorageUnavailable = available.textStorage != .available
            loadFailed = false
        } catch {
            checklist = nil
            loadFailed = true
        }
    }
}

private struct ChecklistActivityChart: View {
    @Environment(\.anchorTheme) private var theme
    let history: DailyChecklist.History
    let now: Date
    let dayCount: Int
    let onOpenDetails: (() -> Void)?

    private struct Point: Identifiable {
        let id: String
        let date: Date
        let count: Int
    }

    var body: some View {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let counts = Dictionary(uniqueKeysWithValues: history.days.map { (DailyChecklist.dateKey(for: $0.date), $0.items.count) })
        let points = ((1 - dayCount)...0).compactMap { offset -> Point? in
            guard let date = calendar.date(byAdding: .day, value: offset, to: today) else { return nil }
            let key = DailyChecklist.dateKey(for: date)
            return Point(id: key, date: date, count: counts[key, default: 0])
        }
        let total = points.reduce(0) { $0 + $1.count }
        let maxCount = max(2, points.map(\.count).max() ?? 0)
        let dates = Dictionary(uniqueKeysWithValues: points.map { ($0.id, $0.date) })
        let ticks = points.enumerated().compactMap { index, point in
            dayCount == 7 || (index > 0 && index.isMultiple(of: 5)) ? point.id : nil
        }

        Card {
            VStack(alignment: .leading, spacing: Space.sm) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text("Checklist activity").font(.headline)
                        Text(total == 1 ? "1 entry in the last \(dayCount) days" : "\(total) entries in the last \(dayCount) days")
                            .font(.subheadline)
                            .foregroundStyle(theme.textSecondary)
                    }
                    Spacer()
                    if let onOpenDetails {
                        Button("History", action: onOpenDetails)
                            .buttonStyle(.plain)
                            .font(.subheadline.weight(.semibold))
                            .accessibilityLabel("Checklist history")
                    }
                }
                Chart(points) { point in
                    BarMark(x: .value("Day", point.id), y: .value("Entries", point.count))
                        .foregroundStyle(theme.positive)
                        .cornerRadius(3)
                        .accessibilityLabel(point.date.formatted(.dateTime.weekday(.wide).day().month()))
                        .accessibilityValue(String(point.count))
                }
                .chartXAxis {
                    AxisMarks(values: ticks) { value in
                        if let key = value.as(String.self), let date = dates[key] {
                            AxisValueLabel {
                                if dayCount == 7 {
                                    Text(date, format: .dateTime.weekday(.abbreviated))
                                } else {
                                    Text(date, format: .dateTime.month(.abbreviated).day())
                                }
                            }
                        }
                    }
                }
                .chartYScale(domain: 0...maxCount)
                .chartYAxis {
                    AxisMarks(position: .leading, values: [0, maxCount]) {
                        AxisGridLine().foregroundStyle(theme.hairline)
                        AxisValueLabel()
                    }
                }
                .frame(height: 100)
                .accessibilityLabel("Checklist entries over the last \(dayCount) days")
            }
        }
    }
}
#endif
