#if !os(watchOS)
import Foundation
import SwiftData

extension Pillar {
    public var hostedToken: String {
        switch self {
        case .pay: "pay"
        case .learning: "learning"
        case .fitness: "fitness"
        case .relationships: "relationships"
        case .personal: "personal"
        default: rawValue.lowercased()
        }
    }

    init?(hostedToken: String) {
        if let preset = Self.presets.first(where: { $0.hostedToken == hostedToken }) {
            self = preset
        } else if let id = UUID(uuidString: hostedToken), id.uuidString.lowercased() == hostedToken,
            let pillar = Self(rawValue: id.uuidString)
        {
            self = pillar
        } else {
            return nil
        }
    }
}

/// Migration of the encrypted quarterly Goals domain. Only explicitly
/// approved goal definitions, structured item links and review preference
/// use the hosted journal. Raw source revisions stay in the private mirror.
@MainActor enum AnchorHostedQuarterGoals {
    static let quarter = "2027Q1"
    static let semanticKinds: Set<String> = [
        "quarterGoal", "quarterGoalAssignment", "quarterGoalPreference", "quarterActivityAttribution",
        "routineOccurrenceExclusion", "planRemoval",
    ]

    struct GoalFields: Codable {
        let quarter: String
        let pillarID: String
        let name: String?
        let group: GoalPillar?
        let outcome: String
        let commitment: String
        let generation: UUID

        var goal: QuarterGoal? {
            Pillar(hostedToken: pillarID).map {
                QuarterGoal($0, name: name, outcome: outcome, commitment: commitment, generation: generation, group: group)
            }
        }
    }

    struct LinkFields: Codable {
        let itemKind: String
        let itemID: String
        let link: String
        let pillarID: String?
        let goalGeneration: UUID?
    }

    struct PrivateRow: Codable, Equatable {
        enum Role: String, Codable { case rule, privateItem, archive }
        let id: UUID
        let key: String
        let generation: Int64
        let revision: Int64
        let originalPayload: Data?
        let effectivePayload: Data?
        let role: Role
    }

    private static func version(_ row: AnchorContinuityRecord) -> AnchorContinuityRecords.Version {
        .init(id: row.id, generation: row.generation, revision: row.revision, payload: row.payload)
    }

    private static func latest(_ rows: [AnchorContinuityRecord]) throws -> [String: AnchorContinuityRecord] {
        guard Set(rows.map(\.id)).count == rows.count else { throw AnchorHostedProjection.Error.duplicateIdentity }
        var result: [String: AnchorContinuityRecord] = [:]
        for row in rows {
            // Preserve source history, and fail closed even if the current
            // winner decodes when an older encrypted revision does not.
            _ = try checkedEdit(row)
            if let prior = result[row.key], !version(prior).precedes(version(row)) { continue }
            result[row.key] = row
        }
        return result
    }

    private static func checkedEdit(_ row: AnchorContinuityRecord) throws -> QuarterGoals.Edit? {
        guard row.generation >= 0, row.revision >= 0 else { throw AnchorHostedProjection.Error.invalidSource }
        let goalPrefix = quarter + "."
        let knownKey =
            row.key == "automaticReview"
            || (row.key.hasPrefix(goalPrefix) && Pillar(rawValue: String(row.key.dropFirst(goalPrefix.count))) != nil)
            || (row.key.hasPrefix("item.")
                && UUID(uuidString: String(row.key.dropFirst(5)))?.uuidString == String(row.key.dropFirst(5)))
            || UUID(uuidString: row.key)?.uuidString == row.key
        guard knownKey else { throw AnchorHostedProjection.Error.invalidSource }
        guard let payload = row.payload else { return nil }
        let edit = try JSONDecoder().decode(QuarterGoals.Edit.self, from: payload)
        switch edit {
        case .automatic: guard row.key == "automaticReview" else { throw AnchorHostedProjection.Error.invalidSource }
        case .goal(let goal):
            guard row.key == QuarterGoals.key(goal.pillar) else { throw AnchorHostedProjection.Error.invalidSource }
        case .item(let id, _, _):
            guard row.key == "item." + id.uuidString else { throw AnchorHostedProjection.Error.invalidSource }
        case .rule(let title, _, _):
            guard UUID(uuidString: row.key)?.uuidString == row.key, !title.isEmpty else {
                throw AnchorHostedProjection.Error.invalidSource
            }
        }
        return edit
    }

    static func itemIdentities(_ records: [AnchorHostedRecord]) throws -> [UUID: String] {
        var result: [UUID: String] = [:]
        for record in records where record.kind == "threeThing" || record.kind == "checklistItem" {
            guard let payload = record.payload else { continue }
            let identity: String
            if record.kind == "threeThing" {
                guard let fields = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                    let value = fields["thingID"] as? String
                else { throw AnchorHostedProjection.Error.invalidSource }
                identity = value
            } else {
                identity = record.id
            }
            guard let id = UUID(uuidString: identity), result[id] == nil else {
                throw AnchorHostedProjection.Error.duplicateIdentity
            }
            result[id] = record.kind
        }
        return result
    }

    static func safeProjection(context: ModelContext, records: [AnchorHostedRecord]) throws -> [AnchorHostedRecord] {
        let rows = try context.fetch(QuarterGoals.descriptor)
        let winners = try latest(rows)
        let goals = QuarterGoals(records: rows)
        let itemKinds = try itemIdentities(records)
        guard try privateTextItems(context: context).isDisjoint(with: itemKinds.keys) else {
            throw AnchorHostedProjection.Error.duplicateIdentity
        }
        var projected: [AnchorHostedRecord] = []
        for row in winners.values {
            let edit = try checkedEdit(row)
            if row.key.hasPrefix(quarter + ".") {
                guard let pillar = Pillar(rawValue: String(row.key.dropFirst(quarter.count + 1))) else {
                    throw AnchorHostedProjection.Error.invalidSource
                }
                var fields: [String: Any]?
                if case .goal(let goal) = edit {
                    guard let generation = goals.generation(for: pillar), !goal.title.isEmpty,
                        !goal.outcome.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    else { throw AnchorHostedProjection.Error.invalidSource }
                    fields = [
                        "quarter": quarter, "pillarID": pillar.hostedToken, "name": goal.name as Any? ?? NSNull(),
                        "outcome": goal.outcome, "commitment": goal.commitment,
                        "generation": generation.uuidString.lowercased(),
                    ]
                    fields?["group"] = goal.group?.rawValue
                } else {
                    fields = nil
                }
                projected.append(try .init(kind: "quarterGoal", id: quarter + "/" + pillar.hostedToken, fields: fields))
            } else if row.key == "automaticReview" {
                let fields: [String: Any]?
                if case .automatic(let enabled) = edit { fields = ["enabled": enabled] } else { fields = nil }
                projected.append(try .init(kind: "quarterGoalPreference", id: row.key, fields: fields))
            } else if row.key.hasPrefix("item."), let id = UUID(uuidString: String(row.key.dropFirst(5))),
                let kind = itemKinds[id]
            {
                // A stale generation is logically Automatic. The original
                // raw revision is preserved in the encrypted source archive.
                let fields = goals.assignment(for: id).map {
                    linkFields($0, goals: goals).merging(["itemKind": kind, "itemID": id.uuidString.lowercased()]) {
                        a, _ in a
                    }
                }
                projected.append(
                    try .init(kind: "quarterGoalAssignment", id: id.uuidString.lowercased(), fields: fields))
            }
        }
        return projected
    }

    static func linkFields(_ link: GoalLink, goals: QuarterGoals) -> [String: Any] {
        switch link {
        case .goal(let pillar):
            return [
                "link": "goal", "pillarID": pillar.hostedToken,
                "goalGeneration": goals.generation(for: pillar)?.uuidString.lowercased() as Any? ?? NSNull(),
            ]
        case .pillar(let group): return ["link": "pillar", "pillarID": group.rawValue, "goalGeneration": NSNull()]
        case .review: return ["link": "review", "pillarID": NSNull(), "goalGeneration": NSNull()]
        case .unrelated: return ["link": "unrelated", "pillarID": NSNull(), "goalGeneration": NSNull()]
        }
    }

    static func privateRows(context: ModelContext, includeHistory: Bool) throws -> [PrivateRow] {
        let rows = try context.fetch(QuarterGoals.descriptor)
        let winners = try latest(rows)
        let goals = QuarterGoals(records: rows)
        let textItems = try privateTextItems(context: context)
        return try rows.compactMap { row in
            let edit = try checkedEdit(row)
            let role: PrivateRow.Role
            if UUID(uuidString: row.key) != nil {
                role = .rule
            } else if row.key.hasPrefix("item."), let id = UUID(uuidString: String(row.key.dropFirst(5))),
                textItems.contains(id)
            {
                role = .privateItem
            } else {
                role = .archive
            }
            guard includeHistory || (role != .archive && winners[row.key]?.id == row.id) else { return nil }
            let effective: Data?
            switch edit {
            case .rule(let title, let link, let generation):
                effective = try AnchorContinuityRecords.encode(
                    QuarterGoals.Edit.rule(
                        title, link,
                        generation: boundGeneration(link, explicit: generation, goals: goals, rawID: row.id)))
            case .item(let id, let link, let generation):
                effective = try AnchorContinuityRecords.encode(
                    QuarterGoals.Edit.item(
                        id, link, generation: boundGeneration(link, explicit: generation, goals: goals, rawID: row.id)))
            default: effective = row.payload
            }
            // All older source revisions remain inspectable, but only the
            // latest source rule/item enters the private replica merge.
            let applies = winners[row.key]?.id == row.id ? role : .archive
            return PrivateRow(
                id: row.id, key: row.key, generation: row.generation, revision: row.revision,
                originalPayload: row.payload, effectivePayload: effective, role: applies)
        }
    }

    private static func boundGeneration(_ link: GoalLink, explicit: UUID?, goals: QuarterGoals, rawID: UUID) -> UUID? {
        guard case .goal(let pillar) = link else { return nil }
        // Only generation zero of an original legacy goal provides
        // evidence for a generationless link. Keep ambiguous raw links
        // encrypted, bound to an identity which cannot match the live goal.
        if let explicit { return explicit }
        if let legacy = goals.legacyGeneration(for: pillar) { return legacy }
        let inactive = QuarterGoals.lineage(key: "unbound-private/" + rawID.uuidString, generation: 0)
        return inactive == goals.generation(for: pillar)
            ? QuarterGoals.lineage(key: "unbound-private/" + rawID.uuidString, generation: 1) : inactive
    }

    static func privateTextItems(context: ModelContext) throws -> Set<UUID> {
        let name = AnchorContinuityRecords.Domain.checklist.rawValue
        let rows = try context.fetch(
            FetchDescriptor<AnchorContinuityRecord>(predicate: #Predicate { $0.domain == name }))
        var latest: [String: AnchorContinuityRecords.Version] = [:]
        for row in rows where row.key.hasSuffix("/item") {
            let candidate = version(row)
            if latest[row.key]?.precedes(candidate) != false { latest[row.key] = candidate }
        }
        return try Set(
            latest.compactMap { key, version in
                guard let payload = version.payload, try DailyChecklistStore.hostedItemKind(payload) == "text" else {
                    return nil
                }
                guard let id = UUID(uuidString: String(key.dropLast("/item".count))) else {
                    throw AnchorHostedProjection.Error.invalidSource
                }
                return id
            })
    }

    static func safeNativeItemIDs(context: ModelContext) throws -> Set<UUID> {
        let thingDomain = AnchorContinuityRecords.Domain.threeThings.rawValue
        let itemDomain = AnchorContinuityRecords.Domain.checklist.rawValue
        let rows = try context.fetch(FetchDescriptor<AnchorContinuityRecord>(
            predicate: #Predicate { $0.domain == thingDomain || $0.domain == itemDomain }))
        var latest: [String: AnchorContinuityRecords.Version] = [:]
        for row in rows {
            guard row.domain == thingDomain || row.key.hasSuffix("/item") else { continue }
            let key = row.domain + "/" + row.key
            let candidate = version(row)
            if latest[key]?.precedes(candidate) != false { latest[key] = candidate }
        }
        var ids = Set<UUID>()
        for (key, current) in latest {
            guard let payload = current.payload else { continue }
            if key.hasPrefix(thingDomain + "/") {
                let thing = try JSONDecoder().decode(ThreeThingsDay.Thing.self, from: payload)
                guard ids.insert(thing.id).inserted else { throw AnchorHostedProjection.Error.duplicateIdentity }
            } else if try DailyChecklistStore.hostedItemKind(payload) != "text" {
                let rawID = String(key.dropFirst(itemDomain.count + 1).dropLast("/item".count))
                guard let id = UUID(uuidString: rawID), ids.insert(id).inserted else {
                    throw AnchorHostedProjection.Error.duplicateIdentity
                }
            }
        }
        return ids
    }

    static func applyPrivateRows(_ incoming: [PrivateRow], context: ModelContext) throws {
        let textItems = try privateTextItems(context: context)
        guard try textItems.isDisjoint(with: safeNativeItemIDs(context: context)) else {
            throw AnchorHostedProjection.Error.duplicateIdentity
        }
        let existing = try context.fetch(QuarterGoals.descriptor)
        var index: [UUID: AnchorContinuityRecord] = [:]
        for row in existing {
            guard index.updateValue(row, forKey: row.id) == nil else {
                throw AnchorHostedProjection.Error.duplicateIdentity
            }
        }
        for row in incoming where row.role != .archive {
            if row.role == .privateItem {
                guard row.key.hasPrefix("item."), let id = UUID(uuidString: String(row.key.dropFirst(5))) else {
                    throw AnchorHostedProjection.Error.invalidSource
                }
                guard textItems.contains(id) else { continue }
            } else {
                guard UUID(uuidString: row.key) != nil else { throw AnchorHostedProjection.Error.invalidSource }
            }
            let materialized = AnchorContinuityRecord(
                id: row.id, domain: AnchorContinuityRecords.Domain.quarterGoals.rawValue, key: row.key,
                generation: row.generation, revision: row.revision, payload: row.effectivePayload)
            _ = try checkedEdit(materialized)
            if let prior = index[row.id] {
                guard prior.key == row.key, prior.generation == row.generation, prior.revision == row.revision,
                    prior.payload == row.effectivePayload || prior.payload == row.originalPayload
                else { throw AnchorHostedProjection.Error.invalidSource }
                // Bind a legacy row once to the source lifecycle; its exact
                // original bytes still exist in the immutable annotation.
                prior.payload = row.effectivePayload
            } else {
                context.insert(materialized)
                index[row.id] = materialized
            }
        }
    }

    static func apply(kind: String, records: [AnchorHostedVersionedRecord], context: ModelContext) throws {
        let continuity = AnchorContinuityRecords(container: context.container)
        let decoder = JSONDecoder()
        try continuity.transaction(in: .quarterGoals, context: context, save: false) { tx in
            for record in records {
                switch kind {
                case "quarterGoal":
                    let prefix = quarter + "/"
                    guard record.id.hasPrefix(prefix),
                        let pillar = Pillar(hostedToken: String(record.id.dropFirst(prefix.count)))
                    else { throw AnchorHostedProjection.Error.invalidSource }
                    let key = QuarterGoals.key(pillar)
                    if let payload = record.payload {
                        let fields = try decoder.decode(GoalFields.self, from: Data(payload.utf8))
                        guard fields.quarter == quarter, let goal = fields.goal, goal.pillar == pillar else {
                            throw AnchorHostedProjection.Error.invalidSource
                        }
                        tx.put(try AnchorContinuityRecords.encode(QuarterGoals.Edit.goal(goal)), for: key)
                    } else {
                        tx.put(nil, for: key)
                    }
                case "quarterGoalAssignment":
                    guard let id = UUID(uuidString: record.id) else { throw AnchorHostedProjection.Error.invalidSource }
                    let key = "item." + id.uuidString
                    if let payload = record.payload {
                        let fields = try decoder.decode(LinkFields.self, from: Data(payload.utf8))
                        guard fields.itemID == record.id, ["threeThing", "checklistItem"].contains(fields.itemKind)
                        else { throw AnchorHostedProjection.Error.invalidSource }
                        let link: GoalLink
                        switch fields.link {
                        case "pillar":
                            guard let token = fields.pillarID, let group = GoalPillar(rawValue: token),
                                fields.goalGeneration == nil else { throw AnchorHostedProjection.Error.invalidSource }
                            link = .pillar(group)
                        case "goal":
                            guard let token = fields.pillarID, let pillar = Pillar(hostedToken: token),
                                fields.goalGeneration != nil
                            else { throw AnchorHostedProjection.Error.invalidSource }
                            link = .goal(pillar)
                        case "review", "unrelated":
                            guard fields.pillarID == nil, fields.goalGeneration == nil else {
                                throw AnchorHostedProjection.Error.invalidSource
                            }
                            link = fields.link == "review" ? .review : .unrelated
                        default: throw AnchorHostedProjection.Error.invalidSource
                        }
                        tx.put(
                            try AnchorContinuityRecords.encode(
                                QuarterGoals.Edit.item(id, link, generation: fields.goalGeneration)), for: key)
                    } else {
                        tx.put(nil, for: key)
                    }
                case "quarterGoalPreference":
                    guard record.id == "automaticReview" else { throw AnchorHostedProjection.Error.invalidSource }
                    if let payload = record.payload {
                        struct Preference: Decodable { let enabled: Bool }
                        let value = try decoder.decode(Preference.self, from: Data(payload.utf8))
                        tx.put(
                            try AnchorContinuityRecords.encode(QuarterGoals.Edit.automatic(value.enabled)),
                            for: record.id)
                    } else {
                        tx.put(nil, for: record.id)
                    }
                default: throw AnchorHostedProjection.Error.invalidSource
                }
            }
        }
    }
}
#endif
