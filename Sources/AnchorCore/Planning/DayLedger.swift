import Foundation
import SwiftData

/// An owner's account of a slot. A linked copy shares the source block's ID,
/// but its editable fields are independent of the calendar and focus timer.
public struct DayLedgerEntry: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var start: Date
    public var end: Date
    public let sourcePlanID: UUID?
    public var notes: String

    public init(id: UUID = UUID(), title: String, start: Date, end: Date, notes: String = "", sourcePlanID: UUID? = nil) {
        self.id = id
        self.sourcePlanID = sourcePlanID
        self.title = title
        self.start = start
        self.end = end
        self.notes = notes
    }

    /// A planned copy carries the activity and duration. Reflection stays with
    /// the actual because scheduled details can be shared with Hub.
    public func scheduledCopy(startingAt date: Date) -> PlanBlock {
        PlanBlock(title: title, plannedStart: date, plannedSeconds: Int(end.timeIntervalSince(start)))
    }

    public func matches(_ other: Self) -> Bool {
        title == other.title && start == other.start && end == other.end && notes == other.notes
    }

    public func seconds(in period: DateInterval) -> Double {
        max(0, min(end, period.end).timeIntervalSince(max(start, period.start)))
    }
}

public struct DayLedgerComparison {
    public let plans: [DayLedgerEntry]
    public let actuals: [DayLedgerEntry]
    public let matched, changed, unrecorded, unplanned, unavailablePlans: Int
    public let plannedSeconds, recordedSeconds: Double
    public let linkedVarianceSeconds, unplannedSeconds: Double

    public init(period: DateInterval, plans: [DayLedgerEntry], actuals: [DayLedgerEntry], finishedBy: Date = .distantFuture,
                matches: (DayLedgerEntry, DayLedgerEntry) -> Bool = { $0.matches($1) }) {
        let unfinishedActualIDs = Set(actuals.lazy.filter { $0.end > finishedBy }.map(\.id))
        self.plans = plans.filter { $0.end <= finishedBy && !unfinishedActualIDs.contains($0.id) && $0.seconds(in: period) > 0 }.sorted { ($0.start, $0.title) < ($1.start, $1.title) }
        let finishedActuals = actuals.filter { $0.end <= finishedBy }
        self.actuals = finishedActuals.filter { $0.seconds(in: period) > 0 }.sorted { ($0.start, $0.title) < ($1.start, $1.title) }
        let byID = Dictionary(finishedActuals.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let planIDs = Set(plans.map(\.id))
        var same = 0, different = 0
        var variance: Double = 0
        for plan in self.plans {
            guard let actual = byID[plan.id] else { continue }
            variance += actual.seconds(in: period) - plan.seconds(in: period)
            if matches(plan, actual) { same += 1 } else { different += 1 }
        }
        matched = same
        unrecorded = self.plans.count - same - different
        let extras = self.actuals.filter { $0.sourcePlanID == nil && !planIDs.contains($0.id) }
        unavailablePlans = self.actuals.filter { $0.sourcePlanID != nil && !planIDs.contains($0.id) }.count
        unplanned = extras.count
        unplannedSeconds = extras.reduce(0) { $0 + $1.seconds(in: period) }
        // Actuals moved in from a plan outside the period also contribute here.
        let localIDs = Set(self.plans.map(\.id))
        let movedHere = self.actuals.filter {
            planIDs.contains($0.id) && !localIDs.contains($0.id)
        }
        changed = different + movedHere.count
        linkedVarianceSeconds = variance + movedHere.reduce(0) { $0 + $1.seconds(in: period) }
        plannedSeconds = self.plans.reduce(0) { $0 + $1.seconds(in: period) }
        recordedSeconds = self.actuals.reduce(0) { $0 + $1.seconds(in: period) }
    }
}

/// Recorded entries share the private iCloud store. The sidecar remains a
/// migration source and supports standalone tools without a model container.
public struct DayLedgerStore {
    private let folder: URL
    private let continuity: AnchorContinuityRecords?

    public init(storeURL: URL, container: ModelContainer? = nil) {
        folder = storeURL.appendingPathExtension("actual-entries")
        continuity = container.map(AnchorContinuityRecords.init(container:))
    }

    public func load() throws -> (entries: [DayLedgerEntry], hasUnreadableFiles: Bool, legacyAlternates: [DayLedgerEntry]) {
        guard let continuity else {
            let legacy = try loadLegacy()
            return (legacy.entries, legacy.hasUnreadableFiles, [])
        }
        let legacy = availableLegacy()
        return try continuity.transaction(in: .actuals) { transaction in
            transaction.importLegacy(try legacyPayloads(legacy.entries), retainConflicts: true)
            let entries = try transaction.payloads.values.map {
                try JSONDecoder().decode(DayLedgerEntry.self, from: $0)
            }
            let alternates = try transaction.legacyAlternates.map {
                try JSONDecoder().decode(DayLedgerEntry.self, from: $0)
            }
            return (entries, legacy.hasUnreadableFiles, alternates.sorted { $0.start < $1.start })
        }
    }

    private func availableLegacy() -> (entries: [DayLedgerEntry], hasUnreadableFiles: Bool) {
        (try? loadLegacy()) ?? ([], true)
    }

    private func loadLegacy() throws -> (entries: [DayLedgerEntry], hasUnreadableFiles: Bool) {
        let files: [URL]
        do { files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return ([], false) }
        var unreadable = false
        let entries = files.filter { $0.pathExtension == "json" }.compactMap { url -> DayLedgerEntry? in
            guard let data = try? Data(contentsOf: url),
                  let entry = try? JSONDecoder().decode(DayLedgerEntry.self, from: data),
                  entry.id == UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  entry.end > entry.start else {
                unreadable = true
                return nil
            }
            return entry
        }
        return (entries, unreadable)
    }

    public func save(_ entry: DayLedgerEntry, replacing previous: DayLedgerEntry?) throws {
        guard entry.end > entry.start, !entry.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        if let continuity {
            try syncChange(in: continuity, id: entry.id, from: previous, to: entry)
            return
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var location = folder
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try location.setResourceValues(flags)
        try change(id: entry.id, from: previous, to: entry)
    }

    public func remove(_ previous: DayLedgerEntry) throws {
        if let continuity {
            try syncChange(in: continuity, id: previous.id, from: previous, to: nil)
        } else {
            try change(id: previous.id, from: previous, to: nil)
        }
    }

    private func syncChange(in continuity: AnchorContinuityRecords, id: UUID,
                            from previous: DayLedgerEntry?, to entry: DayLedgerEntry?) throws {
        let legacy = try legacyPayloads(availableLegacy().entries)
        try continuity.transaction(in: .actuals) { transaction in
            transaction.importLegacy(legacy, retainConflicts: true)
            let key = id.uuidString
            let existing = try transaction.payloads[key].map { try JSONDecoder().decode(DayLedgerEntry.self, from: $0) }
            guard existing != entry else { return }
            guard existing == previous else { throw CocoaError(.fileWriteFileExists) }
            transaction.put(try entry.map(AnchorContinuityRecords.encode), for: key)
        }
    }

    #if !os(watchOS)
    @MainActor func agentRows(query: AnchorNativeRecords.Query, interval: DateInterval?) throws -> [[String: Any]] {
        guard let continuity else { throw AnchorCommandError.protected }
        let legacy = availableLegacy()
        guard !legacy.hasUnreadableFiles else { throw AnchorCommandError.save }
        let entries = try continuity.inspect(in: .actuals) { transaction in
            transaction.importLegacy(try legacyPayloads(legacy.entries), retainConflicts: true)
            return try transaction.payloads.values.map { try JSONDecoder().decode(DayLedgerEntry.self, from: $0) }
        }
        let matches: [DayLedgerEntry]
        if let id = query.id {
            matches = entries.filter { $0.id == id }
        } else {
            guard let interval else { throw AnchorCommandError.invalidArguments }
            matches = entries.filter { $0.end > interval.start && $0.start < interval.end }.sorted {
                if $0.start != $1.start { return $0.start > $1.start }
                return $0.id.uuidString < $1.id.uuidString
            }
        }
        return try matches.dropFirst(query.offset ?? 0).prefix(query.id == nil ? (query.limit ?? 10) + 1 : 2).map(Self.agentRow)
    }

    @MainActor private static func agentRow(_ entry: DayLedgerEntry) throws -> [String: Any] {
        try AnchorNativeRecords.row(id: entry.id, fields: ["title": entry.title,
            "start": AnchorNativeRecords.date(entry.start), "end": AnchorNativeRecords.date(entry.end),
            "sourcePlanID": AnchorNativeRecords.uuid(entry.sourcePlanID)])
    }

    @MainActor func applyAgent(_ command: AnchorDeviceCommand) throws -> [UUID] {
        guard let continuity, let id = command.args.entryID else { throw AnchorCommandError.protected }
        let args = command.args
        let legacy = availableLegacy()
        guard !legacy.hasUnreadableFiles else { throw AnchorCommandError.save }
        return try continuity.transaction(in: .actuals) { transaction in
            transaction.importLegacy(try legacyPayloads(legacy.entries), retainConflicts: true)
            let key = id.uuidString
            let current = try transaction.payloads[key].map { try JSONDecoder().decode(DayLedgerEntry.self, from: $0) }
            if try transaction.legacyAlternates.contains(where: { try JSONDecoder().decode(DayLedgerEntry.self, from: $0).id == id }) {
                throw AnchorCommandError.protected
            }
            if command.action == .createActualEntry {
                guard !transaction.containsVersion(for: key) else { throw AnchorCommandError.stale }
                let entry = DayLedgerEntry(id: id, title: args.title!.trimmingCharacters(in: .whitespacesAndNewlines),
                                           start: args.startedAt!, end: args.endedAt!)
                transaction.put(try AnchorContinuityRecords.encode(entry), for: key)
                return [id]
            }
            guard let current else { throw AnchorCommandError.reference }
            guard try Self.agentRow(current)["version"] as? String == args.expectedVersion else { throw AnchorCommandError.stale }
            if command.action == .deleteActualEntry {
                // Deleting an unseen reflection from ChatGPT would discard
                // private content the safe projection cannot describe.
                guard current.notes.isEmpty else { throw AnchorCommandError.protected }
                transaction.put(nil, for: key)
                return [id]
            }
            var updated = current
            updated.title = args.title!.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.start = args.startedAt!
            updated.end = args.endedAt!
            guard updated != current else { return [] }
            transaction.put(try AnchorContinuityRecords.encode(updated), for: key)
            return [id]
        }
    }

    @MainActor func hasActualIdentity(_ id: UUID) throws -> Bool {
        guard let continuity else { throw AnchorCommandError.protected }
        let legacy = availableLegacy()
        guard !legacy.hasUnreadableFiles else { throw AnchorCommandError.save }
        let key = id.uuidString
        return try continuity.inspect(in: .actuals, keys: [key]) { transaction in
            transaction.importLegacy(try legacyPayloads(legacy.entries.filter { $0.id == id }), retainConflicts: true)
            return transaction.containsVersion(for: key)
        }
    }

    /// Stage an existing independent Review copy in the same local save as
    /// an edited timetable log. Never create an unsolicited reflection copy.
    @MainActor func stageLinkedTimeLog(id: UUID, title: String, titleChanged: Bool, start: Date, end: Date,
                                       context: ModelContext) throws {
        guard let continuity else { throw AnchorCommandError.protected }
        let legacy = availableLegacy()
        guard !legacy.hasUnreadableFiles else { throw AnchorCommandError.save }
        let key = id.uuidString
        try continuity.transaction(in: .actuals, keys: [key], context: context, save: false) { transaction in
            transaction.importLegacy(try legacyPayloads(legacy.entries.filter { $0.id == id }), retainConflicts: true)
            guard let payload = transaction.payloads[key] else { return }
            if try transaction.legacyAlternates.contains(where: { try JSONDecoder().decode(DayLedgerEntry.self, from: $0).id == id }) {
                throw AnchorCommandError.protected
            }
            var entry = try JSONDecoder().decode(DayLedgerEntry.self, from: payload)
            if titleChanged { entry.title = title }
            entry.start = start
            entry.end = end
            transaction.put(try AnchorContinuityRecords.encode(entry), for: key)
        }
    }
    #endif

    private func legacyPayloads(_ entries: [DayLedgerEntry]) throws -> [String: Data] {
        try Dictionary(entries.map { ($0.id.uuidString, try AnchorContinuityRecords.encode($0)) },
                       uniquingKeysWith: { first, _ in first })
    }

    private func change(id: UUID, from previous: DayLedgerEntry?, to entry: DayLedgerEntry?) throws {
        let url = folder.appendingPathComponent(id.uuidString).appendingPathExtension("json")
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: entry == nil ? .forDeleting : .forReplacing, error: &coordinationError) { destination in
            do {
                let existing: DayLedgerEntry?
                do {
                    let data = try Data(contentsOf: destination)
                    if let decoded = try? JSONDecoder().decode(DayLedgerEntry.self, from: data),
                       decoded.id == id, decoded.end > decoded.start {
                        existing = decoded
                    } else {
                        // Preserve the damaged original before replacing it with the owner's new record.
                        guard previous == nil, entry != nil else { throw CocoaError(.fileReadCorruptFile) }
                        let backup = destination.deletingPathExtension().appendingPathExtension(UUID().uuidString + ".unreadable")
                        try data.write(to: backup, options: .withoutOverwriting)
                        existing = nil
                    }
                }
                catch let error as CocoaError where error.code == .fileReadNoSuchFile { existing = nil }
                if existing == entry { return }
                guard existing == previous else { throw CocoaError(.fileWriteFileExists) }
                if let entry {
                    try JSONEncoder().encode(entry).write(to: destination, options: .atomic)
                } else {
                    try FileManager.default.removeItem(at: destination)
                }
            } catch { writeError = error }
        }
        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
    }
}

#if !os(watchOS)
extension DayLedgerStore {
    @MainActor func hostedProjection() throws -> [AnchorHostedRecord] {
        guard let continuity else { throw AnchorHostedProjection.Error.invalidSource }
        let legacy = availableLegacy()
        guard !legacy.hasUnreadableFiles else { throw AnchorHostedProjection.Error.privateRecoveryRequired }
        let protection = try continuity.inspect(in: .hostedPrivateDeletionProtection) { $0.payloads }
        return try continuity.inspect(in: .actuals) { transaction in
            transaction.importLegacy(try legacyPayloads(legacy.entries), retainConflicts: true)
            // Alternative private reflections remain in source storage. An
            // unresolved legacy conflict is not a complete authoritative graph.
            guard transaction.legacyAlternates.isEmpty else { throw AnchorHostedProjection.Error.privateRecoveryRequired }
            let values = transaction.payloads
            return try transaction.recordKeys.map { key in
                guard let id = UUID(uuidString: key) else { throw AnchorHostedProjection.Error.invalidSource }
                guard let value = values[key] else { return try AnchorHostedRecord(kind: "actualEntry", id: id.uuidString.lowercased(), fields: nil) }
                let entry = try JSONDecoder().decode(DayLedgerEntry.self, from: value)
                guard entry.id == id else { throw AnchorHostedProjection.Error.invalidSource }
                var row = try Self.agentRow(entry)
                var fields = try AnchorHostedProjection.fields(row)
                fields["privateDeletionProtected"] = try AnchorHostedPrivateDeletionProtection.projected(
                    hasPrivateContent: !entry.notes.isEmpty, known: protection["actualEntry/" + id.uuidString.lowercased()])
                row["data"] = fields
                return try AnchorHostedProjection.project(kind: "actualEntry", row: row, modifiedAt: entry.end)
            }
        }
    }
}
#endif
