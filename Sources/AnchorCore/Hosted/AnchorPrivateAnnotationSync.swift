#if !os(watchOS)
import CloudKit
import Foundation
import PersonalSyncKit

@MainActor
final class AnchorPrivateAnnotationSync {
    private let annotations: AnchorPrivateAnnotations
    private let bookkeepingURL: URL
    private let ownerFingerprint: String
    private var lastCheck: ContinuousClock.Instant?
    private var lastLocalFingerprint: String?
    private var lastRevisionCount: Int?

    init(annotations: AnchorPrivateAnnotations, ownerFingerprint: String, bookkeepingURL: URL) {
        self.annotations = annotations
        self.ownerFingerprint = ownerFingerprint
        self.bookkeepingURL = bookkeepingURL
    }

    // Reading the saved planner does not need a private CloudKit transport.
    private lazy var runtime: MirrorRuntime = {
        let cloud = CloudKitMirrorTransport(
            containerIdentifier: AnchorStore.cloudKitIdentifier, zoneName: "AnchorPrivateAnnotations-v1",
            recordType: "AnchorPrivateAnnotation", payloadProtection: .encrypted, appendOnly: { _ in true })
        return MirrorRuntime(
            transports: [AnchorOwnerBoundPrivateTransport(base: cloud, ownerFingerprint: ownerFingerprint)],
            store: MirrorBookkeepingStore(fileURL: bookkeepingURL))
    }()

    /// Healthy hosted status polls run more frequently than the independent
    /// private CloudKit mirror. Local edits or retained editions bypass the
    /// cadence; an unchanged private replica checks again within 15 seconds.
    func needsCheck() throws -> Bool {
        guard let lastCheck, ContinuousClock.now - lastCheck < .seconds(15) else { return true }
        return try localFingerprint() != lastLocalFingerprint || annotations.revisions().count != lastRevisionCount
    }

    private func localFingerprint() throws -> String {
        let values = try annotations.capture()
        let lines = values.keys.sorted().compactMap { key in
            values[key].map { "\(key.utf8.count):\(key):\(AnchorHostedProjection.digest($0))\n" }
        }
        return AnchorHostedProjection.digest(Data(lines.joined().utf8))
    }

    /// Bootstrap first imports known private epochs and never interprets a
    /// brand-new replica's empty notes as deletion of existing iCloud notes.
    func sync(captureLocalEdits: Bool) async throws {
        guard !annotations.container.mainContext.hasChanges else { throw AnchorHostedReplicaLedger.LedgerError.pendingRequest }
        lastCheck = nil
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
        lastLocalFingerprint = try localFingerprint()
        lastRevisionCount = try annotations.revisions().count
        lastCheck = .now
    }

    private func validate(captured: [String: Data]) async throws {
        guard try await AnchorHostedNativeWorkspace.appleOwnerFingerprint() == ownerFingerprint else {
            throw HostedJournalError.accountMismatch
        }
        guard !annotations.container.mainContext.hasChanges, try annotations.capture() == captured else {
            throw AnchorHostedReplicaLedger.LedgerError.pendingRequest
        }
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
