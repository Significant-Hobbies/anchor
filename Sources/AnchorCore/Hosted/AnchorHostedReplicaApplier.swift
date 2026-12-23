#if !os(watchOS)
import Foundation
import SwiftData

/// Local-only materialization of the approved hosted projection. A server
/// feed page is one SwiftData save, including planner continuity changes.
/// Existing private annotations and integration identifiers are never replaced
/// from the safe server payload. The source iCloud store is never opened here.
@MainActor final class AnchorHostedReplicaApplier {
    enum ApplyError: Swift.Error { case invalidRecord, missingReference, duplicateIdentity, unsafeStore }
    let container: ModelContainer

    init(replicaURL: URL) throws {
        guard replicaURL.standardizedFileURL != AnchorStore.storeURL().standardizedFileURL else {
            throw ApplyError.unsafeStore
        }
        container = try AnchorStore.makeContainer(kind: .localOnly, url: replicaURL)
    }

    /// Order dependencies before their dependants. On a new replica, invoke
    /// with the complete materialized feed after initial catch-up, not a
    /// partial migration page that may precede its goal/project references.
    func apply(_ records: [AnchorHostedVersionedRecord]) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let order = [
            "savedTag", "project", "goal", "scheduleTemplate", "focusSession", "distraction", "planBlock",
            "habitCompletion", "dayPlanConfirmation", "preferences", "machineActivityDay", "divergenceEvent",
            "threeThing", "checklistItem", "checklistCheck", "checklistNumber", "actualEntry", "plannerCheckIn",
            "plannerPreference", "quarterGoal", "quarterGoalAssignment", "quarterGoalPreference",
            "quarterActivityAttribution", "routineOccurrenceExclusion", "planRemoval", "timerState",
        ]
        let latest = Dictionary(
            records.map { ($0.key, $0) },
            uniquingKeysWith: { first, second in first.modifiedAt <= second.modifiedAt ? second : first })
        guard latest.values.allSatisfy({ order.contains($0.kind) }) else { throw ApplyError.invalidRecord }
        let grouped = Dictionary(grouping: latest.values, by: \.kind)
        do {
            var projects = try Indexed<Project>(context, key: \.id)
            var goals = try Indexed<Goal>(context, key: \.id)
            var sessions = try Indexed<FocusSession>(context, key: \.id)
            for kind in order {
                let batch = grouped[kind] ?? []
                if batch.isEmpty { continue }
                switch kind {
                case "savedTag":
                    var index = try Indexed<SavedTag>(context, key: \.id)
                    for row in batch {
                        let id = try identity(row)
                        let f = try Fields(row)
                        let value = index.obtain(id) { SavedTag(id: id, name: "") }
                        value.name = try f.string("name")
                        value.createdAt = try f.date("createdAt")
                        value.archivedAt = try f.optionalDate("archivedAt")
                        value.tintIndex = try f.int("tintIndex")
                    }
                case "project":
                    for row in batch {
                        let id = try identity(row)
                        let f = try Fields(row)
                        let value = projects.obtain(id) { Project(id: id, name: "") }
                        value.name = try f.string("name")
                        value.createdAt = try f.date("createdAt")
                        value.archivedAt = try f.optionalDate("archivedAt")
                        value.tintIndex = try f.int("tintIndex")
                        value.symbolName = try f.string("symbolName")
                    }
                case "goal":
                    for row in batch {
                        let id = try identity(row)
                        let f = try Fields(row)
                        let value = goals.obtain(id) { Goal(id: id, title: "") }
                        value.title = try f.string("title")
                        value.createdAt = try f.date("createdAt")
                        value.archivedAt = try f.optionalDate("archivedAt")
                        value.tintIndex = try f.int("tintIndex")
                        value.symbolName = try f.string("symbolName")
                        value.themeRaw = try f.optionalString("themeRaw")
                    }
                case "scheduleTemplate":
                    var index = try Indexed<ScheduleTemplate>(context, key: \.id)
                    for row in batch {
                        let id = try identity(row)
                        let f = try Fields(row)
                        let value = index.obtain(id) {
                            ScheduleTemplate(id: id, title: "", startMinutesFromMidnight: 0, plannedSeconds: 60)
                        }
                        value.title = try f.string("title")
                        value.projectID = try f.optionalUUID("projectID")
                        value.createdAt = try f.date("createdAt")
                        value.updatedAt = try f.date("updatedAt")
                        value.archivedAt = try f.optionalDate("archivedAt")
                        value.startMinutesFromMidnight = try f.int("startMinutesFromMidnight")
                        value.plannedSeconds = try f.int("plannedSeconds")
                        value.weekdayMask = try f.int("weekdayMask")
                        value.kindRaw = try f.string("kindRaw")
                        value.flexibilityRaw = try f.string("flexibilityRaw")
                        value.isBehaviorHabit = try f.bool("isBehaviorHabit")
                        value.habitUsesSuggestedTime = try f.bool("habitUsesSuggestedTime")
                        value.habitVersion = try f.int("habitVersion")
                        value.graduatedAt = try f.optionalDate("graduatedAt")
                        value.habitLevelStartedAt = try f.optionalDate("habitLevelStartedAt")
                        value.lastProgressPromptedAt = try f.optionalDate("lastProgressPromptedAt")
                    }
                case "focusSession":
                    for row in batch {
                        let id = try identity(row)
                        let f = try Fields(row)
                        let value = sessions.obtain(id) { FocusSession(id: id, goal: nil, plannedSeconds: 0) }
                        value.startedAt = try f.date("startedAt")
                        value.endedAt = try f.optionalDate("endedAt")
                        value.plannedSeconds = try f.int("plannedSeconds")
                        value.bankedSeconds = try f.double("bankedSeconds")
                        value.runningSince = try f.optionalDate("runningSince")
                        value.stateRaw = try f.string("stateRaw")
                        value.endReasonRaw = try f.optionalString("endReasonRaw")
                        value.pausedAt = try f.optionalDate("pausedAt")
                        value.intent = try f.string("intent")
                        value.computerActiveSeconds = try f.double("computerActiveSeconds")
                        value.computerAwaySeconds = try f.double("computerAwaySeconds")
                        value.goal = try goals.reference(f.optionalUUID("goalID"))
                        value.project = try projects.reference(f.optionalUUID("projectID"))
                        value.tagIDStrings = try f.tags() + value.tagIDStrings.filter { UUID(uuidString: $0) == nil }
                    }
                case "distraction":
                    var index = try Indexed<Distraction>(context, key: \.id)
                    for row in batch {
                        let id = try identity(row)
                        let f = try Fields(row)
                        let value = index.obtain(id) { Distraction(id: id, note: "") }
                        value.capturedAt = try f.date("capturedAt")
                        value.kindRaw = try f.optionalString("kindRaw")
                        value.kindConfidence = try f.double("kindConfidence")
                        value.kindIsUserSet = try f.bool("kindIsUserSet")
                        value.offsetSeconds = try f.double("offsetSeconds")
                        value.didReturnToFocus = try f.bool("didReturnToFocus")
                        value.handledAt = try f.optionalDate("handledAt")
                        value.session = try sessions.reference(f.optionalUUID("sessionID"))
                        value.tagIDStrings = try f.tags() + value.tagIDStrings.filter { UUID(uuidString: $0) == nil }
                    }
                case "planBlock":
                    var index = try Indexed<PlanBlock>(context, key: \.id)
                    for row in batch {
                        let id = try identity(row)
                        if row.payload == nil {
                            if let value = index.values[id] {
                                try retainBlock(value, context: context)
                                index.remove(id)
                            }
                            try persistIntegrationProtection(id: row.id, value: nil, context: context)
                            continue
                        }
                        let f = try Fields(row)
                        let value = index.obtain(id) {
                            PlanBlock(id: id, title: "", plannedStart: Date(), plannedSeconds: 60)
                        }
                        value.title = try f.string("title")
                        value.plannedStart = try f.date("plannedStart")
                        value.plannedSeconds = try f.int("plannedSeconds")
                        value.kindRaw = try f.string("kindRaw")
                        value.flexibilityRaw = try f.string("flexibilityRaw")
                        value.stateRaw = try f.string("stateRaw")
                        value.createdAt = try f.date("createdAt")
                        value.updatedAt = try f.date("updatedAt")
                        value.projectID = try f.optionalUUID("projectID")
                        value.templateID = try f.optionalUUID("templateID")
                        value.templateOccurrenceDay = try f.optionalDate("templateOccurrenceDay")
                        value.isTemplateOverride = try f.bool("isTemplateOverride")
                        value.sessionID = try f.optionalUUID("sessionID")
                        value.actualStartedAt = try f.optionalDate("actualStartedAt")
                        value.actualEndedAt = try f.optionalDate("actualEndedAt")
                        value.isUnplannedTimeLog = try f.bool("isUnplannedTimeLog")
                        let protection = try f.string("integrationProtection")
                        if protection != "calendar" && protection != "both" { value.externalEventKey = nil }
                        try persistIntegrationProtection(id: row.id, value: protection, context: context)
                        try persistPrivateDeletionProtection(
                            kind: kind, id: row.id, flag: f.optionalBool("privateDeletionProtected"), context: context)
                    }
                case "habitCompletion":
                    var index = try Indexed<HabitCompletion>(context, key: \.id)
                    for row in batch {
                        let id = try identity(row)
                        guard row.payload != nil else {
                            index.remove(id)
                            continue
                        }
                        let f = try Fields(row)
                        let habitID = try f.uuid("habitID")
                        let value = index.obtain(id) { HabitCompletion(id: id, habitID: habitID, day: Date()) }
                        value.habitID = habitID
                        value.day = try f.date("day")
                        value.isCompleted = try f.bool("isCompleted")
                        value.completedAt = try f.optionalDate("completedAt")
                        value.createdAt = try f.date("createdAt")
                        value.updatedAt = try f.date("updatedAt")
                    }
                case "dayPlanConfirmation":
                    var index = try Indexed<DayPlanConfirmation>(context, key: \.id)
                    for row in batch {
                        let id = try identity(row)
                        guard row.payload != nil else {
                            index.remove(id)
                            continue
                        }
                        let f = try Fields(row)
                        let value = index.obtain(id) { DayPlanConfirmation(id: id, day: Date(), decision: .later) }
                        value.day = try f.date("day")
                        value.decisionRaw = try f.string("decisionRaw")
                        let hash = try f.string("baselineHash")
                        if AnchorHostedProjection.baselineHash(value.baselineRevision) != hash {
                            value.baselineRevision = "hosted-sha256:" + hash
                        }
                        value.confirmedAt = try f.optionalDate("confirmedAt")
                        value.deferredAt = try f.optionalDate("deferredAt")
                        value.updatedAt = try f.date("updatedAt")
                    }
                case "preferences":
                    var index = try Indexed<AnchorPreferences>(context, key: \.id)
                    for row in batch {
                        let id = try identity(row)
                        guard row.payload != nil else {
                            index.remove(id)
                            continue
                        }
                        let f = try Fields(row)
                        let value = index.obtain(id) { AnchorPreferences(id: id) }
                        value.appearanceRaw = try f.string("appearanceRaw")
                        value.timetableStartHour = try f.int("timetableStartHour")
                        value.timetableEndHour = try f.int("timetableEndHour")
                        value.timetableShowsLivedTrace = try f.bool("timetableShowsLivedTrace")
                        value.timetableDimsFinished = try f.bool("timetableDimsFinished")
                        value.updatedAt = try f.date("updatedAt")
                    }
                case "machineActivityDay":
                    var index = try Indexed<MachineActivityDay>(context, key: \.id)
                    for row in batch {
                        let id = try identity(row)
                        guard row.payload != nil else {
                            index.remove(id)
                            continue
                        }
                        let f = try Fields(row)
                        let value = index.obtain(id) { MachineActivityDay(id: id, day: Date()) }
                        value.day = try f.date("day")
                        value.activeSeconds = try f.double("activeSeconds")
                        value.trackedSeconds = try f.double("trackedSeconds")
                        value.createdAt = try f.date("createdAt")
                    }
                case "divergenceEvent":
                    var index = try Indexed<DivergenceEvent>(context, key: \.id)
                    for row in batch {
                        let id = try identity(row)
                        if row.payload == nil {
                            if let value = index.values[id], !value.note.isEmpty {
                                try retainPrivate(
                                    key: "divergenceEvent/" + row.id, payload: Data(value.note.utf8), context: context)
                            }
                            index.remove(id)
                            continue
                        }
                        let f = try Fields(row)
                        let blockID = try f.uuid("blockID")
                        let value = index.obtain(id) { DivergenceEvent(id: id, blockID: blockID, kind: .unknown) }
                        value.blockID = blockID
                        value.sessionID = try f.optionalUUID("sessionID")
                        value.distractionID = try f.optionalUUID("distractionID")
                        value.occurredAt = try f.date("occurredAt")
                        value.kindRaw = try f.string("kindRaw")
                        value.evidenceRaw = try f.string("evidenceRaw")
                        value.userConfirmed = try f.bool("userConfirmed")
                    }
                case "threeThing", "checklistItem", "checklistCheck", "checklistNumber", "actualEntry",
                    "plannerCheckIn", "plannerPreference":
                    try applyContinuity(kind, batch, context: context)
                case "quarterGoal", "quarterGoalAssignment", "quarterGoalPreference":
                    try AnchorHostedQuarterGoals.apply(kind: kind, records: batch, context: context)
                case "quarterActivityAttribution":
                    // Derived structured labels belong to the hosted ledger.
                    // The native UI continues to resolve local private rules.
                    break
                case "routineOccurrenceExclusion", "planRemoval":
                    try AnchorHostedOccurrenceExclusions.apply(kind: kind, records: batch, context: context)
                case "timerState":
                    // Logical timer facts come from the exact session rows.
                    // A private local capture prompt is not materialized here.
                    guard batch.count == 1, batch[0].id == "active" else { throw ApplyError.invalidRecord }
                    _ = try Fields(batch[0])
                    let body = batch[0].payload.map { Data($0.utf8) }
                    try AnchorContinuityRecords(container: container).transaction(
                        in: .hostedTimerState, keys: ["active"], context: context, save: false
                    ) { $0.put(body, for: "active") }
                default: throw ApplyError.invalidRecord
                }
            }
            if context.hasChanges { try context.save() }
        } catch {
            context.rollback()
            throw error
        }
        // These continuity-backed screens read a fresh snapshot on the same
        // notifications used by local planner actions. A local-only replica
        // cannot depend on iCloud remote-store notifications.
        let notifications: [(Set<String>, Notification.Name)] = [
            (["threeThing"], .threeThingsChanged),
            (["checklistItem", "checklistCheck", "checklistNumber"], .dailyChecklistChanged),
            (["actualEntry"], .actualEntriesChanged), (["plannerCheckIn"], .plannerCheckInsChanged),
        ]
        for (kinds, notification) in notifications where !kinds.isDisjoint(with: grouped.keys) {
            NotificationCenter.default.post(name: notification, object: nil)
        }
    }

    private func identity(_ record: AnchorHostedVersionedRecord) throws -> UUID {
        guard let id = UUID(uuidString: record.id), id.uuidString.lowercased() == record.id else {
            throw ApplyError.invalidRecord
        }
        return id
    }

    private struct Indexed<Model: PersistentModel> {
        let context: ModelContext
        var values: [UUID: Model]
        init(_ context: ModelContext, key: KeyPath<Model, UUID>) throws {
            self.context = context
            values = [:]
            for value in try context.fetch(FetchDescriptor<Model>()) {
                let id = value[keyPath: key]
                guard values[id] == nil else { throw ApplyError.duplicateIdentity }
                values[id] = value
            }
        }
        mutating func obtain(_ id: UUID, create: () -> Model) -> Model {
            if let existing = values[id] { return existing }
            let value = create()
            context.insert(value)
            values[id] = value
            return value
        }
        mutating func remove(_ id: UUID) { if let value = values.removeValue(forKey: id) { context.delete(value) } }
        func reference(_ id: UUID?) throws -> Model? {
            guard let id else { return nil }
            guard let value = values[id] else { throw ApplyError.missingReference }
            return value
        }
    }

    private struct Fields {
        let values: [String: Any]
        init(_ row: AnchorHostedVersionedRecord) throws {
            guard let bytes = row.payload?.data(using: .utf8),
                let fields = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
            else { throw ApplyError.invalidRecord }
            values = fields
        }
        func string(_ key: String) throws -> String {
            guard let value = values[key] as? String else { throw ApplyError.invalidRecord }
            return value
        }
        func optionalString(_ key: String) throws -> String? {
            if values[key] is NSNull { return nil }
            return try string(key)
        }
        func int(_ key: String) throws -> Int {
            guard let value = values[key] as? Int else { throw ApplyError.invalidRecord }
            return value
        }
        func double(_ key: String) throws -> Double {
            guard let value = values[key] as? Double, value.isFinite else { throw ApplyError.invalidRecord }
            return value
        }
        func bool(_ key: String) throws -> Bool {
            guard let value = values[key] as? Bool else { throw ApplyError.invalidRecord }
            return value
        }
        func optionalBool(_ key: String) throws -> Bool? {
            guard values[key] != nil else { return nil }
            return try bool(key)
        }
        func date(_ key: String) throws -> Date {
            let value = try string(key)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard let result = formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value) else {
                throw ApplyError.invalidRecord
            }
            return result
        }
        func optionalDate(_ key: String) throws -> Date? {
            if values[key] is NSNull { return nil }
            return try date(key)
        }
        func uuid(_ key: String) throws -> UUID {
            guard let value = UUID(uuidString: try string(key)) else { throw ApplyError.invalidRecord }
            return value
        }
        func optionalUUID(_ key: String) throws -> UUID? {
            if values[key] is NSNull { return nil }
            return try uuid(key)
        }
        func tags() throws -> [String] {
            guard let tags = values["tagIDStrings"] as? [String] else { throw ApplyError.invalidRecord }
            return try tags.map {
                guard let id = UUID(uuidString: $0) else { throw ApplyError.invalidRecord }
                return id.uuidString
            }
        }
    }

    private struct RetainedBlock: Codable {
        let details: String
        let loggedTimeNotes: Data?
        let reminderExternalIdentifier: String?
        let externalEventKey: String?
        let reminderLastSyncedAt: Date?
        let behaviorPatternRaw: String?
        let lifeDirectionRaw: String?
    }
    private func persistIntegrationProtection(id: String, value: String?, context: ModelContext) throws {
        if let value, !["none", "calendar", "reminder", "both"].contains(value) { throw ApplyError.invalidRecord }
        try AnchorContinuityRecords(container: container).transaction(
            in: .hostedIntegrationProtection, keys: [id], context: context, save: false
        ) { $0.put(try value.map(AnchorContinuityRecords.encode), for: id) }
    }
    private func persistPrivateDeletionProtection(kind: String, id: String, flag: Bool?, context: ModelContext) throws {
        let key = kind + "/" + id
        try AnchorContinuityRecords(container: container).transaction(
            in: .hostedPrivateDeletionProtection, keys: [key], context: context, save: false
        ) { transaction in
            // A stale local materialization must never downgrade known
            // protection. Missing legacy fields remain unknown.
            let previous = try transaction.payloads[key].map {
                try JSONDecoder().decode(AnchorHostedPrivateDeletionProtection.self, from: $0)
            }
            let protection = previous == .protected ? .protected : AnchorHostedPrivateDeletionProtection(flag)
            transaction.put(try AnchorContinuityRecords.encode(protection), for: key)
        }
    }
    private func retainBlock(_ value: PlanBlock, context: ModelContext) throws {
        guard
            !value.details.isEmpty || value.loggedTimeNotes != nil || value.reminderExternalIdentifier != nil
                || value.externalEventKey != nil || value.behaviorPatternRaw != nil || value.lifeDirectionRaw != nil
        else { return }
        let retained = RetainedBlock(
            details: value.details, loggedTimeNotes: value.loggedTimeNotes,
            reminderExternalIdentifier: value.reminderExternalIdentifier, externalEventKey: value.externalEventKey,
            reminderLastSyncedAt: value.reminderLastSyncedAt, behaviorPatternRaw: value.behaviorPatternRaw,
            lifeDirectionRaw: value.lifeDirectionRaw)
        try retainPrivate(
            key: "planBlock/" + value.id.uuidString.lowercased(), payload: AnchorContinuityRecords.encode(retained),
            context: context)
    }
    private func retainPrivate(key: String, payload: Data, context: ModelContext) throws {
        // Distinct content is retained under an immutable digest key. This
        // private recovery domain is excluded from every hosted projection.
        let key = key + "/" + AnchorHostedProjection.digest(payload)
        try AnchorContinuityRecords(container: container).transaction(
            in: .hostedPrivateRecovery, keys: [key], context: context, save: false
        ) { $0.put(payload, for: key) }
    }

    private func applyContinuity(_ kind: String, _ rows: [AnchorHostedVersionedRecord], context: ModelContext) throws {
        let domain: AnchorContinuityRecords.Domain
        switch kind {
        case "threeThing": domain = .threeThings
        case "checklistItem", "checklistCheck", "checklistNumber": domain = .checklist
        case "actualEntry": domain = .actuals
        case "plannerCheckIn": domain = .checkIns
        case "plannerPreference": domain = .preferences
        default: throw ApplyError.invalidRecord
        }
        // For deleted/refreshed private-bearing rows, preserve the original
        // private content in a separate local recovery record before replacing
        // the safe projection. This is not sent to the hosted authority.
        try AnchorContinuityRecords(container: container).transaction(in: domain, context: context, save: false) {
            transaction in
            for row in rows {
                switch kind {
                case "threeThing":
                    let parts = row.id.split(separator: "/")
                    guard parts.count == 2, let day = AnchorNativeRecords.nativeDayKey(String(parts[0])),
                        let slot = Int(parts[1]), ThreeThingsDay.slots.contains(slot)
                    else { throw ApplyError.invalidRecord }
                    let key = "\(day)/\(slot)"
                    if row.payload == nil {
                        transaction.put(nil, for: key)
                        continue
                    }
                    let f = try Fields(row)
                    guard try f.string("day") == String(parts[0]), try f.int("slot") == slot else {
                        throw ApplyError.invalidRecord
                    }
                    transaction.put(
                        try AnchorContinuityRecords.encode(
                            ThreeThingsDay.Thing(
                                id: f.uuid("thingID"), title: f.string("title"), isDone: f.bool("isDone"))), for: key)
                case "checklistItem":
                    guard row.payload != nil else { throw ApplyError.invalidRecord }
                    let id = try identity(row).uuidString
                    let f = try Fields(row)
                    let itemID = id + "/item"
                    let item = try DailyChecklistStore.hostedItemPayload(
                        title: f.string("title"), kind: f.string("kind"), rank: f.int("rank"))
                    if let prior = transaction.payloads[itemID], try DailyChecklistStore.hostedItemKind(prior) == "text"
                    {
                        throw ApplyError.invalidRecord
                    }
                    transaction.put(item, for: itemID)
                    transaction.put(try f.bool("archived") ? Data() : nil, for: id + "/archived")
                case "checklistCheck", "checklistNumber":
                    let parts = row.id.split(separator: "/")
                    guard parts.count == 2, let id = UUID(uuidString: String(parts[0])),
                        let day = AnchorNativeRecords.nativeDayKey(String(parts[1]))
                    else { throw ApplyError.invalidRecord }
                    let itemKey = id.uuidString + "/item"
                    let reading = kind == "checklistCheck" ? "check" : "number"
                    let key = id.uuidString + "/" + reading + "/" + day
                    if row.payload == nil {
                        transaction.put(nil, for: key)
                        continue
                    }
                    guard let item = transaction.payloads[itemKey],
                        try DailyChecklistStore.hostedItemKind(item) == (reading == "check" ? "checkbox" : "number")
                    else { throw ApplyError.missingReference }
                    let f = try Fields(row)
                    guard try f.uuid("itemID") == id, try f.string("day") == String(parts[1]) else {
                        throw ApplyError.invalidRecord
                    }
                    if reading == "check" {
                        transaction.put(try f.bool("checked") ? Data() : nil, for: key)
                    } else {
                        transaction.put(try AnchorContinuityRecords.encode(f.double("value")), for: key)
                    }
                case "actualEntry":
                    let id = try identity(row)
                    let key = id.uuidString
                    let prior = try transaction.payloads[key].map {
                        try JSONDecoder().decode(DayLedgerEntry.self, from: $0)
                    }
                    if row.payload == nil {
                        if let prior, prior.hasPrivateContent {
                            if prior.retainedPlanNotes?.isEmpty == false {
                                try retainPrivate(key: "actualEntryArchive/" + row.id,
                                                  payload: prior.privateAnnotationPayload(), context: context)
                            } else {
                                // Historical recovery entries are literal
                                // UTF-8, not JSON. Keep that exact format.
                                try retainPrivate(key: "actualEntry/" + row.id, payload: Data(prior.notes.utf8), context: context)
                            }
                        }
                        transaction.put(nil, for: key)
                        continue
                    }
                    let f = try Fields(row)
                    var entry = DayLedgerEntry(
                        id: id, title: try f.string("title"), start: try f.date("start"), end: try f.date("end"),
                        notes: prior?.notes ?? "", sourcePlanID: try f.optionalUUID("sourcePlanID"),
                        sourceSessionID: f.values["sourceSessionID"] == nil ? nil : try f.uuid("sourceSessionID"))
                    entry.retainedPlanNotes = prior?.retainedPlanNotes
                    transaction.put(try AnchorContinuityRecords.encode(entry), for: key)
                    try persistPrivateDeletionProtection(
                        kind: kind, id: row.id, flag: f.optionalBool("privateDeletionProtected"), context: context)
                case "plannerCheckIn":
                    let id = try identity(row)
                    let key = id.uuidString
                    let prior = try transaction.payloads[key].map {
                        try JSONDecoder().decode(PlannerCheckIn.self, from: $0)
                    }
                    if row.payload == nil {
                        if let prior, !prior.reason.isEmpty {
                            try retainPrivate(
                                key: "plannerCheckIn/" + row.id, payload: Data(prior.reason.utf8), context: context)
                        }
                        transaction.put(nil, for: key)
                        continue
                    }
                    let f = try Fields(row)
                    guard let outcome = PlannerOutcome(rawValue: try f.string("outcome")) else {
                        throw ApplyError.invalidRecord
                    }
                    if let prior, !prior.reason.isEmpty, outcome != .blocked {
                        try retainPrivate(
                            key: "plannerCheckIn/" + row.id, payload: Data(prior.reason.utf8), context: context)
                    }
                    let entry = PlannerCheckIn(
                        id: id, title: try f.string("title"), plannedStart: try f.date("plannedStart"),
                        outcome: outcome, reason: prior?.reason ?? "")
                    transaction.put(try AnchorContinuityRecords.encode(entry), for: key)
                case "plannerPreference":
                    guard PlannerContinuityPreferences.Setting(rawValue: row.id) != nil else {
                        throw ApplyError.invalidRecord
                    }
                    let payload = try row.payload.map { _ in
                        try AnchorContinuityRecords.encode(Fields(row).double("value"))
                    }
                    transaction.put(payload, for: row.id)
                default: throw ApplyError.invalidRecord
                }
            }
        }
    }
}
#endif
