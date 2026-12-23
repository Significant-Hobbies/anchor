#if !os(watchOS)
import Foundation
import SwiftData

/// The hosted ledger can preserve a native user's decision to remove a row
/// without transmitting a provider event key or calendar identity.
@MainActor enum AnchorHostedOccurrenceExclusions {
    struct SourceMarker: Codable, Hashable {
        let eventKey: String
        let blockIDs: [String]
    }

    static func sourceMarkers(context: ModelContext) throws -> [SourceMarker] {
        try context.fetch(FetchDescriptor<RemovedCalendarOccurrence>()).map {
            SourceMarker(eventKey: $0.eventKey, blockIDs: $0.removedBlockIDs.sorted())
        }.sorted {
            ($0.eventKey, $0.blockIDs.joined(separator: ",")) < ($1.eventKey, $1.blockIDs.joined(separator: ","))
        }
    }

    static func privateProviderMarkers(context: ModelContext) throws -> [SourceMarker] {
        try context.fetch(FetchDescriptor<RemovedCalendarOccurrence>()).compactMap { marker in
            guard !marker.eventKey.hasPrefix("routine:"), !marker.eventKey.hasPrefix("plan:") else { return nil }
            guard !marker.eventKey.isEmpty, marker.removedBlockIDs.allSatisfy({ UUID(uuidString: $0) != nil }) else {
                throw AnchorHostedProjection.Error.invalidSource
            }
            // Keep exact native array bytes/order in the private annotation.
            return SourceMarker(eventKey: marker.eventKey, blockIDs: marker.removedBlockIDs)
        }
    }

    static func markerKey(_ marker: SourceMarker) throws -> String {
        // This key exists only inside the encrypted annotation envelope.
        "calendarRemoval/" + AnchorHostedProjection.digest(try AnchorContinuityRecords.encode(marker))
    }

    static func applyPrivateProviderMarkers(_ markers: [SourceMarker], context: ModelContext) throws {
        var known = Set(try privateProviderMarkers(context: context))
        for marker in markers {
            guard !marker.eventKey.isEmpty, !marker.eventKey.hasPrefix("routine:"), !marker.eventKey.hasPrefix("plan:"),
                  marker.blockIDs.allSatisfy({ UUID(uuidString: $0) != nil }) else {
                throw AnchorHostedProjection.Error.invalidSource
            }
            if known.insert(marker).inserted {
                let row = RemovedCalendarOccurrence(eventKey: marker.eventKey)
                row.removedBlockIDs = marker.blockIDs
                context.insert(row)
            }
        }
    }

    static func projection(context: ModelContext) throws -> [AnchorHostedRecord] {
        var result: [AnchorHostedRecord] = []
        var exclusions: [String: Set<String>] = [:]
        var blocks = Set<String>()
        for marker in try sourceMarkers(context: context) {
            let ids = try Set(
                marker.blockIDs.map { value in
                    guard let id = UUID(uuidString: value) else { throw AnchorHostedProjection.Error.invalidSource }
                    return id.uuidString.lowercased()
                })
            blocks.formUnion(ids)
            if marker.eventKey.hasPrefix("routine:") {
                let parts = marker.eventKey.split(separator: ":")
                guard parts.count == 3, let template = UUID(uuidString: String(parts[1])) else {
                    throw AnchorHostedProjection.Error.invalidSource
                }
                let day = try AnchorHostedProjection.day(String(parts[2]))
                let key = template.uuidString.lowercased() + "/" + day
                exclusions[key, default: []].formUnion(ids)
            } else if marker.eventKey.hasPrefix("plan:") {
                guard let id = UUID(uuidString: String(marker.eventKey.dropFirst(5))) else {
                    throw AnchorHostedProjection.Error.invalidSource
                }
                blocks.insert(id.uuidString.lowercased())
            }
            // All remaining keys identify private external occurrences.
            // Only their independently generated native block IDs leave the
            // source; the raw markers remain in the local recovery draft.
        }
        for id in blocks.sorted() { result.append(try .init(kind: "planRemoval", id: id, fields: ["blockID": id])) }
        for (key, ids) in exclusions {
            guard ids.count <= 500 else { throw AnchorHostedProjection.Error.tooManyRecords }
            let parts = key.split(separator: "/")
            result.append(
                try .init(
                    kind: "routineOccurrenceExclusion", id: key,
                    fields: ["templateID": String(parts[0]), "day": String(parts[1]), "removedBlockIDs": ids.sorted()]))
        }
        return result
    }

    static func apply(kind: String, records: [AnchorHostedVersionedRecord], context: ModelContext) throws {
        let markers = try context.fetch(FetchDescriptor<RemovedCalendarOccurrence>())
        var known = Dictionary(grouping: markers, by: \.eventKey)
        for record in records {
            // Suppression is permanent for the original occurrence; a
            // tombstone cannot restore a previously removed native row.
            guard let payload = record.payload,
                let fields = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
            else { throw AnchorHostedProjection.Error.invalidSource }
            let key: String
            let ids: [UUID]
            switch kind {
            case "planRemoval":
                guard fields["blockID"] as? String == record.id, let id = UUID(uuidString: record.id) else {
                    throw AnchorHostedProjection.Error.invalidSource
                }
                key = "plan:" + id.uuidString
                ids = [id]
            case "routineOccurrenceExclusion":
                guard let templateID = fields["templateID"] as? String, let template = UUID(uuidString: templateID),
                    let day = fields["day"] as? String, let nativeDay = AnchorNativeRecords.nativeDayKey(day),
                    record.id == templateID + "/" + day, let values = fields["removedBlockIDs"] as? [String]
                else { throw AnchorHostedProjection.Error.invalidSource }
                key = "routine:" + template.uuidString + ":" + nativeDay
                ids = try values.map { value in
                    guard let id = UUID(uuidString: value) else { throw AnchorHostedProjection.Error.invalidSource }
                    return id
                }
            default: throw AnchorHostedProjection.Error.invalidSource
            }
            let prior = known[key] ?? []
            let seen = Set(prior.flatMap(\.removedBlockIDs))
            let added = ids.filter { !seen.contains($0.uuidString) }
            if prior.isEmpty || !added.isEmpty {
                let marker = RemovedCalendarOccurrence(eventKey: key, blockIDs: added)
                context.insert(marker)
                known[key, default: []].append(marker)
            }
        }
    }
}
#endif
