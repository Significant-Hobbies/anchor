import Foundation

/// A calendar day of saved activity. Scheduled blocks, recorded time and focus
/// each retain their own entries, even when they describe the same activity.
public struct ActivityHistoryDay: Identifiable {
    public let date: Date
    public fileprivate(set) var threeThings: ThreeThingsDay?
    public fileprivate(set) var checklist: DailyChecklist.History.Day?
    public fileprivate(set) var plans: [PlanBlockRecord] = []
    public fileprivate(set) var actuals: [DayLedgerEntry] = []
    public fileprivate(set) var changes: [DivergenceRecord] = []
    public fileprivate(set) var sessions: [SessionRecord] = []
    public fileprivate(set) var interruptions: [DistractionRecord] = []

    public var id: Date { date }
    public var focusedSeconds: Double { sessions.reduce(0) { $0 + $1.focusedSeconds } }
    public var hasSchedule: Bool { !plans.isEmpty || !actuals.isEmpty || !changes.isEmpty }
    public var hasFocus: Bool { !sessions.isEmpty || !interruptions.isEmpty }
}

public struct ActivityHistory {
    public let days: [ActivityHistoryDay]

    public init(
        period: DateInterval,
        priorities: [ThreeThingsHistoryDay],
        checklist: [DailyChecklist.History.Day],
        plans: [PlanBlockRecord],
        actuals: [DayLedgerEntry],
        changes: [DivergenceRecord],
        sessions: [SessionRecord],
        interruptions: [DistractionRecord],
        calendar: Calendar = .current
    ) {
        var byDay: [Date: ActivityHistoryDay] = [:]
        let firstDay = calendar.startOfDay(for: period.start)

        func add<T>(
            _ records: [T], at timestamp: (T) -> Date, from start: Date? = nil,
            _ insert: (inout ActivityHistoryDay, T) -> Void
        ) {
            let lowerBound = start ?? period.start
            for record in records {
                let time = timestamp(record)
                guard time >= lowerBound, time <= period.end else { continue }
                let day = calendar.startOfDay(for: time)
                insert(&byDay[day, default: ActivityHistoryDay(date: day)], record)
            }
        }

        add(priorities, at: \.date, from: firstDay) { $0.threeThings = $1.priorities }
        add(checklist, at: \.date, from: firstDay) { $0.checklist = $1 }
        add(plans.filter { $0.isUnplannedTimeLog != true }.sorted { $0.plannedStart < $1.plannedStart },
            at: \.plannedStart) { $0.plans.append($1) }
        add(actuals.sorted { $0.start < $1.start }, at: \.start) { $0.actuals.append($1) }
        add(changes.sorted { $0.occurredAt < $1.occurredAt }, at: \.occurredAt) { $0.changes.append($1) }
        add(sessions.filter { $0.state == .finished }.sorted { $0.startedAt < $1.startedAt },
            at: \.startedAt) { $0.sessions.append($1) }
        add(interruptions.sorted { $0.capturedAt < $1.capturedAt }, at: \.capturedAt) { $0.interruptions.append($1) }

        days = byDay.values.sorted { $0.date > $1.date }
    }
}
