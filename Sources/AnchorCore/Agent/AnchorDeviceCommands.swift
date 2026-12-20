#if !os(watchOS)
import CloudKit
import CryptoKit
import Darwin
import Foundation
import Observation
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
    private static let deviceKey = "anchor.agent.device-id"
    private static let consentKey = "anchor.agent.device-consent"

    private struct Consent: Codable, Equatable {
        var owner: String
        var generation: UUID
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
    private let context: ModelContext
    private let controller: FocusController
    private var consent: Consent?
    private var zoneReady = false
    private var isRevoking = false
    private var isSuspended = false

    public var canEnable: Bool { !isEnabled && !isSyncing && !isRevoking && !isSuspended }

    /// Account gate teardown invalidates this process's authority immediately.
    /// A later unlocked app world can use the stored consent after owner check.
    public func suspend() { isSuspended = true }

    private func hasAuthority(_ current: Consent) -> Bool {
        !isSuspended && consent == current
    }

    public init(context: ModelContext, controller: FocusController, defaults: UserDefaults = .standard) {
        self.context = context
        self.controller = controller
        self.defaults = defaults
        container = CKContainer(identifier: AnchorStore.cloudKitIdentifier)
        deviceID = defaults.string(forKey: Self.deviceKey).flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(deviceID.uuidString, forKey: Self.deviceKey)
        let storedConsent = defaults.data(forKey: Self.consentKey).flatMap { try? JSONDecoder().decode(Consent.self, from: $0) }
        consent = storedConsent
        isEnabled = storedConsent != nil
        status = storedConsent != nil ? "Waiting to connect to iCloud" : "Remote commands are off"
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
            let new = Consent(owner: owner, generation: UUID())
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
            try await deliverPending(spool, consent: current)
            guard hasAuthority(current) else { return }
            var page = try await database.records(matching: commandQuery(), inZoneWith: zoneID, resultsLimit: 50)
            guard hasAuthority(current) else { return }
            try await publishDevice(generation: current.generation, enabled: true, owner: current.owner)
            for _ in 0..<5 {
                for (_, result) in page.matchResults {
                    guard hasAuthority(current), !Task.isCancelled else { return }
                    guard case let .success(record) = result else { continue }
                    try await process(record, consent: current, spool: spool)
                }
                guard let cursor = page.queryCursor else { break }
                page = try await database.records(continuingMatchFrom: cursor, resultsLimit: 50)
            }
            guard hasAuthority(current) else { return }
            try await publishDevice(generation: current.generation, enabled: true, owner: current.owner)
            lastSyncedAt = .now
            status = "Ready for remote commands"
        } catch {
            guard hasAuthority(current) else { return }
            zoneReady = false
            status = "Remote command sync is unavailable. Trying again."
        }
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
        self.status = status
    }

    private func prepareZone() async throws {
        guard !zoneReady else { return }
        do {
            _ = try await database.recordZone(for: zoneID)
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem {
            _ = try await database.save(CKRecordZone(zoneID: zoneID))
        }
        zoneReady = true
    }

    private func recordID(_ prefix: String, _ id: UUID) -> CKRecord.ID {
        CKRecord.ID(recordName: prefix + id.uuidString, zoneID: zoneID)
    }

    private func saveVersioned(_ record: CKRecord) async throws {
        let result = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true)
        guard let saved = result.saveResults[record.recordID] else { throw AnchorCommandError.save }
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
        record["consentGeneration"] = generation.uuidString
        record["observedAt"] = Date()
        record["enabled"] = Int64(enabled ? 1 : 0)
        record["activeSessionID"] = enabled ? controller.session?.id.uuidString : nil
        record["sessionState"] = enabled ? controller.session?.state.rawValue ?? "idle" : "idle"
        record["capturePresented"] = Int64(enabled && controller.isCapturing ? 1 : 0)
        let capabilities = enabled ? AnchorDeviceCommand.Action.allCases.map(\.rawValue) : []
        record["capabilitiesJSON"] = String(decoding: try JSONEncoder().encode(capabilities), as: UTF8.self)
        try await saveVersioned(record)
    }

    private func input(_ record: CKRecord) -> Input? {
        guard record.recordType == Self.commandType,
              record["status"] as? String == "pending",
              let id = (record["commandID"] as? String).flatMap(UUID.init(uuidString:)),
              record.recordID == recordID("command-", id),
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

    private func process(_ record: CKRecord, consent current: Consent, spool: AnchorDeviceReceiptSpool) async throws {
        guard hasAuthority(current), let input = input(record) else { return }
        let command = input.command
        guard command.targetDeviceID == deviceID, command.consentGeneration == current.generation,
              command.expiresAt > .now else { return }
        // CKRecord's change tag makes this a single successful claim. No
        // expired lease is reissued because an interrupted side effect could
        // already have occurred.
        record["status"] = "claimed"
        record["claimedAt"] = Date()
        do {
            try await saveVersioned(record)
        } catch let error as CKError where error.code == .serverRecordChanged {
            return
        }
        guard hasAuthority(current), !Task.isCancelled,
              try await currentOwner() == current.owner, hasAuthority(current), !Task.isCancelled else { return }
        let result = try spool.withExclusiveAccess {
            var receipt = AnchorDeviceReceipt(command: command, controller: controller)
            // Never perform the product action unless an unconfirmed result has
            // been durably recorded first. Repeated delivery only uploads it.
            guard try spool.claim(receipt) else { return nil as AnchorDeviceReceipt? }
            if input.argumentsValid {
                receipt = AnchorDeviceCommandExecutor(controller: controller, context: context)
                    .execute(command, deviceID: deviceID, generation: current.generation)
            } else {
                receipt.status = .failed
                receipt.errorCode = .invalidArguments
            }
            try spool.complete(receipt)
            return receipt
        }
        if let result { try await deliver(result, spool: spool, consent: current) }
    }

    private func deliverPending(_ spool: AnchorDeviceReceiptSpool, consent current: Consent) async throws {
        for receipt in try spool.pending() {
            guard hasAuthority(current), !Task.isCancelled else { return }
            try await deliver(receipt, spool: spool, consent: current)
        }
    }

    private func deliver(_ receipt: AnchorDeviceReceipt, spool: AnchorDeviceReceiptSpool, consent current: Consent) async throws {
        guard hasAuthority(current), try await currentOwner() == current.owner, hasAuthority(current) else { return }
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
                  hasAuthority(current), !Task.isCancelled else { return }
            do {
                try await saveVersioned(record)
            } catch {
                try verify(try await database.record(for: id))
            }
        }
        try spool.delivered(receipt)
    }
}

/// Per-account, per-device durable outbox. Only sanitized receipts are stored;
/// no intents, planner titles, notes, or command parameters are persisted here.
struct AnchorDeviceReceiptSpool {
    let pendingDirectory: URL
    let deliveredDirectory: URL
    private let deviceID: UUID

    init(owner: String, deviceID: UUID, base: URL? = nil) throws {
        self.deviceID = deviceID
        let root = try base ?? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                       appropriateFor: nil, create: true)
        let digest = SHA256.hash(data: Data(owner.utf8)).map { String(format: "%02x", $0) }.joined()
        let directory = root.appending(path: "AnchorDeviceReceipts").appending(path: digest).appending(path: deviceID.uuidString)
        pendingDirectory = directory.appending(path: "Pending")
        deliveredDirectory = directory.appending(path: "Delivered")
        for path in [pendingDirectory, deliveredDirectory] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
    }

    private func path(_ receipt: AnchorDeviceReceipt, in directory: URL) -> URL {
        directory.appending(path: receipt.commandID.uuidString + ".json")
    }

    func claim(_ receipt: AnchorDeviceReceipt) throws -> Bool {
        guard receipt.targetDeviceID == deviceID, receipt.status == .unconfirmed else { throw AnchorCommandError.stale }
        let pending = path(receipt, in: pendingDirectory)
        guard !FileManager.default.fileExists(atPath: path(receipt, in: deliveredDirectory).path) else { return false }
        do {
            try JSONEncoder.sorted.encode(receipt).write(to: pending, options: .withoutOverwriting)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            return false
        }
        try synchronize(pending)
        return true
    }

    func complete(_ receipt: AnchorDeviceReceipt) throws {
        let pending = path(receipt, in: pendingDirectory)
        let prior = try JSONDecoder().decode(AnchorDeviceReceipt.self, from: Data(contentsOf: pending))
        guard prior.targetDeviceID == deviceID, prior.commandID == receipt.commandID,
              prior.consentGeneration == receipt.consentGeneration, prior.action == receipt.action,
              prior.status == .unconfirmed else { throw AnchorCommandError.stale }
        try JSONEncoder.sorted.encode(receipt).write(to: pending, options: .atomic)
        try synchronize(pending)
    }

    func withExclusiveAccess<T>(_ body: () throws -> T) throws -> T {
        let lock = pendingDirectory.appending(path: ".lock")
        let descriptor = open(lock.path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw AnchorCommandError.save }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw AnchorCommandError.save }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    func pending() throws -> [AnchorDeviceReceipt] {
        try withExclusiveAccess {
            try FileManager.default.contentsOfDirectory(at: pendingDirectory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
                .prefix(50).map { file in
                    let receipt = try JSONDecoder().decode(AnchorDeviceReceipt.self, from: Data(contentsOf: file))
                    guard receipt.targetDeviceID == deviceID, file == path(receipt, in: pendingDirectory) else {
                        throw AnchorCommandError.stale
                    }
                    return receipt
                }
        }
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
        let directory = open(url.deletingLastPathComponent().path, O_RDONLY)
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
