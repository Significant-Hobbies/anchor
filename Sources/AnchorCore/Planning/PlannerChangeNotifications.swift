import Foundation

/// Local commits made by a native command must refresh the same screens as a
/// direct UI edit, even before CloudKit sends a remote-store notification.
public extension Notification.Name {
    static let dailyChecklistChanged = Self("anchor.dailyChecklist.changed")
    static let actualEntriesChanged = Self("anchor.actual-entries.changed")
    static let plannerCheckInsChanged = Self("anchor.planner.check-ins.changed")
    static let threeThingsChanged = Self("anchor.threeThings.changed")
}
