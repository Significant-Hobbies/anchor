import Foundation
import SwiftData
import Testing
@testable import AnchorCore

struct QuarterGoalsTests {
    @MainActor @Test func correctionsAndOutcomesSurviveFreshContext() async throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        func read() throws -> QuarterGoals {
            try QuarterGoals(records: ModelContext(container).fetch(QuarterGoals.descriptor))
        }
        let goal = QuarterGoal(.learning, outcome: "Build a search engine", commitment: "Debug one query")
        try QuarterGoals.save([goal], in: container, onlyIfEmpty: true)
        #expect(throws: CocoaError.self) {
            try QuarterGoals.save([QuarterGoal(.learning)], in: container, onlyIfEmpty: true)
        }
        try QuarterGoals.correct("Gym", to: .unrelated, in: container)
        #expect(try read().link("  GYM ") == .unrelated)
        let rules = TaggingService(allowsOnDeviceModel: false)
        let corrected = try read()
        #expect(await rules.suggestPillar(title: "Gym", goals: corrected) == .unrelated)
        #expect(await rules.suggestPillar(title: "Open time", goals: corrected) == .review)
        #expect(await rules.suggestPillar(title: "SQL", goals: corrected) == .goal(.learning))
        #expect(try read()[.learning] == goal)
        try QuarterGoals.correct("gym", to: nil, in: container)
        #expect(try read().link("Gym") == .goal(.fitness))
        #expect(try read().link("Meeting") == .review)
        #expect(try read().link("Database interview prep") == .review)
        #expect(try read().link("Debug distributed systems") == .goal(.learning))
        #expect(try read().link("Update resume") == .goal(.pay))
        #expect(try read().link("Dinner with friends") == .goal(.relationships))
        #expect(try read().link("Guitar") == .goal(.personal))
    }

    private func item(_ title: String, _ start: Int, _ end: Int, _ plan: DayLedgerEntry? = nil) -> DayLedgerEntry {
        DayLedgerEntry(title: title, start: Date(timeIntervalSince1970: Double(start * 60)),
                       end: Date(timeIntervalSince1970: Double(end * 60)), sourcePlanID: plan?.id)
    }

    private func report(_ plans: [DayLedgerEntry], _ logs: [DayLedgerEntry]) -> ScheduleDrift {
        let period = DateInterval(start: Date(timeIntervalSince1970: 0), duration: 86400)
        return ScheduleDrift(.init(period: period, plans: plans, actuals: logs), period: period)
    }

    @Test func delayedStudyAndShortenedApplications() throws {
        let study = item("Study", 0, 90)
        let meeting = item("Standup", 90, 120)
        let work = item("Applications", 120, 180)
        let rows = report([study, meeting, work], [
            item("Support", 0, 30), item("Study", 30, 90, study), item("Study", 180, 210, study),
            item("Standup", 90, 135, meeting), item("Applications", 135, 180, work)
        ]).rows
        let row = try #require(rows.first { $0.id == "Study" })
        #expect(row.recovered == 1800)
        #expect(row.starts == [1800])
        #expect(row.delta == 0)
        #expect(rows.first { $0.id == "Meeting" }?.delta == 900)
        #expect(rows.first { $0.id == "Career" }?.delta == -900)
        #expect(rows.first { $0.id == "Other" }?.added == 1800)
    }

    @Test func missingDoesNotImplySkippedAndOverlapsCountOnce() {
        let row = report([item("Study", 0, 40)], [item("Study", 10, 30), item("Study", 20, 50)]).rows.first
        #expect(row?.delta == nil)
        #expect(row?.missing == 1)
        #expect(row?.recorded == 2400)
    }
}
