#if !os(watchOS)
import CloudKit
import CryptoKit
import Darwin
import Foundation
import Observation
import Security
import SwiftData

/// Agent execution uses a separate, explicit CloudKit zone. SwiftData still
/// owns every product record and the app remains the only timer state machine.
@MainActor
@Observable
public final class AnchorDeviceCommands {
    public static let zoneName = "AnchorAgentCommands"
    private static let deviceType = "AnchorAgentDevice"
    private static let commandType = "AnchorAgentCommand"
    private static let receiptType = "AnchorAgentReceipt"
    private static let consentKey = "anchor.agent.device-consent"

    private struct Heartbeat: Equatable {
        let generation: UUID
        let enabled: Bool
        let sessionID: UUID?
        let sessionState: String
        let capturePresented: Bool
    }

    private struct Input {
        let command: AnchorDeviceCommand
        let argumentsValid: Bool
    }

    public private(set) var isEnabled: Bool
    public private(set) var isSyncing = false
    public private(set) var status: String
    public private(set) var lastSyncedAt: Date?
    public let deviceID: UUID

    private let container: CKContainer
    private var database: CKDatabase { container.privateCloudDatabase }
    private let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
    private let defaults: UserDefaults
    private let identityAvailable: Bool
    private let context: ModelContext
    private let controller: FocusController
    private let linkedReminderMutation: LinkedReminderMutationHandler?
    private var consent: AnchorDeviceConsent?
    private var zoneReady = false
    private var isRevoking = false
    private var isSuspended = false
    private var lastHeartbeat: Heartbeat?
    private var lastHeartbeatAt: Date?
    private var retryNotBefore: Date?

    public var canEnable: Bool { identityAvailable && !isEnabled && !isSyncing && !isRevoking && !isSuspended }

    /// Account gate teardown invalidates this process's authority immediately.
    /// A later unlocked app world can use the stored consent after owner check.
    public func suspend() { isSuspended = true }

    /// Bind the already-open persistent world to the current native Apple
    /// owner. Only the opaque hash is used locally by the fallback lifecycle.
    public func fallbackOwnerFingerprint() async -> String? {
        guard !isSuspended, identityAvailable, AnchorNativeExecutionAdapter.mayUseStore(context.container),
              let owner = try? await currentOwner(), !isSuspended, !Task.isCancelled else { return nil }
        return AnchorDeviceReceiptSpool.ownerFingerprint(owner)
    }

    /// The independently enrolled device-execution transport uses the same
    /// native executor and device identity as the private CloudKit queue.
    /// Its caller has already verified the enrolled Apple owner and reserved
    /// the server job. Recheck local authority after the native account lookup.
    public func executeFallback(tool: String, argsJSON: String, expiresAt: Date,
                                enrollmentID: String, verifiedOwnerFingerprint: String?,
                                authorized: @MainActor () -> Bool) async -> AnchorNativeExecutionResult {
        guard !isSuspended, identityAvailable, authorized(), !Task.isCancelled,
              AnchorNativeExecutionAdapter.mayUseStore(context.container),
              let generation = AnchorNativeExecutionAdapter.generation(for: enrollmentID),
              let verifiedOwnerFingerprint else {
            return .rejected(AnchorCommandError.consent.rawValue)
        }
        guard let owner = try? await currentOwner(), !isSuspended, !Task.isCancelled, authorized(),
              AnchorDeviceReceiptSpool.ownerFingerprint(owner) == verifiedOwnerFingerprint,
              consent == nil || consent?.owner == owner else {
            return .rejected(AnchorCommandError.consent.rawValue)
        }
        do {
            let spool = try AnchorDeviceReceiptSpool(owner: owner, deviceID: deviceID)
            return AnchorNativeExecutionAdapter(context: context, controller: controller,
                deviceID: deviceID, generation: generation, spool: spool, linkedReminderMutation: linkedReminderMutation)
                .execute(tool: tool, argsJSON: argsJSON, expiresAt: expiresAt) {
                    !isSuspended && !Task.isCancelled && authorized()
                }
        } catch {
            return .rejected(AnchorCommandError.save.rawValue)
        }
    }

    private func hasAuthority(_ current: AnchorDeviceConsent) -> Bool {
        !isSuspended && consent == current
    }

    public init(context: ModelContext, controller: FocusController, defaults: UserDefaults = .standard,
                linkedReminderMutation: LinkedReminderMutationHandler? = nil) {
        self.context = context
        self.controller = controller
        self.defaults = defaults
        self.linkedReminderMutation = linkedReminderMutation
        container = CKContainer(identifier: AnchorStore.cloudKitIdentifier)
        // Unlike app preferences, this identity cannot migrate to another
        // device in an iCloud backup. An unavailable keychain fails closed.
        let localID = try? AnchorCommandDeviceIdentity.loadOrCreate()
        identityAvailable = localID != nil
        deviceID = localID ?? UUID()
        let validConsent = AnchorDeviceConsent.restored(from: defaults.data(forKey: Self.consentKey), localID: localID)
        if localID != nil && validConsent == nil { defaults.removeObject(forKey: Self.consentKey) }
        consent = validConsent
        isEnabled = validConsent != nil
        if localID == nil {
            status = "Device identity is unavailable. Reopen Anchor after unlocking this device."
        } else {
            status = validConsent != nil ? "Waiting to connect to iCloud" : "Remote commands are off"
        }
    }

    /// Each opt-in binds a new generation to this device and the verified Apple
    /// account. Turning it off invalidates local authority immediately.
    public func enable() async {
        guard canEnable else { return }
        isSyncing = true
        defer { isSyncing = false }
        status = "Connecting to iCloud…"
        do {
            let owner = try await currentOwner()
            try await prepareZone()
            // A private zone alone is insufficient; production must have the
            // command type and its query indexes before the device registers.
            _ = try await database.records(matching: commandQuery(), inZoneWith: zoneID, resultsLimit: 1)
            let new = AnchorDeviceConsent(owner: owner, generation: UUID(), deviceID: deviceID)
            // Publish first. A device without locally persisted consent never
            // claims commands even if its last heartbeat has not expired.
            try await publishDevice(generation: new.generation, enabled: true, owner: owner, provisioning: true)
            guard try await currentOwner() == owner, !isSuspended, !Task.isCancelled else { throw AnchorCommandError.consent }
            defaults.set(try JSONEncoder().encode(new), forKey: Self.consentKey)
            consent = new
            isEnabled = true
            lastSyncedAt = .now
            status = "Ready for remote commands"
        } catch {
            zoneReady = false
            status = "Couldn’t connect remote commands to iCloud. Try again."
        }
    }

    public func disable() async {
        guard let previous = consent, !isRevoking, !isSuspended else { return }
        isRevoking = true
        defer { isRevoking = false }
        clearConsent(status: "Remote commands are off")
        do {
            // Allow a heartbeat already in flight to finish before publishing
            // the revocation. Local authority was removed synchronously above.
            while isSyncing { try await Task.sleep(for: .milliseconds(100)) }
            guard try await currentOwner() == previous.owner, !isSuspended else { return }
            try await publishDevice(generation: UUID(), enabled: false, owner: previous.owner)
        } catch {
            // The device no longer claims anything. The old heartbeat expires
            // even if iCloud is unreachable when the owner revokes consent.
        }
    }

    /// Called by the process-lifetime Mac world or active iPhone scene as well
    /// as Sync now. A foreground device has a bounded heartbeat, not a promise
    /// that iOS background execution is available.
    public func syncNow() async {
        guard let current = consent, isEnabled, !isSyncing, !isRevoking, !isSuspended else { return }
        if let retryNotBefore, retryNotBefore > .now { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            guard try await currentOwner() == current.owner else {
                clearConsent(status: "Apple Account changed. Enable remote commands again.")
                return
            }
            guard hasAuthority(current) else { return }
            try await prepareZone()
            let spool = try AnchorDeviceReceiptSpool(owner: current.owner, deviceID: deviceID)
            var receiptIssue = try await deliverPending(spool, consent: current)
            guard hasAuthority(current) else { return }
            var page = try await database.records(matching: commandQuery(), inZoneWith: zoneID, resultsLimit: 50)
            guard hasAuthority(current) else { return }
            for _ in 0..<5 {
                for (_, result) in page.matchResults {
                    guard hasAuthority(current), !Task.isCancelled else { return }
                    guard case let .success(record) = result else {
                        receiptIssue = true
                        continue
                    }
                    do {
                        let confirmed = try await process(record, consent: current, spool: spool)
                        if !confirmed { receiptIssue = true }
                    } catch {
                        if let delay = retryDelay(error) {
                            retryNotBefore = Date().addingTimeInterval(delay)
                            throw error
                        }
                        receiptIssue = true
                    }
                }
                guard let cursor = page.queryCursor else { break }
                page = try await database.records(continuingMatchFrom: cursor, resultsLimit: 50)
            }
            guard hasAuthority(current) else { return }
            let heartbeat = currentHeartbeat(generation: current.generation, enabled: true)
            if lastHeartbeat != heartbeat || (lastHeartbeatAt.map { Date().timeIntervalSince($0) >= 40 } ?? true) {
                try await publishDevice(generation: current.generation, enabled: true, owner: current.owner)
            }
            lastSyncedAt = .now
            status = receiptIssue
                ? "Connected. Some command receipts could not be confirmed."
                : "Ready for remote commands"
        } catch {
            guard hasAuthority(current) else { return }
            zoneReady = false
            if let delay = retryDelay(error) {
                retryNotBefore = Date().addingTimeInterval(delay)
                status = "iCloud is busy. Remote commands will retry."
            } else {
                status = "Remote command sync is unavailable. Trying again."
            }
        }
    }

    private func retryDelay(_ error: Error) -> TimeInterval? {
        guard let error = error as? CKError else { return nil }
        if let delay = error.retryAfterSeconds, delay.isFinite, delay > 0 { return max(20, delay) }
        return [.requestRateLimited, .zoneBusy, .serviceUnavailable].contains(error.code) ? 20 : nil
    }

    private func currentHeartbeat(generation: UUID, enabled: Bool) -> Heartbeat {
        Heartbeat(generation: generation, enabled: enabled,
                  sessionID: enabled ? controller.session?.id : nil,
                  sessionState: enabled ? controller.session?.state.rawValue ?? "idle" : "idle",
                  capturePresented: enabled && controller.isCapturing)
    }

    private func commandQuery() -> CKQuery {
        CKQuery(recordType: Self.commandType, predicate: NSPredicate(
            format: "targetDeviceID == %@ AND expiresAt > %@", deviceID.uuidString, Date() as NSDate
        ))
    }

    private func currentOwner() async throws -> String {
        guard try await container.accountStatus() == .available else { throw AnchorCommandError.consent }
        return try await container.userRecordID().recordName
    }

    private func clearConsent(status: String) {
        defaults.removeObject(forKey: Self.consentKey)
        consent = nil
        isEnabled = false
        zoneReady = false
        lastSyncedAt = nil
        lastHeartbeat = nil
        lastHeartbeatAt = nil
        retryNotBefore = nil
        self.status = status
    }

    private func prepareZone() async throws {
        guard !zoneReady else { return }
        do {
            _ = try await database.recordZone(for: zoneID)
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem {
            do {
                _ = try await database.save(CKRecordZone(zoneID: zoneID))
            } catch {
                if retryDelay(error) != nil { throw error }
                // Two explicitly enabled devices can create the shared zone
                // concurrently. Verify that it exists before propagating.
                _ = try await database.recordZone(for: zoneID)
            }
        }
        zoneReady = true
    }

    private func recordID(_ prefix: String, _ id: UUID) -> CKRecord.ID {
        CKRecord.ID(recordName: prefix + id.uuidString, zoneID: zoneID)
    }

    private func saveVersioned(_ record: CKRecord) async throws {
        let result = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true)
        guard result.saveResults.count == 1, let (id, saved) = result.saveResults.first,
              id.recordName == record.recordID.recordName, id.zoneID.zoneName == zoneID.zoneName else {
            throw AnchorCommandError.save
        }
        _ = try saved.get()
    }

    private func recordOrNew(type: String, id: CKRecord.ID) async throws -> CKRecord {
        do {
            let record = try await database.record(for: id)
            guard record.recordType == type else { throw AnchorCommandError.reference }
            return record
        } catch let error as CKError where error.code == .unknownItem {
            return CKRecord(recordType: type, recordID: id)
        }
    }

    private func publishDevice(generation: UUID, enabled: Bool, owner: String, provisioning: Bool = false) async throws {
        let record = try await recordOrNew(type: Self.deviceType, id: recordID("device-", deviceID))
        guard try await currentOwner() == owner, !isSuspended, !Task.isCancelled else { throw AnchorCommandError.consent }
        if enabled && !provisioning {
            guard consent?.owner == owner, consent?.generation == generation else { throw AnchorCommandError.consent }
        }
        if !enabled && consent != nil { throw AnchorCommandError.consent }
        record["deviceID"] = deviceID.uuidString
        #if os(macOS)
        record["platform"] = "macOS"
        #else
        record["platform"] = "iOS"
        #endif
        let heartbeat = currentHeartbeat(generation: generation, enabled: enabled)
        let observedAt = Date()
        record["consentGeneration"] = generation.uuidString
        record["observedAt"] = observedAt
        record["enabled"] = Int64(enabled ? 1 : 0)
        record["activeSessionID"] = heartbeat.sessionID?.uuidString
        record["sessionState"] = heartbeat.sessionState
        record["capturePresented"] = Int64(heartbeat.capturePresented ? 1 : 0)
        let capabilities = enabled ? AnchorDeviceCommand.Action.allCases.map(\.rawValue) : []
        record["capabilitiesJSON"] = String(decoding: try JSONEncoder().encode(capabilities), as: UTF8.self)
        try await saveVersioned(record)
        lastHeartbeat = heartbeat
        lastHeartbeatAt = observedAt
    }

    private func input(_ record: CKRecord, owner: String) -> Input? {
        guard record.recordType == Self.commandType,
              record["status"] as? String == "pending",
              let id = (record["commandID"] as? String).flatMap(UUID.init(uuidString:)),
              record.recordID.recordName == "command-" + id.uuidString,
              record.recordID.zoneID.zoneName == Self.zoneName,
              [CKCurrentUserDefaultName, owner].contains(record.recordID.zoneID.ownerName),
              let target = (record["targetDeviceID"] as? String).flatMap(UUID.init(uuidString:)),
              let generation = (record["consentGeneration"] as? String).flatMap(UUID.init(uuidString:)),
              let action = (record["action"] as? String).flatMap(AnchorDeviceCommand.Action.init(rawValue:)),
              let issuedAt = record["issuedAt"] as? Date, let expiresAt = record["expiresAt"] as? Date else { return nil }
        let expectedRaw = record["expectedSessionID"] as? String
        let expected = expectedRaw.flatMap(UUID.init(uuidString:))
        let arguments = (record["argsJSON"] as? String).flatMap { try? AnchorDeviceCommand.Arguments.decode($0, action: action) }
        return Input(command: AnchorDeviceCommand(id: id, targetDeviceID: target, consentGeneration: generation, action: action,
                                                  issuedAt: issuedAt, expiresAt: expiresAt, expectedSessionID: expected,
                                                  args: arguments ?? .init()),
                     argumentsValid: arguments != nil && (record["expectedSessionID"] == nil || expected != nil))
    }

    private func process(_ record: CKRecord, consent current: AnchorDeviceConsent, spool: AnchorDeviceReceiptSpool) async throws -> Bool {
        guard hasAuthority(current), let input = input(record, owner: current.owner) else { return true }
        let command = input.command
        guard command.targetDeviceID == deviceID, command.consentGeneration == current.generation,
              command.expiresAt > .now else { return true }
        let initial = AnchorDeviceReceipt(command: command, controller: controller)
        func stillAuthorized() async throws -> Bool {
            guard hasAuthority(current), !Task.isCancelled else { return false }
            return try await currentOwner() == current.owner && hasAuthority(current) && !Task.isCancelled
        }
        let result = try await spool.executeReserved(initial,
            authorize: stillAuthorized,
            claimRemotely: {
                record["status"] = "claimed"
                record["claimedAt"] = Date()
                try await saveVersioned(record)
            },
            apply: {
                if input.argumentsValid {
                    return AnchorDeviceCommandExecutor(controller: controller, context: context, linkedReminderMutation: linkedReminderMutation)
                        .execute(command, deviceID: deviceID, generation: current.generation)
                }
                var receipt = initial
                receipt.status = .failed
                receipt.errorCode = .invalidArguments
                return receipt
            }
        )
        guard let result else { return true }
        return try await deliverSafely(result, spool: spool, consent: current)
    }

    private func deliverPending(_ spool: AnchorDeviceReceiptSpool, consent current: AnchorDeviceConsent) async throws -> Bool {
        let batch = try spool.pending()
        var issue = batch.hadIssue
        for receipt in batch.receipts {
            guard hasAuthority(current), !Task.isCancelled else { return issue }
            let confirmed = try await deliverSafely(receipt, spool: spool, consent: current)
            if !confirmed { issue = true }
        }
        return issue
    }

    private func deliverSafely(_ receipt: AnchorDeviceReceipt, spool: AnchorDeviceReceiptSpool, consent current: AnchorDeviceConsent) async throws -> Bool {
        do {
            return try await deliver(receipt, spool: spool, consent: current)
        } catch AnchorCommandError.stale {
            // Retain conflicting local evidence and its replay guard. A
            // permanently different server receipt must never be overwritten.
            try? spool.quarantine(receipt)
            return false
        } catch {
            if retryDelay(error) != nil { throw error }
            // Transient delivery failures leave the durable marker pending and
            // may be retried next poll without blocking unrelated commands.
            return false
        }
    }

    private func deliver(_ receipt: AnchorDeviceReceipt, spool: AnchorDeviceReceiptSpool, consent current: AnchorDeviceConsent) async throws -> Bool {
        guard hasAuthority(current), try await currentOwner() == current.owner, hasAuthority(current), !Task.isCancelled else { return false }
        let id = recordID("receipt-", receipt.commandID)
        let record = CKRecord(recordType: Self.receiptType, recordID: id)
        record["commandID"] = receipt.commandID.uuidString
        record["targetDeviceID"] = receipt.targetDeviceID.uuidString
        record["consentGeneration"] = receipt.consentGeneration.uuidString
        record["action"] = receipt.action.rawValue
        record["status"] = receipt.status.rawValue
        record["completedAt"] = receipt.completedAt
        record["sessionID"] = receipt.sessionID?.uuidString
        record["sessionState"] = receipt.sessionState
        record["capturePresented"] = Int64(receipt.capturePresented ? 1 : 0)
        record["resultJSON"] = try receipt.result.map { String(decoding: try JSONEncoder.sorted.encode($0), as: UTF8.self) }
        record["errorCode"] = receipt.errorCode?.rawValue
        func verify(_ existing: CKRecord) throws {
            let keys = record.allKeys()
            guard existing.recordType == Self.receiptType,
                  Set(existing.allKeys()) == Set(keys),
                  keys.allSatisfy({ key in
                      if key == "completedAt", let date = existing[key] as? Date {
                          return abs(date.timeIntervalSince(receipt.completedAt)) < 0.001
                      }
                      return (existing[key] as? NSObject) == (record[key] as? NSObject)
                  }) else { throw AnchorCommandError.stale }
        }
        do {
            // An earlier attempt may have succeeded even if its network
            // acknowledgement was lost. Never replace a terminal receipt.
            try verify(try await database.record(for: id))
        } catch let error as CKError where error.code == .unknownItem {
            guard hasAuthority(current), try await currentOwner() == current.owner,
                  hasAuthority(current), !Task.isCancelled else { return false }
            do {
                try await saveVersioned(record)
            } catch {
                if retryDelay(error) != nil { throw error }
                try verify(try await database.record(for: id))
            }
        }
        try spool.delivered(receipt)
        return true
    }
}

struct AnchorDeviceConsent: Codable, Equatable {
    var owner: String
    var generation: UUID
    var deviceID: UUID

    static func restored(from data: Data?, localID: UUID?) -> Self? {
        guard let localID, let data, let consent = try? JSONDecoder().decode(Self.self, from: data),
              consent.deviceID == localID else { return nil }
        return consent
    }
}

/// A device-local identifier must never travel with restored app preferences.
private enum AnchorCommandDeviceIdentity {
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.significanthobbies.anchor.remote-commands",
            kSecAttrAccount as String: "device-id",
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true
        ]
    }

    static func loadOrCreate() throws -> UUID {
        if let saved = try read() { return saved }
        let id = UUID()
        var item = query
        item[kSecValueData as String] = Data(id.uuidString.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem, let saved = try read() { return saved }
        guard status == errSecSuccess else { throw AnchorCommandError.consent }
        return id
    }

    private static func read() throws -> UUID? {
        var options = query
        options[kSecReturnData as String] = true
        options[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(options as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data,
              let value = String(data: data, encoding: .utf8), let id = UUID(uuidString: value) else {
            throw AnchorCommandError.consent
        }
        return id
    }
}

/// Per-account, per-device durable outbox. Only sanitized receipts are stored;
/// no intents, planner titles, notes, or command parameters are persisted here.
struct AnchorDeviceReceiptSpool {
    let pendingDirectory: URL
    let deliveredDirectory: URL
    let quarantineDirectory: URL
    let fallbackDirectory: URL
    private let deviceID: UUID

    struct PendingBatch {
        var receipts: [AnchorDeviceReceipt] = []
        var hadIssue = false
    }

    enum LockFailure: Error { case busy }

    static func ownerFingerprint(_ owner: String) -> String {
        SHA256.hash(data: Data(owner.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    init(owner: String, deviceID: UUID, base: URL? = nil) throws {
        self.deviceID = deviceID
        let root = try base ?? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                       appropriateFor: nil, create: true)
        let digest = Self.ownerFingerprint(owner)
        let directory = root.appending(path: "AnchorDeviceReceipts").appending(path: digest).appending(path: deviceID.uuidString)
        pendingDirectory = directory.appending(path: "Pending")
        deliveredDirectory = directory.appending(path: "Delivered")
        quarantineDirectory = directory.appending(path: "Quarantined")
        fallbackDirectory = directory.appending(path: "Fallback")
        for path in [pendingDirectory, deliveredDirectory, quarantineDirectory, fallbackDirectory] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
    }

    private func path(_ receipt: AnchorDeviceReceipt, in directory: URL) -> URL {
        directory.appending(path: receipt.commandID.uuidString + ".json")
    }

    func claim(_ receipt: AnchorDeviceReceipt) throws -> Bool {
        try reserve(receipt, in: pendingDirectory)
    }

    private func reserve(_ receipt: AnchorDeviceReceipt, in directory: URL) throws -> Bool {
        guard receipt.targetDeviceID == deviceID, receipt.status == .unconfirmed else { throw AnchorCommandError.stale }
        let reserved = path(receipt, in: directory)
        guard ![pendingDirectory, deliveredDirectory, quarantineDirectory, fallbackDirectory].contains(where: {
            FileManager.default.fileExists(atPath: path(receipt, in: $0).path)
        }) else { return false }
        // Publish only a fully written and synchronized file. link is exclusive
        // and cannot replace an existing marker for the same command ID.
        let temporary = directory.appending(path: ".claim-" + UUID().uuidString + ".tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try JSONEncoder.sorted.encode(receipt).write(to: temporary, options: .withoutOverwriting)
        try synchronize(temporary)
        if link(temporary.path, reserved.path) != 0 {
            if errno == EEXIST { return false }
            throw AnchorCommandError.save
        }
        try synchronizeDirectory(directory)
        return true
    }

    /// The server claim already belongs to this device. A second local marker
    /// coordinates command identity across both transports but must never be
    /// delivered as a CloudKit queue receipt. The shared lock prevents both
    /// transports from reserving one command concurrently.
    @MainActor func executeFallbackReserved(_ initial: AnchorDeviceReceipt,
                                            authorize: () -> Bool,
                                            apply: () -> AnchorDeviceReceipt) throws -> AnchorDeviceReceipt? {
        try withExclusiveAccess {
            guard authorize() else { throw AnchorCommandError.consent }
            guard try reserve(initial, in: fallbackDirectory) else { return nil }
            guard authorize() else { throw AnchorCommandError.consent }
            let receipt = apply()
            let file = path(receipt, in: fallbackDirectory)
            guard receipt.commandID == initial.commandID, receipt.targetDeviceID == initial.targetDeviceID,
                  receipt.consentGeneration == initial.consentGeneration, receipt.action == initial.action else {
                throw AnchorCommandError.stale
            }
            try JSONEncoder.sorted.encode(receipt).write(to: file, options: .atomic)
            try synchronize(file)
            return receipt
        }
    }

    func complete(_ receipt: AnchorDeviceReceipt) throws {
        let pending = path(receipt, in: pendingDirectory)
        let prior = try JSONDecoder().decode(AnchorDeviceReceipt.self, from: Data(contentsOf: pending))
        guard prior.targetDeviceID == deviceID, receipt.targetDeviceID == deviceID, prior.commandID == receipt.commandID,
              prior.consentGeneration == receipt.consentGeneration, prior.action == receipt.action,
              prior.status == .unconfirmed else { throw AnchorCommandError.stale }
        try JSONEncoder.sorted.encode(receipt).write(to: pending, options: .atomic)
        try synchronize(pending)
    }

    private func acquireLock() throws -> Int32 {
        let lock = pendingDirectory.appending(path: ".lock")
        let descriptor = open(lock.path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw AnchorCommandError.save }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let failure = errno
            close(descriptor)
            if failure == EWOULDBLOCK || failure == EAGAIN { throw LockFailure.busy }
            throw AnchorCommandError.save
        }
        return descriptor
    }

    private func releaseLock(_ descriptor: Int32) {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }

    func withExclusiveAccess<T>(_ body: () throws -> T) throws -> T {
        let descriptor = try acquireLock()
        defer { releaseLock(descriptor) }
        return try body()
    }

    @MainActor func withExclusiveAccessAsync<T>(_ body: @MainActor () async throws -> T) async throws -> T {
        let descriptor = try acquireLock()
        defer { releaseLock(descriptor) }
        return try await body()
    }

    /// Reserve the durable marker before asking CloudKit to claim the command.
    /// Only a known pre-execution rejection releases it for retry. A lost reply
    /// could have accepted the claim, so its marker stays terminal-unconfirmed.
    @MainActor func executeReserved(
        _ initial: AnchorDeviceReceipt,
        authorize: @MainActor () async throws -> Bool,
        claimRemotely: @MainActor () async throws -> Void,
        apply: @MainActor () -> AnchorDeviceReceipt
    ) async throws -> AnchorDeviceReceipt? {
        try await withExclusiveAccessAsync {
            guard try claim(initial) else { return nil }
            let authorized: Bool
            do {
                authorized = try await authorize()
            } catch {
                // No claim request has been made; release the still-unused marker.
                try releaseUnstarted(initial)
                throw error
            }
            guard authorized else {
                try releaseUnstarted(initial)
                return nil
            }
            do {
                try await claimRemotely()
            } catch {
                // These server rejections mean the operation was declined, so
                // the pending command can be retried after CloudKit's backoff.
                // A network failure or lost response is ambiguous: keep its
                // marker and never execute it on another attempt.
                if let cloudError = error as? CKError,
                   [.requestRateLimited, .zoneBusy, .serviceUnavailable].contains(cloudError.code) {
                    try releaseUnstarted(initial)
                }
                throw error
            }
            // A successful claim has already happened, even if the device
            // became unauthorized or unavailable while the reply was in flight.
            guard try await authorize() else { return initial }
            let receipt = apply()
            try complete(receipt)
            return receipt
        }
    }

    private func releaseUnstarted(_ receipt: AnchorDeviceReceipt) throws {
        let pending = path(receipt, in: pendingDirectory)
        let saved = try JSONDecoder().decode(AnchorDeviceReceipt.self, from: Data(contentsOf: pending))
        guard saved == receipt, saved.status == .unconfirmed else { throw AnchorCommandError.stale }
        try FileManager.default.removeItem(at: pending)
        try synchronizeDirectory(pendingDirectory)
    }

    func pending() throws -> PendingBatch {
        try withExclusiveAccess {
            var batch = PendingBatch()
            let files = try FileManager.default.contentsOfDirectory(at: pendingDirectory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for file in files.prefix(50) {
                do {
                    let receipt = try JSONDecoder().decode(AnchorDeviceReceipt.self, from: Data(contentsOf: file))
                    guard receipt.targetDeviceID == deviceID, file.lastPathComponent == receipt.commandID.uuidString + ".json" else {
                        throw AnchorCommandError.stale
                    }
                    batch.receipts.append(receipt)
                } catch {
                    batch.hadIssue = true
                    try? quarantineFile(file)
                }
            }
            return batch
        }
    }

    private func quarantineFile(_ file: URL) throws {
        let destination = quarantineDirectory.appending(path: file.lastPathComponent)
        guard !FileManager.default.fileExists(atPath: destination.path) else { return }
        try FileManager.default.moveItem(at: file, to: destination)
        try synchronizeDirectory(quarantineDirectory)
        try synchronizeDirectory(pendingDirectory)
    }

    func quarantine(_ receipt: AnchorDeviceReceipt) throws {
        try withExclusiveAccess { try quarantineFile(path(receipt, in: pendingDirectory)) }
    }

    func delivered(_ receipt: AnchorDeviceReceipt) throws {
        try withExclusiveAccess {
            let destination = path(receipt, in: deliveredDirectory)
            if FileManager.default.fileExists(atPath: destination.path) { return }
            try FileManager.default.moveItem(at: path(receipt, in: pendingDirectory), to: destination)
        }
    }

    private func synchronize(_ url: URL) throws {
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.synchronize()
        // Durably commit creation/replacement of the directory entry as well.
        try synchronizeDirectory(url.deletingLastPathComponent())
    }

    private func synchronizeDirectory(_ url: URL) throws {
        let directory = open(url.path, O_RDONLY)
        guard directory >= 0 else { throw AnchorCommandError.save }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw AnchorCommandError.save }
    }
}

private extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}
#endif
