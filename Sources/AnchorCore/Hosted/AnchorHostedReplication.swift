#if !os(watchOS)
import Foundation
import PersonalSyncKit

protocol AnchorHostedTransport: Sendable {
    func authority() async throws -> HostedJournalAuthority
    func request(_ operation: HostedJournalOperation, payload: Data, confirmed: Bool) async throws -> Data
}
extension HostedJournalClient: AnchorHostedTransport {}

/// Shared signed transport plus Anchor's exact durable request and cursor
/// protocol. Product integration must supply a local-only replica applier and
/// fence the old native writers before calling migration operations.
@MainActor final class AnchorHostedReplication {
    private struct Activation: Codable {
        let epoch: String
        let count: Int
        let digest: String
    }
    private struct ChangeRequest: Codable {
        let epoch: String
        let cursor: Int64
        let limit: Int
    }
    private let transport: any AnchorHostedTransport
    private let ledger: AnchorHostedReplicaLedger
    private var busy = false

    init(
        ledger: AnchorHostedReplicaLedger, transport: any AnchorHostedTransport = HostedJournalClient(product: .anchor)
    ) {
        self.ledger = ledger
        self.transport = transport
    }

    func stageNext() async throws -> Bool {
        try begin()
        defer { busy = false }
        guard let pending = try ledger.reserveStageBatch() else { return false }
        let receipt: AnchorHostedReplicaReceipt = try await request(.stage, pending)
        try ledger.acceptStage(receipt)
        return true
    }

    func activate(confirmed: Bool) async throws {
        guard confirmed else { throw HostedJournalError.confirmationRequired }
        try begin()
        defer { busy = false }
        let manifest = try ledger.reserveActivation()
        let authority: HostedJournalAuthority = try await request(
            .activate, Activation(epoch: ledger.epoch, count: manifest.count, digest: manifest.digest), confirmed: true)
        guard authority.isValid, authority.state == .active, authority.nativeAllowed, authority.epoch == ledger.epoch
        else { throw HostedJournalError.invalidResponse }
        try ledger.acceptActivation(confirmedEpoch: authority.epoch)
    }

    /// A caller must persist its native draft before reservation and use the
    /// same exact mutations until the corresponding receipt is accepted.
    func commit(_ mutations: [AnchorHostedReplicaMutation]) async throws -> AnchorHostedReplicaReceipt {
        try begin()
        defer { busy = false }
        let pending = try ledger.reserveCommit(mutations)
        do {
            let receipt: AnchorHostedReplicaReceipt = try await request(.commit, pending)
            try ledger.acceptCommit(receipt)
            return receipt
        } catch let error as HostedJournalError {
            if case .server(let code, _) = error,
                ["conflict", "invalid_input", "protected_record", "reference_missing", "invalid_record"].contains(code)
            {
                try ledger.markCommitRejected(requestID: pending.requestId, code: code)
            }
            throw error
        }
    }

    /// An explicit native action is sent through the same hosted semantic
    /// operation as ChatGPT. A lost response keeps its exact reservation.
    func semantic(name: String, arguments: [String: Any], confirmed: Bool, privateNote: String? = nil) async throws
        -> AnchorHostedReplicaLedger.SemanticReceipt
    {
        guard confirmed else { throw HostedJournalError.confirmationRequired }
        try begin()
        defer { busy = false }
        let reservation = try ledger.reserveSemantic(name: name, arguments: arguments, privateNote: privateNote)
        guard let receipt = try await sendSemantic(reservation) else {
            throw HostedJournalError.server(code: "conflict", status: 409)
        }
        return receipt
    }

    /// Automatic labels and private-basis invalidation have no user draft.
    /// Only a definitive stale CAS may be quietly retired; interrupted
    /// requests retain the exact durable bytes and must replay first.
    func automaticSemantic(
        _ automatic: AnchorHostedReplicaLedger.AutomaticSemantic, arguments: [String: Any], privateRuleFingerprint: String? = nil
    ) async throws -> AnchorHostedReplicaLedger.SemanticReceipt? {
        try begin()
        defer { busy = false }
        let name = automatic == .calendarPublication ? automatic.rawValue : "anchor_hosted_execute"
        let reservation = try ledger.reserveSemantic(name: name, arguments: arguments,
            automatic: automatic, privateRuleFingerprint: privateRuleFingerprint)
        return try await sendSemantic(reservation)
    }

    func retryPendingSemantic(verifiedDeviceID: String? = nil, verifiedPrivateRuleFingerprint: String? = nil)
        async throws -> AnchorHostedReplicaLedger.SemanticReceipt?
    {
        try begin()
        defer { busy = false }
        guard let pending = ledger.pendingSemantic else { return nil }
        if pending.automatic == .calendarPublication, let boundDevice = ledger.deviceID, verifiedDeviceID != boundDevice {
            throw HostedJournalError.accountMismatch
        }
        if pending.isAutomatic, pending.automatic != .privateBasisInvalidation, pending.automatic != .calendarPublication {
            guard ledger.deviceID == nil || verifiedDeviceID == ledger.deviceID,
                let verifiedPrivateRuleFingerprint else { throw HostedJournalError.accountMismatch }
            try ledger.reconcilePendingAttributionRules(verifiedFingerprint: verifiedPrivateRuleFingerprint)
        }
        return try await sendSemantic(pending, resolveCalendar: pending.automatic == .calendarPublication)
    }

    private func sendSemantic(_ pending: AnchorHostedReplicaLedger.SemanticRequest, resolveCalendar: Bool = false) async throws
        -> AnchorHostedReplicaLedger.SemanticReceipt?
    {
        do {
            var requestBytes = pending.bytes
            if resolveCalendar {
                guard var request = try JSONSerialization.jsonObject(with: pending.bytes) as? [String: Any],
                      request["name"] as? String == "anchor_hosted_calendar_apply" else { throw HostedJournalError.invalidResponse }
                request["name"] = "anchor_hosted_calendar_resolve"
                requestBytes = try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys, .withoutEscapingSlashes])
            }
            let bytes = try await transport.request(.semantic, payload: requestBytes, confirmed: true)
            try Task.checkCancellation()
            let receipt = try JSONDecoder().decode(AnchorHostedReplicaLedger.SemanticReceipt.self, from: bytes)
            if pending.automatic == .calendarPublication, receipt.state == "cancelled", receipt.records.isEmpty,
                receipt.sequence >= ledger.cursor, receipt.logicalTimer == nil, receipt.deviceEffectsConfirmed == nil, receipt.hasMore == nil {
                try ledger.rejectSemantic(requestID: pending.requestId)
                return nil
            }
            try ledger.acceptSemantic(receipt)
            return receipt
        } catch let error as HostedJournalError {
            if case .server(let code, _) = error,
                ["conflict", "invalid_input", "protected_record", "reference_missing", "invalid_record"].contains(code)
            {
                // These are definitive product rejections, distinct from an
                // interrupted transport or changed consent after a possible commit.
                try ledger.rejectSemantic(requestID: pending.requestId)
                if pending.automatic == .calendarPublication || pending.isAutomatic && (code == "conflict" || code == "reference_missing") { return nil }
            }
            throw error
        }
    }

    /// An interrupted product import is reserved and replayed before fetching
    /// another page. The supplied applier must be idempotent and commit the
    /// complete page atomically to the local-only replica before returning.
    func pullNext(
        minimumSequence: Int64? = nil, validateBeforeReservation: () throws -> Void = {},
        apply: ([AnchorHostedVersionedRecord]) throws -> Void
    ) async throws -> Bool {
        try begin()
        defer { busy = false }
        if ledger.bootstrapReady {
            try apply(ledger.bootstrapRecords())
            try ledger.acceptBootstrapApplied()
            return false
        }
        let page: AnchorHostedReplicaPage
        if let pending = ledger.pendingPage {
            page = pending
        } else {
            page = try await request(.changes, ChangeRequest(epoch: ledger.epoch, cursor: ledger.cursor, limit: 20))
            guard page.hasMore || minimumSequence.map({ page.nextCursor >= $0 }) != false else {
                throw AnchorHostedReplicaLedger.LedgerError.inconsistentReceipt
            }
            // Do not reserve an import that would overwrite a newly committed
            // local draft. MainActor validation and reservation are synchronous.
            try validateBeforeReservation()
            if ledger.bootstrapComplete, page.changes.isEmpty, !page.hasMore, page.nextCursor == ledger.cursor {
                return false
            }
        }
        try ledger.reservePage(page)
        if !ledger.bootstrapComplete {
            try ledger.acceptBootstrapPage(page)
            if ledger.bootstrapReady {
                try apply(ledger.bootstrapRecords())
                try ledger.acceptBootstrapApplied()
            }
        } else {
            try apply(ledger.pendingPageRecords())
            try ledger.acceptAppliedPage(page)
        }
        return page.hasMore
    }

    /// Fresh signed authority status may resume the same epoch and device. A
    /// revoked, frozen, cancelled or changed epoch remains suspended.
    func recover() async throws -> HostedJournalAuthority {
        try begin()
        defer { busy = false }
        let authority = try await transport.authority()
        guard authority.isValid, authority.epoch == ledger.epoch, authority.nativeAllowed,
            authority.state == .staging || authority.state == .active
        else {
            try ledger.suspend()
            throw HostedJournalError.nativeAccessDisabled
        }
        if ledger.phase == .suspended {
            try ledger.resumeAfterVerifiedAuthority(
                epoch: authority.epoch, active: authority.state == .active, nativeAllowed: true)
        } else if ledger.phase == .staging, authority.state == .active {
            try ledger.acceptActivation(confirmedEpoch: authority.epoch)
        } else if ledger.phase == .active, authority.state != .active {
            try ledger.suspend()
            throw HostedJournalError.invalidResponse
        }
        return authority
    }

    private func begin() throws {
        guard !busy else { throw AnchorHostedReplicaLedger.LedgerError.pendingRequest }
        try Task.checkCancellation()
        busy = true
    }

    private func request<Input: Encodable, Output: Decodable>(
        _ operation: HostedJournalOperation, _ input: Input, confirmed: Bool = false
    ) async throws -> Output {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try await transport.request(operation, payload: encoder.encode(input), confirmed: confirmed)
        try Task.checkCancellation()
        return try JSONDecoder().decode(Output.self, from: bytes)
    }
}
#endif
