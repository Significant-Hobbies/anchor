#if !os(watchOS)
import Foundation
import SwiftData

/// Private annotation values are never part of a hosted journal record. The
/// direct encrypted iCloud annotation zone stores immutable revisions, while
/// a local-only copy keeps previous versions recoverable on every replica.
@MainActor struct AnchorPrivateAnnotations {
    struct Revision: Codable, Equatable, Sendable {
        let key: String
        let id: UUID
        let modifiedAt: Date
        let payload: Data?
        var name: String {
            AnchorHostedProjection.digest(Data("anchor-private-annotation-v1\n\(id.uuidString.lowercased())".utf8))
        }
    }
    private struct StableDistraction: Codable {
        let current: LocalDistractionNotes.Content
        let legacyAlternates: [LocalDistractionNotes.Content]
        let editionID: UUID?
        let priorEditionIDs: [UUID]?
        let isContinuityCopy: Bool?
        init(_ record: LocalDistractionNotes.Record) {
            current = record.current
            legacyAlternates = record.legacyAlternates
            editionID = record.editionID
            priorEditionIDs = record.priorEditionIDs?.sorted { $0.uuidString < $1.uuidString }
            isContinuityCopy = record.isContinuityCopy
        }
        var record: LocalDistractionNotes.Record {
            .init(
                current: current, legacyAlternates: legacyAlternates, editionID: editionID,
                priorEditionIDs: priorEditionIDs.map(Set.init), isContinuityCopy: isContinuityCopy)
        }
    }
    private struct GoalNotes: Codable {
        let notes: String
        let keywords: [String]
    }
    private struct BlockNotes: Codable {
        let details: String
        let loggedTimeNotes: Data?
        let behaviorPatternRaw: String?
        let lifeDirectionRaw: String?
    }
    private struct TemplateNotes: Codable {
        let details: String
        let behaviorPatternRaw: String?
        let lifeDirectionRaw: String?
    }
    private struct Profile: Codable {
        let patterns: [String]
        let directions: [String]
        let updatedAt: Date
    }
    private struct PrivateChecklistPayload: Codable { let value: Data? }
    let container: ModelContainer

    /// The caller verifies source private-note recovery before snapshotting.
    /// An absent parent does not mean its private annotation was deleted.
    func capture() throws -> [String: Data] {
        let context = ModelContext(container)
        var values: [String: Data] = [:]
        func add<T: Encodable>(_ key: String, _ value: T) throws {
            values[key] = try AnchorContinuityRecords.encode(value)
        }
        for project in try context.fetch(FetchDescriptor<Project>()) {
            try add("project/" + project.id.uuidString, project.notes)
        }
        for goal in try context.fetch(FetchDescriptor<Goal>()) {
            try add("goal/" + goal.id.uuidString, GoalNotes(notes: goal.notes, keywords: goal.keywords))
        }
        for session in try context.fetch(FetchDescriptor<FocusSession>()) {
            try add("focusSession/" + session.id.uuidString, session.notes)
        }
        for distraction in try context.fetch(FetchDescriptor<Distraction>()) {
            // Keep the native encrypted record's lossless edition lineage and
            // legacy alternatives, never feed it to the hosted projection.
            let encrypted = try distraction.syncedNoteRecord()
            let local = try context.localDistractionNotes?.read(distraction.id)
            if var record = LocalDistractionNotes.Record.reconcile(synced: encrypted, local: local) {
                if !distraction.note.isEmpty || !distraction.keywords.isEmpty {
                    record.preserve(.init(note: distraction.note, keywords: distraction.keywords))
                }
                try add("distraction/" + distraction.id.uuidString, StableDistraction(record))
            } else if !distraction.note.isEmpty || !distraction.keywords.isEmpty {
                try add(
                    "distraction/" + distraction.id.uuidString,
                    StableDistraction(
                        LocalDistractionNotes.Record(
                            current: .init(note: distraction.note, keywords: distraction.keywords))))
            }
        }
        for block in try context.fetch(FetchDescriptor<PlanBlock>()) {
            try add(
                "planBlock/" + block.id.uuidString,
                BlockNotes(
                    details: block.details, loggedTimeNotes: block.loggedTimeNotes,
                    behaviorPatternRaw: block.behaviorPatternRaw, lifeDirectionRaw: block.lifeDirectionRaw))
        }
        for template in try context.fetch(FetchDescriptor<ScheduleTemplate>()) {
            try add(
                "scheduleTemplate/" + template.id.uuidString,
                TemplateNotes(
                    details: template.details, behaviorPatternRaw: template.behaviorPatternRaw,
                    lifeDirectionRaw: template.lifeDirectionRaw))
        }
        for event in try context.fetch(FetchDescriptor<DivergenceEvent>()) {
            try add("divergenceEvent/" + event.id.uuidString, event.note)
        }
        for profile in try context.fetch(FetchDescriptor<BehaviorProfile>()) {
            try add(
                "behaviorProfile/" + profile.id.uuidString,
                Profile(
                    patterns: profile.selectedPatternRawValues, directions: profile.desiredDirectionRawValues,
                    updatedAt: profile.updatedAt))
        }
        let records = AnchorContinuityRecords(container: container)
        try records.inspect(in: .actuals) { transaction in
            for (key, payload) in transaction.payloads {
                let entry = try JSONDecoder().decode(DayLedgerEntry.self, from: payload)
                guard UUID(uuidString: key) == entry.id else { throw AnchorHostedProjection.Error.invalidSource }
                try add("actualEntry/" + entry.id.uuidString, entry.notes)
            }
        }
        try records.inspect(in: .checkIns) { transaction in
            for (key, payload) in transaction.payloads {
                let entry = try JSONDecoder().decode(PlannerCheckIn.self, from: payload)
                guard UUID(uuidString: key) == entry.id else { throw AnchorHostedProjection.Error.invalidSource }
                try add("plannerCheckIn/" + entry.id.uuidString, entry.reason)
            }
        }
        try records.inspect(in: .checklist) { transaction in
            let payloads = transaction.payloads
            var textIDs = try Set(
                payloads.compactMap { key, payload -> String? in
                    guard key.hasSuffix("/item"), try DailyChecklistStore.hostedItemKind(payload) == "text" else {
                        return nil
                    }
                    return String(key.dropLast("/item".count))
                })
            // Previously private text metadata remains distinguishable after
            // its explicit native deletion. Do not resurrect the old item.
            for revision in try revisions()
            where revision.key.hasPrefix("checklist/") && revision.key.hasSuffix("/item") {
                let native = String(revision.key.dropFirst("checklist/".count))
                if transaction.containsVersion(for: native), payloads[native] == nil {
                    textIDs.insert(String(native.dropLast("/item".count)))
                }
            }
            for key in transaction.recordKeys {
                let parts = key.split(separator: "/")
                guard parts.count >= 2 else { continue }
                // Structured item metadata/readings belong exclusively to the
                // hosted ledger. Only their notes and complete text-only items
                // belong to the private annotation zone.
                if parts[1] == "note" || textIDs.contains(String(parts[0])) {
                    try add("checklist/" + key, PrivateChecklistPayload(value: payloads[key]))
                }
            }
        }
        return values
    }

    func revisions() throws -> [Revision] {
        try AnchorContinuityRecords(container: container).inspect(in: .hostedPrivateAnnotations) { transaction in
            try transaction.payloads.map { key, payload in
                let revision = try JSONDecoder().decode(Revision.self, from: payload)
                guard revision.name == key else { throw AnchorHostedProjection.Error.invalidSource }
                return revision
            }
        }
    }

    /// Record local edits before syncing immutable revisions. Every prior
    /// edition remains available, including competing offline edits.
    func captureEdits(now: Date = .now) throws -> [Revision] {
        let latest = Self.latest(try revisions())
        let snapshot = try capture()
        let updates = try snapshot.compactMap { key, payload -> Revision? in
            guard latest[key]?.payload != payload else { return nil }
            // An empty newly imported hosted parent is not a local deletion
            // of another device's private annotation. Only explicit edits to
            // a known private edition may publish its cleared value.
            if latest[key] == nil, try Self.isEmpty(key: key, payload: payload) { return nil }
            let date = max(now, latest[key]?.modifiedAt.addingTimeInterval(0.001) ?? now)
            let exact = Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000)
            return Revision(key: key, id: UUID(), modifiedAt: exact, payload: payload)
        }
        try retain(updates)
        return try revisions()
    }

    private static func isEmpty(key: String, payload: Data) throws -> Bool {
        let decoder = JSONDecoder()
        let kind = key.split(separator: "/").first ?? ""
        switch kind {
        case "project", "focusSession", "divergenceEvent", "actualEntry", "plannerCheckIn":
            return try decoder.decode(String.self, from: payload).isEmpty
        case "goal":
            let value = try decoder.decode(GoalNotes.self, from: payload)
            return value.notes.isEmpty && value.keywords.isEmpty
        case "planBlock":
            let value = try decoder.decode(BlockNotes.self, from: payload)
            return value.details.isEmpty && value.loggedTimeNotes == nil && value.behaviorPatternRaw == nil
                && value.lifeDirectionRaw == nil
        case "scheduleTemplate":
            let value = try decoder.decode(TemplateNotes.self, from: payload)
            return value.details.isEmpty && value.behaviorPatternRaw == nil && value.lifeDirectionRaw == nil
        case "distraction":
            let value = try decoder.decode(StableDistraction.self, from: payload)
            return value.current.note.isEmpty && value.current.keywords.isEmpty && value.legacyAlternates.isEmpty
        case "behaviorProfile":
            let value = try decoder.decode(Profile.self, from: payload)
            return value.patterns.isEmpty && value.directions.isEmpty
        case "checklist": return try decoder.decode(PrivateChecklistPayload.self, from: payload).value == nil
        default: throw AnchorHostedProjection.Error.invalidSource
        }
    }

    func retain(_ incoming: [Revision]) throws {
        guard incoming.count <= 20_000 else { throw AnchorHostedProjection.Error.tooManyRecords }
        try AnchorContinuityRecords(container: container).transaction(
            in: .hostedPrivateAnnotations, keys: incoming.map(\.name)
        ) { transaction in
            for revision in incoming {
                let payload = try AnchorContinuityRecords.encode(revision)
                if let previous = transaction.payloads[revision.name], previous != payload {
                    throw AnchorHostedProjection.Error.invalidSource
                }
                transaction.put(payload, for: revision.name)
            }
        }
    }

    private static func latest(_ revisions: [Revision]) -> [String: Revision] {
        Dictionary(
            revisions.map { ($0.key, $0) },
            uniquingKeysWith: { first, second in
                if first.modifiedAt != second.modifiedAt {
                    return first.modifiedAt > second.modifiedAt ? first : second
                }
                return first.name > second.name ? first : second
            })
    }

    func applySemanticNote(_ draft: AnchorHostedReplicaLedger.PrivateSemanticNote) throws {
        switch draft.kind {
        case "planBlock": try applyTimeLogNote(blockID: draft.recordID, note: draft.note, requestID: draft.requestID)
        case "distraction":
            guard let requestID = UUID(uuidString: draft.requestID) else {
                throw AnchorHostedProjection.Error.invalidSource
            }
            let key = "distraction/" + draft.recordID.uuidString
            let value = StableDistraction(LocalDistractionNotes.Record(current: .init(note: draft.note, keywords: [])))
            let payload = try AnchorContinuityRecords.encode(value)
            if let prior = try revisions().first(where: { $0.id == requestID }) {
                // The note's revision was retained before a crash. Verify its
                // content, then replay the private overlay without duplicating it.
                let saved = try JSONDecoder().decode(StableDistraction.self, from: prior.payload ?? Data())
                guard prior.key == key, saved.current == value.current else {
                    throw AnchorHostedProjection.Error.invalidSource
                }
            } else {
                try retain([Revision(key: key, id: requestID, modifiedAt: Date(), payload: payload)])
            }
            try applyLatest()
        default: throw AnchorHostedProjection.Error.invalidSource
        }
    }

    /// The safe hosted manual-time mutation has a confirmed receipt and its
    /// PlanBlock is already materialized. Persist the native private note and
    /// any exact linked Review copy locally, then capture private revisions.
    func applyTimeLogNote(blockID: UUID, note: String, requestID: String) throws {
        let context = ModelContext(container)
        let blocks = try context.fetch(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.id == blockID }))
        guard blocks.count <= 1 else { throw AnchorHostedProjection.Error.duplicateIdentity }
        guard let block = blocks.first, block.isUnplannedTimeLog, block.sessionID == nil else {
            // A later hosted deletion may precede this device's feed import.
            // Preserve the committed user's private draft without resurrecting
            // the deleted safe parent or blocking all subsequent sync.
            guard let id = UUID(uuidString: requestID) else { throw AnchorHostedProjection.Error.invalidSource }
            let key = "retainedTimeLogNote/" + blockID.uuidString
            let payload = try AnchorContinuityRecords.encode(note)
            if let existing = try revisions().first(where: { $0.id == id }) {
                guard existing.key == key, existing.payload == payload else {
                    throw AnchorHostedProjection.Error.invalidSource
                }
            } else {
                try retain([Revision(key: key, id: id, modifiedAt: Date(), payload: payload)])
            }
            return
        }
        block.recordedNotes = note
        let key = blockID.uuidString
        let continuity = AnchorContinuityRecords(container: container)
        try continuity.transaction(in: .actuals, keys: [key], context: context, save: false) { transaction in
            if let bytes = transaction.payloads[key] {
                var entry = try JSONDecoder().decode(DayLedgerEntry.self, from: bytes)
                if entry.id == blockID {
                    entry.notes = note
                    transaction.put(try AnchorContinuityRecords.encode(entry), for: key)
                }
            }
        }
        if context.hasChanges { try context.save() }
        _ = try captureEdits()
    }

    /// Apply the latest immutable private annotations after the safe hosted
    /// parent graph is materialized. Missing parents retain their private
    /// events without resurrecting hosted deleted records.
    func applyLatest() throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let latest = Self.latest(try revisions())
        let decoder = JSONDecoder()
        do {
            for project in try context.fetch(FetchDescriptor<Project>()) {
                if let bytes = latest["project/" + project.id.uuidString]?.payload {
                    project.notes = try decoder.decode(String.self, from: bytes)
                }
            }
            for goal in try context.fetch(FetchDescriptor<Goal>()) {
                if let bytes = latest["goal/" + goal.id.uuidString]?.payload {
                    let data = try decoder.decode(GoalNotes.self, from: bytes)
                    goal.notes = data.notes
                    goal.keywords = data.keywords
                }
            }
            for session in try context.fetch(FetchDescriptor<FocusSession>()) {
                if let bytes = latest["focusSession/" + session.id.uuidString]?.payload {
                    session.notes = try decoder.decode(String.self, from: bytes)
                }
            }
            for distraction in try context.fetch(FetchDescriptor<Distraction>()) {
                if let bytes = latest["distraction/" + distraction.id.uuidString]?.payload {
                    let remote = try decoder.decode(StableDistraction.self, from: bytes).record
                    if let merged = LocalDistractionNotes.Record.reconcile(
                        synced: remote, local: distraction.resolvedNoteRecord())
                    {
                        try context.localDistractionNotes?.write(merged, id: distraction.id)
                        distraction.continuityContent = try AnchorContinuityRecords.encode(merged)
                        distraction.note = ""
                        distraction.keywords = []
                        distraction.privateDraft = nil
                    }
                }
            }
            for block in try context.fetch(FetchDescriptor<PlanBlock>()) {
                if let bytes = latest["planBlock/" + block.id.uuidString]?.payload {
                    let data = try decoder.decode(BlockNotes.self, from: bytes)
                    block.details = data.details
                    block.loggedTimeNotes = data.loggedTimeNotes
                    block.behaviorPatternRaw = data.behaviorPatternRaw
                    block.lifeDirectionRaw = data.lifeDirectionRaw
                }
            }
            for template in try context.fetch(FetchDescriptor<ScheduleTemplate>()) {
                if let bytes = latest["scheduleTemplate/" + template.id.uuidString]?.payload {
                    let data = try decoder.decode(TemplateNotes.self, from: bytes)
                    template.details = data.details
                    template.behaviorPatternRaw = data.behaviorPatternRaw
                    template.lifeDirectionRaw = data.lifeDirectionRaw
                }
            }
            for event in try context.fetch(FetchDescriptor<DivergenceEvent>()) {
                if let bytes = latest["divergenceEvent/" + event.id.uuidString]?.payload {
                    event.note = try decoder.decode(String.self, from: bytes)
                }
            }
            var profiles = Dictionary(
                try context.fetch(FetchDescriptor<BehaviorProfile>()).map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first })
            for (key, revision) in latest where key.hasPrefix("behaviorProfile/") {
                guard let id = UUID(uuidString: String(key.dropFirst("behaviorProfile/".count))),
                    let bytes = revision.payload
                else { throw AnchorHostedProjection.Error.invalidSource }
                let data = try decoder.decode(Profile.self, from: bytes)
                let profile: BehaviorProfile
                if let existing = profiles[id] {
                    profile = existing
                } else {
                    profile = BehaviorProfile(id: id)
                    context.insert(profile)
                    profiles[id] = profile
                }
                profile.selectedPatternRawValues = data.patterns
                profile.desiredDirectionRawValues = data.directions
                profile.updatedAt = data.updatedAt
            }
            let continuity = AnchorContinuityRecords(container: container)
            try continuity.transaction(in: .actuals, context: context, save: false) { transaction in
                for (key, payload) in transaction.payloads {
                    var entry = try decoder.decode(DayLedgerEntry.self, from: payload)
                    if let bytes = latest["actualEntry/" + entry.id.uuidString]?.payload {
                        entry.notes = try decoder.decode(String.self, from: bytes)
                        transaction.put(try AnchorContinuityRecords.encode(entry), for: key)
                    }
                }
            }
            try continuity.transaction(in: .checkIns, context: context, save: false) { transaction in
                for (key, payload) in transaction.payloads {
                    var checkIn = try decoder.decode(PlannerCheckIn.self, from: payload)
                    if checkIn.outcome == .blocked,
                        let bytes = latest["plannerCheckIn/" + checkIn.id.uuidString]?.payload
                    {
                        checkIn.reason = try decoder.decode(String.self, from: bytes)
                        transaction.put(try AnchorContinuityRecords.encode(checkIn), for: key)
                    }
                }
            }
            try continuity.transaction(in: .checklist, context: context, save: false) { transaction in
                let privateKeys = latest.filter { $0.key.hasPrefix("checklist/") }
                // Inspect text item identities first; applying an encrypted
                // annotation may never replace a hosted structured item.
                var textIDs = Set<String>()
                var deletedTextIDs = Set<String>()
                for (key, revision) in privateKeys where key.hasSuffix("/item") {
                    let native = String(key.dropFirst("checklist/".count))
                    guard let bytes = revision.payload else { continue }
                    if let prior = transaction.payloads[native], try DailyChecklistStore.hostedItemKind(prior) != "text"
                    {
                        throw AnchorHostedProjection.Error.invalidSource
                    }
                    let id = String(native.dropLast("/item".count))
                    if let value = try decoder.decode(PrivateChecklistPayload.self, from: bytes).value {
                        guard try DailyChecklistStore.hostedItemKind(value) == "text" else {
                            throw AnchorHostedProjection.Error.invalidSource
                        }
                        textIDs.insert(id)
                    } else {
                        deletedTextIDs.insert(id)
                    }
                }
                for (key, revision) in privateKeys {
                    let native = String(key.dropFirst("checklist/".count))
                    let parts = native.split(separator: "/")
                    guard parts.count >= 2, ["item", "archived", "check", "number", "note"].contains(String(parts[1])),
                        let bytes = revision.payload
                    else { continue }
                    let id = String(parts[0])
                    if deletedTextIDs.contains(id) {
                        transaction.put(nil, for: native)
                        continue
                    }
                    guard parts[1] == "note" || textIDs.contains(id) else { continue }
                    let value = try decoder.decode(PrivateChecklistPayload.self, from: bytes).value
                    transaction.put(value, for: native)
                }
            }
            if context.hasChanges {
                try context.save()
                if latest.keys.contains(where: { $0.hasPrefix("checklist/") }) {
                    NotificationCenter.default.post(name: .dailyChecklistChanged, object: nil)
                }
                if latest.keys.contains(where: { $0.hasPrefix("actualEntry/") }) {
                    NotificationCenter.default.post(name: .actualEntriesChanged, object: nil)
                }
                if latest.keys.contains(where: { $0.hasPrefix("plannerCheckIn/") }) {
                    NotificationCenter.default.post(name: .plannerCheckInsChanged, object: nil)
                }
            }
        } catch {
            context.rollback()
            throw error
        }
    }
}
#endif
