import Foundation
import SwiftData

public enum Pillar: String, Codable, CaseIterable, Sendable {
    case pay = "Pay", learning = "Learning", fitness = "Fitness"
    case relationships = "Relationships", personal = "Personal life"
}

public struct QuarterGoal: Codable, Equatable, Sendable {
    public let pillar: Pillar
    public var outcome: String
    public var commitment: String

    public init(_ pillar: Pillar, outcome: String = "", commitment: String = "") {
        self.pillar = pillar
        self.outcome = outcome
        self.commitment = commitment
    }
}

public enum GoalLink: Codable, Equatable, Sendable {
    case goal(Pillar), unrelated, review

    public var label: String {
        switch self {
        case .goal(let pillar): pillar.rawValue
        case .unrelated: "No goal"
        case .review: "Needs review"
        }
    }
}

/// Activity titles stay inside encrypted payloads. A correction is a rule for
/// the same title, never a blanket assignment for a whole calendar or category.
public struct QuarterGoals: Sendable {
    private enum Edit: Codable {
        case goal(QuarterGoal)
        case rule(String, GoalLink)
        case item(UUID, GoalLink)
    }

    private var goals: [Pillar: QuarterGoal] = [:]
    private var items: [UUID: GoalLink] = [:]
    private var rules: [String: GoalLink] = [:]
    public init() {}

    public static var descriptor: FetchDescriptor<AnchorContinuityRecord> {
        let name = AnchorContinuityRecords.Domain.quarterGoals.rawValue
        return FetchDescriptor(predicate: #Predicate { $0.domain == name })
    }

    public init(records: [AnchorContinuityRecord]) {
        var latest: [String: AnchorContinuityRecords.Version] = [:]
        for row in records {
            let version = AnchorContinuityRecords.Version(id: row.id, generation: row.generation,
                                                          revision: row.revision, payload: row.payload)
            if latest[row.key]?.precedes(version) != false { latest[row.key] = version }
        }
        for key in latest.keys.sorted() {
            guard let payload = latest[key]?.payload,
                  let edit = try? JSONDecoder().decode(Edit.self, from: payload) else { continue }
            switch edit {
            case .goal(let goal): goals[goal.pillar] = goal
            case .rule(let name, let link): rules[name] = link
            case .item(let id, let link): items[id] = link
            }
        }
    }

    public subscript(_ pillar: Pillar) -> QuarterGoal { goals[pillar] ?? QuarterGoal(pillar) }
    public var isEmpty: Bool { goals.isEmpty }

    public static func save(_ goals: [QuarterGoal], in container: ModelContainer, onlyIfEmpty: Bool = false) throws {
        try AnchorContinuityRecords(container: container).transaction(in: .quarterGoals) { tx in
            if onlyIfEmpty && tx.payloads.keys.contains(where: { $0.hasPrefix("2027Q1.") }) {
                throw CocoaError(.fileWriteFileExists)
            }
            for goal in goals {
                tx.put(try AnchorContinuityRecords.encode(Edit.goal(goal)), for: "2027Q1." + goal.pillar.rawValue)
            }
        }
    }

    /// Priorities receive a new ID when replaced. A checklist item keeps its
    /// ID across renames and daily check-ins. Neither changes a title rule.
    public func assignment(for id: UUID) -> GoalLink? { items[id] }

    public static func assign(_ link: GoalLink?, to id: UUID, in container: ModelContainer) throws {
        let key = "item." + id.uuidString
        try AnchorContinuityRecords(container: container).transaction(in: .quarterGoals, keys: [key]) { tx in
            tx.put(try link.map { try AnchorContinuityRecords.encode(Edit.item(id, $0)) }, for: key)
        }
    }

    public static func correct(_ title: String, to link: GoalLink?, in container: ModelContainer) throws {
        let name = normalize(title)
        guard !name.isEmpty else { return }
        try AnchorContinuityRecords(container: container).transaction(in: .quarterGoals) { tx in
            var keys = tx.payloads.compactMap { key, data -> String? in
                guard case .rule(let value, _) = try? JSONDecoder().decode(Edit.self, from: data),
                      value == name else { return nil }
                return key
            }.sorted()
            let key = keys.popLast() ?? UUID().uuidString
            for duplicate in keys { tx.put(nil, for: duplicate) }
            tx.put(try link.map { try AnchorContinuityRecords.encode(Edit.rule(name, $0)) }, for: key)
        }
    }

    private static func normalize(_ title: String) -> String {
        title.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    public func isManual(_ title: String) -> Bool { rules[Self.normalize(title)] != nil }

    private static let cues: [Pillar: [String]] = [
        .pay: ["job search", "apply for", "job application", "applications", "resume", "salary", "compensation", "interview prep"],
        .learning: ["llm", "llms", "post training", "study", "database", "databases", "distributed systems", "sql", "replication"],
        .fitness: ["gym", "workout", "steps", "walking", "walk", "strength training", "jogging", "running", "yoga", "cycling"],
        .relationships: ["first date", "date night", "friends", "meetup", "dating"],
        .personal: ["trip", "travel", "vacation", "guitar", "hobby", "painting", "photography"]
    ]

    public func link(_ title: String) -> GoalLink {
        let name = Self.normalize(title)
        if let manual = rules[name] { return manual }
        let words = " " + name.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
        let matches = Pillar.allCases.filter { pillar in
            Self.cues[pillar]?.contains { words.contains(" " + $0 + " ") } == true
        }
        if matches.count == 1 { return .goal(matches[0]) }
        if matches.isEmpty && ActivityCategory.isPersonalCare(title) { return .unrelated }
        return .review
    }
}
