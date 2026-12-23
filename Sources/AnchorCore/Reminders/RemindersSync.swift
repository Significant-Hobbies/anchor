import Foundation

/// A transient read from Apple. No notes, Anchor content or editable EventKit objects.
public struct SyncedReminder: Sendable, Equatable, Identifiable {
    public let id: String
    public let externalID: String?
    public let title: String
    public let dueDate: Date?
    public let hasTime: Bool
    public let isCompleted: Bool

    public init(id: String, externalID: String? = nil, title: String, dueDate: Date?,
                hasTime: Bool = false, isCompleted: Bool = false) {
        self.id = id
        self.externalID = externalID
        self.title = title
        self.dueDate = dueDate
        self.hasTime = hasTime
        self.isCompleted = isCompleted
    }
}

public struct ReminderListInfo: Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

public protocol RemindersStoreProtocol: Sendable {
    func requestAccess() async throws -> Bool
    func reminderLists() async throws -> [ReminderListInfo]
    func defaultListID() async throws -> String?
    func reminders(in listID: String) async throws -> [SyncedReminder]
}

public enum RemindersSyncError: Error, Equatable {
    case unavailable
    case noList
    case accessDenied
    case unsafeLink
    case busy
}

public enum LinkedReminderMutation: Equatable, Sendable {
    case update
    case delete
}

public typealias LinkedReminderMutationHandler = @MainActor (PlanBlockRecord, LinkedReminderMutation) throws -> Void

public enum RemindersSyncPolicy {
    /// Legacy links still import completions. Planner edits and deletions stay in Anchor.
    @MainActor public static func keepChangesLocal(_ block: PlanBlockRecord, _ mutation: LinkedReminderMutation) {}

    /// Today plus the next seven days.
    public static func syncWindow(now: Date, calendar: Calendar = .current) -> DateInterval {
        let start = calendar.startOfDay(for: now)
        let end = calendar.date(byAdding: .day, value: 8, to: start) ?? start.addingTimeInterval(8 * 86_400)
        return DateInterval(start: start, end: end)
    }
}
