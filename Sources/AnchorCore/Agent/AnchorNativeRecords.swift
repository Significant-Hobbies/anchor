#if !os(watchOS)
import CryptoKit
import Foundation
import SwiftData

/// Explicit projections for device-mediated reads and optimistic metadata edits.
/// These never access note content, learned keywords, or integration identities.
@MainActor
struct AnchorNativeRecords {
    enum Kind: String, Codable, CaseIterable {
        case savedTag, project, goal, planBlock, scheduleTemplate, focusSession, distraction
        case habitCompletion, dayPlanConfirmation, preferences, machineActivityDay, divergenceEvent, actualEntry, plannerCheckIn

        var isDated: Bool {
            switch self {
            case .planBlock, .focusSession, .distraction, .habitCompletion, .dayPlanConfirmation,
                 .machineActivityDay, .divergenceEvent, .actualEntry, .plannerCheckIn: true
            default: false
            }
        }
    }

    struct Query: Decodable {
        let kind: Kind
        let id: UUID?
        let from: String?
        let to: String?
        let offset: Int?
        let limit: Int?

        func validate(keys: Set<String>) throws -> DateInterval? {
            guard keys.isSubset(of: ["kind", "id", "from", "to", "offset", "limit"]),
                  (0...10_000).contains(offset ?? 0), (1...20).contains(limit ?? 10) else {
                throw AnchorCommandError.invalidArguments
            }
            if keys.contains("id"), id == nil { throw AnchorCommandError.invalidArguments }
            if keys.contains("offset"), offset == nil { throw AnchorCommandError.invalidArguments }
            if keys.contains("limit"), limit == nil { throw AnchorCommandError.invalidArguments }
            if id != nil {
                guard keys.isDisjoint(with: ["from", "to", "offset", "limit"]) else {
                    throw AnchorCommandError.invalidArguments
                }
                return nil
            }
            if kind.isDated {
                guard let from, let to, let start = Self.date(from), let end = Self.date(to),
                      start < end, end.timeIntervalSince(start) <= 366 * 86_400 else {
                    throw AnchorCommandError.invalidArguments
                }
                return DateInterval(start: start, end: end)
            }
            guard keys.isDisjoint(with: ["from", "to"]) else { throw AnchorCommandError.invalidArguments }
            return nil
        }

        private static func date(_ value: String) -> Date? {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
        }
    }

    let context: ModelContext

    func read(_ query: Query, interval: DateInterval?) throws -> String {
        let index = query.offset ?? 0
        let limit = query.id == nil ? (query.limit ?? 10) : 1
        let rows: [[String: Any]]
        switch query.kind {
        case .savedTag:
            if let id = query.id {
                rows = try fetch(FetchDescriptor<SavedTag>(predicate: #Predicate { $0.id == id }), query: query, project: Self.row)
            } else {
                rows = try fetch(FetchDescriptor<SavedTag>(sortBy: [SortDescriptor(\.id)]), query: query, project: Self.row)
            }
        case .project:
            if let id = query.id {
                rows = try fetch(FetchDescriptor<Project>(predicate: #Predicate { $0.id == id }), query: query, project: Self.row)
            } else {
                rows = try fetch(FetchDescriptor<Project>(sortBy: [SortDescriptor(\.id)]), query: query, project: Self.row)
            }
        case .goal:
            if let id = query.id {
                rows = try fetch(FetchDescriptor<Goal>(predicate: #Predicate { $0.id == id }), query: query, project: Self.row)
            } else {
                rows = try fetch(FetchDescriptor<Goal>(sortBy: [SortDescriptor(\.id)]), query: query, project: Self.row)
            }
        case .planBlock:
            if let id = query.id {
                rows = try fetch(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.id == id }), query: query, project: Self.row)
            } else {
                guard let interval else { throw AnchorCommandError.invalidArguments }
                let start = interval.start, end = interval.end
                rows = try fetch(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.plannedStart >= start && $0.plannedStart < end },
                    sortBy: [SortDescriptor(\.plannedStart, order: .reverse), SortDescriptor(\.id)]), query: query, project: Self.row)
            }
        case .scheduleTemplate:
            if let id = query.id {
                rows = try fetch(FetchDescriptor<ScheduleTemplate>(predicate: #Predicate { $0.id == id }), query: query, project: Self.row)
            } else {
                rows = try fetch(FetchDescriptor<ScheduleTemplate>(sortBy: [SortDescriptor(\.id)]), query: query, project: Self.row)
            }
        case .focusSession:
            if let id = query.id {
                rows = try fetch(FetchDescriptor<FocusSession>(predicate: #Predicate { $0.id == id }), query: query, project: Self.row)
            } else {
                guard let interval else { throw AnchorCommandError.invalidArguments }
                let start = interval.start, end = interval.end
                rows = try fetch(FetchDescriptor<FocusSession>(predicate: #Predicate { $0.startedAt >= start && $0.startedAt < end },
                    sortBy: [SortDescriptor(\.startedAt, order: .reverse), SortDescriptor(\.id)]), query: query, project: Self.row)
            }
        case .distraction:
            if let id = query.id {
                rows = try fetch(FetchDescriptor<Distraction>(predicate: #Predicate { $0.id == id }), query: query, project: Self.row)
            } else {
                guard let interval else { throw AnchorCommandError.invalidArguments }
                let start = interval.start, end = interval.end
                rows = try fetch(FetchDescriptor<Distraction>(predicate: #Predicate { $0.capturedAt >= start && $0.capturedAt < end },
                    sortBy: [SortDescriptor(\.capturedAt, order: .reverse), SortDescriptor(\.id)]), query: query, project: Self.row)
            }
        case .habitCompletion:
            if let id = query.id {
                rows = try fetch(FetchDescriptor<HabitCompletion>(predicate: #Predicate { $0.id == id }), query: query, project: Self.row)
            } else {
                guard let interval else { throw AnchorCommandError.invalidArguments }
                let start = interval.start, end = interval.end
                rows = try fetch(FetchDescriptor<HabitCompletion>(predicate: #Predicate { $0.day >= start && $0.day < end },
                    sortBy: [SortDescriptor(\.day, order: .reverse), SortDescriptor(\.id)]), query: query, project: Self.row)
            }
        case .dayPlanConfirmation:
            if let id = query.id {
                rows = try fetch(FetchDescriptor<DayPlanConfirmation>(predicate: #Predicate { $0.id == id }), query: query, project: Self.row)
            } else {
                guard let interval else { throw AnchorCommandError.invalidArguments }
                let start = interval.start, end = interval.end
                rows = try fetch(FetchDescriptor<DayPlanConfirmation>(predicate: #Predicate { $0.day >= start && $0.day < end },
                    sortBy: [SortDescriptor(\.day, order: .reverse), SortDescriptor(\.id)]), query: query, project: Self.row)
            }
        case .preferences:
            if let id = query.id {
                rows = try fetch(FetchDescriptor<AnchorPreferences>(predicate: #Predicate { $0.id == id }), query: query, project: Self.row)
            } else {
                rows = try fetch(FetchDescriptor<AnchorPreferences>(sortBy: [SortDescriptor(\.id)]), query: query, project: Self.row)
            }
        case .machineActivityDay:
            if let id = query.id {
                rows = try fetch(FetchDescriptor<MachineActivityDay>(predicate: #Predicate { $0.id == id }), query: query, project: Self.row)
            } else {
                guard let interval else { throw AnchorCommandError.invalidArguments }
                let start = interval.start, end = interval.end
                rows = try fetch(FetchDescriptor<MachineActivityDay>(predicate: #Predicate { $0.day >= start && $0.day < end },
                    sortBy: [SortDescriptor(\.day, order: .reverse), SortDescriptor(\.id)]), query: query, project: Self.row)
            }
        case .divergenceEvent:
            if let id = query.id {
                rows = try fetch(FetchDescriptor<DivergenceEvent>(predicate: #Predicate { $0.id == id }), query: query, project: Self.row)
            } else {
                guard let interval else { throw AnchorCommandError.invalidArguments }
                let start = interval.start, end = interval.end
                rows = try fetch(FetchDescriptor<DivergenceEvent>(predicate: #Predicate { $0.occurredAt >= start && $0.occurredAt < end },
                    sortBy: [SortDescriptor(\.occurredAt, order: .reverse), SortDescriptor(\.id)]), query: query, project: Self.row)
            }
        case .actualEntry:
            guard let url = Self.plannerStoreURL(context.container) else { throw AnchorCommandError.protected }
            rows = try DayLedgerStore(storeURL: url, container: context.container).agentRows(query: query, interval: interval)
        case .plannerCheckIn:
            guard let url = Self.plannerStoreURL(context.container) else { throw AnchorCommandError.protected }
            rows = try PlannerCheckInStore(storeURL: url, container: context.container).agentRows(query: query, interval: interval)
        }
        if query.id != nil {
            guard rows.count == 1 else { throw AnchorCommandError.reference }
        }
        // Never truncate a field or silently omit rows. Reduce the page to the
        // transport's exact byte budget and leave the remainder for the caller.
        var count = min(rows.count, limit)
        repeat {
            let next = rows.count > count ? index + count : nil
            let object: [String: Any] = ["records": Array(rows.prefix(count)), "nextOffset": next as Any? ?? NSNull()]
            let bytes = try Self.bytes(object)
            if bytes.count <= 12_000 { return String(decoding: bytes, as: UTF8.self) }
            count -= 1
        } while count > 0
        throw AnchorCommandError.protected
    }

    private func fetch<T: PersistentModel>(_ descriptor: FetchDescriptor<T>, query: Query,
                                            project: (T) throws -> [String: Any]) throws -> [[String: Any]] {
        var page = descriptor
        page.fetchOffset = query.offset ?? 0
        page.fetchLimit = query.id == nil ? (query.limit ?? 10) + 1 : 2
        return try context.fetch(page).map(project)
    }

    static func plannerStoreURL(_ container: ModelContainer) -> URL? {
        guard container.configurations.count == 1, let configuration = container.configurations.first,
              !configuration.isStoredInMemoryOnly else { return nil }
        return configuration.url
    }

    static func bytes(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func version(_ object: [String: Any]) throws -> String {
        SHA256.hash(data: try bytes(object)).map { String(format: "%02x", $0) }.joined()
    }

    static func threeThingsSnapshot(_ day: ThreeThingsDay) -> [String: Any] {
        let slots = ThreeThingsDay.slots.compactMap { slot -> [String: Any]? in
            guard let thing = day.things[slot] else { return nil }
            return ["slot": slot, "id": thing.id.uuidString, "title": thing.title, "isDone": thing.isDone]
        }
        let parts = day.dateKey.split(separator: "-").compactMap { Int($0) }
        let canonical = parts.count == 3 ? String(format: "%04d-%02d-%02d", parts[0], parts[1], parts[2]) : day.dateKey
        return ["day": canonical, "things": slots]
    }

    static func threeThingsVersion(_ day: ThreeThingsDay) throws -> String {
        try version(threeThingsSnapshot(day))
    }

    nonisolated static func nativeDayKey(_ value: String) -> String? {
        guard value.utf8.count == 10,
              value.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return nil }
        let parts = value.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        let key = "\(parts[0])-\(parts[1])-\(parts[2])"
        let calendar = Calendar(identifier: .gregorian)
        return DailyChecklist.date(forKey: key, calendar: calendar) == nil ? nil : key
    }

    static func row(id: UUID, fields: [String: Any]) throws -> [String: Any] {
        let snapshot: [String: Any] = ["id": id.uuidString, "data": fields]
        return ["id": id.uuidString, "version": try version(snapshot), "data": fields]
    }

    static func date(_ value: Date?) -> Any {
        guard let value else { return NSNull() }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: value)
    }

    static func uuid(_ value: UUID?) -> Any { value?.uuidString as Any? ?? NSNull() }

    private static func tagIDs(_ values: [String]) -> [String] {
        values.compactMap { UUID(uuidString: $0)?.uuidString }
    }

    static func row(_ value: SavedTag) throws -> [String: Any] {
        try row(id: value.id, fields: ["name": value.name, "createdAt": date(value.createdAt),
            "archivedAt": date(value.archivedAt), "tintIndex": value.tintIndex])
    }

    static func row(_ value: Project) throws -> [String: Any] {
        try row(id: value.id, fields: ["name": value.name, "createdAt": date(value.createdAt),
            "archivedAt": date(value.archivedAt), "tintIndex": value.tintIndex, "symbolName": value.symbolName])
    }

    static func row(_ value: Goal) throws -> [String: Any] {
        try row(id: value.id, fields: ["title": value.title, "createdAt": date(value.createdAt),
            "archivedAt": date(value.archivedAt), "tintIndex": value.tintIndex, "symbolName": value.symbolName,
            "themeRaw": value.themeRaw as Any? ?? NSNull()])
    }

    static func row(_ value: PlanBlock) throws -> [String: Any] {
        try row(id: value.id, fields: ["title": value.title, "plannedStart": date(value.plannedStart),
            "plannedSeconds": value.plannedSeconds, "kindRaw": value.kindRaw, "flexibilityRaw": value.flexibilityRaw,
            "stateRaw": value.stateRaw, "updatedAt": date(value.updatedAt), "projectID": uuid(value.projectID),
            "templateID": uuid(value.templateID), "templateOccurrenceDay": date(value.templateOccurrenceDay),
            "isTemplateOverride": value.isTemplateOverride, "sessionID": uuid(value.sessionID),
            "actualStartedAt": date(value.actualStartedAt), "actualEndedAt": date(value.actualEndedAt),
            "isUnplannedTimeLog": value.isUnplannedTimeLog])
    }

    static func row(_ value: ScheduleTemplate) throws -> [String: Any] {
        try row(id: value.id, fields: ["title": value.title, "projectID": uuid(value.projectID),
            "createdAt": date(value.createdAt), "updatedAt": date(value.updatedAt), "archivedAt": date(value.archivedAt),
            "startMinutesFromMidnight": value.startMinutesFromMidnight, "plannedSeconds": value.plannedSeconds,
            "weekdayMask": value.weekdayMask, "kindRaw": value.kindRaw, "flexibilityRaw": value.flexibilityRaw,
            "isBehaviorHabit": value.isBehaviorHabit, "habitUsesSuggestedTime": value.habitUsesSuggestedTime,
            "habitVersion": value.habitVersion, "graduatedAt": date(value.graduatedAt),
            "habitLevelStartedAt": date(value.habitLevelStartedAt)])
    }

    static func row(_ value: FocusSession) throws -> [String: Any] {
        try row(id: value.id, fields: ["startedAt": date(value.startedAt), "endedAt": date(value.endedAt),
            "plannedSeconds": value.plannedSeconds, "bankedSeconds": value.bankedSeconds,
            "runningSince": date(value.runningSince), "stateRaw": value.stateRaw,
            "endReasonRaw": value.endReasonRaw as Any? ?? NSNull(), "pausedAt": date(value.pausedAt),
            "intent": value.intent, "computerActiveSeconds": value.computerActiveSeconds,
            "computerAwaySeconds": value.computerAwaySeconds, "goalID": uuid(value.goal?.id),
            "projectID": uuid(value.project?.id), "tagIDStrings": tagIDs(value.tagIDStrings)])
    }

    static func row(_ value: Distraction) throws -> [String: Any] {
        try row(id: value.id, fields: ["capturedAt": date(value.capturedAt),
            "kindRaw": value.kind?.rawValue as Any? ?? NSNull(), "kindConfidence": value.kindConfidence,
            "kindIsUserSet": value.kindIsUserSet, "offsetSeconds": value.offsetSeconds,
            "didReturnToFocus": value.didReturnToFocus, "handledAt": date(value.handledAt),
            "sessionID": uuid(value.session?.id), "tagIDStrings": tagIDs(value.tagIDStrings)])
    }

    static func row(_ value: HabitCompletion) throws -> [String: Any] {
        try row(id: value.id, fields: ["habitID": value.habitID.uuidString, "day": date(value.day),
            "isCompleted": value.isCompleted, "completedAt": date(value.completedAt), "createdAt": date(value.createdAt),
            "updatedAt": date(value.updatedAt)])
    }

    static func row(_ value: DayPlanConfirmation) throws -> [String: Any] {
        try row(id: value.id, fields: ["day": date(value.day), "decisionRaw": value.decisionRaw,
            "confirmedAt": date(value.confirmedAt), "deferredAt": date(value.deferredAt), "updatedAt": date(value.updatedAt)])
    }

    static func row(_ value: AnchorPreferences) throws -> [String: Any] {
        try row(id: value.id, fields: ["appearanceRaw": value.appearanceRaw,
            "timetableStartHour": value.timetableStartHour, "timetableEndHour": value.timetableEndHour,
            "timetableShowsLivedTrace": value.timetableShowsLivedTrace, "timetableDimsFinished": value.timetableDimsFinished,
            "updatedAt": date(value.updatedAt)])
    }

    static func row(_ value: MachineActivityDay) throws -> [String: Any] {
        try row(id: value.id, fields: ["day": date(value.day), "activeSeconds": value.activeSeconds,
            "trackedSeconds": value.trackedSeconds, "createdAt": date(value.createdAt)])
    }

    static func row(_ value: DivergenceEvent) throws -> [String: Any] {
        try row(id: value.id, fields: ["blockID": value.blockID.uuidString, "sessionID": uuid(value.sessionID),
            "distractionID": uuid(value.distractionID), "occurredAt": date(value.occurredAt),
            "kindRaw": value.kindRaw, "evidenceRaw": value.evidenceRaw, "userConfirmed": value.userConfirmed])
    }
}
#endif
