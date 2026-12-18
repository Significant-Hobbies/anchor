#if os(macOS) || os(iOS)
import EventKit
import Foundation

public final class EventKitRemindersStore: RemindersStoreProtocol, @unchecked Sendable {
    private let eventStore = EKEventStore()

    public init() {}

    public func requestAccess() async throws -> Bool {
        try await eventStore.requestFullAccessToReminders()
    }

    public func reminderLists() async throws -> [ReminderListInfo] {
        eventStore.calendars(for: .reminder)
            .map { ReminderListInfo(id: $0.calendarIdentifier, title: $0.title) }
            .sorted { $0.title < $1.title }
    }

    public func defaultListID() async throws -> String? {
        eventStore.defaultCalendarForNewReminders()?.calendarIdentifier
    }

    public func reminders(in listID: String) async throws -> [SyncedReminder] {
        guard let list = eventStore.calendars(for: .reminder).first(where: { $0.calendarIdentifier == listID })
        else { throw RemindersSyncError.noList }
        let predicate = eventStore.predicateForReminders(in: [list])
        return try await withCheckedThrowingContinuation { continuation in
            eventStore.fetchReminders(matching: predicate) { items in
                guard let items else {
                    continuation.resume(throwing: RemindersSyncError.unavailable)
                    return
                }
                continuation.resume(returning: items.map { item in
                    let components = item.dueDateComponents
                    return SyncedReminder(
                        id: item.calendarItemIdentifier, externalID: item.calendarItemExternalIdentifier,
                        title: item.isCompleted ? "" : (item.title ?? ""),
                        dueDate: components.flatMap { ($0.calendar ?? Calendar.current).date(from: $0) },
                        hasTime: components?.hour != nil, isCompleted: item.isCompleted
                    )
                })
            }
        }
    }
}
#endif
