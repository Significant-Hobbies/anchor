import Foundation
import Testing

@testable import AnchorCore

@Suite("Anchor hosted startup authority fencing")
@MainActor
struct AnchorHostedStartupGateTests {
    @Test func existingFenceWinsAndUnavailableNeverBecomesDirect() async {
        var probed = false
        let local = await AnchorHostedStartupGate.decide(
            localFenceExists: { true },
            probe: {
                probed = true
                return .direct
            })
        #expect(local == .hosted)
        #expect(!probed)
        #expect(
            await AnchorHostedStartupGate.decide(localFenceExists: { false }, probe: { .unavailable }) == .unavailable)
        var appeared = false
        let racing = await AnchorHostedStartupGate.decide(
            localFenceExists: { appeared },
            probe: {
                appeared = true
                return .direct
            })
        #expect(racing == .hosted)
    }

    @Test func localResumeRequiresVerifiedAccountDeviceAndEpoch() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "authority.json")
        let owner = String(repeating: "a", count: 64)
        let device = String(repeating: "b", count: 64)
        let epoch = UUID().uuidString.lowercased()
        typealias Gate = AnchorHostedStartupGate
        try Gate.persistMigrationIntent(ownerFingerprint: owner, epoch: epoch, at: file)
        #expect(Gate.verifiedReplica(token: "same", at: file) == nil)
        #expect(throws: CocoaError.self) {
            try Gate.rememberVerifiedReplica(owner: owner, epoch: "stale", device: device, token: "same", at: file)
        }
        try Gate.rememberVerifiedReplica(owner: owner, epoch: epoch, device: device, token: "same", at: file)
        #expect(Gate.verifiedReplica(token: nil, at: file) == nil)
        #expect(Gate.verifiedReplica(token: "different", at: file) == nil)
        let match = try #require(Gate.verifiedReplica(token: "same", at: file))
        #expect(match.owner == owner && match.device == device && match.epoch == epoch)
    }

    @Test func migrationIntentCanOnlyClearForExactVerifiedOwnerAndEpoch() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "authority.json")
        let owner = String(repeating: "a", count: 64)
        let epoch = UUID().uuidString.lowercased()
        try AnchorHostedStartupGate.persistMigrationIntent(ownerFingerprint: owner, epoch: epoch, at: url)
        try AnchorHostedStartupGate.persistMigrationIntent(ownerFingerprint: owner, epoch: epoch, at: url)
        #expect(try AnchorHostedStartupGate.localEpoch(ownerFingerprint: owner, at: url) == epoch)
        #expect(throws: CocoaError.self) {
            try AnchorHostedStartupGate.localEpoch(ownerFingerprint: String(repeating: "b", count: 64), at: url)
        }
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(throws: CocoaError.self) {
            try AnchorHostedStartupGate.clearAfterVerifiedPreactivationAbort(
                ownerFingerprint: owner, epoch: UUID().uuidString.lowercased(), at: url)
        }
        #expect(FileManager.default.fileExists(atPath: url.path))
        try AnchorHostedStartupGate.clearAfterVerifiedPreactivationAbort(ownerFingerprint: owner, epoch: epoch, at: url)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
