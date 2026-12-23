#if !os(watchOS)
import Foundation
import SwiftData

/// The safe read versions include the exact current day decision or habit
/// completion, its current schedule rule, and any existing placed occurrence.
/// The day-level baseline is compared before a confirmation is saved.
@MainActor
struct AnchorPlannerDayCommands {
    let context: ModelContext
    let calendar: Calendar
    let day: Date
    let dayKey: String
    let timeZone: String

    func read(habitID: UUID?) throws -> [String: Any] {
        var snapshot: [String: Any] = ["day": dayKey, "timeZone": timeZone]
        if let habitID {
            let habit = try findHabit(habitID)
            let completion = try findCompletion(habitID)
            let placed = try findPlacedBlock(habitID)
            snapshot["kind"] = "habit"
            snapshot["habit"] = try AnchorNativeRecords.row(habit)
            snapshot["completion"] = try completion.map(AnchorNativeRecords.row) as Any? ?? NSNull()
            snapshot["placedBlock"] = try placed.map(AnchorNativeRecords.row) as Any? ?? NSNull()
            snapshot["version"] = try AnchorNativeRecords.version(snapshot)
        } else {
            let confirmation = try findConfirmation()
            snapshot["kind"] = "confirmation"
            snapshot["confirmation"] = try confirmation.map(AnchorNativeRecords.row) as Any? ?? NSNull()
            var precondition = snapshot
            precondition["baseline"] = try DailyPlanService(context: context, calendar: calendar).baselineRevision()
            snapshot["version"] = try AnchorNativeRecords.version(precondition)
        }
        return snapshot
    }

    func apply(_ command: AnchorDeviceCommand, now: Date) throws -> [UUID] {
        let args = command.args
        guard try read(habitID: args.habitID)["version"] as? String == args.expectedVersion else {
            throw AnchorCommandError.stale
        }
        switch command.action {
        case .recordDayConfirmation:
            let result = try DailyPlanService(context: context, calendar: calendar).record(args.decision!, for: day, at: now)
            return [result.id]
        case .setHabitCompleted:
            let habit = try findHabit(args.habitID!)
            guard habit.isActiveBehaviorHabit, habit.applies(to: day, calendar: calendar),
                  day <= calendar.startOfDay(for: now) else { throw AnchorCommandError.protected }
            let result = try HabitDayService(context: context, calendar: calendar)
                .setCompleted(args.checked!, habitID: habit.id, on: day, at: now)
            return [result.id]
        case .placeHabit:
            let habit = try findHabit(args.habitID!)
            guard habit.isActiveBehaviorHabit, habit.applies(to: day, calendar: calendar),
                  calendar.isDate(args.plannedStart!, inSameDayAs: day) else { throw AnchorCommandError.protected }
            if try findPlacedBlock(habit.id) != nil { return [] }
            let id = args.blockID!
            guard try context.fetchCount(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.id == id })) == 0 else {
                throw AnchorCommandError.stale
            }
            let block = try HabitDayService(context: context, calendar: calendar)
                .place(habit, on: day, at: args.plannedStart!, plannedSeconds: args.plannedSeconds!, id: id)
            return [block.id]
        default:
            throw AnchorCommandError.invalidArguments
        }
    }

    private func findHabit(_ id: UUID) throws -> ScheduleTemplate {
        let matches = try context.fetch(FetchDescriptor<ScheduleTemplate>(predicate: #Predicate { $0.id == id }))
        guard matches.count == 1, let habit = matches.first, habit.isBehaviorHabit else { throw AnchorCommandError.reference }
        return habit
    }

    private func findCompletion(_ id: UUID) throws -> HabitCompletion? {
        let matches = try context.fetch(FetchDescriptor<HabitCompletion>(predicate: #Predicate { $0.habitID == id }))
            .filter { calendar.isDate($0.day, inSameDayAs: day) }
        guard matches.count <= 1 else { throw AnchorCommandError.protected }
        return matches.first
    }

    private func findPlacedBlock(_ id: UUID) throws -> PlanBlock? {
        let matches = try context.fetch(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.templateID == id }))
            .filter { calendar.isDate($0.templateOccurrenceDay ?? $0.plannedStart, inSameDayAs: day) }
        guard matches.count <= 1 else { throw AnchorCommandError.protected }
        return matches.first
    }

    private func findConfirmation() throws -> DayPlanConfirmation? {
        let matches = try context.fetch(FetchDescriptor<DayPlanConfirmation>())
            .filter { calendar.isDate($0.day, inSameDayAs: day) }
        guard matches.count <= 1 else { throw AnchorCommandError.protected }
        return matches.first
    }

    static func make(context: ModelContext, dayKey: String, timeZone: String) throws -> Self {
        guard let zone = TimeZone(identifier: timeZone), let nativeKey = AnchorNativeRecords.nativeDayKey(dayKey) else {
            throw AnchorCommandError.invalidArguments
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard let date = DailyChecklist.date(forKey: nativeKey, calendar: calendar) else { throw AnchorCommandError.invalidArguments }
        return Self(context: context, calendar: calendar, day: date, dayKey: dayKey, timeZone: timeZone)
    }
}
#endif
