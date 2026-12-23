import Foundation

public struct RemindersSyncReport: Sendable {
    public let open: [SyncedReminder]
    public let completedIDs: Set<String>
    public let window: DateInterval
    public let syncedAt: Date

    /// Only legacy links can affect the schedule. A missing reminder never deletes a block.
    public func shouldComplete(_ block: PlanBlockRecord) -> Bool {
        guard block.state == .planned || block.state == .inProgress,
              block.plannedStart >= window.start, block.plannedStart < window.end,
              let id = block.reminderExternalIdentifier, !id.isEmpty else { return false }
        return completedIDs.contains(id)
    }
}

public struct RemindersSyncService: Sendable {
    public let store: any RemindersStoreProtocol
    public let calendar: Calendar

    public init(store: any RemindersStoreProtocol, calendar: Calendar = .current) {
        self.store = store
        self.calendar = calendar
    }

    public func sync(listID: String?, now: Date = Date()) async throws -> RemindersSyncReport {
        let selected = if let listID, !listID.isEmpty { listID } else { try await store.defaultListID() }
        guard let selected, !selected.isEmpty else { throw RemindersSyncError.noList }
        let window = RemindersSyncPolicy.syncWindow(now: now, calendar: calendar)
        let items = try await store.reminders(in: selected)
        var completed = Set<String>()
        var seen = Set<String>()
        var open: [SyncedReminder] = []
        for item in items {
            if item.isCompleted {
                completed.insert(item.id)
                if let externalID = item.externalID { completed.insert(externalID) }
            } else if (item.dueDate ?? .distantPast) < window.end, seen.insert(item.id).inserted {
                open.append(item)
            }
        }
        open.sort {
            if $0.dueDate == $1.dueDate { return $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            return ($0.dueDate ?? .distantFuture) < ($1.dueDate ?? .distantFuture)
        }
        return RemindersSyncReport(open: open, completedIDs: completed, window: window, syncedAt: now)
    }
}
