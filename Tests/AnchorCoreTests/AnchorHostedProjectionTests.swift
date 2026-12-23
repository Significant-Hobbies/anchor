#if !os(watchOS)
import Foundation
import PersonalSyncKit
import SwiftData
import Testing
@testable import AnchorCore

@Suite("Hosted Anchor approved projection") @MainActor struct AnchorHostedProjectionTests {
    @Test func nativeMcpReauthorizationRequiresExactRevisionAndActiveOwnerReceipt() throws {
        let epoch = UUID().uuidString.lowercased()
        func authority(epoch value: String = epoch, revision: Int = 7, mcpAllowed: Bool = false,
                       nativeAllowed: Bool = true, state: String = "active") throws -> HostedJournalAuthority {
            let bytes = try JSONSerialization.data(withJSONObject: ["epoch": value, "consentRevision": revision,
                "state": state, "sequence": 0, "mcpAllowed": mcpAllowed, "nativeAllowed": nativeAllowed,
                "nativeRevision": 1])
            return try JSONDecoder().decode(HostedJournalAuthority.self, from: bytes)
        }
        let consent = try #require(AnchorHostedMcpConsent(authority: authority()))
        let wire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(consent)) as? [String: Any])
        #expect(Set(wire.keys) == ["epoch", "expectedConsentRevision", "confirm"])
        #expect(wire["epoch"] as? String == epoch)
        #expect(wire["expectedConsentRevision"] as? Int == 7)
        #expect(wire["confirm"] as? Bool == true)
        #expect(consent.accepts(try authority(revision: 8, mcpAllowed: true)))
        #expect(!consent.accepts(try authority(revision: 7, mcpAllowed: true)))
        #expect(!consent.accepts(try authority(revision: 9, mcpAllowed: true)))
        #expect(!consent.accepts(try authority(epoch: UUID().uuidString.lowercased(), revision: 8, mcpAllowed: true)))
        #expect(!consent.accepts(try authority(revision: 8, mcpAllowed: true, nativeAllowed: false)))
        #expect(!consent.accepts(try authority(revision: 8)))
        #expect(AnchorHostedMcpConsent(authority: try authority(mcpAllowed: true)) == nil)
        #expect(AnchorHostedMcpConsent(authority: try authority(nativeAllowed: false)) == nil)
        #expect(AnchorHostedMcpConsent(authority: try authority(state: "staging")) == nil)
    }

    @Test func sourceSnapshotLeavesPrivateDataAndLegacyStoresIntact() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "anchor.store")
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let date = Date(timeIntervalSince1970: 1_000_000)
        let project = Project(name: "Public project fixture", notes: "PRIVATE_PROJECT", createdAt: date)
        let block = PlanBlock(
            projectID: project.id, title: "Planner fixture", details: "PRIVATE_PLAN", plannedStart: date,
            plannedSeconds: 900, behaviorPattern: .snacking, lifeDirection: .focus)
        block.externalEventKey = "PRIVATE_CALENDAR_ID"
        block.reminderExternalIdentifier = "PRIVATE_REMINDER_ID"
        let session = FocusSession(
            goal: nil, intent: "Focus fixture", project: project, notes: "PRIVATE_SESSION", plannedSeconds: 900,
            startedAt: date)
        session.stateRaw = SessionState.finished.rawValue
        session.runningSince = nil
        session.endedAt = date.addingTimeInterval(900)
        session.bankedSeconds = 900
        session.endReasonRaw = SessionEndReason.completed.rawValue
        session.tagIDStrings = [UUID().uuidString, "PRIVATE_LEGACY_TAG"]
        let distraction = Distraction(note: "PRIVATE_DISTRACTION", session: session)
        distraction.note = "PRIVATE_LEGACY_DISTRACTION"
        distraction.keywords = ["PRIVATE_KEYWORD"]
        context.insert(project)
        context.insert(block)
        context.insert(session)
        context.insert(distraction)
        try context.save()
        let checklist = DailyChecklistStore(storeURL: url, container: container)
        let checked = try checklist.add("Structured fixture", kind: .checkbox).items.last!
        let textItem = try checklist.add("PRIVATE_TEXT_ITEM", kind: .text).items.last!
        let day = DailyChecklist.dateKey(for: date, timeZone: .gmt)
        _ = try checklist.setChecked(true, itemID: checked.id, on: day, now: { date }, timeZone: { .gmt })
        _ = try checklist.setNote(
            "PRIVATE_CHECKLIST_NOTE", itemID: checked.id, on: day, now: { date }, timeZone: { .gmt })
        _ = try checklist.setText(
            "PRIVATE_CHECKLIST_TEXT", itemID: textItem.id, on: day, now: { date }, timeZone: { .gmt })
        let actual = DayLedgerEntry(
            title: "Actual fixture", start: date, end: date.addingTimeInterval(60), notes: "PRIVATE_ACTUAL")
        let ledger = DayLedgerStore(storeURL: url, container: container)
        try ledger.save(actual, replacing: nil)
        let checkIn = PlannerCheckIn(
            id: UUID(), title: "Check-in fixture", plannedStart: date, outcome: .blocked, reason: "PRIVATE_BLOCKER")
        let checkIns = PlannerCheckInStore(storeURL: url, container: container)
        try checkIns.save(checkIn)
        let priorities = ThreeThingsStore(container: container)
        let original = try #require(priorities.load(days: [day])[day])
        _ = try priorities.saveTitles([0: "Priority fixture"], from: original)
        let sourceCount = try context.fetchCount(FetchDescriptor<AnchorContinuityRecord>())
        let projection = AnchorHostedProjection(container: container, storeURL: url)
        let snapshot = try projection.snapshot()
        let repeatSnapshot = try projection.snapshot()
        #expect(snapshot == repeatSnapshot)
        let wire = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        #expect(!wire.contains("PRIVATE_"))
        #expect(!wire.contains("behaviorPattern"))
        #expect(!wire.contains(textItem.id.uuidString.lowercased()))
        #expect(
            snapshot.contains {
                $0.kind == "planBlock" && $0.payload?.contains("\"integrationProtection\":\"both\"") == true
            })
        for kind in ["planBlock", "actualEntry"] {
            #expect(
                snapshot.contains {
                    $0.kind == kind && $0.payload?.contains("\"privateDeletionProtected\":true") == true
                })
        }
        #expect(try AnchorHostedPrivateDeletionProtection.projected(hasPrivateContent: false, known: nil) == false)
        #expect(
            try AnchorHostedPrivateDeletionProtection.projected(
                hasPrivateContent: false,
                known: AnchorContinuityRecords.encode(AnchorHostedPrivateDeletionProtection.unknown)) == nil)
        #expect(
            try AnchorHostedPrivateDeletionProtection.projected(
                hasPrivateContent: false,
                known: AnchorContinuityRecords.encode(AnchorHostedPrivateDeletionProtection.protected)) == true)
        #expect(snapshot.contains { $0.kind == "checklistCheck" && $0.payload?.contains("\"checked\":true") == true })
        #expect(snapshot.contains { $0.kind == "plannerCheckIn" && $0.payload?.contains("Blocked") == true })
        #expect(snapshot.contains { $0.kind == "threeThing" && $0.payload?.contains("Priority fixture") == true })
        #expect(try context.fetchCount(FetchDescriptor<AnchorContinuityRecord>()) == sourceCount)
        #expect(project.notes == "PRIVATE_PROJECT")
        #expect(block.details == "PRIVATE_PLAN")
        #expect(try ledger.load().entries.first?.notes == "PRIVATE_ACTUAL")
        #expect(try checkIns.load().records[checkIn.id]?.reason == "PRIVATE_BLOCKER")
    }

    @Test func forbidsActivatingWhileNativeTimerRemainsActive() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        container.mainContext.insert(FocusSession(goal: nil, plannedSeconds: 900))
        try container.mainContext.save()
        let projection = AnchorHostedProjection(
            container: container, storeURL: URL(filePath: "/unused-synthetic-anchor"))
        #expect(throws: AnchorHostedProjection.Error.activeTimer) { try projection.snapshot() }
    }

    @Test func signedWireEncodesExplicitNullsAndAcceptsLegacyOmissions() throws {
        let id = UUID().uuidString.lowercased()
        let row = try AnchorHostedRecord(kind: "actualEntry", id: id, fields: nil)
        let encoded = try JSONEncoder().encode(row)
        let fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(fields["payload"] is NSNull)
        let oldRow = try JSONSerialization.data(withJSONObject: ["kind": "actualEntry", "id": id, "sourceModifiedAt": 0])
        #expect(try JSONDecoder().decode(AnchorHostedRecord.self, from: oldRow) == row)

        let mutation = AnchorHostedReplicaMutation(kind: "actualEntry", id: id, expectedVersion: nil, payload: nil)
        let mutationFields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(mutation)) as? [String: Any])
        #expect(mutationFields["expectedVersion"] is NSNull)
        #expect(mutationFields["payload"] is NSNull)
        let oldMutation = try JSONSerialization.data(withJSONObject: ["kind": "actualEntry", "id": id])
        #expect(try JSONDecoder().decode(AnchorHostedReplicaMutation.self, from: oldMutation) == mutation)
    }

    @Test func manifestUsesExactRawUTF8AndStableTimestamp() throws {
        let row = try AnchorHostedRecord(
            kind: "timerState", id: "active",
            fields: ["activeSessionID": NSNull(), "planBlockID": NSNull(), "capturePending": false])
        #expect(row.payload == #"{"activeSessionID":null,"capturePending":false,"planBlockID":null}"#)
        let payloadHash = AnchorHostedProjection.digest(Data(row.payload!.utf8))
        #expect(
            AnchorHostedProjection.manifest([row])
                == AnchorHostedProjection.digest(Data("timerState\tactive\t0\t\(payloadHash)\n".utf8)))
    }
}
#endif
