import Foundation
import SwiftData
import Testing
@testable import AnchorCore
@testable import AnchorUI

private struct ReminderSource: RemindersStoreProtocol {
    func requestAccess() async throws -> Bool { true }
    func reminderLists() async throws -> [ReminderListInfo] { [.init(id: "work", title: "Work")] }
    func defaultListID() async throws -> String? { "work" }
    func reminders(in listID: String) async throws -> [SyncedReminder] {
        guard listID == "work" else { throw RemindersSyncError.noList }
        return [
            .init(id: "new", title: "From Apple", dueDate: nil),
            .init(id: "old", title: "", dueDate: nil, isCompleted: true)
        ]
    }
}

@MainActor
struct RemindersCoordinatorTests {
    @Test func refreshOnlyCompletesExistingLinks() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let coordinator = RemindersSyncCoordinator(store: ReminderSource(), defaults: defaults)
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let block = PlanBlock(title: "Original", plannedStart: Date(), plannedSeconds: 600)
        block.reminderExternalIdentifier = "old"
        context.insert(block)
        try context.save()
        await coordinator.sync(context: context)
        #expect(coordinator.openItems.isEmpty)
        #expect(block.state == .planned)
        defaults.set(true, forKey: RemindersSyncCoordinator.enabledKey)
        for _ in 0..<2 { await coordinator.sync(context: context) }
        #expect(coordinator.openItems.map(\.id) == ["new"])
        let saved = try ModelContext(container).fetch(FetchDescriptor<PlanBlock>())
        #expect(saved.count == 1)
        #expect(saved.first?.title == "Original")
        #expect(saved.first?.state == .completed)
        defaults.set("missing", forKey: RemindersSyncCoordinator.listIDKey)
        await coordinator.sync(context: context)
        #expect(coordinator.openItems.isEmpty)
    }
}
