import Foundation
import UserNotifications

public struct PlannerStartReminder: Equatable, Sendable {
    public static let leadKey = "anchor.planner.start-reminder.lead-minutes"
    public static let defaultLead = 1
    static let prefix = "anchor.planner.start."

    /// Demo and isolated test stores cannot schedule real device notifications.
    public static func allowsSystemScheduling(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment["ANCHOR_DEMO_DATA"] != "1"
            && environment["ANCHOR_ONBOARDING_DEMO"] != "1"
            && environment["ANCHOR_STORE_PATH"]?.isEmpty != false
    }

    let key: String
    let title: String
    let start: Date

    public init(id: UUID, title: String, start: Date) {
        self.key = id.uuidString
        self.title = title
        self.start = start
    }
    private init(key: String, title: String, start: Date) {
        self.key = key
        self.title = title
        self.start = start
    }

    /// An unopened day can contain a usual-week entry even before Today materializes
    /// its SwiftData block. Both representations share one notification identifier.
    @MainActor
    public static func upcoming(blocks: [PlanBlock], templates: [ScheduleTemplate],
                                removed: Set<String> = [], now: Date = .now, calendar: Calendar = .current) -> [Self] {
        func occurrence(_ template: UUID, on day: Date) -> String {
            let midnight = calendar.startOfDay(for: day)
            return "\(template.uuidString).\(Int(midnight.timeIntervalSince1970))"
        }

        var represented = Set<String>()
        var result: [Self] = []
        for block in blocks {
            let key: String
            if let template = block.templateID {
                key = occurrence(template, on: block.templateOccurrenceDay ?? block.plannedStart)
                represented.insert(key)
            } else {
                key = block.id.uuidString
            }
            if block.state == .planned, block.plannedStart > now {
                result.append(Self(key: key, title: block.title, start: block.plannedStart))
            }
        }
        let routines = templates.filter { !$0.isArchived && !$0.isBehaviorHabit }
        guard !routines.isEmpty else { return result }
        var generated = 0
        var day = calendar.startOfDay(for: now)
        // A weekly routine may only occur once a week. Stop once we have enough
        // projected occurrences to fill the OS queue, plus the final day's ties.
        for _ in 0..<427 {
            for routine in routines where routine.applies(to: day, calendar: calendar) {
                let key = occurrence(routine.id, on: day)
                guard !represented.contains(key),
                      !removed.contains(DayPlanService.occurrenceKey(routine.id, day: day, calendar: calendar)),
                      let start = calendar.date(byAdding: .minute, value: routine.startMinutesFromMidnight, to: day),
                      start > now else { continue }
                result.append(Self(key: key, title: routine.title, start: start))
                generated += 1
            }
            guard generated < 60, let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return result
    }

}

struct ScheduledPlannerReminder: Codable, Equatable {
    let start: Date
    let fire: Date
}

public struct PlannerReminderUpdate: Equatable, Sendable {
    let entries: [PlannerStartReminder]
    let leadMinutes: Int

    public init(entries: [PlannerStartReminder], leadMinutes: Int) {
        self.entries = entries
        self.leadMinutes = leadMinutes
    }

    func requests(now: Date, otherPending: Int, scheduled: [String: ScheduledPlannerReminder] = [:]) -> [UNNotificationRequest] {
        guard leadMinutes >= 0 else { return [] }
        let lead = Double(leadMinutes) * 60
        let upcoming = entries.compactMap { entry -> (PlannerStartReminder, Date)? in
            guard entry.start > now else { return nil }
            let fire = entry.start.addingTimeInterval(-lead)
            if fire > now { return (entry, fire) }
            let previous = scheduled[PlannerStartReminder.prefix + entry.key]
            // A newly added entry can already be inside its lead window. Alert at
            // its start, unless an alert for this same occurrence already came due.
            if let previous, previous.start == entry.start, previous.fire <= now { return nil }
            return (entry, entry.start)
        }
        // Leave room for the focus timer and other local alerts.
        let capacity = max(0, 60 - otherPending)
        return upcoming.sorted {
            ($0.1, $0.0.key) < ($1.1, $1.0.key)
        }.prefix(capacity).map { entry, fire in
            let content = UNMutableNotificationContent()
            content.title = entry.title
            content.body = fire == entry.start ? "Starts now" : "Starts in \(leadMinutes) min"
            content.userInfo = ["plannedStart": entry.start.timeIntervalSince1970]
            content.sound = .default
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            let date = calendar.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute, .second], from: fire)
            return UNNotificationRequest(identifier: PlannerStartReminder.prefix + entry.key, content: content,
                                         trigger: UNCalendarNotificationTrigger(dateMatching: date, repeats: false))
        }
    }
}

extension SystemSessionCompletionNotifier {
    /// Serialize system-center mutations. An edit that arrives while authorization or an
    /// add is in flight always gets the last reconciliation.
    public func reconcileStartReminders(_ update: PlannerReminderUpdate, canRequestPermission: Bool) {
        nextStartReminderUpdate = (update, canRequestPermission)
        guard startReminderTask == nil else { return }
        startReminderTask = Task {
            while let (update, mayPrompt) = nextStartReminderUpdate {
                nextStartReminderUpdate = nil
                await applyStartReminders(update, canRequestPermission: mayPrompt)
            }
            startReminderTask = nil
        }
    }

    private func applyStartReminders(_ update: PlannerReminderUpdate, canRequestPermission: Bool) async {
        let pending = await center.pendingNotificationRequests()
        let ours = pending.filter { $0.identifier.hasPrefix(PlannerStartReminder.prefix) }
        let ledgerKey = "anchor.planner.start-reminder.scheduled"
        let now = Date()
        let saved = UserDefaults.standard.data(forKey: ledgerKey)
        let previous = saved.flatMap { try? JSONDecoder().decode([String: ScheduledPlannerReminder].self, from: $0) } ?? [:]
        var scheduled = previous.filter { $0.value.start > now }
        defer {
            if scheduled != previous, let data = try? JSONEncoder().encode(scheduled) {
                UserDefaults.standard.set(data, forKey: ledgerKey)
            }
        }
        var desired = update.requests(now: now, otherPending: pending.count - ours.count, scheduled: scheduled)
        if !desired.isEmpty {
            var status = await center.notificationSettings().authorizationStatus
            if status == .notDetermined && canRequestPermission {
                _ = try? await center.requestAuthorization(options: [.alert, .sound])
                status = await center.notificationSettings().authorizationStatus
            }
            var allowed = status == .authorized || status == .provisional
            #if os(iOS)
            allowed = allowed || status == .ephemeral
            #endif
            // Authorization can stay open past the original lead time.
            desired = allowed ? update.requests(now: Date(), otherPending: pending.count - ours.count, scheduled: scheduled) : []
        }
        guard nextStartReminderUpdate == nil else { return }
        let ids = Set(desired.map(\.identifier))
        let stale = ours.map(\.identifier).filter { !ids.contains($0) }
        if !stale.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: stale)
            // A canceled alert never fired. Re-enabling this calendar or its reminders
            // inside the lead window must still allow the at-start fallback.
            for id in stale where scheduled[id].map({ $0.fire > now }) == true {
                scheduled.removeValue(forKey: id)
            }
        }
        let existing = Dictionary(uniqueKeysWithValues: ours.map { ($0.identifier, $0) })
        for request in desired {
            if let old = existing[request.identifier], old.content.title == request.content.title,
               old.content.body == request.content.body,
               (old.trigger as? UNCalendarNotificationTrigger)?.dateComponents == (request.trigger as? UNCalendarNotificationTrigger)?.dateComponents {
                continue
            }
            guard nextStartReminderUpdate == nil else { return }
            do {
                try await center.add(request)
                if let start = request.content.userInfo["plannedStart"] as? Double,
                   let fire = (request.trigger as? UNCalendarNotificationTrigger)?.dateComponents.date {
                    scheduled[request.identifier] = ScheduledPlannerReminder(start: Date(timeIntervalSince1970: start), fire: fire)
                }
            } catch {
                // Retry on the next reconciliation while the entry is still upcoming.
                continue
            }
        }
    }
}
