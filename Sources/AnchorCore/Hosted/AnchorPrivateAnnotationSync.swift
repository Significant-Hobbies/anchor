#if !os(watchOS)
import CloudKit
import Foundation
import PersonalSyncKit

/// Keep the encrypted private transport bound to the Apple account verified
/// for this local hosted replica. Never configure a Hub/hosted transport here.
private struct AnchorOwnerBoundPrivateTransport: MirrorTransport {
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
        guard try await AnchorHostedNativeWorkspace.appleOwnerFingerprint() == ownerFingerprint else {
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

@MainActor
final class AnchorPrivateAnnotationSync {
    private let annotations: AnchorPrivateAnnotations
    private let runtime: MirrorRuntime
    private let ownerFingerprint: String

    init(annotations: AnchorPrivateAnnotations, ownerFingerprint: String, bookkeepingURL: URL) {
        self.annotations = annotations
        self.ownerFingerprint = ownerFingerprint
        let cloud = CloudKitMirrorTransport(
            containerIdentifier: AnchorStore.cloudKitIdentifier, zoneName: "AnchorPrivateAnnotations-v1",
            recordType: "AnchorPrivateAnnotation", payloadProtection: .encrypted, appendOnly: { _ in true })
        runtime = MirrorRuntime(
            transports: [AnchorOwnerBoundPrivateTransport(base: cloud, ownerFingerprint: ownerFingerprint)],
            store: MirrorBookkeepingStore(fileURL: bookkeepingURL))
    }

    /// Bootstrap first imports known private epochs and never interprets a
    /// brand-new replica's empty notes as deletion of existing iCloud notes.
    func sync(captureLocalEdits: Bool) async throws {
        guard try await AnchorHostedNativeWorkspace.appleOwnerFingerprint() == ownerFingerprint else {
            throw HostedJournalError.accountMismatch
        }
        try await runtime.bindOwner(ownerFingerprint)
        let revisions = captureLocalEdits ? try annotations.captureEdits() : try annotations.revisions()
        let captured = try annotations.capture()
        let records = try revisions.map { revision in
            MirrorRecord(
                name: revision.name, modifiedAt: revision.modifiedAt,
                payload: try AnchorContinuityRecords.encode(revision), appendOnly: true)
        }
        let outcome = try await runtime.synchronize(
            records: { records },
            validateLocalSnapshot: { [weak self] _ in
                guard let self else { throw CancellationError() }
                try await self.validate(captured: captured)
            },
            apply: { [weak self] incoming in
                guard let self else { throw CancellationError() }
                try await self.importRevisions(incoming, captured: captured)
            })
        guard outcome.isComplete else { throw HostedJournalError.serviceUnavailable }
        try await validate(captured: captured)
        // No incoming changes is also a completed private bootstrap. Apply
        // retained local source annotations in the same owner-bound replica.
        try annotations.applyLatest()
    }

    private func validate(captured: [String: Data]) async throws {
        guard try await AnchorHostedNativeWorkspace.appleOwnerFingerprint() == ownerFingerprint else {
            throw HostedJournalError.accountMismatch
        }
        guard try annotations.capture() == captured else { throw AnchorHostedReplicaLedger.LedgerError.pendingRequest }
        try Task.checkCancellation()
    }
    private func importRevisions(_ incoming: [MirrorRecord], captured: [String: Data]) async throws {
        try await validate(captured: captured)
        let revisions = try incoming.map { record -> AnchorPrivateAnnotations.Revision in
            guard record.appendOnly, record.hubOwnerID == nil, let bytes = record.payload else {
                throw AnchorHostedProjection.Error.invalidSource
            }
            let revision = try JSONDecoder().decode(AnchorPrivateAnnotations.Revision.self, from: bytes)
            guard revision.name == record.name, abs(revision.modifiedAt.timeIntervalSince(record.modifiedAt)) < 0.001
            else { throw AnchorHostedProjection.Error.invalidSource }
            return revision
        }
        try annotations.retain(revisions)
        // Apply only after all private remote winners have been persisted;
        // the mirror snapshot validator stays stable throughout this pass.
    }
}
#endif
