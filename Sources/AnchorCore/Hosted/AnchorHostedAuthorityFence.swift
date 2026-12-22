#if !os(watchOS)
import CloudKit
import Foundation

/// Account-scoped, empty CloudKit zone. Installed devices must inspect this
/// before opening an ordinary writable iCloud store. Presence fences source
/// writes even if the device has no hosted identity or lost its local state.
/// An unavailable account is unknown, never proof that the fence is absent.
struct AnchorHostedAuthorityFence {
    enum FenceError: Swift.Error { case wrongOwner, invalidMarker }
    private let container = CKContainer(identifier: AnchorStore.cloudKitIdentifier)
    private let zoneID = CKRecordZone.ID(
        zoneName: AnchorHostedStartupGate.zoneName, ownerName: CKCurrentUserDefaultName)

    private func verify(_ expectedOwnerFingerprint: String) async throws {
        try Task.checkCancellation()
        guard try await container.accountStatus() == .available else { throw FenceError.wrongOwner }
        let record = try await container.userRecordID()
        guard AnchorHostedProjection.digest(Data(record.recordName.utf8)) == expectedOwnerFingerprint else {
            throw FenceError.wrongOwner
        }
        try Task.checkCancellation()
    }

    func exists(ownerFingerprint: String) async throws -> Bool {
        try await verify(ownerFingerprint)
        let exists: Bool
        do {
            _ = try await container.privateCloudDatabase.recordZone(for: zoneID)
            exists = true
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem { exists = false }
        try await verify(ownerFingerprint)
        return exists
    }

    /// Persist local migration intent before this network request. Only an
    /// exact readback after account revalidation confirms the marker exists.
    func create(ownerFingerprint: String) async throws {
        if !(try await exists(ownerFingerprint: ownerFingerprint)) {
            _ = try await container.privateCloudDatabase.save(CKRecordZone(zoneID: zoneID))
        }
        guard try await exists(ownerFingerprint: ownerFingerprint) else { throw FenceError.invalidMarker }
    }

    /// The caller verifies signed hosted cancellation of the preactivation
    /// staging authority, source preservation and no possible active epoch.
    /// A nonempty marker zone is unexpected; never delete any of its records.
    func removeAfterVerifiedPreactivationAbort(ownerFingerprint: String) async throws {
        guard try await exists(ownerFingerprint: ownerFingerprint) else { return }
        let database = container.privateCloudDatabase
        var token: CKServerChangeToken?
        repeat {
            try Task.checkCancellation()
            let page = try await database.recordZoneChanges(inZoneWith: zoneID, since: token)
            guard page.modificationResultsByID.isEmpty, page.deletions.isEmpty else { throw FenceError.invalidMarker }
            token = page.changeToken
            if !page.moreComing { break }
        } while true
        try await verify(ownerFingerprint)
        _ = try await database.deleteRecordZone(withID: zoneID)
        guard !(try await exists(ownerFingerprint: ownerFingerprint)) else { throw FenceError.invalidMarker }
    }
}
#endif
