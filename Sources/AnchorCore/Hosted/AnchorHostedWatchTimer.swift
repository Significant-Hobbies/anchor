import Foundation
import PersonalSyncKit
import Observation

/// A Watch has its own Apple-bound signer and a small timer outbox. It never
/// opens the hosted planner replica or the old writable CloudKit journal.
protocol AnchorWatchHostedTransport: Sendable {
    func localIdentityStatus() async throws -> HostedJournalIdentityStatus
    func localIdentityRetired() async throws -> Bool
    func localDeviceID() async throws -> String?
    func authority() async throws -> HostedJournalAuthority
    func joinActiveReplica(ticket: String, beforeFinish: @escaping @Sendable (String) async throws -> Void) async throws -> HostedJournalAuthority
    func request(_ operation: HostedJournalOperation, payload: Data, confirmed: Bool) async throws -> Data
    func forgetRetiredEnrollment(confirmed: Bool) async throws
}

extension HostedJournalClient: AnchorWatchHostedTransport {
    func joinActiveReplica(ticket: String, beforeFinish: @escaping @Sendable (String) async throws -> Void) async throws -> HostedJournalAuthority {
        try await enroll(ticket: ticket, confirmed: true, activeReplicaOnly: true, beforeFinish: beforeFinish)
    }
}

#if DEBUG
private actor SyntheticWatchHostedTransport: AnchorWatchHostedTransport {
    func localIdentityStatus() async throws -> HostedJournalIdentityStatus { .notEnrolled }
    func localIdentityRetired() async throws -> Bool { false }
    func localDeviceID() async throws -> String? { nil }
    func authority() async throws -> HostedJournalAuthority { throw HostedJournalError.serviceUnavailable }
    func joinActiveReplica(ticket: String, beforeFinish: @escaping @Sendable (String) async throws -> Void) async throws -> HostedJournalAuthority {
        throw HostedJournalError.serviceUnavailable
    }
    func request(_ operation: HostedJournalOperation, payload: Data, confirmed: Bool) async throws -> Data {
        throw HostedJournalError.serviceUnavailable
    }
    func forgetRetiredEnrollment(confirmed: Bool) async throws { throw HostedJournalError.serviceUnavailable }
}
#endif

public struct AnchorWatchHostedGoal: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let title: String
    public let tintIndex: Int
    public let symbolName: String
    let createdAt: Date
}

public struct AnchorWatchHostedSession: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let intent: String
    public let account: TimeAccount
    public let state: SessionState
    let version: String
}

public struct AnchorWatchHostedTimerSnapshot: Equatable, Sendable {
    public let session: AnchorWatchHostedSession?
    public let capturePending: Bool
    let timerVersion: String
}

enum AnchorWatchTimerWire {
    enum Action: String, Codable, Sendable {
        case start = "start_focus", pause = "pause_focus", resume = "resume_focus", end = "end_focus"
        case dismiss = "dismiss_capture", capture = "record_distraction"
    }

    struct Timer: Decodable {
        let activeSessionID: String?
        let planBlockID: String?
        let capturePending: Bool
    }

    struct Session: Decodable {
        let intent: String
        let plannedSeconds: Int
        let bankedSeconds: Double
        let runningSince: Date?
        let stateRaw: SessionState
        let endedAt: Date?
        let startedAt: Date
    }

    struct Status: Decodable {
        let logicalTimer: Bool
        let deviceEffectsConfirmed: Bool
        let timer: AnchorHostedVersionedRecord
        let session: AnchorHostedVersionedRecord?
        let elapsedSeconds: Double
        let deadline: Int64?
    }

    struct Receipt: Decodable {
        let logicalTimer: Bool
        let deviceEffectsConfirmed: Bool
        let state: String
        let records: [AnchorHostedVersionedRecord]
        let sequence: Int64
    }

    struct GoalFields: Decodable {
        let title: String
        let createdAt: Date
        let archivedAt: Date?
        let tintIndex: Int
        let symbolName: String
    }
    struct GoalPage: Decodable {
        let records: [AnchorHostedVersionedRecord]
        let nextAfterID: String?
        let sequence: Int64
    }
    struct Captured: Decodable {
        let sessionID: String?
        let kindRaw: String?
        let didReturnToFocus: Bool
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value) { return date }
            throw HostedJournalError.invalidResponse
        }
        return decoder
    }

    static func uuid(_ value: String) -> UUID? {
        guard let id = UUID(uuidString: value), id.uuidString.lowercased() == value else { return nil }
        return id
    }

    static func decode<T: Decodable>(_ type: T.Type, record: AnchorHostedVersionedRecord, kind: String) throws -> T {
        guard record.kind == kind, uuid(record.version) != nil, let payload = record.payload else {
            throw HostedJournalError.invalidResponse
        }
        return try decoder().decode(type, from: Data(payload.utf8))
    }

    static func status(_ data: Data) throws -> AnchorWatchHostedTimerSnapshot {
        let status = try decoder().decode(Status.self, from: data)
        guard status.logicalTimer, !status.deviceEffectsConfirmed, status.timer.id == "active",
              status.elapsedSeconds.isFinite, status.elapsedSeconds >= 0 else { throw HostedJournalError.invalidResponse }
        let timer = try decode(Timer.self, record: status.timer, kind: "timerState")
        if let id = timer.activeSessionID {
            guard let identity = uuid(id), let record = status.session, record.id == id,
                  timer.planBlockID.map({ uuid($0) != nil }) != false else { throw HostedJournalError.invalidResponse }
            let value = try decode(Session.self, record: record, kind: "focusSession")
            guard [.running, .paused].contains(value.stateRaw), value.endedAt == nil, value.plannedSeconds >= 0,
                  value.bankedSeconds.isFinite, value.bankedSeconds >= 0,
                  (value.runningSince != nil) == (value.stateRaw == .running),
                  !timer.capturePending || value.stateRaw == .running else { throw HostedJournalError.invalidResponse }
            let account = TimeAccount(plannedSeconds: value.plannedSeconds, bankedSeconds: value.bankedSeconds,
                                      runningSince: value.runningSince)
            let session = AnchorWatchHostedSession(id: identity, intent: value.intent, account: account,
                state: value.stateRaw, version: record.version)
            return .init(session: session, capturePending: timer.capturePending, timerVersion: status.timer.version)
        }
        guard status.session == nil, !timer.capturePending, timer.planBlockID == nil,
              status.elapsedSeconds == 0, status.deadline == nil else { throw HostedJournalError.invalidResponse }
        return .init(session: nil, capturePending: false, timerVersion: status.timer.version)
    }

    static func semantic(name: String, epoch: String, arguments: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["name": name, "epoch": epoch, "arguments": arguments],
                                   options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

@MainActor final class AnchorWatchTimerOutbox {
    struct Pending: Codable, Equatable {
        let action: AnchorWatchTimerWire.Action
        let requestID: UUID
        let sessionID: UUID
        let expectedTimerVersion: String
        let expectedSessionVersion: String?
        let distractionID: UUID?
        let kind: DistractionKind?
        let note: String?
        let payload: Data
    }
    private struct State: Codable {
        let owner: String
        let deviceID: String
        let epoch: String
        var pending: Pending?
        var privateRevisions: [AnchorPrivateAnnotationRevision] = []
    }
    private let url: URL
    private var state: State
    var pending: Pending? { state.pending }
    var privateRevisions: [AnchorPrivateAnnotationRevision] { state.privateRevisions }
    var deviceID: String { state.deviceID }
    var epoch: String { state.epoch }

    static func retained(in root: URL, owner: String) throws -> [AnchorWatchTimerOutbox] {
        let ownerRoot = root.appending(path: owner, directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: ownerRoot.path) else { return [] }
        var outboxes: [AnchorWatchTimerOutbox] = []
        for epochFolder in try FileManager.default.contentsOfDirectory(at: ownerRoot, includingPropertiesForKeys: nil) {
            let epoch = epochFolder.lastPathComponent
            guard AnchorWatchTimerWire.uuid(epoch) != nil else { continue }
            for deviceFolder in try FileManager.default.contentsOfDirectory(at: epochFolder, includingPropertiesForKeys: nil) {
                let device = deviceFolder.lastPathComponent
                guard device.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { continue }
                let file = deviceFolder.appending(path: "outbox.json")
                guard FileManager.default.fileExists(atPath: file.path) else { continue }
                outboxes.append(try .init(url: file, owner: owner, deviceID: device, epoch: epoch))
            }
        }
        return outboxes
    }

    init(url: URL, owner: String, deviceID: String, epoch: String) throws {
        self.url = url
        if FileManager.default.fileExists(atPath: url.path) {
            let saved = try JSONDecoder().decode(State.self, from: Data(contentsOf: url))
            guard saved.owner == owner, saved.deviceID == deviceID, saved.epoch == epoch,
                  saved.privateRevisions.count <= 1000 else { throw HostedJournalError.accountMismatch }
            self.state = saved
            if let pending = saved.pending { try validate(pending) }
        } else {
            self.state = .init(owner: owner, deviceID: deviceID, epoch: epoch)
        }
    }

    private func validate(_ pending: Pending) throws {
        guard AnchorWatchTimerWire.uuid(pending.expectedTimerVersion) != nil,
              pending.expectedSessionVersion.map({ AnchorWatchTimerWire.uuid($0) != nil }) != false,
              (pending.action == .start) == (pending.expectedSessionVersion == nil),
              (pending.action == .capture) == (pending.distractionID != nil),
              pending.action == .capture || (pending.note == nil && pending.kind == nil),
              (pending.note?.utf8.count ?? 0) <= 8192,
              let envelope = try JSONSerialization.jsonObject(with: pending.payload) as? [String: Any],
              Set(envelope.keys) == ["name", "epoch", "arguments"],
              envelope["name"] as? String == "anchor_hosted_timer_command",
              envelope["epoch"] as? String == state.epoch,
              let args = envelope["arguments"] as? [String: Any],
              args["action"] as? String == pending.action.rawValue,
              args["requestId"] as? String == pending.requestID.uuidString.lowercased(),
              args["sessionID"] as? String == pending.sessionID.uuidString.lowercased(),
              args["expectedTimerVersion"] as? String == pending.expectedTimerVersion,
              args["expectedSessionVersion"] as? String == pending.expectedSessionVersion,
              args["distractionID"] as? String == pending.distractionID?.uuidString.lowercased(),
              args["kind"] as? String == pending.kind?.rawValue, args["confirm"] as? Bool == true,
              args["didReturnToFocus"] as? Bool == (pending.action == .capture ? true : nil) else {
            throw HostedJournalError.invalidPayload
        }
        var allowed: Set<String> = ["action", "requestId", "sessionID", "expectedTimerVersion", "confirm"]
        if pending.action == .start { allowed.formUnion(["intent", "minutes", "goalID"]) }
        else { allowed.insert("expectedSessionVersion") }
        if pending.action == .capture { allowed.formUnion(["distractionID", "kind", "didReturnToFocus"]) }
        guard Set(args.keys).isSubset(of: allowed) else { throw HostedJournalError.invalidPayload }
    }

    func reserve(_ pending: Pending) throws {
        guard state.pending == nil, pending.note == nil || state.privateRevisions.count < 1000 else { throw HostedJournalError.nativeAccessDisabled }
        try validate(pending)
        var next = state
        next.pending = pending
        try persist(next)
    }

    func accept(_ bytes: Data) throws {
        guard let pending else { throw HostedJournalError.invalidResponse }
        let receipt = try AnchorWatchTimerWire.decoder().decode(AnchorWatchTimerWire.Receipt.self, from: bytes)
        guard receipt.state == "applied", receipt.logicalTimer, !receipt.deviceEffectsConfirmed, receipt.sequence >= 0,
              (1...4).contains(receipt.records.count),
              Set(receipt.records.map(\.key)).count == receipt.records.count,
              receipt.records.allSatisfy({ AnchorWatchTimerWire.uuid($0.version) != nil &&
                  ["timerState", "focusSession", "planBlock", "distraction", "divergenceEvent"].contains($0.kind) &&
                  $0.payload != nil }) else { throw HostedJournalError.invalidResponse }
        guard let timerRow = receipt.records.first(where: { $0.kind == "timerState" && $0.id == "active" }),
              timerRow.version != pending.expectedTimerVersion else { throw HostedJournalError.invalidResponse }
        let timer = try AnchorWatchTimerWire.decode(AnchorWatchTimerWire.Timer.self, record: timerRow, kind: "timerState")
        let sessionID = pending.sessionID.uuidString.lowercased()
        guard timer.activeSessionID == (pending.action == .end ? nil : sessionID) else { throw HostedJournalError.invalidResponse }
        if [.start, .pause, .resume, .end].contains(pending.action) {
            guard let row = receipt.records.first(where: { $0.kind == "focusSession" && $0.id == sessionID }),
                  row.version != pending.expectedSessionVersion else { throw HostedJournalError.invalidResponse }
            let session = try AnchorWatchTimerWire.decode(AnchorWatchTimerWire.Session.self, record: row, kind: "focusSession")
            let expected: SessionState = pending.action == .end ? .finished : pending.action == .pause ? .paused : .running
            guard session.stateRaw == expected, (session.endedAt != nil) == (expected == .finished) else {
                throw HostedJournalError.invalidResponse
            }
        }
        guard timer.capturePending == (pending.action == .resume) else { throw HostedJournalError.invalidResponse }
        var next = state
        if pending.action == .capture, let distractionID = pending.distractionID {
            guard let row = receipt.records.first(where: { $0.kind == "distraction" && $0.id == distractionID.uuidString.lowercased() })
            else { throw HostedJournalError.invalidResponse }
            let value = try AnchorWatchTimerWire.decode(AnchorWatchTimerWire.Captured.self, record: row, kind: "distraction")
            guard value.sessionID == sessionID, value.kindRaw == pending.kind?.rawValue, value.didReturnToFocus else {
                throw HostedJournalError.invalidResponse
            }
            if let note = pending.note {
                let content = AnchorPrivateDistractionPayload(LocalDistractionNotes.Record(current: .init(note: note, keywords: [])))
                next.privateRevisions.append(.init(key: "distraction/" + distractionID.uuidString, id: pending.requestID,
                    modifiedAt: Date(timeIntervalSince1970: Double(row.modifiedAt) / 1000),
                    payload: try AnchorContinuityRecords.encode(content)))
            }
        }
        next.pending = nil
        try persist(next)
    }

    /// A definitive rejection or explicit disconnection can never claim that
    /// the capture happened. The unsubmitted private text remains recoverable.
    func rejectPending() throws {
        guard let pending else { return }
        var next = state
        if let note = pending.note, let distractionID = pending.distractionID {
            let ms = (Date.now.timeIntervalSince1970 * 1000).rounded()
            next.privateRevisions.append(.init(key: "retainedDistractionNote/" + distractionID.uuidString,
                id: pending.requestID, modifiedAt: Date(timeIntervalSince1970: ms / 1000),
                payload: try AnchorContinuityRecords.encode(note)))
        }
        next.pending = nil
        try persist(next)
    }

    func acceptPrivateDelivery(_ revision: AnchorPrivateAnnotationRevision) throws {
        guard let index = state.privateRevisions.firstIndex(of: revision) else { throw HostedJournalError.invalidResponse }
        var next = state
        next.privateRevisions.remove(at: index)
        try persist(next)
    }

    private func persist(_ next: State) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS) || os(watchOS)
        options.insert(.completeFileProtection)
        #endif
        try JSONEncoder().encode(next).write(to: url, options: options)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        state = next
    }
}

@MainActor @Observable public final class AnchorHostedWatchTimer {
    public enum State: Equatable { case checking, needsEnrollment, ready, unavailable, retired }
    public private(set) var state: State = .checking
    public private(set) var snapshot: AnchorWatchHostedTimerSnapshot?
    public private(set) var goals: [AnchorWatchHostedGoal] = []
    public private(set) var isBusy = false
    public private(set) var message = "Checking hosted access…"
    public private(set) var lastSync: Date?
    public private(set) var privateNotesPending = 0
    public private(set) var manualCapture = false
    @ObservationIgnored private let transport: any AnchorWatchHostedTransport
    @ObservationIgnored private let ownerProof: @Sendable () async throws -> String
    @ObservationIgnored private let privateDelivery: @Sendable (AnchorPrivateAnnotationRevision, String) async throws -> Void
    @ObservationIgnored private let location: URL
    @ObservationIgnored private let persistFence: @Sendable (String, String?) throws -> Void
    @ObservationIgnored private var owner: String?
    @ObservationIgnored private var epoch: String?
    @ObservationIgnored private var deviceID: String?
    @ObservationIgnored private var outbox: AnchorWatchTimerOutbox?
    @ObservationIgnored private var priorOutboxes: [AnchorWatchTimerOutbox] = []
    @ObservationIgnored private var operationTask: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var lastGoalRefresh: Date?
    #if DEBUG
    @ObservationIgnored private var isSyntheticFixture = false
    public static func syntheticFixture(_ mode: String) -> AnchorHostedWatchTimer {
        let timer = AnchorHostedWatchTimer(transport: SyntheticWatchHostedTransport(),
            ownerProof: { throw HostedJournalError.serviceUnavailable }, location: FileManager.default.temporaryDirectory,
            privateDelivery: { _, _ in throw HostedJournalError.serviceUnavailable })
        timer.isSyntheticFixture = true
        timer.message = "Hosted timer synced."
        if mode == "enrollment" { timer.state = .needsEnrollment; timer.message = "Add this Watch in ChatGPT."; return timer }
        timer.state = .ready
        let id = UUID()
        timer.goals = [.init(id: UUID(), title: "Synthetic focus goal", tintIndex: 0, symbolName: "book", createdAt: .now)]
        let session: AnchorWatchHostedSession?
        if mode == "idle" { session = nil }
        else {
            let paused = mode == "paused"
            session = .init(id: id, intent: "Synthetic focus", account: .init(plannedSeconds: 1500,
                bankedSeconds: 300, runningSince: paused ? nil : Date.now), state: paused ? .paused : .running,
                version: UUID().uuidString.lowercased())
        }
        timer.snapshot = .init(session: session, capturePending: mode == "capture", timerVersion: UUID().uuidString.lowercased())
        return timer
    }
    #endif

    public init() {
        transport = HostedJournalClient(product: .anchor)
        ownerProof = AnchorHostedAppleOwner.fingerprint
        privateDelivery = AnchorPrivateAnnotationDelivery.push
        location = AnchorStore.storeURL().deletingLastPathComponent().appending(path: "HostedWatchTimer", directoryHint: .isDirectory)
        persistFence = { owner, epoch in
            if let epoch { try AnchorHostedStartupGate.persistMigrationIntent(ownerFingerprint: owner, epoch: epoch) }
            else { try AnchorHostedStartupGate.persistPreparation(ownerFingerprint: owner) }
        }
    }

    init(transport: any AnchorWatchHostedTransport, ownerProof: @escaping @Sendable () async throws -> String,
         location: URL, privateDelivery: @escaping @Sendable (AnchorPrivateAnnotationRevision, String) async throws -> Void) {
        self.transport = transport; self.ownerProof = ownerProof; self.location = location; self.privateDelivery = privateDelivery
        self.persistFence = { _, _ in }
    }

    public var isCapturing: Bool { snapshot?.capturePending == true || manualCapture }

    public func restore() async {
        #if DEBUG
        if isSyntheticFixture { return }
        #endif
        await perform {
            let fingerprint = try await self.ownerProof()
            let identity = try await self.transport.localIdentityStatus()
            if identity == .notEnrolled {
                self.state = .needsEnrollment; self.message = "Add this Watch in ChatGPT."; return
            }
            guard let id = try await self.transport.localDeviceID(), try await self.ownerProof() == fingerprint else {
                throw HostedJournalError.accountMismatch
            }
            try Task.checkCancellation()
            self.owner = fingerprint; self.deviceID = id
            if try await self.transport.localIdentityRetired() {
                try await self.finishRetirement()
                return
            }
            let current: HostedJournalAuthority
            do { current = try await self.transport.authority() }
            catch {
                // The SDK records terminal retirement only after an exact
                // trusted status challenge or receipt. A signed-action
                // invalid_device error alone cannot dispose of pending work.
                if try await self.transport.localIdentityRetired() {
                    try await self.finishRetirement()
                    return
                }
                throw error
            }
            try await self.requireOwner()
            guard current.isValid else { throw HostedJournalError.invalidResponse }
            if try await self.transport.localIdentityRetired() {
                try await self.finishRetirement()
                return
            }
            self.epoch = current.epoch
            if try await self.transport.localIdentityStatus() == .disabled {
                self.state = .unavailable
                self.message = "Watch access is disabled locally. Finish disconnecting when online."
                return
            }
            try await self.open(current, fingerprint: fingerprint)
        }
    }

    public func enroll(ticket: String, confirmed: Bool) async {
        guard confirmed, state == .needsEnrollment else { return }
        await perform {
            let fingerprint = try await self.ownerProof()
            let fence = self.persistFence
            let current = try await self.transport.joinActiveReplica(ticket: ticket) { _ in
                try fence(fingerprint, nil)
            }
            try await self.open(current, fingerprint: fingerprint)
        }
    }

    private func open(_ current: HostedJournalAuthority, fingerprint: String) async throws {
        guard current.state == .active, current.nativeAllowed, current.isValid,
              try await ownerProof() == fingerprint, let id = try await transport.localDeviceID(),
              id.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
              fingerprint.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
        else { throw HostedJournalError.nativeAccessDisabled }
        try Task.checkCancellation()
        try persistFence(fingerprint, current.epoch)
        let url = location.appending(path: fingerprint).appending(path: current.epoch).appending(path: id).appending(path: "outbox.json")
        outbox = try AnchorWatchTimerOutbox(url: url, owner: fingerprint, deviceID: id, epoch: current.epoch)
        priorOutboxes = try AnchorWatchTimerOutbox.retained(in: location, owner: fingerprint).filter { $0.deviceID != id || $0.epoch != current.epoch }
        // A different current signer can never replay a prior signer's
        // request. Preserve any orphaned private draft before proceeding.
        for old in priorOutboxes { try old.rejectPending() }
        owner = fingerprint; epoch = current.epoch; deviceID = id
        try await synchronize(forceGoals: true)
    }

    public func syncNow() async {
        #if DEBUG
        if isSyntheticFixture { return }
        #endif
        guard state == .ready else { await restore(); return }
        await perform { try await self.synchronize(forceGoals: false) }
    }

    private func requireOwner() async throws {
        guard let owner, try await ownerProof() == owner, let deviceID,
              try await transport.localDeviceID() == deviceID else { throw HostedJournalError.accountMismatch }
        try Task.checkCancellation()
    }

    private func synchronize(forceGoals: Bool) async throws {
        guard let epoch, let outbox else { throw HostedJournalError.enrollmentRequired }
        try await requireOwner()
        var recovered = true
        if let pending = outbox.pending { recovered = try await dispatch(pending, outbox: outbox) }
        let bytes = try AnchorWatchTimerWire.semantic(name: "anchor_hosted_timer_status", epoch: epoch, arguments: [:])
        let status = try AnchorWatchTimerWire.status(await transport.request(.semantic, payload: bytes, confirmed: true))
        try await requireOwner()
        if status.session?.id != snapshot?.session?.id { manualCapture = false }
        snapshot = status
        state = .ready
        lastSync = Date()
        message = "Hosted timer synced."
        if forceGoals || (lastGoalRefresh.map { Date().timeIntervalSince($0) >= 120 } ?? true) {
            do { try await refreshGoals(epoch: epoch) }
            catch { try await requireOwner() }
        }
        try await deliverPrivateNotes(outbox)
        if !recovered { message = "Timer changed elsewhere. Any rejected private capture is preserved." }
    }

    private func refreshGoals(epoch: String) async throws {
        var after: String?
        var rows: [AnchorWatchHostedGoal] = []
        // A Watch only needs the latest six live goal choices. Page bounded
        // safe goal metadata, never pull the owner's complete journal.
        for _ in 0..<20 {
            var arguments: [String: Any] = ["kind": "goal", "limit": 20]
            if let after { arguments["afterID"] = after }
            let data = try AnchorWatchTimerWire.semantic(name: "anchor_hosted_list_records", epoch: epoch, arguments: arguments)
            let page = try AnchorWatchTimerWire.decoder().decode(AnchorWatchTimerWire.GoalPage.self,
                from: await transport.request(.semantic, payload: data, confirmed: true))
            guard page.sequence >= 0, page.records.count <= 20 else { throw HostedJournalError.invalidResponse }
            for record in page.records {
                guard let id = AnchorWatchTimerWire.uuid(record.id) else { throw HostedJournalError.invalidResponse }
                let goal = try AnchorWatchTimerWire.decode(AnchorWatchTimerWire.GoalFields.self, record: record, kind: "goal")
                if goal.archivedAt == nil {
                    rows.append(.init(id: id, title: goal.title, tintIndex: goal.tintIndex, symbolName: goal.symbolName, createdAt: goal.createdAt))
                }
            }
            if let next = page.nextAfterID {
                guard AnchorWatchTimerWire.uuid(next) != nil, next > (after ?? "") else { throw HostedJournalError.invalidResponse }
                after = next
            } else { break }
        }
        guard Set(rows.map(\.id)).count == rows.count else { throw HostedJournalError.invalidResponse }
        try await requireOwner()
        goals = Array(rows.sorted { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }.prefix(6))
        lastGoalRefresh = .now
    }

    private func dispatch(_ pending: AnchorWatchTimerOutbox.Pending, outbox: AnchorWatchTimerOutbox) async throws -> Bool {
        do {
            let reply = try await transport.request(.semantic, payload: pending.payload, confirmed: true)
            try await requireOwner()
            try outbox.accept(reply)
            return true
        } catch let error as HostedJournalError {
            if case .server(let code, _) = error,
               ["conflict", "invalid_input", "protected_record", "reference_missing", "invalid_record"].contains(code) {
                try outbox.rejectPending()
                return false
            } else { throw error }
        }
    }

    private func deliverPrivateNotes(_ current: AnchorWatchTimerOutbox?) async throws {
        guard let owner, try await ownerProof() == owner else { throw HostedJournalError.accountMismatch }
        let all = current.map { [$0] + priorOutboxes } ?? priorOutboxes
        var sent = 0
        delivery: for box in all {
            for revision in box.privateRevisions {
                guard sent < 8 else { break delivery }
                do {
                    guard try await ownerProof() == owner else { throw HostedJournalError.accountMismatch }
                    try Task.checkCancellation()
                    try await privateDelivery(revision, owner)
                    guard try await ownerProof() == owner else { throw HostedJournalError.accountMismatch }
                    try Task.checkCancellation()
                    try box.acceptPrivateDelivery(revision)
                    sent += 1
                } catch {
                    guard try await ownerProof() == owner, !Task.isCancelled else { throw error }
                    break delivery
                }
            }
        }
        privateNotesPending = all.reduce(0) { $0 + $1.privateRevisions.count }
        if privateNotesPending > 0 { message = "Timer synced. Private capture notes are awaiting iCloud." }
    }

    public func start(intent: String, minutes: Int, goal: AnchorWatchHostedGoal? = nil) async {
        let title = intent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.utf16.count <= 240, (0...1440).contains(minutes),
              snapshot?.session == nil else { message = "Choose a valid focus title and duration."; return }
        var extra: [String: Any] = ["intent": title, "minutes": minutes]
        if let goal { extra["goalID"] = goal.id.uuidString.lowercased() }
        _ = await command(.start, extra: extra)
    }
    public func pause() async { guard snapshot?.session?.state == .running, !isCapturing else { return }; _ = await command(.pause) }
    public func resume() async { guard snapshot?.session?.state == .paused, !isCapturing else { return }; _ = await command(.resume) }
    public func end(expected: AnchorWatchHostedTimerSnapshot) async {
        guard snapshot == expected, expected.session != nil, !isCapturing else {
            message = "Timer changed. Review the current session before ending it."
            return
        }
        _ = await command(.end)
    }
    public func beginCapture() { if state == .ready && !isBusy && snapshot?.session != nil { manualCapture = true } }
    public func dismissCapture() async {
        if snapshot?.capturePending == true { _ = await command(.dismiss) }
        else { manualCapture = false }
    }

    public func capture(note: String, kind: DistractionKind? = nil) async -> Bool {
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isCapturing, !text.isEmpty, text.utf8.count <= 8192 else { message = "Enter a private capture note."; return false }
        return await command(.capture, note: text, kind: kind)
    }

    private func command(_ action: AnchorWatchTimerWire.Action, extra: [String: Any] = [:], note: String? = nil,
                         kind: DistractionKind? = nil) async -> Bool {
        guard state == .ready, !isBusy, let snapshot, let epoch, let outbox else { return false }
        let sessionID: UUID
        if action == .start { sessionID = UUID() }
        else { guard let session = snapshot.session else { return false }; sessionID = session.id }
        let requestID = UUID()
        let distractionID = action == .capture ? UUID() : nil
        let sessionVersion = action == .start ? nil : snapshot.session?.version
        var arguments: [String: Any] = [
            "action": action.rawValue, "requestId": requestID.uuidString.lowercased(), "confirm": true,
            "sessionID": sessionID.uuidString.lowercased(), "expectedTimerVersion": snapshot.timerVersion,
        ]
        if let sessionVersion { arguments["expectedSessionVersion"] = sessionVersion }
        if let distractionID {
            arguments["distractionID"] = distractionID.uuidString.lowercased()
            arguments["didReturnToFocus"] = true
            if let kind { arguments["kind"] = kind.rawValue }
        }
        arguments.merge(extra) { current, _ in current }
        var applied = false
        await perform {
            try await self.requireOwner()
            let data = try AnchorWatchTimerWire.semantic(name: "anchor_hosted_timer_command", epoch: epoch, arguments: arguments)
            let pending = AnchorWatchTimerOutbox.Pending(action: action, requestID: requestID, sessionID: sessionID,
                expectedTimerVersion: snapshot.timerVersion, expectedSessionVersion: sessionVersion, distractionID: distractionID,
                kind: kind, note: note, payload: data)
            try outbox.reserve(pending)
            applied = try await self.dispatch(pending, outbox: outbox)
            self.manualCapture = false
            try await self.synchronize(forceGoals: false)
            if !applied { self.message = "Timer changed elsewhere. Any rejected private capture is preserved." }
        }
        return applied
    }

    public var canDisconnect: Bool { epoch != nil && state != .retired }

    public func revoke(confirmed: Bool) async {
        guard confirmed, canDisconnect, !isBusy, let epoch else { return }
        await perform {
            try await self.requireOwner()
            let bytes = try await self.transport.request(.revoke, payload: Data("{\"epoch\":\"\(epoch)\"}".utf8), confirmed: true)
            let revoked = try JSONDecoder().decode(HostedJournalAuthority.self, from: bytes)
            guard revoked.isValid, revoked.epoch == epoch, !revoked.nativeAllowed else {
                throw HostedJournalError.invalidResponse
            }
            try await self.finishRetirement()
        }
    }

    private func finishRetirement() async throws {
        try await requireOwner()
        guard let owner, let deviceID, try await transport.localIdentityRetired() else {
            throw HostedJournalError.enrollmentPending
        }
        try Task.checkCancellation()
        let boxes = try AnchorWatchTimerOutbox.retained(in: location, owner: owner)
        // A confirmed revocation makes any unresolved exact request
        // unrecoverable through this signer. Retain private text locally
        // before making the retired identity forgettable.
        for box in boxes where box.deviceID == deviceID { try box.rejectPending() }
        outbox = nil; priorOutboxes = boxes
        try await deliverPrivateNotes(nil)
        try await requireOwner()
        snapshot = nil; goals = []; manualCapture = false; state = .retired
        message = privateNotesPending > 0 ? "Watch disconnected. Private notes are retained." : "This Watch is disconnected."
    }

    public func forgetRetired(confirmed: Bool) async {
        guard confirmed, state == .retired else { return }
        await perform {
            try await self.finishRetirement()
            try await self.transport.forgetRetiredEnrollment(confirmed: true)
            self.outbox = nil; self.priorOutboxes = []; self.owner = nil; self.epoch = nil; self.deviceID = nil
            self.state = .needsEnrollment; self.message = "Add this Watch in ChatGPT."
        }
    }

    public func suspend() {
        #if DEBUG
        if isSyntheticFixture { return }
        #endif
        generation = UUID()
        operationTask?.cancel()
        snapshot = nil; goals = []; manualCapture = false; lastSync = nil; lastGoalRefresh = nil
        owner = nil; epoch = nil; deviceID = nil; outbox = nil; priorOutboxes = []
        state = .checking; message = "Verify your Apple account."
    }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) async {
        guard !isBusy else { return }
        let token = generation
        isBusy = true
        let task = Task { @MainActor in
            defer { self.isBusy = false; self.operationTask = nil }
            do {
                try Task.checkCancellation()
                try await work()
                guard token == self.generation else { self.suspend(); return }
            } catch {
                guard token == self.generation else { return }
                self.snapshot = nil; self.goals = []; self.manualCapture = false
                let identity = try? await self.transport.localIdentityStatus()
                guard token == self.generation else { return }
                self.state = identity == .notEnrolled ? .needsEnrollment : .unavailable
                self.message = (error as? HostedJournalError)?.localizedDescription ?? "Hosted timer unavailable. Saved requests remain on this Watch."
            }
        }
        operationTask = task
        await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
    }
}
