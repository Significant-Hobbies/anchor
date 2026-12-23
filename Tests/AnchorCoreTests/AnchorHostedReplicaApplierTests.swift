#if !os(watchOS)
import Foundation
import SwiftData
import Testing
@testable import AnchorCore

@Suite("Hosted Anchor local-only materialization") @MainActor struct AnchorHostedReplicaApplierTests {
    private func version(_ row: AnchorHostedRecord, payload: String? = nil) -> AnchorHostedVersionedRecord {
        .init(
            kind: row.kind, id: row.id, payload: payload ?? row.payload, version: UUID().uuidString.lowercased(),
            modifiedAt: row.sourceModifiedAt)
    }
    private func rewrite(_ row: AnchorHostedRecord, _ edits: [String: Any]) throws -> AnchorHostedVersionedRecord {
        var fields = try #require(JSONSerialization.jsonObject(with: Data(row.payload!.utf8)) as? [String: Any])
        for (key, value) in edits { fields[key] = value }
        return version(
            row,
            payload: String(
                decoding: try JSONSerialization.data(
                    withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
    }

    @Test func recordedTimePersistsBeforeSyncAndRetainsPrivateReflection() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "replica.store")
        let container = try AnchorHostedReplicaApplier(replicaURL: url).container
        let start = Date(timeIntervalSince1970: 1_000_000)
        let block = PlanBlock(title: "Walk", plannedStart: start, plannedSeconds: 1800)
        container.mainContext.insert(block)
        try container.mainContext.save()
        let store = DayLedgerStore(storeURL: url, container: container)
        var entry = DayLedgerEntry(id: block.id, title: "Walk", start: start, end: block.plannedEnd, sourcePlanID: block.id)
        try AnchorHostedNativeWorkspace.persistRecordedTime(in: container, entry: entry, original: nil)
        var original = entry
        original.notes = "private reflection"
        try store.save(original, replacing: entry)
        entry.title = "Morning walk"
        try AnchorHostedNativeWorkspace.persistRecordedTime(in: container, entry: entry, original: original)
        #expect(throws: AnchorCommandError.self) {
            try AnchorHostedNativeWorkspace.persistRecordedTime(in: container, entry: entry, original: original)
        }
        let other = try AnchorHostedReplicaApplier(replicaURL: url).container
        let reopened = DayLedgerStore(storeURL: url, container: other)
        let rows = try reopened.load().entries
        #expect(rows.count == 1 && rows.first?.notes == original.notes && rows.first?.title == entry.title)
        let payload = try #require(reopened.hostedProjection().first?.payload)
        #expect(payload.contains(block.id.uuidString.lowercased()) && !payload.contains(original.notes))
    }

    @Test func localTimeLogIsDurableBeforeNetworkAndKeepsNotesPrivate() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "replica.store")
        let container = try AnchorHostedReplicaApplier(replicaURL: url).container
        let id = UUID()
        let start = Date(timeIntervalSince1970: 1_000_000)
        let end = start.addingTimeInterval(4200)
        func save(existing: Bool, original: Date? = nil, end: Date?) throws {
            try AnchorHostedNativeWorkspace.persistTimeLog(in: container, id: id, existing: existing,
                originalUpdate: original, title: " Gym ", start: start, end: end, kind: .focus, projectID: nil,
                notes: "private log note")
        }
        let duration = try ContinuousClock().measure { try save(existing: false, end: end) }
        print("Local time log save (temporary disk replica):", duration)
        let other = try AnchorHostedReplicaApplier(replicaURL: url).container
        let log = try #require(other.mainContext.fetch(FetchDescriptor<PlanBlock>()).first)
        #expect(log.title == "Gym" && log.isUnplannedTimeLog && log.actualEndedAt == end)
        #expect(log.recordedNotes == "private log note")
        try AnchorContinuityRecords(container: other).transaction(in: .hostedTimerState) {
            $0.put(Data(#"{"activeSessionID":null,"planBlockID":null,"capturePending":false}"#.utf8), for: "active")
        }
        let projection = try AnchorHostedProjection(container: other, storeURL: url).snapshot(migrating: false)
        let payload = try #require(projection.first { $0.kind == "planBlock" }?.payload)
        #expect(!payload.contains("private log note"))
        #expect(throws: AnchorCommandError.self) { try save(existing: false, end: end) }
        #expect(throws: AnchorCommandError.self) { try save(existing: true, original: start, end: end) }
        #expect(throws: AnchorCommandError.self) { try save(existing: true, original: log.updatedAt, end: start) }
        let store = DayLedgerStore(storeURL: url, container: container)
        try store.save(DayLedgerEntry(id: id, title: "Review", start: start, end: end), replacing: nil)
        try save(existing: true, original: log.updatedAt, end: end.addingTimeInterval(60))
        #expect(try store.load().entries.first?.end == end.addingTimeInterval(60))
        #expect(try store.load().entries.first?.title == "Review")
        #expect(try container.mainContext.fetchCount(FetchDescriptor<PlanBlock>()) == 1)
        let updated = try #require(container.mainContext.fetch(FetchDescriptor<PlanBlock>()).first)
        try AnchorHostedNativeWorkspace.persistTimeLog(in: container, id: id, existing: true,
            originalUpdate: updated.updatedAt, title: "Gym", start: start, end: end, kind: .focus,
            projectID: nil, notes: "")
        let after = try AnchorHostedProjection(container: container, storeURL: url).snapshot(migrating: false)
        for kind in ["planBlock", "actualEntry"] {
            let row = try #require(after.first { $0.kind == kind }?.payload)
            let fields = try #require(JSONSerialization.jsonObject(with: Data(row.utf8)) as? [String: Any])
            #expect(fields["privateDeletionProtected"] as? Bool == true)
        }
    }

    @Test func ongoingTimeLogPrivateEditPreservesIndependentReviewNote() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "replica.store")
        let applier = try AnchorHostedReplicaApplier(replicaURL: url)
        let date = Date(timeIntervalSince1970: 1_000_000)
        let block = PlanBlock(title: "Time log", plannedStart: date, plannedSeconds: 60)
        block.isUnplannedTimeLog = true
        block.recordManualTime(start: date, end: date.addingTimeInterval(60), updatedAt: date)
        applier.container.mainContext.insert(block)
        try applier.container.mainContext.save()
        let id = block.id
        let review = DayLedgerEntry(
            id: id, title: "Review", start: date, end: date.addingTimeInterval(60), notes: "Independent reflection")
        let store = DayLedgerStore(storeURL: url, container: applier.container)
        try store.save(review, replacing: nil)
        let annotations = AnchorPrivateAnnotations(container: applier.container)
        let draft = AnchorHostedReplicaLedger.PrivateSemanticNote(
            requestID: UUID().uuidString.lowercased(), kind: "planBlock", recordID: id, note: "Log note")
        try annotations.applySemanticNote(draft)
        #expect(try store.load().entries.first?.notes == "Independent reflection")
        try annotations.applySemanticNote(draft, reviewVersionStillCurrent: true)
        #expect(try store.load().entries.first?.notes == "Log note")
        let context = ModelContext(applier.container)
        let ongoing = try #require(context.fetch(FetchDescriptor<PlanBlock>()).first)
        ongoing.recordManualTime(start: date, end: nil, updatedAt: date.addingTimeInterval(90))
        try context.save()
        let nextDraft = AnchorHostedReplicaLedger.PrivateSemanticNote(
            requestID: UUID().uuidString.lowercased(), kind: "planBlock", recordID: id, note: "Ongoing note")
        try annotations.applySemanticNote(nextDraft, reviewVersionStillCurrent: true)
        #expect(try store.load().entries.first?.notes == "Log note")
        #expect(
            try ModelContext(applier.container).fetch(FetchDescriptor<PlanBlock>()).first?.recordedNotes
                == "Ongoing note")
    }

    @Test func appliesSafeUpdatesAndRetainsPrivateContentsOnExactTombstone() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "replica.store")
        let applier = try AnchorHostedReplicaApplier(replicaURL: url)
        let context = applier.container.mainContext
        let date = Date(timeIntervalSince1970: 1_000_000)
        let project = Project(name: "Fixture project", notes: "PRIVATE_PROJECT", createdAt: date)
        let block = PlanBlock(
            projectID: project.id, title: "Fixture block", details: "PRIVATE_BLOCK", plannedStart: date,
            plannedSeconds: 60)
        let session = FocusSession(
            goal: nil, intent: "Fixture focus", project: project, notes: "PRIVATE_SESSION", plannedSeconds: 60,
            startedAt: date)
        session.stateRaw = "finished"
        session.runningSince = nil
        session.endedAt = date.addingTimeInterval(60)
        session.bankedSeconds = 60
        context.insert(project)
        context.insert(block)
        context.insert(session)
        try context.save()
        let ledger = DayLedgerStore(storeURL: url, container: applier.container)
        let actual = DayLedgerEntry(
            title: "Actual fixture", start: date, end: date.addingTimeInterval(60), notes: "PRIVATE_ACTUAL")
        try ledger.save(actual, replacing: nil)
        let snapshot = try AnchorHostedProjection(container: applier.container, storeURL: url).snapshot()
        let projectRow = try #require(snapshot.first { $0.kind == "project" })
        let blockRow = try #require(snapshot.first { $0.kind == "planBlock" })
        let sessionRow = try #require(snapshot.first { $0.kind == "focusSession" })
        let actualRow = try #require(snapshot.first { $0.kind == "actualEntry" })
        // A replica which has only fetched the hosted graph must preserve
        // the remote protection even before private iCloud notes arrive.
        let secondaryURL = root.appending(path: "secondary.store")
        let secondary = try AnchorHostedReplicaApplier(replicaURL: secondaryURL)
        try secondary.apply(snapshot.map { version($0) })
        let projectedSecondary = try AnchorHostedProjection(container: secondary.container, storeURL: secondaryURL)
            .snapshot()
        for kind in ["planBlock", "actualEntry"] {
            #expect(
                projectedSecondary.first { $0.kind == kind }?.payload?.contains("\"privateDeletionProtected\":true")
                    == true)
        }
        #expect(
            try ModelContext(secondary.container).fetch(FetchDescriptor<PlanBlock>()).first?.details.isEmpty == true)
        #expect(
            try DayLedgerStore(storeURL: secondaryURL, container: secondary.container).load().entries.first?.notes
                .isEmpty == true)
        let updated = [
            try rewrite(projectRow, ["name": "Hosted project"]),
            try rewrite(blockRow, ["title": "Hosted block", "integrationProtection": "calendar"]),
            try rewrite(sessionRow, ["intent": "Hosted intent"]), try rewrite(actualRow, ["title": "Hosted actual"]),
        ]
        try applier.apply(updated)
        try applier.apply(updated)
        let fresh = ModelContext(applier.container)
        #expect(try fresh.fetch(FetchDescriptor<Project>()).first?.name == "Hosted project")
        #expect(try fresh.fetch(FetchDescriptor<Project>()).first?.notes == "PRIVATE_PROJECT")
        #expect(try fresh.fetch(FetchDescriptor<FocusSession>()).first?.notes == "PRIVATE_SESSION")
        #expect(try fresh.fetch(FetchDescriptor<PlanBlock>()).first?.details == "PRIVATE_BLOCK")
        #expect(try ledger.load().entries.first?.notes == "PRIVATE_ACTUAL")
        let projected = try AnchorHostedProjection(container: applier.container, storeURL: url).snapshot()
        #expect(
            projected.first { $0.kind == "planBlock" }?.payload?.contains("\"integrationProtection\":\"calendar\"")
                == true)
        // A tombstone retains private contents in a local-only recovery domain.
        let tombstone = AnchorHostedVersionedRecord(
            kind: "planBlock", id: blockRow.id, payload: nil, version: UUID().uuidString.lowercased(), modifiedAt: 2)
        try applier.apply([tombstone])
        try applier.apply([tombstone])
        #expect(try ModelContext(applier.container).fetch(FetchDescriptor<PlanBlock>()).isEmpty)
        let privateRecovery = try AnchorContinuityRecords(container: applier.container).inspect(
            in: .hostedPrivateRecovery
        ) { $0.payloads }
        #expect(privateRecovery.count == 1)
        #expect(privateRecovery.values.contains { String(decoding: $0, as: UTF8.self).contains("PRIVATE_BLOCK") })
        let annotations = AnchorPrivateAnnotations(container: applier.container)
        let draft = AnchorHostedReplicaLedger.PrivateSemanticNote(
            requestID: UUID().uuidString.lowercased(), kind: "distraction", recordID: UUID(),
            note: "PRIVATE_REJECTED_CAPTURE")
        try annotations.retainRejectedNotes([draft])
        try annotations.retainRejectedNotes([draft])
        let recovered = try annotations.recoveryItems()
        #expect(recovered.contains { $0.title == "Recovered planner note" && $0.text.contains("PRIVATE_BLOCK") })
        #expect(recovered.filter { $0.text.contains("PRIVATE_REJECTED_CAPTURE") }.count == 1)
        #expect(
            !(try AnchorHostedProjection(container: applier.container, storeURL: url).snapshot()).contains {
                $0.payload?.contains("PRIVATE_BLOCK") == true
            })
    }

    @Test func createsReferencedHistoryAndStructuredContinuityFromCompleteReplicaAndRollsBackMalformedPage() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try AnchorStore.makeContainer(kind: .inMemory)
        let sourceURL = root.appending(path: "source.store")
        let date = Date(timeIntervalSince1970: 1_000_000)
        let day = DailyChecklist.dateKey(for: date, timeZone: .gmt)
        let goal = Goal(title: "Fixture goal")
        let project = Project(name: "Fixture project")
        let session = FocusSession(
            goal: goal, intent: "Fixture focus", project: project, plannedSeconds: 60, startedAt: date)
        session.stateRaw = "finished"
        session.runningSince = nil
        session.endedAt = date.addingTimeInterval(60)
        session.bankedSeconds = 60
        source.mainContext.insert(goal)
        source.mainContext.insert(project)
        source.mainContext.insert(session)
        try source.mainContext.save()
        let list = DailyChecklistStore(storeURL: sourceURL, container: source)
        let item = try list.add("Measure fixture", kind: .number).items.last!
        _ = try list.setNumber(0, itemID: item.id, on: day, now: { date }, timeZone: { .gmt })
        let priorities = ThreeThingsStore(container: source)
        let original = try #require(priorities.load(days: [day])[day])
        _ = try priorities.saveTitles([0: "Three Things fixture"], from: original)
        let rows = try AnchorHostedProjection(container: source, storeURL: sourceURL).snapshot()
        let url = root.appending(path: "replica.store")
        let applier = try AnchorHostedReplicaApplier(replicaURL: url)
        try applier.apply(rows.reversed().map { version($0) })
        let local = try #require(ModelContext(applier.container).fetch(FetchDescriptor<FocusSession>()).first)
        #expect(local.goal?.id == goal.id)
        #expect(local.project?.id == project.id)
        #expect(
            try DailyChecklistStore(storeURL: url, container: applier.container).load().items.first?.number(on: day)
                == 0)
        #expect(
            try ThreeThingsStore(container: applier.container).load(days: [day])[day]?.things[0]?.title
                == "Three Things fixture")
        let projectRow = try #require(rows.first { $0.kind == "project" })
        let malformed = AnchorHostedVersionedRecord(
            kind: "focusSession", id: session.id.uuidString.lowercased(), payload: "{}",
            version: UUID().uuidString.lowercased(), modifiedAt: 2)
        #expect(throws: AnchorHostedReplicaApplier.ApplyError.invalidRecord) {
            try applier.apply([try rewrite(projectRow, ["name": "Must rollback"]), malformed])
        }
        #expect(try ModelContext(applier.container).fetch(FetchDescriptor<Project>()).first?.name == "Fixture project")
    }
}
#endif
