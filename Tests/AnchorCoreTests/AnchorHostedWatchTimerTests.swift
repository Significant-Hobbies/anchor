import Foundation
import PersonalSyncKit
import Testing
@testable import AnchorCore

private actor WatchTimerTransportFixture: AnchorWatchHostedTransport {
    let epoch = UUID().uuidString.lowercased()
    let device = String(repeating: "d", count: 64)
    private let timestamp = "2026-12-23T09:00:00.000Z"
    private var timerVersion = UUID().uuidString.lowercased()
    private var sessionID: String?
    private var sessionVersion: String?
    private var sessionState = "running"
    private var capturePending = false
    private var title = ""
    private var planned = 1500
    private var receipts: [String: Data] = [:]
    private(set) var commandCalls: [Data] = []
    private(set) var appliedCaptures = 0
    private var loseCapture = false
    private var rejectCapture = false
    private var failRevoke = false
    private var disabled = false
    private var revoked = false
    private var forgotten = false
    private var rejectStatusOnly = false

    func localIdentityStatus() async throws -> HostedJournalIdentityStatus {
        forgotten ? .notEnrolled : disabled ? .disabled : .enrolled
    }
    func localIdentityRetired() async throws -> Bool { revoked && disabled }
    func localDeviceID() async throws -> String? { device }
    func authority() async throws -> HostedJournalAuthority {
        if rejectStatusOnly { rejectStatusOnly = false; throw HostedJournalError.server(code: "invalid_device", status: 403) }
        if revoked { disabled = true }
        return try JSONDecoder().decode(HostedJournalAuthority.self, from: JSONSerialization.data(withJSONObject: [
            "epoch": epoch, "consentRevision": 1, "state": "active", "sequence": 1,
            "mcpAllowed": true, "nativeAllowed": !revoked, "nativeRevision": 1,
        ]))
    }
    func joinActiveReplica(ticket: String, beforeFinish: @escaping @Sendable (String) async throws -> Void) async throws -> HostedJournalAuthority {
        try await beforeFinish(device)
        return try await authority()
    }
    func forgetRetiredEnrollment(confirmed: Bool) async throws {
        guard confirmed, revoked else { throw HostedJournalError.enrollmentPending }
        forgotten = true
    }
    func failNextRevoke() { failRevoke = true }
    func remoteRevoke() { revoked = true }
    func rejectNextStatusWithoutRetirement() { rejectStatusOnly = true }
    func replaceSession() {
        sessionID = UUID().uuidString.lowercased(); sessionVersion = UUID().uuidString.lowercased()
        timerVersion = UUID().uuidString.lowercased(); sessionState = "running"; capturePending = false
    }
    func loseNextCapture() { loseCapture = true }
    func rejectNextCapture() { rejectCapture = true }

    private func row(kind: String, id: String, version: String, fields: [String: Any]) throws -> [String: Any] {
        ["kind": kind, "id": id, "version": version, "modifiedAt": 1_700_000_000_000,
         "payload": String(decoding: try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), as: UTF8.self)]
    }

    private func timer() throws -> [String: Any] {
        try row(kind: "timerState", id: "active", version: timerVersion,
                fields: ["activeSessionID": sessionID as Any? ?? NSNull(), "planBlockID": NSNull(), "capturePending": capturePending])
    }

    private func session(id: String, version: String, finished: Bool = false) throws -> [String: Any] {
        try row(kind: "focusSession", id: id, version: version, fields: [
            "intent": title, "plannedSeconds": planned, "bankedSeconds": 30, "startedAt": timestamp,
            "runningSince": sessionState == "running" && !finished ? timestamp : NSNull() as Any,
            "endedAt": finished ? timestamp : NSNull() as Any, "stateRaw": finished ? "finished" : sessionState,
        ])
    }

    func request(_ operation: HostedJournalOperation, payload: Data, confirmed: Bool) async throws -> Data {
        if operation == .revoke, confirmed {
            disabled = true
            if failRevoke { failRevoke = false; throw HostedJournalError.networkUnavailable }
            revoked = true
            return try JSONEncoder().encode(await authority())
        }
        guard !disabled, operation == .semantic, confirmed,
              let envelope = try JSONSerialization.jsonObject(with: payload) as? [String: Any],
              envelope["epoch"] as? String == epoch, let name = envelope["name"] as? String,
              let args = envelope["arguments"] as? [String: Any] else { throw HostedJournalError.invalidPayload }
        switch name {
        case "anchor_hosted_timer_status":
            let active: Any
            if let id = sessionID, let version = sessionVersion { active = try session(id: id, version: version) }
            else { active = NSNull() }
            return try JSONSerialization.data(withJSONObject: [
                "logicalTimer": true, "deviceEffectsConfirmed": false, "timer": try timer(), "session": active,
                "elapsedSeconds": sessionID == nil ? 0 : 30, "deadline": NSNull(),
            ])
        case "anchor_hosted_list_records":
            return try JSONSerialization.data(withJSONObject: ["records": [], "nextAfterID": NSNull(), "sequence": 1])
        case "anchor_hosted_timer_command": break
        default: throw HostedJournalError.invalidPayload
        }
        commandCalls.append(payload)
        guard let request = args["requestId"] as? String, let action = args["action"] as? String,
              let id = args["sessionID"] as? String else { throw HostedJournalError.invalidPayload }
        if let replay = receipts[request] { return replay }
        guard args["expectedTimerVersion"] as? String == timerVersion else {
            throw HostedJournalError.server(code: "conflict", status: 409)
        }
        if action != "start_focus" {
            guard id == sessionID, args["expectedSessionVersion"] as? String == sessionVersion else {
                throw HostedJournalError.server(code: "conflict", status: 409)
            }
        }
        if action == "record_distraction", rejectCapture {
            rejectCapture = false
            throw HostedJournalError.server(code: "conflict", status: 409)
        }
        timerVersion = UUID().uuidString.lowercased()
        var records: [[String: Any]] = []
        switch action {
        case "start_focus":
            sessionID = id; sessionVersion = UUID().uuidString.lowercased(); sessionState = "running"
            title = args["intent"] as? String ?? ""; planned = (args["minutes"] as? Int ?? 25) * 60
            records.append(try session(id: id, version: sessionVersion!))
        case "pause_focus", "resume_focus":
            sessionState = action == "pause_focus" ? "paused" : "running"
            capturePending = action == "resume_focus"
            sessionVersion = UUID().uuidString.lowercased()
            records.append(try session(id: id, version: sessionVersion!))
        case "dismiss_capture":
            capturePending = false
        case "record_distraction":
            guard let distraction = args["distractionID"] as? String else { throw HostedJournalError.invalidPayload }
            records.append(try row(kind: "distraction", id: distraction, version: UUID().uuidString.lowercased(),
                fields: ["sessionID": id, "kindRaw": args["kind"] ?? NSNull(), "didReturnToFocus": true]))
            capturePending = false
            appliedCaptures += 1
        case "end_focus":
            records.append(try session(id: id, version: UUID().uuidString.lowercased(), finished: true))
            sessionID = nil; sessionVersion = nil; capturePending = false
        default: throw HostedJournalError.invalidPayload
        }
        records.append(try timer())
        let reply = try JSONSerialization.data(withJSONObject: ["state": "applied", "logicalTimer": true,
            "deviceEffectsConfirmed": false, "records": records, "sequence": 2])
        receipts[request] = reply
        if action == "record_distraction", loseCapture {
            loseCapture = false
            throw HostedJournalError.networkUnavailable
        }
        return reply
    }
}

private actor WatchPrivateNotesFixture {
    private(set) var delivered: [AnchorPrivateAnnotationRevision] = []
    func push(_ note: AnchorPrivateAnnotationRevision, owner: String) {
        delivered.append(note)
    }
}

@Suite("Hosted Watch timer") @MainActor struct AnchorHostedWatchTimerTests {
    private let owner = String(repeating: "a", count: 64)

    @Test func exactTimerLifecycleAndLostCaptureReceiptNeverReplayOrExportPrivateText() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = WatchTimerTransportFixture()
        let privateNotes = WatchPrivateNotesFixture()
        let timer = AnchorHostedWatchTimer(transport: transport, ownerProof: { String(repeating: "a", count: 64) },
            location: root, privateDelivery: { await privateNotes.push($0, owner: $1) })
        await timer.restore()
        #expect(timer.state == .ready)
        #expect(timer.snapshot?.session == nil)
        await timer.start(intent: "Synthetic focus", minutes: 25)
        #expect(timer.snapshot?.session?.state == .running)
        await timer.pause()
        #expect(timer.snapshot?.session?.state == .paused)
        await timer.resume()
        #expect(timer.snapshot?.capturePending == true)
        await transport.loseNextCapture()
        #expect(await !timer.capture(note: "PRIVATE_WATCH_DICTATION"))
        #expect(timer.state == .unavailable)
        #expect(await privateNotes.delivered.isEmpty)

        // New controller models a process restart with the same device
        // identity and exact previously reserved private payload.
        let restored = AnchorHostedWatchTimer(transport: transport, ownerProof: { String(repeating: "a", count: 64) },
            location: root, privateDelivery: { await privateNotes.push($0, owner: $1) })
        await restored.restore()
        #expect(restored.state == .ready)
        #expect(restored.snapshot?.session?.state == .running)
        #expect(restored.snapshot?.capturePending == false)
        #expect(await transport.appliedCaptures == 1)
        let calls = await transport.commandCalls
        let captures = calls.filter { String(decoding: $0, as: UTF8.self).contains("record_distraction") }
        #expect(captures.count == 2)
        #expect(captures[0] == captures[1])
        #expect(calls.allSatisfy { !String(decoding: $0, as: UTF8.self).contains("PRIVATE_WATCH_DICTATION") })
        let delivered = await privateNotes.delivered
        #expect(delivered.count == 1)
        let revision = try #require(delivered.first)
        let privatePayload = try #require(revision.payload)
        let note = try JSONDecoder().decode(AnchorPrivateDistractionPayload.self, from: privatePayload)
        #expect(note.current.note == "PRIVATE_WATCH_DICTATION")
        #expect(revision.key.hasPrefix("distraction/"))
        #expect(restored.privateNotesPending == 0)
        await restored.end(expected: try #require(restored.snapshot))
        #expect(restored.snapshot?.session == nil)
    }

    @Test func staleCaptureIsRetainedPrivatelyAndDoesNotClaimApplied() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = WatchTimerTransportFixture()
        let privateNotes = WatchPrivateNotesFixture()
        let timer = AnchorHostedWatchTimer(transport: transport, ownerProof: { String(repeating: "a", count: 64) },
            location: root, privateDelivery: { await privateNotes.push($0, owner: $1) })
        await timer.restore()
        await timer.start(intent: "Synthetic focus", minutes: 25)
        await timer.pause()
        await timer.resume()
        await transport.rejectNextCapture()
        #expect(await !timer.capture(note: "PRIVATE_REJECTED_WATCH_NOTE"))
        #expect(timer.state == .ready)
        #expect(timer.snapshot?.capturePending == true)
        #expect(await transport.appliedCaptures == 0)
        let preserved = try #require(await privateNotes.delivered.first)
        #expect(preserved.key.hasPrefix("retainedDistractionNote/"))
        #expect(try JSONDecoder().decode(String.self, from: #require(preserved.payload)) == "PRIVATE_REJECTED_WATCH_NOTE")
        await timer.dismissCapture()
        #expect(timer.snapshot?.capturePending == false)
        await timer.end(expected: try #require(timer.snapshot))
        #expect(timer.snapshot?.session == nil)
    }

    @Test func failedRevokeKeepsExactPendingCaptureUntilServerRetirement() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = WatchTimerTransportFixture()
        let privateNotes = WatchPrivateNotesFixture()
        let timer = AnchorHostedWatchTimer(transport: transport, ownerProof: { String(repeating: "a", count: 64) },
            location: root, privateDelivery: { await privateNotes.push($0, owner: $1) })
        await timer.restore()
        await timer.start(intent: "Synthetic focus", minutes: 25)
        timer.beginCapture()
        await transport.loseNextCapture()
        #expect(await !timer.capture(note: "PRIVATE_PENDING_REVOCATION"))
        let pending = try #require(AnchorWatchTimerOutbox.retained(in: root, owner: owner).first?.pending)
        await transport.failNextRevoke()
        await timer.revoke(confirmed: true)
        #expect(timer.state == .unavailable)
        #expect(try AnchorWatchTimerOutbox.retained(in: root, owner: owner).first?.pending == pending)
        #expect(await privateNotes.delivered.isEmpty)
        await transport.rejectNextStatusWithoutRetirement()
        await timer.restore()
        #expect(timer.state == .unavailable)
        #expect(try AnchorWatchTimerOutbox.retained(in: root, owner: owner).first?.pending == pending)
        // Restart-grade restore must distinguish local disable from confirmed
        // remote retirement, and not make the key forgettable prematurely.
        let restored = AnchorHostedWatchTimer(transport: transport, ownerProof: { String(repeating: "a", count: 64) },
            location: root, privateDelivery: { await privateNotes.push($0, owner: $1) })
        await restored.restore()
        #expect(restored.state == .unavailable)
        #expect(restored.canDisconnect)
        #expect(try AnchorWatchTimerOutbox.retained(in: root, owner: owner).first?.pending == pending)
        await restored.revoke(confirmed: true)
        #expect(restored.state == .retired)
        #expect(try AnchorWatchTimerOutbox.retained(in: root, owner: owner).first?.pending == nil)
        #expect(await privateNotes.delivered.count == 1)
        #expect(await privateNotes.delivered.first?.key.hasPrefix("retainedDistractionNote/") == true)
        await restored.forgetRetired(confirmed: true)
        #expect(restored.state == .needsEnrollment)
        #expect(await transport.appliedCaptures == 1)
    }

    @Test func remoteRetirementPreservesDraftBeforeForgettingIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = WatchTimerTransportFixture()
        let privateNotes = WatchPrivateNotesFixture()
        let timer = AnchorHostedWatchTimer(transport: transport, ownerProof: { String(repeating: "a", count: 64) },
            location: root, privateDelivery: { await privateNotes.push($0, owner: $1) })
        await timer.restore()
        await timer.start(intent: "Synthetic focus", minutes: 25)
        timer.beginCapture()
        await transport.loseNextCapture()
        #expect(await !timer.capture(note: "PRIVATE_REMOTE_REVOCATION"))
        await transport.remoteRevoke()
        #expect(try await transport.localIdentityStatus() == .enrolled)
        await timer.restore()
        #expect(timer.state == .retired)
        #expect(try AnchorWatchTimerOutbox.retained(in: root, owner: owner).first?.pending == nil)
        #expect(await privateNotes.delivered.count == 1)
        await timer.forgetRetired(confirmed: true)
        #expect(timer.state == .needsEnrollment)
    }

    @Test func oldEndConfirmationCannotEndReplacementSession() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = WatchTimerTransportFixture()
        let timer = AnchorHostedWatchTimer(transport: transport, ownerProof: { String(repeating: "a", count: 64) },
            location: root, privateDelivery: { _, _ in })
        await timer.restore()
        await timer.start(intent: "Synthetic focus", minutes: 25)
        let confirmed = try #require(timer.snapshot)
        await transport.replaceSession()
        await timer.syncNow()
        let replacement = try #require(timer.snapshot)
        #expect(replacement.session?.id != confirmed.session?.id)
        await timer.end(expected: confirmed)
        #expect(timer.snapshot == replacement)
        #expect(await transport.commandCalls.count == 1)
        await timer.end(expected: replacement)
        #expect(timer.snapshot?.session == nil)
    }

    @Test func localOutboxRejectsUnexpectedPrivateFieldInSignedPayload() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let epoch = UUID().uuidString.lowercased(), timerVersion = UUID().uuidString.lowercased(), sessionVersion = UUID().uuidString.lowercased()
        let requestID = UUID(), sessionID = UUID(), distractionID = UUID()
        let outbox = try AnchorWatchTimerOutbox(url: root.appending(path: "outbox.json"), owner: owner,
            deviceID: String(repeating: "d", count: 64), epoch: epoch)
        let args: [String: Any] = ["action": "record_distraction", "requestId": requestID.uuidString.lowercased(),
            "sessionID": sessionID.uuidString.lowercased(), "distractionID": distractionID.uuidString.lowercased(),
            "expectedTimerVersion": timerVersion, "expectedSessionVersion": sessionVersion,
            "didReturnToFocus": true, "confirm": true, "note": "PRIVATE_FORBIDDEN_FIELD"]
        let payload = try AnchorWatchTimerWire.semantic(name: "anchor_hosted_timer_command", epoch: epoch, arguments: args)
        let pending = AnchorWatchTimerOutbox.Pending(action: .capture, requestID: requestID, sessionID: sessionID,
            expectedTimerVersion: timerVersion, expectedSessionVersion: sessionVersion, distractionID: distractionID,
            kind: nil, note: "PRIVATE_FORBIDDEN_FIELD", payload: payload)
        #expect(throws: HostedJournalError.invalidPayload) { try outbox.reserve(pending) }
        #expect(outbox.pending == nil)
    }
}
