import CloudKit
import Foundation

/// A local migration fence plus the owner-scoped empty CloudKit marker. A
/// fresh device without credentials still detects a hosted authority before
/// opening the ordinary writable SwiftData mirror. Unavailable is fail-closed.
public enum AnchorHostedStartupGate {
    public enum Decision: Sendable, Equatable { case direct, hosted, unavailable }
    static let zoneName = "AnchorHostedAuthority-v1"

    private static var localFenceURL: URL {
        AnchorStore.storeURL().deletingLastPathComponent().appending(path: "anchor-hosted-authority-fence.json")
    }
    private struct LocalFence: Codable {
        let ownerFingerprint: String
        let epoch: String?
        var accountTokenHash: String?
        var deviceID: String?
    }

    #if !os(watchOS)
    // An opaque, device-local Apple identity is available without a CloudKit
    // round trip on machines with iCloud Drive. Absence never proves identity.
    static func accountTokenHash() -> String? {
        guard let token = FileManager.default.ubiquityIdentityToken,
              let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
        else { return nil }
        return AnchorHostedProjection.digest(data)
    }

    static func rememberVerifiedReplica(owner: String, epoch: String, device: String,
                                        token: String, at file: URL? = nil) throws {
        let url = file ?? localFenceURL
        guard try localEpoch(ownerFingerprint: owner, at: url) == epoch,
              device.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil, !token.isEmpty
        else { throw CocoaError(.fileWriteNoPermission) }
        var fence = try JSONDecoder().decode(LocalFence.self, from: Data(contentsOf: url))
        guard fence.ownerFingerprint == owner, fence.epoch == epoch else { throw CocoaError(.fileWriteNoPermission) }
        if fence.accountTokenHash == token && fence.deviceID == device { return }
        fence.accountTokenHash = token
        fence.deviceID = device
        try write(fence, to: url)
    }

    static func verifiedReplica(token: String?, at file: URL? = nil) -> (owner: String, epoch: String, device: String)? {
        let url = file ?? localFenceURL
        guard let token, !token.isEmpty, let data = try? Data(contentsOf: url),
              let fence = try? JSONDecoder().decode(LocalFence.self, from: data),
              fence.accountTokenHash == token, let device = fence.deviceID,
              device.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
              fence.ownerFingerprint.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
              let epoch = try? localEpoch(ownerFingerprint: fence.ownerFingerprint, at: url), epoch == fence.epoch
        else { return nil }
        return (fence.ownerFingerprint, epoch, device)
    }
    #endif

    static func localEpoch(ownerFingerprint: String, at file: URL? = nil) throws -> String? {
        let url = file ?? localFenceURL
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let fence = try JSONDecoder().decode(LocalFence.self, from: Data(contentsOf: url))
        guard fence.ownerFingerprint == ownerFingerprint else { throw CocoaError(.fileReadNoPermission) }
        guard let epoch = fence.epoch else { return nil }
        guard UUID(uuidString: epoch)?.uuidString.lowercased() == epoch else { throw CocoaError(.fileReadCorruptFile) }
        return epoch
    }

    static func persistPreparation(ownerFingerprint: String, at file: URL? = nil) throws {
        let url = file ?? localFenceURL
        guard ownerFingerprint.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        if FileManager.default.fileExists(atPath: url.path) {
            let prior = try JSONDecoder().decode(LocalFence.self, from: Data(contentsOf: url))
            guard prior.ownerFingerprint == ownerFingerprint else { throw CocoaError(.fileWriteNoPermission) }
            return
        }
        try write(LocalFence(ownerFingerprint: ownerFingerprint, epoch: nil), to: url)
    }

    /// Call before asking the source world to quiesce or sending any mutation
    /// that could freeze/activate authority. This marker survives a crash.
    static func persistMigrationIntent(ownerFingerprint: String, epoch: String, at file: URL? = nil) throws {
        let localFenceURL = file ?? self.localFenceURL
        guard ownerFingerprint.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
            UUID(uuidString: epoch)?.uuidString.lowercased() == epoch
        else { throw CocoaError(.fileWriteInvalidFileName) }
        if FileManager.default.fileExists(atPath: localFenceURL.path) {
            let prior = try JSONDecoder().decode(LocalFence.self, from: Data(contentsOf: localFenceURL))
            guard prior.ownerFingerprint == ownerFingerprint, prior.epoch == nil || prior.epoch == epoch else {
                throw CocoaError(.fileWriteFileExists)
            }
            if prior.epoch == epoch { return }
        }
        try write(LocalFence(ownerFingerprint: ownerFingerprint, epoch: epoch), to: localFenceURL)
    }

    private static func write(_ value: LocalFence, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// The caller first verifies signed preactivation cancellation and marker
    /// deletion. An active or unknown authority never removes local fencing.
    static func clearAfterVerifiedPreactivationAbort(ownerFingerprint: String, epoch: String, at file: URL? = nil)
        throws
    {
        let localFenceURL = file ?? self.localFenceURL
        guard FileManager.default.fileExists(atPath: localFenceURL.path) else { return }
        let prior = try JSONDecoder().decode(LocalFence.self, from: Data(contentsOf: localFenceURL))
        guard prior.ownerFingerprint == ownerFingerprint, prior.epoch == epoch else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try FileManager.default.removeItem(at: localFenceURL)
    }

    @MainActor static func decide(localFenceExists: () -> Bool, probe: () async -> Decision) async -> Decision {
        if localFenceExists() { return .hosted }
        let decision = await probe()
        if Task.isCancelled { return .unavailable }
        return localFenceExists() ? .hosted : decision
    }

    @MainActor public static func inspectCurrentAccount() async -> Decision {
        await decide(
            localFenceExists: { FileManager.default.fileExists(atPath: localFenceURL.path) }, probe: inspectCloudMarker)
    }

    private static func inspectCloudMarker() async -> Decision {
        let container = CKContainer(identifier: AnchorStore.cloudKitIdentifier)
        let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
        do {
            guard try await container.accountStatus() == .available else { return .unavailable }
            let owner = try await container.userRecordID()
            let result: Decision
            do {
                _ = try await container.privateCloudDatabase.recordZone(for: zoneID)
                result = .hosted
            } catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem {
                result = .direct
            }
            try Task.checkCancellation()
            guard try await container.accountStatus() == .available, try await container.userRecordID() == owner else {
                return .unavailable
            }
            return result
        } catch { return .unavailable }
    }
}
