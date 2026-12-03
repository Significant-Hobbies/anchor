import Foundation
import SwiftData

/// Individual edits are immutable. Two devices can submit edits based on the
/// same revision, and both will resolve the resulting records in the same order.
@Model
final class AnchorContinuityRecord {
    var id: UUID = UUID()
    var domain: String = ""
    var key: String = ""
    var revision: Int64 = 0
    @Attribute(.allowsCloudEncryption) var payload: Data?

    init(id: UUID, domain: String, key: String, revision: Int64, payload: Data?) {
        self.id = id
        self.domain = domain
        self.key = key
        self.revision = revision
        self.payload = payload
    }
}

struct AnchorContinuityRecords {
    enum Domain: String {
        case checklist, actuals, checkIns
    }

    struct Version {
        var id = UUID()
        let revision: Int64
        let payload: Data?

        func precedes(_ other: Version) -> Bool {
            (revision, id.uuidString) < (other.revision, other.id.uuidString)
        }
    }

    struct Transaction {
        fileprivate var latest: [String: Version]
        fileprivate var pending: [String: Version] = [:]

        var payloads: [String: Data] { latest.compactMapValues(\.payload) }

        mutating func importLegacy(_ payloads: [String: Data]) {
            for (key, payload) in payloads where latest[key] == nil {
                set(.init(revision: 0, payload: payload), for: key)
            }
        }

        mutating func put(_ payload: Data?, for key: String) {
            guard latest[key]?.payload != payload else { return }
            let revision = (latest[key]?.revision ?? 0) + 1
            set(.init(revision: revision, payload: payload), for: key)
        }

        private mutating func set(_ version: Version, for key: String) {
            latest[key] = version
            pending[key] = version
        }
    }

    let container: ModelContainer

    func transaction<T>(in domain: Domain, _ edit: (inout Transaction) throws -> T) throws -> T {
        let context = ModelContext(container)
        let name = domain.rawValue
        let descriptor = FetchDescriptor<AnchorContinuityRecord>(
            predicate: #Predicate { $0.domain == name }
        )
        var latest: [String: Version] = [:]
        for record in try context.fetch(descriptor) {
            let version = Version(id: record.id, revision: record.revision, payload: record.payload)
            if latest[record.key]?.precedes(version) != false {
                latest[record.key] = version
            }
        }
        var transaction = Transaction(latest: latest)
        let result = try edit(&transaction)
        for (key, entry) in transaction.pending {
            context.insert(AnchorContinuityRecord(
                id: entry.id, domain: name, key: key, revision: entry.revision, payload: entry.payload
            ))
        }
        if context.hasChanges { try context.save() }
        return result
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
}
