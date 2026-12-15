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
}
#endif
