#if !os(watchOS)
import AnchorCore
import CoreData
import SwiftData
import SwiftUI

extension Notification.Name {
    static let threeThingsChanged = Self("anchor.threeThings.changed")
}

struct TodayScreen<Focus: View>: View {
    @Environment(\.anchorTheme) private var theme
    @Environment(\.anchorWorkspaceMaxWidth) private var workspaceMaxWidth
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.anchorHostedReplicaMode) private var hostedReplica
    @Query(sort: \PlanBlock.plannedStart) private var blocks: [PlanBlock]

    @State private var checklist: DailyChecklist?
    @State private var checklistNotice: String?
    @State private var days: [String: ThreeThingsDay] = [:]
    @State private var prioritiesNotice: String?
    @State private var scheduleNotice: String?
    @State private var recorded = Set<UUID>()
    @State private var showsYesterday = false
    @State private var editor: DayEditor?

    private var calendarVisibility = CalendarBlockVisibility()
    @State private var showAllReminders = false
    @ObservedObject var coordinator: RemindersSyncCoordinator
    let enabled: Bool
    let suspended: Bool
    @Binding var drafts: [ChecklistEntryDraftKey: String]
    let previews: [GoogleCalendarEvent]
    let imported: Set<UUID>
    let onSync: () -> Void
    let onConnect: () -> Void
    let onOpenSchedule: () -> Void
    let openHabits: (() -> Void)?
    @ViewBuilder let focus: () -> Focus

    init(coordinator: RemindersSyncCoordinator, enabled: Bool, suspended: Bool = false,
         drafts: Binding<[ChecklistEntryDraftKey: String]>, previews: [GoogleCalendarEvent] = [],
         imported: Set<UUID> = [], onSync: @escaping () -> Void, onConnect: @escaping () -> Void,
         onOpenSchedule: @escaping () -> Void, openHabits: (() -> Void)? = nil,
         @ViewBuilder focus: @escaping () -> Focus) {
        self.coordinator = coordinator
        self.enabled = enabled
        self.suspended = suspended
        _drafts = drafts
        self.previews = previews
        self.imported = imported
        self.onSync = onSync
        self.onConnect = onConnect
        self.onOpenSchedule = onOpenSchedule
        self.openHabits = openHabits
        self.focus = focus
    }

    private enum ChecklistMode: String, Identifiable {
        case edit, log
        var id: String { rawValue }
    }
    @State private var checklistMode: ChecklistMode?
    private var reminders: [SyncedReminder] { coordinator.openItems }

    var body: some View {
        TimelineView(.everyMinute) { clock in
            let dates = BriefDates(clock.date)
            GeometryReader { viewport in
                let wide = viewport.size.width >= 700 && !typeSize.isAccessibilitySize
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.md) {
                        heading(dates.today)
                        focus()
                        nextBlock(at: clock.date)
                        if wide {
                            HStack(alignment: .top, spacing: Space.md) {
                                VStack(spacing: Space.md) {
                                    threeThings(dates.todayKey)
                                    adjacentDays(dates)
                                }
                                .frame(maxWidth: .infinity)
                                VStack(spacing: Space.md) {
                                    checklistCard(dates.todayKey)
                                    remindersCard
                                }
                                .frame(maxWidth: .infinity)
                            }
                        } else {
                            threeThings(dates.todayKey)
                            checklistCard(dates.todayKey)
                            adjacentDays(dates)
                            remindersCard
                        }
                    }
                    .padding(.horizontal, wide ? Space.lg : Space.md)
                    .padding(.vertical, Space.md)
                    .frame(maxWidth: workspaceMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
            }
            .task(id: dates.todayKey) {
                if scenePhase == .active { refresh() }
            }
        }
        .background(theme.canvas)
        .foregroundStyle(theme.textPrimary)
        .accessibilityIdentifier("anchor.day-brief")
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dailyChecklistChanged)) { _ in
            if scenePhase == .active { loadChecklist() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .threeThingsChanged)) { _ in
            if scenePhase == .active { loadPriorities() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .actualEntriesChanged)) { _ in
            if scenePhase == .active { loadRecordedSchedule() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSPersistentStoreRemoteChange).receive(on: RunLoop.main)) { _ in
            guard scenePhase == .active else { return }
            loadChecklist()
            loadPriorities()
            loadRecordedSchedule()
        }
        .sheet(item: $checklistMode, onDismiss: loadChecklist) { mode in
            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    Button("Close", systemImage: "xmark.circle.fill") { checklistMode = nil }
                        .labelStyle(.iconOnly).buttonStyle(.plain).font(.title2)
                        .keyboardShortcut(.cancelAction)
                }.padding(.horizontal, Space.md).padding(.top, Space.sm)
                DailyChecklistScreen(textDrafts: $drafts, openHabits: openHabits.map { open in
                    { checklistMode = nil; open() }
                }, startsEditing: mode == .edit)
            }
            .background(theme.canvas)
            .anchorTheme()
            #if os(macOS)
            .frame(minWidth: 540, idealWidth: 740, minHeight: 420, idealHeight: 560)
            #endif
        }
        .sheet(item: $editor) { editor in
            ThreeThingsEditor(editor: editor) { titles, baseline in
                guard let store = threeThingsStore else { throw CocoaError(.fileWriteUnknown) }
                let dates = BriefDates(Date())
                guard [dates.todayKey, dates.tomorrowKey].contains(baseline.dateKey) else { throw DayEditError.dayPassed }
                do {
                    days[baseline.dateKey] = try store.saveTitles(titles, from: baseline)
                    prioritiesNotice = nil
                    NotificationCenter.default.post(name: .threeThingsChanged, object: nil)
                } catch {
                    loadPriorities()
                    throw error
                }
            } reload: {
                guard let store = threeThingsStore,
                      let latest = try store.load(days: [editor.day.dateKey])[editor.day.dateKey]
                else { throw CocoaError(.fileReadUnknown) }
                days[latest.dateKey] = latest
                return latest
            }
            .anchorTheme()
            #if os(iOS)
            .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
            #endif
        }
    }

    private func heading(_ date: Date) -> some View {
        HStack(spacing: Space.md) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                #if os(macOS)
                Text("Today").font(AnchorTypography.pageTitle).accessibilityAddTraits(.isHeader)
                #endif
                Text(date, format: .dateTime.weekday(.wide).month(.wide).day())
                    .font(AnchorTypography.detail)
                    .foregroundStyle(theme.textSecondary)
            }
            Spacer(minLength: 0)
            if !typeSize.isAccessibilitySize {
                Image("TodayDoodle").resizable().scaledToFit()
                    .frame(maxWidth: 142, maxHeight: 68)
                    .accessibilityHidden(true)
            }
        }
    }

    private func adjacentDays(_ dates: BriefDates) -> some View {
        Card {
            VStack(alignment: .leading, spacing: Space.md) {
                yesterday(dates.yesterdayKey)
                Divider()
                tomorrow(dates.tomorrowKey)
            }
        }
    }

    private func nextBlock(at now: Date) -> some View {
        let plans = calendarVisibility.filter(blocks).filter { !$0.isUnplannedTimeLog }
        let local = CalendarBlockVisibility.previews(previews, excluding: calendarVisibility.removedKeys)
        let extra = CalendarBlockVisibility.additional(local, alongside: plans, imported: imported)
        let todaysBlocks = (plans + extra).filter {
            $0.plannedStart > now && Calendar.current.isDate($0.plannedStart, inSameDayAs: now)
        }
        let next = ScheduledFocusResolver().nextAppointment(
            from: todaysBlocks.map { $0.snapshot() }, recorded: recorded, now: now
        )

        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: Space.md) {
                upcomingTitle(next)
                Spacer(minLength: Space.sm)
                upcomingActions(next)
            }
            compactUpcoming(next)
        }
        .padding(Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(theme.onAccent)
        .background(theme.accent, in: .rect(cornerRadius: Radius.lg))
        .accessibilityElement(children: .contain)
    }

    private func compactUpcoming(_ block: PlanBlockRecord?) -> some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    nextHeading
                    Spacer(minLength: Space.xs)
                    if let block { timeLabel(block) }
                }
                VStack(alignment: .leading, spacing: Space.xxs) {
                    nextHeading
                    if let block { timeLabel(block) }
                }
            }
            Text(block?.title ?? scheduleNotice ?? "Nothing else scheduled today")
                .font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    if let block { blockMetadata(block) }
                    Spacer(minLength: Space.xs)
                    openScheduleButton
                }
                VStack(alignment: .leading, spacing: Space.xxs) {
                    if let block { blockMetadata(block) }
                    openScheduleButton
                }
            }
        }
    }

    private var nextHeading: some View {
        Text("Up next").font(AnchorTypography.label).accessibilityAddTraits(.isHeader)
    }

    private func timeLabel(_ block: PlanBlockRecord) -> some View {
        Text(block.plannedStart, format: .dateTime.hour().minute())
            .font(.title3.weight(.semibold).monospacedDigit())
            .fixedSize()
    }

    private func blockMetadata(_ block: PlanBlockRecord) -> some View {
        Text("\(Format.duration(Double(block.plannedSeconds))) · \(block.kind.label)")
            .font(AnchorTypography.label)
    }

    private func upcomingTitle(_ block: PlanBlockRecord?) -> some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            nextHeading
            if let block {
                Text(block.title).font(.title2.weight(.semibold))
                GoalBadge(block.title)
                blockMetadata(block)
            } else {
                Text(scheduleNotice ?? "Nothing else scheduled today").font(.title3.weight(.semibold))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func upcomingActions(_ block: PlanBlockRecord?) -> some View {
        VStack(alignment: .trailing, spacing: Space.xxs) {
            if let block { timeLabel(block) }
            openScheduleButton
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var openScheduleButton: some View {
        Button(action: onOpenSchedule) {
            Label("Open Schedule", systemImage: "calendar")
                .font(AnchorTypography.control)
                .padding(.horizontal, Space.sm)
                #if os(iOS)
                .frame(minHeight: 44)
                #else
                .frame(minHeight: 34)
                #endif
                .background(theme.onAccent.opacity(0.08), in: Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(theme.onAccent)
        .accessibilityIdentifier("anchor.day-brief.open-schedule")
    }

    private func threeThings(_ key: String) -> some View {
        Card {
            VStack(alignment: .leading, spacing: Space.xs) {
                sectionTitle("Three Things", progress: days[key].map { "\($0.completedCount) of 3 done" })
                if let day = days[key] {
                    HStack(spacing: Space.xxs) {
                        ForEach(ThreeThingsDay.slots, id: \.self) { slot in
                            let thing = day.things[slot]
                            Capsule()
                                .fill(thing?.isDone == true ? theme.positive : theme.surfaceRaised)
                                .overlay { Capsule().strokeBorder(theme.hairline) }
                                .frame(height: 5)
                        }
                    }
                    .accessibilityHidden(true)
                    .padding(.vertical, Space.xxs)
                    ForEach(ThreeThingsDay.slots, id: \.self) { slot in
                        if slot > 0 { Divider() }
                        if let thing = day.things[slot] {
                            HStack(spacing: Space.xs) {
                                Button {
                                    setDone(!thing.isDone, slot: slot, thing: thing, day: key)
                                } label: {
                                    statusRow(thing.title, symbol: thing.isDone ? "checkmark.circle.fill" : "circle", dimmed: thing.isDone)
                                }
                                .buttonStyle(.plain)
                                .accessibilityValue(thing.isDone ? "Done" : "Open")
                                .accessibilityIdentifier("anchor.three-things.toggle.\(slot)")
                                GoalItemMenu(title: thing.title, itemID: thing.id)
                            }
                        } else {
                            Button {
                                editor = DayEditor(day: day, label: "Today", initialSlot: slot)
                            } label: {
                                statusRow("Add priority \(slot + 1)", symbol: "plus.circle", placeholder: true)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Add thing \(slot + 1)")
                        }
                    }
                    Button(day.things.isEmpty ? "Set today’s Three Things" : "Edit today") {
                        editor = DayEditor(day: day, label: "Today", initialSlot: 0)
                    }
                    .buttonStyle(BriefAction())
                    .accessibilityIdentifier("anchor.three-things.edit-today")
                }
                if let prioritiesNotice {
                    Text(prioritiesNotice).font(AnchorTypography.detail).foregroundStyle(theme.textSecondary)
                } else if days[key] == nil {
                    ProgressView().accessibilityLabel("Loading Three Things")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var remindersCard: some View {
        Card {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack {
                    sectionTitle("Apple Reminders", progress: nil)
                    Spacer(minLength: 0)
                    Button(enabled ? "Sync" : "Connect", systemImage: "arrow.clockwise",
                           action: enabled ? onSync : onConnect)
                        .disabled(suspended || coordinator.isRefreshing)
                        .help("Pull from Apple Reminders")
                }
                if enabled, let status = coordinator.isRefreshing ? "Syncing…" : coordinator.status {
                    Text(status).font(.caption).foregroundStyle(theme.textSecondary)
                }
                ForEach(reminders.prefix(showAllReminders ? reminders.count : 3)) { item in
                    if item.id != reminders.first?.id { Divider() }
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text(item.title.isEmpty ? "Untitled reminder" : item.title)
                            .font(AnchorTypography.detail)
                            .fixedSize(horizontal: false, vertical: true)
                        if let due = item.dueDate {
                            Text(due.formatted(date: .abbreviated, time: item.hasTime ? .shortened : .omitted))
                                .font(.caption)
                                .foregroundStyle(theme.textSecondary)
                        }
                    }
                    .padding(.vertical, Space.xxs)
                    .accessibilityElement(children: .combine)
                }
                if reminders.count > 3 {
                    Button(showAllReminders ? "Show less" : "Show all \(reminders.count)") {
                        showAllReminders.toggle()
                    }
                    .buttonStyle(BriefAction(symbol: showAllReminders ? "chevron.up" : "chevron.down"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func checklistCard(_ key: String) -> some View {
        Card {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack {
                    sectionTitle("Checklist", progress: checklist.flatMap { loaded in
                        guard !loaded.items.isEmpty else { return nil }
                        let count = loaded.items.count { $0.isLogged(on: key) }
                        let status = loaded.items.allSatisfy { $0.kind == .checkbox } ? "done" : "logged"
                        return "\(count) of \(loaded.items.count) \(status)"
                    })
                    Button("Edit checklist", systemImage: "pencil") { checklistMode = .edit }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .contentShape(Rectangle())
                        .help("Edit checklist")
                        .accessibilityIdentifier("anchor.day-brief.open-checklist")
                }
                if let checklist {
                    if checklist.items.isEmpty {
                        PlannerHint(symbol: "checklist", title: "No checklist items yet.",
                                    detail: "Add a daily task or a number to track, like hours slept.")
                    }
                    ForEach(checklist.items) { item in
                        if item.id != checklist.items.first?.id { Divider() }
                        let logged = item.isLogged(on: key)
                        HStack(spacing: Space.xs) {
                            if item.kind == .checkbox {
                                Button {
                                    setChecked(!logged, item: item.id, day: key)
                                } label: {
                                    statusRow(item.title, symbol: logged ? "checkmark.square.fill" : "square", dimmed: logged)
                                }
                                .buttonStyle(.plain)
                                .accessibilityValue(logged ? "Done" : "Open")
                            } else {
                                Button { checklistMode = .log } label: {
                                    statusRow(item.title, symbol: item.kind == .number ? "number" : "text.alignleft",
                                              detail: logged ? "Logged" : "Open")
                                }
                                .buttonStyle(.plain)
                            }
                            GoalItemMenu(title: item.title, itemID: item.id)
                        }
                    }
                }
                if let checklistNotice {
                    Text(checklistNotice).font(AnchorTypography.detail).foregroundStyle(theme.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
    }

    private func yesterday(_ key: String) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            let day = days[key]
            sectionTitle("Yesterday", progress: day.flatMap { $0.things.isEmpty ? nil : "\($0.completedCount) of 3 done" })
            if let day, !day.things.isEmpty {
                DisclosureGroup("See yesterday’s Three Things", isExpanded: $showsYesterday) {
                    ForEach(ThreeThingsDay.slots, id: \.self) { slot in
                        if let thing = day.things[slot] {
                            HStack(spacing: Space.xs) {
                                statusRow(thing.title, symbol: thing.isDone ? "checkmark.circle.fill" : "circle",
                                          dimmed: thing.isDone, detail: thing.isDone ? "Done" : "Open")
                                    .accessibilityElement(children: .combine)
                                GoalItemMenu(title: thing.title, itemID: thing.id)
                            }
                        }
                    }
                }
                .font(AnchorTypography.detail)
                .foregroundStyle(theme.textSecondary)
                .accessibilityIdentifier("anchor.three-things.yesterday")
            } else if day != nil || prioritiesNotice != nil {
                Text(day == nil ? "Yesterday’s priorities are unavailable." : "No Three Things set yesterday.")
                    .font(AnchorTypography.detail).foregroundStyle(theme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private func tomorrow(_ key: String) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            let day = days[key]
            sectionTitle("Tomorrow", progress: day.map { "\($0.things.count) of 3 set" })
            if let day {
                ForEach(ThreeThingsDay.slots, id: \.self) { slot in
                    if let thing = day.things[slot] {
                        HStack(spacing: Space.xs) {
                            Label(thing.title, systemImage: "\(slot + 1).circle")
                                .font(AnchorTypography.detail).foregroundStyle(theme.textSecondary)
                            Spacer(minLength: 0)
                            GoalItemMenu(title: thing.title, itemID: thing.id)
                        }
                    }
                }
                Button("Plan tomorrow") { editor = DayEditor(day: day, label: "Tomorrow", initialSlot: 0) }
                    .buttonStyle(BriefAction())
                    .accessibilityIdentifier("anchor.three-things.edit-tomorrow")
            } else if prioritiesNotice != nil {
                Text("Tomorrow’s priorities are unavailable.").font(AnchorTypography.detail).foregroundStyle(theme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private func sectionTitle(_ title: String, progress: String?) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(AnchorTypography.sectionTitle).accessibilityAddTraits(.isHeader).fixedSize()
                Spacer(minLength: Space.xs)
                if let progress { progressLabel(progress) }
            }
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(title).font(AnchorTypography.sectionTitle).accessibilityAddTraits(.isHeader)
                if let progress { progressLabel(progress) }
            }
        }
    }

    private struct BriefAction: ButtonStyle {
        @Environment(\.anchorTheme) private var theme
        var symbol = "pencil"
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: Space.xxs) {
                configuration.label
                Image(systemName: symbol).font(.caption.weight(.medium)).accessibilityHidden(true)
            }
            .font(AnchorTypography.control)
            .foregroundStyle(theme.textPrimary)
            .padding(.horizontal, Space.sm)
            #if os(iOS)
            .frame(minHeight: 44)
            #else
            .frame(minHeight: 36)
            #endif
            .background(configuration.isPressed ? theme.hairline : theme.surfaceRaised, in: Capsule())
            .contentShape(Capsule())
        }
    }

    private func progressLabel(_ label: String) -> some View {
        Text(label).font(AnchorTypography.label.monospacedDigit()).foregroundStyle(theme.textSecondary)
    }

    private func statusRow(_ title: String, symbol: String, dimmed: Bool = false, placeholder: Bool = false, detail: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
            Image(systemName: symbol).font(.body.weight(.medium)).frame(width: 20).accessibilityHidden(true)
                .foregroundStyle(dimmed ? theme.positive : theme.textSecondary)
            Text(title)
                .strikethrough(dimmed)
                .foregroundStyle(dimmed || placeholder ? theme.textSecondary : theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let detail { progressLabel(detail) }
        }
        .font(AnchorTypography.detail)
        #if os(iOS)
        .frame(minHeight: 44)
        #else
        .frame(minHeight: 38)
        #endif
        .contentShape(Rectangle())
    }

    private var checklistStore: DailyChecklistStore? {
        context.plannerSidecarURL.map { DailyChecklistStore(storeURL: $0, container: context.plannerModelContainer) }
    }

    private var threeThingsStore: ThreeThingsStore? {
        guard context.plannerModelContainer != nil || DemoData.isRequested else { return nil }
        return ThreeThingsStore(container: context.container)
    }

    private func refresh() {
        if !hostedReplica {
            do {
                // Use the same recurring-block materialization as Schedule and Focus.
                try DayPlanService(context: ModelContext(context.container)).materialize(day: Date())
                scheduleNotice = nil
            } catch {
                scheduleNotice = "Schedule couldn’t refresh."
            }
        }
        loadRecordedSchedule()
        loadChecklist()
        loadPriorities()
    }

    private func loadRecordedSchedule() {
        guard let url = context.plannerSidecarURL else { return }
        let store = DayLedgerStore(storeURL: url, container: context.plannerModelContainer)
        if let ledger = try? store.load() {
            recorded = Set(ledger.entries.compactMap(\.sourcePlanID))
        }
    }

    private func loadChecklist() {
        guard let store = checklistStore else {
            checklistNotice = "Checklist is unavailable in the temporary planner."
            return
        }
        do {
            let loaded = try store.loadAvailable()
            checklist = loaded.checklist
            checklistNotice = loaded.textStorage == .available ? nil : "Some checklist entries may be unavailable."
        } catch {
            checklistNotice = "Couldn’t load the checklist."
        }
    }

    private func loadPriorities() {
        guard let store = threeThingsStore else {
            prioritiesNotice = "Three Things is unavailable in the temporary planner."
            return
        }
        let dates = BriefDates(Date())
        do {
            days = try store.load(days: [dates.yesterdayKey, dates.todayKey, dates.tomorrowKey])
            prioritiesNotice = nil
        } catch {
            prioritiesNotice = "Couldn’t refresh Three Things."
        }
    }

    private func setChecked(_ checked: Bool, item: UUID, day: String) {
        guard let store = checklistStore, BriefDates(Date()).todayKey == day else { return }
        do {
            checklist = try store.setChecked(checked, itemID: item, on: day)
            NotificationCenter.default.post(name: .dailyChecklistChanged, object: nil)
        } catch {
            loadChecklist()
            checklistNotice = "Couldn’t update the checklist."
        }
    }

    private func setDone(_ done: Bool, slot: Int, thing: ThreeThingsDay.Thing, day: String) {
        guard let store = threeThingsStore, BriefDates(Date()).todayKey == day else { return }
        do {
            days[day] = try store.setDone(done, slot: slot, expectedID: thing.id, on: day)
            NotificationCenter.default.post(name: .threeThingsChanged, object: nil)
            prioritiesNotice = nil
        } catch {
            loadPriorities()
            prioritiesNotice = "Couldn’t update this priority. Try again."
        }
    }
}

private struct BriefDates {
    let today: Date
    let todayKey: String
    let yesterdayKey: String
    let tomorrowKey: String

    init(_ date: Date, calendar: Calendar = .current) {
        today = date
        todayKey = DailyChecklist.dateKey(for: date, timeZone: calendar.timeZone)
        yesterdayKey = Self.key(offset: -1, from: date, calendar: calendar)
        tomorrowKey = Self.key(offset: 1, from: date, calendar: calendar)
    }

    private static func key(offset: Int, from date: Date, calendar: Calendar) -> String {
        let shifted = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: date)) ?? date
        return DailyChecklist.dateKey(for: shifted, timeZone: calendar.timeZone)
    }
}

private struct DayEditor: Identifiable {
    let day: ThreeThingsDay
    let label: String
    let initialSlot: Int
    var id: String { day.dateKey }
}

private enum DayEditError: Error { case dayPassed }

private struct ThreeThingsEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.anchorTheme) private var theme
    @FocusState private var focusedSlot: Int?
    @State private var baseline: ThreeThingsDay
    @State private var titles: [Int: String]
    @State private var conflictingTitles: [Int: String] = [:]
    @State private var needsReload = false
    @State private var message: String?

    let editor: DayEditor
    let onSave: ([Int: String], ThreeThingsDay) throws -> Void
    let reload: () throws -> ThreeThingsDay

    init(
        editor: DayEditor,
        onSave: @escaping ([Int: String], ThreeThingsDay) throws -> Void,
        reload: @escaping () throws -> ThreeThingsDay
    ) {
        self.editor = editor
        self.onSave = onSave
        self.reload = reload
        _baseline = State(initialValue: editor.day)
        _titles = State(initialValue: editor.day.things.mapValues(\.title))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.md) {
                    HStack {
                        Text(editor.label).font(AnchorTypography.pageTitle)
                        Spacer()
                        let count = titles.values.count { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                        Text("\(count) of 3 set").font(AnchorTypography.label.monospacedDigit())
                            .foregroundStyle(theme.textSecondary)
                    }
                    Text("What would make the day feel well spent?")
                        .font(AnchorTypography.detail).foregroundStyle(theme.textSecondary)
                    ForEach(ThreeThingsDay.slots, id: \.self) { slot in
                        HStack(spacing: Space.sm) {
                            let active = focusedSlot == slot
                            Text("\(slot + 1)").font(AnchorTypography.control.monospacedDigit())
                                .foregroundStyle(active ? theme.onAccent : theme.textSecondary)
                                .frame(width: 30, height: 30)
                                .background(active ? theme.accent : theme.surfaceRaised, in: Circle())
                                .accessibilityHidden(true)
                            TextField("Priority \(slot + 1)", text: Binding(
                                get: { titles[slot, default: ""] },
                                set: { titles[slot] = $0 }
                            ))
                            .textFieldStyle(PlannerFieldStyle(focused: active))
                            .focused($focusedSlot, equals: slot)
                            .accessibilityLabel("Thing \(slot + 1)")
                            .accessibilityIdentifier("anchor.three-things.field.\(slot)")
                        }
                        .contentShape(Rectangle())
                        .simultaneousGesture(TapGesture().onEnded { focusedSlot = slot })
                        if let saved = conflictingTitles[slot] {
                            Text(saved.isEmpty ? "Currently cleared on the other device." : "Currently saved: \(saved)")
                                .font(AnchorTypography.label)
                                .foregroundStyle(theme.textSecondary)
                        }
                    }
                    if let message { Text(message).foregroundStyle(theme.caution) }
                    if needsReload {
                        Button("Review latest priorities", action: reloadForReview)
                            .buttonStyle(QuietButtonStyle())
                    }
                }
                .padding(Space.lg)
            }
            .background(theme.canvas)
            .navigationTitle("Three Things")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(needsReload)
                        .accessibilityIdentifier("anchor.three-things.save")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 400, idealWidth: 480, minHeight: 360)
        #endif
        .defaultFocus($focusedSlot, editor.initialSlot)
    }

    private func save() {
        do {
            try onSave(titles, baseline)
            dismiss()
        } catch ThreeThingsStore.EditError.changedElsewhere {
            needsReload = true
            message = "These priorities changed on another device. Review the latest version before saving."
        } catch DayEditError.dayPassed {
            message = "This day has ended. Open Today to edit your current priorities."
        } catch {
            message = "Couldn’t save Three Things. Try again."
        }
    }

    private func reloadForReview() {
        do {
            let latest = try reload()
            var conflicts: [Int: String] = [:]
            for slot in ThreeThingsDay.slots {
                let old = baseline.things[slot]?.title ?? ""
                let saved = latest.things[slot]?.title ?? ""
                let draft = titles[slot, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
                if draft == old {
                    titles[slot] = saved
                } else if old != saved && draft != saved {
                    conflicts[slot] = saved
                }
            }
            baseline = latest
            conflictingTitles = conflicts
            needsReload = false
            message = conflicts.isEmpty ? nil : "Your edits are still here. Review the saved versions, then save when ready."
        } catch {
            message = "Couldn’t load the latest priorities. Try again."
        }
    }
}
#endif
