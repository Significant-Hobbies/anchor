#if os(macOS) || os(iOS)
import AnchorCore
import EventKit
import Foundation

struct AppleCalendarChoice: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let source: String
}

struct AppleCalendarBatch: Sendable {
    let choices: [AppleCalendarChoice]
    let fetched: Set<String>
    let events: [GoogleCalendarEvent]
    var identityComplete = true
}

protocol AppleCalendarReading: Sendable {
    func authorize() async throws -> Bool
    func read(selection: Set<String>, window: DateInterval) async throws -> AppleCalendarBatch
}

enum AppleCalendarError: Error { case denied, unavailable }

/// EventKit objects stay on this actor. Only titles, times and identifiers leave it.
actor AppleCalendarStore: AppleCalendarReading {
    static let account = "apple-eventkit"
    private let store = EKEventStore()

    func authorize() async throws -> Bool {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .denied, .restricted: return false
        default: return try await store.requestFullAccessToEvents()
        }
    }

    func read(selection: Set<String>, window: DateInterval) throws -> AppleCalendarBatch {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { throw AppleCalendarError.denied }
        let calendars = store.calendars(for: .event)
        let choices = calendars.map {
            AppleCalendarChoice(id: $0.calendarIdentifier, title: $0.title, source: $0.source.title)
        }.sorted { ($0.source, $0.title) < ($1.source, $1.title) }
        let selected = calendars.filter { selection.contains($0.calendarIdentifier) }
        guard !selected.isEmpty else { return AppleCalendarBatch(choices: choices, fetched: [], events: []) }
        let predicate = store.predicateForEvents(withStart: window.start, end: window.end, calendars: selected)
        let sourceEvents = store.events(matching: predicate)
        let events = sourceEvents.compactMap { event -> GoogleCalendarEvent? in
            guard let start = event.startDate, let end = event.endDate, end > start,
                  let id = event.calendarItemExternalIdentifier ?? event.eventIdentifier, !id.isEmpty,
                  let calendar = event.calendar else { return nil }
            let occurrence = event.hasRecurrenceRules || event.isDetached ? event.occurrenceDate ?? start : nil
            let title = event.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return GoogleCalendarEvent(
                accountID: Self.account, calendarID: calendar.calendarIdentifier,
                eventID: Self.occurrenceID(id, original: occurrence),
                title: title.isEmpty ? "Busy" : title, start: start, end: end,
                isAllDay: event.isAllDay, isCancelled: event.status == .canceled
            )
        }
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { throw AppleCalendarError.denied }
        let fetched = Set(selected.map(\.calendarIdentifier))
        guard fetched.allSatisfy({ store.calendar(withIdentifier: $0) != nil }) else { throw AppleCalendarError.unavailable }
        return AppleCalendarBatch(choices: choices, fetched: fetched, events: events, identityComplete: events.count == sourceEvents.count && sourceEvents.allSatisfy { $0.calendarItemExternalIdentifier?.isEmpty == false } && Set(events.map(\.linkKey)).count == events.count)
    }

    static func occurrenceID(_ id: String, original: Date?) -> String {
        let base = Data(id.utf8).base64EncodedString()
        return original.map { "\(base):\(Int($0.timeIntervalSince1970))" } ?? base
    }
}
#if DEBUG
/// Synthetic hosted UI fixture, opt-in by the test runner only.
struct HostedCalendarPreviewFixture: AppleCalendarReading {
    func authorize() async throws -> Bool { true }
    func read(selection: Set<String>, window: DateInterval) async throws -> AppleCalendarBatch {
        let choice = AppleCalendarChoice(id: "fixture-calendar", title: "Fixture Calendar", source: "Synthetic")
        let fetched = selection.intersection([choice.id])
        let start = Calendar.current.startOfDay(for: Date()).addingTimeInterval(10 * 3600)
        let event = GoogleCalendarEvent(accountID: AppleCalendarStore.account, calendarID: choice.id,
            eventID: "fixture-event", title: "Synthetic calendar preview", start: start, end: start.addingTimeInterval(1800))
        return .init(choices: [choice], fetched: fetched, events: fetched.isEmpty || !window.contains(start) ? [] : [event])
    }
}
#endif
#endif
