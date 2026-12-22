import Foundation
import SwiftData

public struct ThreeThingsDay: Equatable, Sendable {
    public struct Thing: Codable, Equatable, Sendable {
        public let id: UUID
        public let title: String
        public var isDone: Bool
    }

    public static let slots = 0..<3

    public let dateKey: String
    public fileprivate(set) var things: [Int: Thing] = [:]

    public var completedCount: Int { things.values.count(where: \.isDone) }
}

public struct ThreeThingsHistoryDay: Equatable, Sendable, Identifiable {
    public let date: Date
    public let priorities: ThreeThingsDay
    public var id: Date { date }
}

public struct ThreeThingsSummary: Equatable, Sendable {
    public let set: Int
    public let done: Int
    public let daysPlanned: Int
    public let allThreeDone: Int

    public init(_ days: [ThreeThingsHistoryDay]) {
        set = days.reduce(0) { $0 + $1.priorities.things.count }
        done = days.reduce(0) { $0 + $1.priorities.completedCount }
        daysPlanned = days.count { !$0.priorities.things.isEmpty }
        allThreeDone = days.count { $0.priorities.completedCount == ThreeThingsDay.slots.count }
    }
}

/// Stores each dated slot independently in the private planner store so edits to
/// different priorities can merge. The date is fixed when an editor opens.
@MainActor
public struct ThreeThingsStore {
    private let records: AnchorContinuityRecords

    public enum EditError: Error {
        case changedElsewhere
    }

    public init(container: ModelContainer) {
        records = AnchorContinuityRecords(container: container)
    }

    public func load(days: [String]) throws -> [String: ThreeThingsDay] {
        let keys = days.flatMap { day in ThreeThingsDay.slots.map { Self.key(day, $0) } }
        return try records.transaction(in: .threeThings, keys: keys) { transaction in
            var result: [String: ThreeThingsDay] = [:]
            for day in days { result[day] = try snapshot(day, from: transaction.payloads) }
            return result
        }
    }

    public func history(in period: DateInterval, timeZone: TimeZone = .current) throws -> [ThreeThingsHistoryDay] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let start = calendar.startOfDay(for: period.start)
        let end = calendar.startOfDay(for: period.end)
        return try records.transaction(in: .threeThings) { transaction in
            let payloads = transaction.payloads
            let keys = Set(payloads.keys.compactMap { $0.split(separator: "/").first.map(String.init) })
            return try keys.compactMap { key in
                guard let date = DailyChecklist.date(forKey: key, calendar: calendar),
                      date >= start, date <= end else { return nil }
                let day = try snapshot(key, from: payloads)
                return day.things.isEmpty ? nil : ThreeThingsHistoryDay(date: date, priorities: day)
            }.sorted { $0.date > $1.date }
        }
    }

    public func saveTitles(_ titles: [Int: String], from original: ThreeThingsDay) throws -> ThreeThingsDay {
        try update(original.dateKey) { current, transaction in
            try applyTitles(titles, from: original, current: &current, transaction: &transaction)
        }
    }

    private func applyTitles(_ titles: [Int: String], from original: ThreeThingsDay,
                             current: inout ThreeThingsDay, transaction: inout AnchorContinuityRecords.Transaction) throws {
        for slot in ThreeThingsDay.slots {
            guard let draft = titles[slot] else { continue }
            let title = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            let previous = original.things[slot]
            guard title != (previous?.title ?? "") else { continue }

            let latest = current.things[slot]
            guard latest?.id == previous?.id else {
                if title == (latest?.title ?? "") { continue }
                throw EditError.changedElsewhere
            }
            let thing = title.isEmpty ? nil : ThreeThingsDay.Thing(id: UUID(), title: title, isDone: false)
            let payload = try thing.map { try AnchorContinuityRecords.encode($0) }
            transaction.put(payload, for: Self.key(original.dateKey, slot))
            current.things[slot] = thing
        }
    }

    public func setDone(_ isDone: Bool, slot: Int, expectedID: UUID, on day: String) throws -> ThreeThingsDay {
        try update(day) { current, transaction in
            try applyDone(isDone, slot: slot, expectedID: expectedID, current: &current, transaction: &transaction)
        }
    }

    private func applyDone(_ isDone: Bool, slot: Int, expectedID: UUID,
                           current: inout ThreeThingsDay, transaction: inout AnchorContinuityRecords.Transaction) throws {
        guard var thing = current.things[slot], thing.id == expectedID else {
            throw EditError.changedElsewhere
        }
        thing.isDone = isDone
        transaction.put(try AnchorContinuityRecords.encode(thing), for: Self.key(current.dateKey, slot))
        current.things[slot] = thing
    }

    #if !os(watchOS)
    func agentRead(day: String) throws -> ThreeThingsDay {
        let keys = ThreeThingsDay.slots.map { Self.key(day, $0) }
        return try snapshot(day, from: records.readPayloads(in: .threeThings, keys: keys))
    }

    /// Validate against the current committed day inside the same continuation
    /// transaction that writes the new slot. Remote edits cannot rebase a stale
    /// observation onto a replacement priority or completion.
    func applyAgentTitle(_ title: String, slot: Int, day: String, expectedVersion: String) throws -> [UUID] {
        var affected: [UUID] = []
        _ = try update(day) { current, transaction in
            guard try AnchorNativeRecords.threeThingsVersion(current) == expectedVersion else { throw AnchorCommandError.stale }
            let original = current
            try applyTitles([slot: title], from: original, current: &current, transaction: &transaction)
            if original.things[slot] != current.things[slot], let id = current.things[slot]?.id ?? original.things[slot]?.id {
                affected = [id]
            }
        }
        return affected
    }

    func applyAgentDone(_ isDone: Bool, slot: Int, day: String, expectedVersion: String) throws -> [UUID] {
        var affected: [UUID] = []
        _ = try update(day) { current, transaction in
            guard try AnchorNativeRecords.threeThingsVersion(current) == expectedVersion else { throw AnchorCommandError.stale }
            guard let original = current.things[slot] else { throw AnchorCommandError.reference }
            try applyDone(isDone, slot: slot, expectedID: original.id, current: &current, transaction: &transaction)
            if original.isDone != isDone { affected = [original.id] }
        }
        return affected
    }
    #endif

    private func update(
        _ day: String,
        _ edit: (inout ThreeThingsDay, inout AnchorContinuityRecords.Transaction) throws -> Void
    ) throws -> ThreeThingsDay {
        let keys = ThreeThingsDay.slots.map { Self.key(day, $0) }
        return try records.transaction(in: .threeThings, keys: keys) { transaction in
            var current = try snapshot(day, from: transaction.payloads)
            try edit(&current, &transaction)
            return current
        }
    }

    private func snapshot(_ day: String, from payloads: [String: Data]) throws -> ThreeThingsDay {
        var result = ThreeThingsDay(dateKey: day)
        for slot in ThreeThingsDay.slots {
            if let payload = payloads[Self.key(day, slot)] {
                result.things[slot] = try JSONDecoder().decode(ThreeThingsDay.Thing.self, from: payload)
            }
        }
        return result
    }

    private static func key(_ day: String, _ slot: Int) -> String {
        "\(day)/\(slot)"
    }
}
