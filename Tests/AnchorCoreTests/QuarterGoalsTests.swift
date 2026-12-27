import Foundation
import SwiftData
import Testing
@testable import AnchorCore

struct QuarterGoalsTests {
    @MainActor @Test func oldAssignmentsStayWithTheirPillarWhenAGoalIsRemoved() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let goal = QuarterGoal(.pay, outcome: "Save")
        let item = UUID()
        try QuarterGoals.commit(goal, replacing: nil, in: container)
        try QuarterGoals.assign(.goal(.pay), to: item, in: container)
        try QuarterGoals.correct("Custom activity", to: .goal(.pay), in: container)
        try QuarterGoals.preserveTags(for: goal, in: container, includeItems: true)
        try QuarterGoals.delete(goal, in: container)
        let read = try QuarterGoals(records: ModelContext(container).fetch(QuarterGoals.descriptor))
        #expect(read.pillarAssignment(for: item) == .pillar(.wealth))
        #expect(read.resolved("Custom activity") == .pillar(.wealth))
    }

    @MainActor @Test func directPillarsWorkEvenWithoutGoals() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let item = UUID()
        let empty = QuarterGoals()
        #expect(empty.resolved("Gym") == .pillar(.health))
        #expect(empty.resolved("Dinner with friends") == .pillar(.relationships))
        #expect(empty.resolved("Job interview") == .pillar(.wealth))
        #expect(empty.resolved("Games & TV") == .pillar(.personalFulfillment))
        #expect(empty.resolved("Miscellaneous") == .unrelated)
        try QuarterGoals.assign(.pillar(.relationships), to: item, in: container)
        try QuarterGoals.correct("Gym", to: .pillar(.personalFulfillment), in: container)
        let goal = QuarterGoal(.fitness, outcome: "Run")
        try QuarterGoals.commit(goal, replacing: nil, in: container)
        try QuarterGoals.delete(goal, in: container)
        let read = try QuarterGoals(records: ModelContext(container).fetch(QuarterGoals.descriptor))
        #expect(read.pillarAssignment(for: item) == .pillar(.relationships))
        #expect(read.resolved("Gym") == .pillar(.personalFulfillment))
    }

    @Test func editingSingleLinePreservesLegacyLabelsAndCommitments() {
        let old = QuarterGoal(.learning, name: "Study", outcome: "Learn SQL", commitment: "Practice")
        let moved = old.editing(line: old.line, group: .personalFulfillment)
        #expect(moved.name == old.name)
        #expect(moved.commitment == old.commitment)
        #expect(moved.pillar == old.pillar)
        let new = QuarterGoal(.custom(), name: "Run", outcome: "Run", group: .health)
        #expect(new.editing(line: "Run 5 km", group: .health).title == "Run 5 km")
    }

    @MainActor @Test func fourPillarsRetainLinksAndLimitEditsAndImports() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        func read() throws -> QuarterGoals {
            try QuarterGoals(records: ModelContext(container).fetch(QuarterGoals.descriptor))
        }
        let legacy = Pillar.presets.map { QuarterGoal($0, outcome: $0.rawValue) }
        try QuarterGoals.save(legacy, in: container)
        let initial = try read()
        #expect(GoalPillar.allCases.map { initial.ids(in: $0).count } == [2, 1, 1, 1])
        let duplicate = QuarterGoal(.custom(), name: "Pay", outcome: "Pay", group: .health)
        #expect(initial.conflictingGoal(for: duplicate)?.pillar == .pay)
        let item = UUID()
        try QuarterGoals.assign(.goal(.learning), to: item, in: container)
        let third = QuarterGoal(.custom(), name: "Save $500", outcome: "Save $500", group: .wealth)
        let fourth = QuarterGoal(.custom(), name: "Pay off loan", outcome: "Pay off loan", group: .wealth)
        #expect(throws: QuarterGoals.EditError.full) { try QuarterGoals.save([third, fourth], in: container) }
        #expect(try read().pillars.count == 5)
        try QuarterGoals.commit(third, replacing: nil, in: container)
        #expect(try !read().canAdd(to: .wealth))
        var moved = initial[.fitness]
        moved.group = .wealth
        #expect(throws: QuarterGoals.EditError.full) {
            try QuarterGoals.commit(moved, replacing: initial[.fitness], in: container)
        }
        var learning = initial[.learning]
        learning.group = .personalFulfillment
        try QuarterGoals.commit(learning, replacing: initial[.learning], in: container)
        #expect(try read().assignment(for: item) == .goal(.learning))
        try QuarterGoals.commit(fourth, replacing: nil, in: container)
        var invalid = third
        invalid.outcome = "Two\nlines"
        #expect(throws: QuarterGoals.EditError.invalid) {
            try QuarterGoals.commit(invalid, replacing: third, in: container)
        }
    }

    @MainActor @Test func correctionsAndOutcomesSurviveFreshContext() async throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        func read() throws -> QuarterGoals {
            try QuarterGoals(records: ModelContext(container).fetch(QuarterGoals.descriptor))
        }
        let goal = QuarterGoal(.learning, outcome: "Build a search engine", commitment: "Debug one query")
        let defaults = Pillar.presets.map { $0 == .learning ? goal : QuarterGoal($0, outcome: $0.rawValue) }
        try QuarterGoals.save(defaults, in: container, onlyIfEmpty: true)
        #expect(throws: CocoaError.self) {
            try QuarterGoals.save([QuarterGoal(.learning)], in: container, onlyIfEmpty: true)
        }
        try QuarterGoals.correct("Gym", to: .unrelated, in: container)
        #expect(try read().link("  GYM ") == .unrelated)
        let rules = TaggingService(allowsOnDeviceModel: false)
        let corrected = try read()
        #expect(await rules.suggestPillar(title: "Gym", goals: corrected) == .unrelated)
        #expect(await rules.suggestPillar(title: "Open time", goals: corrected) == .review)
        #expect(await rules.suggestPillar(title: "SQL", goals: corrected) == .pillar(.wealth))
        #expect(try read()[.learning] == goal)
        try QuarterGoals.correct("gym", to: nil, in: container)
        #expect(try read().link("Gym") == .goal(.fitness))
        #expect(try read().link("Meeting") == .review)
        #expect(try read().link("Database interview prep") == .review)
        #expect(try read().link("Debug distributed systems") == .goal(.learning))
        #expect(try read().link("Update resume") == .goal(.pay))
        #expect(try read().link("Dinner with friends") == .goal(.relationships))
        for title in ["Games", "Games & TV", "Games and chill", "Play Game", "Gaming"] {
            #expect(try read().resolved(title, suggestion: .unrelated) == .pillar(.personalFulfillment))
        }
        try QuarterGoals.correct("Games", to: .unrelated, in: container)
        #expect(try read().link("Games") == .unrelated)
        #expect(try read().link("Guitar") == .goal(.personal))
    }

    @MainActor @Test func checklistAndPriorityAssignmentsAreIndependent() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        func read() throws -> QuarterGoals {
            try QuarterGoals(records: ModelContext(container).fetch(QuarterGoals.descriptor))
        }
        try QuarterGoals.save(Pillar.presets.map { QuarterGoal($0, outcome: $0.rawValue) }, in: container)
        let date = DailyChecklist.dateKey(for: Date())
        let store = ThreeThingsStore(container: container)
        let empty = try #require(try store.load(days: [date])[date])
        let day = try store.saveTitles([0: "Practice"], from: empty)
        let priority = try #require(day.things[0])
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let checklist = DailyChecklistStore(storeURL: folder.appending(path: "test.store"), container: container)
        let recurring = try #require(try checklist.add("Practice").items.first)
        try QuarterGoals.correct("Practice", to: .goal(.fitness), in: container)
        try QuarterGoals.assign(.goal(.learning), to: priority.id, in: container)
        try QuarterGoals.assign(.goal(.personal), to: recurring.id, in: container)
        let checked = try store.setDone(true, slot: 0, expectedID: priority.id, on: date)
        let completed = try #require(checked.things[0])
        #expect(completed.isDone)
        #expect(try read().assignment(for: completed.id) == .goal(.learning))
        let renamed = try checklist.rename(recurring.id, to: "Practice guitar")
        let updated = try #require(renamed.items.first)
        #expect(try read().assignment(for: updated.id) == .goal(.personal))
        #expect(try read().link("Practice") == .goal(.fitness))
        let replacement = try store.saveTitles([0: "New activity"], from: checked)
        let newID = try #require(replacement.things[0]?.id)
        #expect(try read().assignment(for: newID) == nil)
        try QuarterGoals.assign(.unrelated, to: recurring.id, in: container)
        #expect(try read().assignment(for: recurring.id) == .unrelated)
        try QuarterGoals.assign(nil, to: recurring.id, in: container)
        #expect(try read().assignment(for: recurring.id) == nil)
    }

    @MainActor @Test func goalLifecycleKeepsLinksOnRenameAndDetachesOnlyDeletedGoal() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        func read() throws -> QuarterGoals {
            try QuarterGoals(records: ModelContext(container).fetch(QuarterGoals.descriptor))
        }
        let legacy = Data(#"{"pillar":"Fitness","outcome":"Run 5K","commitment":"Run twice"}"#.utf8)
        let fitness = try JSONDecoder().decode(QuarterGoal.self, from: legacy)
        #expect(fitness.pillar == .fitness)
        try QuarterGoals.save([fitness], in: container)
        let original = QuarterGoal(.custom(), name: "Music", outcome: "Play live", commitment: "Practice twice")
        try QuarterGoals.commit(original, replacing: nil, in: container)
        #expect(try read().pillars.count == 2)
        #expect(try read().link("Music lesson") == .goal(original.pillar))
        #expect(throws: QuarterGoals.EditError.duplicate) {
            try QuarterGoals.commit(QuarterGoal(.custom(), name: " MUSIC ", outcome: "Learn"),
                                    replacing: nil, in: container)
        }
        let item = UUID()
        try QuarterGoals.correct("Rehearsal", to: .goal(original.pillar), in: container)
        try QuarterGoals.assign(.goal(original.pillar), to: item, in: container)
        try QuarterGoals.correct("Run club", to: .goal(.fitness), in: container)
        var updated = original
        updated.name = "Performance"
        updated.outcome = "Play a festival"
        try QuarterGoals.commit(updated, replacing: original, in: container)
        let renamed = try read()
        #expect(renamed.label(renamed.link("REHEARSAL")) == "Performance")
        #expect(renamed.assignment(for: item) == .goal(original.pillar))
        #expect(throws: QuarterGoals.EditError.changed) { try QuarterGoals.delete(original, in: container) }
        try QuarterGoals.delete(updated, in: container)
        let after = try read()
        #expect(after.pillars == [.fitness])
        #expect(after.link("Rehearsal") == .review)
        #expect(after.assignment(for: item) == nil)
        #expect(after.link("Run club") == .goal(.fitness))
        #expect(throws: QuarterGoals.EditError.changed) {
            try QuarterGoals.commit(original, replacing: updated, in: container)
        }
        try QuarterGoals.delete(fitness, in: container)
        #expect(try read().link("Gym") == .review)
        #expect(try read().isEmpty)
    }

    @MainActor @Test func reviewRuleAppliesImmediatelyWithoutReplacingIndependentItems() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let first = UUID(), second = UUID()
        try QuarterGoals.save([QuarterGoal(.learning, outcome: "Learn systems")], in: container)
        try QuarterGoals.assign(.review, to: first, in: container)
        try QuarterGoals.assign(.unrelated, to: second, in: container)
        try QuarterGoals.correct("Book club", to: .goal(.learning), clearingOverride: first, in: container)
        let read = try QuarterGoals(records: ModelContext(container).fetch(QuarterGoals.descriptor))
        #expect(read.link("  BOOK   club ") == .goal(.learning))
        #expect(read.link("Book club party") == .review)
        #expect(read.assignment(for: first) == nil)
        #expect(read.assignment(for: second) == .unrelated)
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

extension QuarterGoalsTests {
    @MainActor @Test func automaticReviewRespectsCorrectionsAndCanBeReversed() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        func read() throws -> QuarterGoals {
            try QuarterGoals(records: ModelContext(container).fetch(QuarterGoals.descriptor))
        }
        try QuarterGoals.save([QuarterGoal(.fitness, outcome: "Run")], in: container)
        #expect(try read().resolved("Exercise today") == .pillar(.health))
        #expect(try read().resolved("Generic") == .unrelated)
        #expect(try read().resolved("Generic", suggestion: .goal(.fitness)) == .pillar(.health))
        try QuarterGoals.correct("Workout", to: .review, in: container)
        #expect(try read().resolved("Workout", suggestion: .goal(.fitness)) == .review)
        try QuarterGoals.setAutomaticReview(false, in: container)
        #expect(try read().resolved("Generic") == .review)
        #expect(try read().resolved("Exercise today") == .pillar(.health))
    }

    @Test func recordedGoalTimeClipsAndSplitsConcurrentGoalsOnce() {
        let start = Date(timeIntervalSince1970: 0)
        func row(_ title: String, _ a: Double, _ b: Double) -> DayLedgerEntry {
            .init(title: title, start: start.addingTimeInterval(a), end: start.addingTimeInterval(b))
        }
        let entries = [row("A", -60, 90), row("A", 0, 60), row("B", 30, 150), row("C", 120, 300)]
        let time = AnalyticsEngine().goalTime(entries, in: DateInterval(start: start, duration: 120)) {
            $0 == "A" ? .goal(.pay) : .unrelated
        }
        #expect(time == [.goal(.pay): 60, .unrelated: 60])
    }
}
