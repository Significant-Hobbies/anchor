import CloudKit
import Foundation
import SwiftData
import Testing
@testable import AnchorCore

@MainActor
struct AnchorRecoveryCheckpointTests {
    @Test func preservesCommittedPlannerRecordsAndNotesAcrossStorePurge() throws {
        let store = try fixture()
        defer { try? FileManager.default.removeItem(at: store.deletingLastPathComponent()) }

        let container = try AnchorStore.makeContainer(kind: .localOnly, url: store)
        try AnchorRecoveryCheckpoint.bootstrap(storeURL: store)
        let checkpoint = try #require(AnchorRecoveryCheckpoint(container: container))
        defer { withExtendedLifetime(checkpoint) {} }

        let context = container.mainContext
        let start = Date()
        context.insert(PlanBlock(title: "Offline planning", plannedStart: start, plannedSeconds: 900))
        try context.save()

        // The checklist writes from a separate SwiftData context.
        let checklist = DailyChecklistStore(storeURL: store, container: container)
        let item = try #require(try checklist.add("Read").items.first)
        let date = DailyChecklist.dateKey(for: start)
        _ = try checklist.setNote("Private note written offline", itemID: item.id, on: date, now: { start })

        NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        let candidate = try #require(AnchorRecoveryCheckpoint.availableCopies(for: store)
            .first { $0.beforeAccountChange }).url
        for plan in try context.fetch(FetchDescriptor<PlanBlock>()) { context.delete(plan) }
        try context.save()
        _ = try checklist.setNote(nil, itemID: item.id, on: date, now: { start })
        NotificationCenter.default.post(name: .CKAccountChanged, object: nil)

        let recovery = try AnchorRecoveryCheckpoint.openCopy(at: candidate)
        let recovered = try recovery.mainContext.fetch(FetchDescriptor<PlanBlock>())
        #expect(recovered.map(\.title) == ["Offline planning"])
        #expect(recovery.configurations.first?.allowsSave == false)
        #expect(recovery.configurations.first?.cloudKitContainerIdentifier == nil)
        let restoredPlanner = DailyChecklistStore(storeURL: candidate, container: recovery)
        #expect(try restoredPlanner.load().note(on: date, for: item) == "Private note written offline")
        #expect(try context.fetch(FetchDescriptor<PlanBlock>()).isEmpty)
        #expect(try checklist.load().note(on: date, for: item) == nil)
    }

    @Test func reopeningCapturesWritesMadeBeforeTheSaveObserverWasAttached() throws {
        let store = try fixture()
        defer { try? FileManager.default.removeItem(at: store.deletingLastPathComponent()) }
        let container = try AnchorStore.makeContainer(kind: .localOnly, url: store)
        let context = container.mainContext
        try AnchorRecoveryCheckpoint.bootstrap(storeURL: store)

        context.insert(Goal(title: "Saved before the app closed"))
        try context.save()
        try AnchorRecoveryCheckpoint.bootstrap(storeURL: store)

        let latest = try #require(AnchorRecoveryCheckpoint.availableCopies(for: store).first).url
        let recovery = try AnchorRecoveryCheckpoint.openCopy(at: latest)
        #expect(try recovery.mainContext.fetch(FetchDescriptor<Goal>()).map(\.title) == ["Saved before the app closed"])
    }

    @Test func failedCopyLeavesTheLastGoodCheckpointAvailable() throws {
        let store = try fixture()
        defer { try? FileManager.default.removeItem(at: store.deletingLastPathComponent()) }

        do {
            let container = try AnchorStore.makeContainer(kind: .localOnly, url: store)
            let context = container.mainContext
            context.insert(Goal(title: "Committed before interruption"))
            try context.save()
            try AnchorRecoveryCheckpoint.bootstrap(storeURL: store)
        }
        let movedStore = store.deletingLastPathComponent().appending(path: "Offline.store")
        try FileManager.default.moveItem(at: store, to: movedStore)
        #expect(throws: CocoaError.self) { try AnchorRecoveryCheckpoint.capture(storeURL: store) }

        let copy = try #require(AnchorRecoveryCheckpoint.availableCopies(for: store).first).url
        let recovery = try AnchorRecoveryCheckpoint.openCopy(at: copy)
        #expect(try recovery.mainContext.fetch(FetchDescriptor<Goal>()).map(\.title) == ["Committed before interruption"])
    }

    private func fixture() throws -> URL {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: "anchor-recovery-" + UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder.appending(path: "anchor.store")
    }
}
