#if !os(watchOS)
import Foundation

/// A derived label is useful to an offline reader only for the exact hosted
/// source and goal basis it was computed against. Titles stay in this native
/// computation; signed requests contain only the approved label and IDs.
@MainActor enum AnchorHostedQuarterAttributions {
    struct Source: Equatable {
        let kind: String
        let id: String
        let recordID: String
        let version: String
        let title: String
        let modifiedAt: Int64
        var key: String { kind + "/" + id }
    }

    static let sourceKinds: Set<String> = ["actualEntry", "focusSession", "planBlock", "threeThing", "checklistItem"]

    static func basis(_ rows: [AnchorHostedVersionedRecord]) -> String {
        let lines = rows.filter {
            $0.payload != nil
                && ($0.kind == "quarterGoal" || $0.kind == "goal"
                    || ($0.kind == "quarterGoalPreference" && $0.id == "automaticReview"))
        }.map { "\($0.kind)/\($0.id)/\($0.version)" }.sorted()
        return AnchorHostedProjection.digest(Data(lines.joined(separator: "\n").utf8))
    }

    static func sources(_ records: [AnchorHostedVersionedRecord]) throws -> [Source] {
        let focusGoalTitles = try Dictionary(
            uniqueKeysWithValues: records.filter { $0.kind == "goal" && $0.payload != nil }.map { record in
                guard let payload = record.payload,
                    let fields = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                    let title = fields["title"] as? String
                else { throw AnchorHostedProjection.Error.invalidSource }
                return (record.id, title)
            })
        let result = try records.compactMap { record -> Source? in
            guard sourceKinds.contains(record.kind), let payload = record.payload else { return nil }
            guard let fields = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                let rawTitle = fields[record.kind == "focusSession" ? "intent" : "title"] as? String
            else { throw AnchorHostedProjection.Error.invalidSource }
            let title: String
            if record.kind == "focusSession", rawTitle.isEmpty {
                title = (fields["goalID"] as? String).flatMap { focusGoalTitles[$0] } ?? "Focus session"
            } else {
                title = rawTitle
            }
            let id = record.kind == "threeThing" ? fields["thingID"] as? String : record.id
            guard let id, UUID(uuidString: id)?.uuidString.lowercased() == id else {
                throw AnchorHostedProjection.Error.invalidSource
            }
            return Source(
                kind: record.kind, id: id, recordID: record.id, version: record.version, title: title,
                modifiedAt: record.modifiedAt)
        }
        guard Set(result.map(\.key)).count == result.count else { throw AnchorHostedProjection.Error.duplicateIdentity }
        return result.sorted { ($0.modifiedAt, $0.key) > ($1.modifiedAt, $1.key) }
    }

    /// A current label is already authoritative for this exact source and
    /// basis. Devices can have different on-device inference capabilities;
    /// never alternate their guesses until the source or basis changes.
    static func isCurrent(source: Source, basis: String, prior: AnchorHostedVersionedRecord?, manual: Bool = false) throws -> Bool {
        guard let payload = prior?.payload else { return false }
        guard let previous = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
        else { throw AnchorHostedProjection.Error.invalidSource }
        // Reclassify pre-pillar labels once, without allowing two devices to
        // replace one another's current pillar inferences.
        if previous["link"] as? String == "goal" { return false }
        if !manual, previous["link"] as? String == "unrelated",
           case .pillar = QuarterGoals().pillarMatch(source.title) { return false }
        return previous["sourceKind"] as? String == source.kind && previous["sourceID"] as? String == source.id
            && previous["sourceVersion"] as? String == source.version && previous["basisVersion"] as? String == basis
    }

    static func mutation(
        source: Source, basis: String, link: GoalLink, goals: QuarterGoals, prior: AnchorHostedVersionedRecord?,
        expectedVersion: String?, date: Date
    ) throws -> [String: Any]? {
        let effectiveLink = goals.isManual(source.title) ? goals.pillarMatch(source.title) : link
        var fields = AnchorHostedQuarterGoals.linkFields(effectiveLink, goals: goals)
        if try isCurrent(source: source, basis: basis, prior: prior, manual: goals.isManual(source.title)) {
            // Only a deterministic, explicitly remembered private title rule
            // may correct a current label. Competing inference guesses never
            // overwrite a current label for the same source and basis.
            guard goals.isManual(source.title), let payload = prior?.payload,
                let previous = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
            else { return nil }
            if fields.allSatisfy({ key, value in
                guard let old = previous[key] else { return false }
                return NSDictionary(dictionary: [key: old]) == NSDictionary(dictionary: [key: value])
            }) { return nil }
        }
        fields.merge([
            "sourceKind": source.kind, "sourceID": source.id, "sourceVersion": source.version, "basisVersion": basis,
        ]) { current, _ in current }
        fields["derivedAt"] = AnchorNativeRecords.date(date)
        fields["expectedVersion"] = expectedVersion as Any? ?? NSNull()
        return fields
    }
}
#endif
