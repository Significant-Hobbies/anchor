import Foundation
import SwiftData

public enum PlannerOutcome: String, CaseIterable, Codable, Sendable {
    case successful = "Successful"
    case unsuccessful = "Unsuccessful"
    case blocked = "Blocked"

    public var symbol: String {
        switch self {
        case .successful: "checkmark.circle"
        case .unsuccessful: "xmark.circle"
        case .blocked: "pause.circle"
        }
    }
}

/// A check-in survives calendar removal and can still be resolved after
/// its original block disappears.
public struct PlannerCheckIn: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var title: String
    public var plannedStart: Date
    public var outcome: PlannerOutcome
    public var reason: String

    public init(id: UUID, title: String, plannedStart: Date, outcome: PlannerOutcome, reason: String) {
        self.id = id
        self.title = title
        self.plannedStart = plannedStart
        self.outcome = outcome
        self.reason = outcome == .blocked ? reason.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }
}

public struct PlannerCheckInStore {
    public enum ValidationError: Error { case missingBlockerReason, changedElsewhere }
    private let directory: URL
    private let continuity: AnchorContinuityRecords?

    public init(storeURL: URL, container: ModelContainer? = nil) {
        directory = storeURL.appendingPathExtension("planner-check-ins")
        continuity = container.map(AnchorContinuityRecords.init(container:))
    }

    public func load() throws -> (records: [UUID: PlannerCheckIn], hasUnreadableFiles: Bool, legacyAlternates: [PlannerCheckIn]) {
        guard let continuity else {
            let legacy = try loadLegacy()
            return (legacy.records, legacy.hasUnreadableFiles, [])
        }
        let legacy = availableLegacy()
        return try continuity.transaction(in: .checkIns) { transaction in
            transaction.importLegacy(try legacyPayloads(legacy.records), retainConflicts: true)
            let records = try transaction.payloads.values.map {
                try JSONDecoder().decode(PlannerCheckIn.self, from: $0)
            }
            let alternates = try transaction.legacyAlternates.map {
                try JSONDecoder().decode(PlannerCheckIn.self, from: $0)
            }
            return (Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
                    legacy.hasUnreadableFiles, alternates.sorted { $0.plannedStart < $1.plannedStart })
        }
    }

    private func availableLegacy() -> (records: [UUID: PlannerCheckIn], hasUnreadableFiles: Bool) {
        (try? loadLegacy()) ?? ([:], true)
    }

    private func loadLegacy() throws -> (records: [UUID: PlannerCheckIn], hasUnreadableFiles: Bool) {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return ([:], false)
        }
        var records: [UUID: PlannerCheckIn] = [:]
        var hasUnreadableFiles = false
        for file in files where file.pathExtension == "json" {
            do {
                let record = try JSONDecoder().decode(PlannerCheckIn.self, from: Data(contentsOf: file))
                guard UUID(uuidString: file.deletingPathExtension().lastPathComponent) == record.id else {
                    hasUnreadableFiles = true
                    continue
                }
                records[record.id] = record
            } catch { hasUnreadableFiles = true }
        }
        return (records, hasUnreadableFiles)
    }

    public func save(_ record: PlannerCheckIn) throws {
        try save(record, checking: { _ in true })
    }

    public func save(_ record: PlannerCheckIn, replacing previous: PlannerCheckIn?) throws {
        try save(record, checking: { $0 == previous || $0 == record })
    }

    private func save(
        _ record: PlannerCheckIn, checking matches: (PlannerCheckIn?) -> Bool
    ) throws {
        guard record.outcome != .blocked || !record.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError.missingBlockerReason
        }
        if let continuity {
            let legacy = try legacyPayloads(availableLegacy().records)
            try continuity.transaction(in: .checkIns) { transaction in
                transaction.importLegacy(legacy, retainConflicts: true)
                let key = record.id.uuidString
                let current = try transaction.payloads[key].map { try JSONDecoder().decode(PlannerCheckIn.self, from: $0) }
                guard matches(current) else { throw ValidationError.changedElsewhere }
                transaction.put(try AnchorContinuityRecords.encode(record), for: key)
            }
            return
        }
        guard matches(try loadLegacy().records[record.id]) else { throw ValidationError.changedElsewhere }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        let file = folder.appendingPathComponent(record.id.uuidString + ".json")
        try JSONEncoder().encode(record).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private func legacyPayloads(_ records: [UUID: PlannerCheckIn]) throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: records.map {
            ($0.key.uuidString, try AnchorContinuityRecords.encode($0.value))
        })
    }
}

public enum PlannerGap {
    /// Prefer a full half hour, otherwise use the longest remaining opening
    /// that fits the editor's five-minute duration increments.
    public static func opening(from start: Date, until end: Date, occupied: [DateInterval]) -> DateInterval? {
        var candidate = start
        var best: DateInterval?
        func consider(until boundary: Date) {
            let seconds = min(1800, floor(boundary.timeIntervalSince(candidate) / 300) * 300)
            if seconds >= 300 && seconds > (best?.duration ?? 0) {
                best = DateInterval(start: candidate, duration: seconds)
            }
        }
        for interval in occupied.sorted(by: { $0.start < $1.start }) where interval.end > candidate {
            consider(until: min(interval.start, end))
            if best?.duration == 1800 || interval.start >= end { return best }
            candidate = max(candidate, interval.end)
        }
        consider(until: end)
        return best
    }
}
