#if !os(watchOS)
import Foundation
import PersonalSyncKit
import Testing
import SwiftData
@testable import AnchorCore

@Suite("Anchor hosted signed transport recovery") @MainActor struct AnchorHostedReplicationTests {
    actor Transport: AnchorHostedTransport {
        enum Reply: Sendable {
            case success(Data)
            case lost
            case rejected
        }
        let current: HostedJournalAuthority
        var replies: [Reply]
        var sent: [Data] = []
        init(current: HostedJournalAuthority, replies: [Reply]) {
            self.current = current
            self.replies = replies
        }
        func authority() async throws -> HostedJournalAuthority { current }
        func request(_ operation: HostedJournalOperation, payload: Data, confirmed: Bool) async throws -> Data {
            sent.append(payload)
            guard !replies.isEmpty else { throw HostedJournalError.invalidResponse }
            switch replies.removeFirst() {
            case .lost: throw HostedJournalError.networkUnavailable
            case .rejected: throw HostedJournalError.server(code: "conflict", status: 409)
            case .success(let data): return data
            }
        }
        func requests() -> [Data] { sent }
    }
    private func authority(epoch: String) throws -> HostedJournalAuthority {
        try JSONDecoder().decode(
            HostedJournalAuthority.self,
            from: JSONSerialization.data(withJSONObject: [
                "epoch": epoch, "state": "active", "consentRevision": 2, "nativeRevision": 1, "sequence": 2,
                "mcpAllowed": true, "nativeAllowed": true,
            ]))
    }
    @Test func queuedPauseSurvivesLostStartResponseAndUsesItsExactReceipt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "ledger.json")
        let epoch = UUID().uuidString.lowercased()
        let owner = String(repeating: "a", count: 64)
        let ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        func row(_ kind: String, _ id: String) -> AnchorHostedVersionedRecord {
            .init(kind: kind, id: id, payload: "{}", version: UUID().uuidString.lowercased(), modifiedAt: 1)
        }
        let page = AnchorHostedReplicaPage(changes: [.init(sequence: 1, record: row("timerState", "active"))],
                                           nextCursor: 1, hasMore: false)
        try ledger.reservePage(page)
        try ledger.acceptBootstrapPage(page)
        try ledger.acceptBootstrapApplied()
        let action = HostedFocusAction.start(intent: "Read", minutes: 25, goal: nil, project: nil, tags: [],
                                             block: nil, planVersion: nil)
        let now = Date()
        try ledger.enqueueFocus(action, current: nil, expected: nil, privateNote: nil, now: now)
        let queue = try #require(ledger.focusQueue)
        let session = try #require(queue.display)
        let timer = row("timerState", "active")
        let started = row("focusSession", session.id.uuidString.lowercased())
        let receipt = AnchorHostedReplicaLedger.SemanticReceipt(state: "applied", records: [started, timer],
            sequence: 3, logicalTimer: true, deviceEffectsConfirmed: false)
        let transport = Transport(current: try authority(epoch: epoch), replies: [.lost, .success(try JSONEncoder().encode(receipt))])
        let engine = AnchorHostedReplication(ledger: ledger, transport: transport)
        do {
            _ = try await engine.semantic(name: "anchor_hosted_timer_command", arguments: queue.arguments(), confirmed: true)
            Issue.record("Expected lost response")
        } catch HostedJournalError.networkUnavailable {}
        try ledger.enqueueFocus(.pause, current: nil, expected: session.id, privateNote: nil, now: now.addingTimeInterval(4))
        let reopened = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        #expect(reopened.focusQueue?.display?.account.isRunning == false)
        #expect(reopened.focusQueue?.display?.account.bankedSeconds == 4)
        let recovery = AnchorHostedReplication(ledger: reopened, transport: transport)
        _ = try await recovery.retryPendingSemantic()
        let requests = await transport.requests()
        #expect(requests.count == 2)
        #expect(requests.first == requests.last)
        let pause = try #require(reopened.focusQueue).arguments()
        #expect(pause["action"] as? String == "pause_focus")
        #expect(pause["expectedTimerVersion"] as? String == timer.version)
        #expect(pause["expectedSessionVersion"] as? String == started.version)
    }

    @Test func aDefinitiveConflictStopsReplayingThePreservedRawCommit() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let epoch = UUID().uuidString.lowercased()
        let owner = String(repeating: "a", count: 64)
        let ledger = try AnchorHostedReplicaLedger(
            url: root.appending(path: "ledger.json"), ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        let empty = AnchorHostedReplicaPage(changes: [], nextCursor: 0, hasMore: false)
        try ledger.reservePage(empty)
        try ledger.acceptBootstrapPage(empty)
        try ledger.acceptBootstrapApplied()
        let mutation = AnchorHostedReplicaMutation(
            kind: "savedTag", id: UUID().uuidString.lowercased(), expectedVersion: nil, payload: #"{"name":"Pending"}"#)
        let transport = Transport(current: try authority(epoch: epoch), replies: [.lost, .rejected])
        let engine = AnchorHostedReplication(ledger: ledger, transport: transport)
        do {
            _ = try await engine.commit([mutation])
            Issue.record("Expected interrupted acknowledgment")
        } catch {
            #expect(ledger.pendingCommit != nil)
            #expect(ledger.rejectedCommitCode == nil)
        }
        do {
            _ = try await engine.commit([mutation])
            Issue.record("Expected definitive conflict")
        } catch { #expect(ledger.rejectedCommitCode == "conflict") }
        let requests = await transport.requests()
        #expect(requests.count == 2)
        #expect(requests.first == requests.last)
        do {
            _ = try await engine.commit([mutation])
            Issue.record("A rejected draft was retried")
        } catch { #expect(await transport.requests() == requests) }
        #expect(ledger.pendingCommit?.mutations == [mutation])
    }

    @Test func lostSemanticAcknowledgmentRetriesExactSignedBytesAndImportsOnlyConfirmedFeed() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "ledger.json")
        let epoch = UUID().uuidString.lowercased()
        let owner = String(repeating: "a", count: 64)
        var ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        let timer = AnchorHostedVersionedRecord(
            kind: "timerState", id: "active",
            payload: #"{"activeSessionID":null,"planBlockID":null,"capturePending":false}"#,
            version: UUID().uuidString.lowercased(), modifiedAt: 1)
        let initial = AnchorHostedReplicaPage(
            changes: [.init(sequence: 1, record: timer)], nextCursor: 1, hasMore: false)
        try ledger.reservePage(initial)
        try ledger.acceptBootstrapPage(initial)
        try ledger.acceptBootstrapApplied()
        let sessionID = UUID().uuidString.lowercased()
        let requestID = UUID().uuidString.lowercased()
        let updated = AnchorHostedVersionedRecord(
            kind: "timerState", id: "active",
            payload: #"{"activeSessionID":"\#(sessionID)","planBlockID":null,"capturePending":false}"#,
            version: UUID().uuidString.lowercased(), modifiedAt: 2)
        let receipt = AnchorHostedReplicaLedger.SemanticReceipt(
            state: "applied", records: [updated], sequence: 2, logicalTimer: true, deviceEffectsConfirmed: false)
        let page = AnchorHostedReplicaPage(
            changes: [.init(sequence: 2, record: updated)], nextCursor: 2, hasMore: false)
        let transport = Transport(
            current: try authority(epoch: epoch),
            replies: [.lost, .success(try JSONEncoder().encode(receipt)), .success(try JSONEncoder().encode(page))])
        var engine = AnchorHostedReplication(ledger: ledger, transport: transport)
        let args: [String: Any] = [
            "action": "start_focus", "requestId": requestID, "confirm": true, "sessionID": sessionID,
            "expectedTimerVersion": timer.version, "minutes": 25, "intent": "Fixture",
        ]
        do {
            _ = try await engine.semantic(name: "anchor_hosted_timer_command", arguments: args, confirmed: false)
            Issue.record("Unconfirmed semantic action was sent")
        } catch { #expect(await transport.requests().isEmpty) }
        do {
            _ = try await engine.semantic(name: "anchor_hosted_timer_command", arguments: args, confirmed: true)
            Issue.record("Expected lost acknowledgment")
        } catch { #expect(ledger.pendingSemantic != nil) }
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        engine = AnchorHostedReplication(ledger: ledger, transport: transport)
        #expect(try await engine.retryPendingSemantic() == receipt)
        let sent = await transport.requests()
        #expect(sent.count == 2)
        #expect(sent[0] == sent[1])
        #expect(ledger.version(kind: "timerState", id: "active") == timer.version)
        var materialized: [AnchorHostedVersionedRecord] = []
        #expect(try await engine.pullNext(apply: { materialized += $0 }) == false)
        #expect(materialized == [updated])
        #expect(ledger.version(kind: "timerState", id: "active") == updated.version)
    }
    @Test func backgroundCASRetiresOnlyDefinitivelyRejectedDerivedRequestAndPreservesExactLostBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let epoch = UUID().uuidString.lowercased(), owner = String(repeating: "a", count: 64)
        let url = root.appending(path: "ledger.json")
        var ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        let empty = AnchorHostedReplicaPage(changes: [], nextCursor: 0, hasMore: false)
        try ledger.reservePage(empty)
        try ledger.acceptBootstrapPage(empty)
        try ledger.acceptBootstrapApplied()
        let transport = Transport(current: try authority(epoch: epoch), replies: [.lost, .rejected, .rejected])
        var engine = AnchorHostedReplication(ledger: ledger, transport: transport)
        let arguments: [String: Any] = [
            "action": "set_quarter_activity_attributions", "requestId": UUID().uuidString.lowercased(),
            "confirm": true, "quarter": "2027Q1", "items": [],
        ]
        let fingerprint = String(repeating: "c", count: 64)
        do {
            _ = try await engine.automaticSemantic(.quarterAttribution, arguments: arguments, privateRuleFingerprint: fingerprint)
            Issue.record("Expected interrupted background request")
        } catch { #expect(ledger.pendingSemantic?.isAutomatic == true) }
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        engine = AnchorHostedReplication(ledger: ledger, transport: transport)
        #expect(ledger.pendingSemantic?.privateRuleFingerprint == fingerprint)
        #expect(ledger.pendingSemantic.map { !String(decoding: $0.bytes, as: UTF8.self).contains(fingerprint) } == true)
        #expect(try await engine.retryPendingSemantic(verifiedPrivateRuleFingerprint: fingerprint) == nil)
        #expect(ledger.pendingSemantic == nil)
        #expect(!ledger.privateRuleInvalidationPending)
        let retry = await transport.requests()
        #expect(retry.count == 2 && retry.first == retry.last)
        #expect(ledger.rejectedPrivateSemanticNotes.isEmpty)
        // A user changing the same goal preference must still receive a real
        // conflict rather than the background stale-label outcome.
        do {
            _ = try await engine.semantic(name: "anchor_hosted_execute", arguments: [
                "action": "set_quarter_goal_review", "requestId": UUID().uuidString.lowercased(),
                "confirm": true, "enabled": true, "expectedVersion": NSNull(),
            ], confirmed: true)
            Issue.record("A user CAS rejection was suppressed")
        } catch { #expect(error as? HostedJournalError == .server(code: "conflict", status: 409)) }
        #expect(ledger.pendingSemantic == nil)
    }

    @Test func calendarPublisherRecoveryResolvesExactRequestWithoutReplayingMutation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let epoch = UUID().uuidString.lowercased(), owner = String(repeating: "a", count: 64)
        let url = root.appending(path: "ledger.json")
        var ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        let empty = AnchorHostedReplicaPage(changes: [], nextCursor: 0, hasMore: false)
        try ledger.reservePage(empty)
        try ledger.acceptBootstrapPage(empty)
        try ledger.acceptBootstrapApplied()
        let cancelled = AnchorHostedReplicaLedger.SemanticReceipt(state: "cancelled", records: [], sequence: 0,
            logicalTimer: nil, deviceEffectsConfirmed: nil)
        let transport = Transport(current: try authority(epoch: epoch), replies: [.lost, .success(try JSONEncoder().encode(cancelled))])
        var engine = AnchorHostedReplication(ledger: ledger, transport: transport)
        let arguments: [String: Any] = ["requestId": UUID().uuidString.lowercased(), "confirm": true,
            "publisherRevision": UUID().uuidString.lowercased(), "mappingFingerprint": String(repeating: "c", count: 64),
            "operations": [], "mappedBlockCount": 0, "mappedBlockDigest": String(repeating: "d", count: 64)]
        do {
            _ = try await engine.automaticSemantic(.calendarPublication, arguments: arguments)
            Issue.record("Expected interrupted Calendar request")
        } catch { #expect(ledger.pendingSemantic?.isAutomatic == true) }
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        engine = AnchorHostedReplication(ledger: ledger, transport: transport)
        #expect(ledger.pendingSemantic?.name == "anchor_hosted_calendar_apply")
        #expect(try await engine.retryPendingSemantic() == nil)
        #expect(ledger.pendingSemantic == nil)
        #expect(!ledger.privateRuleInvalidationPending)
        let requests = await transport.requests()
        #expect(requests.count == 2)
        let original = try #require(JSONSerialization.jsonObject(with: requests[0]) as? [String: Any])
        let resolution = try #require(JSONSerialization.jsonObject(with: requests[1]) as? [String: Any])
        #expect(original["name"] as? String == "anchor_hosted_calendar_apply")
        #expect(resolution["name"] as? String == "anchor_hosted_calendar_resolve")
        #expect(NSDictionary(dictionary: original["arguments"] as! [String: Any]) == NSDictionary(dictionary: resolution["arguments"] as! [String: Any]))
    }

    @Test func staleSuccessfulAttributionReplayRequiresFreshRulesAndAppliedBasisReceipt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let epoch = UUID().uuidString.lowercased(), owner = String(repeating: "a", count: 64)
        let device = String(repeating: "b", count: 64), oldRules = String(repeating: "c", count: 64), newRules = String(repeating: "d", count: 64)
        let url = root.appending(path: "ledger.json")
        var ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, deviceID: device, frozenSnapshot: nil)
        let empty = AnchorHostedReplicaPage(changes: [], nextCursor: 0, hasMore: false)
        try ledger.reservePage(empty)
        try ledger.acceptBootstrapPage(empty)
        try ledger.acceptBootstrapApplied()
        try ledger.acceptPrivateBootstrapComplete(fingerprint: oldRules)
        let label = AnchorHostedVersionedRecord(kind: "quarterActivityAttribution", id: "focusSession/fixture", payload: "{}",
            version: UUID().uuidString.lowercased(), modifiedAt: 1)
        let preference = AnchorHostedVersionedRecord(kind: "quarterGoalPreference", id: "automaticReview", payload: "{}",
            version: UUID().uuidString.lowercased(), modifiedAt: 2)
        let labelReceipt = AnchorHostedReplicaLedger.SemanticReceipt(state: "applied", records: [label], sequence: 1,
            logicalTimer: nil, deviceEffectsConfirmed: nil)
        let basisReceipt = AnchorHostedReplicaLedger.SemanticReceipt(state: "applied", records: [preference], sequence: 2,
            logicalTimer: nil, deviceEffectsConfirmed: nil)
        let page = AnchorHostedReplicaPage(changes: [.init(sequence: 1, record: label), .init(sequence: 2, record: preference)], nextCursor: 2, hasMore: false)
        let transport = Transport(current: try authority(epoch: epoch), replies: [.lost,
            .success(try JSONEncoder().encode(labelReceipt)), .success(try JSONEncoder().encode(basisReceipt)),
            .success(try JSONEncoder().encode(page))])
        var engine = AnchorHostedReplication(ledger: ledger, transport: transport)
        // Legacy reservation: no provenance on the exact wire; the durable
        // private bootstrap baseline remains the conservative comparison.
        do {
            _ = try await engine.semantic(name: "anchor_hosted_execute", arguments: [
                "action": "set_quarter_activity_attributions", "requestId": UUID().uuidString.lowercased(), "confirm": true,
            ], confirmed: true)
            Issue.record("Expected lost response")
        } catch { #expect(ledger.pendingSemantic?.isAutomatic == true) }
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, deviceID: device, frozenSnapshot: nil)
        engine = AnchorHostedReplication(ledger: ledger, transport: transport)
        let reserved = ledger.pendingSemantic
        do {
            _ = try await engine.semantic(name: "anchor_hosted_timer_command", arguments: [
                "action": "start_focus", "requestId": UUID().uuidString.lowercased(), "confirm": true,
            ], confirmed: true)
            Issue.record("A new explicit command replaced an uncertain automatic reservation")
        } catch { #expect(ledger.pendingSemantic == reserved) }
        #expect(await transport.requests().count == 1)
        for wrongDevice in [nil, String(repeating: "e", count: 64)] {
            do {
                _ = try await engine.retryPendingSemantic(verifiedDeviceID: wrongDevice, verifiedPrivateRuleFingerprint: newRules)
                Issue.record("Replayed under another grant")
            } catch { #expect(ledger.pendingSemantic != nil) }
        }
        do {
            _ = try await engine.retryPendingSemantic(verifiedDeviceID: device)
            Issue.record("Replayed without fresh private-rule proof")
        } catch { #expect(ledger.pendingSemantic != nil) }
        #expect(await transport.requests().count == 1)
        #expect(try await engine.retryPendingSemantic(verifiedDeviceID: device, verifiedPrivateRuleFingerprint: newRules) == labelReceipt)
        let replay = await transport.requests()
        #expect(replay[0] == replay[1] && ledger.privateRuleInvalidationPending)
        #expect(throws: AnchorHostedReplicaLedger.LedgerError.invalidState) { try ledger.acceptPrivateQuarterRuleFingerprint(newRules) }
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, deviceID: device, frozenSnapshot: nil)
        engine = AnchorHostedReplication(ledger: ledger, transport: transport)
        #expect(ledger.privateRuleInvalidationPending)
        let receipt = try await engine.automaticSemantic(.privateBasisInvalidation, arguments: [
            "action": "set_quarter_goal_review", "requestId": UUID().uuidString.lowercased(), "confirm": true,
        ])
        #expect(receipt == basisReceipt)
        #expect(throws: AnchorHostedReplicaLedger.LedgerError.invalidState) { try ledger.acceptPrivateQuarterRuleFingerprint(newRules, through: 2) }
        #expect(try await engine.pullNext(minimumSequence: 2, apply: { _ in }) == false)
        try ledger.acceptPrivateQuarterRuleFingerprint(newRules, through: 2)
        #expect(!ledger.privateRuleInvalidationPending && ledger.privateQuarterRuleFingerprint == newRules)
    }

    @Test func settledReplicaSkipsEmptyFeedButTimerAndReceiptHighWaterMarkStillPull() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let epoch = UUID().uuidString.lowercased(), owner = String(repeating: "a", count: 64)
        let url = root.appending(path: "ledger.json")
        let ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        let timer = AnchorHostedVersionedRecord(kind: "timerState", id: "active",
            payload: #"{"activeSessionID":null,"planBlockID":null,"capturePending":false}"#,
            version: UUID().uuidString.lowercased(), modifiedAt: 0)
        #expect(ledger.needsFeed(through: 1))
        let initial = AnchorHostedReplicaPage(changes: [.init(sequence: 1, record: timer)], nextCursor: 1, hasMore: false)
        try ledger.reservePage(initial)
        try ledger.acceptBootstrapPage(initial)
        try ledger.acceptBootstrapApplied()
        #expect(!ledger.needsFeed(through: 1))
        #expect(ledger.needsFeed(through: 2))
        let empty = AnchorHostedReplicaPage(changes: [], nextCursor: 1, hasMore: false)
        let transport = Transport(current: try authority(epoch: epoch), replies: [
            .success(try JSONEncoder().encode(empty)), .success(try JSONEncoder().encode(empty)),
        ])
        let engine = AnchorHostedReplication(ledger: ledger, transport: transport)
        let before = try Data(contentsOf: url)
        #expect(try await engine.pullNext(minimumSequence: 1, apply: { _ in Issue.record("Empty page applied") }) == false)
        #expect(try Data(contentsOf: url) == before)
        do {
            _ = try await engine.pullNext(minimumSequence: 2, apply: { _ in Issue.record("Incomplete feed applied") })
            Issue.record("A terminal page below confirmed sequence was accepted")
        } catch { #expect(ledger.cursor == 1 && ledger.pendingPage == nil) }
        let running = AnchorHostedVersionedRecord(kind: "timerState", id: "active",
            payload: #"{"activeSessionID":"a","planBlockID":null,"capturePending":false}"#,
            version: UUID().uuidString.lowercased(), modifiedAt: 1)
        let page = AnchorHostedReplicaPage(changes: [.init(sequence: 2, record: running)], nextCursor: 2, hasMore: false)
        try ledger.reservePage(page)
        try ledger.acceptAppliedPage(page)
        #expect(ledger.needsFeed(through: 2))
    }

    @Test func blockedAdmissionNoticeRetainsTransientFailureDetailWithoutDuplicatePrefixes() {
        let reason = "Hosted sync was interrupted. Automatically verifying this device again."
        let notice = AnchorHostedNativeWorkspace.notSubmittedNotice(after: reason)
        #expect(notice == "This action was not sent. " + reason)
        #expect(AnchorHostedNativeWorkspace.notSubmittedNotice(after: notice) == notice)
    }

    @Test func localPlannerOpensBeforeSyncAndSurvivesRepeatedOutages() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let location = AnchorHostedReplicaLocation(base: root)
        let epoch = UUID().uuidString.lowercased()
        let owner = String(repeating: "a", count: 64)
        let device = String(repeating: "b", count: 64)
        let ledger = try AnchorHostedReplicaLedger(url: root.appending(path: "ledger.json"),
            ownerFingerprint: owner, epoch: epoch, deviceID: device, frozenSnapshot: nil)
        let workspace = AnchorHostedNativeWorkspace()
        func reopen() throws -> Bool {
            try workspace.openLocalReplica(owner: owner, epoch: epoch, deviceID: device, location: location)
        }
        #expect(try !reopen())
        do {
            let store = try AnchorHostedReplicaApplier(replicaURL: root.appending(path: "replica.store"))
            let context = store.container.mainContext
            context.insert(PlanBlock(title: "Offline plan", plannedStart: Date(), plannedSeconds: 900))
            try context.save()
        }
        #expect(try !reopen())
        let timer = AnchorHostedVersionedRecord(kind: "timerState", id: "active",
            payload: #"{"activeSessionID":null,"planBlockID":null,"capturePending":false}"#,
            version: UUID().uuidString.lowercased(), modifiedAt: 1)
        let page = AnchorHostedReplicaPage(changes: [.init(sequence: 1, record: timer)], nextCursor: 1, hasMore: false)
        try ledger.reservePage(page)
        try ledger.acceptBootstrapPage(page)
        try AnchorHostedReplicaApplier(replicaURL: root.appending(path: "replica.store")).apply([timer])
        try ledger.acceptBootstrapApplied()
        try ledger.acceptPrivateBootstrapComplete()
        #expect(throws: AnchorHostedReplicaLedger.LedgerError.identityMismatch) {
            try workspace.openLocalReplica(owner: owner, epoch: epoch, deviceID: owner, location: location)
        }
        let elapsed = try ContinuousClock().measure {
            try #require(try reopen())
        }
        #expect(elapsed < .seconds(2))
        let context = try #require(workspace.container?.mainContext)
        #expect(try context.fetch(FetchDescriptor<PlanBlock>()).first?.title == "Offline plan")
        #expect(workspace.status == .ready && workspace.authority == nil)
        for _ in 0..<8 {
            await workspace.perform(background: true, recoverOnTransient: true) {
                #expect(!workspace.blocksJournalInteraction)
                throw HostedJournalError.networkUnavailable
            }
            #expect(workspace.status == .ready && workspace.container?.mainContext === context)
        }
        #expect(workspace.foregroundPollDelay == .seconds(30))
        // The signer can become unavailable during sleep. Keep the verified
        // local session editable without retrying the failed action itself.
        var attempts = 0
        for _ in 0..<3 {
            await workspace.perform(background: true, recoverOnTransient: true) {
                attempts += 1
                throw HostedJournalError.identity(.secureStorageUnavailable)
            }
            #expect(workspace.status == .ready && workspace.container?.mainContext === context)
            #expect(!workspace.isReconnecting && !workspace.blocksJournalInteraction)
        }
        #expect(attempts == 3)
        #expect(workspace.foregroundPollDelay == .seconds(5))
        let plan = try #require(try context.fetch(FetchDescriptor<PlanBlock>()).first)
        let localID = UUID()
        func save(_ update: Date?, minutes: Int) throws {
            try workspace.saveScheduledBlock(id: localID, expectedVersion: nil, originalUpdate: update,
                title: "Edited offline", start: Calendar.current.startOfDay(for: plan.plannedStart), minutes: minutes,
                kind: .focus, flexibility: .flexible, projectID: nil)
        }
        #expect(throws: AnchorCommandError.self) { try save(nil, minutes: 12) }
        try save(nil, minutes: 15)
        let local = try #require(try context.fetch(FetchDescriptor<PlanBlock>()).first { $0.id == localID })
        let initial = local.updatedAt
        try save(initial, minutes: 25)
        #expect(throws: AnchorCommandError.self) { try save(initial, minutes: 30) }
        workspace.suspend()
        await workspace.perform(background: true, recoverOnTransient: true) {
            throw HostedJournalError.identity(.secureStorageUnavailable)
        }
        #expect(workspace.status == .suspended && workspace.container == nil)
        try #require(try reopen())
        let restored = try #require(workspace.container?.mainContext)
        #expect(try restored.fetch(FetchDescriptor<PlanBlock>()).contains { $0.id == localID && $0.title == "Edited offline" && $0.plannedSeconds == 1500 })
        let snapshot = try AnchorHostedProjection(container: try #require(workspace.container),
            storeURL: root.appending(path: "replica.store")).snapshot(migrating: false)
        #expect(try ledger.nativeMutations(snapshot: snapshot).contains { $0.kind == "planBlock" })
        await workspace.perform(background: true, recoverOnTransient: true) {
            throw HostedJournalError.nativeAccessDisabled
        }
        #expect(workspace.status == .suspended && workspace.container == nil)
        #expect(try !reopen())
    }

    @Test func deviceStorageWaitSurvivesLongSleepWithoutAuthorizingAccess() throws {
        var retry = AnchorHostedForegroundRetry()
        for _ in 0..<100 {
            let waiting = retry.waitForStorage(ifUnavailable: HostedJournalError.identity(.secureStorageUnavailable))
            #expect(waiting)
            #expect(retry.waitingForStorage)
            #expect(retry.delay == .seconds(5))
        }
        #expect(retry.failures == 0)
        retry.beginVerification()
        #expect(!retry.waitingForStorage)
        for error in [HostedJournalError.accountMismatch, .nativeAccessDisabled, .identity(.deviceNotAuthorized),
                      .identity(.accountMismatch), .networkUnavailable, .server(code: "conflict", status: 409)] {
            let waiting = retry.waitForStorage(ifUnavailable: error)
            #expect(!waiting)
        }
        #expect(!retry.waitingForStorage)
        let waiting = retry.waitForStorage(ifUnavailable: HostedJournalError.identity(.secureStorageUnavailable))
        #expect(waiting)
        retry.recordFailure()
        retry.reset()
        #expect(!retry.waitingForStorage)
    }

    @Test func prolongedInterruptionStillChecksForRecoveryWithoutOpeningTheReplica() throws {
        var retry = AnchorHostedForegroundRetry()
        for _ in 0..<100 { retry.recordFailure() }
        #expect(retry.needsVerification && retry.delay == .seconds(30))
        retry.reset()
        #expect(!retry.needsVerification)
    }

    @Test func suspensionKeepsPlannerHiddenWhileAwaitingActivation() {
        let workspace = AnchorHostedNativeWorkspace()
        workspace.suspend()
        #expect(workspace.status == .suspended && workspace.container == nil)
        #expect(workspace.isReconnecting)
    }

    @Test func transientRetryBudgetNeverRetriesAuthorizationOrRealConflict() {
        var retry = AnchorHostedForegroundRetry()
        #expect(AnchorHostedForegroundRetry.isTransient(HostedJournalError.networkUnavailable))
        #expect(AnchorHostedForegroundRetry.isTransient(HostedJournalError.server(code: "busy", status: 409)))
        #expect(AnchorHostedForegroundRetry.isTransient(HostedJournalError.identity(.operationInProgress)))
        #expect(AnchorHostedForegroundRetry.isTransient(HostedJournalError.identity(.busy)))
        #expect(AnchorHostedForegroundRetry.isTransient(HostedJournalError.invalidResponse))
        for error in [HostedJournalError.accountMismatch, .nativeAccessDisabled, .identity(.deviceNotAuthorized), .identity(.accountMismatch),
                      .server(code: "consent_changed", status: 409), .server(code: "conflict", status: 409)] {
            #expect(!AnchorHostedForegroundRetry.isTransient(error))
        }
        retry.recordFailure()
        retry.reset()
        #expect(retry.delay == .seconds(5))
    }
}
#endif
