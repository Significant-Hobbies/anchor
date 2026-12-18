import Foundation
import Testing
@testable import AnchorCore

private struct ReadOnlyStore: RemindersStoreProtocol {
    let items: [SyncedReminder]
    func requestAccess() async throws -> Bool { true }
    func reminderLists() async throws -> [ReminderListInfo] { [.init(id: "work", title: "Work")] }
    func defaultListID() async throws -> String? { "work" }
    func reminders(in listID: String) async throws -> [SyncedReminder] {
        guard listID == "work" else { throw RemindersSyncError.noList }
        return items
    }
}

struct RemindersSyncTests {
    let now = Date(timeIntervalSince1970: 1_757_836_800)

    @Test func pullsOpenItemsOnceInDueOrder() async throws {
        let window = RemindersSyncPolicy.syncWindow(now: now)
        #expect(Calendar.current.dateComponents([.day], from: window.start, to: window.end).day == 8)
        let undated = SyncedReminder(id: "1", title: "Undated", dueDate: nil)
        let overdue = SyncedReminder(id: "2", title: "Late", dueDate: window.start.addingTimeInterval(-1))
        let upcoming = SyncedReminder(id: "3", title: "Next", dueDate: window.end.addingTimeInterval(-1))
        let store = ReadOnlyStore(items: [
            undated, upcoming, overdue, overdue,
            .init(id: "4", title: "Later", dueDate: window.end),
            .init(id: "5", title: "Done", dueDate: now, isCompleted: true)
        ])
        let service = RemindersSyncService(store: store)
        for selection in [nil, "", "work"] {
            let result = try await service.sync(listID: selection, now: now)
            #expect(result.open == [overdue, upcoming, undated])
        }
    }

    @Test func missingListNeverFallsBack() async {
        await #expect(throws: RemindersSyncError.noList) {
            try await RemindersSyncService(store: ReadOnlyStore(items: [])).sync(listID: "removed")
        }
    }

    @Test func onlyMatchingActiveLinksReceiveCompletions() async throws {
        let store = ReadOnlyStore(items: [
            .init(id: "local", externalID: "server", title: "", dueDate: now, isCompleted: true),
            .init(id: "open", title: "Open", dueDate: now)
        ])
        let report = try await RemindersSyncService(store: store).sync(listID: nil, now: now)
        func matches(_ id: String?, _ state: PlanBlockState = .planned, start: Date? = nil) -> Bool {
            report.shouldComplete(PlanBlockRecord(id: UUID(), title: "Private", plannedStart: start ?? now,
                                                  plannedSeconds: 600, state: state, reminderExternalIdentifier: id))
        }
        #expect(matches("local"))
        #expect(matches("server", .inProgress))
        #expect(!matches(nil))
        #expect(!matches("missing"))
        #expect(!matches("open"))
        #expect(!matches("server", .completed))
        #expect(!matches("server", .skipped))
        #expect(!matches("server", .moved))
        #expect(!matches("server", start: report.window.end))
    }
}
