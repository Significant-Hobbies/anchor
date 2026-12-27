#if !os(watchOS)
import CloudKit
import Foundation
import Observation
import OSLog
import PersonalSyncKit
import SwiftData

/// The explicit native consent request is pinned to the revision shown at
/// confirmation. A response from an older or unrelated consent cannot satisfy it.
struct AnchorHostedMcpConsent: Encodable {
    let epoch: String
    let expectedConsentRevision: Int64
    let confirm = true

    init?(authority: HostedJournalAuthority) {
        guard authority.isValid, authority.state == .active, authority.nativeAllowed, !authority.mcpAllowed,
            authority.consentRevision < 9_007_199_254_740_991
        else { return nil }
        epoch = authority.epoch
        expectedConsentRevision = authority.consentRevision
    }

    func accepts(_ receipt: HostedJournalAuthority) -> Bool {
        receipt.isValid && receipt.epoch == epoch && receipt.state == .active && receipt.nativeAllowed
            && receipt.mcpAllowed && receipt.consentRevision == expectedConsentRevision + 1
    }
}

/// Retry only failures that can recover without changing the account, grant,
/// epoch or durable request. Authorization and real CAS rejection stay explicit.
struct AnchorHostedForegroundRetry {
    private(set) var failures = 0
    private(set) var waitingForStorage = false

    // The device-only identity is accessible only while unlocked. A long sleep
    // must not exhaust the network budget or silently authorize the old grant.
    mutating func waitForStorage(ifUnavailable error: any Error) -> Bool {
        guard case .identity(.secureStorageUnavailable) = error as? HostedJournalError else { return false }
        waitingForStorage = true
        return true
    }

    mutating func beginVerification() { waitingForStorage = false }

    // Backoff controls polling frequency, never the lifetime of an open planner.
    var needsVerification: Bool { waitingForStorage || failures > 0 }
    var delay: Duration { waitingForStorage ? .seconds(5) : .seconds([5, 5, 10, 20, 30, 30][min(failures, 5)]) }

    mutating func recordFailure() { failures = min(failures + 1, 5) }
    mutating func reset() { self = Self() }

    static func isTransient(_ error: any Error) -> Bool {
        if let hosted = error as? HostedJournalError {
            switch hosted {
            case .networkUnavailable, .serviceUnavailable, .invalidResponse,
                 .identity(.operationInProgress), .identity(.busy),
                 .identity(.networkUnavailable), .identity(.serviceUnavailable): return true
            case .server(let code, _): return ["busy", "unavailable", "execution_unconfirmed"].contains(code)
            default: return false
            }
        }
        if let cloud = error as? CKError {
            return [.networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy].contains(cloud.code)
        }
        return false
    }
}

/// A signed, owner-bound local replica. The legacy iCloud ModelContainer is
/// never used as this journal's writable store. Startup gating must finish
/// before the ordinary app world is created.
@MainActor @Observable public final class AnchorHostedNativeWorkspace {
    public enum Status: String, Sendable {
        case checking, needsEnrollment, staging, bootstrapping, ready, suspended, directRestored
    }
    private static let log = Logger(subsystem: "com.significanthobbies.anchor", category: "HostedAccess")
    public private(set) var status: Status = .checking {
        didSet {
            if status != .ready { focusPending = false; pendingFocus = nil }
            if status == .ready && oldValue != .ready { Self.log.notice("Planner ready") }
        }
    }
    private var awaitingActivation = false
    public var isReconnecting: Bool {
        status == .suspended && rejectedLocalDraft == nil && (isBusy || awaitingActivation || foregroundRetry.needsVerification)
    }
    public private(set) var message = "Checking hosted Anchor access…"
    public private(set) var isBusy = false
    public private(set) var showsSyncProgress = false
    private var backgroundOperation = false
    public var blocksJournalInteraction: Bool { isBusy && !backgroundOperation }
    public var foregroundPollDelay: Duration { foregroundRetry.delay }
    public private(set) var canActivate = false
    public private(set) var stagedCount = 0
    public private(set) var snapshotCount = 0
    public private(set) var lastSync: Date?
    public private(set) var authority: HostedJournalAuthority?
    public private(set) var container: ModelContainer?
    public private(set) var rejectedLocalDraft: String?
    @ObservationIgnored private let client = HostedJournalClient(product: .anchor)
    @ObservationIgnored private var ledger: AnchorHostedReplicaLedger?
    @ObservationIgnored private var replication: AnchorHostedReplication?
    @ObservationIgnored private var applier: AnchorHostedReplicaApplier?
    @ObservationIgnored private var privateSync: AnchorPrivateAnnotationSync?
    @ObservationIgnored private var ownerFingerprint: String?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var operationTask: Task<Void, Never>?
    @ObservationIgnored private var quarterAttributionCursor = 0
    @ObservationIgnored private var quarterInferenceBasis: String?
    @ObservationIgnored private var quarterSuggestions: [String: GoalLink] = [:]
    @ObservationIgnored private var privateAnnotationsReady = false
    @ObservationIgnored private var refreshingQuarterAttributions = false
    @ObservationIgnored private var waitingForExplicitOperation = false
    private var foregroundRetry = AnchorHostedForegroundRetry()
    @ObservationIgnored private var userRejectionNotice: String?
    private struct RestoreRetryBinding {
        let owner: String
        let deviceID: String?
        var epoch: String?
    }
    @ObservationIgnored private var restoreRetryBinding: RestoreRetryBinding?

    private struct IntegrationLink: Codable, Equatable {
        let blockID: UUID
        let reminderExternalIdentifier: String?
        let reminderLastSyncedAt: Date?
        let externalEventKey: String?
    }
    private struct SourceDraft: Codable {
        let ownerFingerprint: String
        var sourceDeviceID: String
        let sourceURL: URL
        let records: [AnchorHostedRecord]
        let privateRevisions: [AnchorPrivateAnnotations.Revision]
        let integrationLinks: [IntegrationLink]
        var removalMarkers: [AnchorHostedOccurrenceExclusions.SourceMarker]?
    }
    private struct NativeTerminal: Codable { let epoch: String }
    private enum WorkspaceError: Swift.Error { case sourceNotReady, missingDraft, markerMissing, privateSyncIncomplete, previousOperationPending }

    public init() {}

    nonisolated static func appleOwnerFingerprint() async throws -> String {
        try await AnchorHostedAppleOwner.fingerprint()
    }

    private static var root: URL {
        AnchorStore.storeURL().deletingLastPathComponent().appending(
            path: "HostedAnchorReplica", directoryHint: .isDirectory)
    }
    private static func draftURL(_ owner: String) -> URL {
        root.appending(path: owner, directoryHint: .isDirectory).appending(path: "source-draft.json")
    }
    private static func workspaceURL(_ owner: String, epoch: String, deviceID: String) -> URL {
        root.appending(path: owner, directoryHint: .isDirectory).appending(path: epoch, directoryHint: .isDirectory)
            .appending(path: deviceID, directoryHint: .isDirectory)
    }

    /// Capture a committed, quiesced source before the app closes its old
    /// world. The caller must ensure successful source transfers and explicit
    /// quiescence of all other devices. Private source data remains intact.
    public func prepareSourceDraft(
        source: ModelContainer, verifiedDeviceID: String, confirmed: Bool, otherDevicesQuiesced: Bool
    ) async throws {
        guard confirmed, otherDevicesQuiesced,
            verifiedDeviceID.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
            !source.mainContext.hasChanges,
            source.configurations.first?.cloudKitContainerIdentifier == AnchorStore.cloudKitIdentifier,
            let sourceURL = source.configurations.first?.url
        else { throw WorkspaceError.sourceNotReady }
        let owner = try await Self.appleOwnerFingerprint()
        guard !source.mainContext.hasChanges else { throw WorkspaceError.sourceNotReady }
        // Preserve and resolve native legacy continuity data before creating
        // an immutable snapshot. Unreadable content is a migration blocker.
        _ = try DailyChecklistStore(storeURL: sourceURL, container: source).load()
        let actuals = try DayLedgerStore(storeURL: sourceURL, container: source).load()
        let checkIns = try PlannerCheckInStore(storeURL: sourceURL, container: source).load()
        guard !actuals.hasUnreadableFiles, actuals.legacyAlternates.isEmpty, !checkIns.hasUnreadableFiles,
            checkIns.legacyAlternates.isEmpty
        else { throw WorkspaceError.sourceNotReady }
        let sourceProjection = AnchorHostedProjection(container: source, storeURL: sourceURL)
        try sourceProjection.validateMigrationSourceCoverage()
        let projection = try sourceProjection.snapshot()
        let privateValues = try AnchorPrivateAnnotations(container: source).capture(includeQuarterHistory: true)
        let now = Date(timeIntervalSince1970: (Date.now.timeIntervalSince1970 * 1000).rounded() / 1000)
        let revisions = privateValues.map {
            AnchorPrivateAnnotations.Revision(key: $0.key, id: UUID(), modifiedAt: now, payload: $0.value)
        }
        let integrationLinks = try ModelContext(source).fetch(FetchDescriptor<PlanBlock>()).compactMap {
            value -> IntegrationLink? in
            guard value.reminderExternalIdentifier != nil || value.externalEventKey != nil else { return nil }
            return IntegrationLink(
                blockID: value.id, reminderExternalIdentifier: value.reminderExternalIdentifier,
                reminderLastSyncedAt: value.reminderLastSyncedAt, externalEventKey: value.externalEventKey)
        }
        let draft = SourceDraft(
            ownerFingerprint: owner, sourceDeviceID: verifiedDeviceID, sourceURL: sourceURL, records: projection,
            privateRevisions: revisions, integrationLinks: integrationLinks,
            removalMarkers: try AnchorHostedOccurrenceExclusions.sourceMarkers(context: ModelContext(source)))
        guard try await Self.appleOwnerFingerprint() == owner, !source.mainContext.hasChanges else {
            throw WorkspaceError.sourceNotReady
        }
        try Task.checkCancellation()
        // An overlapping iCloud import between captures is a real source
        // change. Never silently stage the older observation.
        guard try AnchorHostedProjection(container: source, storeURL: sourceURL).snapshot() == projection,
            try AnchorPrivateAnnotations(container: source).capture(includeQuarterHistory: true) == privateValues,
            try AnchorHostedOccurrenceExclusions.sourceMarkers(context: ModelContext(source)) == (draft.removalMarkers ?? [])
        else { throw WorkspaceError.sourceNotReady }
        let url = Self.draftURL(owner)
        if FileManager.default.fileExists(atPath: url.path) {
            // A crash before persisting the fence never submitted an
            // enrollment. Keep its prior draft and replace only after the
            // verified owner still has the direct authority.
            guard await AnchorHostedStartupGate.inspectCurrentAccount() == .direct else {
                throw WorkspaceError.sourceNotReady
            }
            let previous = url.deletingLastPathComponent().appending(
                path: "preparation-" + UUID().uuidString.lowercased() + ".json")
            try FileManager.default.moveItem(at: url, to: previous)
        }
        try Self.write(draft, to: url)
        try AnchorHostedStartupGate.persistPreparation(ownerFingerprint: owner)
        ownerFingerprint = owner
        status = .needsEnrollment
        message = "Source preserved. Close the old journal before connecting hosted access."
    }

    /// Call after releasing the old source world, before enrollment or any
    /// operation that could freeze the direct MCP authority.
    public func prepareMarkerAfterSourceClosed() async throws {
        let owner = try await Self.appleOwnerFingerprint()
        guard let draft = try Self.readDraft(owner) else { throw WorkspaceError.missingDraft }
        try verifyClosedSource(draft)
        try await AnchorHostedAuthorityFence().create(ownerFingerprint: owner)
        ownerFingerprint = owner
        status = .needsEnrollment
        message = "Enter the hosted Anchor enrollment code from ChatGPT."
    }

    public func restore() async {
        #if DEBUG
        if ProcessInfo.processInfo.environment["ANCHOR_HOSTED_FIXTURE"] == "1" {
            if ProcessInfo.processInfo.environment["ANCHOR_HOSTED_CONFLICT_FIXTURE"] == "1" {
                container = nil
                status = .suspended
                rejectedLocalDraft = "Synthetic unsynced edit"
                message =
                    "Some local changes could not be synchronized. Keep your draft and reload the current hosted journal."
                return
            }
            if container == nil {
                do {
                    let fixture = try AnchorStore.makeContainer(kind: .inMemory)
                    DemoData.seedIfNeeded(into: fixture.mainContext)
                    if ProcessInfo.processInfo.environment["ANCHOR_HOSTED_REMINDERS_FIXTURE"] == "1" {
                        let linked = PlanBlock(title: "Synthetic linked planner entry",
                            plannedStart: Calendar.current.startOfDay(for: Date()).addingTimeInterval(60), plannedSeconds: 900)
                        linked.id = UUID(uuidString: "f19df8fe-421e-4e97-8c94-5fc76e861cb1")!
                        linked.reminderExternalIdentifier = "sample-completed"
                        fixture.mainContext.insert(linked)
                        try fixture.mainContext.save()
                    }
                    try QuarterGoals.save([QuarterGoal(.learning, outcome: "Synthetic learning outcome", commitment: "Practice weekly")],
                                          in: fixture)
                    try AnchorContinuityRecords(container: fixture).transaction(in: .hostedTimerState) {
                        $0.put(
                            Data(#"{"activeSessionID":null,"planBlockID":null,"capturePending":false}"#.utf8),
                            for: "active")
                    }
                    container = fixture
                    status = .ready
                    message = "Hosted journal is synced."
                    lastSync = Date()
                } catch {
                    status = .suspended
                    message = "Couldn’t load the synthetic hosted journal."
                }
            }
            return
        }
        #endif
        let token = generation
        await operationTask?.value
        guard token == generation, !Task.isCancelled, !isBusy else { return }
        awaitingActivation = false
        if status == .suspended, foregroundRetry.needsVerification, rejectedLocalDraft == nil {
            await runForegroundSync()
        } else {
            await restoreConnection(retry: nil)
        }
    }

    private func restoreConnection(retry: RestoreRetryBinding?) async {
        guard !isBusy else { return }
        if retry == nil {
            foregroundRetry.reset()
            restoreRetryBinding = nil
            userRejectionNotice = nil
        }
        // Never carry any old owner's draft references into a new account proof.
        rejectedLocalDraft = nil
        authority = nil
        privateAnnotationsReady = false
        ledger = nil
        replication = nil
        applier = nil
        privateSync = nil
        ownerFingerprint = nil
        container = nil
        await perform(recoverOnTransient: true) { [self] in
            // The account gate has already unlocked this app. Require both a
            // live local enrollment and the OS identity bound by a signed sync.
            // All network operations still require fresh owner and signer proof.
            if let token = AnchorHostedStartupGate.accountTokenHash(),
               let local = AnchorHostedStartupGate.verifiedReplica(token: token),
               retry == nil || retry?.owner == local.owner,
               retry?.epoch == nil || retry?.epoch == local.epoch,
               retry?.deviceID == nil || retry?.deviceID == local.device,
               try await client.localIdentityStatus() == .enrolled,
               AnchorHostedStartupGate.accountTokenHash() == token {
                try Task.checkCancellation()
                let base = Self.workspaceURL(local.owner, epoch: local.epoch, deviceID: local.device)
                if try openLocalReplica(owner: local.owner, epoch: local.epoch, deviceID: local.device, location: .init(base: base)) {
                    restoreRetryBinding = .init(owner: local.owner, deviceID: local.device, epoch: local.epoch)
                    try await synchronizeActive(initial: false)
                    return
                }
            }
            let owner = try await Self.appleOwnerFingerprint()
            guard retry == nil || retry?.owner == owner else { throw HostedJournalError.accountMismatch }
            ownerFingerprint = owner
            // Bind even a first-launch retry to the proven Apple account.
            restoreRetryBinding = retry ?? .init(owner: owner, deviceID: nil, epoch: nil)
            let identity = try await client.localIdentityStatus()
            if retry?.deviceID != nil, identity != .enrolled { throw HostedJournalError.nativeAccessDisabled }
            if identity == .enrolled {
                guard let deviceID = try await client.localDeviceID(), retry?.deviceID == nil || retry?.deviceID == deviceID
                else { throw HostedJournalError.nativeAccessDisabled }
                restoreRetryBinding = .init(owner: owner, deviceID: deviceID, epoch: retry?.epoch)
                // localDeviceID checks the current Apple owner against the enrolled signer.
                // Never wait on the hosted service or migration marker for a complete replica.
                try Task.checkCancellation()
                if let epoch = try AnchorHostedStartupGate.localEpoch(ownerFingerprint: owner),
                   retry?.epoch == nil || retry?.epoch == epoch,
                   try openLocalReplica(owner: owner, epoch: epoch, deviceID: deviceID,
                       location: .init(base: Self.workspaceURL(owner, epoch: epoch, deviceID: deviceID))) {
                    restoreRetryBinding?.epoch = epoch
                    try await synchronizeActive(initial: false)
                    return
                }
            }
            if let draft = try Self.readDraft(owner),
                !(try await AnchorHostedAuthorityFence().exists(ownerFingerprint: owner))
            {
                guard draft.ownerFingerprint == owner else { throw HostedJournalError.accountMismatch }
                try verifyClosedSource(draft)
                // Durable preparation preceded a lost marker acknowledgment.
                // Retry the exact empty marker before accepting enrollment.
                try await AnchorHostedAuthorityFence().create(ownerFingerprint: owner)
            }
            if identity != .enrolled {
                foregroundRetry.beginVerification()
                restoreRetryBinding = nil
            }
            switch identity {
            case .notEnrolled:
                status = .needsEnrollment
                message = "Enter the hosted Anchor enrollment code from ChatGPT."
            case .disabled:
                status = .suspended
                message = "This device's hosted access is disabled. Restore access with a new enrollment."
            case .pendingEnrollment, .enrolled:
                let current = try await client.authority()
                guard retry?.epoch == nil || retry?.epoch == current.epoch else { throw HostedJournalError.nativeAccessDisabled }
                if current.state == .active { restoreRetryBinding?.epoch = current.epoch }
                else { restoreRetryBinding = nil }
                try await open(owner: owner, current: current)
            }
        }
    }

    /// The SDK has verified the start ticket and persisted this device key
    /// before invoking the closure. Invalid tickets never freeze the source.
    /// The closure snapshots and releases the source world, then the verified
    /// marker is created before the signed server finish can prepare authority.
    public func enrollMigratingSource(
        ticket: String, confirmed: Bool, freezeSource: @escaping @MainActor @Sendable (String) async throws -> Void
    ) async -> Bool {
        guard confirmed, !isBusy else { return false }
        var connected = false
        await perform { [self] in
            let owner = try await Self.appleOwnerFingerprint()
            let current = try await client.enroll(
                ticket: ticket, confirmed: true,
                beforeFinish: { [self] deviceID in
                    try await freezeSource(deviceID)
                    try await prepareMarkerAfterSourceClosed()
                })
            try await open(owner: owner, current: current)
            connected = true
        }
        return connected
    }

    public func enroll(ticket: String, confirmed: Bool) async {
        guard confirmed, !isBusy else { return }
        await perform { [self] in
            let owner = try await Self.appleOwnerFingerprint()
            guard try await AnchorHostedAuthorityFence().exists(ownerFingerprint: owner) else {
                throw WorkspaceError.markerMissing
            }
            try AnchorHostedStartupGate.persistPreparation(ownerFingerprint: owner)
            let current = try await client.enroll(ticket: ticket, confirmed: true)
            try await open(owner: owner, current: current)
        }
    }

    /// Called only from explicit native recovery consent. Never discard an
    /// unknown pending enrollment, source draft or hosted authority fence.
    public func clearRetiredDevice(confirmed: Bool) async {
        guard confirmed, !isBusy else { return }
        await perform { [self] in
            try await client.forgetRetiredEnrollment(confirmed: true)
            status = .needsEnrollment
            message = "Enter a fresh hosted Anchor device enrollment code."
        }
    }

    /// Reopen only the selected generation. Never create a new empty store from
    /// a stale ledger, resurrect a rejected draft, or replay a partial feed.
    func openLocalReplica(owner: String, epoch: String, deviceID: String,
                          location: AnchorHostedReplicaLocation) throws -> Bool {
        let root = try location.current()
        let url = root.appending(path: "ledger.json")
        let store = root.appending(path: "replica.store")
        guard FileManager.default.fileExists(atPath: url.path),
              FileManager.default.fileExists(atPath: store.path) else { return false }
        let local = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch,
                                                  deviceID: deviceID, frozenSnapshot: nil)
        guard local.phase == .active, local.bootstrapComplete, local.privateBootstrapComplete,
              local.pendingPage == nil, local.rejectedCommitCode == nil else { return false }
        let applier = try AnchorHostedReplicaApplier(replicaURL: store)
        attach(local, applier: applier, owner: owner,
               privateStore: AnchorPrivateAnnotations(container: applier.container), root: root)
        backgroundOperation = true
        showsSyncProgress = false
        container = applier.container
        status = .ready
        updateFocusDisplay()
        message = "Syncing changes…"
        Self.log.notice("Local planner opened before hosted sync")
        return true
    }

    private func attach(_ local: AnchorHostedReplicaLedger, applier: AnchorHostedReplicaApplier,
                        owner: String, privateStore: AnchorPrivateAnnotations, root: URL) {
        let replication = AnchorHostedReplication(ledger: local, transport: client)
        self.ledger = local
        self.replication = replication
        self.applier = applier
        self.ownerFingerprint = owner
        privateSync = AnchorPrivateAnnotationSync(
            annotations: privateStore, ownerFingerprint: owner,
            bookkeepingURL: root.appending(path: "private-mirror.json"))
    }

    private func open(owner: String, current: HostedJournalAuthority) async throws {
        guard current.isValid, current.nativeAllowed, try await Self.appleOwnerFingerprint() == owner,
            current.state == .active || current.state == .staging
        else { throw HostedJournalError.nativeAccessDisabled }
        try AnchorHostedStartupGate.persistMigrationIntent(ownerFingerprint: owner, epoch: current.epoch)
        guard let deviceID = try await client.localDeviceID() else { throw HostedJournalError.enrollmentRequired }
        var draft = try Self.readDraft(owner)
        if current.state == .staging, var sourceDraft = draft {
            try verifyClosedSource(sourceDraft)
            // A newly authorized replacement key may recover this exact
            // unactivated source. Active replicas never inherit old outboxes
            // or local integration identifiers from a different grant.
            if sourceDraft.sourceDeviceID != deviceID {
                let oldRoot = Self.workspaceURL(owner, epoch: current.epoch, deviceID: sourceDraft.sourceDeviceID)
                let newRoot = Self.workspaceURL(owner, epoch: current.epoch, deviceID: deviceID)
                try AnchorHostedReplicaLedger.recoverStaging(
                    from: oldRoot.appending(path: "ledger.json"), to: newRoot.appending(path: "ledger.json"),
                    ownerFingerprint: owner, epoch: current.epoch, oldDeviceID: sourceDraft.sourceDeviceID,
                    newDeviceID: deviceID)
                sourceDraft.sourceDeviceID = deviceID
                try Self.write(sourceDraft, to: Self.draftURL(owner))
                draft = sourceDraft
            }
        }
        let location = AnchorHostedReplicaLocation(
            base: Self.workspaceURL(owner, epoch: current.epoch, deviceID: deviceID))
        let root = try location.current()
        let ledgerURL = root.appending(path: "ledger.json")
        if current.state == .staging, draft == nil, !FileManager.default.fileExists(atPath: ledgerURL.path) {
            throw WorkspaceError.missingDraft
        }
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let local = try AnchorHostedReplicaLedger(
            url: ledgerURL, ownerFingerprint: owner, epoch: current.epoch, deviceID: deviceID,
            frozenSnapshot: current.state == .staging ? draft?.records : nil)
        let applier = try AnchorHostedReplicaApplier(replicaURL: root.appending(path: "replica.store"))
        let privateStore = AnchorPrivateAnnotations(container: applier.container)
        if let draft { try privateStore.retain(draft.privateRevisions) }
        attach(local, applier: applier, owner: owner, privateStore: privateStore, root: root)
        authority = current
        guard let replication else { throw WorkspaceError.sourceNotReady }
        _ = try await replication.recover()
        if local.rejectedCommitCode != nil {
            try exposeRejectedLocalDraft()
            return
        }
        rejectedLocalDraft = nil
        if current.state == .staging {
            status = .staging
            message = "Ready to stage your preserved planner and history."
            stagedCount = local.stagedCount
            snapshotCount = local.snapshotCount
        } else {
            try await synchronizeActive(initial: true)
        }
    }

    public func stage() async {
        guard !isBusy, status == .staging else { return }
        await perform { [self] in
            guard let replication, let ledger, let privateSync else { throw WorkspaceError.missingDraft }
            while try await replication.stageNext() {
                stagedCount = ledger.stagedCount
                try Task.checkCancellation()
            }
            // The private annotation transport must succeed independently.
            // This records no private notes in the hosted manifest.
            try await privateSync.sync(captureLocalEdits: false)
            canActivate = true
            message = "Source verified. You can activate your hosted journal."
        }
    }

    public func activate(confirmed: Bool) async {
        guard confirmed, canActivate, !isBusy, status == .staging else { return }
        await perform { [self] in
            guard let replication else { throw WorkspaceError.missingDraft }
            try await replication.activate(confirmed: true)
            canActivate = false
            try await synchronizeActive(initial: true)
        }
    }

    public func syncNow() async {
        userRejectionNotice = nil
        if isBusy {
            showsSyncProgress = true
            return
        }
        await runForegroundSync()
    }

    /// One quiet scheduler owns automatic checks and bounded recovery.
    public func checkHostedInForeground() async {
        await runForegroundSync()
    }

    private func runForegroundSync() async {
        #if DEBUG
        if ProcessInfo.processInfo.environment["ANCHOR_HOSTED_FIXTURE"] == "1" { return }
        #endif
        guard !isBusy, !waitingForExplicitOperation else { return }
        let shouldVerify = status == .suspended && foregroundRetry.needsVerification && rejectedLocalDraft == nil
        if shouldVerify, ledger?.phase != .active {
            await restoreConnection(retry: restoreRetryBinding)
            return
        }
        let recovering = shouldVerify && ledger?.phase == .active
        guard status == .ready || status == .bootstrapping || recovering else { return }
        await perform(background: status == .ready, recoverOnTransient: true) { [self] in
            try await synchronizeActive(initial: status != .ready)
        }
        guard !waitingForExplicitOperation, status == .ready else { return }
        await refreshQuarterAttributions()
    }

    /// User commands issued during an automatic pass keep their exact
    /// expected versions and wait for that pass instead of disappearing.
    private func reserveExplicitOperation() async -> Bool {
        guard !waitingForExplicitOperation, !Task.isCancelled, !isBusy || backgroundOperation else { return false }
        waitingForExplicitOperation = true
        if !isBusy { return true }
        let token = generation
        await operationTask?.value
        guard generation == token, status == .ready, !isBusy, !Task.isCancelled else {
            waitingForExplicitOperation = false
            return false
        }
        // Keep the reservation until the caller finishes, including the
        // actor hop from this await. A second automatic pass cannot win it.
        return true
    }

    // Resigning key-window focus cancels SwiftUI's scene task, even if the
    // Mac app is still open. Only suspend() should cancel the in-flight check.
    // Wait for a retiring operation before deciding whether to reopen.
    public func checkPlannerAccess(onActivation: Bool) async {
        let token = generation
        if onActivation && status != .ready { await operationTask?.value }
        guard !Task.isCancelled, generation == token else { return }
        let check = Task { @MainActor in
            guard generation == token, rejectedLocalDraft == nil else { return }
            if onActivation {
                if status != .ready { await restore() }
            } else {
                await checkHostedInForeground()
            }
        }
        await check.value
    }

    public func suspend() {
        awaitingActivation = true
        foregroundRetry.reset()
        restoreRetryBinding = nil
        userRejectionNotice = nil
        privateAnnotationsReady = false
        quarterAttributionCursor = 0
        quarterInferenceBasis = nil
        quarterSuggestions.removeAll()
        generation = UUID()
        operationTask?.cancel()
        status = .suspended
        container = nil
        rejectedLocalDraft = nil
        message = "Hosted journal is paused until this device verifies its Apple account."
    }

    /// CloudKit ownership can change independently of the app's Apple
    /// sign-in credential. Hide the current owner immediately, cancel any
    /// operation, and reopen only after a fresh signed owner verification.
    public func appleAccountChanged(reconnect: Bool) async {
        #if DEBUG
        if ProcessInfo.processInfo.environment["ANCHOR_HOSTED_FIXTURE"] == "1" { return }
        #endif
        let pending = operationTask
        suspend()
        let token = generation
        await pending?.value
        guard reconnect, token == generation, !Task.isCancelled else { return }
        await restore()
    }

    /// A definite concurrent/protected local write was rejected. Keep its
    /// exact ledger and local store for recovery. On explicit user approval,
    /// preserve private annotations in their encrypted iCloud zone, then
    /// select a new local generation and catch up solely from the authority.
    public func recoverRejectedLocalDraft(confirmed: Bool) async {
        guard confirmed, !isBusy, status == .suspended, rejectedLocalDraft != nil else { return }
        await perform { [self] in
            guard let owner = ownerFingerprint, try await Self.appleOwnerFingerprint() == owner, let ledger,
                let pending = ledger.pendingCommit, ledger.rejectedCommitCode != nil, let applier, let privateSync,
                let deviceID = try await client.localDeviceID()
            else { throw HostedJournalError.accountMismatch }
            let current = try await client.authority()
            guard current.state == .active, current.nativeAllowed, current.epoch == ledger.epoch,
                try await Self.appleOwnerFingerprint() == owner
            else { throw HostedJournalError.nativeAccessDisabled }
            let location = AnchorHostedReplicaLocation(
                base: Self.workspaceURL(owner, epoch: current.epoch, deviceID: deviceID))
            let oldRoot = try location.current()
            guard
                applier.container.configurations.first?.url.standardizedFileURL
                    == oldRoot.appending(path: "replica.store").standardizedFileURL
            else { throw WorkspaceError.missingDraft }
            // Preserve local-only content while the exact rejected safe draft
            // still exists. No private data enters the hosted protocol.
            if let note = ledger.appliedPrivateSemanticNote {
                try AnchorPrivateAnnotations(container: applier.container).applySemanticNote(
                    note, reviewVersionStillCurrent: ledger.isCurrentReviewReceipt(for: note))
                try ledger.acceptPrivateNoteApplied(requestID: note.requestID)
            }
            try AnchorPrivateAnnotations(container: applier.container).retainRejectedNotes(
                ledger.rejectedPrivateSemanticNotes)
            try await privateSync.sync(captureLocalEdits: true)
            guard try await Self.appleOwnerFingerprint() == owner, try await client.localDeviceID() == deviceID else {
                throw HostedJournalError.accountMismatch
            }
            let verified = try await client.authority()
            guard verified.state == .active, verified.nativeAllowed, verified.epoch == current.epoch else {
                throw HostedJournalError.nativeAccessDisabled
            }
            try Task.checkCancellation()
            try location.selectFresh(rejectedRequestID: pending.requestId, expectedCurrent: oldRoot)
            rejectedLocalDraft = nil
            // Old generation remains on disk and is never resubmitted.
            try await open(owner: owner, current: verified)
        }
    }

    private func exposeRejectedLocalDraft() throws {
        guard let ledger, ledger.rejectedCommitCode != nil, let pending = ledger.pendingCommit else {
            throw WorkspaceError.missingDraft
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        rejectedLocalDraft = String(decoding: try encoder.encode(pending.mutations), as: UTF8.self)
        container = nil
        status = .suspended
        message = "Some local changes could not be synchronized. Keep your draft and reload the current hosted journal."
    }

    /// An explicit command never replaces an unresolved automatic or user
    /// reservation. Try to settle the earlier operation before sending the
    /// new exact command; report a blocked admission without claiming success.
    private func settleBeforeExplicitSemantic() async throws {
        guard let ledger else { throw WorkspaceError.missingDraft }
        if ledger.pendingSemantic != nil || ledger.pendingCommit != nil || ledger.pendingPage != nil
            || ledger.materializationContinuation != nil || ledger.appliedPrivateSemanticNote != nil {
            do { try await synchronizeActive(initial: false) }
            catch AnchorHostedReplicaLedger.LedgerError.pendingRequest { throw WorkspaceError.previousOperationPending }
        }
        guard ledger.pendingSemantic == nil, ledger.pendingCommit == nil, ledger.pendingPage == nil,
            ledger.materializationContinuation == nil, ledger.appliedPrivateSemanticNote == nil else {
            throw WorkspaceError.previousOperationPending
        }
    }

    static func notSubmittedNotice(after detail: String) -> String {
        let prefix = "This action was not sent."
        return detail.hasPrefix(prefix) ? detail : "\(prefix) \(detail)"
    }

    private func reportUnsubmittedAction(after detail: String) {
        let notice = Self.notSubmittedNotice(after: detail)
        userRejectionNotice = notice
        message = notice
    }

    // A local semantic action always uses the same server-authoritative rules
    // as MCP and then imports its exact committed feed before exposing success.
    @discardableResult public func semantic(
        name: String, arguments: [String: Any], confirmed: Bool, privateNote: String? = nil
    ) async -> Bool {
        guard confirmed, status == .ready else { return false }
        guard await reserveExplicitOperation() else {
            reportUnsubmittedAction(after: status == .ready ? "Anchor is verifying another operation. Try again after sync." : message)
            return false
        }
        defer { waitingForExplicitOperation = false }
        userRejectionNotice = nil
        var applied = false
        var submissionAttempted = false
        await perform(allowRejectedAction: true, background: true, recoverOnTransient: true) { [self] in
            guard let replication else { throw WorkspaceError.missingDraft }
            try await settleBeforeExplicitSemantic()
            var wireArguments = arguments
            if name == "anchor_hosted_execute", let action = arguments["action"] as? String {
                if action == "save_time_log", let privateNote, !privateNote.isEmpty {
                    wireArguments["privateDeletionProtected"] = true
                }
                if [
                    "delete_plan_block", "delete_time_log", "delete_actual_entry", "save_schedule_template",
                    "archive_schedule_template", "reconcile_schedule_template", "delete_schedule_occurrence",
                ].contains(action), arguments["preservePrivate"] as? Bool == true {
                    guard let privateSync else { throw WorkspaceError.missingDraft }
                    // The explicit native action is allowed to remove safe
                    // parents only after the private annotation copy is durable
                    // and its owner-bound encrypted iCloud sync has succeeded.
                    try await privateSync.sync(captureLocalEdits: true)
                    try Task.checkCancellation()
                }
            }
            let receipt: AnchorHostedReplicaLedger.SemanticReceipt
            submissionAttempted = true
            do {
                receipt = try await replication.semantic(
                    name: name, arguments: wireArguments, confirmed: true, privateNote: privateNote)
            } catch AnchorHostedReplicaLedger.LedgerError.pendingRequest {
                submissionAttempted = false
                throw WorkspaceError.previousOperationPending
            }
            applied = true
            try await synchronizeActive(initial: false, through: receipt.sequence)
        }
        if !submissionAttempted { reportUnsubmittedAction(after: message) }
        else if applied, status != .ready { message = "The hosted change was applied. Local synchronization is pending." }
        return applied
    }

    public struct PlannerDayState: Sendable, Equatable {
        public let version: String
        public let completionChecked: Bool
        public let placedBlockID: UUID?
        public let decision: String?
        public let baselineHash: String?
    }
    private struct PlannerDayResponse: Codable {
        let kind: String
        let day: String
        let timeZone: String
        let habit: AnchorHostedVersionedRecord?
        let completion: AnchorHostedVersionedRecord?
        let placedBlock: AnchorHostedVersionedRecord?
        let confirmation: AnchorHostedVersionedRecord?
        let baselineHash: String?
        let version: String
        let sequence: Int64
    }
    /// Day-level optimistic versions cover the related habit/rule/occurrence
    /// or the complete baseline. Obtain the exact signed server observation
    /// instead of inventing a version from a potentially stale local replica.
    public func readPlannerDay(day: String, timeZone: String, habitID: UUID? = nil) async throws -> PlannerDayState {
        #if DEBUG
        if ProcessInfo.processInfo.environment["ANCHOR_HOSTED_FIXTURE"] == "1" {
            throw HostedJournalError.serviceUnavailable
        }
        #endif
        guard status == .ready, await reserveExplicitOperation() else {
            throw HostedJournalError.serviceUnavailable
        }
        defer { waitingForExplicitOperation = false }
        guard let epoch = authority?.epoch else { throw HostedJournalError.serviceUnavailable }
        let token = generation
        var arguments: [String: Any] = ["day": day, "timeZone": timeZone]
        if let habitID { arguments["habitID"] = habitID.uuidString.lowercased() }
        let input = try JSONSerialization.data(
            withJSONObject: ["epoch": epoch, "name": "anchor_hosted_get_planner_day", "arguments": arguments],
            options: [.sortedKeys, .withoutEscapingSlashes])
        let data = try await client.request(.semantic, payload: input, confirmed: true)
        let result = try JSONDecoder().decode(PlannerDayResponse.self, from: data)
        guard generation == token, authority?.epoch == epoch, status == .ready, result.day == day, result.timeZone == timeZone,
            result.version.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
        else { throw HostedJournalError.invalidResponse }
        func fields(_ record: AnchorHostedVersionedRecord) throws -> [String: Any] {
            guard let payload = record.payload,
                let fields = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
            else { throw HostedJournalError.invalidResponse }
            return fields
        }
        if let habitID {
            guard result.kind == "habit", result.habit?.kind == "scheduleTemplate",
                result.habit?.id == habitID.uuidString.lowercased()
            else { throw HostedJournalError.invalidResponse }
            var checked = false
            if let completion = result.completion {
                let info = try fields(completion)
                guard completion.kind == "habitCompletion",
                    info["habitID"] as? String == habitID.uuidString.lowercased(),
                    let value = info["isCompleted"] as? Bool
                else { throw HostedJournalError.invalidResponse }
                checked = value
            }
            var placedID: UUID?
            if let placed = result.placedBlock {
                let info = try fields(placed)
                guard placed.kind == "planBlock", info["templateID"] as? String == habitID.uuidString.lowercased(),
                    let id = UUID(uuidString: placed.id)
                else { throw HostedJournalError.invalidResponse }
                placedID = id
            }
            return .init(
                version: result.version, completionChecked: checked, placedBlockID: placedID, decision: nil,
                baselineHash: nil)
        }
        guard result.kind == "confirmation", let baseline = result.baselineHash,
            baseline.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
        else { throw HostedJournalError.invalidResponse }
        let decision = try result.confirmation.map { record -> String in
            guard record.kind == "dayPlanConfirmation", let value = try fields(record)["decisionRaw"] as? String,
                ["usual", "adjusted", "later"].contains(value)
            else { throw HostedJournalError.invalidResponse }
            return value
        }
        return .init(
            version: result.version, completionChecked: false, placedBlockID: nil, decision: decision,
            baselineHash: baseline)
    }

    public func materializeDay(_ day: String, timeZone: String, confirmed: Bool) async {
        guard confirmed, status == .ready else { return }
        guard await reserveExplicitOperation() else {
            reportUnsubmittedAction(after: status == .ready ? "Anchor is verifying another operation. Try again after sync." : message)
            return
        }
        defer { waitingForExplicitOperation = false }
        userRejectionNotice = nil
        var submissionAttempted = false
        await perform(allowRejectedAction: true, recoverOnTransient: true) { [self] in
            guard let replication else { throw WorkspaceError.missingDraft }
            try await settleBeforeExplicitSemantic()
            submissionAttempted = true
            let receipt = try await replication.semantic(
                name: "anchor_hosted_execute",
                arguments: [
                    "action": "materialize_day", "requestId": UUID().uuidString.lowercased(), "confirm": true,
                    "day": day, "timeZone": timeZone,
                ], confirmed: true)
            try await synchronizeActive(initial: false, through: receipt.sequence)
        }
        if !submissionAttempted { reportUnsubmittedAction(after: message) }
    }

    public func abortMigration(confirmed: Bool) async {
        guard confirmed, !isBusy else { return }
        await perform { [self] in
            let owner = try await Self.appleOwnerFingerprint()
            guard try Self.readDraft(owner) != nil else { throw WorkspaceError.missingDraft }
            var current = try await client.authority()
            guard current.state == .staging || current.state == .cancelled else {
                throw HostedJournalError.invalidResponse
            }
            if current.state == .staging {
                let bytes = try await client.request(
                    .abort, payload: JSONEncoder().encode(NativeTerminal(epoch: current.epoch)), confirmed: true)
                current = try JSONDecoder().decode(HostedJournalAuthority.self, from: bytes)
            }
            guard current.state == .cancelled, try await Self.appleOwnerFingerprint() == owner else {
                throw HostedJournalError.invalidResponse
            }
            try await AnchorHostedAuthorityFence().removeAfterVerifiedPreactivationAbort(ownerFingerprint: owner)
            try AnchorHostedStartupGate.clearAfterVerifiedPreactivationAbort(
                ownerFingerprint: owner, epoch: current.epoch)
            let source = Self.draftURL(owner)
            let archive = source.deletingLastPathComponent().appending(path: "cancelled-" + current.epoch + ".json")
            if FileManager.default.fileExists(atPath: source.path),
                !FileManager.default.fileExists(atPath: archive.path)
            {
                try FileManager.default.moveItem(at: source, to: archive)
            }
            container = nil
            status = .directRestored
            message = "Migration cancelled. Your original private iCloud journal is preserved."
        }
    }

    public func authorizeMcp(expectedEpoch: String, expectedConsentRevision: Int64, confirmed: Bool) async {
        guard confirmed, status == .ready, await reserveExplicitOperation() else { return }
        defer { waitingForExplicitOperation = false }
        guard let authority, let consent = AnchorHostedMcpConsent(authority: authority),
            consent.epoch == expectedEpoch, consent.expectedConsentRevision == expectedConsentRevision,
            let owner = ownerFingerprint
        else { return }
        await perform(allowRejectedAction: true) { [self] in
            let current = try await client.authority()
            guard try await Self.appleOwnerFingerprint() == owner, ownerFingerprint == owner else {
                throw HostedJournalError.accountMismatch
            }
            try Task.checkCancellation()
            guard current.isValid, current.epoch == consent.epoch, current.state == .active, current.nativeAllowed else {
                throw HostedJournalError.nativeAccessDisabled
            }
            self.authority = current
            guard !current.mcpAllowed, current.consentRevision == consent.expectedConsentRevision else {
                message = current.mcpAllowed ? "ChatGPT access is already authorized." : "ChatGPT consent changed. Review it before authorizing again."
                return
            }
            let bytes = try await client.request(.authorizeMcp, payload: JSONEncoder().encode(consent), confirmed: true)
            let receipt = try JSONDecoder().decode(HostedJournalAuthority.self, from: bytes)
            guard consent.accepts(receipt) else { throw HostedJournalError.invalidResponse }
            guard try await Self.appleOwnerFingerprint() == owner, ownerFingerprint == owner else {
                throw HostedJournalError.accountMismatch
            }
            try Task.checkCancellation()
            self.authority = receipt
            message = "ChatGPT access is authorized. Reconnect Anchor in ChatGPT if needed."
        }
    }

    public func revokeDevice(confirmed: Bool) async {
        guard confirmed, await reserveExplicitOperation() else { return }
        defer { waitingForExplicitOperation = false }
        await perform { [self] in
            let current = try await client.authority()
            let bytes = try await client.request(
                .revoke, payload: JSONEncoder().encode(NativeTerminal(epoch: current.epoch)), confirmed: true)
            let revoked = try JSONDecoder().decode(HostedJournalAuthority.self, from: bytes)
            guard revoked.epoch == current.epoch, !revoked.nativeAllowed else {
                throw HostedJournalError.invalidResponse
            }
            try ledger?.suspend()
            container = nil
            status = .suspended
            message = "Hosted access is revoked on this device. Other devices retain their own access."
        }
    }

    public func privateRecoveryItems() async throws -> [AnchorHostedPrivateRecoveryItem] {
        #if DEBUG
        if ProcessInfo.processInfo.environment["ANCHOR_HOSTED_FIXTURE"] == "1" {
            return [
                .init(
                    id: "fixture", title: "Recovered planner note", modifiedAt: Date(),
                    text: "Synthetic private note retained after a planner edit.")
            ]
        }
        #endif
        guard status == .ready, await reserveExplicitOperation() else { throw HostedJournalError.serviceUnavailable }
        defer { waitingForExplicitOperation = false }
        guard let owner = ownerFingerprint, let container, let ledger,
            try await Self.appleOwnerFingerprint() == owner, status == .ready, !isBusy, ownerFingerprint == owner,
            self.container === container
        else { throw HostedJournalError.accountMismatch }
        let annotations = AnchorPrivateAnnotations(container: container)
        // A local rejection can be inspected immediately, before the next
        // encrypted iCloud history transfer.
        try annotations.retainRejectedNotes(ledger.rejectedPrivateSemanticNotes)
        return try annotations.recoveryItems()
    }

    public private(set) var focusPending = false
    public private(set) var pendingFocus: HostedFocusDisplay?
    @ObservationIgnored private var drainingFocus = false

    private func updateFocusDisplay() {
        let queue = status == .ready ? ledger?.focusQueue : nil
        focusPending = queue != nil
        pendingFocus = queue?.display
    }

    /// Publish only after the exact action and its private draft are durable.
    /// The projection survives switching tabs and does not dirty SwiftData.
    @discardableResult
    public func submitFocus(_ action: HostedFocusAction, expected: UUID?, privateNote: String? = nil) -> Bool {
        guard status == .ready, let ledger, let container else { return false }
        do {
            var current: HostedFocusDisplay?
            if ledger.focusQueue == nil {
                let timer = try logicalTimerState()
                guard timer.sessionID == expected else { throw WorkspaceError.missingDraft }
                if let id = timer.sessionID {
                    let query = FetchDescriptor<FocusSession>(predicate: #Predicate { $0.id == id })
                    guard let session = try container.mainContext.fetch(query).first, session.isActive else {
                        throw WorkspaceError.missingDraft
                    }
                    current = .init(id: id, intent: session.intent, account: session.account, capturePending: timer.capturePending)
                }
            }
            try ledger.enqueueFocus(action, current: current, expected: expected, privateNote: privateNote, now: Date())
            updateFocusDisplay()
            scheduleFocusDelivery()
            return true
        } catch {
            message = "Couldn’t save this Focus action. Check the timer and try again."
            return false
        }
    }

    private func scheduleFocusDelivery() {
        guard status == .ready, !drainingFocus, replication != nil, ledger?.focusQueue?.commands.isEmpty == false else { return }
        drainingFocus = true
        let token = generation
        Task { @MainActor [self] in
            defer {
                drainingFocus = false
                updateFocusDisplay()
            }
            while generation == token, status == .ready, !Task.isCancelled,
                  let ledger, let replication, let head = ledger.focusQueue?.commands.first {
                if isBusy || waitingForExplicitOperation {
                    if let task = operationTask { await task.value }
                    else { try? await Task.sleep(for: .milliseconds(30)) }
                    continue
                }
                userRejectionNotice = nil
                await perform(allowRejectedAction: true, background: true, recoverOnTransient: true) { [self] in
                    try await settleBeforeExplicitSemantic()
                    guard generation == token, self.ledger === ledger else { throw CancellationError() }
                    // Chain quick actions from exact receipts without a full
                    // journal refresh between every click.
                    while let queue = ledger.focusQueue, let command = queue.commands.first,
                          ledger.appliedPrivateSemanticNote == nil {
                        try Task.checkCancellation()
                        guard generation == token, self.ledger === ledger else { throw CancellationError() }
                        _ = try await replication.semantic(name: "anchor_hosted_timer_command",
                            arguments: queue.arguments(), confirmed: true, privateNote: command.privateNote)
                    }
                    try await synchronizeActive(initial: false, through: ledger.focusQueue?.sequence ?? 0)
                }
                // A blocked draft or transient error must not spin or replay
                // an ambiguous request. Foreground recovery owns that case.
                if ledger.focusQueue?.commands.first?.requestID == head.requestID { break }
            }
        }
    }

    public struct LogicalTimerState: Equatable {
        public let sessionID: UUID?
        public let capturePending: Bool
    }
    public func logicalTimerState() throws -> LogicalTimerState {
        if focusPending {
            return LogicalTimerState(sessionID: pendingFocus?.id, capturePending: pendingFocus?.capturePending ?? false)
        }
        // This continuity domain is not a SwiftData @Query. Observe completed
        // sync so timer-only changes refresh even without a session-row write.
        _ = lastSync
        guard let container else { throw HostedJournalError.nativeAccessDisabled }
        let records = try AnchorContinuityRecords(container: container).inspect(in: .hostedTimerState, keys: ["active"])
        { $0.payloads }
        guard let payload = records["active"],
            let fields = try JSONSerialization.jsonObject(with: payload) as? [String: Any],
            let capture = fields["capturePending"] as? Bool
        else { throw HostedJournalError.invalidResponse }
        let id = (fields["activeSessionID"] as? String).flatMap(UUID.init(uuidString:))
        return LogicalTimerState(sessionID: id, capturePending: capture)
    }
    public func version(kind: String, id: String) -> String? { ledger?.version(kind: kind, id: id) }

    /// Exact local replica record versions, indexed by stable item identity.
    /// Three Things use a day/slot record key and a separate immutable item ID.
    public func quarterGoalItem(id: UUID) throws -> (kind: String, version: String)? {
        guard let ledger, let container else { throw HostedJournalError.nativeAccessDisabled }
        let identity = id.uuidString.lowercased()
        let matches = try ledger.currentRecords(kinds: ["threeThing", "checklistItem"]).filter { record in
            if record.kind == "checklistItem" { return record.id == identity }
            guard let payload = record.payload,
                  let fields = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
            else { throw HostedJournalError.invalidResponse }
            return fields["thingID"] as? String == identity
        }
        guard matches.count <= 1 else { throw HostedJournalError.invalidResponse }
        let privateText = try AnchorHostedQuarterGoals.privateTextItems(context: ModelContext(container)).contains(id)
        if privateText {
            guard matches.isEmpty else { throw HostedJournalError.invalidResponse }
            return nil
        }
        if let match = matches.first { return (match.kind, match.version) }
        // A new unsynced structured item fails closed.
        throw HostedJournalError.nativeAccessDisabled
    }

    public func setQuarterGoalAssignment(itemID: UUID, link: GoalLink?, goals: QuarterGoals,
                                         preserving oldGoal: QuarterGoal? = nil) async -> Bool {
        guard status == .ready, let container else { return false }
        do {
            if let oldGoal {
                let current = QuarterGoals(records: try ModelContext(container).fetch(QuarterGoals.descriptor))
                guard current[oldGoal.pillar] == oldGoal else { return false }
                // A newer explicit assignment always wins over migration.
                if current.assignment(for: itemID) != .goal(oldGoal.pillar) { return true }
            }
            guard let target = try quarterGoalItem(id: itemID) else {
                let expected: UUID?
                if case .goal(let pillar) = link { expected = goals.generation(for: pillar) } else { expected = nil }
                try QuarterGoals.assign(link, to: itemID, in: container, expectedGoalGeneration: expected)
                return true
            }
            let identity = itemID.uuidString.lowercased()
            let fields = link.map { AnchorHostedQuarterGoals.linkFields($0, goals: goals) }
                ?? ["link": "automatic", "pillarID": NSNull(), "goalGeneration": NSNull()]
            var args: [String: Any] = [
                "action": "set_quarter_goal_assignment", "quarter": "2027Q1",
                "requestId": UUID().uuidString.lowercased(), "confirm": true,
                "itemKind": target.kind, "itemID": identity,
                "expectedVersion": version(kind: "quarterGoalAssignment", id: identity) as Any? ?? NSNull(),
                "expectedItemVersion": target.version,
            ]
            args.merge(fields) { current, _ in current }
            return await semantic(name: "anchor_hosted_execute", arguments: args, confirmed: true)
        } catch { return false }
    }

    public struct CalendarPublisherStatus: Codable, Equatable, Sendable {
        public let isPublisher: Bool
        public let publisherRevision: String?
        public let mappingFingerprint: String?
        public let calendarBlockCount: Int
        public let calendarBlockDigest: String
    }

    private func calendarRequest<T: Decodable>(_ name: String, _ arguments: [String: Any], as _: T.Type) async throws -> T {
        #if DEBUG
        if ProcessInfo.processInfo.environment["ANCHOR_HOSTED_FIXTURE"] == "1" { throw HostedJournalError.serviceUnavailable }
        #endif
        let token = generation
        guard status == .ready, let epoch = authority?.epoch, let ownerFingerprint,
              try await Self.appleOwnerFingerprint() == ownerFingerprint,
              token == generation, status == .ready, authority?.epoch == epoch else { throw HostedJournalError.accountMismatch }
        try Task.checkCancellation()
        let bytes = try JSONSerialization.data(withJSONObject: ["epoch": epoch, "name": name, "arguments": arguments],
                                               options: [.sortedKeys, .withoutEscapingSlashes])
        let receipt = try await client.request(.semantic, payload: bytes, confirmed: true)
        guard token == generation, authority?.epoch == epoch, status == .ready,
              try await Self.appleOwnerFingerprint() == ownerFingerprint else { throw HostedJournalError.accountMismatch }
        return try JSONDecoder().decode(T.self, from: receipt)
    }

    public func calendarPublisherStatus() async throws -> CalendarPublisherStatus {
        // Calendar previews share the exclusive signed client with journal polling.
        guard status == .ready, await reserveExplicitOperation() else { throw HostedJournalError.serviceUnavailable }
        defer { waitingForExplicitOperation = false }
        return try await readReservedPublisherStatus()
    }

    // Claim, release and reconciliation already own the workspace operation.
    private func readReservedPublisherStatus() async throws -> CalendarPublisherStatus {
        try await calendarRequest("anchor_hosted_calendar_status", [:], as: CalendarPublisherStatus.self)
    }

    private func calendarRows() throws -> [(AnchorHostedVersionedRecord, [String: Any])] {
        guard let ledger else { throw WorkspaceError.missingDraft }
        return try ledger.currentRecords(kinds: ["planBlock"]).compactMap { row in
            guard let payload = row.payload,
                  let fields = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
            else { throw HostedJournalError.invalidResponse }
            guard ["calendar", "both"].contains(fields["integrationProtection"] as? String ?? "") else { return nil }
            return (row, fields)
        }
    }

    // Calendar removal cannot discard a reminder link or retained history.
    public func canRemoveCalendarBlock(_ block: PlanBlock) -> Bool {
        guard CalendarSyncPolicy.isUntouched(block.snapshot()), let ledger else { return false }
        let id = block.id.uuidString.lowercased()
        guard let row = try? calendarRows().first(where: { $0.0.id == id }),
              row.1["integrationProtection"] as? String == "calendar",
              row.1["privateDeletionProtected"] as? Bool == false else { return false }
        return !ledger.currentRecords(kinds: ["actualEntry", "divergenceEvent"]).contains { record in
            guard let payload = record.payload,
                  let fields = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { return true }
            return fields[record.kind == "actualEntry" ? "sourcePlanID" : "blockID"] as? String == id
        }
    }

    /// Persist in the replica first. Its projection carries timing and linkage only.
    public func saveRecordedTime(_ entry: DayLedgerEntry, original: DayLedgerEntry?, version: String?) throws {
        guard status == .ready, let container, !blocksJournalInteraction,
              let ledger, ledger.bootstrapComplete, ledger.pendingPage == nil,
              ledger.pendingSemantic == nil, ledger.rejectedCommitCode == nil,
              ledger.appliedPrivateSemanticNote?.recordID != entry.id,
              ledger.version(kind: "actualEntry", id: entry.id.uuidString.lowercased()) == version
        else { throw AnchorCommandError.stale }
        try Self.persistRecordedTime(in: container, entry: entry, original: original)
        NotificationCenter.default.post(name: .actualEntriesChanged, object: nil)
        let token = generation
        Task { [weak self] in
            guard let self, token == generation else { return }
            await checkHostedInForeground()
        }
    }

    static func persistRecordedTime(in container: ModelContainer, entry: DayLedgerEntry, original: DayLedgerEntry?) throws {
        let id = entry.id
        let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.utf16.count <= 240, entry.start < entry.end, entry.end <= Date()
        else { throw AnchorCommandError.invalidArguments }
        guard let url = container.configurations.first?.url else { throw AnchorCommandError.save }
        let store = DayLedgerStore(storeURL: url, container: container)
        let saved = try store.load()
        guard !saved.hasUnreadableFiles, saved.legacyAlternates.isEmpty else { throw AnchorCommandError.stale }
        let prior = saved.entries.first { $0.id == id }
        let context = container.mainContext
        let plans = try context.fetch(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.id == id }))
        guard plans.count <= 1, plans.first?.isUnplannedTimeLog != true,
              prior == nil || original == prior,
              prior != nil || entry.sourcePlanID == plans.first?.id,
              prior != nil || plans.first?.state != .inProgress
        else { throw AnchorCommandError.stale }
        let sessionID = prior?.sourceSessionID ?? plans.first?.sessionID
        if let sessionID {
            let sessions = try context.fetch(FetchDescriptor<FocusSession>(predicate: #Predicate { $0.id == sessionID }))
            let linked = try context.fetch(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.sessionID == sessionID }))
            guard sessions.count == 1, sessions.first?.state == .finished,
                  linked.allSatisfy({ $0.id == id }),
                  !saved.entries.contains(where: { $0.id != id && $0.sourceSessionID == sessionID })
            else { throw AnchorCommandError.stale }
        }
        // Keep independent reflections, including retained private annotations, byte-for-byte.
        var updated = prior ?? DayLedgerEntry(id: id, title: title, start: entry.start, end: entry.end,
                                             sourcePlanID: plans.first?.id, sourceSessionID: sessionID)
        updated.title = title
        updated.start = entry.start
        updated.end = entry.end
        try store.save(updated, replacing: prior)
    }

    /// The durable SwiftData replica is already scanned for pending native changes on
    /// foreground and restart. A log and its Review copy must land in one transaction.
    public func saveTimeLog(id: UUID, existing: Bool, expectedVersion: String?, expectedReviewVersion: String?,
                            originalUpdate: Date?, title: String, start: Date, end: Date?, kind: PlanBlockKind,
                            projectID: UUID?, notes: String?) throws {
        guard status == .ready, let container, !blocksJournalInteraction else { throw AnchorCommandError.stale }
        let key = id.uuidString.lowercased()
        if let ledger {
            guard ledger.bootstrapComplete, ledger.pendingPage == nil, ledger.rejectedCommitCode == nil,
                  ledger.version(kind: "planBlock", id: key) == expectedVersion,
                  ledger.version(kind: "actualEntry", id: key) == expectedReviewVersion,
                  ledger.appliedPrivateSemanticNote?.recordID != id,
                  !existing || (ledger.pendingSemantic == nil && (expectedVersion == nil || !isIntegrationProtected(blockID: id))),
                  existing || (expectedVersion == nil && expectedReviewVersion == nil)
            else { throw AnchorCommandError.stale }
        } else {
            #if DEBUG
            guard ProcessInfo.processInfo.environment["ANCHOR_HOSTED_FIXTURE"] == "1" else { throw AnchorCommandError.stale }
            #else
            throw AnchorCommandError.stale
            #endif
        }
        try Self.persistTimeLog(in: container, id: id, existing: existing, originalUpdate: originalUpdate,
                                title: title, start: start, end: end, kind: kind, projectID: projectID, notes: notes)
        NotificationCenter.default.post(name: .actualEntriesChanged, object: nil)
        guard ledger != nil else { return }
        let token = generation
        Task { [weak self] in
            guard let self, token == generation else { return }
            await checkHostedInForeground()
        }
    }

    static func persistTimeLog(in container: ModelContainer, id: UUID, existing: Bool, originalUpdate: Date?,
                               title: String, start: Date, end: Date?, kind: PlanBlockKind, projectID: UUID?,
                               notes: String?, now: Date = .now) throws {
        let context = container.mainContext
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.utf16.count <= 240, (notes?.utf8.count ?? 0) <= 100_000,
              end.map({ $0 > start && $0 <= now.addingTimeInterval(60) }) ?? (start <= now)
        else { throw AnchorCommandError.invalidArguments }
        guard !context.hasChanges else { throw AnchorCommandError.stale }
        if let projectID {
            let matches = try context.fetch(FetchDescriptor<Project>(predicate: #Predicate { $0.id == projectID }))
            guard matches.count == 1, matches.first?.isArchived == false else { throw AnchorCommandError.stale }
        }
        let matches = try context.fetch(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.id == id }))
        let target: PlanBlock
        if existing {
            guard matches.count == 1, let block = matches.first, block.updatedAt == originalUpdate,
                  block.isUnplannedTimeLog, block.sessionID == nil, block.templateID == nil,
                  block.templateOccurrenceDay == nil, block.externalEventKey == nil, block.reminderExternalIdentifier == nil
            else { throw AnchorCommandError.stale }
            target = block
        } else {
            guard matches.isEmpty else { throw AnchorCommandError.stale }
            target = PlanBlock(id: id, title: title, plannedStart: start,
                               plannedSeconds: max(60, Int((end ?? now).timeIntervalSince(start))))
            target.isUnplannedTimeLog = true
            context.insert(target)
        }
        do {
            let continuity = AnchorContinuityRecords(container: container)
            let key = id.uuidString.lowercased()
            if !existing {
                try continuity.transaction(in: .hostedIntegrationProtection, keys: [key], context: context, save: false) {
                    $0.put(try AnchorContinuityRecords.encode("none"), for: key)
                }
            }
            var linked = false
            if existing, let end {
                guard let url = container.configurations.first?.url else { throw AnchorCommandError.save }
                linked = try DayLedgerStore(storeURL: url, container: container).stageLinkedTimeLog(
                    id: id, title: title, titleChanged: title != target.title, start: start, end: end,
                    notes: notes, context: context)
            }
            target.title = title
            target.kind = kind
            target.projectID = projectID
            if let notes {
                target.recordedNotes = notes
                if !notes.isEmpty {
                    let keys = ["planBlock/" + key] + (linked ? ["actualEntry/" + key] : [])
                    try continuity.transaction(in: .hostedPrivateDeletionProtection, keys: keys, context: context, save: false) { tx in
                        for name in keys {
                            tx.put(try AnchorContinuityRecords.encode(AnchorHostedPrivateDeletionProtection.protected), for: name)
                        }
                    }
                }
            }
            target.recordManualTime(start: start, end: end, updatedAt: now)
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }

    // Save to the same durable replica that the next sync projects, even
    // when the previous projection is still awaiting its receipt.
    public func saveScheduledBlock(id: UUID, expectedVersion: String?, originalUpdate: Date?,
                                   title: String, start: Date, minutes: Int, kind: PlanBlockKind,
                                   flexibility: ScheduleFlexibility, projectID: UUID?) throws {
        let key = id.uuidString.lowercased()
        guard status == .ready, let container, !blocksJournalInteraction else { throw AnchorCommandError.stale }
        if let ledger {
            guard ledger.bootstrapComplete, ledger.pendingPage == nil, ledger.rejectedCommitCode == nil,
                  ledger.version(kind: "planBlock", id: key) == expectedVersion,
                  originalUpdate == nil ? expectedVersion == nil : (ledger.pendingSemantic == nil && !isIntegrationProtected(blockID: id))
            else { throw AnchorCommandError.stale }
        } else {
            #if DEBUG
            guard ProcessInfo.processInfo.environment["ANCHOR_HOSTED_FIXTURE"] == "1" else { throw AnchorCommandError.stale }
            #else
            throw AnchorCommandError.stale
            #endif
        }
        let context = container.mainContext
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf16.count <= 240, (5...1440).contains(minutes), minutes % 5 == 0,
              start.timeIntervalSince(Calendar.current.startOfDay(for: start)).truncatingRemainder(dividingBy: 300) == 0 else { throw AnchorCommandError.invalidArguments }
        guard !context.hasChanges else { throw AnchorCommandError.stale }
        if let projectID {
            let projects = try context.fetch(FetchDescriptor<Project>(predicate: #Predicate { $0.id == projectID }))
            guard projects.count == 1, projects.first?.isArchived == false else { throw AnchorCommandError.stale }
        }
        let rows = try context.fetch(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.id == id }))
        do {
            if let originalUpdate {
                guard rows.count == 1, let block = rows.first, block.updatedAt == originalUpdate,
                      block.state == .planned, block.sessionID == nil, block.templateID == nil,
                      block.templateOccurrenceDay == nil, !block.isUnplannedTimeLog, block.actualStartedAt == nil,
                      block.actualEndedAt == nil, block.externalEventKey == nil, block.reminderExternalIdentifier == nil
                else { throw AnchorCommandError.stale }
                if block.plannedStart != start || block.plannedSeconds != minutes * 60 {
                    context.insert(DivergenceEvent(blockID: id, kind: .deliberateReplan, evidence: .scheduleChange, userConfirmed: false))
                }
                block.title = name
                block.plannedStart = start
                block.plannedSeconds = minutes * 60
                block.kind = kind
                block.flexibility = flexibility
                block.projectID = projectID
                block.updatedAt = .now
            } else {
                guard rows.isEmpty else { throw AnchorCommandError.stale }
                context.insert(PlanBlock(id: id, projectID: projectID, title: name, plannedStart: start,
                                         plannedSeconds: minutes * 60, kind: kind, flexibility: flexibility))
                try AnchorContinuityRecords(container: container).transaction(
                    in: .hostedIntegrationProtection, keys: [key], context: context, save: false
                ) { $0.put(try AnchorContinuityRecords.encode("none"), for: key) }
            }
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        scheduleReplicaSync()
    }

    private func scheduleReplicaSync() {
        guard ledger != nil else { return }
        let token = generation
        Task { [weak self] in
            guard let self, token == generation else { return }
            await checkHostedInForeground()
        }
    }

    // Native replica edits retain the integration fields. The generic save_plan_block
    // operation cannot update linked rows. Never write back to EventKit here.
    public func moveScheduledBlock(_ block: PlanBlock, start: Date, seconds: Int) async -> Bool {
        let id = block.id.uuidString.lowercased()
        guard status == .ready, !blocksJournalInteraction, let context = container?.mainContext else { return false }
        if let ledger {
            guard ledger.bootstrapComplete, ledger.pendingPage == nil, ledger.rejectedCommitCode == nil,
                  ledger.pendingSemantic == nil else { return false }
            if ledger.version(kind: "planBlock", id: id) != nil {
                guard let payload = ledger.currentRecords(kinds: ["planBlock"]).first(where: { $0.id == id })?.payload,
                      let fields = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                      let link = fields["integrationProtection"] as? String, ["none", "reminder"].contains(link)
                else { return false }
            } else if isIntegrationProtected(blockID: block.id) { return false }
        } else {
            #if DEBUG
            guard ProcessInfo.processInfo.environment["ANCHOR_HOSTED_FIXTURE"] == "1" else { return false }
            #else
            return false
            #endif
        }
        guard start != block.plannedStart || seconds != block.plannedSeconds else { return true }
        guard Self.persistScheduleMove(block, start: start, seconds: seconds, context: context) else { return false }
        userRejectionNotice = nil
        scheduleReplicaSync()
        return true
    }

    static func persistScheduleMove(_ block: PlanBlock, start: Date, seconds: Int, context: ModelContext) -> Bool {
        guard block.modelContext === context, !context.hasChanges, block.externalEventKey == nil,
              block.state == .planned, block.sessionID == nil, block.templateID == nil,
              !block.isUnplannedTimeLog, block.actualStartedAt == nil, block.actualEndedAt == nil,
              (60...86400).contains(seconds) else { return false }
        block.plannedStart = start
        block.plannedSeconds = seconds
        block.updatedAt = .now
        context.insert(DivergenceEvent(blockID: block.id, kind: .deliberateReplan, evidence: .scheduleChange, userConfirmed: false))
        do { try context.save() } catch { context.rollback(); return false }
        return true
    }

    public var calendarBlockIDs: Set<UUID> {
        guard let rows = try? calendarRows() else { return [] }
        return Set(rows.compactMap { UUID(uuidString: $0.0.id) })
    }

    public func canEditCalendarBlock(_ block: PlanBlock) -> Bool {
        guard block.state == .planned, block.sessionID == nil, block.templateID == nil,
              block.templateOccurrenceDay == nil, block.actualStartedAt == nil, block.actualEndedAt == nil,
              !block.isUnplannedTimeLog, block.reminderExternalIdentifier == nil,
              let row = try? calendarRows().first(where: { $0.0.id == block.id.uuidString.lowercased() })
        else { return false }
        return row.1["integrationProtection"] as? String == "calendar"
    }

    public func isCalendarProtected(blockID: UUID) -> Bool {
        (try? calendarRows().contains { $0.0.id == blockID.uuidString.lowercased() }) ?? false
    }

    private func calendarMapping(_ publisher: CalendarPublisherStatus, installation: UUID,
                                 createIfAbsent: Bool) async throws -> AnchorHostedCalendarMapping {
        guard privateAnnotationsReady, let container, let epoch = authority?.epoch, let privateSync else {
            throw AnchorHostedCalendarMapping.MappingError.unavailable
        }
        let annotations = AnchorPrivateAnnotations(container: container)
        if let recovered = try AnchorHostedCalendarMapping.recover(epoch: epoch, fingerprint: publisher.mappingFingerprint,
                                                                   installation: installation, revisions: annotations.revisions()) {
            return recovered
        }
        guard createIfAbsent, publisher.publisherRevision == nil else { throw AnchorHostedCalendarMapping.MappingError.unavailable }
        let context = ModelContext(container)
        let rows = try calendarRows()
        let local = try context.fetch(FetchDescriptor<PlanBlock>())
        let links = try rows.map { row, _ -> AnchorHostedCalendarMapping.Link in
            guard let id = UUID(uuidString: row.id), let key = local.first(where: { $0.id == id })?.externalEventKey,
                  GoogleCalendarEvent.linkedCalendar(key) != nil else { throw AnchorHostedCalendarMapping.MappingError.incomplete }
            return .init(blockID: id, eventKey: key)
        }
        let suppressed = Set(try context.fetch(FetchDescriptor<RemovedCalendarOccurrence>()).map(\.eventKey))
        let baseline = AnchorHostedCalendarMapping.Baseline.make(epoch: epoch, installation: installation, links: links,
                                                                suppressed: suppressed)
        try annotations.retain([AnchorHostedCalendarMapping.baselineRevision(baseline)])
        try await privateSync.sync(captureLocalEdits: true)
        guard let recovered = try AnchorHostedCalendarMapping.recover(epoch: epoch, fingerprint: nil,
                installation: installation, revisions: annotations.revisions()) else {
            throw AnchorHostedCalendarMapping.MappingError.unavailable
        }
        return recovered
    }

    private func checkCalendarMapping(_ map: AnchorHostedCalendarMapping, _ publisher: CalendarPublisherStatus,
                                      rows: [(AnchorHostedVersionedRecord, [String: Any])]) throws {
        let ids = try rows.map { row, _ in
            guard let id = UUID(uuidString: row.id), map.links.contains(where: { $0.blockID == id }) else {
                throw AnchorHostedCalendarMapping.MappingError.incomplete
            }
            return id
        }
        guard publisher.mappingFingerprint == nil || publisher.mappingFingerprint == map.fingerprint,
              publisher.calendarBlockCount == ids.count,
              publisher.calendarBlockDigest == AnchorHostedCalendarMapping.digest(ids) else {
            throw AnchorHostedCalendarMapping.MappingError.incomplete
        }
    }

    /// Explicit consent assigns the selected calendar publisher. A new
    /// signed identity must recover the original encrypted map; no title or
    /// time matching is used to claim migrated provider identities.
    public func claimCalendarPublisher(confirmed: Bool) async throws -> CalendarPublisherStatus {
        guard confirmed, status == .ready else { throw HostedJournalError.confirmationRequired }
        await syncNow()
        guard await reserveExplicitOperation() else { throw HostedJournalError.serviceUnavailable }
        defer { waitingForExplicitOperation = false }
        let token = generation
        let installation = try AnchorHostedCalendarMapping.installationIdentity()
        let current = try await readReservedPublisherStatus()
        let map = try await calendarMapping(current, installation: installation, createIfAbsent: true)
        try checkCalendarMapping(map, current, rows: calendarRows())
        guard token == generation, let privateSync else { throw HostedJournalError.accountMismatch }
        // Even a locally retained baseline must be durably present on the
        // private mirror before creating the hosted publisher grant.
        try await privateSync.sync(captureLocalEdits: true)
        if current.isPublisher { return current }
        let args: [String: Any] = ["requestId": UUID().uuidString.lowercased(), "confirm": true,
            "expectedPublisherRevision": current.publisherRevision as Any? ?? NSNull(),
            "mappedBlockCount": current.calendarBlockCount, "mappedBlockDigest": current.calendarBlockDigest,
            "mappingFingerprint": map.fingerprint]
        let result = try await calendarRequest("anchor_hosted_calendar_claim", args, as: CalendarPublisherStatus.self)
        guard result.isPublisher, result.publisherRevision != nil, result.mappingFingerprint == map.fingerprint,
              result.calendarBlockCount == current.calendarBlockCount, result.calendarBlockDigest == current.calendarBlockDigest
        else { throw HostedJournalError.invalidResponse }
        return result
    }

    public func releaseCalendarPublisher(confirmed: Bool) async throws -> CalendarPublisherStatus {
        guard confirmed, status == .ready else { throw HostedJournalError.confirmationRequired }
        guard await reserveExplicitOperation() else { throw HostedJournalError.serviceUnavailable }
        defer { waitingForExplicitOperation = false }
        let current = try await readReservedPublisherStatus()
        guard current.isPublisher, let revision = current.publisherRevision, let fingerprint = current.mappingFingerprint else { return current }
        return try await calendarRequest("anchor_hosted_calendar_release", ["requestId": UUID().uuidString.lowercased(),
            "confirm": true, "publisherRevision": revision, "mappingFingerprint": fingerprint], as: CalendarPublisherStatus.self)
    }

    /// A fetched window is eligible only while the precise provider selection
    /// remains unchanged. Raw identities never enter the signed semantic body.
    public func reconcileHostedCalendar(events: [GoogleCalendarEvent], fetchedCalendars: [String: Set<String>],
                                        window: DateInterval, availableAppleCalendars: Set<String>? = nil,
                                        isCurrent: @escaping @MainActor () -> Bool) async throws -> Bool {
        guard !isBusy, !waitingForExplicitOperation, status == .ready, isCurrent() else { return false }
        // Quiet foreground journal polling owns replica freshness. Provider
        // previews never force a separate full journal pass or cancel it.
        guard privateAnnotationsReady, ledger?.pendingSemantic == nil, ledger?.pendingCommit == nil, ledger?.pendingPage == nil else { return false }
        var published = false
        var preparationError: (any Error)?
        await perform(background: true, recoverOnTransient: true, preserveCalendarOnCancellation: true) { [self] in
            guard let replication else { return }
            let prepared: CalendarPreparation
            do {
                prepared = try await prepareCalendarBatch(events: events, fetchedCalendars: fetchedCalendars,
                    window: window, availableAppleCalendars: availableAppleCalendars, isCurrent: isCurrent)
            } catch {
                preparationError = error
                return
            }
            switch prepared {
            case .preview: return
            case .complete: published = true
            case .mutation(let arguments):
                guard isCurrent(), !waitingForExplicitOperation, status == .ready, container?.mainContext.hasChanges == false else { return }
                let receipt = try await replication.automaticSemantic(.calendarPublication, arguments: arguments)
                published = receipt != nil
                try await synchronizeActive(initial: false, through: receipt?.sequence ?? 0)
            }
        }
        if let preparationError { throw preparationError }
        return published
    }

    private enum CalendarPreparation { case preview, complete, mutation([String: Any]) }

    private func prepareCalendarBatch(events: [GoogleCalendarEvent], fetchedCalendars: [String: Set<String>],
                                      window: DateInterval, availableAppleCalendars: Set<String>?,
                                      isCurrent: @escaping @MainActor () -> Bool) async throws -> CalendarPreparation {
        guard status == .ready, isCurrent(), let ledger, let container, let privateSync else { return .preview }
        let token = generation
        let installation = try AnchorHostedCalendarMapping.installationIdentity()
        let publisher = try await readReservedPublisherStatus()
        guard publisher.isPublisher, let revision = publisher.publisherRevision else { return .preview }
        guard let epoch = authority?.epoch, let ownerFingerprint else { throw HostedJournalError.accountMismatch }
        let map = try await calendarMapping(publisher, installation: installation, createIfAbsent: false)
        let rows = try calendarRows()
        try checkCalendarMapping(map, publisher, rows: rows)
        let eligible = events.filter { fetchedCalendars[$0.accountID]?.contains($0.calendarID) == true }
        guard Set(eligible.map(\.linkKey)).count == eligible.count else { throw AnchorHostedCalendarMapping.MappingError.ambiguous }
        if let availableAppleCalendars {
            let oldCalendars = Set(map.links.compactMap { link -> String? in
                guard let key = GoogleCalendarEvent.linkedCalendar(link.eventKey), key.accountID == "apple-eventkit" else { return nil }
                return key.calendarID
            })
            // An unrelated known calendar remains usable even if a retired
            // source disappears. A new identifier while any prior source is
            // missing is ambiguous: never silently re-import that source.
            let selected = fetchedCalendars["apple-eventkit"] ?? []
            guard map.baseline.appleInstallation == installation,
                  oldCalendars.isSubset(of: availableAppleCalendars) || selected.isSubset(of: oldCalendars) else {
                throw AnchorHostedCalendarMapping.MappingError.appleSourceChanged
            }
        }
        let context = ModelContext(container)
        let local = try context.fetch(FetchDescriptor<PlanBlock>())
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.0.id, $0) })
        let links = Dictionary(uniqueKeysWithValues: map.links.map { ($0.blockID, $0.eventKey) })
        var managed: [PlanBlockRecord] = []
        var suppressed = Set(map.baseline.suppressedKeys)
        suppressed.formUnion(try context.fetch(FetchDescriptor<RemovedCalendarOccurrence>()).map(\.eventKey))
        let liveKeys = Set(rows.compactMap { row, _ in UUID(uuidString: row.id).flatMap { links[$0] } })
        for link in map.links where !liveKeys.contains(link.eventKey) {
            // A detached or tombstoned occurrence stays retired. A mapping
            // reserved before a failed request has no hosted version and can
            // still retry with its original deterministic UUID.
            if ledger.version(kind: "planBlock", id: link.blockID.uuidString.lowercased()) != nil {
                suppressed.insert(link.eventKey)
            }
        }
        for block in local where byID[block.id.uuidString.lowercased()] != nil {
            guard let key = links[block.id], let source = GoogleCalendarEvent.linkedCalendar(key),
                  fetchedCalendars[source.accountID]?.contains(source.calendarID) == true else { continue }
            var snapshot = block.snapshot(); snapshot.externalEventKey = key; managed.append(snapshot)
        }
        let plan = CalendarSyncPolicy.plan(events: eligible, blocks: managed, window: window,
                                           fetchedCalendars: fetchedCalendars, removedEventKeys: suppressed, inferAbsence: false)
        if availableAppleCalendars != nil {
            // EventKit may lose/reassign identifiers after calendar rebuilds.
            // A simultaneous disappearance and new unrelated key in the
            // same calendar is ambiguous. Do not guess which old row moved.
            let seen = Set(eligible.map(\.linkKey))
            let newCalendars = Set(plan.creations.map(\.calendarID))
            let missing = managed.contains { block in
                guard let key = block.externalEventKey, let source = GoogleCalendarEvent.linkedCalendar(key) else { return false }
                return newCalendars.contains(source.calendarID) && !seen.contains(key) && CalendarSyncPolicy.isInWindow(block, window: window)
            }
            if missing { throw AnchorHostedCalendarMapping.MappingError.ambiguous }
        }
        var operationGroups: [[[String: Any]]] = []
        var newLinks: [AnchorHostedCalendarMapping.Link] = []
        guard let timer = ledger.currentRecords(kinds: ["timerState"]).first, let timerPayload = timer.payload,
              let timerFields = try JSONSerialization.jsonObject(with: Data(timerPayload.utf8)) as? [String: Any] else {
            throw HostedJournalError.invalidResponse
        }
        let activeBlock = (timerFields["planBlockID"] as? String).flatMap(UUID.init(uuidString:))
        let history = ledger.currentRecords(kinds: ["actualEntry", "divergenceEvent"])
        func retainedHistory(_ id: String) -> Bool {
            history.contains { row in
                guard let payload = row.payload, let fields = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { return true }
                return fields[row.kind == "actualEntry" ? "sourcePlanID" : "blockID"] as? String == id
            }
        }
        var moved: Set<String> = []
        for id in plan.deletions + plan.detachments where id != activeBlock {
            let key = id.uuidString.lowercased()
            guard let (row, fields) = byID[key], let snapshot = managed.first(where: { $0.id == id }) else { continue }
            let removable = plan.deletions.contains(id) && CalendarSyncPolicy.isUntouched(snapshot)
                && fields["integrationProtection"] as? String == "calendar" && fields["privateDeletionProtected"] as? Bool == false
                && !retainedHistory(key)
            var group: [[String: Any]] = [["action": removable ? "remove" : "detach", "id": key, "expectedVersion": row.version]]
            let sameSource = managed.filter { $0.externalEventKey == snapshot.externalEventKey }
            let primary = sameSource.first(where: \.isTemplateOverride) ?? sameSource.first
            if !removable, plan.detachments.contains(id), primary?.id == id, let eventKey = snapshot.externalEventKey,
               let replacement = plan.creations.first(where: { $0.linkKey == eventKey }), moved.insert(eventKey).inserted {
                // Keep touched history and its rescheduled provider event in
                // one transaction, using a deterministic successor ID.
                let nextID = map.baseline.blockID(for: eventKey, after: id)
                let nextKey = nextID.uuidString.lowercased()
                guard ledger.version(kind: "planBlock", id: nextKey) == nil else { throw AnchorHostedCalendarMapping.MappingError.ambiguous }
                if !map.links.contains(where: { $0.blockID == nextID }) {
                    newLinks.append(.init(blockID: nextID, eventKey: eventKey, predecessorID: id))
                }
                group.append(["action": "create", "id": nextKey, "expectedVersion": NSNull(), "title": replacement.title,
                    "plannedStart": AnchorNativeRecords.date(replacement.start),
                    "plannedSeconds": max(60, Int(replacement.end.timeIntervalSince(replacement.start)))])
            }
            operationGroups.append(group)
        }
        for update in plan.updates where update.blockID != activeBlock {
            let key = update.blockID.uuidString.lowercased()
            guard let (row, _) = byID[key] else { continue }
            operationGroups.append([["action": "update", "id": key, "expectedVersion": row.version,
                "title": update.event.title, "plannedStart": AnchorNativeRecords.date(update.event.start),
                "plannedSeconds": max(60, Int(update.event.end.timeIntervalSince(update.event.start)))]])
        }
        // Unlinked new occurrences use a stable opaque ID; retired source
        // keys cannot resurrect under a fresh random identity.
        for event in plan.creations where !liveKeys.contains(event.linkKey) && !suppressed.contains(event.linkKey) {
            let existing = map.links.filter { $0.eventKey == event.linkKey }
            if existing.count > 1 { throw AnchorHostedCalendarMapping.MappingError.ambiguous }
            let id = existing.first?.blockID ?? map.baseline.blockID(for: event.linkKey)
            let key = id.uuidString.lowercased()
            guard ledger.version(kind: "planBlock", id: key) == nil else { continue }
            if existing.isEmpty { newLinks.append(.init(blockID: id, eventKey: event.linkKey)) }
            operationGroups.append([["action": "create", "id": key, "expectedVersion": NSNull(), "title": event.title,
                "plannedStart": AnchorNativeRecords.date(event.start),
                "plannedSeconds": max(60, Int(event.end.timeIntervalSince(event.start)))]])
        }
        guard !operationGroups.isEmpty else { return .complete }
        guard isCurrent(), status == .ready, authority?.epoch == epoch,
              try await Self.appleOwnerFingerprint() == ownerFingerprint, token == generation else { return .preview }
        // Only the first bounded batch is transferred. Subsequent foreground
        // refreshes re-plan against new exact versions, never a stale list.
        var batch: [[String: Any]] = []
        for group in operationGroups {
            guard batch.count + group.count <= 10 else { break }
            batch += group
        }
        let ids = Set(batch.compactMap { $0["id"] as? String })
        let annotations = AnchorPrivateAnnotations(container: container)
        let reservedLinks = try newLinks.filter { ids.contains($0.blockID.uuidString.lowercased()) }.map(map.linkRevision)
        if !reservedLinks.isEmpty {
            try annotations.retain(reservedLinks)
            do { try await privateSync.sync(captureLocalEdits: true) }
            catch { privateAnnotationsReady = false; throw error }
        }
        // Existing reserved links may come from a failed private upload. A
        // successful foreground private sync is required before any request.
        guard isCurrent(), status == .ready, authority?.epoch == epoch, token == generation,
              privateAnnotationsReady, !Task.isCancelled else { return .preview }
        return .mutation(["requestId": UUID().uuidString.lowercased(),
            "confirm": true, "publisherRevision": revision, "mappingFingerprint": map.fingerprint,
            "mappedBlockCount": publisher.calendarBlockCount, "mappedBlockDigest": publisher.calendarBlockDigest, "operations": batch])
    }

    /// Hide only provider events with an exact current private mapping to a
    /// shared block. Unmapped cross-device EventKit entries are explicitly
    /// previews, never silently matched against a title or time.
    public func mappedCalendarKey(for id: UUID, publisher: CalendarPublisherStatus?) -> String? {
        guard let fingerprint = publisher?.mappingFingerprint, let container, let epoch = authority?.epoch,
              let installation = try? AnchorHostedCalendarMapping.installationIdentity(),
              let map = try? AnchorHostedCalendarMapping.recover(epoch: epoch, fingerprint: fingerprint,
                  installation: installation, revisions: AnchorPrivateAnnotations(container: container).revisions()),
              let key = map.links.first(where: { $0.blockID == id })?.eventKey else { return nil }
        if GoogleCalendarEvent.linkedCalendar(key)?.accountID == "apple-eventkit",
           map.baseline.appleInstallation != installation { return nil }
        return key
    }

    public func unrepresentedCalendarEvents(_ events: [GoogleCalendarEvent], publisher: CalendarPublisherStatus?) -> [GoogleCalendarEvent] {
        guard let publisher, let fingerprint = publisher.mappingFingerprint, let container, let epoch = authority?.epoch,
              let installation = try? AnchorHostedCalendarMapping.installationIdentity(),
              let map = try? AnchorHostedCalendarMapping.recover(epoch: epoch, fingerprint: fingerprint,
                  installation: installation, revisions: AnchorPrivateAnnotations(container: container).revisions()),
              let rows = try? calendarRows() else { return events }
        let current = Dictionary(uniqueKeysWithValues: rows.map { ($0.0.id, $0.1) })
        return events.filter { event in
            if event.accountID == "apple-eventkit" && map.baseline.appleInstallation != installation { return true }
            return !map.links.contains { link in
                guard link.eventKey == event.linkKey, let fields = current[link.blockID.uuidString.lowercased()] else { return false }
                // A deliberate owner edit still represents this exact occurrence at its new time.
                if fields["isTemplateOverride"] as? Bool == true { return true }
                return fields["title"] as? String == event.title
                    && fields["plannedStart"] as? String == AnchorNativeRecords.date(event.start) as? String
                    && fields["plannedSeconds"] as? Int == max(60, Int(event.end.timeIntervalSince(event.start)))
            }
        }
    }

    public func removeCalendarBlock(_ id: UUID, expectedVersion: String, confirmed: Bool) async -> Bool {
        await semantic(name: "anchor_hosted_calendar_remove", arguments: ["requestId": UUID().uuidString.lowercased(),
            "confirm": true, "id": id.uuidString.lowercased(), "expectedVersion": expectedVersion], confirmed: confirmed)
    }

    public func isIntegrationProtected(blockID: UUID) -> Bool {
        guard let container else { return true }
        let key = blockID.uuidString.lowercased()
        guard
            let payload = try? AnchorContinuityRecords(container: container).inspect(
                in: .hostedIntegrationProtection, keys: [key], { $0.payloads[key] }),
            let protection = try? JSONDecoder().decode(String.self, from: payload)
        else { return true }
        return protection != "none"
    }

    /// Publish at most one bounded label batch per completed foreground pass.
    /// No raw title, title hash, rule or note enters the request. Missing
    /// labels remain explicitly missing until a verified native refresh.
    private func refreshQuarterAttributions() async {
        guard !refreshingQuarterAttributions, privateAnnotationsReady, status == .ready, !isBusy, !waitingForExplicitOperation,
            let ledger, let container, let owner = ownerFingerprint else { return }
        refreshingQuarterAttributions = true
        defer { refreshingQuarterAttributions = false }
        let token = generation
        do {
            let basis = AnchorHostedQuarterAttributions.basis(
                ledger.currentRecords(kinds: ["quarterGoal", "quarterGoalPreference", "goal"]))
            if quarterInferenceBasis != basis {
                quarterInferenceBasis = basis
                quarterSuggestions.removeAll()
                quarterAttributionCursor = 0
            }
            let sources = try AnchorHostedQuarterAttributions.sources(
                ledger.currentRecords(kinds: AnchorHostedQuarterAttributions.sourceKinds.union(["goal"])))
            guard !sources.isEmpty else { return }
            let rows = try ModelContext(container).fetch(QuarterGoals.descriptor)
            let goals = QuarterGoals(records: rows)
            let earlier = Dictionary(uniqueKeysWithValues:
                ledger.currentRecords(kinds: ["quarterActivityAttribution"]).map { ($0.id, $0) })
            let expectedVersions = Dictionary(uniqueKeysWithValues: sources.compactMap { source in
                ledger.version(kind: "quarterActivityAttribution", id: source.key).map { (source.key, $0) }
            })
            var selected: [AnchorHostedQuarterAttributions.Source] = []
            var inferredOnce = false
            var scanned = 0
            let count = min(sources.count, 512)
            for offset in 0..<count {
                scanned = offset + 1
                try Task.checkCancellation()
                let source = sources[(quarterAttributionCursor + offset) % sources.count]
                if !goals.isManual(source.title),
                    try AnchorHostedQuarterAttributions.isCurrent(source: source, basis: basis, prior: earlier[source.key]) { continue }
                let needsInference = goals.pillarMatch(source.title) == .review && !goals.isManual(source.title)
                    && TaggingService.availability.isAvailable
                if needsInference && quarterSuggestions[source.title] == nil {
                    // On-device inference is not part of the ordinary
                    // sync critical path. Bound each pass and retain its
                    // ephemeral result for later sources with the same title.
                    if inferredOnce { continue }
                    inferredOnce = true
                    let suggestion = await TaggingService().suggestPillar(title: source.title, goals: goals)
                    guard self.generation == token, quarterInferenceBasis == basis else { return }
                    if quarterSuggestions.count >= 4096 { quarterSuggestions.removeAll() }
                    quarterSuggestions[source.title] = suggestion
                }
                let link = goals.resolved(source.title, suggestion: quarterSuggestions[source.title])
                if try AnchorHostedQuarterAttributions.mutation(
                    source: source, basis: basis, link: link, goals: goals, prior: earlier[source.key],
                    expectedVersion: expectedVersions[source.key], date: .now) != nil {
                    selected.append(source)
                    if selected.count == 20 { break }
                }
                if Task.isCancelled { return }
            }
            quarterAttributionCursor = (quarterAttributionCursor + scanned) % sources.count
            guard !selected.isEmpty, !Task.isCancelled, !isBusy, !waitingForExplicitOperation, self.generation == token,
                status == .ready, privateAnnotationsReady, self.container === container,
                try await Self.appleOwnerFingerprint() == owner,
                !Task.isCancelled, !isBusy, !waitingForExplicitOperation, self.generation == token, status == .ready, self.container === container,
                AnchorHostedQuarterAttributions.basis(ledger.currentRecords(kinds: ["quarterGoal", "quarterGoalPreference", "goal"])) == basis
            else { return }
            guard !container.mainContext.hasChanges else { return }
            let current = QuarterGoals(records: try ModelContext(container).fetch(QuarterGoals.descriptor))
            guard current.privateRuleFingerprint == ledger.privateQuarterRuleFingerprint else { return }
            var mutations: [[String: Any]] = []
            var correctingCurrentManualLabel = false
            for source in selected {
                guard ledger.version(kind: source.kind, id: source.recordID) == source.version,
                    ledger.version(kind: "quarterActivityAttribution", id: source.key) == expectedVersions[source.key]
                else { continue }
                let link = current.resolved(source.title, suggestion: quarterSuggestions[source.title])
                if let fields = try AnchorHostedQuarterAttributions.mutation(
                    source: source, basis: basis, link: link, goals: current, prior: earlier[source.key],
                    expectedVersion: expectedVersions[source.key], date: .now) {
                    mutations.append(fields)
                    if current.isManual(source.title),
                        try AnchorHostedQuarterAttributions.isCurrent(source: source, basis: basis, prior: earlier[source.key]) {
                        correctingCurrentManualLabel = true
                    }
                }
            }
            guard !mutations.isEmpty else { return }
            let arguments: [String: Any] = [
                "action": "set_quarter_activity_attributions", "quarter": "2027Q1",
                "requestId": UUID().uuidString.lowercased(), "confirm": true, "items": mutations,
            ]
            await perform(background: true, recoverOnTransient: true) { [self] in
                guard let replication else { throw WorkspaceError.missingDraft }
                guard let deviceID = ledger.deviceID, try await client.localDeviceID() == deviceID else {
                    throw HostedJournalError.nativeAccessDisabled
                }
                if correctingCurrentManualLabel {
                    guard let privateSync else { throw WorkspaceError.missingDraft }
                    // Do not overwrite a live label using a superseded local
                    // private rule during the slower private-mirror cadence.
                    try await privateSync.sync(captureLocalEdits: true)
                    let verifiedRules = QuarterGoals(records: try ModelContext(container).fetch(QuarterGoals.descriptor))
                    guard verifiedRules.privateRuleFingerprint == current.privateRuleFingerprint,
                        !container.mainContext.hasChanges else {
                        try await synchronizeActive(initial: false)
                        return
                    }
                }
                let receipt = try await replication.automaticSemantic(.quarterAttribution, arguments: arguments,
                    privateRuleFingerprint: current.privateRuleFingerprint)
                // A competing replica's definitive CAS is a normal fresh-feed
                // check, not a user's conflicting edit or a retry of that ID.
                try await synchronizeActive(initial: false, through: receipt?.sequence ?? 0)
            }
        } catch {
            // Normal journal access remains available; a stale or interrupted
            // derived-label refresh is retried only after the next verified sync.
        }
    }

    private func synchronizeActive(initial: Bool, through minimumSequence: Int64 = 0) async throws {
        let localIdentity = AnchorHostedStartupGate.accountTokenHash()
        guard let replication, let ledger, let applier, let privateSync, let ownerFingerprint,
            try await Self.appleOwnerFingerprint() == ownerFingerprint
        else { throw HostedJournalError.accountMismatch }
        guard let replicaDeviceID = ledger.deviceID, try await client.localDeviceID() == replicaDeviceID else {
            throw HostedJournalError.nativeAccessDisabled
        }
        let startCursor = ledger.cursor
        let current = try await replication.recover()
        guard current.state == .active, try await client.localDeviceID() == replicaDeviceID else { throw HostedJournalError.nativeAccessDisabled }
        guard current.sequence >= ledger.cursor else { throw HostedJournalError.invalidResponse }
        if authority != current { authority = current }
        var targetSequence = max(current.sequence, minimumSequence)
        // Text entry may keep unsaved SwiftData changes in the UI context.
        // Never apply a network page over such a live draft.
        if ledger.bootstrapComplete, applier.container.mainContext.hasChanges {
            // A transient interruption may have hidden this verified replica.
            // Let the owner finish the retained UI draft before any feed apply.
            container = applier.container
            status = .ready
            foregroundRetry.reset()
            restoreRetryBinding = nil
            privateAnnotationsReady = false
            message = userRejectionNotice ?? "Local edits are awaiting hosted sync."
            return
        }
        if initial || !ledger.bootstrapComplete {
            showsSyncProgress = true
            status = .bootstrapping
            message = "Restoring your hosted planner and history…"
        }
        if let pending = ledger.pendingSemantic {
            if !pending.isAutomatic { showsSyncProgress = true }
            var verifiedPrivateRuleFingerprint: String?
            if pending.isAutomatic, pending.automatic != .privateBasisInvalidation, pending.automatic != .calendarPublication {
                // A possibly committed label reservation cannot be discarded
                // or regenerated. Reverify the private rules independently,
                // then durably require a new hosted basis if they changed.
                privateAnnotationsReady = false
                try await privateSync.sync(captureLocalEdits: true)
                let rules = QuarterGoals(records: try ModelContext(applier.container).fetch(QuarterGoals.descriptor))
                verifiedPrivateRuleFingerprint = rules.privateRuleFingerprint
                guard try await client.localDeviceID() == replicaDeviceID else { throw HostedJournalError.nativeAccessDisabled }
            }
            do {
                if let receipt = try await replication.retryPendingSemantic(verifiedDeviceID: replicaDeviceID,
                    verifiedPrivateRuleFingerprint: verifiedPrivateRuleFingerprint) {
                    targetSequence = max(targetSequence, receipt.sequence)
                } else {
                    let updated = try await replication.recover()
                    targetSequence = max(targetSequence, updated.sequence)
                    if authority != updated { authority = updated }
                }
            } catch let error as HostedJournalError {
                guard !pending.isAutomatic, ledger.pendingSemantic == nil,
                    case .server(let code, _) = error, Self.definitiveUserRejections.contains(code) else { throw error }
                userRejectionNotice = error.localizedDescription
            }
        }
        var materializationBatches = 0
        while let next = ledger.materializationContinuation {
            try Task.checkCancellation()
            showsSyncProgress = true
            let receipt = try await replication.semantic(
                name: "anchor_hosted_execute",
                arguments: [
                    "action": "materialize_day", "requestId": UUID().uuidString.lowercased(), "confirm": true,
                    "day": next.day, "timeZone": next.timeZone,
                ], confirmed: true)
            targetSequence = max(targetSequence, receipt.sequence)
            materializationBatches += 1
            guard materializationBatches <= 1000 else { throw AnchorHostedReplicaLedger.LedgerError.batchLimit }
        }
        guard let replicaURL = applier.container.configurations.first?.url else { throw WorkspaceError.sourceNotReady }
        let projection = AnchorHostedProjection(container: applier.container, storeURL: replicaURL)
        let privateAnnotations = AnchorPrivateAnnotations(container: applier.container)
        if ledger.bootstrapComplete, ledger.pendingPage == nil {
            let snapshot = try projection.snapshot(migrating: false)
            let mutations = try ledger.nativeMutations(snapshot: snapshot)
            if !mutations.isEmpty {
                showsSyncProgress = true
                let receipt = try await replication.commit(mutations)
                targetSequence = max(targetSequence, receipt.sequence)
            }
        }
        // The authority sequence and confirmed receipt sequences are the
        // high-water mark. An already-current replica needs no empty page;
        // an active logical timer still needs its due-transition check.
        var more = ledger.needsFeed(through: targetSequence)
        var passes = 0
        while more || ledger.cursor < targetSequence {
            guard passes < 60 else {
                privateAnnotationsReady = false
                if userRejectionNotice == nil { message = "More hosted changes are awaiting sync." }
                return
            }
            passes += 1
            try Task.checkCancellation()
            let expectedLocal =
                ledger.bootstrapComplete && ledger.pendingPage == nil ? try projection.snapshot(migrating: false) : nil
            if let expectedLocal {
                // A local edit can finish during the earlier awaited commit
                // or immediately after a page. Flush it against the exact
                // ledger versions before reserving another incoming page.
                let lateMutations = try ledger.nativeMutations(snapshot: expectedLocal)
                if !lateMutations.isEmpty {
                    showsSyncProgress = true
                    let receipt = try await replication.commit(lateMutations)
                    targetSequence = max(targetSequence, receipt.sequence)
                    more = true
                    continue
                }
            }
            if !ledger.bootstrapComplete { showsSyncProgress = true }
            more = try await replication.pullNext(
                minimumSequence: targetSequence, validateBeforeReservation: {
                    if let expectedLocal {
                        guard !applier.container.mainContext.hasChanges,
                            try projection.snapshot(migrating: false) == expectedLocal else {
                            throw AnchorHostedReplicaLedger.LedgerError.pendingRequest
                        }
                    }
                },
                apply: { records in
                    // A hosted tombstone may arrive before the next private mirror
                    // pass. Capture private local editions first, preserving notes
                    // even if their safe parent disappears in this atomic page.
                    if !records.isEmpty {
                        if records.contains(where: { $0.kind != "quarterActivityAttribution" }) { showsSyncProgress = true }
                        if ledger.privateBootstrapComplete { _ = try privateAnnotations.captureEdits() }
                        try applier.apply(records)
                    }
                })
        }
        if let draft = ledger.appliedPrivateSemanticNote {
            try privateAnnotations.applySemanticNote(
                draft, reviewVersionStillCurrent: ledger.isCurrentReviewReceipt(for: draft))
            try ledger.acceptPrivateNoteApplied(requestID: draft.requestID)
        }
        // Restore source device-only integration identifiers exactly once,
        // after their corresponding hosted safe rows exist.
        if !ledger.sourceIntegrationRestored, let draft = try Self.readDraft(ownerFingerprint),
            try await client.localDeviceID() == draft.sourceDeviceID
        {
            try restoreIntegrationLinks(draft.integrationLinks, into: applier.container)
            try ledger.acceptSourceIntegrationRestored()
        }
        try privateAnnotations.retainRejectedNotes(ledger.rejectedPrivateSemanticNotes)
        var privatePending = false
        var checkedPrivate = false
        do {
            let needsPrivateCheck = try !ledger.privateBootstrapComplete || !privateAnnotationsReady || privateSync.needsCheck()
            if needsPrivateCheck {
                privateAnnotationsReady = false
                try await privateSync.sync(captureLocalEdits: ledger.privateBootstrapComplete)
                checkedPrivate = true
                if !ledger.privateBootstrapComplete {
                    // A fresh source/secondary replica observes the existing
                    // private rules; this is a baseline, not a user edit.
                    let rules = QuarterGoals(records: try ModelContext(applier.container).fetch(QuarterGoals.descriptor))
                    try ledger.acceptPrivateBootstrapComplete(fingerprint: rules.privateRuleFingerprint)
                }
            }
        } catch {
            guard ledger.privateBootstrapComplete, !Task.isCancelled,
                try await Self.appleOwnerFingerprint() == ownerFingerprint
            else { throw error }
            privatePending = true
        }
        guard try await Self.appleOwnerFingerprint() == ownerFingerprint, ledger.bootstrapComplete else {
            throw HostedJournalError.accountMismatch
        }
        var pendingLocalChanges = false
        if !privatePending {
            // Private sync may have completed a local user edit or changed
            // its conservative private-deletion protection. Do not take
            // that uncommitted projection as a clean feed baseline.
            let observedLocal = try projection.snapshot(migrating: false)
            pendingLocalChanges = try !ledger.nativeMutations(snapshot: observedLocal).isEmpty
        }
        if !privatePending, !pendingLocalChanges {
            let quarterGoals = QuarterGoals(records: try ModelContext(applier.container).fetch(QuarterGoals.descriptor))
            let fingerprint = quarterGoals.privateRuleFingerprint
            if ledger.privateRuleInvalidationPending || ledger.privateQuarterRuleFingerprint != fingerprint {
                // A private correction changes the effective review basis
                // without transmitting the title, rule or fingerprint. A
                // concurrent preference edit rejects this exact CAS.
                if ledger.privateRuleInvalidationPending || quarterGoals.hasPrivateRules || ledger.privateQuarterRuleFingerprint != nil {
                    do {
                        var expectedLocal = try projection.snapshot(migrating: false)
                        let receipt = try await replication.automaticSemantic(.privateBasisInvalidation, arguments: [
                            "action": "set_quarter_goal_review", "quarter": "2027Q1", "enabled": quarterGoals.automaticReview,
                            "requestId": UUID().uuidString.lowercased(), "confirm": true,
                            "expectedVersion": ledger.version(kind: "quarterGoalPreference", id: "automaticReview") as Any? ?? NSNull(),
                        ])
                        if let receipt {
                            guard !applier.container.mainContext.hasChanges,
                            try projection.snapshot(migrating: false) == expectedLocal else {
                                throw AnchorHostedReplicaLedger.LedgerError.pendingRequest
                            }
                            while ledger.cursor < receipt.sequence {
                                try Task.checkCancellation()
                                let snapshot = expectedLocal
                                guard try ledger.nativeMutations(snapshot: snapshot).isEmpty else {
                                    throw AnchorHostedReplicaLedger.LedgerError.pendingRequest
                                }
                                _ = try await replication.pullNext(
                                    minimumSequence: receipt.sequence, validateBeforeReservation: {
                                        guard !applier.container.mainContext.hasChanges,
                                        try projection.snapshot(migrating: false) == snapshot else {
                                            throw AnchorHostedReplicaLedger.LedgerError.pendingRequest
                                        }
                                    },
                                    apply: { rows in
                                        _ = try privateAnnotations.captureEdits()
                                        try applier.apply(rows)
                                    })
                                expectedLocal = try projection.snapshot(migrating: false)
                            }
                            // The ordered receipt is durable. A crash before
                            // recording this local marker merely repeats an
                            // invalidation, never replays a user data change.
                            try ledger.acceptPrivateQuarterRuleFingerprint(fingerprint, through: receipt.sequence)
                        } else {
                            // A competing replica won the exact CAS. Retry
                            // after a fresh feed without reporting a user conflict.
                            privatePending = true
                        }
                    } catch AnchorHostedReplicaLedger.LedgerError.pendingRequest
                        where ledger.pendingPage == nil && ledger.pendingSemantic == nil
                    {
                        // No incoming page has been reserved. Leave the
                        // local draft visible for the next outbox pass;
                        // the private basis is not yet acknowledged locally.
                        pendingLocalChanges = true
                    } catch let error as HostedJournalError {
                        if case .server(let code, _) = error, code == "conflict" {
                            privatePending = true
                        } else { throw error }
                    }
                } else {
                    try ledger.acceptPrivateQuarterRuleFingerprint(fingerprint)
                }
            }
        }
        guard try await Self.appleOwnerFingerprint() == ownerFingerprint else { throw HostedJournalError.accountMismatch }
        try Task.checkCancellation()
        if let localIdentity, localIdentity == AnchorHostedStartupGate.accountTokenHash(),
           ledger.privateBootstrapComplete, ledger.phase == .active {
            try? AnchorHostedStartupGate.rememberVerifiedReplica(owner: ownerFingerprint, epoch: current.epoch,
                device: replicaDeviceID, token: localIdentity)
        }
        privateAnnotationsReady = !privatePending && !pendingLocalChanges && !ledger.privateRuleInvalidationPending
        if container !== applier.container { container = applier.container }
        status = .ready
        foregroundRetry.reset()
        restoreRetryBinding = nil
        try ledger.reconcileFocus()
        updateFocusDisplay()
        scheduleFocusDelivery()
        if lastSync == nil || initial || !backgroundOperation || startCursor != ledger.cursor || checkedPrivate { lastSync = Date() }
        if let userRejectionNotice { message = userRejectionNotice }
        else if pendingLocalChanges { message = "Local edits are awaiting hosted sync." }
        else {
            message = privatePending
                ? "Planner and history synced. Private iCloud annotations are awaiting sync." : "Hosted journal is synced."
        }
    }

    /// After closing the mirrored source world, inspect its committed local
    /// graph with a strictly read-only, CloudKit-disabled container. If an
    /// import completed after the draft capture, do not stage stale data.
    private func verifyClosedSource(_ draft: SourceDraft) throws {
        guard draft.sourceURL.standardizedFileURL == AnchorStore.storeURL().standardizedFileURL else {
            throw WorkspaceError.sourceNotReady
        }
        let configuration = ModelConfiguration(
            schema: AnchorStore.schema, url: draft.sourceURL, allowsSave: false, cloudKitDatabase: .none)
        let source = try ModelContainer(for: AnchorStore.schema, configurations: configuration)
        let sourceProjection = AnchorHostedProjection(container: source, storeURL: draft.sourceURL)
        try sourceProjection.validateMigrationSourceCoverage()
        let projection = try sourceProjection.snapshot()
        let privateValues = try AnchorPrivateAnnotations(container: source).capture(includeQuarterHistory: true)
        let retained = Dictionary(
            uniqueKeysWithValues: draft.privateRevisions.compactMap { revision in
                revision.payload.map { (revision.key, $0) }
            })
        let links = try ModelContext(source).fetch(FetchDescriptor<PlanBlock>()).compactMap {
            value -> IntegrationLink? in
            guard value.reminderExternalIdentifier != nil || value.externalEventKey != nil else { return nil }
            return IntegrationLink(
                blockID: value.id, reminderExternalIdentifier: value.reminderExternalIdentifier,
                reminderLastSyncedAt: value.reminderLastSyncedAt, externalEventKey: value.externalEventKey)
        }
        guard projection == draft.records, privateValues == retained,
            try AnchorHostedOccurrenceExclusions.sourceMarkers(context: ModelContext(source)) == (draft.removalMarkers ?? []),
            links.sorted(by: { $0.blockID.uuidString < $1.blockID.uuidString })
                == draft.integrationLinks.sorted(by: { $0.blockID.uuidString < $1.blockID.uuidString })
        else { throw WorkspaceError.sourceNotReady }
    }

    private func restoreIntegrationLinks(_ links: [IntegrationLink], into container: ModelContainer) throws {
        let context = ModelContext(container)
        let mapped = Dictionary(links.map { ($0.blockID, $0) }, uniquingKeysWith: { first, _ in first })
        for block in try context.fetch(FetchDescriptor<PlanBlock>()) {
            if let link = mapped[block.id] {
                block.reminderExternalIdentifier = link.reminderExternalIdentifier
                block.reminderLastSyncedAt = link.reminderLastSyncedAt
                block.externalEventKey = link.externalEventKey
            }
        }
        if context.hasChanges { try context.save() }
    }

    private static let definitiveUserRejections = ["conflict", "invalid_input", "protected_record", "reference_missing", "invalid_record"]

    func perform(
        allowRejectedAction: Bool = false, background: Bool = false, recoverOnTransient: Bool = false,
        preserveCalendarOnCancellation: Bool = false,
        _ action: @escaping @MainActor () async throws -> Void
    ) async {
        guard !isBusy else { return }
        backgroundOperation = background
        showsSyncProgress = !background
        isBusy = true
        let token = generation
        let task = Task { @MainActor in
            defer {
                self.isBusy = false
                self.showsSyncProgress = false
                self.backgroundOperation = false
                self.operationTask = nil
            }
            do {
                try Task.checkCancellation()
                try await action()
                if token != self.generation {
                    self.container = nil
                    self.status = .suspended
                }
            } catch {
                if preserveCalendarOnCancellation, error is CancellationError, token == self.generation, self.status == .ready {
                    // No new data is exposed after a cancelled optional task.
                    // The verified replica and exact pending request remain;
                    // foreground polling resolves it. Account/background
                    // suspension changes the generation and uses the ordinary fence.
                    self.privateAnnotationsReady = false
                    return
                }
                await self.handleOperationFailure(error, token: token, allowRejectedAction: allowRejectedAction,
                    recoverOnTransient: recoverOnTransient)
            }
        }
        operationTask = task
        await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
    }

    // A temporary sync error can retain this session, never open or resume one.
    private var canKeepOpenPlanner: Bool {
        status == .ready && container != nil && container === applier?.container
            && ledger?.phase == .active && ledger?.bootstrapComplete == true
            && ledger?.rejectedCommitCode == nil && ledger?.pendingPage == nil
    }

    private func handleOperationFailure(
        _ error: any Error, token: UUID, allowRejectedAction: Bool, recoverOnTransient: Bool
    ) async {
        guard token == generation else {
            container = nil
            status = .suspended
            return
        }
        if recoverOnTransient, !Task.isCancelled, rejectedLocalDraft == nil,
           status != .staging, status != .needsEnrollment,
           (ledger?.phase == .active || restoreRetryBinding != nil),
           foregroundRetry.waitForStorage(ifUnavailable: error) {
            // The signer is needed for sync. Keep an existing verified local
            // session while polling retries the durable outbox, never the closure.
            privateAnnotationsReady = false
            if canKeepOpenPlanner {
                message = userRejectionNotice ?? "Sync paused. Retrying automatically."
                return
            }
            container = nil
            status = .suspended
            message = "Reconnecting automatically. If this device is locked, unlock it to resume."
            Self.log.notice("Device storage unavailable, awaiting verification")
            return
        }
        foregroundRetry.beginVerification()
        if ledger?.rejectedCommitCode != nil, let owner = ownerFingerprint,
            (try? await Self.appleOwnerFingerprint()) == owner, token == generation
        {
            do {
                try exposeRejectedLocalDraft()
                foregroundRetry.reset()
                return
            } catch {}
        }
        rejectedLocalDraft = nil
        if allowRejectedAction, error as? WorkspaceError == .previousOperationPending {
            reportUnsubmittedAction(after: "Anchor is verifying an earlier change. Try again after sync.")
            return
        }
        // A committed local edit during a quiet network read supersedes the
        // unreserved page. Preserve the draft and try its exact CAS next pass.
        if recoverOnTransient, error as? AnchorHostedReplicaLedger.LedgerError == .pendingRequest,
            status == .ready, let ledger, ledger.pendingPage == nil,
            ledger.pendingSemantic == nil || ledger.pendingSemantic?.isAutomatic == true,
            let owner = ownerFingerprint, authority?.epoch == ledger.epoch, authority?.nativeAllowed == true,
            (try? await Self.appleOwnerFingerprint()) == owner, let deviceID = ledger.deviceID,
            (try? await client.localDeviceID()) == deviceID, token == generation, !Task.isCancelled
        {
            privateAnnotationsReady = false
            message = userRejectionNotice ?? "Local edits are awaiting hosted sync."
            return
        }
        guard token == generation else { return }
        if allowRejectedAction, let hosted = error as? HostedJournalError, case .server(let code, _) = hosted,
            Self.definitiveUserRejections.contains(code)
        {
            let detail = code == "protected_record"
                ? "Change blocked to preserve linked data or history. The original entry is unchanged."
                : hosted.localizedDescription
            userRejectionNotice = detail
            message = detail
            return
        }
        if recoverOnTransient, token == generation, !Task.isCancelled,
            (ledger?.phase == .active || ledger == nil),
            AnchorHostedForegroundRetry.isTransient(error)
        {
            foregroundRetry.recordFailure()
            if canKeepOpenPlanner {
                privateAnnotationsReady = false
                message = userRejectionNotice ?? "Offline. Sync will retry automatically."
                return
            }
        } else {
            foregroundRetry.reset()
            restoreRetryBinding = nil
        }
        if ledger?.phase == .active, let hosted = error as? HostedJournalError {
            switch hosted {
            case .nativeAccessDisabled, .identity(.deviceNotAuthorized), .server(code: "invalid_device", _),
                 .server(code: "authority_changed", _), .server(code: "account_mismatch", _):
                try? ledger?.suspend()
            default: break
            }
        }
        privateAnnotationsReady = false
        container = nil
        if foregroundRetry.needsVerification {
            message = "Hosted sync was interrupted. Automatically verifying this device again."
        } else if let hosted = error as? HostedJournalError {
            message = hosted.localizedDescription
        } else {
            message = "Hosted Anchor could not finish this step. Your source and pending changes remain preserved."
        }
        if status != .staging && status != .needsEnrollment { status = .suspended }
    }

    private static func readDraft(_ owner: String) throws -> SourceDraft? {
        let url = draftURL(owner)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let draft = try JSONDecoder().decode(SourceDraft.self, from: Data(contentsOf: url))
        guard draft.ownerFingerprint == owner else { throw HostedJournalError.accountMismatch }
        return draft
    }
    private static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try JSONEncoder().encode(value).write(to: url, options: options)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
#endif
