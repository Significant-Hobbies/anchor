import CryptoKit
import Foundation
import SwiftData

public enum GoalPillar: String, CaseIterable, Codable, Sendable {
    case wealth, health, relationships, personalFulfillment

    public static let limit = 3

    public var title: String {
        switch self {
        case .wealth: "Wealth"
        case .health: "Health"
        case .relationships: "Relationships"
        case .personalFulfillment: "Personal fulfillment"
        }
    }
}

/// Historical wire name for a goal ID. Never change this when moving a goal.
public struct Pillar: RawRepresentable, Hashable, Codable, Sendable {
    public let rawValue: String
    private init(_ value: String) { rawValue = value }
    public static let pay = Pillar("Pay")
    public static let learning = Pillar("Learning")
    public static let fitness = Pillar("Fitness")
    public static let relationships = Pillar("Relationships")
    public static let personal = Pillar("Personal life")
    public static let presets: [Self] = [.pay, .learning, .fitness, .relationships, .personal]

    public init?(rawValue: String) {
        guard Self.presets.contains(where: { $0.rawValue == rawValue }) ||
                UUID(uuidString: rawValue)?.uuidString == rawValue else { return nil }
        self.rawValue = rawValue
    }

    public static func custom() -> Self { Pillar(UUID().uuidString) }
}

public struct QuarterGoal: Codable, Equatable, Sendable {
    public let pillar: Pillar
    /// Absent on earlier records. Resolve them without rewriting any links.
    public var group: GoalPillar?
    public var resolvedGroup: GoalPillar {
        if let group { return group }
        switch pillar {
        case .pay, .learning: return .wealth
        case .fitness: return .health
        case .relationships: return .relationships
        default: return .personalFulfillment
        }
    }

    public var name: String?
    public var title: String { name ?? (Pillar.presets.contains(pillar) ? pillar.rawValue : "") }
    public var line: String { outcome.split(whereSeparator: \.isNewline).joined(separator: " ") }

    /// Legacy goals can have a separate short label used for automatic tagging.
    public func editing(line: String, group: GoalPillar) -> Self {
        var updated = self
        if name == outcome || title.contains(where: \.isNewline) || title.utf16.count > 240 {
            updated.name = line
        }
        updated.outcome = line
        updated.group = group
        return updated
    }

    public var outcome: String
    public var commitment: String
    /// Stable identity for a goal lifecycle, independent of content revisions.
    public var generation: UUID?

    public init(_ pillar: Pillar, name: String? = nil, outcome: String = "", commitment: String = "", generation: UUID? = nil, group: GoalPillar? = nil) {
        self.group = group
        self.pillar = pillar
        self.name = name
        self.outcome = outcome
        self.commitment = commitment
        self.generation = generation
    }
}

public enum GoalLink: Codable, Hashable, Sendable {
    case goal(Pillar), pillar(GoalPillar), unrelated, review

    public var label: String {
        switch self {
        case .goal(let pillar): Pillar.presets.contains(pillar) ? pillar.rawValue : "Goal"
        case .pillar(let group): group.title
        case .unrelated: "Untagged"
        case .review: "Needs review"
        }
    }
}

/// Activity titles stay inside encrypted payloads. A correction is a rule for
/// the same title, never a blanket assignment for a whole calendar or category.
public struct QuarterGoals: Sendable {
    enum Edit: Codable {
        case automatic(Bool)
        case goal(QuarterGoal)
        case rule(String, GoalLink, generation: UUID? = nil)
        case item(UUID, GoalLink, generation: UUID? = nil)
    }

    public private(set) var automaticReview = true
    private var goals: [Pillar: QuarterGoal] = [:]
    private struct BoundLink: Sendable {
        let link: GoalLink
        let generation: UUID?
    }
    private var generations: [Pillar: UUID] = [:]
    private var legacyGenerations: [Pillar: UUID] = [:]
    private var items: [UUID: BoundLink] = [:]
    private var rules: [String: BoundLink] = [:]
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
        var ruleCandidates: [String: [BoundLink]] = [:]
        for key in latest.keys.sorted() {
            guard let payload = latest[key]?.payload,
                  let edit = try? JSONDecoder().decode(Edit.self, from: payload) else { continue }
            switch edit {
            case .automatic(let enabled): automaticReview = enabled
            case .goal(let goal):
                goals[goal.pillar] = goal
                let generation = latest[key]?.generation ?? 0
                let resolved = goal.generation ?? Self.lineage(key: key, generation: generation)
                generations[goal.pillar] = resolved
                // An old generationless edit cannot prove that it targeted
                // a recreated goal. Only the original legacy lifecycle
                // may accept an unbound reference.
                if goal.generation == nil, generation == 0 { legacyGenerations[goal.pillar] = resolved }
            case .rule(let name, let link, let generation): ruleCandidates[name, default: []].append(BoundLink(link: link, generation: generation))
            case .item(let id, let link, let generation): items[id] = BoundLink(link: link, generation: generation)
            }
        }
        for (name, candidates) in ruleCandidates {
            // A stale generation cannot mask a current concurrent rule.
            rules[name] = candidates.last(where: { active($0) != nil })
        }
    }

    /// Local-only fingerprint. The hosted service receives only a versioned
    /// preference rewrite on a change, never this digest or a title/rule.
    var privateRuleFingerprint: String {
        let values = rules.keys.sorted().compactMap { name -> Data? in
            guard let bound = rules[name] else { return nil }
            return try? AnchorContinuityRecords.encode(Edit.rule(name, bound.link, generation: bound.generation))
        }
        var bytes = Data()
        for value in values {
            bytes.append(value)
            bytes.append(0x0a)
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    var hasPrivateRules: Bool { !rules.isEmpty }

    public var pillars: [Pillar] {
        let custom = goals.keys.filter { !Pillar.presets.contains($0) }.sorted {
            let a = self[$0].title, b = self[$1].title
            return a == b ? $0.rawValue < $1.rawValue : a.localizedStandardCompare(b) == .orderedAscending
        }
        return Pillar.presets.filter { goals[$0] != nil } + custom
    }

    public func ids(in group: GoalPillar) -> [Pillar] {
        pillars.filter { self[$0].resolvedGroup == group }
    }

    public func canAdd(to group: GoalPillar) -> Bool {
        ids(in: group).count < GoalPillar.limit
    }

    public func conflictingGoal(for draft: QuarterGoal) -> QuarterGoal? {
        goals.values.first { other in
            other.pillar != draft.pillar &&
                (Self.normalize(other.title) == Self.normalize(draft.title) ||
                 Self.normalize(other.line) == Self.normalize(draft.line))
        }
    }

    public var modelContext: [String] {
        pillars.flatMap { [$0.rawValue, self[$0].title, self[$0].outcome] }
    }

    public func displayLine(_ link: GoalLink) -> String {
        if case .goal(let id) = link, let goal = goals[id] { return goal.line }
        return label(link)
    }

    public func label(_ link: GoalLink) -> String {
        if case .goal(let pillar) = link { return goals[pillar]?.title ?? GoalLink.review.label }
        return link.label
    }

    public subscript(_ pillar: Pillar) -> QuarterGoal { goals[pillar] ?? QuarterGoal(pillar) }
    public var isEmpty: Bool { goals.isEmpty }

    public enum EditError: Error { case changed, duplicate, invalid, full }

    static func key(_ pillar: Pillar) -> String { "2027Q1." + pillar.rawValue }

    static func existing(_ data: Data?) throws -> QuarterGoal? {
        guard let data else { return nil }
        guard case .goal(let goal) = try JSONDecoder().decode(Edit.self, from: data) else { throw EditError.invalid }
        return goal
    }

    private static func validate(_ goal: QuarterGoal, in tx: AnchorContinuityRecords.Transaction) throws {
        let name = normalize(goal.title)
        guard !name.isEmpty, !goal.outcome.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !["needs review", "no goal", "untagged", "automatic"].contains(name) else { throw EditError.invalid }
        guard !goal.title.contains(where: \.isNewline), goal.title.utf16.count <= 240,
              !goal.outcome.contains(where: \.isNewline) else { throw EditError.invalid }
        var others = 0
        for (key, data) in tx.payloads where key.hasPrefix("2027Q1.") {
            guard let stored = try existing(data), stored.pillar != goal.pillar else { continue }
            if normalize(stored.title) == name { throw EditError.duplicate }
            if stored.resolvedGroup == goal.resolvedGroup { others += 1 }
        }
        if others >= GoalPillar.limit,
           try existing(tx.payloads[key(goal.pillar)])?.resolvedGroup != goal.resolvedGroup {
            throw EditError.full
        }
    }

    public static func commit(_ goal: QuarterGoal, replacing previous: QuarterGoal?, in container: ModelContainer) throws {
        try AnchorContinuityRecords(container: container).transaction(in: .quarterGoals) { tx in
            let key = key(goal.pillar)
            guard try existing(tx.payloads[key]) == previous else { throw EditError.changed }
            try validate(goal, in: tx)
            var saved = goal
            saved.generation = previous?.generation
            tx.put(try AnchorContinuityRecords.encode(Edit.goal(saved)), for: key)
        }
    }

    /// Remove references in the same transaction, leaving planner activity intact.
    public static func delete(_ goal: QuarterGoal, in container: ModelContainer) throws {
        try AnchorContinuityRecords(container: container).transaction(in: .quarterGoals) { tx in
            let key = key(goal.pillar)
            guard try existing(tx.payloads[key]) == goal else { throw EditError.changed }
            for (id, data) in tx.payloads {
                switch try JSONDecoder().decode(Edit.self, from: data) {
                case .rule(_, .goal(let pillar), _), .item(_, .goal(let pillar), _):
                    if pillar == goal.pillar { tx.put(nil, for: id) }
                default: break
                }
            }
            tx.put(nil, for: key)
        }
    }

    public static func save(_ goals: [QuarterGoal], in container: ModelContainer, onlyIfEmpty: Bool = false) throws {
        try AnchorContinuityRecords(container: container).transaction(in: .quarterGoals) { tx in
            if onlyIfEmpty && tx.payloads.keys.contains(where: { $0.hasPrefix("2027Q1.") }) {
                throw CocoaError(.fileWriteFileExists)
            }
            for goal in goals {
                try validate(goal, in: tx)
                let key = key(goal.pillar)
                var saved = goal
                saved.generation = try existing(tx.payloads[key])?.generation
                tx.put(try AnchorContinuityRecords.encode(Edit.goal(saved)), for: key)
            }
        }
    }

    /// Priorities receive a new ID when replaced. A checklist item keeps its
    /// ID across renames and daily check-ins. Neither changes a title rule.
    private func active(_ link: GoalLink?) -> GoalLink? {
        if case .goal(let id) = link, goals[id] == nil { return nil }
        return link
    }

    /// Legacy links have no generation and are valid in the original iCloud
    /// lineage. Migrated/private mirror links always carry a bound generation.
    private func active(_ bound: BoundLink?) -> GoalLink? {
        guard let bound else { return nil }
        if case .goal(let pillar) = bound.link {
            let generation = bound.generation ?? legacyGenerations[pillar]
            guard let generation, generations[pillar] == generation else { return nil }
        }
        return active(bound.link)
    }

    public func generation(for pillar: Pillar) -> UUID? { generations[pillar] }
    func legacyGeneration(for pillar: Pillar) -> UUID? { legacyGenerations[pillar] }

    public func assignment(for id: UUID) -> GoalLink? { active(items[id]) }

    static func lineage(key: String, generation: Int64) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("anchor-quarter-goal-generation-v1\n\(key)\n\(generation)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    private static func boundGeneration(_ link: GoalLink, in tx: AnchorContinuityRecords.Transaction) throws -> UUID? {
        guard case .goal(let pillar) = link else { return nil }
        let key = key(pillar)
        guard let version = tx.version(for: key), let goal = try existing(version.payload) else { throw EditError.changed }
        return goal.generation ?? lineage(key: key, generation: version.generation)
    }

    public static func assign(_ link: GoalLink?, to id: UUID, in container: ModelContainer, expectedGoalGeneration: UUID? = nil) throws {
        let key = "item." + id.uuidString
        try AnchorContinuityRecords(container: container).transaction(in: .quarterGoals) { tx in
            let data = try link.map { link in
                let generation = try boundGeneration(link, in: tx)
                if let expectedGoalGeneration, generation != expectedGoalGeneration { throw EditError.changed }
                return try AnchorContinuityRecords.encode(Edit.item(id, link, generation: generation))
            }
            tx.put(data, for: key)
        }
    }

    public static func correct(_ title: String, to link: GoalLink?, clearingOverride item: UUID? = nil, in container: ModelContainer, expectedGoalGeneration: UUID? = nil) throws {
        let name = normalize(title)
        guard !name.isEmpty else { return }
        try AnchorContinuityRecords(container: container).transaction(in: .quarterGoals) { tx in
            if let item { tx.put(nil, for: "item." + item.uuidString) }
            var keys = tx.payloads.compactMap { key, data -> String? in
                guard case .rule(let value, _, _) = try? JSONDecoder().decode(Edit.self, from: data),
                      value == name else { return nil }
                return key
            }.sorted()
            let key = keys.popLast() ?? UUID().uuidString
            for duplicate in keys { tx.put(nil, for: duplicate) }
            let data = try link.map { link in
                let generation = try boundGeneration(link, in: tx)
                if let expectedGoalGeneration, generation != expectedGoalGeneration { throw EditError.changed }
                return try AnchorContinuityRecords.encode(Edit.rule(name, link, generation: generation))
            }
            tx.put(data, for: key)
        }
    }

    private static func normalize(_ title: String) -> String {
        title.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    public func isManual(_ title: String) -> Bool { active(rules[Self.normalize(title)]) != nil }

    public static func setAutomaticReview(_ enabled: Bool, in container: ModelContainer) throws {
        let key = "automaticReview"
        try AnchorContinuityRecords(container: container).transaction(in: .quarterGoals, keys: [key]) {
            $0.put(try AnchorContinuityRecords.encode(Edit.automatic(enabled)), for: key)
        }
    }

    /// Old records still carry the goal lifecycle. Resolve only current links.
    public func pillarLink(_ link: GoalLink) -> GoalLink {
        guard case .goal(let id) = link else { return link }
        guard let goal = goals[id] else { return .review }
        return .pillar(goal.resolvedGroup)
    }

    public func legacyItems(for goal: QuarterGoal) -> [UUID] {
        items.keys.filter { assignment(for: $0) == .goal(goal.pillar) }
    }

    /// Convert only active legacy links, never stale links to a deleted lifecycle.
    /// Hosted structured items are versioned separately by the journal.
    public static func preserveTags(for goal: QuarterGoal, in container: ModelContainer, includeItems: Bool) throws {
        try AnchorContinuityRecords(container: container).transaction(in: .quarterGoals) { tx in
            let key = key(goal.pillar)
            guard try existing(tx.payloads[key]) == goal, let row = tx.version(for: key) else { throw EditError.changed }
            let current = goal.generation ?? lineage(key: key, generation: row.generation)
            let legacy = goal.generation == nil && row.generation == 0
            let tag = GoalLink.pillar(goal.resolvedGroup)
            for (id, payload) in tx.payloads {
                let update: Edit
                switch try JSONDecoder().decode(Edit.self, from: payload) {
                case .rule(let title, .goal(let target), let generation)
                    where target == goal.pillar && (generation == current || (generation == nil && legacy)):
                    update = .rule(title, tag)
                case .item(let item, .goal(let target), let generation)
                    where includeItems && target == goal.pillar && (generation == current || (generation == nil && legacy)):
                    update = .item(item, tag)
                default: continue
                }
                tx.put(try AnchorContinuityRecords.encode(update), for: id)
            }
        }
    }

    public func pillarAssignment(for id: UUID) -> GoalLink? {
        assignment(for: id).map(pillarLink)
    }

    private static let pillarCues: [GoalPillar: [String]] = [
        .wealth: (cues[.pay] ?? []) + (cues[.learning] ?? []) + [
            "work", "standup", "engineering", "client", "salary", "budget", "investing", "savings",
            "coding", "vibecoding", "learning hours", "career", "pay off", "base pay", "income"],
        .health: (cues[.fitness] ?? []) + [
            "sleep", "run", "swim", "swimming", "meds", "doctor", "dentist", "therapy", "skin care",
            "skincare", "shower", "bath", "breakfast", "lunch", "dinner", "meditation", "kg"],
        .relationships: (cues[.relationships] ?? []) + [
            "dates", "family", "friend", "social interaction", "call mom", "call dad", "parents"],
        .personalFulfillment: (cues[.personal] ?? []) + [
            "games", "game", "tv", "trips", "movie", "movies", "reading", "hobbies", "journal", "fun"]
    ]

    public func pillarMatch(_ title: String) -> GoalLink {
        if isManual(title) { return pillarLink(link(title)) }
        let words = " " + title.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
        let matches = GoalPillar.allCases.filter { group in
            Self.pillarCues[group, default: []].contains { words.contains(" " + $0 + " ") }
        }
        // A social meal is about the people, even when the title names a meal.
        if matches == [.health, .relationships],
           [" lunch ", " dinner ", " breakfast "].contains(where: { words.contains($0) }) {
            return .pillar(.relationships)
        }
        if matches.count == 1 { return .pillar(matches[0]) }
        if matches.count > 1 { return .review }
        return pillarLink(link(title))
    }

    public func resolved(_ title: String, suggestion: GoalLink? = nil) -> GoalLink {
        let base = pillarMatch(title)
        guard base == .review, !isManual(title) else { return base }
        if let suggestion = active(suggestion), suggestion != .review { return pillarLink(suggestion) }
        return automaticReview ? .unrelated : .review
    }

    private static let cues: [Pillar: [String]] = [
        .pay: ["job search", "apply for", "job application", "applications", "resume", "salary", "compensation", "interview prep", "job interview", "job hunt", "career move", "interview with"],
        .learning: ["llm", "llms", "post training", "study", "database", "databases", "distributed systems", "sql", "replication"],
        .fitness: ["gym", "workout", "steps", "walking", "walk", "strength training", "jogging", "running", "yoga", "cycling", "exercise", "strolling", "creatine", "move your body"],
        .relationships: ["first date", "date night", "friends", "meetup", "dating", "social interaction", "reach out to someone"],
        .personal: ["trip", "travel", "vacation", "guitar", "hobby", "painting", "photography", "dance class", "play games", "play game", "gaming"]
    ]

    public func link(_ title: String) -> GoalLink {
        let name = Self.normalize(title)
        if let manual = active(rules[name]) { return manual }
        let words = " " + name.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
        let matches = goals.keys.filter { pillar in
            let label = Self.normalize(self[pillar].title)
            let preset = Pillar.presets.first { Self.normalize($0.rawValue) == label }
            if (preset ?? pillar) == .personal,
               [" games ", " games tv ", " games and tv ", " games chill ", " games and chill ", " game "].contains(words) {
                return true
            }
            if let cues = Self.cues[preset ?? pillar], cues.contains(where: { words.contains(" " + $0 + " ") }) {
                return true
            }
            let phrase = label.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
            return !phrase.isEmpty && words.contains(" " + phrase + " ")
        }
        if matches.count == 1 { return .goal(matches[0]) }
        if matches.isEmpty && ActivityCategory.isPersonalCare(title) { return .unrelated }
        return .review
    }
}
