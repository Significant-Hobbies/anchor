import Foundation

struct AnchorHostedVersionedRecord: Codable, Equatable, Sendable {
    let kind: String
    let id: String
    let payload: String?
    let version: String
    let modifiedAt: Int64
    var key: String { kind + "\t" + id }
}

#if !os(watchOS)
struct AnchorHostedReplicaMutation: Codable, Equatable, Sendable {
    let kind: String
    let id: String
    let expectedVersion: String?
    let payload: String?
    var key: String { kind + "\t" + id }

    private enum CodingKeys: String, CodingKey { case kind, id, expectedVersion, payload }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(id, forKey: .id)
        try container.encode(expectedVersion, forKey: .expectedVersion)
        try container.encode(payload, forKey: .payload)
    }
}

struct AnchorHostedReplicaChange: Codable, Equatable, Sendable {
    let sequence: Int64
    let record: AnchorHostedVersionedRecord
}

struct AnchorHostedReplicaPage: Codable, Equatable, Sendable {
    let changes: [AnchorHostedReplicaChange]
    let nextCursor: Int64
    let hasMore: Bool
}

struct AnchorHostedReplicaReceipt: Codable, Equatable, Sendable {
    let records: [AnchorHostedVersionedRecord]
    let sequence: Int64
}

/// Per-device durable protocol state. This tracks the exact staged source,
/// request identity, versions and imported progress independently of private
/// native notes. No request may be sent until its reservation is persisted.
/// A product applier must commit local records idempotently before accepting
/// a reserved feed page. An interrupted import is delivered again verbatim.
@MainActor final class AnchorHostedReplicaLedger {
    enum Phase: String, Codable { case staging, active, suspended }
    enum LedgerError: Swift.Error, Equatable {
        case identityMismatch, inconsistentReceipt, pendingRequest, invalidState, batchLimit, rejectedCommit
    }
    struct StageRequest: Codable, Equatable {
        let epoch: String
        let requestId: String
        let records: [AnchorHostedRecord]
    }
    struct CommitRequest: Codable, Equatable {
        let epoch: String
        let requestId: String
        let mutations: [AnchorHostedReplicaMutation]
    }
    struct PrivateSemanticNote: Codable, Equatable {
        let requestID: String
        let kind: String
        let recordID: UUID
        let note: String
        var committedReviewVersion: String? = nil
    }
    enum AutomaticSemantic: String, Codable {
        case quarterAttribution = "set_quarter_activity_attributions"
        case privateBasisInvalidation = "set_quarter_goal_review"
        case calendarPublication = "anchor_hosted_calendar_apply"
    }
    struct SemanticRequest: Codable, Equatable {
        let name: String
        let requestId: String
        let bytes: Data
        // Device-local only: never encoded into bytes sent to the service.
        let privateSemanticNote: PrivateSemanticNote?
        var automatic: AutomaticSemantic? = nil
        // Local provenance only; never included in the signed request bytes.
        var privateRuleFingerprint: String? = nil

        /// Older builds reserved the native-only attribution action without
        /// a provenance field. Its signed bytes still identify that action.
        var isAutomatic: Bool {
            if automatic == .calendarPublication { return name == AutomaticSemantic.calendarPublication.rawValue && privateSemanticNote == nil }
            guard name == "anchor_hosted_execute", privateSemanticNote == nil,
                let wire = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                let args = wire["arguments"] as? [String: Any], let action = args["action"] as? String
            else { return false }
            return action == AutomaticSemantic.quarterAttribution.rawValue || automatic?.rawValue == action
        }
    }
    struct SemanticReceipt: Codable, Equatable {
        let state: String
        let records: [AnchorHostedVersionedRecord]
        let sequence: Int64
        let logicalTimer: Bool?
        let deviceEffectsConfirmed: Bool?
        var hasMore: Bool? = nil
    }
    struct MaterializationContinuation: Codable, Equatable {
        let day: String
        let timeZone: String
    }
    private struct State: Codable {
        let ownerFingerprint: String
        let epoch: String
        var deviceID: String?
        var phase: Phase
        var initialSnapshot: [AnchorHostedRecord]
        var staged = 0
        var versions: [String: AnchorHostedVersionedRecord] = [:]
        var cursor: Int64 = 0
        var privateQuarterRuleFingerprint: String? = nil
        var privateRuleInvalidationPending: Bool? = nil
        var bootstrapReady = false
        var bootstrapComplete = false
        var sourceIntegrationRestored = false
        var privateBootstrapComplete = false
        var pendingStage: StageRequest?
        var pendingActivation = false
        var suspendedFrom: Phase?
        var pendingCommit: CommitRequest?
        var rejectedCommitCode: String?
        var focusQueue: HostedFocusQueue?
        var pendingSemantic: SemanticRequest?
        var materializationContinuation: MaterializationContinuation?
        var appliedPrivateSemanticNote: PrivateSemanticNote?
        var rejectedPrivateSemanticNotes: [PrivateSemanticNote]?
        var pendingPage: AnchorHostedReplicaPage?
    }

    var focusQueue: HostedFocusQueue? { state.focusQueue }

    func enqueueFocus(_ action: HostedFocusAction, current: HostedFocusDisplay?, expected: UUID?,
                      privateNote: String?, now: Date) throws {
        guard state.phase == .active, state.bootstrapComplete, state.rejectedCommitCode == nil,
              let timer = version(kind: "timerState", id: "active") else { throw LedgerError.invalidState }
        let session = current.flatMap { version(kind: "focusSession", id: $0.id.uuidString.lowercased()) }
        guard state.focusQueue != nil || current == nil || session != nil else { throw LedgerError.invalidState }
        var queue = state.focusQueue ?? HostedFocusQueue(display: current, timerVersion: timer, sessionVersion: session)
        try queue.append(action, expected: expected, note: privateNote, now: now)
        var next = state
        next.focusQueue = queue
        try persist(next)
    }

    func reconcileFocus() throws {
        guard let queue = state.focusQueue, queue.commands.isEmpty, state.cursor >= queue.sequence else { return }
        var next = state
        next.focusQueue = nil
        try persist(next)
    }

    private let url: URL
    private var state: State
    var phase: Phase { state.phase }
    var deviceID: String? { state.deviceID }
    var epoch: String { state.epoch }
    var cursor: Int64 { state.cursor }
    var stagedCount: Int { state.staged }
    var snapshotCount: Int { state.initialSnapshot.count }
    var pendingCommit: CommitRequest? { state.pendingCommit }
    var rejectedCommitCode: String? { state.rejectedCommitCode }
    var pendingPage: AnchorHostedReplicaPage? { state.pendingPage }
    var pendingSemantic: SemanticRequest? { state.pendingSemantic }
    var materializationContinuation: MaterializationContinuation? { state.materializationContinuation }
    var appliedPrivateSemanticNote: PrivateSemanticNote? { state.appliedPrivateSemanticNote }
    var rejectedPrivateSemanticNotes: [PrivateSemanticNote] { state.rejectedPrivateSemanticNotes ?? [] }
    var bootstrapComplete: Bool { state.bootstrapComplete }
    var bootstrapReady: Bool { state.bootstrapReady }
    var sourceIntegrationRestored: Bool { state.sourceIntegrationRestored }
    var privateBootstrapComplete: Bool { state.privateBootstrapComplete }

    /// The app supplies the exact independently verified Apple owner hash and
    /// server authority epoch. Existing local state is never overwritten by a
    /// new identity. The source snapshot is retained until confirmed activation.
    init(
        url: URL, ownerFingerprint: String, epoch: String, deviceID: String? = nil,
        frozenSnapshot: [AnchorHostedRecord]?
    ) throws {
        self.url = url
        guard ownerFingerprint.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
            UUID(uuidString: epoch)?.uuidString.lowercased() == epoch,
            deviceID == nil || deviceID?.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
        else { throw LedgerError.identityMismatch }
        if FileManager.default.fileExists(atPath: url.path) {
            state = try JSONDecoder().decode(State.self, from: Data(contentsOf: url))
            guard state.ownerFingerprint == ownerFingerprint, state.epoch == epoch, state.deviceID == deviceID else {
                throw LedgerError.identityMismatch
            }
        } else {
            let rows = frozenSnapshot ?? []
            guard rows.count <= 20_000, Set(rows.map { $0.kind + "\t" + $0.id }).count == rows.count else {
                throw LedgerError.batchLimit
            }
            // A fresh secondary replica starts active with cursor zero; the
            // consuming app must remain read-only until catch-up succeeds.
            state = State(
                ownerFingerprint: ownerFingerprint, epoch: epoch, deviceID: deviceID,
                phase: frozenSnapshot == nil ? .active : .staging, initialSnapshot: rows)
            try persist(state)
        }
    }

    /// Explicit replacement of a pending migration signer can resume exact
    /// immutable snapshot receipts for the same epoch. Never transfer active
    /// journal drafts, feed state, or a semantic reservation to a new grant.
    static func recoverStaging(
        from oldURL: URL, to newURL: URL, ownerFingerprint: String, epoch: String, oldDeviceID: String,
        newDeviceID: String
    ) throws {
        guard FileManager.default.fileExists(atPath: oldURL.path), !FileManager.default.fileExists(atPath: newURL.path)
        else { return }
        var previous = try JSONDecoder().decode(State.self, from: Data(contentsOf: oldURL))
        guard previous.ownerFingerprint == ownerFingerprint, previous.epoch == epoch, previous.deviceID == oldDeviceID,
            previous.phase == .staging || previous.phase == .suspended && previous.suspendedFrom == .staging,
            previous.pendingCommit == nil, previous.pendingSemantic == nil, previous.pendingPage == nil
        else { throw LedgerError.identityMismatch }
        previous.deviceID = newDeviceID
        let parent = newURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try JSONEncoder().encode(previous).write(to: newURL, options: options)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: newURL.path)
    }

    func reserveStageBatch() throws -> StageRequest? {
        guard state.phase == .staging else { throw LedgerError.invalidState }
        if let pending = state.pendingStage { return pending }
        guard state.staged < state.initialSnapshot.count else { return nil }
        var records: [AnchorHostedRecord] = []
        var bytes = 0
        for row in state.initialSnapshot.dropFirst(state.staged).prefix(20) {
            let size = row.payload?.utf8.count ?? 0
            guard size <= 100_000 else { throw LedgerError.batchLimit }
            if bytes + size > 500_000 { break }
            bytes += size
            records.append(row)
        }
        guard !records.isEmpty else { throw LedgerError.batchLimit }
        let request = StageRequest(epoch: state.epoch, requestId: UUID().uuidString.lowercased(), records: records)
        var next = state
        next.pendingStage = request
        try persist(next)
        return request
    }

    func acceptStage(_ receipt: AnchorHostedReplicaReceipt) throws {
        guard state.phase == .staging, let request = state.pendingStage, receipt.records.count == request.records.count,
            receipt.sequence == Int64(state.staged + request.records.count)
        else { throw LedgerError.inconsistentReceipt }
        for (source, stored) in zip(request.records, receipt.records) {
            guard source.kind == stored.kind, source.id == stored.id, source.payload == stored.payload,
                source.sourceModifiedAt == stored.modifiedAt, Self.valid(stored)
            else { throw LedgerError.inconsistentReceipt }
        }
        var next = state
        for record in receipt.records { next.versions[record.key] = record }
        next.staged += request.records.count
        next.pendingStage = nil
        try persist(next)
    }

    func reserveActivation() throws -> (count: Int, digest: String) {
        guard state.phase == .staging, state.pendingStage == nil, state.staged == state.initialSnapshot.count,
            state.initialSnapshot.count == state.versions.count
        else { throw LedgerError.invalidState }
        let result = (state.initialSnapshot.count, AnchorHostedProjection.manifest(state.initialSnapshot))
        var next = state
        next.pendingActivation = true
        try persist(next)
        return result
    }

    /// Call only after a signed active authority receipt for this exact epoch
    /// and manifest. Never infer activation from an interrupted HTTP response.
    func acceptActivation(confirmedEpoch: String) throws {
        guard state.phase == .staging, state.pendingActivation, state.pendingStage == nil,
            state.staged == state.initialSnapshot.count, confirmedEpoch == epoch
        else { throw LedgerError.inconsistentReceipt }
        var next = state
        next.phase = .active
        next.initialSnapshot = []
        next.pendingActivation = false
        // Source snapshot was staged exactly, but consume the complete feed
        // from zero including any MCP commits accepted immediately at cutover.
        next.cursor = 0
        try persist(next)
    }

    /// Compare the current committed local projection with the last durable
    /// authoritative versions. This recovers a local UI save that committed
    /// before the process could reserve its outbox request. Never rebase a
    /// changed projection while an exact earlier request is pending.
    func nativeMutations(snapshot: [AnchorHostedRecord]) throws -> [AnchorHostedReplicaMutation] {
        guard state.phase == .active, state.bootstrapComplete, state.pendingPage == nil, state.pendingSemantic == nil
        else { throw LedgerError.invalidState }
        if state.rejectedCommitCode != nil { throw LedgerError.rejectedCommit }
        if let pending = state.pendingCommit { return pending.mutations }
        guard snapshot.count <= 20_000, Set(snapshot.map { $0.kind + "\t" + $0.id }).count == snapshot.count else {
            throw LedgerError.batchLimit
        }
        let current = Dictionary(uniqueKeysWithValues: snapshot.map { ($0.kind + "\t" + $0.id, $0) })
        var differences: [AnchorHostedReplicaMutation] = []
        for key in Set(current.keys).union(state.versions.keys).sorted() {
            let local = current[key]
            let prior = state.versions[key]
            // These records are materialized from typed semantic receipts
            // only. Private continuity annotations are not raw mutations.
            if let kind = local?.kind ?? prior?.kind, AnchorHostedQuarterGoals.semanticKinds.contains(kind) { continue }
            let localPayload = local?.payload
            let previousPayload = prior?.payload
            if try Self.equalPayloads(localPayload, previousPayload) { continue }
            guard let kind = local?.kind ?? prior?.kind, let id = local?.id ?? prior?.id else {
                throw LedgerError.inconsistentReceipt
            }
            // The logical timer is a semantic operation. Its local projection
            // must not be treated as a separate optimistic timer mutation.
            if kind == "timerState" { throw LedgerError.invalidState }
            if local == nil
                && ["savedTag", "project", "goal", "scheduleTemplate", "focusSession", "distraction", "checklistItem"]
                    .contains(kind)
            {
                throw LedgerError.inconsistentReceipt
            }
            differences.append(.init(kind: kind, id: id, expectedVersion: prior?.version, payload: localPayload))
        }
        // This recovery scan cannot infer historical UI transaction groups.
        // Keep all detected changes in one atomic commit; an oversized draft
        // needs explicit reconciliation rather than silently splitting it.
        guard differences.count <= 20, differences.allSatisfy({ ($0.payload?.utf8.count ?? 0) <= 100_000 }),
            differences.reduce(0, { $0 + ($1.payload?.utf8.count ?? 0) }) <= 500_000
        else { throw LedgerError.batchLimit }
        return differences
    }

    private static func equalPayloads(_ left: String?, _ right: String?) throws -> Bool {
        if left == right { return true }
        guard let left, let right else { return false }
        func canonical(_ payload: String) throws -> NSDictionary {
            guard var fields = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else {
                throw LedgerError.inconsistentReceipt
            }
            // Equivalent ISO timestamps can differ in timezone/fractional
            // spelling after SwiftData materialization. Compare exact instants
            // for typed date fields, never transform an arbitrary title.
            let names = [
                "createdAt", "updatedAt", "archivedAt", "plannedStart", "templateOccurrenceDay", "actualStartedAt",
                "actualEndedAt", "graduatedAt", "habitLevelStartedAt", "lastProgressPromptedAt", "startedAt", "endedAt",
                "runningSince", "pausedAt", "capturedAt", "handledAt", "completedAt", "confirmedAt", "deferredAt",
                "occurredAt", "start", "end",
            ]
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            for name in names {
                if let value = fields[name] as? String,
                    let date = formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
                {
                    fields[name] = Int64((date.timeIntervalSince1970 * 1000).rounded())
                }
            }
            if let value = fields["day"] as? String,
                let date = formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
            {
                fields["day"] = Int64((date.timeIntervalSince1970 * 1000).rounded())
            }
            return fields as NSDictionary
        }
        return try canonical(left).isEqual(canonical(right))
    }

    func reserveCommit(_ mutations: [AnchorHostedReplicaMutation]) throws -> CommitRequest {
        guard state.phase == .active, state.bootstrapComplete, state.pendingPage == nil, state.pendingSemantic == nil
        else { throw LedgerError.invalidState }
        if state.rejectedCommitCode != nil { throw LedgerError.rejectedCommit }
        if let pending = state.pendingCommit {
            guard pending.mutations == mutations else { throw LedgerError.pendingRequest }
            return pending
        }
        guard !mutations.isEmpty, mutations.count <= 20, Set(mutations.map(\.key)).count == mutations.count,
            mutations.allSatisfy({ ($0.payload?.utf8.count ?? 0) <= 100_000 }),
            mutations.reduce(0, { $0 + ($1.payload?.utf8.count ?? 0) }) <= 500_000
        else { throw LedgerError.batchLimit }
        for mutation in mutations {
            guard state.versions[mutation.key]?.version == mutation.expectedVersion else {
                throw LedgerError.inconsistentReceipt
            }
        }
        let request = CommitRequest(epoch: epoch, requestId: UUID().uuidString.lowercased(), mutations: mutations)
        var next = state
        next.pendingCommit = request
        try persist(next)
        return request
    }

    /// A definitive product rejection cannot become an automatic retry or
    /// silently acquire a newer expected version. Preserve the exact draft
    /// until the user chooses a fresh materialized replica.
    func markCommitRejected(requestID: String, code: String) throws {
        guard state.phase == .active, state.pendingCommit?.requestId == requestID,
            ["conflict", "invalid_input", "protected_record", "reference_missing", "invalid_record"].contains(code)
        else { throw LedgerError.inconsistentReceipt }
        var next = state
        next.rejectedCommitCode = code
        try persist(next)
    }

    /// The caller first persists the exact changed native records or keeps a
    /// durable native draft with this reservation. A lost reply reuses the same
    /// request ID, never a speculative rebase against different data.
    func acceptCommit(_ receipt: AnchorHostedReplicaReceipt) throws {
        guard state.phase == .active, state.rejectedCommitCode == nil, let pending = state.pendingCommit,
            receipt.records.count == pending.mutations.count, receipt.sequence >= state.cursor
        else { throw LedgerError.inconsistentReceipt }
        for (mutation, record) in zip(pending.mutations, receipt.records) {
            guard mutation.key == record.key, mutation.payload == record.payload, Self.valid(record),
                record.version != mutation.expectedVersion
            else { throw LedgerError.inconsistentReceipt }
        }
        var next = state
        for record in receipt.records { next.versions[record.key] = record }
        next.pendingCommit = nil
        // A commit's sequence is not a feed cursor. Its preceding changes may
        // belong to other devices and must be imported in sequence.
        try persist(next)
    }

    /// Semantic native UI actions use the same server-owned rules as MCP.
    /// Persist their exact canonical signed payload before sending anything.
    func reserveSemantic(
        name: String, arguments: [String: Any], privateNote: String? = nil, automatic: AutomaticSemantic? = nil,
        privateRuleFingerprint: String? = nil
    ) throws -> SemanticRequest {
        guard state.phase == .active, state.bootstrapComplete, state.pendingPage == nil, state.pendingCommit == nil
        else { throw LedgerError.invalidState }
        guard ["anchor_hosted_execute", "anchor_hosted_timer_command", "anchor_hosted_calendar_apply", "anchor_hosted_calendar_remove"].contains(name),
            let requestID = arguments["requestId"] as? String,
            UUID(uuidString: requestID)?.uuidString.lowercased() == requestID, arguments["confirm"] as? Bool == true,
            arguments["epoch"] == nil
        else { throw LedgerError.inconsistentReceipt }
        if let automatic {
            let matches = automatic == .calendarPublication ? name == automatic.rawValue :
                name == "anchor_hosted_execute" && arguments["action"] as? String == automatic.rawValue
            guard matches, privateNote == nil else { throw LedgerError.inconsistentReceipt }
        }
        if let privateRuleFingerprint {
            guard automatic == .quarterAttribution,
                privateRuleFingerprint.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
                throw LedgerError.inconsistentReceipt
            }
        }
        let bytes = try JSONSerialization.data(
            withJSONObject: ["epoch": epoch, "name": name, "arguments": arguments],
            options: [.sortedKeys, .withoutEscapingSlashes])
        guard bytes.count <= 100_000 else { throw LedgerError.batchLimit }
        let draft: PrivateSemanticNote?
        if let privateNote {
            let kind: String
            let identifier: String?
            switch (name, arguments["action"] as? String) {
            case ("anchor_hosted_execute", "save_time_log"):
                kind = "planBlock"
                identifier = arguments["id"] as? String
            case ("anchor_hosted_timer_command", "record_distraction"):
                kind = "distraction"
                identifier = arguments["distractionID"] as? String
            default: throw LedgerError.inconsistentReceipt
            }
            guard let identifier, let recordID = UUID(uuidString: identifier),
                recordID.uuidString.lowercased() == identifier, privateNote.utf8.count <= 100_000
            else { throw LedgerError.inconsistentReceipt }
            draft = .init(requestID: requestID, kind: kind, recordID: recordID, note: privateNote)
        } else {
            draft = nil
        }
        guard state.appliedPrivateSemanticNote == nil else { throw LedgerError.pendingRequest }
        if let continuation = state.materializationContinuation {
            guard name == "anchor_hosted_execute", arguments["action"] as? String == "materialize_day",
                arguments["day"] as? String == continuation.day,
                arguments["timeZone"] as? String == continuation.timeZone
            else { throw LedgerError.pendingRequest }
        }
        let reservation = SemanticRequest(name: name, requestId: requestID, bytes: bytes, privateSemanticNote: draft,
            automatic: automatic, privateRuleFingerprint: privateRuleFingerprint)
        if let pending = state.pendingSemantic {
            guard pending == reservation else { throw LedgerError.pendingRequest }
            return pending
        }
        var next = state
        next.pendingSemantic = reservation
        try persist(next)
        return reservation
    }

    func acceptSemantic(_ receipt: SemanticReceipt) throws {
        guard state.phase == .active, let pending = state.pendingSemantic, receipt.state == "applied",
            receipt.sequence >= state.cursor, receipt.records.count <= 20, receipt.records.allSatisfy(Self.valid),
            Set(receipt.records.map(\.key)).count == receipt.records.count
        else { throw LedgerError.inconsistentReceipt }
        if pending.name == "anchor_hosted_timer_command" {
            guard receipt.logicalTimer == true, receipt.deviceEffectsConfirmed == false else {
                throw LedgerError.inconsistentReceipt
            }
        } else if receipt.logicalTimer != nil || receipt.deviceEffectsConfirmed != nil {
            throw LedgerError.inconsistentReceipt
        }
        guard let wire = try JSONSerialization.jsonObject(with: pending.bytes) as? [String: Any],
            let arguments = wire["arguments"] as? [String: Any]
        else { throw LedgerError.inconsistentReceipt }
        let materialization =
            pending.name == "anchor_hosted_execute" && arguments["action"] as? String == "materialize_day"
        guard materialization == (receipt.hasMore != nil) else { throw LedgerError.inconsistentReceipt }
        // No optimistic local write occurred for a semantic command. Its
        // versions enter the replica only through the ordered, applied feed.
        var next = state
        if materialization {
            guard let day = arguments["day"] as? String, let timeZone = arguments["timeZone"] as? String,
                let hasMore = receipt.hasMore
            else { throw LedgerError.inconsistentReceipt }
            next.materializationContinuation = hasMore ? .init(day: day, timeZone: timeZone) : nil
        }
        if var draft = pending.privateSemanticNote {
            let id = draft.recordID.uuidString.lowercased()
            guard
                receipt.records.contains(where: { $0.kind == draft.kind && $0.id == id && $0.payload != nil })
                    || (receipt.records.isEmpty && state.versions[draft.kind + "\t" + id]?.payload != nil)
            else { throw LedgerError.inconsistentReceipt }
            if draft.kind == "planBlock" {
                // The safe receipt specifies whether the independent Review
                // copy also changed. Never infer that from a shared identity.
                draft.committedReviewVersion =
                    receipt.records.first { $0.kind == "actualEntry" && $0.id == id && $0.payload != nil }?.version
            }
            next.appliedPrivateSemanticNote = draft
        }
        if next.focusQueue?.commands.first?.requestID == pending.requestId {
            try next.focusQueue?.acknowledge(receipt)
        }
        next.pendingSemantic = nil
        try persist(next)
    }

    func rejectSemantic(requestID: String) throws {
        guard state.phase == .active, state.pendingSemantic?.requestId == requestID else {
            throw LedgerError.inconsistentReceipt
        }
        var next = state
        if let draft = state.pendingSemantic?.privateSemanticNote {
            next.rejectedPrivateSemanticNotes = (next.rejectedPrivateSemanticNotes ?? []) + [draft]
        }
        if let queue = state.focusQueue, queue.commands.first?.requestID == requestID {
            // A rejected predecessor invalidates the dependent actions. Retain
            // their unsent private notes for the existing local recovery UI.
            for command in queue.commands.dropFirst() {
                if case .capture(let id, _, _, _) = command.action, let note = command.privateNote {
                    let draft = PrivateSemanticNote(requestID: command.requestID, kind: "distraction", recordID: id, note: note)
                    next.rejectedPrivateSemanticNotes = (next.rejectedPrivateSemanticNotes ?? []) + [draft]
                }
            }
            next.focusQueue = nil
        }
        next.materializationContinuation = nil
        next.pendingSemantic = nil
        try persist(next)
    }

    func acceptPrivateNoteApplied(requestID: String) throws {
        guard state.appliedPrivateSemanticNote?.requestID == requestID else { throw LedgerError.inconsistentReceipt }
        var next = state
        next.appliedPrivateSemanticNote = nil
        try persist(next)
    }

    func reservePage(_ page: AnchorHostedReplicaPage) throws {
        guard state.phase == .active, state.pendingCommit == nil, state.pendingSemantic == nil else {
            throw LedgerError.invalidState
        }
        if let pending = state.pendingPage {
            guard pending == page else { throw LedgerError.pendingRequest }
            return
        }
        guard page.changes.count <= 20, page.nextCursor == state.cursor + Int64(page.changes.count),
            !page.changes.isEmpty || !page.hasMore
        else { throw LedgerError.inconsistentReceipt }
        for (offset, change) in page.changes.enumerated() {
            guard change.sequence == state.cursor + Int64(offset + 1), Self.valid(change.record) else {
                throw LedgerError.inconsistentReceipt
            }
        }
        var next = state
        next.pendingPage = page
        try persist(next)
    }

    /// Product appliers consume only these records from the reserved page.
    /// A locally confirmed receipt ahead of the feed must never be rewound.
    func pendingPageRecords() throws -> [AnchorHostedVersionedRecord] {
        guard let page = state.pendingPage else { throw LedgerError.invalidState }
        var latest = state.versions
        var records: [AnchorHostedVersionedRecord] = []
        for change in page.changes {
            let record = change.record
            if let existing = latest[record.key], existing.modifiedAt >= record.modifiedAt {
                if existing.modifiedAt == record.modifiedAt, existing != record {
                    throw LedgerError.inconsistentReceipt
                }
                continue
            }
            latest[record.key] = record
            records.append(record)
        }
        return records
    }

    func acceptAppliedPage(_ page: AnchorHostedReplicaPage) throws {
        guard state.phase == .active, state.bootstrapComplete, state.pendingPage == page else {
            throw LedgerError.inconsistentReceipt
        }
        _ = try pendingPageRecords()
        var next = state
        // A prior native receipt can be ahead of this feed page. Preserve its
        // newer version until the ordered feed catches up to it.
        for change in page.changes {
            let record = change.record
            if let existing = next.versions[record.key], existing.modifiedAt > record.modifiedAt { continue }
            next.versions[record.key] = record
        }
        next.cursor = page.nextCursor
        next.pendingPage = nil
        try persist(next)
    }

    /// A new replica cannot materialize an incomplete migration page because
    /// a relationship target may occur later in the feed. Persist raw current
    /// versions and cursor together until the complete graph is available.
    func acceptBootstrapPage(_ page: AnchorHostedReplicaPage) throws {
        guard state.phase == .active, !state.bootstrapComplete, !state.bootstrapReady, state.pendingPage == page else {
            throw LedgerError.invalidState
        }
        _ = try pendingPageRecords()
        var next = state
        for change in page.changes {
            let record = change.record
            if let existing = next.versions[record.key], existing.modifiedAt > record.modifiedAt { continue }
            next.versions[record.key] = record
        }
        next.cursor = page.nextCursor
        next.pendingPage = nil
        next.bootstrapReady = !page.hasMore
        try persist(next)
    }

    func bootstrapRecords() throws -> [AnchorHostedVersionedRecord] {
        guard state.phase == .active, state.bootstrapReady, !state.bootstrapComplete else {
            throw LedgerError.invalidState
        }
        return state.versions.values.sorted { ($0.kind, $0.id) < ($1.kind, $1.id) }
    }

    /// Only after the complete dependency-ordered snapshot was saved locally.
    /// A crash before acknowledgment replays the same snapshot, not new data.
    func acceptBootstrapApplied() throws {
        _ = try bootstrapRecords()
        var next = state
        next.bootstrapReady = false
        next.bootstrapComplete = true
        try persist(next)
    }

    func acceptPrivateBootstrapComplete(fingerprint: String? = nil) throws {
        guard state.phase == .active, state.bootstrapComplete else { throw LedgerError.invalidState }
        var next = state
        next.privateBootstrapComplete = true
        if let fingerprint { next.privateQuarterRuleFingerprint = fingerprint }
        try persist(next)
    }

    func acceptSourceIntegrationRestored() throws {
        guard state.phase == .active, state.bootstrapComplete else { throw LedgerError.invalidState }
        var next = state
        next.sourceIntegrationRestored = true
        try persist(next)
    }

    func needsFeed(through sequence: Int64) -> Bool {
        if !bootstrapComplete || pendingPage != nil || cursor < sequence { return true }
        // The change-feed endpoint also materializes due logical timer
        // transitions. An idle authority must not starve a running timer.
        guard let payload = state.versions["timerState\tactive"]?.payload,
            let fields = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
            let session = fields["activeSessionID"] else { return true }
        return !(session is NSNull)
    }

    func version(kind: String, id: String) -> String? { state.versions[kind + "\t" + id]?.version }
    var privateQuarterRuleFingerprint: String? { state.privateQuarterRuleFingerprint }
    var privateRuleInvalidationPending: Bool { state.privateRuleInvalidationPending == true }
    func reconcilePendingAttributionRules(verifiedFingerprint: String) throws {
        guard let pending = state.pendingSemantic, pending.isAutomatic,
            pending.automatic != .privateBasisInvalidation,
            verifiedFingerprint.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
        else { throw LedgerError.invalidState }
        let reserved = pending.privateRuleFingerprint ?? state.privateQuarterRuleFingerprint
        guard reserved != verifiedFingerprint, !privateRuleInvalidationPending else { return }
        var next = state
        next.privateRuleInvalidationPending = true
        try persist(next)
    }
    func acceptPrivateQuarterRuleFingerprint(_ fingerprint: String, through sequence: Int64? = nil) throws {
        if privateRuleInvalidationPending {
            guard let sequence, sequence <= cursor else { throw LedgerError.invalidState }
        }
        var next = state
        next.privateQuarterRuleFingerprint = fingerprint
        next.privateRuleInvalidationPending = false
        try persist(next)
    }
    func currentRecords(kinds: Set<String>) -> [AnchorHostedVersionedRecord] {
        state.versions.values.filter { kinds.contains($0.kind) && $0.payload != nil }
    }
    func isCurrentReviewReceipt(for note: PrivateSemanticNote) -> Bool {
        guard let expected = note.committedReviewVersion,
            let record = state.versions["actualEntry\t" + note.recordID.uuidString.lowercased()]
        else { return false }
        return record.payload != nil && record.version == expected
    }

    /// No old authority is automatically restored from this state. Recovery
    /// must obtain signed authority status and reconcile the exact reservation.
    func suspend() throws {
        guard state.phase != .suspended else { return }
        var next = state
        next.suspendedFrom = state.phase
        next.phase = .suspended
        try persist(next)
    }

    /// The SDK has independently verified the fresh Apple owner and signed
    /// authority status. A frozen/cancelled or revoked authority cannot resume.
    func resumeAfterVerifiedAuthority(epoch confirmedEpoch: String, active: Bool, nativeAllowed: Bool) throws {
        guard state.phase == .suspended, let previous = state.suspendedFrom, nativeAllowed, confirmedEpoch == epoch
        else { throw LedgerError.identityMismatch }
        guard (previous == .active && active) || (previous == .staging && (!active || state.pendingActivation)) else {
            throw LedgerError.invalidState
        }
        var next = state
        next.phase = previous
        next.suspendedFrom = nil
        try persist(next)
        if previous == .staging && active { try acceptActivation(confirmedEpoch: confirmedEpoch) }
    }

    private func persist(_ candidate: State) throws {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try JSONEncoder().encode(candidate).write(to: url, options: options)
        state = candidate
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func valid(_ record: AnchorHostedVersionedRecord) -> Bool {
        UUID(uuidString: record.version)?.uuidString.lowercased() == record.version && !record.kind.isEmpty
            && !record.id.isEmpty && (record.payload?.utf8.count ?? 0) <= 100_000
            && record.modifiedAt >= -9_007_199_254_740_991 && record.modifiedAt <= 9_007_199_254_740_991
    }
}
/// A new generation is selected only after explicit conflict resolution.
/// Every prior local replica and its exact rejected outbox remain untouched.
struct AnchorHostedReplicaLocation {
    let base: URL
    private var pointer: URL { base.appending(path: "replica-generation.json") }

    func current() throws -> URL {
        guard FileManager.default.fileExists(atPath: pointer.path) else { return base }
        let value = try JSONDecoder().decode(String.self, from: Data(contentsOf: pointer))
        guard UUID(uuidString: value)?.uuidString.lowercased() == value else {
            throw AnchorHostedReplicaLedger.LedgerError.identityMismatch
        }
        return generation(value)
    }

    func selectFresh(rejectedRequestID: String, expectedCurrent: URL) throws {
        guard UUID(uuidString: rejectedRequestID)?.uuidString.lowercased() == rejectedRequestID,
            try current() == expectedCurrent,
            !FileManager.default.fileExists(atPath: generation(rejectedRequestID).path)
        else { throw AnchorHostedReplicaLedger.LedgerError.identityMismatch }
        // Publishing this pointer is the only transition. A crash afterward
        // boots a fresh signed catch-up; the previous directory is preserved.
        try JSONEncoder().encode(rejectedRequestID).write(to: pointer, options: .atomic)
    }

    private func generation(_ value: String) -> URL {
        base.appending(path: "recovered-replicas", directoryHint: .isDirectory).appending(
            path: value, directoryHint: .isDirectory)
    }
}
#endif
