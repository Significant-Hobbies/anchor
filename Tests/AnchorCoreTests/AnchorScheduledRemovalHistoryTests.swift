#if !os(watchOS)
import Foundation
import SwiftData
import Testing
@testable import AnchorCore

@Suite("Scheduled occurrence removal preserves actual history") @MainActor
struct AnchorScheduledRemovalHistoryTests {
    @Test func removesLinkedBlockWithoutChangingSavedReviewOrDuplicatingItsSession() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "source.store")
        let source = try AnchorStore.makeContainer(kind: .localOnly, url: url)
        let context = source.mainContext
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let session = FocusSession(goal: nil, intent: "Observed focus", plannedSeconds: 600, startedAt: date)
        session.stateRaw = SessionState.finished.rawValue
        session.runningSince = nil
        session.endedAt = date.addingTimeInterval(600)
        session.bankedSeconds = 600
        session.endReasonRaw = SessionEndReason.completed.rawValue
        let block = PlanBlock(title: "Scheduled focus", details: "PRIVATE_SOURCE_PLAN_NOTE", plannedStart: date,
                              plannedSeconds: 600)
        block.sessionID = session.id
        block.stateRaw = PlanBlockState.completed.rawValue
        block.actualStartedAt = date
        block.actualEndedAt = date.addingTimeInterval(600)
        context.insert(session)
        context.insert(block)
        try context.save()
        let store = DayLedgerStore(storeURL: url, container: source)
        let original = DayLedgerEntry(id: block.id, title: "Corrected saved actual", start: date.addingTimeInterval(60),
                                      end: date.addingTimeInterval(660), notes: "PRIVATE_REVIEW_NOTE")
        try store.save(original, replacing: nil)

        try DayPlanService(context: context).deleteScheduledEntry(block.snapshot())
        let fresh = ModelContext(source)
        #expect(try fresh.fetchCount(FetchDescriptor<PlanBlock>()) == 0)
        let sessions = try fresh.fetch(FetchDescriptor<FocusSession>())
        #expect(sessions.count == 1)
        let actual = try #require(store.load().entries.first)
        #expect(actual.title == original.title)
        #expect(actual.start == original.start)
        #expect(actual.end == original.end)
        #expect(actual.notes == original.notes)
        #expect(actual.sourcePlanID == block.id)
        #expect(actual.sourceSessionID == session.id)
        #expect(actual.retainedPlanNoteText.contains("PRIVATE_SOURCE_PLAN_NOTE"))
        let actuals = DayLedgerActuals.materialize(saved: [actual], blocks: [], sessions: sessions, allBlocks: [])
        #expect(actuals == [actual])

        let safe = try AnchorHostedProjection(container: source, storeURL: url).snapshot()
        let entry = try #require(safe.first { $0.kind == "actualEntry" })
        let payload = try #require(entry.payload)
        #expect(payload.contains(session.id.uuidString.lowercased()))
        #expect(payload.contains("\"privateDeletionProtected\":true"))
        #expect(!String(decoding: try JSONEncoder().encode(safe), as: UTF8.self).contains("PRIVATE_"))
        let annotated = try AnchorPrivateAnnotations(container: source).capture(includeQuarterHistory: true)
        let replica = try AnchorHostedReplicaApplier(replicaURL: root.appending(path: "replica.store"))
        try replica.apply(safe.map { .init(kind: $0.kind, id: $0.id, payload: $0.payload,
            version: UUID().uuidString.lowercased(), modifiedAt: $0.sourceModifiedAt) })
        let privateStore = AnchorPrivateAnnotations(container: replica.container)
        try privateStore.retain(annotated.map { .init(key: $0.key, id: UUID(), modifiedAt: .now, payload: $0.value) })
        try privateStore.applyLatest()
        let replicaStore = DayLedgerStore(storeURL: root.appending(path: "replica.store"), container: replica.container)
        let restored = try #require(replicaStore.load().entries.first)
        #expect(restored == actual)
        #expect(try privateStore.recoveryItems().contains { $0.text.contains("PRIVATE_SOURCE_PLAN_NOTE") })
        try replica.apply([.init(kind: "actualEntry", id: entry.id, payload: nil,
            version: UUID().uuidString.lowercased(), modifiedAt: 1)])
        #expect(try privateStore.recoveryItems().contains {
            $0.title == "Recovered review note and source plan" && $0.text.contains("PRIVATE_SOURCE_PLAN_NOTE")
        })
    }

    @Test func literalLegacyReviewRecoveryTextRetainsJSONPunctuation() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "replica.store")
        let replica = try AnchorHostedReplicaApplier(replicaURL: url)
        let store = DayLedgerStore(storeURL: url, container: replica.container)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let notes = [#"{"notes":""}"#, #""literal quotation""#]
        for note in notes {
            let entry = DayLedgerEntry(title: "Synthetic actual", start: date, end: date.addingTimeInterval(60), notes: note)
            try store.save(entry, replacing: nil)
            try replica.apply([.init(kind: "actualEntry", id: entry.id.uuidString.lowercased(), payload: nil,
                version: UUID().uuidString.lowercased(), modifiedAt: 1)])
        }
        let recovery = try AnchorPrivateAnnotations(container: replica.container).recoveryItems()
        for note in notes {
            #expect(recovery.contains { $0.title == "Recovered review note" && $0.text == note })
        }
    }

    @Test func completedUnlinkedBlockRetainsRecordedIntervalAndOmitsOptionalSessionID() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "source.store")
        let source = try AnchorStore.makeContainer(kind: .localOnly, url: url)
        let context = source.mainContext
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let block = PlanBlock(title: "Recorded activity", plannedStart: date, plannedSeconds: 900)
        block.recordManualTime(start: date, end: date.addingTimeInterval(600), updatedAt: date)
        let id = block.id
        context.insert(block)
        try context.save()
        try DayPlanService(context: context).deleteScheduledEntry(block.snapshot())
        let actual = try #require(DayLedgerStore(storeURL: url, container: source).load().entries.first)
        #expect(actual.sourcePlanID == id)
        #expect(actual.sourceSessionID == nil)
        #expect(actual.end.timeIntervalSince(actual.start) == 600)
        let safe = try AnchorHostedProjection(container: source, storeURL: url).snapshot()
        let row = try #require(safe.first { $0.kind == "actualEntry" })
        #expect(row.payload?.contains("sourceSessionID") == false)
        #expect(safe.contains { $0.kind == "planRemoval" && $0.id == id.uuidString.lowercased() })
    }
}
#endif
