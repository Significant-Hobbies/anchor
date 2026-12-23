#if !os(watchOS)
import Foundation
import SwiftData

/// The same pure calculations as Analysis, on bounded, explicitly sanitised
/// session snapshots. Recurring private keyword analysis remains on-device.
@MainActor
struct AnchorNativeAnalytics {
    enum Metric: String, Codable {
        case overview, project, tag, goal, distraction, hour, weekday, day, distractionTiming, machinePresence
    }
    struct Query: Decodable {
        let from: String
        let to: String
        let timeZone: String
        let metric: Metric
        let offset: Int?
        let limit: Int?
    }

    let context: ModelContext

    func read(_ query: Query, keys: Set<String>, now: Date = .now) throws -> String {
        guard keys.isSubset(of: ["from", "to", "timeZone", "metric", "offset", "limit"]),
              !keys.contains("offset") || query.offset != nil, !keys.contains("limit") || query.limit != nil,
              (0...10_000).contains(query.offset ?? 0), (1...20).contains(query.limit ?? 10),
              let start = Self.date(query.from), let end = Self.date(query.to), start < end,
              end.timeIntervalSince(start) <= 366 * 86_400,
              let zone = TimeZone(identifier: query.timeZone) else { throw AnchorCommandError.invalidArguments }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let analytics = AnalyticsEngine(calendar: calendar)
        let rows: [[String: Any]]
        if query.metric == .machinePresence {
            var descriptor = FetchDescriptor<MachineActivityDay>(predicate: #Predicate { $0.day >= start && $0.day < end })
            descriptor.fetchLimit = 20_001
            let days = try context.fetch(descriptor)
            guard days.count <= 20_000 else { throw AnchorCommandError.protected }
            let result = analytics.machinePresence(days.map { $0.snapshot() })
            var row = try Self.object(result)
            row["trackedRate"] = result.trackedRate
            rows = [row]
        } else {
            var descriptor = FetchDescriptor<FocusSession>(predicate: #Predicate { $0.startedAt >= start && $0.startedAt < end })
            descriptor.fetchLimit = 20_001
            let sessions = try context.fetch(descriptor)
            guard sessions.count <= 20_000 else { throw AnchorCommandError.protected }
            let tags = try context.fetch(FetchDescriptor<SavedTag>())
            let tagNames = Dictionary(tags.map { ($0.id.uuidString, $0.name) }, uniquingKeysWith: min)
            let records = sessions.map { $0.snapshot(at: now, tagNamesByID: tagNames, includePrivate: false) }
            switch query.metric {
            case .overview:
                let result = analytics.overview(records, now: now)
                var row = try Self.object(result)
                row["completionRate"] = result.completionRate
                row["recoveryRate"] = result.recoveryRate
                row["interruptionsPerHour"] = result.interruptionsPerHour
                row["uninterruptedRate"] = result.uninterruptedRate
                rows = [row]
            case .project: rows = try analytics.byProject(records).map(Self.object)
            case .tag: rows = try analytics.byTag(records).map(Self.object)
            case .goal: rows = try analytics.byGoal(records).map(Self.object)
            case .distraction: rows = try analytics.byDistractionKind(records).map(Self.object)
            case .hour: rows = try analytics.byHour(records).map(Self.object)
            case .weekday: rows = try analytics.byWeekday(records).map(Self.object)
            case .day: rows = try analytics.byDay(records, from: start, to: end.addingTimeInterval(-0.001)).map(Self.object)
            case .distractionTiming: rows = try analytics.distractionTiming(records).map(Self.object)
            case .machinePresence: throw AnchorCommandError.invalidArguments
            }
        }
        let offset = query.offset ?? 0
        let available = rows.dropFirst(offset)
        var count = min(available.count, query.limit ?? 10)
        repeat {
            let result: [String: Any] = ["metric": query.metric.rawValue, "from": query.from, "to": query.to,
                "timeZone": query.timeZone, "rows": Array(available.prefix(count)),
                "nextOffset": available.count > count ? offset + count : NSNull() as Any]
            let bytes = try AnchorNativeRecords.bytes(result)
            if bytes.count <= 12_000 { return String(decoding: bytes, as: UTF8.self) }
            count -= 1
        } while count > 0
        throw AnchorCommandError.protected
    }

    private static func object<Value: Encodable>(_ value: Value) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let result = try JSONSerialization.jsonObject(with: encoder.encode(value)) as? [String: Any] else {
            throw AnchorCommandError.save
        }
        return result
    }

    private static func date(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
    }
}
#endif
