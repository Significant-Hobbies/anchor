#if os(macOS) || os(iOS)
import EventKit
import Foundation

/// The real EventKit adapter. Used on Mac and iPhone; the watch has no
/// Reminders editing surface so it never constructs this.
public final class EventKitRemindersStore: RemindersStoreProtocol, @unchecked Sendable {
    private let eventStore = EKEventStore()

    public init() {}

    public func requestAccess() async throws -> Bool {
        try await eventStore.requestFullAccessToReminders()
    }

    public func reminderLists() async throws -> [ReminderListInfo] {
        eventStore.calendars(for: .reminder)
            .filter(\.allowsContentModifications)
            .map { ReminderListInfo(id: $0.calendarIdentifier, title: $0.title) }
            .sorted { $0.title < $1.title }
    }

    public func defaultListID() async throws -> String? {
        eventStore.defaultCalendarForNewReminders()?.calendarIdentifier
    }

    // Link by the server identifier across devices. Older local links can
    // still be resolved by their EventKit identifier.
    private func linkedReminder(_ id: String) -> EKReminder? {
        if let local = eventStore.calendarItem(withIdentifier: id) as? EKReminder { return local }
        return eventStore.calendarItems(withExternalIdentifier: id).compactMap { $0 as? EKReminder }.first
    }

    public func fetchLinkedReminders(links: [UUID: String]) async throws -> [SyncedReminder] {
        var found: [SyncedReminder] = []
        for (blockID, externalID) in links {
            guard let reminder = linkedReminder(externalID) else {
                continue
            }
            found.append(
                SyncedReminder(
                    externalID: reminder.calendarItemExternalIdentifier ?? externalID,
                    blockID: blockID,
                    title: reminder.title ?? "",
                    dueDate: reminder.dueDateComponents?.date,
                    isCompleted: reminder.isCompleted,
                    listID: reminder.calendar.calendarIdentifier,
                    notes: reminder.notes
                )
            )
        }
        return found
    }

    public func upsert(_ reminder: SyncedReminder, blockID: UUID, listID: String) async throws -> String {
        let ekReminder = reminder.externalID.isEmpty
            ? nil
            : linkedReminder(reminder.externalID)
        let target = ekReminder ?? EKReminder(eventStore: eventStore)
        if ekReminder == nil { target.url = ReminderExportOwnership.marker(for: blockID) }
        target.title = reminder.title
        target.isCompleted = reminder.isCompleted
        target.notes = reminder.notes
        target.dueDateComponents = reminder.dueDate.map {
            Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: $0)
        }
        if ekReminder == nil || target.calendar.calendarIdentifier != listID {
            guard let list = eventStore.calendar(withIdentifier: listID) else { throw RemindersSyncError.noList }
            target.calendar = list
        }
        try eventStore.save(target, commit: true)
        return target.calendarItemExternalIdentifier ?? target.calendarItemIdentifier
    }

    public func delete(externalID: String) async throws {
        guard let reminder = linkedReminder(externalID) else {
            return
        }
        try eventStore.remove(reminder, commit: true)
    }

    /// Resolve a persisted export link exactly, checking list and ownership
    /// before an assistant can edit or remove the associated native block.
    /// This stays synchronous so the caller's authorization, SwiftData version
    /// check, and local commit cannot interleave with another local sync pass.
    @MainActor public func mutateLinkedReminder(
        block: PlanBlockRecord, mutation: LinkedReminderMutation, exportListID: String?,
        wasDeletionConfirmed: (String) -> Bool, reserveDeletion: (String) throws -> Void,
        confirmDeletion: (String) throws -> Void
    ) throws {
        let exportList = try writableExportList(exportListID)
        guard let externalID = block.reminderExternalIdentifier, !externalID.isEmpty else {
            throw RemindersSyncError.unsafeLink
        }
        var candidates = eventStore.calendarItems(withExternalIdentifier: externalID)
        if let local = eventStore.calendarItem(withIdentifier: externalID) { candidates.append(local) }
        let unique = Dictionary(candidates.map { ($0.calendarItemIdentifier, $0) },
                                uniquingKeysWith: { first, _ in first })
        if unique.isEmpty, case .delete = mutation, wasDeletionConfirmed(exportList.calendarIdentifier) {
            // A previous precise deletion may have succeeded before the
            // native store commit failed. Retry without targeting another item.
            return
        }
        guard unique.count == 1, let reminder = unique.values.first as? EKReminder,
              ReminderExportOwnership.validates(block: block, url: reminder.url, title: reminder.title,
                  due: reminder.dueDateComponents, completed: reminder.isCompleted,
                  listID: reminder.calendar.calendarIdentifier, exportListID: exportList.calendarIdentifier) else {
            throw RemindersSyncError.unsafeLink
        }
        if reminder.url == nil {
            // Legacy links predate the marker. Adoption is allowed only by
            // the exact persisted identifier, list, title, due and completion.
            reminder.url = ReminderExportOwnership.marker(for: block.id)
            try eventStore.save(reminder, commit: true)
        }
        if case .delete = mutation {
            try reserveDeletion(exportList.calendarIdentifier)
            try eventStore.remove(reminder, commit: true)
            try confirmDeletion(exportList.calendarIdentifier)
        }
    }

    /// Recover only precise, previously authorized deleted block markers in
    /// the same writable export list. Never infer deletion from unrelated or
    /// not-yet-imported planner records.
    @MainActor public func removeOwnedOrphans(blockIDs: Set<UUID>, exportListID: String,
                                              mayRemove: (UUID) throws -> Bool) async throws -> (clean: Bool, retryBlockIDs: Set<UUID>) {
        guard !blockIDs.isEmpty else { return (true, []) }
        let list = try writableExportList(exportListID)
        let predicate = eventStore.predicateForReminders(in: [list])
        let scan = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<([(UUID, String)], Bool), any Error>) in
            // EventKit calls this completion off the main actor. Explicit
            // Sendable isolation prevents Swift 6's dynamic actor check from
            // trapping; only UUIDs, identifiers and a Boolean cross actors.
            eventStore.fetchReminders(matching: predicate) { @Sendable reminders in
                do {
                    guard let reminders else { throw RemindersSyncError.accessDenied }
                    let owned = reminders.compactMap { reminder -> ReminderExportOwnership.RecoveryCandidate? in
                        guard let id = ReminderExportOwnership.blockID(from: reminder.url) else { return nil }
                        return .init(blockID: id, localID: reminder.calendarItemIdentifier,
                                     listID: reminder.calendar.calendarIdentifier, completed: reminder.isCompleted)
                    }
                    let selected = ReminderExportOwnership.recoveryCandidates(owned, blockIDs: blockIDs, exportListID: exportListID)
                    continuation.resume(returning: (selected.matches.map { ($0.blockID, $0.localID) }, selected.hadIssue))
                } catch { continuation.resume(throwing: error) }
            }
        }
        // Recheck the current native authorization and exact local block
        // absence after the asynchronous list read, then resolve the precise
        // item again before removing it. No stale snapshot can delete an item.
        var hadIssue = scan.1
        var retryBlockIDs = Set<UUID>()
        for (blockID, localID) in scan.0 {
            do {
                guard try mayRemove(blockID) else { continue }
                guard let item = eventStore.calendarItem(withIdentifier: localID) else { continue }
                guard let reminder = item as? EKReminder,
                      ReminderExportOwnership.blockID(from: reminder.url) == blockID,
                      !reminder.isCompleted, reminder.calendar.calendarIdentifier == exportListID else {
                    hadIssue = true
                    continue
                }
                try eventStore.remove(reminder, commit: true)
            } catch {
                hadIssue = true
                // A failed native read or external commit is retryable even
                // after the export horizon, unlike a protected conflict.
                retryBlockIDs.insert(blockID)
            }
        }
        return (!hadIssue, retryBlockIDs)
    }

    @MainActor public func currentExportListID(_ configuredID: String?) throws -> String {
        try writableExportList(configuredID).calendarIdentifier
    }

    private func writableExportList(_ configuredID: String?) throws -> EKCalendar {
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else {
            throw RemindersSyncError.accessDenied
        }
        let resolvedID = configuredID.flatMap { $0.isEmpty ? nil : $0 }
            ?? eventStore.defaultCalendarForNewReminders()?.calendarIdentifier
        guard let resolvedID, let list = eventStore.calendars(for: .reminder).first(where: {
            $0.calendarIdentifier == resolvedID && $0.allowsContentModifications
        }) else { throw RemindersSyncError.noList }
        return list
    }
}
#endif
