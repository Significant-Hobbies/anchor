#if !os(watchOS)
import AnchorCore
import SwiftData
import SwiftUI

struct ChecklistInsightsView: View {
    @Environment(\.anchorTheme) private var theme
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase

    let periodStart: Date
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
                if history.days.isEmpty {
                    Text("No checklist completions in this period.")
                        .font(.subheadline)
                        .foregroundStyle(theme.textSecondary)
                } else {
                    content(history)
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
            Card {
                HStack(alignment: .top, spacing: Space.xl) {
                    metric("Completions", count: history.completions)
                    metric("Days with checks", count: history.days.count)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            VStack(alignment: .leading, spacing: Space.sm) {
                Text("By item").font(.headline)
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

            LazyVStack(alignment: .leading, spacing: Space.md) {
                Text("History").font(.headline)
                ForEach(history.days) { day in
                    VStack(alignment: .leading, spacing: Space.xs) {
                        Text(day.date, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day().year())
                            .font(.subheadline.weight(.semibold))
                        ForEach(day.items) { item in
                            Label(item.title, systemImage: "checkmark")
                                .labelStyle(.titleAndIcon)
                                .font(.subheadline)
                                .foregroundStyle(theme.textSecondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, Space.xs)
                    .overlay(alignment: .top) { Divider() }
                }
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
            checklist = try DailyChecklistStore(storeURL: url).load()
            loadFailed = false
        } catch {
            checklist = nil
            loadFailed = true
        }
    }
}
#endif
