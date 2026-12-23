import Foundation

/// A concrete, editable starting point for turning a chosen direction into a
/// recurring habit. These are deliberately local and deterministic: the owner
/// sees a useful suggestion even when Apple Intelligence is unavailable.
public struct HabitSuggestion: Sendable, Equatable, Identifiable {
    public var direction: LifeDirection
    public var title: String
    public var startMinutesFromMidnight: Int
    public var plannedMinutes: Int

    public var id: LifeDirection { direction }

    public init(
        direction: LifeDirection,
        title: String,
        startMinutesFromMidnight: Int,
        plannedMinutes: Int
    ) {
        self.direction = direction
        self.title = title
        self.startMinutesFromMidnight = startMinutesFromMidnight
        self.plannedMinutes = plannedMinutes
    }
}

public extension LifeDirection {
    var habitSuggestion: HabitSuggestion {
        switch self {
        case .sleep:
            HabitSuggestion(direction: self, title: "Wind-down routine", startMinutesFromMidnight: 22 * 60, plannedMinutes: 30)
        case .presence:
            HabitSuggestion(direction: self, title: "Screen-free pause", startMinutesFromMidnight: 12 * 60 + 30, plannedMinutes: 10)
        case .relationships:
            HabitSuggestion(direction: self, title: "Reach out to someone", startMinutesFromMidnight: 19 * 60, plannedMinutes: 20)
        case .creativity:
            HabitSuggestion(direction: self, title: "Make something", startMinutesFromMidnight: 18 * 60 + 30, plannedMinutes: 30)
        case .movement:
            HabitSuggestion(direction: self, title: "Move your body", startMinutesFromMidnight: 7 * 60 + 30, plannedMinutes: 30)
        case .calm:
            HabitSuggestion(direction: self, title: "Quiet reset", startMinutesFromMidnight: 8 * 60, plannedMinutes: 10)
        case .focus:
            HabitSuggestion(direction: self, title: "Deep focus block", startMinutesFromMidnight: 9 * 60, plannedMinutes: 45)
        case .selfTrust:
            HabitSuggestion(direction: self, title: "Keep one promise", startMinutesFromMidnight: 8 * 60 + 30, plannedMinutes: 20)
        }
    }
}

/// Picks the block Focus should put in front of the owner now.
public struct ScheduledFocusResolver: Sendable {
    public init() {}

    public func nextBlock(
        from blocks: [PlanBlockRecord],
        recorded: Set<UUID> = [],
        now: Date = Date(),
        calendar: Calendar = .current,
        currentOnly: Bool = false
    ) -> PlanBlockRecord? {
        let open = blocks
            .filter { block in
                let inSlot = block.plannedStart <= now && now < block.plannedStart.addingTimeInterval(TimeInterval(block.plannedSeconds))
                return (currentOnly ? inSlot : calendar.isDate(block.plannedStart, inSameDayAs: now))
                    && isOpen(block, recorded: recorded, now: now)
            }
            .sorted(by: comesFirst)

        if let active = open.first(where: { $0.state == .inProgress }) { return active }
        if let current = open.first(where: {
            $0.plannedStart <= now
                && now < $0.plannedStart.addingTimeInterval(TimeInterval($0.plannedSeconds))
        }) { return current }
        return open.first { $0.plannedStart > now }
    }

    public func nextAppointment(from blocks: [PlanBlockRecord], recorded: Set<UUID>, now: Date) -> PlanBlockRecord? {
        blocks.filter { $0.plannedStart > now && $0.state != .inProgress && isOpen($0, recorded: recorded, now: now) }
            .min(by: comesFirst)
    }

    private func comesFirst(_ lhs: PlanBlockRecord, _ rhs: PlanBlockRecord) -> Bool {
        if lhs.plannedStart != rhs.plannedStart { return lhs.plannedStart < rhs.plannedStart }
        return lhs.externalEventKey != nil && rhs.externalEventKey == nil
    }

    private func isOpen(_ block: PlanBlockRecord, recorded: Set<UUID>, now: Date) -> Bool {
        guard block.isUnplannedTimeLog != true, block.state != .skipped, block.state != .moved else { return false }
        if block.externalEventKey != nil {
            if block.plannedSeconds >= 86_400 { return block.state == .inProgress && !recorded.contains(block.id) }
            // Checking off a reminder early does not cancel the calendar appointment.
            if block.plannedStart > now { return true }
        }
        return block.state != .completed && !recorded.contains(block.id)
    }
}
