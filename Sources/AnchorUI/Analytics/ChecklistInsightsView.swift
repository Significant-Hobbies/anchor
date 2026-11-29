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
    var chartDays = 7
    var onOpenDetails: (() -> Void)? = nil
    @State private var checklist: DailyChecklist?
    @State private var loadFailed = false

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
                    if onOpenDetails == nil {
                        if history.days.isEmpty {
                            Text("No checklist entries in the selected period.")
                                .font(.subheadline)
                                .foregroundStyle(theme.textSecondary)
                        } else {
                            content(history)
                        }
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

    private func content(_ history: DailyChecklist.History) -> some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            if !history.itemTotals.isEmpty {
                Card {
                    HStack(alignment: .top, spacing: Space.xl) {
                        metric("Completions", count: history.completions)
                        metric("Days with checks", count: history.daysWithChecks)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if !history.numbers.isEmpty {
                VStack(alignment: .leading, spacing: Space.sm) {
                    Text("Numbers").font(.headline)
                    ForEach(history.numbers) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: Space.xxs) {
                                Text(item.title)
                                Text(item.count == 1 ? "1 reading" : "\(item.count) readings")
                                    .font(.caption)
                                    .foregroundStyle(theme.textSecondary)
                            }
                            Spacer()
                            Text("\(item.average.formatted(Self.numberFormat)) avg")
                                .monospacedDigit()
                                .foregroundStyle(theme.textSecondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }

            if !history.itemTotals.isEmpty { checks(history) }

            datedHistory(history)
        }
    }

    private static let numberFormat = FloatingPointFormatStyle<Double>.number.precision(.significantDigits(1...8))

    private func checks(_ history: DailyChecklist.History) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text("By checkbox").font(.headline)
            ForEach(history.itemTotals) { item in
                HStack {
                    Text(item.title)
                    Spacer()
                    Text(item.count, format: .number)
                        .monospacedDigit()
                        .foregroundStyle(theme.textSecondary)
                        .accessibilityLabel(item.count == 1 ? "1 completion" : "\(item.count) completions")
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func datedHistory(_ history: DailyChecklist.History) -> some View {
        LazyVStack(alignment: .leading, spacing: Space.md) {
            Text("History").font(.headline)
            ForEach(history.days) { day in
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(day.date, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day().year())
                        .font(.subheadline.weight(.semibold))
                    ForEach(day.items) { item in
                        HStack {
                            Label(item.title, systemImage: item.number == nil ? "checkmark" : "number")
                            if let number = item.number {
                                Spacer()
                                Text(number, format: Self.numberFormat).monospacedDigit()
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(theme.textSecondary)
                        .accessibilityElement(children: .combine)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, Space.xs)
                .overlay(alignment: .top) { Divider() }
            }
        }
    }

    private func metric(_ label: String, count: Int) -> some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            Text(label).font(.caption).foregroundStyle(theme.textSecondary)
            Text(count, format: .number).font(.title2.weight(.semibold)).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private func reload() {
        guard let url = context.plannerSidecarURL else { return }
        do {
            let store = DailyChecklistStore(storeURL: url)
            #if os(macOS)
            checklist = try AnchorDiagnostics.shared.measure(.checklistAnalysisLoad) { try store.load() }
            #else
            checklist = try store.load()
            #endif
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
            dayCount == 7 || index % 5 == 0 || index == points.count - 1 ? point.id : nil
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
