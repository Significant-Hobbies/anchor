#if os(macOS) || os(iOS)
import AnchorCore
import EventKit
import Foundation
import SwiftData

@MainActor
public final class RemindersSyncCoordinator: ObservableObject {
    public static let enabledKey = "anchor.reminders.enabled"
    public static let listIDKey = "anchor.reminders.list-id"

    @Published public private(set) var status: String?
    @Published public private(set) var availableLists: [ReminderListInfo] = []
    @Published public private(set) var openItems: [SyncedReminder] = []

    private let service: RemindersSyncService
    private var request = UUID()
    private var loadedSelection: String?
    private let defaults: UserDefaults
    public var isEnabled: Bool { defaults.bool(forKey: Self.enabledKey) }
    public var selectedListID: String { defaults.string(forKey: Self.listIDKey) ?? "" }

    public init(store: any RemindersStoreProtocol = EventKitRemindersStore(), defaults: UserDefaults = .standard) {
        self.defaults = defaults
        service = RemindersSyncService(store: store)
    }

    func clearStatus() {
        request = UUID()
        openItems = []
        availableLists = []
        loadedSelection = nil
        status = nil
    }

    @discardableResult
    public func enable() async -> Bool {
        do {
            guard try await service.store.requestAccess() else {
                status = "Allow Reminders access in Settings."
                return false
            }
            availableLists = try await service.store.reminderLists()
            status = nil
            return true
        } catch {
            status = "Reminders could not be reached."
            return false
        }
    }

    public func sync(context: ModelContext) async {
        guard isEnabled else { clearStatus(); return }
        let token = UUID()
        request = token
        let selection = selectedListID
        if selection != loadedSelection { openItems = [] }
        func current() -> Bool {
            request == token && isEnabled && selectedListID == selection && !Task.isCancelled
        }
        func authorized() -> Bool {
            !(service.store is EventKitRemindersStore) || EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
        }
        do {
            guard authorized() else { throw RemindersSyncError.unavailable }
            let lists = try await service.store.reminderLists()
            guard current() else { return }
            availableLists = lists
            let report = try await service.sync(listID: selection)
            guard current() else { return }
            guard authorized() else { throw RemindersSyncError.unavailable }
            loadedSelection = selection
            openItems = report.open
            status = "Read only · Updated \(report.syncedAt.formatted(date: .omitted, time: .shortened))"
            // Isolate legacy completions from unsaved edits and failed saves in the main context.
            let local = ModelContext(context.container)
            local.autosaveEnabled = false
            let linked = FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.reminderExternalIdentifier != nil })
            for block in try local.fetch(linked) where report.shouldComplete(block.snapshot()) {
                block.complete(at: report.syncedAt)
            }
            if local.hasChanges { try local.save() }
        } catch {
            guard current() else { return }
            openItems = []
            if !authorized() { availableLists = [] }
            status = authorized() ? "Couldn’t refresh reminders. Check your list." : "Allow Reminders access in Settings."
        }
    }
}
#endif
