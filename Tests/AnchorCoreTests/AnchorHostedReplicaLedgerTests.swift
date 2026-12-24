#if !os(watchOS)
import Foundation
import Testing
@testable import AnchorCore

@Suite("Hosted Anchor per-device durable replication") @MainActor struct AnchorHostedReplicaLedgerTests {
    private let owner = String(repeating: "a", count: 64)
    private func uuid() -> String { UUID().uuidString.lowercased() }
    private func row(kind: String = "savedTag", id: String, payload: String?, modifiedAt: Int64)
        -> AnchorHostedVersionedRecord
    { AnchorHostedVersionedRecord(kind: kind, id: id, payload: payload, version: uuid(), modifiedAt: modifiedAt) }
    private func fixtureURL() -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "replica.json")
    }


    private func focusLedger(url: URL, epoch: String) throws -> AnchorHostedReplicaLedger {
        let ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        let timer = row(kind: "timerState", id: "active", payload: "{}", modifiedAt: 1)
        let page = AnchorHostedReplicaPage(changes: [.init(sequence: 1, record: timer)], nextCursor: 1, hasMore: false)
        try ledger.reservePage(page)
        try ledger.acceptBootstrapPage(page)
        try ledger.acceptBootstrapApplied()
        return ledger
    }

    @Test func focusActionsAreVisibleBeforeAnyResponseAndSurviveReopen() throws {
        let url = fixtureURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let epoch = uuid()
        var ledger = try focusLedger(url: url, epoch: epoch)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let plan = UUID()
        let planVersion = uuid()
        let action = HostedFocusAction.start(intent: "Read", minutes: 25, goal: nil, project: nil, tags: [],
                                             block: plan, planVersion: planVersion)
        try ledger.enqueueFocus(action, current: nil, expected: nil, privateNote: nil, now: start)
        let active = try #require(ledger.focusQueue?.display)
        #expect(active.account.remaining(at: start.addingTimeInterval(4)) == 1496)
        #expect(throws: AnchorHostedReplicaLedger.LedgerError.invalidState) {
            try ledger.enqueueFocus(action, current: nil, expected: nil, privateNote: nil, now: start)
        }
        func send(_ change: HostedFocusAction, _ offset: Double, note: String? = nil) throws {
            try ledger.enqueueFocus(change, current: nil, expected: active.id, privateNote: note,
                                    now: start.addingTimeInterval(offset))
        }
        try send(.pause, 10)
        #expect(ledger.focusQueue?.display?.account.elapsed(at: start.addingTimeInterval(20)) == 10)
        try send(.resume, 20)
        #expect(ledger.focusQueue?.display?.capturePending == true)
        #expect(throws: AnchorHostedReplicaLedger.LedgerError.invalidState) { try send(.end, 21) }
        try send(.dismissCapture, 21)
        try send(.extend, 22)
        #expect(ledger.focusQueue?.display?.account.remaining(at: start.addingTimeInterval(25)) == 1785)
        try send(.capture(id: UUID(), kind: nil, tags: [], continuing: true), 25, note: "LOCAL_NOTE")
        try send(.end, 30)
        #expect(ledger.focusQueue?.display == nil)
        #expect(ledger.pendingSemantic == nil)
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        let queue = try #require(ledger.focusQueue)
        #expect(queue.commands.count == 7)
        let args = try queue.arguments()
        #expect(args["planBlockID"] as? String == plan.uuidString.lowercased())
        #expect(args["expectedPlanVersion"] as? String == planVersion)
        let pending = try ledger.reserveSemantic(name: "anchor_hosted_timer_command", arguments: args)
        #expect(!String(decoding: pending.bytes, as: UTF8.self).contains("LOCAL_NOTE"))
        let timer = row(kind: "timerState", id: "active", payload: "{}", modifiedAt: 2)
        let session = row(kind: "focusSession", id: active.id.uuidString.lowercased(), payload: "{}", modifiedAt: 2)
        try ledger.acceptSemantic(.init(state: "applied", records: [session, timer], sequence: 3,
                                         logicalTimer: true, deviceEffectsConfirmed: false))
        let pause = try #require(ledger.focusQueue).arguments()
        #expect(pause["action"] as? String == "pause_focus")
        #expect(pause["expectedTimerVersion"] as? String == timer.version)
        #expect(pause["expectedSessionVersion"] as? String == session.version)
        let rejected = try ledger.reserveSemantic(name: "anchor_hosted_timer_command", arguments: pause)
        try ledger.rejectSemantic(requestID: rejected.requestId)
        #expect(ledger.focusQueue == nil)
        #expect(ledger.rejectedPrivateSemanticNotes.map(\.note) == ["LOCAL_NOTE"])
    }

    @Test func focusProjectionRetiresOnlyAfterTheReceiptReachesTheReplica() throws {
        let url = fixtureURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let ledger = try focusLedger(url: url, epoch: uuid())
        let start = HostedFocusAction.start(intent: "Write", minutes: 0, goal: nil, project: nil, tags: [],
                                            block: nil, planVersion: nil)
        try ledger.enqueueFocus(start, current: nil, expected: nil, privateNote: nil, now: Date())
        let queue = try #require(ledger.focusQueue)
        let active = try #require(queue.display)
        #expect(active.account.isOpenEnded)
        _ = try ledger.reserveSemantic(name: "anchor_hosted_timer_command", arguments: queue.arguments())
        let timer = row(kind: "timerState", id: "active", payload: "{}", modifiedAt: 2)
        let session = row(kind: "focusSession", id: active.id.uuidString.lowercased(), payload: "{}", modifiedAt: 2)
        try ledger.acceptSemantic(.init(state: "applied", records: [session, timer], sequence: 3,
                                         logicalTimer: true, deviceEffectsConfirmed: false))
        try ledger.reconcileFocus()
        #expect(ledger.focusQueue?.display == active)
        let page = AnchorHostedReplicaPage(changes: [.init(sequence: 2, record: session), .init(sequence: 3, record: timer)],
                                            nextCursor: 3, hasMore: false)
        try ledger.reservePage(page)
        try ledger.acceptAppliedPage(page)
        try ledger.reconcileFocus()
        #expect(ledger.focusQueue == nil)
    }

    @Test func privateBootstrapPersistsObservedRuleBaselineAtomically() throws {
        let url = fixtureURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let epoch = uuid()
        var ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        let page = AnchorHostedReplicaPage(changes: [], nextCursor: 0, hasMore: false)
        try ledger.reservePage(page)
        try ledger.acceptBootstrapPage(page)
        try ledger.acceptBootstrapApplied()
        try ledger.acceptPrivateBootstrapComplete(fingerprint: "fixture-private-baseline")
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        #expect(ledger.privateBootstrapComplete)
        #expect(ledger.privateQuarterRuleFingerprint == "fixture-private-baseline")
    }

    @Test func opensPreRecoveryLedgerWithExactPendingCommit() throws {
        let url = fixtureURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let epoch = uuid()
        var ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        let empty = AnchorHostedReplicaPage(changes: [], nextCursor: 0, hasMore: false)
        try ledger.reservePage(empty)
        try ledger.acceptBootstrapPage(empty)
        try ledger.acceptBootstrapApplied()
        let mutation = AnchorHostedReplicaMutation(
            kind: "savedTag", id: uuid(), expectedVersion: nil, payload: #"{"name":"Pending"}"#)
        let pending = try ledger.reserveCommit([mutation])
        var oldState = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        for key in [
            "rejectedPrivateSemanticNotes", "appliedPrivateSemanticNote", "rejectedCommitCode",
            "materializationContinuation",
        ] { oldState.removeValue(forKey: key) }
        try JSONSerialization.data(withJSONObject: oldState).write(to: url, options: .atomic)
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        #expect(ledger.rejectedPrivateSemanticNotes.isEmpty)
        #expect(ledger.pendingCommit == pending)
        #expect(try ledger.reserveCommit([mutation]) == pending)
    }

    @Test func reviewPrivateNoteRequiresExactReturnedLiveReviewVersion() throws {
        let url = fixtureURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let ledger = try AnchorHostedReplicaLedger(
            url: url, ownerFingerprint: owner, epoch: uuid(), frozenSnapshot: nil)
        let empty = AnchorHostedReplicaPage(changes: [], nextCursor: 0, hasMore: false)
        try ledger.reservePage(empty)
        try ledger.acceptBootstrapPage(empty)
        try ledger.acceptBootstrapApplied()
        let id = uuid()
        _ = try ledger.reserveSemantic(
            name: "anchor_hosted_execute",
            arguments: ["action": "save_time_log", "requestId": uuid(), "confirm": true, "id": id],
            privateNote: "Private draft")
        let block = row(kind: "planBlock", id: id, payload: "{}", modifiedAt: 1)
        let review = row(kind: "actualEntry", id: id, payload: "{}", modifiedAt: 2)
        try ledger.acceptSemantic(
            .init(
                state: "applied", records: [block, review], sequence: 2, logicalTimer: nil, deviceEffectsConfirmed: nil)
        )
        let draft = try #require(ledger.appliedPrivateSemanticNote)
        #expect(draft.committedReviewVersion == review.version)
        #expect(!ledger.isCurrentReviewReceipt(for: draft))
        let page = AnchorHostedReplicaPage(
            changes: [.init(sequence: 1, record: block), .init(sequence: 2, record: review)], nextCursor: 2,
            hasMore: false)
        try ledger.reservePage(page)
        try ledger.acceptAppliedPage(page)
        #expect(ledger.isCurrentReviewReceipt(for: draft))
        let newer = row(kind: "actualEntry", id: id, payload: "{}", modifiedAt: 3)
        let changed = AnchorHostedReplicaPage(
            changes: [.init(sequence: 3, record: newer)], nextCursor: 3, hasMore: false)
        try ledger.reservePage(changed)
        try ledger.acceptAppliedPage(changed)
        #expect(!ledger.isCurrentReviewReceipt(for: draft))
    }

    @Test func localEditAfterPrivateInvalidationStillRequiresExactOutboxVersion() throws {
        let url = fixtureURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: uuid(), frozenSnapshot: nil)
        let id = uuid()
        let original = try AnchorHostedRecord(kind: "savedTag", id: id, fields: ["name": "Before"])
        let before = row(id: id, payload: original.payload, modifiedAt: 1)
        let initial = AnchorHostedReplicaPage(changes: [.init(sequence: 1, record: before)], nextCursor: 1, hasMore: false)
        try ledger.reservePage(initial)
        try ledger.acceptBootstrapPage(initial)
        try ledger.acceptBootstrapApplied()
        #expect(try ledger.nativeMutations(snapshot: [original]).isEmpty)
        _ = try ledger.reserveSemantic(name: "anchor_hosted_execute", arguments: [
            "action": "set_quarter_goal_review", "requestId": uuid(), "confirm": true,
            "quarter": "2027Q1", "enabled": true, "expectedVersion": NSNull(),
        ])
        let preference = row(kind: "quarterGoalPreference", id: "automaticReview", payload: #"{"enabled":true}"#, modifiedAt: 2)
        try ledger.acceptSemantic(.init(state: "applied", records: [preference], sequence: 2,
                                        logicalTimer: nil, deviceEffectsConfirmed: nil))
        // A local edit that completed during private synchronization is
        // still uncommitted despite the successful preference receipt.
        let changed = try AnchorHostedRecord(kind: "savedTag", id: id, fields: ["name": "Local edit"])
        let outstanding = try ledger.nativeMutations(snapshot: [changed])
        #expect(outstanding.count == 1)
        #expect(outstanding.first?.expectedVersion == before.version)
        #expect(outstanding.first?.payload == changed.payload)
        let pending = try ledger.reserveCommit(outstanding)
        #expect(pending.mutations == outstanding)
        #expect(ledger.cursor == 1)
    }

    @Test func exactStageAndActivationRecoverWithSameReservation() throws {
        let url = fixtureURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let epoch = uuid()
        let id = uuid()
        let snapshot = [try AnchorHostedRecord(kind: "savedTag", id: id, fields: ["name": "Fixture"])]
        var ledger = try AnchorHostedReplicaLedger(
            url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: snapshot)
        let pending = try #require(try ledger.reserveStageBatch())
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        #expect(try ledger.reserveStageBatch() == pending)
        let record = row(id: id, payload: snapshot[0].payload, modifiedAt: 0)
        #expect(throws: AnchorHostedReplicaLedger.LedgerError.inconsistentReceipt) {
            try ledger.acceptStage(.init(records: [record], sequence: 2))
        }
        try ledger.acceptStage(.init(records: [record], sequence: 1))
        #expect(try ledger.reserveStageBatch() == nil)
        let manifest = try ledger.reserveActivation()
        #expect(manifest.count == 1)
        #expect(manifest.digest == AnchorHostedProjection.manifest(snapshot))
        try ledger.suspend()
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        try ledger.resumeAfterVerifiedAuthority(epoch: epoch, active: true, nativeAllowed: true)
        #expect(ledger.phase == .active)
        #expect(ledger.cursor == 0)
        #expect(ledger.version(kind: "savedTag", id: id) == record.version)
        #expect(throws: AnchorHostedReplicaLedger.LedgerError.identityMismatch) {
            try AnchorHostedReplicaLedger(
                url: url, ownerFingerprint: String(repeating: "b", count: 64), epoch: epoch, frozenSnapshot: nil)
        }
    }

    @Test func outboxAndFeedCrashRecoverWithoutRewritingNewerReceipt() throws {
        let url = fixtureURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let epoch = uuid()
        let id = uuid()
        var ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        let first = row(id: id, payload: #"{"name":"First"}"#, modifiedAt: 1)
        let firstPage = AnchorHostedReplicaPage(
            changes: [.init(sequence: 1, record: first)], nextCursor: 1, hasMore: false)
        try ledger.reservePage(firstPage)
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        #expect(ledger.cursor == 0)
        #expect(ledger.pendingPage == firstPage)
        #expect(try ledger.pendingPageRecords() == [first])
        try ledger.acceptBootstrapPage(firstPage)
        #expect(ledger.bootstrapReady)
        #expect(try ledger.bootstrapRecords() == [first])
        try ledger.acceptBootstrapApplied()
        let mutation = AnchorHostedReplicaMutation(
            kind: "savedTag", id: id, expectedVersion: first.version, payload: #"{"name":"Edited"}"#)
        let pending = try ledger.reserveCommit([mutation])
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        #expect(try ledger.reserveCommit([mutation]) == pending)
        #expect(throws: AnchorHostedReplicaLedger.LedgerError.pendingRequest) {
            try ledger.reserveCommit([.init(kind: "savedTag", id: uuid(), expectedVersion: nil, payload: nil)])
        }
        let edited = row(id: id, payload: mutation.payload, modifiedAt: 3)
        try ledger.acceptCommit(.init(records: [edited], sequence: 3))
        #expect(ledger.cursor == 1)
        let intervening = row(id: id, payload: #"{"name":"Earlier"}"#, modifiedAt: 2)
        let nextPage = AnchorHostedReplicaPage(
            changes: [.init(sequence: 2, record: intervening), .init(sequence: 3, record: edited)], nextCursor: 3,
            hasMore: false)
        try ledger.reservePage(nextPage)
        #expect(try ledger.pendingPageRecords().isEmpty)
        try ledger.acceptAppliedPage(nextPage)
        #expect(ledger.cursor == 3)
        #expect(ledger.version(kind: "savedTag", id: id) == edited.version)
        #expect(throws: AnchorHostedReplicaLedger.LedgerError.inconsistentReceipt) {
            try ledger.reserveCommit([mutation])
        }
        try ledger.suspend()
        #expect(throws: AnchorHostedReplicaLedger.LedgerError.identityMismatch) {
            try ledger.resumeAfterVerifiedAuthority(epoch: epoch, active: true, nativeAllowed: false)
        }
        #expect(ledger.phase == .suspended)
    }
    @Test func bootstrapAcrossDependenciesAndSemanticReservationSurviveRestart() throws {
        let url = fixtureURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let epoch = uuid()
        let parent = uuid()
        let child = uuid()
        var ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        let dependent = row(kind: "distraction", id: child, payload: #"{"kindRaw":null}"#, modifiedAt: 1)
        let first = AnchorHostedReplicaPage(
            changes: [.init(sequence: 1, record: dependent)], nextCursor: 1, hasMore: true)
        try ledger.reservePage(first)
        try ledger.acceptBootstrapPage(first)
        #expect(!ledger.bootstrapReady)
        #expect(!ledger.bootstrapComplete)
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        let parentRecord = row(kind: "focusSession", id: parent, payload: #"{"intent":"Fixture"}"#, modifiedAt: 2)
        let second = AnchorHostedReplicaPage(
            changes: [.init(sequence: 2, record: parentRecord)], nextCursor: 2, hasMore: false)
        try ledger.reservePage(second)
        try ledger.acceptBootstrapPage(second)
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        #expect(ledger.bootstrapReady)
        #expect(Set(try ledger.bootstrapRecords().map(\.id)) == Set([parent, child]))
        try ledger.acceptBootstrapApplied()
        #expect(ledger.bootstrapComplete)
        let id = uuid()
        let args: [String: Any] = [
            "action": "start_focus", "requestId": id, "confirm": true, "sessionID": uuid(),
            "expectedTimerVersion": uuid(), "minutes": 1, "intent": "Fixture",
        ]
        let pending = try ledger.reserveSemantic(name: "anchor_hosted_timer_command", arguments: args)
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        #expect(ledger.pendingSemantic == pending)
        #expect(try ledger.reserveSemantic(name: pending.name, arguments: args) == pending)
        let timer = row(kind: "timerState", id: "active", payload: #"{"capturePending":false}"#, modifiedAt: 3)
        #expect(throws: AnchorHostedReplicaLedger.LedgerError.inconsistentReceipt) {
            try ledger.acceptSemantic(
                .init(state: "applied", records: [timer], sequence: 3, logicalTimer: true, deviceEffectsConfirmed: true)
            )
        }
        try ledger.acceptSemantic(
            .init(state: "applied", records: [timer], sequence: 3, logicalTimer: true, deviceEffectsConfirmed: false))
        #expect(ledger.version(kind: "timerState", id: "active") == nil)
        let applied = AnchorHostedReplicaPage(
            changes: [.init(sequence: 3, record: timer)], nextCursor: 3, hasMore: false)
        try ledger.reservePage(applied)
        #expect(try ledger.pendingPageRecords() == [timer])
        try ledger.acceptAppliedPage(applied)
        #expect(ledger.version(kind: "timerState", id: "active") == timer.version)
    }

    @Test func recurrenceUsesExplicitContinuationReceipt() throws {
        let url = fixtureURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let epoch = uuid()
        var ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        let empty = AnchorHostedReplicaPage(changes: [], nextCursor: 0, hasMore: false)
        try ledger.reservePage(empty)
        try ledger.acceptBootstrapPage(empty)
        try ledger.acceptBootstrapApplied()
        _ = try ledger.reserveSemantic(
            name: "anchor_hosted_execute",
            arguments: [
                "action": "materialize_day", "requestId": uuid(), "confirm": true, "day": "2026-12-23",
                "timeZone": "Asia/Kolkata",
            ])
        #expect(throws: AnchorHostedReplicaLedger.LedgerError.inconsistentReceipt) {
            try ledger.acceptSemantic(
                .init(state: "applied", records: [], sequence: 0, logicalTimer: nil, deviceEffectsConfirmed: nil))
        }
        try ledger.acceptSemantic(
            .init(
                state: "applied", records: [], sequence: 0, logicalTimer: nil, deviceEffectsConfirmed: nil,
                hasMore: true))
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        #expect(ledger.materializationContinuation == .init(day: "2026-12-23", timeZone: "Asia/Kolkata"))
        _ = try ledger.reserveSemantic(
            name: "anchor_hosted_execute",
            arguments: [
                "action": "materialize_day", "requestId": uuid(), "confirm": true, "day": "2026-12-23",
                "timeZone": "Asia/Kolkata",
            ])
        try ledger.acceptSemantic(
            .init(
                state: "applied", records: [], sequence: 0, logicalTimer: nil, deviceEffectsConfirmed: nil,
                hasMore: false))
        #expect(ledger.materializationContinuation == nil)
        #expect(ledger.pendingSemantic == nil)
    }

    @Test func semanticPrivateNotesNeverEnterSignedPayloadAndSurviveReceiptRestart() throws {
        let url = fixtureURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let epoch = uuid()
        var ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        let empty = AnchorHostedReplicaPage(changes: [], nextCursor: 0, hasMore: false)
        try ledger.reservePage(empty)
        try ledger.acceptBootstrapPage(empty)
        try ledger.acceptBootstrapApplied()
        for kind in ["planBlock", "distraction"] {
            let id = uuid()
            let requestID = uuid()
            let isLog = kind == "planBlock"
            let name = isLog ? "anchor_hosted_execute" : "anchor_hosted_timer_command"
            let args: [String: Any] = [
                "requestId": requestID, "confirm": true, "action": isLog ? "save_time_log" : "record_distraction",
                isLog ? "id" : "distractionID": id,
            ]
            let note = "PRIVATE_FIXTURE_NOTE_" + kind
            let reservation = try ledger.reserveSemantic(name: name, arguments: args, privateNote: note)
            #expect(!String(decoding: reservation.bytes, as: UTF8.self).contains(note))
            #expect(reservation.privateSemanticNote?.note == note)
            ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
            #expect(ledger.pendingSemantic == reservation)
            let record = row(kind: kind, id: id, payload: "{}", modifiedAt: 1)
            try ledger.acceptSemantic(
                .init(
                    state: "applied", records: [record], sequence: 1, logicalTimer: isLog ? nil : true,
                    deviceEffectsConfirmed: isLog ? nil : false))
            ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
            #expect(ledger.appliedPrivateSemanticNote?.note == note)
            #expect(ledger.appliedPrivateSemanticNote?.recordID.uuidString.lowercased() == id)
            #expect(ledger.pendingSemantic == nil)
            try ledger.acceptPrivateNoteApplied(requestID: requestID)
            #expect(ledger.appliedPrivateSemanticNote == nil)
        }
    }

    @Test func definitiveLocalConflictSurvivesRestartAndFreshGenerationPreservesOldDraft() throws {
        let url = fixtureURL()
        let root = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let epoch = uuid()
        let location = AnchorHostedReplicaLocation(base: root)
        #expect(try location.current() == root)
        var ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        let record = row(id: uuid(), payload: #"{"name":"Original"}"#, modifiedAt: 1)
        let page = AnchorHostedReplicaPage(changes: [.init(sequence: 1, record: record)], nextCursor: 1, hasMore: false)
        try ledger.reservePage(page)
        try ledger.acceptBootstrapPage(page)
        try ledger.acceptBootstrapApplied()
        let draft = AnchorHostedReplicaMutation(
            kind: record.kind, id: record.id, expectedVersion: record.version, payload: #"{"name":"Unsynced change"}"#)
        let request = try ledger.reserveCommit([draft])
        try ledger.markCommitRejected(requestID: request.requestId, code: "conflict")
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        #expect(ledger.pendingCommit == request)
        #expect(ledger.rejectedCommitCode == "conflict")
        #expect(throws: AnchorHostedReplicaLedger.LedgerError.rejectedCommit) { try ledger.reserveCommit([draft]) }
        #expect(throws: AnchorHostedReplicaLedger.LedgerError.rejectedCommit) {
            try ledger.nativeMutations(snapshot: [])
        }
        try location.selectFresh(rejectedRequestID: request.requestId, expectedCurrent: root)
        let selected = try location.current()
        #expect(selected != root)
        let fresh = try AnchorHostedReplicaLedger(
            url: selected.appending(path: "replica.json"), ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        #expect(fresh.cursor == 0)
        #expect(fresh.pendingCommit == nil)
        #expect(!fresh.bootstrapComplete)
        let retained = try AnchorHostedReplicaLedger(
            url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        #expect(retained.pendingCommit == request)
        #expect(retained.rejectedCommitCode == "conflict")
        #expect(throws: AnchorHostedReplicaLedger.LedgerError.identityMismatch) {
            try location.selectFresh(rejectedRequestID: request.requestId, expectedCurrent: root)
        }
    }

    @Test func recoversCommittedLocalDraftWhenOutboxReservationWasNotYetWritten() throws {
        let url = fixtureURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let epoch = uuid()
        let id = uuid()
        var ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        let old = row(id: id, payload: #"{"name":"Before","tintIndex":0}"#, modifiedAt: 1)
        let page = AnchorHostedReplicaPage(changes: [.init(sequence: 1, record: old)], nextCursor: 1, hasMore: false)
        try ledger.reservePage(page)
        try ledger.acceptBootstrapPage(page)
        try ledger.acceptBootstrapApplied()
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        let local = try AnchorHostedRecord(kind: "savedTag", id: id, fields: ["tintIndex": 0, "name": "After"])
        let recovered = try ledger.nativeMutations(snapshot: [local])
        #expect(recovered.count == 1)
        #expect(recovered[0].expectedVersion == old.version)
        let request = try ledger.reserveCommit(recovered)
        ledger = try AnchorHostedReplicaLedger(url: url, ownerFingerprint: owner, epoch: epoch, frozenSnapshot: nil)
        #expect(try ledger.nativeMutations(snapshot: [local]) == request.mutations)
        #expect(try ledger.reserveCommit(recovered) == request)
    }
    @Test func onlyUnactivatedStagingReservationCanRecoverToDistinctDeviceGrant() throws {
        let old = fixtureURL()
        let new = fixtureURL()
        let other = fixtureURL()
        defer {
            for url in [old, new, other] { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        }
        let epoch = uuid()
        let first = String(repeating: "b", count: 64)
        let second = String(repeating: "c", count: 64)
        let snapshot = [
            try AnchorHostedRecord(
                kind: "timerState", id: "active",
                fields: ["activeSessionID": NSNull(), "planBlockID": NSNull(), "capturePending": false])
        ]
        let ledger = try AnchorHostedReplicaLedger(
            url: old, ownerFingerprint: owner, epoch: epoch, deviceID: first, frozenSnapshot: snapshot)
        let pending = try #require(try ledger.reserveStageBatch())
        try AnchorHostedReplicaLedger.recoverStaging(
            from: old, to: new, ownerFingerprint: owner, epoch: epoch, oldDeviceID: first, newDeviceID: second)
        let recovered = try AnchorHostedReplicaLedger(
            url: new, ownerFingerprint: owner, epoch: epoch, deviceID: second, frozenSnapshot: nil)
        #expect(try recovered.reserveStageBatch() == pending)
        #expect(throws: AnchorHostedReplicaLedger.LedgerError.identityMismatch) {
            try AnchorHostedReplicaLedger(
                url: new, ownerFingerprint: owner, epoch: epoch, deviceID: first, frozenSnapshot: nil)
        }
        let record = row(kind: "timerState", id: "active", payload: snapshot[0].payload, modifiedAt: 0)
        try recovered.acceptStage(.init(records: [record], sequence: 1))
        _ = try recovered.reserveActivation()
        try recovered.acceptActivation(confirmedEpoch: epoch)
        #expect(throws: AnchorHostedReplicaLedger.LedgerError.identityMismatch) {
            try AnchorHostedReplicaLedger.recoverStaging(
                from: new, to: other, ownerFingerprint: owner, epoch: epoch, oldDeviceID: second, newDeviceID: first)
        }
    }
}
#endif
