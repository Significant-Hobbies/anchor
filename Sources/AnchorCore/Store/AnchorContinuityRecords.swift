import Foundation
import SwiftData

/// Individual edits are immutable. Two devices can submit edits based on the
/// same revision, and both will resolve the resulting records in the same order.
@Model
public final class AnchorContinuityRecord {
    public internal(set) var id: UUID = UUID()
    var domain: String = ""
    var key: String = ""
    var generation: Int64 = 0
    var revision: Int64 = 0
    @Attribute(.allowsCloudEncryption) var payload: Data?

    init(id: UUID, domain: String, key: String, generation: Int64 = 0, revision: Int64, payload: Data?) {
        self.id = id
        self.domain = domain
        self.key = key
        self.generation = generation
        self.revision = revision
        self.payload = payload
    }
}

struct AnchorContinuityRecords {
    enum Domain: String, CaseIterable {
        case checklist, actuals, checkIns, preferences, threeThings, hostedPrivateRecovery, hostedTimerState, hostedIntegrationProtection, hostedPrivateAnnotations, hostedPrivateDeletionProtection, quarterGoals
    }

    struct Version {
        var id = UUID()
        var generation: Int64 = 0
        let revision: Int64
        let payload: Data?

        func precedes(_ other: Version) -> Bool {
            if generation != other.generation { return generation < other.generation }
            if revision != other.revision { return revision < other.revision }
            if (payload == nil) != (other.payload == nil) { return payload != nil }
            return id.uuidString < other.id.uuidString
        }
    }

    struct Transaction {
        fileprivate var latest: [String: Version]
        fileprivate var migrated: [String: Set<Data>]
        fileprivate var pending: [String: [Version]] = [:]

        var payloads: [String: Data] { latest.compactMapValues(\.payload) }
        var recordKeys: Set<String> { Set(latest.keys) }

        func containsVersion(for key: String) -> Bool { latest[key] != nil }

        func version(for key: String) -> Version? { latest[key] }

        var legacyAlternates: [Data] {
            migrated.flatMap { key, versions -> [Data] in
                guard let winner = latest[key], winner.generation == 0, versions.count > 1 else { return [] }
                return versions.filter { $0 != winner.payload }
            }
        }

        mutating func importLegacy(_ payloads: [String: Data], retainConflicts: Bool = false) {
            for (key, payload) in payloads {
                guard latest[key] == nil ||
                    (retainConflicts && latest[key]?.generation == 0 && migrated[key]?.contains(payload) != true)
                else { continue }
                migrated[key, default: []].insert(payload)
                set(.init(revision: 0, payload: payload), for: key)
            }
        }

        mutating func put(_ payload: Data?, for key: String) {
            let previous = latest[key]
            guard previous?.payload != payload else { return }
            // Removal supersedes every edit made before the other device
            // saw that removal. Restoring the slot starts in its new generation.
            let generation = (previous?.generation ?? 0) + (payload == nil ? 1 : 0)
            let revision = (previous?.revision ?? 0) + 1
            set(.init(generation: generation, revision: revision, payload: payload), for: key)
        }

        private mutating func set(_ version: Version, for key: String) {
            if latest[key]?.precedes(version) != false { latest[key] = version }
            pending[key, default: []].append(version)
        }
    }

    let container: ModelContainer

    /// A committed inspection only. The caller may simulate the same legacy
    /// import as an ordinary transaction, but no records or sidecars are saved.
    func inspect<T>(in domain: Domain, keys: [String]? = nil, _ read: (inout Transaction) throws -> T) throws -> T {
        let context = ModelContext(container)
        var (_, transaction) = try snapshot(in: domain, keys: keys, context: context)
        return try read(&transaction)
    }

    func readPayloads(in domain: Domain, keys: [String]) throws -> [String: Data] {
        try inspect(in: domain, keys: keys) { $0.payloads }
    }

    private func snapshot(in domain: Domain, keys: [String]?, context: ModelContext) throws -> ([AnchorContinuityRecord], Transaction) {
        let name = domain.rawValue
        let predicate: Predicate<AnchorContinuityRecord>
        if let keys {
            predicate = #Predicate { $0.domain == name && keys.contains($0.key) }
        } else {
            predicate = #Predicate { $0.domain == name }
        }
        let descriptor = FetchDescriptor(predicate: predicate)
        let records = try context.fetch(descriptor)
        var latest: [String: Version] = [:]
        var migrated: [String: Set<Data>] = [:]
        for record in records {
            let version = Version(id: record.id, generation: record.generation, revision: record.revision, payload: record.payload)
            if latest[record.key]?.precedes(version) != false {
                latest[record.key] = version
            }
            if record.revision == 0, let payload = record.payload {
                migrated[record.key, default: []].insert(payload)
            }
        }
        return (records, Transaction(latest: latest, migrated: migrated))
    }

    func transaction<T>(in domain: Domain, keys: [String]? = nil, context suppliedContext: ModelContext? = nil,
                        save: Bool = true, _ edit: (inout Transaction) throws -> T) throws -> T {
        let context = suppliedContext ?? ModelContext(container)
        let (records, initial) = try snapshot(in: domain, keys: keys, context: context)
        var transaction = initial
        let name = domain.rawValue
        let result = try edit(&transaction)
        for (key, versions) in transaction.pending {
            for entry in versions {
                if entry.payload != nil, transaction.latest[key]?.payload == nil { continue }
                context.insert(AnchorContinuityRecord(
                    id: entry.id, domain: name, key: key, generation: entry.generation, revision: entry.revision, payload: entry.payload
                ))
            }
        }
        // Retain the removal marker, and remove any older encrypted content.
        // This also catches old copies delivered after the removal was applied.
        for record in records where record.payload != nil && transaction.latest[record.key]?.payload == nil {
            context.delete(record)
        }
        if save, context.hasChanges { try context.save() }
        return result
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
}

/// Private planner settings are versioned independently so edits to one
/// control cannot overwrite edits to another control on a different device.
public enum PlannerContinuityPreferences {
    public enum Setting: String, CaseIterable {
        case timetableHourHeight, timetableGridMinutes, plannerReminderLeadMinutes
    }

    public static var descriptor: FetchDescriptor<AnchorContinuityRecord> {
        let domain = AnchorContinuityRecords.Domain.preferences.rawValue
        return FetchDescriptor(predicate: #Predicate { $0.domain == domain })
    }

    public static func value(_ setting: Setting, in records: [AnchorContinuityRecord]) -> Double? {
        let latest = records.lazy.filter { $0.key == setting.rawValue }.map {
            AnchorContinuityRecords.Version(id: $0.id, generation: $0.generation, revision: $0.revision, payload: $0.payload)
        }.max { $0.precedes($1) }
        return latest?.payload.flatMap { try? JSONDecoder().decode(Double.self, from: $0) }
    }

    public static func set(_ value: Double, for setting: Setting, in container: ModelContainer) throws {
        try AnchorContinuityRecords(container: container).transaction(in: .preferences) {
            $0.put(try AnchorContinuityRecords.encode(value), for: setting.rawValue)
        }
    }

    public static func importLegacy(_ values: [Setting: Double], into container: ModelContainer) throws {
        let payloads = try Dictionary(uniqueKeysWithValues: values.map {
            ($0.key.rawValue, try AnchorContinuityRecords.encode($0.value))
        })
        try AnchorContinuityRecords(container: container).transaction(in: .preferences) {
            $0.importLegacy(payloads)
        }
    }
}
