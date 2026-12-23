#if !os(watchOS)
import CryptoKit
import Foundation
import SwiftData

/// The migration wire contains only approved structured planner and history
/// fields. Original private note/keyword/integration data remains in the
/// source store. This projection does not change the active store or sync mode.
struct AnchorHostedRecord: Codable, Equatable, Sendable {
    let kind: String
    let id: String
    let payload: String?
    let sourceModifiedAt: Int64

    private enum CodingKeys: String, CodingKey { case kind, id, payload, sourceModifiedAt }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(id, forKey: .id)
        try container.encode(payload, forKey: .payload)
        try container.encode(sourceModifiedAt, forKey: .sourceModifiedAt)
    }

    init(kind: String, id: String, fields: [String: Any]?, modifiedAt: Date? = nil) throws {
        self.kind = kind
        self.id = id
        if let modifiedAt {
            let milliseconds = modifiedAt.timeIntervalSince1970 * 1000
            guard milliseconds.isFinite, abs(milliseconds) <= 9_007_199_254_740_991 else {
                throw AnchorHostedProjection.Error.invalidSource
            }
            self.sourceModifiedAt = Int64(milliseconds.rounded())
        } else {
            self.sourceModifiedAt = 0
        }
        if let fields {
            let bytes = try JSONSerialization.data(
                withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
            guard bytes.count <= 100_000 else { throw AnchorHostedProjection.Error.invalidSource }
            self.payload = String(decoding: bytes, as: UTF8.self)
        } else {
            self.payload = nil
        }
    }
}

/// Private note contents stay local/iCloud; only conservative deletion
/// protection is included in the hosted structured graph. An imported
/// missing field is distinct from a verified absence of content.
enum AnchorHostedPrivateDeletionProtection: String, Codable {
    case protected, clear, unknown

    init(_ flag: Bool?) { self = flag.map { $0 ? .protected : .clear } ?? .unknown }

    static func projected(hasPrivateContent: Bool, known: Data?) throws -> Bool? {
        if hasPrivateContent { return true }
        guard let known else { return false }
        switch try JSONDecoder().decode(Self.self, from: known) {
        case .protected: return true
        case .clear: return false
        case .unknown: return nil
        }
    }
}

@MainActor struct AnchorHostedProjection {
    enum Error: Swift.Error {
        case invalidSource, activeTimer, duplicateIdentity, tooManyRecords, privateRecoveryRequired
    }
    let container: ModelContainer
    let storeURL: URL

    /// The caller must first fence all old writers, complete source sync, and
    /// obtain explicit migration consent. Snapshotting alone does not fence.
    func snapshot(migrating: Bool = true) throws -> [AnchorHostedRecord] {
        let context = ModelContext(container)
        let sessions = try context.fetch(FetchDescriptor<FocusSession>())
        if migrating {
            guard sessions.allSatisfy({ $0.stateRaw == SessionState.finished.rawValue && $0.endedAt != nil }) else {
                throw Error.activeTimer
            }
        }
        let timer: [String: Any]
        if migrating {
            timer = ["activeSessionID": NSNull(), "planBlockID": NSNull(), "capturePending": false]
        } else {
            let values = try AnchorContinuityRecords(container: container).inspect(
                in: .hostedTimerState, keys: ["active"]
            ) { $0.payloads }
            guard let payload = values["active"],
                let value = try JSONSerialization.jsonObject(with: payload) as? [String: Any]
            else { throw Error.invalidSource }
            timer = value
        }
        var rows = [try AnchorHostedRecord(kind: "timerState", id: "active", fields: timer)]
        func append<T: PersistentModel>(
            _ model: T.Type, kind: String, fieldProjection: (T) throws -> [String: Any], modifiedAt: (T) -> Date?
        ) throws {
            for value in try context.fetch(FetchDescriptor<T>()) {
                rows.append(try Self.project(kind: kind, row: fieldProjection(value), modifiedAt: modifiedAt(value)))
            }
        }
        try append(
            SavedTag.self, kind: "savedTag", fieldProjection: AnchorNativeRecords.row,
            modifiedAt: { $0.archivedAt ?? $0.createdAt })
        try append(
            Project.self, kind: "project", fieldProjection: AnchorNativeRecords.row,
            modifiedAt: { $0.archivedAt ?? $0.createdAt })
        try append(
            Goal.self, kind: "goal", fieldProjection: AnchorNativeRecords.row,
            modifiedAt: { $0.archivedAt ?? $0.createdAt })
        let knownProtection = try AnchorContinuityRecords(container: container).inspect(
            in: .hostedIntegrationProtection
        ) { $0.payloads }
        let privateProtection = try AnchorContinuityRecords(container: container).inspect(
            in: .hostedPrivateDeletionProtection
        ) { $0.payloads }
        try append(
            PlanBlock.self, kind: "planBlock",
            fieldProjection: { value in
                var row = try AnchorNativeRecords.row(value)
                var fields = try Self.fields(row)
                fields["createdAt"] = AnchorNativeRecords.date(value.createdAt)
                let retained = try knownProtection[value.id.uuidString.lowercased()].map {
                    try JSONDecoder().decode(String.self, from: $0)
                }
                let calendar = value.externalEventKey?.isEmpty == false || retained == "calendar" || retained == "both"
                let reminder =
                    value.reminderExternalIdentifier?.isEmpty == false || retained == "reminder" || retained == "both"
                fields["integrationProtection"] =
                    calendar ? (reminder ? "both" : "calendar") : (reminder ? "reminder" : "none")
                let hasPrivate =
                    !value.details.isEmpty || !value.recordedNotes.isEmpty
                    || value.retainedRecordedNotes.contains(where: { !$0.isEmpty }) || value.behaviorPatternRaw != nil
                    || value.lifeDirectionRaw != nil
                fields["privateDeletionProtected"] = try AnchorHostedPrivateDeletionProtection.projected(
                    hasPrivateContent: hasPrivate,
                    known: privateProtection["planBlock/" + value.id.uuidString.lowercased()])
                row["data"] = fields
                return row
            }, modifiedAt: { $0.updatedAt })
        try append(
            ScheduleTemplate.self, kind: "scheduleTemplate",
            fieldProjection: { value in
                var row = try AnchorNativeRecords.row(value)
                var fields = try Self.fields(row)
                fields["lastProgressPromptedAt"] = AnchorNativeRecords.date(value.lastProgressPromptedAt)
                row["data"] = fields
                return row
            }, modifiedAt: { $0.updatedAt })
        for value in sessions {
            rows.append(
                try Self.project(kind: "focusSession", row: AnchorNativeRecords.row(value), modifiedAt: value.endedAt))
        }
        try append(
            Distraction.self, kind: "distraction", fieldProjection: AnchorNativeRecords.row,
            modifiedAt: { $0.handledAt ?? $0.capturedAt })
        try append(
            HabitCompletion.self, kind: "habitCompletion", fieldProjection: AnchorNativeRecords.row,
            modifiedAt: { $0.updatedAt })
        try append(
            DayPlanConfirmation.self, kind: "dayPlanConfirmation",
            fieldProjection: { value in
                var row = try AnchorNativeRecords.row(value)
                var fields = try Self.fields(row)
                fields["baselineHash"] = Self.baselineHash(value.baselineRevision)
                row["data"] = fields
                return row
            }, modifiedAt: { $0.updatedAt })
        try append(
            AnchorPreferences.self, kind: "preferences", fieldProjection: AnchorNativeRecords.row,
            modifiedAt: { $0.updatedAt })
        try append(
            MachineActivityDay.self, kind: "machineActivityDay", fieldProjection: AnchorNativeRecords.row,
            modifiedAt: { $0.createdAt })
        try append(
            DivergenceEvent.self, kind: "divergenceEvent", fieldProjection: AnchorNativeRecords.row,
            modifiedAt: { $0.occurredAt })
        rows += try Self.threeThings(container: container)
        rows += try DailyChecklistStore(storeURL: storeURL, container: container).hostedProjection()
        rows += try DayLedgerStore(storeURL: storeURL, container: container).hostedProjection()
        rows += try PlannerCheckInStore(storeURL: storeURL, container: container).hostedProjection()
        let preferences = try context.fetch(PlannerContinuityPreferences.descriptor)
        for setting in PlannerContinuityPreferences.Setting.allCases {
            if let value = PlannerContinuityPreferences.value(setting, in: preferences) {
                rows.append(
                    try AnchorHostedRecord(kind: "plannerPreference", id: setting.rawValue, fields: ["value": value]))
            }
        }
        if migrating {
            // A newly introduced encrypted continuity domain must be
            // classified explicitly before any source can be frozen.
            let known = Set(AnchorContinuityRecords.Domain.allCases.map(\.rawValue))
            guard try context.fetch(FetchDescriptor<AnchorContinuityRecord>()).allSatisfy({ known.contains($0.domain) }) else {
                throw Error.invalidSource
            }
            rows += try AnchorHostedQuarterGoals.safeProjection(context: context, records: rows)
            let exclusions = try AnchorHostedOccurrenceExclusions.projection(context: context)
            let removed = Set(exclusions.filter { $0.kind == "planRemoval" }.map(\.id))
            guard rows.filter({ $0.kind == "planBlock" }).allSatisfy({ !removed.contains($0.id) }) else {
                throw Error.invalidSource
            }
            rows += exclusions
        }
        guard rows.count <= 20_000 else { throw Error.tooManyRecords }
        guard Set(rows.map { $0.kind + "\t" + $0.id }).count == rows.count else { throw Error.duplicateIdentity }
        return rows.sorted { ($0.kind, $0.id) < ($1.kind, $1.id) }
    }

    func validateMigrationSourceCoverage() throws {
        let permitted: Set<String> = ["checklist", "actuals", "checkIns", "preferences", "threeThings", "quarterGoals"]
        guard try ModelContext(container).fetch(FetchDescriptor<AnchorContinuityRecord>()).allSatisfy({ permitted.contains($0.domain) }) else {
            throw Error.invalidSource
        }
    }

    static func fields(_ row: [String: Any]) throws -> [String: Any] {
        guard let fields = row["data"] as? [String: Any] else { throw Error.invalidSource }
        return fields
    }

    static func project(kind: String, row: [String: Any], modifiedAt: Date? = nil) throws -> AnchorHostedRecord {
        guard let id = row["id"] as? String, let uuid = UUID(uuidString: id) else { throw Error.invalidSource }
        var fields = try fields(row)
        for name in [
            "projectID", "goalID", "sessionID", "templateID", "habitID", "blockID", "distractionID", "sourcePlanID", "sourceSessionID",
        ] {
            if let value = fields[name] as? String {
                guard let uuid = UUID(uuidString: value) else { throw Error.invalidSource }
                fields[name] = uuid.uuidString.lowercased()
            }
        }
        if let tags = fields["tagIDStrings"] as? [String] {
            fields["tagIDStrings"] = try tags.map { value in
                guard let uuid = UUID(uuidString: value) else { throw Error.invalidSource }
                return uuid.uuidString.lowercased()
            }
        }
        return try AnchorHostedRecord(
            kind: kind, id: uuid.uuidString.lowercased(), fields: fields, modifiedAt: modifiedAt)
    }

    static func day(_ native: String) throws -> String {
        let parts = native.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { throw Error.invalidSource }
        let iso = String(format: "%04d-%02d-%02d", parts[0], parts[1], parts[2])
        guard AnchorNativeRecords.nativeDayKey(iso) != nil else { throw Error.invalidSource }
        return iso
    }

    private static func threeThings(container: ModelContainer) throws -> [AnchorHostedRecord] {
        try AnchorContinuityRecords(container: container).inspect(in: .threeThings) { transaction in
            let values = transaction.payloads
            return try transaction.recordKeys.map { key in
                let parts = key.split(separator: "/")
                guard parts.count == 2, let slot = Int(parts[1]), ThreeThingsDay.slots.contains(slot) else {
                    throw Error.invalidSource
                }
                let date = try day(String(parts[0]))
                guard let payload = values[key] else {
                    return try AnchorHostedRecord(kind: "threeThing", id: "\(date)/\(slot)", fields: nil)
                }
                let thing = try JSONDecoder().decode(ThreeThingsDay.Thing.self, from: payload)
                return try AnchorHostedRecord(
                    kind: "threeThing", id: "\(date)/\(slot)",
                    fields: [
                        "day": date, "slot": slot, "thingID": thing.id.uuidString.lowercased(), "title": thing.title,
                        "isDone": thing.isDone,
                    ])
            }
        }
    }

    nonisolated static func baselineHash(_ revision: String) -> String {
        let prefix = "hosted-sha256:"
        if revision.hasPrefix(prefix) {
            let hash = String(revision.dropFirst(prefix.count))
            if hash.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil { return hash }
        }
        return digest(Data(revision.utf8))
    }

    nonisolated static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// Exact raw payload UTF-8 and original millisecond timestamps use the
    /// shared hosted replica manifest algorithm.
    nonisolated static func manifest(_ records: [AnchorHostedRecord]) -> String {
        let lines = records.sorted { ($0.kind, $0.id) < ($1.kind, $1.id) }.map { row in
            let hash = row.payload.map { digest(Data($0.utf8)) } ?? "-"
            return "\(row.kind)\t\(row.id)\t\(row.sourceModifiedAt)\t\(hash)\n"
        }
        return digest(Data(lines.joined().utf8))
    }
}
#endif
