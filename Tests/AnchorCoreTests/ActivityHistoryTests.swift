import Foundation
import SwiftData
import Testing

@testable import AnchorCore

@MainActor
struct ActivityHistoryTests {
    @Test("History includes each saved source on its local date and omits future and running activity")
    func groupedSourcesUseTheirOwnDates() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let yesterday = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 1)))
        let today = try #require(calendar.date(byAdding: .day, value: 1, to: yesterday))
        let now = today.addingTimeInterval(3600)
        let period = DateInterval(start: yesterday.addingTimeInterval(300), end: now)
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let priorities = ThreeThingsStore(container: container)
        let oldKey = DailyChecklist.dateKey(for: yesterday, timeZone: calendar.timeZone)
        let todayKey = DailyChecklist.dateKey(for: today, timeZone: calendar.timeZone)
        let source = try #require(priorities.load(days: [oldKey])[oldKey])
        _ = try priorities.saveTitles([0: "Ship the draft"], from: source)

        let directory = FileManager.default.temporaryDirectory.appending(path: "anchor-activity-history-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let checklistStore = DailyChecklistStore(storeURL: directory.appending(path: "Anchor.store"))
        let item = try #require(checklistStore.add("Morning water").items.first)
        _ = try checklistStore.setChecked(true, itemID: item.id, on: oldKey, now: { now },
                                         timeZone: { calendar.timeZone })
        let checklist = try checklistStore.setChecked(true, itemID: item.id, on: todayKey, now: { now },
                                                       timeZone: { calendar.timeZone })

        let plan = PlanBlockRecord(id: UUID(), title: "Plan yesterday", plannedStart: yesterday.addingTimeInterval(600),
                                   plannedSeconds: 3600)
        let future = PlanBlockRecord(id: UUID(), title: "Later today", plannedStart: now.addingTimeInterval(1),
                                     plannedSeconds: 300)
        var unplanned = PlanBlockRecord(id: UUID(), title: "Unplanned log", plannedStart: today, plannedSeconds: 120)
        unplanned.isUnplannedTimeLog = true
        let actual = DayLedgerEntry(id: plan.id, title: "Recorded today", start: today, end: now, sourcePlanID: plan.id)
        let session = SessionRecord(id: UUID(), goalTitle: "", goalTheme: nil, intent: "Focus",
                                    startedAt: today, endedAt: now, plannedSeconds: 3600, focusedSeconds: 1800,
                                    state: .finished, endReason: .endedEarly, distractions: [])
        var running = session
        running.id = UUID()
        running.state = .running
        let interruption = DistractionRecord(id: UUID(), note: "A standalone interruption", kind: .message,
                                              keywords: [], capturedAt: yesterday.addingTimeInterval(390),
                                              offsetSeconds: 0, didReturnToFocus: false, isHandled: false,
                                              confidence: 1)
        var beforePeriod = interruption
        beforePeriod.id = UUID()
        beforePeriod.capturedAt = yesterday.addingTimeInterval(90)
        let change = DivergenceRecord(id: UUID(), blockID: plan.id, occurredAt: today,
                                      kind: .deliberateReplan, evidence: .userConfirmed, note: "Moved to morning")

        let result = try ActivityHistory(
            period: period,
            priorities: priorities.history(in: period, timeZone: calendar.timeZone),
            checklist: checklist.history(in: period, timeZone: calendar.timeZone).days,
            plans: [future, unplanned, plan],
            actuals: [actual],
            changes: [change],
            sessions: [session, running],
            interruptions: [beforePeriod, interruption],
            calendar: calendar
        )

        #expect(result.days.map(\.date) == [today, yesterday])
        let recent = try #require(result.days.first)
        let previous = try #require(result.days.last)
        #expect(recent.checklist?.items.map(\.title) == ["Morning water"])
        #expect(recent.actuals == [actual])
        #expect(recent.changes == [change])
        #expect(recent.plans.isEmpty)
        #expect(recent.sessions == [session])
        #expect(recent.focusedSeconds == 1800)
        #expect(previous.plans == [plan])
        #expect(previous.threeThings?.things[0]?.title == "Ship the draft")
        #expect(previous.checklist?.items.map(\.title) == ["Morning water"])
        #expect(previous.interruptions == [interruption])
        #expect(previous.actuals.isEmpty)
    }

    @Test("Priority analytics count only dated, set slots in the selected period")
    func prioritySummaryExcludesTomorrowAndClearedSlots() throws {
        let zone = try #require(TimeZone(secondsFromGMT: 0))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let today = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 15)))
        let next = try #require(calendar.date(byAdding: .day, value: 1, to: today))
        let previous = try #require(calendar.date(byAdding: .day, value: -1, to: today))
        let keys = [previous, today, next].map { DailyChecklist.dateKey(for: $0, timeZone: zone) }
        let store = ThreeThingsStore(container: try AnchorStore.makeContainer(kind: .inMemory))
        let blank = try store.load(days: keys)
        let old = try store.saveTitles([0: "Draft", 1: "Read", 2: "Walk"], from: #require(blank[keys[0]]))
        for (slot, thing) in old.things {
            _ = try store.setDone(true, slot: slot, expectedID: thing.id, on: keys[0])
        }
        let current = try store.saveTitles([0: "Review", 1: "Schedule"], from: #require(blank[keys[1]]))
        _ = try store.saveTitles([1: ""], from: current)
        _ = try store.saveTitles([0: "Tomorrow only"], from: #require(blank[keys[2]]))

        let history = try store.history(in: DateInterval(start: previous, end: today.addingTimeInterval(3600)), timeZone: zone)
        let summary = ThreeThingsSummary(history)
        #expect(history.map(\.date) == [today, previous])
        #expect(summary.set == 4)
        #expect(summary.done == 3)
        #expect(summary.daysPlanned == 2)
        #expect(summary.allThreeDone == 1)
    }
}
