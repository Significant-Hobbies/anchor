import CloudKit
import CryptoKit
import Foundation
import PersonalSyncKit

enum AnchorHostedAppleOwner {
    static func fingerprint() async throws -> String {
        let container = CKContainer(identifier: AnchorStore.cloudKitIdentifier)
        switch try await container.accountStatus() {
        case .available: break
        case .couldNotDetermine, .temporarilyUnavailable: throw HostedJournalError.serviceUnavailable
        default: throw HostedJournalError.accountMismatch
        }
        let owner = try await container.userRecordID()
        try Task.checkCancellation()
        return SHA256.hash(data: Data(owner.recordName.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Exactly the shared encrypted annotation envelope used by every native
/// replica, including a timer-only Watch. Record names never encode a note.
struct AnchorPrivateAnnotationRevision: Codable, Equatable, Sendable {
    let key: String
    let id: UUID
    let modifiedAt: Date
    let payload: Data?
    var name: String {
        SHA256.hash(data: Data("anchor-private-annotation-v1\n\(id.uuidString.lowercased())".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}

struct AnchorPrivateDistractionPayload: Codable {
    let current: LocalDistractionNotes.Content
    let legacyAlternates: [LocalDistractionNotes.Content]
    let editionID: UUID?
    let priorEditionIDs: [UUID]?
    let isContinuityCopy: Bool?

    init(_ record: LocalDistractionNotes.Record) {
        current = record.current
        legacyAlternates = record.legacyAlternates
        editionID = record.editionID
        priorEditionIDs = record.priorEditionIDs?.sorted { $0.uuidString < $1.uuidString }
        isContinuityCopy = record.isContinuityCopy
    }
    var record: LocalDistractionNotes.Record {
        .init(current: current, legacyAlternates: legacyAlternates, editionID: editionID,
              priorEditionIDs: priorEditionIDs.map(Set.init), isContinuityCopy: isContinuityCopy)
    }
}

/// Keep encrypted operations bound to the exact current owner. No Hub or
/// hosted transport is attached to this private CloudKit database.
struct AnchorOwnerBoundPrivateTransport: MirrorTransport {
    let base: CloudKitMirrorTransport
    let ownerFingerprint: String
    var id: String { base.id }

    func availability() async -> MirrorAvailability {
        do {
            try await validateSynchronization()
            return await base.availability()
        } catch { return .unavailable("Verify your Apple account") }
    }
    func beginSynchronization() async throws -> any MirrorTransport {
        try await validateSynchronization()
        return self
    }
    func validateSynchronization() async throws {
        guard try await AnchorHostedAppleOwner.fingerprint() == ownerFingerprint else {
            throw HostedJournalError.accountMismatch
        }
        try Task.checkCancellation()
    }
    func push(_ records: [MirrorRecord]) async throws {
        try await validateSynchronization()
        try await base.push(records)
        try await validateSynchronization()
    }
    func pull(since token: Data?) async throws -> MirrorPullPage {
        try await validateSynchronization()
        let page = try await base.pull(since: token)
        try await validateSynchronization()
        return page
    }
}

enum AnchorPrivateAnnotationDelivery {
    /// Watch only emits confirmed private capture editions. It never pulls
    /// unrelated notes or writes the old native journal's CloudKit zone.
    static func push(_ revision: AnchorPrivateAnnotationRevision, owner: String) async throws {
        let transport = AnchorOwnerBoundPrivateTransport(base: CloudKitMirrorTransport(
            containerIdentifier: AnchorStore.cloudKitIdentifier, zoneName: "AnchorPrivateAnnotations-v1",
            recordType: "AnchorPrivateAnnotation", payloadProtection: .encrypted, appendOnly: { _ in true }),
            ownerFingerprint: owner)
        try await transport.push([MirrorRecord(name: revision.name, modifiedAt: revision.modifiedAt,
            payload: try AnchorContinuityRecords.encode(revision), appendOnly: true)])
    }
}
