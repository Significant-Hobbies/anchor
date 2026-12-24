#if !os(watchOS)
import AnchorCore
import SwiftUI

struct DriftView: View {
    @Environment(\.anchorTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @State private var available: CGFloat = 0
    let report: ScheduleDrift
    let range: String
    @Environment(\.modelContext) private var context
    var inferred: [UUID: UUID] = [:]
    var rejected: [UUID: UUID] = [:]
    @State private var correctionFailed = false
    @State private var selectedDay: Date?
    @State private var detail: ScheduleDrift.Row?

    private var days: [Date] {
        Set((report.plans + report.actuals).map { Calendar.current.startOfDay(for: $0.start) }).sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            Text("Where did my time go?").font(AnchorTypography.pageTitle)
            if let latest = days.last {
                let day = selectedDay.map { min(max($0, days[0]), latest) } ?? latest
                Card {
                    VStack(alignment: .leading, spacing: Space.md) {
                        HStack {
                            Text("Day timeline").font(AnchorTypography.sectionTitle)
                            Spacer()
                            DatePicker("Day", selection: Binding(get: { day }, set: {
                                selectedDay = Calendar.current.startOfDay(for: $0)
                            }), in: days[0]...latest, displayedComponents: .date).labelsHidden()
                        }
                        timeline(day)
                    }
                }
                HStack {
                    Text("Time by category").font(AnchorTypography.sectionTitle)
                    Spacer()
                    Text(range).foregroundStyle(theme.textSecondary)
                }
                Text(summary).font(AnchorTypography.detail)
                ScrollView(.horizontal, showsIndicators: false) {
                    Grid(alignment: .leading, horizontalSpacing: Space.md, verticalSpacing: Space.md) {
                        GridRow {
                            Text("Category").frame(minWidth: available * 0.2, alignment: .leading)
                            Text("Planned").frame(minWidth: available * 0.15, alignment: .leading)
                            Text("Actual").frame(minWidth: available * 0.15, alignment: .leading)
                            Text(available < 560 ? "Change" : "Duration change").frame(minWidth: available * 0.15, alignment: .leading)
                            Text(available < 560 ? "Start shift" : "Median start shift")
                        }.font(AnchorTypography.label).foregroundStyle(theme.textSecondary)
                        ForEach(report.rows) { row in
                            GridRow {
                                Button { detail = row } label: {
                                    HStack {
                                        Circle().fill(color(row.id)).frame(width: 9, height: 9)
                                        Text(row.id).fontWeight(.medium)
                                        Image(systemName: "chevron.right").font(.caption2)
                                    }
                                }.buttonStyle(.plain)
                                Text(duration(row.planned))
                                Text(duration(row.recorded))
                                Text(delta(row)).foregroundStyle(color(row.id))
                                Text(start(row.starts))
                            }
                        }
                    }.monospacedDigit().fixedSize(horizontal: false, vertical: true)
                        .frame(minWidth: available, alignment: .leading)
                }
                Text("Start shift is the median. Categories can overlap.")
                    .font(.caption).foregroundStyle(theme.textSecondary)
            } else {
                Text("Finished plans and recorded time will appear here.").foregroundStyle(theme.textSecondary)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
        .sheet(item: $detail) { row in
            NavigationStack {
                List {
                    if row.missing > 0 { Text("\(row.missing) without a time record") }
                    if row.added > 0 { Text("\(duration(row.added)) unplanned") }
                    if row.recovered > 0 { Text("\(duration(row.recovered)) of planned time happened after its slot") }
                    entries("Planned", row.plans)
                    entries("Recorded", row.actuals)
                }
                .navigationTitle(row.id)
                .alert("Couldn’t save this match", isPresented: $correctionFailed) {
                    Button("OK", role: .cancel) {}
                }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { detail = nil } }
                }
            }
            #if os(macOS)
            .frame(minWidth: 430, minHeight: 400)
            #endif
        }
    }

    private func entries(_ label: String, _ items: [DayLedgerEntry]) -> some View {
        Section(label) {
            ForEach(items) { entry in
                VStack(alignment: .leading) {
                    Text(entry.title)
                    Text(entry.start.formatted(date: .abbreviated, time: .shortened) + " – " +
                         entry.end.formatted(date: .omitted, time: .shortened)).font(.caption)
                    if label == "Recorded", let log = inferred[entry.id] {
                        Text("Matched by title and time").font(.caption).foregroundStyle(theme.textSecondary)
                        Button("Not a match") { correct(DriftMatch(plan: entry.id, log: log), exclude: true) }
                            .buttonStyle(.borderless)
                    } else if label == "Recorded", let plan = rejected[entry.id] {
                        Button("Restore match") { correct(DriftMatch(plan: plan, log: entry.id), exclude: false) }
                            .buttonStyle(.borderless)
                    }
                    GoalBadge(entry.title)
                }
            }
        }
    }

    private func correct(_ pair: DriftMatch, exclude: Bool) {
        do {
            try pair.setExcluded(exclude, in: context.container)
            detail = nil
        } catch { correctionFailed = true }
    }

    private func color(_ category: String) -> Color {
        switch category {
        case "Study": scheme == .dark ? Pillar.learning.chartColor : .purple
        case "Career": scheme == .dark ? Pillar.pay.chartColor : theme.accent
        default: (ActivityCategory(rawValue: category.lowercased()) ?? .other).calendarTint(in: theme)
        }
    }

    private func duration(_ seconds: Double) -> String {
        seconds == 0 ? "—" : Format.duration(seconds)
    }

    private func delta(_ row: ScheduleDrift.Row) -> String {
        guard let change = row.delta else {
            if row.missing > 0 { return "\(row.missing) missing" }
            return row.added == row.recorded ? "New" : "Moved in"
        }
        if abs(change) < 60 { return "Same" }
        return (change > 0 ? "+" : "−") + duration(abs(change))
    }

    private func start(_ shifts: [Double]) -> String {
        let sorted = shifts.sorted()
        guard !sorted.isEmpty else { return "—" }
        let value = (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
        if abs(value) < 60 { return "On time" }
        return duration(abs(value)) + (value > 0 ? " late" : " early")
    }

    private var summary: String {
        var messages: [String] = []
        if let row = report.rows.min(by: { ($0.delta ?? 0) < ($1.delta ?? 0) }), let d = row.delta, d <= -60 {
            messages.append("\(row.id) took \(duration(-d)) less than planned.")
        }
        if messages.isEmpty, let row = report.rows.max(by: { $0.added < $1.added }), row.added >= 60 {
            messages.append("\(duration(row.added)) of \(row.id.lowercased()) was unplanned.")
        }
        if messages.isEmpty, let row = report.rows.max(by: { ($0.delta ?? 0) < ($1.delta ?? 0) }),
           let d = row.delta, d >= 60 {
            messages.append("\(row.id) ran \(duration(d)) over plan.")
        }
        return messages.isEmpty ? "Choose a category to see its entries." : messages.joined(separator: " ")
    }

    @ViewBuilder private func timeline(_ day: Date) -> some View {
        let calendar = Calendar.current
        let end = calendar.date(byAdding: .day, value: 1, to: day) ?? day
        let plans = report.plans.filter { $0.start < end && $0.end > day }
        let actuals = report.actuals.filter { $0.start < end && $0.end > day }
        let all = plans + actuals
        if let first = all.map(\.start).min(), let last = all.map(\.end).max() {
            let start = max(day, first)
            let finish = min(end, last)
            let span = max(1, finish.timeIntervalSince(start))
            let width = max(available - 124, 180)
            let step = [15, 30, 60, 120, 180, 240, 360, 720].first {
                Double($0 * 60) * width / span >= 76
            } ?? 720
            let ticks = stride(from: 0, to: 1500, by: step).compactMap {
                calendar.date(byAdding: .minute, value: $0, to: day)
            }.filter { $0 >= start && $0 <= finish }
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: Space.xs) {
                    ZStack(alignment: .leading) {
                        ForEach(ticks.isEmpty ? [start] : ticks, id: \.self) { tick in
                            let x = tick.timeIntervalSince(start) * width / span
                            Text(tick, style: .time).frame(width: 72)
                                .offset(x: min(width - 64, x - 36))
                        }
                    }.frame(width: width, height: 18, alignment: .leading)
                        .padding(.leading, 72).font(.caption.monospacedDigit())
                    lane("Plan", plans, start, width / span)
                    lane("Actual", actuals, start, width / span)
                }
                .background(alignment: .topLeading) {
                    ForEach(ticks, id: \.self) { tick in
                        Rectangle().fill(theme.textSecondary.opacity(0.15)).frame(width: 1)
                            .padding(.top, 20).offset(x: 72 + tick.timeIntervalSince(start) * width / span)
                    }
                }.padding(.bottom, 6)
            }
        } else { Text("No finished entries on this day.") }
    }

    private func lane(_ name: String, _ entries: [DayLedgerEntry], _ start: Date, _ scale: Double) -> some View {
        var ends: [Date] = []
        let positions = entries.map { item in
            let lane = ends.firstIndex { $0 <= item.start } ?? ends.count
            if lane == ends.count { ends.append(item.end) } else { ends[lane] = item.end }
            return lane
        }
        let end = Calendar.current.dateInterval(of: .day, for: start)?.end ?? .distantFuture
        return HStack(spacing: 0) {
            Text(name).font(AnchorTypography.label).frame(width: 72, alignment: .leading)
            ZStack(alignment: .topLeading) {
                ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
                    let category = ScheduleDrift.category(entry.title)
                    let from = max(entry.start, start)
                    let size = max(1, min(end, entry.end).timeIntervalSince(from) * scale - 2)
                    let description = entry.title + ", " + entry.start.formatted(date: .omitted, time: .shortened)
                        + " – " + entry.end.formatted(date: .omitted, time: .shortened)
                    Button { detail = report.rows.first { $0.id == category } } label: {
                        Group {
                            if size > 58 {
                                Text(category).lineLimit(1).minimumScaleFactor(0.8)
                            } else if size > 17 {
                                Image(systemName: category == "Study" ? "book" :
                                      ActivityCategory.suggestion(for: entry.title).calendarSymbol(for: entry.title))
                                    .resizable().scaledToFit().frame(width: 15, height: 14)
                            } else {
                                Color.clear
                            }
                        }.font(.caption.weight(.semibold))
                            .frame(width: size, height: 38).foregroundStyle(color(category))
                            .background(color(category).opacity(0.2), in: .rect(cornerRadius: 6))
                    }.buttonStyle(.plain).help(description).accessibilityLabel(description)
                    .offset(x: from.timeIntervalSince(start) * scale, y: Double(positions[index]) * 40)
                }
            }.frame(height: Double(max(1, ends.count)) * 40, alignment: .topLeading)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif
