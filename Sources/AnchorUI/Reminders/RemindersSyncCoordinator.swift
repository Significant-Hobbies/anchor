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

    static func hostedOverlay() -> RemindersSyncCoordinator {
        #if DEBUG
        if ProcessInfo.processInfo.environment["ANCHOR_HOSTED_FIXTURE"] == "1" {
            return .init(store: HostedRemindersFixtureStore(
                showsSamples: ProcessInfo.processInfo.environment["ANCHOR_HOSTED_REMINDERS_FIXTURE"] == "1"))
        }
        #endif
        return .init()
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
        let token = UUID()
        request = token
        do {
            let granted = try await service.store.requestAccess()
            guard request == token, !Task.isCancelled else { return false }
            guard granted else {
                openItems = []
                availableLists = []
                status = "Allow Reminders access in Settings."
                return false
            }
            let lists = try await service.store.reminderLists()
            guard request == token, !Task.isCancelled else { return false }
            availableLists = lists
            status = nil
            return true
        } catch {
            guard request == token, !Task.isCancelled else { return false }
            openItems = []
            availableLists = []
            status = "Reminders could not be reached."
            return false
        }
    }

    /// A hosted replica displays the transient Apple Reminders result and
    /// never translates completed reminders into journal mutations.
    public func refreshOpenItems() async {
        await refresh(legacyContext: nil)
    }

    public func sync(context: ModelContext) async {
        await refresh(legacyContext: context)
    }

    private func refresh(legacyContext: ModelContext?) async {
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
            if let legacyContext {
                // Isolate legacy completions from unsaved edits and failed saves in the main context.
                let local = ModelContext(legacyContext.container)
                local.autosaveEnabled = false
                let linked = FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.reminderExternalIdentifier != nil })
                for block in try local.fetch(linked) where report.shouldComplete(block.snapshot()) {
                    block.complete(at: report.syncedAt)
                }
                if local.hasChanges { try local.save() }
            }
        } catch {
            guard current() else { return }
            openItems = []
            let denied = !authorized() || (error as? RemindersSyncError) == .accessDenied
            if denied { availableLists = []; loadedSelection = nil }
            status = denied ? "Allow Reminders access in Settings." : "Couldn’t refresh reminders. Check your list."
        }
    }
}

#if DEBUG
private struct HostedRemindersFixtureStore: RemindersStoreProtocol {
    let showsSamples: Bool
    func requestAccess() async throws -> Bool { true }
    func reminderLists() async throws -> [ReminderListInfo] {
        [.init(id: "synthetic", title: "Synthetic reminders")]
    }
    func defaultListID() async throws -> String? { "synthetic" }
    func reminders(in listID: String) async throws -> [SyncedReminder] {
        guard listID == "synthetic" else { throw RemindersSyncError.noList }
        return showsSamples ? [
            .init(id: "sample-1", title: "Synthetic reminder", dueDate: Date.now),
            .init(id: "sample-2", title: "Synthetic undated reminder", dueDate: nil),
            .init(id: "sample-completed", title: "", dueDate: nil, isCompleted: true)
        ] : []
    }
}
#endif
#endif
