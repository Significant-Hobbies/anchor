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

    public func saveTitles(_ titles: [Int: String], from original: ThreeThingsDay) throws -> ThreeThingsDay {
        try update(original.dateKey) { current, transaction in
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
    }

    public func setDone(_ isDone: Bool, slot: Int, expectedID: UUID, on day: String) throws -> ThreeThingsDay {
        try update(day) { current, transaction in
            guard var thing = current.things[slot], thing.id == expectedID else {
                throw EditError.changedElsewhere
            }
            thing.isDone = isDone
            transaction.put(try AnchorContinuityRecords.encode(thing), for: Self.key(day, slot))
            current.things[slot] = thing
        }
    }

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
