#if !os(watchOS)
import AnchorCore
import CoreData
import SwiftData
import SwiftUI

enum ActivityHistoryScope: String, CaseIterable, Identifiable {
    case all, threeThings, checklist, schedule, focus

    var id: Self { self }

    var label: String {
        switch self {
        case .all: "All activity"
        case .threeThings: "Three Things"
        case .checklist: "Checklist"
        case .schedule: "Schedule"
        case .focus: "Focus and interruptions"
        }
    }

    func includes(_ day: ActivityHistoryDay) -> Bool {
        switch self {
        case .all: true
        case .threeThings: day.threeThings != nil
        case .checklist: day.checklist != nil
        case .schedule: day.hasSchedule
        case .focus: day.hasFocus
        }
    }
}

struct ActivityHistoryView: View {
    @Environment(\.anchorTheme) private var theme
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Query(sort: \Distraction.capturedAt) private var interruptions: [Distraction]

    @Binding var scope: ActivityHistoryScope
    let periodStart: Date
    let priorities: [ThreeThingsHistoryDay]?
    let prioritiesNotice: String?
    let plans: [PlanBlockRecord]
    let actuals: [DayLedgerEntry]
    let changes: [DivergenceRecord]
    let sessions: [SessionRecord]

    @State private var checklist: DailyChecklist?
    @State private var checklistNotice: String?
    @State private var expandedDay: Date?

    var body: some View {
        let now = Date()
        let period = DateInterval(start: min(periodStart, now), end: now)
        let history = ActivityHistory(
            period: period,
            priorities: priorities ?? [],
            checklist: checklist?.history(in: period).days ?? [],
            plans: plans,
            actuals: actuals,
            changes: changes,
            sessions: sessions,
            interruptions: interruptions.lazy.filter { $0.capturedAt >= period.start }.map { $0.snapshot() }
        )
        let days = history.days.filter(scope.includes)

        LazyVStack(alignment: .leading, spacing: Space.sm) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    historyTitle.fixedSize()
                    Spacer()
                    scopePicker.fixedSize()
                }
                VStack(alignment: .leading, spacing: Space.xs) {
                    historyTitle
                    scopePicker
                }
            }

            if let prioritiesNotice, scope == .all || scope == .threeThings {
                note(prioritiesNotice)
            }
            if let checklistNotice, scope == .all || scope == .checklist {
                note(checklistNotice)
            }

            if days.isEmpty && isLoading {
                ProgressView().accessibilityLabel("Loading activity history")
            } else if days.isEmpty {
                Card {
                    PlannerHint(symbol: "calendar.badge.clock", title: "No saved activity in this period.",
                                detail: "Try a longer date range or choose a different activity.")
                }
            }

            ForEach(days) { day in
                historyCard(day)
            }
        }
        .accessibilityIdentifier("anchor.analysis.activity-history")
        .onAppear { if scenePhase != .background { reloadChecklist() } }
        .onChange(of: scenePhase) { previous, phase in
            if phase == .active || (previous == .background && phase == .inactive) {
                reloadChecklist()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dailyChecklistChanged)) { _ in
            if scenePhase == .active { reloadChecklist() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSPersistentStoreRemoteChange).receive(on: RunLoop.main)) { _ in
            if scenePhase == .active { reloadChecklist() }
        }
    }

    private var isLoading: Bool {
        let waitingOnPriorities = priorities == nil && prioritiesNotice == nil
        let waitingOnChecklist = checklist == nil && checklistNotice == nil
        switch scope {
        case .all: return waitingOnPriorities || waitingOnChecklist
        case .threeThings: return waitingOnPriorities
        case .checklist: return waitingOnChecklist
        case .schedule, .focus: return false
        }
    }

    private var historyTitle: some View {
        Text("Activity history").font(AnchorTypography.sectionTitle).accessibilityAddTraits(.isHeader)
    }

    private var scopePicker: some View {
        Picker("Activity", selection: $scope) {
            ForEach(ActivityHistoryScope.allCases) { item in Text(item.label).tag(item) }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .accessibilityIdentifier("anchor.analysis.history-scope")
    }

    private func historyCard(_ day: ActivityHistoryDay) -> some View {
        Card {
            DisclosureGroup(isExpanded: Binding(
                get: { expandedDay == day.id },
                set: { expandedDay = $0 ? day.id : nil }
            )) {
                VStack(alignment: .leading, spacing: Space.md) {
                    if scope == .all || scope == .threeThings, let priorities = day.threeThings {
                        priorityHistory(priorities)
                    }
                    if scope == .all || scope == .checklist, let checklist = day.checklist {
                        checklistHistory(checklist)
                    }
                    if (scope == .all || scope == .schedule) && day.hasSchedule {
                        scheduleHistory(day)
                    }
                    if (scope == .all || scope == .focus) && day.hasFocus {
                        focusHistory(day)
                    }
                }
                .padding(.top, Space.sm)
            } label: {
                HStack(spacing: Space.sm) {
                    VStack(spacing: 0) {
                        Text(day.date, format: .dateTime.month(.abbreviated))
                            .font(AnchorTypography.label)
                            .foregroundStyle(theme.textSecondary)
                        Text(day.date, format: .dateTime.day())
                            .font(.system(.title2, design: .rounded).weight(.semibold))
                    }
                    .padding(Space.xs)
                    .frame(minWidth: 54)
                    .background(theme.surfaceRaised, in: .rect(cornerRadius: Radius.md))
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Group {
                            if Calendar.current.isDateInToday(day.date) {
                                Text("Today")
                            } else if Calendar.current.isDateInYesterday(day.date) {
                                Text("Yesterday")
                            } else if Calendar.current.isDate(day.date, equalTo: .now, toGranularity: .year) {
                                Text(day.date, format: .dateTime.weekday(.wide))
                            } else {
                                Text(day.date, format: .dateTime.weekday(.wide).month().day().year())
                            }
                        }
                        .font(AnchorTypography.control)
                        Text(summary(day))
                            .font(AnchorTypography.detail)
                            .foregroundStyle(theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func summary(_ day: ActivityHistoryDay) -> String {
        var parts: [String] = []
        if scope == .all || scope == .threeThings, let priorities = day.threeThings {
            parts.append("\(priorities.completedCount) of \(priorities.things.count) priorities done")
        }
        if scope == .all || scope == .checklist, let checklist = day.checklist {
            parts.append("\(checklist.entryCount) checklist \(checklist.entryCount == 1 ? "entry" : "entries")")
        }
        if (scope == .all || scope == .schedule) && day.hasSchedule {
            if !day.plans.isEmpty { parts.append("\(day.plans.count) planned") }
            if !day.actuals.isEmpty { parts.append("\(day.actuals.count) recorded") }
            if !day.changes.isEmpty { parts.append("\(day.changes.count) plan \(day.changes.count == 1 ? "change" : "changes")") }
        }
        if (scope == .all || scope == .focus) && day.hasFocus {
            if !day.sessions.isEmpty { parts.append("\(Format.duration(day.focusedSeconds)) focused") }
            if !day.interruptions.isEmpty {
                parts.append("\(day.interruptions.count) \(day.interruptions.count == 1 ? "interruption" : "interruptions")")
            }
        }
        return parts.joined(separator: " · ")
    }

    private func priorityHistory(_ day: ThreeThingsDay) -> some View {
        items("Three Things") {
            ForEach(ThreeThingsDay.slots, id: \.self) { slot in
                if let thing = day.things[slot] {
                    HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                        Image(systemName: thing.isDone ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(thing.isDone ? theme.positive : theme.textSecondary)
                            .accessibilityHidden(true)
                        Text(thing.title).font(AnchorTypography.detail)
                        Spacer()
                        GoalBadge(thing.title, itemID: thing.id)
                        Text(thing.isDone ? "Done" : "Open").font(AnchorTypography.label)
                            .foregroundStyle(thing.isDone ? theme.positive : theme.textSecondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func checklistHistory(_ day: DailyChecklist.History.Day) -> some View {
        items("Checklist") {
            ForEach(Array(day.items.enumerated()), id: \.offset) { _, item in
                let detail = item.number?.formatted(.number.precision(.significantDigits(1...8)))
                    ?? (item.isChecked ? "Checked" : "Text")
                HStack {
                    row(item.title, detail: detail, text: item.text)
                    Spacer(minLength: 0)
                    GoalBadge(item.title, itemID: item.id)
                }
            }
        }
    }

    @ViewBuilder private func scheduleHistory(_ day: ActivityHistoryDay) -> some View {
        if !day.plans.isEmpty {
            items("Scheduled") {
                ForEach(day.plans) { plan in
                    row(plan.title, detail: "\(time(plan.plannedStart)) · \(Format.duration(Double(plan.plannedSeconds))) · \(status(plan.state))",
                        text: plan.details)
                }
            }
        }
        if !day.actuals.isEmpty {
            items("Recorded time") {
                ForEach(day.actuals) { entry in
                    row(entry.title, detail: "\(time(entry.start)) · \(Format.duration(entry.end.timeIntervalSince(entry.start)))",
                        text: entry.notes)
                }
            }
        }
        if !day.changes.isEmpty {
            items("Plan changes") {
                ForEach(day.changes) { change in
                    row(change.kind.label, detail: time(change.occurredAt), text: change.note)
                }
            }
        }
    }

    @ViewBuilder private func focusHistory(_ day: ActivityHistoryDay) -> some View {
        if !day.sessions.isEmpty {
            items("Focus sessions") {
                ForEach(day.sessions) { session in
                    let title = session.intent.isEmpty
                        ? (session.goalTitle.isEmpty ? "Focus session" : session.goalTitle) : session.intent
                    row(title, detail: [time(session.startedAt), Format.duration(session.focusedSeconds), session.endReason?.label]
                        .compactMap { $0 }.joined(separator: " · "), text: session.notes)
                }
            }
        }
        if !day.interruptions.isEmpty {
            items("Interruptions") {
                ForEach(day.interruptions) { interruption in
                    row(interruption.note.isEmpty ? "Private note unavailable" : interruption.note,
                        detail: "\(time(interruption.capturedAt)) · \(interruption.kind.label)")
                }
            }
        }
    }

    private func items<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Divider()
            Text(title).font(AnchorTypography.control).accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private func row(_ title: String, detail: String, text: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Space.md) {
                    Text(title).font(AnchorTypography.detail).fixedSize()
                    Spacer()
                    Text(detail).font(AnchorTypography.label).foregroundStyle(theme.textSecondary).fixedSize()
                }
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(title).font(AnchorTypography.detail)
                    Text(detail).font(AnchorTypography.label).foregroundStyle(theme.textSecondary)
                }
            }
            if let text, !text.isEmpty {
                Text(text).font(AnchorTypography.detail).foregroundStyle(theme.textSecondary)
                    .textSelection(.enabled)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func note(_ value: String) -> some View {
        Text(value).font(AnchorTypography.detail).foregroundStyle(theme.textSecondary)
    }

    private func time(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    private func status(_ state: PlanBlockState) -> String {
        switch state {
        case .planned: "Planned"
        case .inProgress: "In progress"
        case .completed: "Done"
        case .skipped: "Skipped"
        case .moved: "Moved"
        }
    }

    private func reloadChecklist() {
        guard let url = context.plannerSidecarURL else {
            checklistNotice = "Checklist history is unavailable in the temporary planner."
            return
        }
        do {
            let store = DailyChecklistStore(storeURL: url, container: context.plannerModelContainer)
            let loaded = try store.loadAvailable()
            checklist = loaded.checklist
            checklistNotice = loaded.textStorage == .available ? nil : "Some saved checklist text couldn’t be opened."
        } catch {
            checklistNotice = "Couldn’t refresh checklist history."
        }
    }
}
#endif
