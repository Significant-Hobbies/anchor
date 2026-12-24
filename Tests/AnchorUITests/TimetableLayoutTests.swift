#if os(macOS)
import Foundation
@testable import AnchorCore
import Testing
import SwiftData

@testable import AnchorUI

@Suite("Timetable layout")
struct TimetableLayoutTests {
    @Test func manualTimesUseFiveMinuteSlots() {
        let base = Calendar.current.startOfDay(for: Date()).addingTimeInterval(11 * 3600 + 30 * 60)
        #expect(PlannerGrid.selection(base.addingTimeInterval(120), from: base) == base)
        #expect(PlannerGrid.selection(base.addingTimeInterval(60), from: base) == base.addingTimeInterval(300))
        #expect(PlannerGrid.selection(base.addingTimeInterval(-60), from: base) == base.addingTimeInterval(-300))
        #expect(PlannerGrid.floor(base.addingTimeInterval(179)) == base)
        #expect(PlannerGrid.minutes(1) == 5)
        #expect(PlannerGrid.minutes(33) == 35)
    }

    @MainActor @Test func nextFreeSlotSkipsShortHolesAndAllowsAdjacentPlans() {
        let t = Calendar.current.startOfDay(for: Date())
        let first = PlanBlock(title: "Call", plannedStart: t, plannedSeconds: 1800)
        let second = PlanBlock(title: "Gym", plannedStart: t.addingTimeInterval(2100), plannedSeconds: 601)
        let log = PlanBlock(title: "Actual", plannedStart: t, plannedSeconds: 7200)
        log.isUnplannedTimeLog = true
        let items = [second, log, first]
        let result = PlannerGrid.conflict(start: t, seconds: 600, excluding: nil, in: items)
        #expect(result?.free == t.addingTimeInterval(3000))
        #expect(PlannerGrid.conflict(start: first.plannedEnd, seconds: 300, excluding: nil, in: items) == nil)
        #expect(PlannerGrid.conflict(start: t, seconds: 2100, excluding: first.id, in: items) == nil)
    }

    @MainActor @Test func nearbyStandaloneLogsAreMatchedOnlyWhenUnambiguous() throws {
        let t = Calendar.current.startOfDay(for: Date())
        let gym = PlanBlock(title: "Gym", plannedStart: t, plannedSeconds: 3600)
        let other = PlanBlock(title: "Gym", plannedStart: t.addingTimeInterval(300), plannedSeconds: 600)
        let log = DayLedgerEntry(title: " gym ", start: t.addingTimeInterval(4200), end: t.addingTimeInterval(6000))
        var edited: UUID?
        let data = CalendarActualData(entries: [log], edit: { edited = $0.id }, record: { _ in
            Issue.record("Unexpected second log")
            return false
        }, available: true, storedLogIDs: [log.id])
        data.matching([gym]).check(gym)
        #expect(edited == log.id)
        let store = try ModelContainer(for: AnchorContinuityRecord.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let pair = DriftMatch(plan: gym.id, log: log.id)
        var corrected = data
        try pair.setExcluded(true, in: store)
        corrected.exclusions = try DriftMatch.exclusions(in: store)
        #expect(corrected.matching([gym]).comparisonEntries == [log])
        #expect(corrected.matching([gym]).rejectedLogs[log.id] == gym.id)
        #expect(corrected.matching([other]).recordedEntry(for: other.id) == log)
        try pair.setExcluded(false, in: store)
        corrected.exclusions = try DriftMatch.exclusions(in: store)
        #expect(corrected.matching([gym]).recordedEntry(for: gym.id) == log)
        let period = DateInterval(start: t, duration: 86400)
        let comparison = DayLedgerComparison(period: period, plans: [DayLedgerEntry(plan: gym)],
                                             actuals: data.matching([gym]).comparisonEntries)
        #expect(comparison.unplanned == 0 && comparison.unrecorded == 0)
        #expect(ScheduleDrift(comparison, period: period).rows.first?.starts == [4200])
        #expect(data.matching([gym, other]).comparisonEntries == [log])
        #expect(data.entries == [log])
        #expect(data.matching([gym, other]).recordedEntry(for: gym.id) == nil)
        gym.plannedStart = t.addingTimeInterval(15000)
        #expect(data.matching([gym]).recordedEntry(for: gym.id) == nil)
    }

    @MainActor @Test func removingCalendarOccurrenceKeepsHistoryAndOtherDays() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let t = Date()
        let imported = PlanBlock(title: "Standup", plannedStart: t, plannedSeconds: 1800)
        imported.state = .completed
        imported.actualStartedAt = t
        let preview = PlanBlock(title: " StandUp ", plannedStart: t, plannedSeconds: 3600)
        let next = PlanBlock(title: "Standup", plannedStart: t.addingTimeInterval(86400), plannedSeconds: 3600)
        #expect(CalendarBlockVisibility.represents(imported, preview: preview, imported: true))
        #expect(!CalendarBlockVisibility.represents(imported, preview: preview, imported: false))
        #expect(!CalendarBlockVisibility.represents(next, preview: preview, imported: true))
        let context = container.mainContext
        context.insert(imported)
        try context.save()
        let keys: Set<String> = [CalendarBlockVisibility.marker(imported.id), "occurrence-key"]
        try CalendarBlockVisibility.remember(keys, in: container)
        try CalendarBlockVisibility.remember(keys, in: container)
        let markers = try context.fetch(FetchDescriptor<RemovedCalendarOccurrence>())
        #expect(markers.count == 2)
        #expect(try AnchorHostedOccurrenceExclusions.projection(context: context).isEmpty)
        #expect(try context.fetch(FetchDescriptor<PlanBlock>()).first?.actualStartedAt == t)
        let visible = CalendarBlockVisibility.filter([imported, next], accounts: [], disconnected: [], removed: keys)
        #expect(visible.map(\.id) == [next.id])
    }

    @Test func futureLogCanSwitchToStillHappening() {
        let now = Date()
        let start = now.addingTimeInterval(-3300)
        let end = now.addingTimeInterval(300)
        #expect(timeLogIssue(start: start, end: end, now: now)?.contains("Still happening") == true)
        #expect(timeLogIssue(start: start, end: nil, now: now) == nil)
        #expect(timeLogIssue(start: start, end: end, now: end) == nil)
        #expect(timeLogIssue(start: start, end: start, now: now) != nil)
        #expect(timeLogIssue(start: end, end: nil, now: now) != nil)
    }

    @MainActor @Test func escapeSuppressesDropAndClickOnlyForCancelledDrag() {
        let gesture = CalendarEntryInteraction()
        gesture.beginDrag()
        gesture.cancelDrag()
        gesture.beginDrag()
        #expect(gesture.cancelled)
        #expect(!gesture.finishDrag())
        #expect(!gesture.acceptsTap)
        gesture.beginDrag()
        #expect(gesture.finishDrag())
    }

    @MainActor @Test func recordedValidation() {
        let now = Date()
        var entry = DayLedgerEntry(title: " ", start: now, end: now)
        #expect(HostedRecordedEditor.issue(entry, now: now) == "Enter an activity.")
        entry.title = "Walk"
        #expect(HostedRecordedEditor.issue(entry, now: now) == "Choose an end time after the start.")
        entry.end = now.addingTimeInterval(300)
        #expect(HostedRecordedEditor.issue(entry, now: now) == "Recorded time must be in the past.")
        #expect(HostedRecordedEditor.issue(entry, now: entry.end) == nil)
    }

    @Test("One check copies the scheduled slot and a later check opens the edited actual")
    @MainActor
    func copyToDone() throws {
        let start = Date(timeIntervalSinceReferenceDate: 3_600)
        let block = PlanBlock(title: "Write notes", details: "First draft", plannedStart: start, plannedSeconds: 900)
        var recorded: [DayLedgerEntry] = []
        var edited: DayLedgerEntry?
        func calendar() -> CalendarActualData {
            CalendarActualData(entries: recorded, edit: { edited = $0 }, record: { recorded.append($0); return true }, available: true)
        }

        calendar().check(block)
        let entry = try #require(recorded.first)
        #expect(entry.sourcePlanID == block.id && entry.id == block.id)
        #expect(entry.title == block.title && entry.notes == block.details)
        #expect(entry.start == start && entry.end == start.addingTimeInterval(900))
        recorded[0].title = "Review with team"
        recorded[0].start = start.addingTimeInterval(300)
        calendar().check(block)
        #expect(recorded.count == 1 && edited == recorded.first)
        #expect(block.title == "Write notes" && block.plannedStart == start)
    }

    @Test("Dragging selects whole quarter hours in either direction and stays inside the grid")
    func quarterHourSelection() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let range = DateInterval(start: start, duration: 3_600)
        func select(_ a: CGFloat, _ b: CGFloat) -> DateInterval {
            TimetableLayout.selection(from: a, to: b, hourHeight: 56, range: range, step: .fifteen)
        }
        #expect(select(1, 13) == DateInterval(start: start, duration: 900))
        #expect(select(43, 13) == DateInterval(start: start.addingTimeInterval(900), duration: 1_800))
        #expect(select(13, 43) == select(43, 13))
        let fiveMinuteSlot = TimetableLayout.selection(from: 9, to: 14, hourHeight: 56, range: range, step: .five)
        #expect(fiveMinuteSlot == DateInterval(start: start.addingTimeInterval(600), duration: 300))
        #expect(select(-20, 80) == range)
        #expect(select(56, 56) == DateInterval(start: start.addingTimeInterval(2_700), duration: 900))
    }

    @Test("Non-overlapping entries share a single lane")
    func nonOverlapping() {
        let placements = TimetableLayout.place([(0, 3_600), (3_600, 7_200), (9_000, 10_800)])
        #expect(placements.allSatisfy { $0.lane == 0 && $0.laneCount == 1 })
    }

    @Test("Overlapping entries split into lanes only inside their cluster")
    func overlapLanes() {
        let placements = TimetableLayout.place([
            (0, 3_600),      // A
            (1_800, 5_400),  // B overlaps A
            (7_200, 9_000),  // C starts a new cluster
            (7_380, 7_800),  // D overlaps C
            (7_440, 8_100)   // E overlaps C and D
        ])
        #expect(placements[0] == .init(lane: 0, laneCount: 2))
        #expect(placements[1] == .init(lane: 1, laneCount: 2))
        #expect(placements[2] == .init(lane: 0, laneCount: 3))
        #expect(placements[3] == .init(lane: 1, laneCount: 3))
        #expect(placements[4] == .init(lane: 2, laneCount: 3))
    }

    @Test("Quarter-hour cards fit back to back in one lane")
    func quarterHourCards() {
        let first = TimetableLayout.cardBounds(from: 0, to: 14, in: 56)
        let next = TimetableLayout.cardBounds(from: 14, to: 28, in: 56)
        #expect(first.start == 0 && first.end == 13)
        #expect(next.start == 14 && next.end == 27)
        #expect(TimetableLayout.place([first, next]).allSatisfy { $0.laneCount == 1 })
    }

    @Test("Short rows at midnight stay inside the day and keep both actions reachable")
    func lastSlotCollision() {
        let first = TimetableLayout.cardBounds(from: 42, to: 51, in: 56)
        let last = TimetableLayout.cardBounds(from: 51, to: 56, in: 56)
        #expect(last.end == 56)
        #expect(TimetableLayout.place([first, last]).allSatisfy { $0.laneCount == 2 })
    }

    @Test("A ten-minute entry can borrow space from the next forty-minute entry without moving its end")
    func adjacentRows() {
        let split: CGFloat = 56.0 / 6
        let end = split * 5
        let rows = TimetableLayout.rows([(split, end), (0, split)], in: 56)
        #expect(rows.allSatisfy { $0.lane.laneCount == 1 })
        #expect(rows[1].height == 13)
        #expect(rows[0].top == 14)
        #expect(abs(rows[0].top - rows[0].startInset - split) < 0.001)
        #expect(abs(rows[0].top + rows[0].height - (end - 1)) < 0.001)
        for slots: [(CGFloat, CGFloat)] in [[(0, 10), (9, 50)], [(0, 5), (5, 10)], [(42, 51), (51, 56)]] {
            #expect(TimetableLayout.rows(slots, in: 56).allSatisfy { $0.lane.laneCount == 2 })
        }
    }

    @Test("Borrowing space never puts a later overlap above an earlier row")
    func overlapOrder() {
        let rows = TimetableLayout.rows([(0, 5), (5, 50), (10, 40)], in: 56)
        #expect(rows.map(\.top) == [0, 5, 10])
        #expect(rows[1].lane.lane != rows[2].lane.lane)
    }

    @Test("Confirming a local delete removes only the selected row and leaves history intact")
    @MainActor
    func deleteEntry() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let block = PlanBlock(title: "Break", plannedStart: Date(), plannedSeconds: 600)
        let other = PlanBlock(title: "Break", plannedStart: block.plannedStart, plannedSeconds: 600)
        block.reminderExternalIdentifier = "legacy"
        let divergence = DivergenceEvent(blockID: block.id, kind: .deliberateReplan, evidence: .scheduleChange)
        context.insert(divergence)
        context.insert(block)
        context.insert(other)
        try context.save()
        let snapshot = try #require(CalendarEventRemoval(block, context: context)?.local)
        try DayPlanService(context: context).deleteScheduledEntry(snapshot)
        let check = ModelContext(container)
        #expect(try check.fetch(FetchDescriptor<PlanBlock>()).map(\.id) == [other.id])
        #expect(try check.fetchCount(FetchDescriptor<DivergenceEvent>()) == 1)
    }

    @Test("Stale confirmations, active sessions and calendar imports cannot use local deletion")
    @MainActor
    func protectedDeletion() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let planner = DayPlanService(context: context)
        let block = PlanBlock(title: "Read", plannedStart: Date(), plannedSeconds: 900)
        context.insert(block)
        try context.save()
        let original = block.snapshot()
        block.title = "Edited"
        try context.save()
        #expect(throws: CocoaError.self) { try planner.deleteScheduledEntry(original) }
        let session = FocusSession(goal: nil, plannedSeconds: 900)
        context.insert(session)
        block.sessionID = session.id
        try context.save()
        #expect(throws: CocoaError.self) { try planner.deleteScheduledEntry(block.snapshot()) }
        block.sessionID = nil
        block.externalEventKey = "import"
        try context.save()
        #expect(throws: CocoaError.self) { try planner.deleteScheduledEntry(block.snapshot()) }
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<PlanBlock>()) == 1)
    }

    @Test("Deleting a routine occurrence suppresses only its original date and notification")
    @MainActor
    func deletedOccurrence() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let day = Calendar.current.startOfDay(for: Date())
        let next = try #require(Calendar.current.date(byAdding: .day, value: 7, to: day))
        let routine = ScheduleTemplate(title: "Read", startMinutesFromMidnight: 720,
                                       plannedSeconds: 900, weekdays: [ScheduleWeekday(day: day)])
        context.insert(routine)
        let planner = DayPlanService(context: context)
        let block = try #require(try planner.materialize(day: day).first)
        try planner.deleteScheduledEntry(block.snapshot())
        let check = ModelContext(container)
        let refreshed = DayPlanService(context: check)
        #expect(try refreshed.materialize(day: day).isEmpty)
        #expect(try refreshed.materialize(day: next).count == 1)
        let removed = Set(try check.fetch(FetchDescriptor<RemovedCalendarOccurrence>()).map(\.eventKey))
        let alerts = PlannerStartReminder.upcoming(blocks: [], templates: [routine], removed: removed, now: day)
        #expect(alerts.first?.start == next.addingTimeInterval(43200))
    }

    @Test("The last five minutes are selectable on standard and daylight-saving days")
    func fullDayRange() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        for month in [1, 3, 11] {
            let day = try #require(calendar.date(from: DateComponents(year: 2026, month: month, day: month == 3 ? 8 : 1)))
            let range = TimetableLayout.displayRange(for: day, calendar: calendar)
            let bottom = CGFloat(range.duration / 3600) * 56
            let slot = TimetableLayout.selection(from: bottom, to: bottom, hourHeight: 56, range: range, step: .five)
            #expect(calendar.component(.hour, from: slot.start) == 23)
            #expect(calendar.component(.minute, from: slot.start) == 55)
            #expect(slot.end == calendar.date(byAdding: .day, value: 1, to: day))
        }
    }
}
#endif
