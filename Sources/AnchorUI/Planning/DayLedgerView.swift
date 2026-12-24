#if !os(watchOS)
import AnchorCore
import CoreData
import SwiftData
import SwiftUI

struct DayLedgerView: View {
    let day: Date
    let blocks: [PlanBlock]
    let sessions: [FocusSession]
    let allBlocks: [PlanBlock]
    var hidesCalendarPlans = false
    var body: some View {
        CalendarActuals(blocks: blocks, sessions: sessions, allBlocks: allBlocks) { data in
            LedgerRows(day: day, blocks: blocks, data: data, hidesCalendarPlans: hidesCalendarPlans)
        }
    }
}

private struct LedgerRows: View {
    let day: Date
    let blocks: [PlanBlock]
    let data: CalendarActualData
    let hidesCalendarPlans: Bool
    @Environment(\.anchorTheme) private var theme
    @State private var showsWeek = false
    private var plans: [DayLedgerEntry] {
        blocks.filter { !$0.isUnplannedTimeLog }.map(DayLedgerEntry.init(plan:))
    }

    var body: some View {
        let period = Calendar.current.dateInterval(of: .day, for: day)!
        // Date pickers and slot labels expose minutes. Compare those same
        // visible boundaries even when a timer or imported plan stores seconds.
        let matched = data.matching(blocks.filter { !$0.isUnplannedTimeLog })
        let allPlans = plans.map(\.atMinutePrecision), allActuals = matched.comparisonEntries.map(\.atMinutePrecision)
        let comparison = DayLedgerComparison(period: period, plans: allPlans, actuals: allActuals)
        VStack(alignment: .leading, spacing: Space.md) {
            HStack {
                Text("Plan and actual").font(.title2.weight(.semibold))
                Spacer()
                Button { newEntry(period) } label: { Label("Log actual", systemImage: "plus") }
                    .buttonStyle(QuietButtonStyle(expands: false))
                    .disabled(!data.available)
                    .accessibilityIdentifier("anchor.actual.add")
            }
            if data.available {
                let hiddenPlanIDs = hidesCalendarPlans ? Set(blocks.filter { $0.externalEventKey != nil }.map(\.id)) : []
                let visiblePlans = comparison.plans.filter { !hiddenPlanIDs.contains($0.id) }
                let localPlanIDs = Set(visiblePlans.map(\.id))
                let actualByID = Dictionary(allActuals.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                let planByID = Dictionary(allPlans.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                pair {
                    Text("Plan").font(.headline)
                } right: {
                    Text("What happened").font(.headline)
                }
                Divider()
                if visiblePlans.isEmpty && comparison.actuals.isEmpty {
                    pair { Text(comparison.plans.isEmpty ? "Nothing planned" : "Calendar events hidden") } right: { Text("Log an actual entry.") }
                        .font(.callout).foregroundStyle(theme.textSecondary)
                }
                ForEach(visiblePlans) { plan in
                    let actual = actualByID[plan.id]
                    pair {
                        Button {
                            if let actual { data.edit(matched.recordedEntry(for: actual.id) ?? actual) }
                            else { _ = data.record(plan) }
                        } label: {
                            HStack(alignment: .top, spacing: Space.xs) {
                                Image(systemName: actual == nil ? "square" : "checkmark.square.fill")
                                    .foregroundStyle(actual == nil ? theme.textSecondary : theme.positive)
                                row(plan)
                            }.contentShape(Rectangle())
                        }
                        .accessibilityLabel((actual == nil ? "Record " : "Edit actual for ") + plan.title)
                        .accessibilityIdentifier("anchor.actual.copy." + plan.id.uuidString)
                    } right: {
                        if let actual { actualButton(actual, original: matched.recordedEntry(for: actual.id), plan: plan, day: period) }
                        else {
                            Button("Record differently") { data.edit(plan) }
                                .font(.caption).foregroundStyle(theme.textSecondary)
                        }
                    }
                    Divider()
                }
                ForEach(comparison.actuals.filter { !localPlanIDs.contains($0.id) }) { actual in
                    let source = planByID[actual.id]
                    pair {
                        Text(hiddenPlanIDs.contains(actual.id) ? "Calendar plan" :
                             source.map { "Planned " + $0.start.formatted(date: .abbreviated, time: .omitted) } ?? (actual.sourcePlanID == nil ? "Unplanned" : "Original plan unavailable"))
                            .font(.caption).foregroundStyle(theme.textSecondary)
                    } right: {
                        actualButton(actual, original: matched.recordedEntry(for: actual.id), plan: hiddenPlanIDs.contains(actual.id) ? nil : source, day: period)
                    }
                    Divider()
                }
                LedgerSummary(data: comparison, title: "Day differences")
                DisclosureGroup("Week differences", isExpanded: $showsWeek) {
                    if let week = Calendar.current.dateInterval(of: .weekOfYear, for: day) {
                        LedgerSummary(data: DayLedgerComparison(period: week, plans: allPlans, actuals: allActuals),
                                title: week.start.formatted(date: .abbreviated, time: .omitted) + " – " + week.end.addingTimeInterval(-1).formatted(date: .abbreviated, time: .omitted))
                    }
                }.font(.subheadline)
            }
        }
        .padding(Space.md)
        .background(theme.surface, in: .rect(cornerRadius: Radius.lg))
    }

    private func pair<Left: View, Right: View>(@ViewBuilder left: () -> Left,
                                               @ViewBuilder right: () -> Right) -> some View {
        HStack(alignment: .top, spacing: Space.md) {
            left().frame(maxWidth: .infinity, alignment: .leading)
            right().frame(maxWidth: .infinity, alignment: .leading)
        }.buttonStyle(.plain)
    }

    private func actualButton(_ actual: DayLedgerEntry, original: DayLedgerEntry?, plan: DayLedgerEntry?, day: DateInterval) -> some View {
        Button { data.edit(original ?? actual) } label: {
            VStack(alignment: .leading, spacing: Space.xxs) {
                row(actual)
                if let original, original.id != actual.id { Text("Matched by title and time").font(.caption) }
                if !actual.notes.isEmpty {
                    Text(actual.notes).font(.caption).foregroundStyle(theme.textSecondary).lineLimit(2)
                }
                if actual.start < day.start || actual.start >= day.end {
                    Text(actual.start, format: .dateTime.month().day()).font(.caption)
                }
                if let plan, !plan.matches(actual) {
                    Text(difference(plan, actual)).font(.caption).foregroundStyle(theme.textSecondary)
                }
            }
        }
        .accessibilityLabel("Edit " + actual.title)
        .accessibilityIdentifier("anchor.actual.edit." + actual.id.uuidString)
    }

    private func row(_ entry: DayLedgerEntry) -> some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            Text(entry.title).font(.subheadline.weight(.semibold)).multilineTextAlignment(.leading)
            Text(entry.start.formatted(date: .omitted, time: .shortened) + " – " + entry.end.formatted(date: Calendar.current.isDate(entry.start, inSameDayAs: entry.end) ? .omitted : .abbreviated, time: .shortened))
                .font(.caption.monospacedDigit()).foregroundStyle(theme.textSecondary)
        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }

    private func difference(_ plan: DayLedgerEntry, _ actual: DayLedgerEntry) -> String {
        var changes: [String] = []
        if plan.title != actual.title { changes.append("Planned: " + plan.title) }
        if actual.start != plan.start {
            changes.append("Planned start " + plan.start.formatted(date: Calendar.current.isDate(plan.start, inSameDayAs: actual.start) ? .omitted : .abbreviated, time: .shortened))
        }
        let minutes = Int((actual.end.timeIntervalSince(actual.start) - plan.end.timeIntervalSince(plan.start)) / 60)
        if minutes != 0 { changes.append("\(abs(minutes)) min " + (minutes > 0 ? "longer" : "shorter")) }
        if actual.notes != plan.notes { changes.append("Notes changed") }
        return changes.joined(separator: " · ")
    }

    private func newEntry(_ period: DateInterval) {
        let end = period.contains(Date()) ? Date() : Calendar.current.date(bySettingHour: 10, minute: 0, second: 0, of: period.start) ?? period.end
        data.edit(DayLedgerEntry(title: "", start: max(period.start, end.addingTimeInterval(-1800)), end: end))
    }

}

extension DayLedgerEntry {
    init(plan: PlanBlock) {
        self.init(id: plan.id, title: plan.title, start: plan.plannedStart, end: plan.plannedEnd,
                  notes: plan.details, sourcePlanID: plan.id)
    }

    var atMinutePrecision: DayLedgerEntry {
        var result = self
        result.start = Date(timeIntervalSinceReferenceDate: floor(start.timeIntervalSinceReferenceDate / 60) * 60)
        let end = Date(timeIntervalSinceReferenceDate: floor(self.end.timeIntervalSinceReferenceDate / 60) * 60)
        // Sub-minute activity still belongs to the day where it occurred.
        result.end = max(result.start.addingTimeInterval(1), end)
        return result
    }

}

struct LedgerSummary: View {
    @Environment(\.anchorTheme) private var theme
    let data: DayLedgerComparison
    let title: String
    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text(title).font(AnchorTypography.sectionTitle)
            HStack(alignment: .firstTextBaseline, spacing: Space.lg) {
                total("Scheduled", seconds: data.plannedSeconds)
                total("Recorded", seconds: data.recordedSeconds)
            }
            let outcomes = [(data.matched, "as planned"), (data.changed, "changed"),
                            (data.unplanned, "unplanned"), (data.unrecorded, "unrecorded")]
                .filter { $0.0 > 0 }
                .map { "\($0.0) \($0.1)" }
            if !outcomes.isEmpty {
                Text(outcomes.joined(separator: " · ")).foregroundStyle(theme.textSecondary)
            }
            let delta = Int((data.linkedVarianceSeconds / 60).rounded())
            if delta != 0 {
                Text("Recorded slots spanned \(abs(delta)) min " + (delta > 0 ? "more" : "less") + " than planned in this period.")
            }
            if data.unavailablePlans > 0 { Text("\(data.unavailablePlans) with original plan unavailable") }
            if data.unplanned > 0 {
                Text("\(Int((data.unplannedSeconds / 60).rounded())) min went to unplanned entries.")
            }
        }.font(AnchorTypography.detail).frame(maxWidth: .infinity, alignment: .leading)
    }
    private func total(_ label: String, seconds: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(AnchorTypography.label).foregroundStyle(theme.textSecondary)
            Text(Format.duration(seconds))
                .font(.system(.title2, design: .rounded).weight(.semibold))
                .monospacedDigit()
            let maximum = max(data.plannedSeconds, data.recordedSeconds, 1)
            ProgressView(value: max(0, seconds), total: maximum)
                .progressViewStyle(.linear)
                .tint(theme.accent)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

}

struct CalendarCheckButton: View {
    let block: PlanBlock
    let data: CalendarActualData
    var rowHeight: CGFloat? = nil
    var acceptsTap: () -> Bool = { true }

    var body: some View {
        let checked = data.recordedIDs.contains(block.id)
        Button { if acceptsTap() { data.check(block) } } label: {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(rowHeight == nil ? .body : .caption2)
                .frame(minWidth: 24, minHeight: rowHeight ?? 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!data.available)
        .help(checked ? "Edit recorded time" : "Record this time")
        .accessibilityLabel((checked ? "Edit recorded time for " : "Mark done: ") + block.title)
        .accessibilityIdentifier("anchor.calendar.check." + block.id.uuidString)
    }
}

struct CalendarActualData {
    let entries: [DayLedgerEntry]
    let edit: (DayLedgerEntry) -> Void
    let record: (DayLedgerEntry) -> Bool
    let available: Bool

    var move: (DayLedgerEntry, Bool) -> Bool = { _, _ in false }
    let storedLogIDs: Set<UUID>
    let ongoing: [DayLedgerEntry]
    private(set) var recordedIDs: Set<UUID>
    var exclusions: Set<DriftMatch> = []
    private(set) var rejectedLogs: [UUID: UUID] = [:]
    private(set) var matchedLogs: [UUID: UUID] = [:]

    /// A nearby standalone log can explain a plan, but never create a persistent link.
    @MainActor func matching(_ plans: [PlanBlock]) -> Self {
        var copy = self
        let logs = entries.filter { storedLogIDs.contains($0.id) && $0.sourcePlanID == nil && $0.sourceSessionID == nil }
        let byTitle = Dictionary(grouping: logs) { CalendarBlockVisibility.normalized($0.title) }
        var pairs: [(UUID, UUID)] = []
        for plan in plans where plan.state == .planned && plan.sessionID == nil && !recordedIDs.contains(plan.id) {
            let title = CalendarBlockVisibility.normalized(plan.title)
            guard !title.isEmpty, let candidates = byTitle[title] else { continue }
            for log in candidates where abs(log.start.timeIntervalSince(plan.plannedStart)) <= 90 * 60 &&
                Calendar.current.isDate(log.start, inSameDayAs: plan.plannedStart) {
                pairs.append((plan.id, log.id))
            }
        }
        let byLog = Dictionary(grouping: pairs, by: { $0.1 })
        let byPlan = Dictionary(grouping: pairs, by: { $0.0 })
        for (plan, log) in pairs where byLog[log]?.count == 1 && byPlan[plan]?.count == 1 {
            if exclusions.contains(DriftMatch(plan: plan, log: log)) {
                copy.rejectedLogs[log] = plan
                continue
            }
            copy.matchedLogs[plan] = log
            copy.recordedIDs.insert(plan)
        }
        return copy
    }

    // Only the comparison gets plan identities. Editors must keep the original log IDs.
    var inferredIDs: Set<UUID> { Set(matchedLogs.keys) }

    var comparisonEntries: [DayLedgerEntry] {
        let planForLog = Dictionary(uniqueKeysWithValues: matchedLogs.map { ($0.value, $0.key) })
        return entries.map { log in
            guard let id = planForLog[log.id] else { return log }
            return DayLedgerEntry(id: id, title: log.title, start: log.start, end: log.end,
                                  notes: log.notes, sourcePlanID: id)
        }
    }

    func recordedEntry(for id: UUID) -> DayLedgerEntry? {
        let key = matchedLogs[id] ?? id
        return entries.first { $0.id == key }
    }

    init(entries: [DayLedgerEntry], edit: @escaping (DayLedgerEntry) -> Void,
         record: @escaping (DayLedgerEntry) -> Bool, available: Bool, ongoing: [DayLedgerEntry] = [], storedLogIDs: Set<UUID> = [], exclusions: Set<DriftMatch> = [], move: @escaping (DayLedgerEntry, Bool) -> Bool = { _, _ in false }) {
        self.move = move
        self.exclusions = exclusions
        self.storedLogIDs = storedLogIDs
        self.ongoing = ongoing
        self.entries = entries
        self.edit = edit
        self.record = record
        self.available = available
        self.recordedIDs = Set(entries.map(\.id))
    }

    func calendarEntries(in period: DateInterval) -> [DayLedgerEntry] {
        (entries + ongoing.filter { !recordedIDs.contains($0.id) })
            .filter { $0.start < period.end && $0.end > period.start }
            .sorted { ($0.start, $0.title) < ($1.start, $1.title) }
    }

    func check(_ block: PlanBlock) {
        guard available else { return }
        if let existing = recordedEntry(for: block.id) { edit(existing); return }
        _ = record(DayLedgerEntry(id: block.id, title: block.title, start: block.plannedStart,
                              end: block.plannedEnd, notes: block.recordedNotes, sourcePlanID: block.id))
    }
}

struct CalendarActuals<Content: View>: View {
    let blocks: [PlanBlock]
    let sessions: [FocusSession]
    let allBlocks: [PlanBlock]
    var editTimeLog: ((PlanBlock) -> Void)? = nil
    @ViewBuilder let content: (CalendarActualData) -> Content
    @Environment(\.modelContext) private var context
    @Environment(\.anchorTheme) private var theme
    @State private var exclusions: Set<DriftMatch> = []
    @State private var saved: [DayLedgerEntry] = []
    @State private var legacyAlternates: [DayLedgerEntry] = []
    @State private var error: String?
    @State private var unavailable = false
    @State private var editingTimeLog: PlanBlock?
    @State private var editor: Edit?

    private struct Edit: Identifiable {
        let entry: DayLedgerEntry
        let previous: DayLedgerEntry?
        var id: UUID { entry.id }
    }

    private var store: DayLedgerStore? {
        context.plannerSidecarURL.map { DayLedgerStore(storeURL: $0, container: context.plannerModelContainer) }
    }

    private var actuals: [DayLedgerEntry] {
        DayLedgerActuals.materialize(saved: saved, blocks: blocks, sessions: sessions, allBlocks: allBlocks)
    }

    private var ongoing: [DayLedgerEntry] {
        let now = Date()
        return blocks.compactMap { block in
            guard block.isUnplannedTimeLog, block.state == .inProgress,
                  let start = block.actualStartedAt, block.actualEndedAt == nil else { return nil }
            return DayLedgerEntry(id: block.id, title: block.title, start: start,
                                  end: max(start.addingTimeInterval(1), now), notes: block.recordedNotes)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout)
                Button("Reload entries", action: reload)
            }
            if !legacyAlternates.isEmpty {
                DisclosureGroup("Other saved versions of actual entries") {
                    ForEach(Array(legacyAlternates.enumerated()), id: \.offset) { _, entry in
                        VStack(alignment: .leading) {
                            Text(entry.title).font(.subheadline)
                            Text(entry.start.formatted())
                            if !entry.notes.isEmpty { Text(entry.notes).textSelection(.enabled) }
                        }
                        .font(.footnote)
                        .foregroundStyle(theme.textSecondary)
                        .padding(.vertical, Space.xs)
                    }
                }
            }
            content(CalendarActualData(entries: actuals, edit: edit, record: { persist($0, replacing: nil) }, available: !unavailable, ongoing: ongoing,
                                       storedLogIDs: Set(blocks.filter(\.isUnplannedTimeLog).map(\.id)), exclusions: exclusions, move: move))
        }
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: .actualEntriesChanged)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: .NSPersistentStoreRemoteChange).receive(on: RunLoop.main)) { _ in reload() }
        .sheet(item: $editingTimeLog) { block in
            LogTimeSheet(day: block.actualStartedAt ?? block.plannedStart, block: block, onSave: reload).anchorTheme()
        }
        .sheet(item: $editor) { item in
            DayActualEditor(entry: item.entry, onRemove: item.previous.map { previous in
                {
                    guard let store else { throw CocoaError(.fileWriteUnknown) }
                    try store.remove(previous)
                    NotificationCenter.default.post(name: .actualEntriesChanged, object: nil)
                }
            }) { updated in
                try save(updated, replacing: item.previous)
            }.anchorTheme()
        }
    }

    private func move(_ entry: DayLedgerEntry, finishing: Bool) -> Bool {
        guard !unavailable else { return false }
        let previous = saved.first { $0.id == entry.id }
        if let log = blocks.first(where: { $0.id == entry.id && $0.isUnplannedTimeLog }) {
            let hasEnd = finishing || log.actualEndedAt != nil
            guard entry.start <= Date(), !hasEnd || entry.end <= Date() else {
                error = "Logged time must be in the past."
                return false
            }
            let prior = (log.actualStartedAt, log.actualEndedAt, log.state, log.updatedAt)
            log.actualStartedAt = entry.start
            if hasEnd {
                log.actualEndedAt = entry.end
                log.state = .completed
            }
            log.updatedAt = Date()
            do { try context.save() } catch {
                (log.actualStartedAt, log.actualEndedAt, log.state, log.updatedAt) = prior
                self.error = "Couldn’t move the logged time."
                return false
            }
            guard previous != nil else { return true }
            if !persist(entry, replacing: previous) {
                (log.actualStartedAt, log.actualEndedAt, log.state, log.updatedAt) = prior
                do { try context.save() } catch {
                    self.error = "The time log moved, but its journal copy could not be updated. Reopen the log to reconcile its times."
                }
                return false
            }
            return true
        }
        return persist(entry, replacing: previous)
    }

    private func edit(_ entry: DayLedgerEntry) {
        let previous = saved.first { $0.id == entry.id }
        if let block = blocks.first(where: { $0.id == entry.id && $0.isUnplannedTimeLog }) {
            if let editTimeLog { editTimeLog(block) } else { editingTimeLog = block }
        } else {
            editor = Edit(entry: entry, previous: previous)
        }
    }

    private func reload() {
        do {
            exclusions = try DriftMatch.exclusions(in: context.container)
            guard let store else { throw CocoaError(.fileReadUnknown) }
            let result = try store.load()
            saved = result.entries
            legacyAlternates = result.legacyAlternates
            error = result.hasUnreadableFiles ? "Some actual entries couldn’t be read. The comparison includes the available entries." : nil
            unavailable = false
        } catch {
            unavailable = true
            self.error = "Actual entries could not be loaded on this device."
        }
    }

    private func save(_ entry: DayLedgerEntry, replacing previous: DayLedgerEntry?) throws {
        #if os(macOS)
        try AnchorDiagnostics.shared.measure(.actualSave) {
            guard let store else { throw CocoaError(.fileWriteUnknown) }
            try store.save(entry, replacing: previous)
        }
        #else
        guard let store else { throw CocoaError(.fileWriteUnknown) }
        try store.save(entry, replacing: previous)
        #endif
        NotificationCenter.default.post(name: .actualEntriesChanged, object: nil)
    }

    private func persist(_ entry: DayLedgerEntry, replacing previous: DayLedgerEntry?) -> Bool {
        do { try save(entry, replacing: previous); return true }
        catch { reload(); self.error = "Couldn’t save this entry. Reload and try again."; return false }
    }
}

private struct DayActualEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var entry: DayLedgerEntry
    @State private var error: String?
    @State private var confirmsRemoval = false
    var onRemove: (() throws -> Void)? = nil
    let onSave: (DayLedgerEntry) throws -> Void

    var body: some View {
        NavigationStack {
            Form {
                ScheduleEntryDetails(title: entry.title)
                TextField("What happened?", text: $entry.title).accessibilityIdentifier("anchor.actual.title")
                DatePicker("Started", selection: $entry.start.plannerTime)
                DatePicker("Ended", selection: $entry.end.plannerTime)
                TextField("Notes (optional)", text: $entry.notes, axis: .vertical).lineLimit(2...6)
                if !entry.retainedPlanNoteText.isEmpty {
                    DisclosureGroup("Notes from removed plan") {
                        ForEach(Array(entry.retainedPlanNoteText.enumerated()), id: \.offset) { _, note in
                            Text(note).font(.caption).textSelection(.enabled)
                        }
                    }
                }
                if entry.end <= entry.start { Text("Choose an end after the start.").font(.caption) }
                if let error { Text(error).font(.caption) }
                if onRemove != nil {
                    Button("Remove saved actual", role: .destructive) { confirmsRemoval = true }
                        .confirmationDialog("Remove this saved actual?", isPresented: $confirmsRemoval) {
                            Button("Remove saved actual", role: .destructive) {
                                do { try onRemove?(); dismiss() }
                                catch { self.error = "Couldn’t remove this entry. Reopen it and try again." }
                            }
                        } message: { Text("The plan and any original timer recording will remain available.") }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("What happened")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do { try onSave(entry); dismiss() }
                        catch { self.error = "Couldn’t save. If this entry changed in another window, reopen it to edit the latest version." }
                    }
                    .disabled(entry.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || entry.end <= entry.start)
                    .accessibilityIdentifier("anchor.actual.save")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 390, minHeight: 300)
        #endif
    }
}
#endif
