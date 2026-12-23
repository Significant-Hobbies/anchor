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

private actor DeferredReminderSource: RemindersStoreProtocol {
    private var workRequest: CheckedContinuation<[SyncedReminder], Error>?
    private var started: CheckedContinuation<Void, Never>?
    private var permitted = true
    private let blocksPermission: Bool
    private var permissionRequest: CheckedContinuation<Bool, Never>?
    private var permissionStarted: CheckedContinuation<Void, Never>?

    init(blocksPermission: Bool = false) { self.blocksPermission = blocksPermission }
    func requestAccess() async throws -> Bool {
        guard blocksPermission else { return permitted }
        return await withCheckedContinuation { continuation in
            permissionRequest = continuation
            permissionStarted?.resume()
            permissionStarted = nil
        }
    }
    func waitForPermissionRequest() async {
        if permissionRequest != nil { return }
        await withCheckedContinuation { permissionStarted = $0 }
    }
    func finishPermission() {
        permissionRequest?.resume(returning: permitted)
        permissionRequest = nil
    }
    func reminderLists() async throws -> [ReminderListInfo] {
        guard permitted else { throw RemindersSyncError.accessDenied }
        return [.init(id: "work", title: "Work"), .init(id: "personal", title: "Personal")]
    }
    func defaultListID() async throws -> String? { "work" }
    func reminders(in listID: String) async throws -> [SyncedReminder] {
        guard permitted else { throw RemindersSyncError.accessDenied }
        if listID == "work" {
            return try await withCheckedThrowingContinuation { continuation in
                workRequest = continuation
                started?.resume()
                started = nil
            }
        }
        return [.init(id: "personal-new", title: "Personal fixture", dueDate: nil)]
    }
    func waitForWorkRequest() async {
        if workRequest != nil { return }
        await withCheckedContinuation { started = $0 }
    }
    func finishWork() {
        workRequest?.resume(returning: [.init(id: "work-stale", title: "Stale work fixture", dueDate: nil)])
        workRequest = nil
    }
    func denyAccess() { permitted = false }
}

@MainActor
struct RemindersCoordinatorTests {
    @Test func hostedOverlayDoesNotCompleteLegacyLinksOrWriteJournalRows() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let coordinator = RemindersSyncCoordinator(store: ReminderSource(), defaults: defaults)
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let block = PlanBlock(title: "Legacy linked fixture", plannedStart: Date(), plannedSeconds: 600)
        block.reminderExternalIdentifier = "old"
        context.insert(block)
        try context.save()
        defaults.set(true, forKey: RemindersSyncCoordinator.enabledKey)
        await coordinator.refreshOpenItems()
        #expect(coordinator.openItems.map(\.id) == ["new"])
        #expect(coordinator.status?.hasPrefix("Read only") == true)
        let saved = try ModelContext(container).fetch(FetchDescriptor<PlanBlock>())
        #expect(saved.count == 1)
        #expect(saved.first?.state == .planned)
        #expect(saved.first?.reminderExternalIdentifier == "old")
        defaults.set(false, forKey: RemindersSyncCoordinator.enabledKey)
        await coordinator.refreshOpenItems()
        #expect(coordinator.openItems.isEmpty)
        #expect(coordinator.availableLists.isEmpty)
        #expect(coordinator.status == nil)
    }

    @Test func disabledSceneRefreshDoesNotCancelExplicitPermissionButAccountClearDoes() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let source = DeferredReminderSource(blocksPermission: true)
        let coordinator = RemindersSyncCoordinator(store: source, defaults: defaults)
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let enable = Task { await coordinator.enable() }
        await source.waitForPermissionRequest()
        await coordinator.sync(context: container.mainContext)
        await coordinator.refreshOpenItems()
        await source.finishPermission()
        #expect(await enable.value)
        #expect(coordinator.availableLists.count == 2)

        let oldOwner = Task { await coordinator.enable() }
        await source.waitForPermissionRequest()
        coordinator.clearStatus()
        await source.finishPermission()
        #expect(await !oldOwner.value)
        #expect(coordinator.availableLists.isEmpty)
        #expect(coordinator.openItems.isEmpty)
    }

    @Test func overlayDropsLateResultsWhenSelectionChangesOrAccountClears() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let source = DeferredReminderSource()
        let coordinator = RemindersSyncCoordinator(store: source, defaults: defaults)
        defaults.set(true, forKey: RemindersSyncCoordinator.enabledKey)
        defaults.set("work", forKey: RemindersSyncCoordinator.listIDKey)
        let stale = Task { await coordinator.refreshOpenItems() }
        await source.waitForWorkRequest()
        defaults.set("personal", forKey: RemindersSyncCoordinator.listIDKey)
        await coordinator.refreshOpenItems()
        #expect(coordinator.openItems.map(\.id) == ["personal-new"])
        await source.finishWork()
        await stale.value
        #expect(coordinator.openItems.map(\.id) == ["personal-new"])

        defaults.set("work", forKey: RemindersSyncCoordinator.listIDKey)
        let oldOwner = Task { await coordinator.refreshOpenItems() }
        await source.waitForWorkRequest()
        coordinator.clearStatus()
        await source.finishWork()
        await oldOwner.value
        #expect(coordinator.openItems.isEmpty)
        #expect(coordinator.availableLists.isEmpty)
        #expect(coordinator.status == nil)

        defaults.set("personal", forKey: RemindersSyncCoordinator.listIDKey)
        await coordinator.refreshOpenItems()
        #expect(coordinator.openItems.count == 1)
        await source.denyAccess()
        await coordinator.refreshOpenItems()
        #expect(coordinator.openItems.isEmpty)
        #expect(coordinator.availableLists.isEmpty)
        #expect(coordinator.status == "Allow Reminders access in Settings.")
    }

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
