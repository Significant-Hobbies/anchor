#if os(macOS) || os(iOS)
import AnchorCore
import CryptoKit
import EventKit
import Foundation
import SwiftData

/// Bridges the pure `RemindersSyncService` to the app's SwiftData store and
/// device settings. Sync is opt-in and device-local: the toggle and chosen
/// list live in `UserDefaults`, never in the CloudKit-mirrored schema.
@MainActor
public final class RemindersSyncCoordinator: ObservableObject {
    public static let enabledKey = "anchor.reminders.enabled"
    public static let listIDKey = "anchor.reminders.list-id"
    public static let exportDetailsKey = "anchor.reminders.export-details"
    public static let lastSyncKey = "anchor.reminders.last-sync"

    @Published public private(set) var status: String?
    @Published public private(set) var availableLists: [ReminderListInfo] = []

    private var service: RemindersSyncService?
    private var store: (any RemindersStoreProtocol)?
    @Published private(set) var isSyncing = false
    // Account transitions can briefly leave an older world finishing a pass.
    // All coordinators participate in the same main-actor process gate.
    private static var exportInFlight = false

    /// Only exact owner-authorized remote deletions enter this device-local
    /// recovery file. Keep the marker through the block's export horizon so
    /// another device's delayed sync cannot leave an Anchor-owned orphan.
    private struct PendingDeletion: Codable {
        let blockID: UUID
        let listID: String
        let linkDigest: String
        let removalConfirmed: Bool
        let retainUntil: Date
    }

    public init() {}
    func clearStatus() { status = nil }

    /// Injectable seam for tests and previews.
    public init(store: any RemindersStoreProtocol) {
        self.store = store
        self.service = RemindersSyncService(store: store)
    }

    private var defaults: UserDefaults { .standard }

    public var isEnabled: Bool { defaults.bool(forKey: Self.enabledKey) }
    public var selectedListID: String? { defaults.string(forKey: Self.listIDKey) }
    public var lastSyncedAt: Date? { defaults.object(forKey: Self.lastSyncKey) as? Date }

    /// Native remote commands use the same coordinator as the product views,
    /// and fail closed if an export reconciliation is in flight.
    public func prepareLinkedMutation(_ block: PlanBlockRecord, mutation: LinkedReminderMutation) throws {
        guard isEnabled else { throw RemindersSyncError.accessDenied }
        guard !isSyncing, !Self.exportInFlight else { throw RemindersSyncError.busy }
        guard let real = resolvedService()?.store as? EventKitRemindersStore else {
            throw RemindersSyncError.accessDenied
        }
        let pending = mutation == .delete ? try pendingDeletions() : []
        guard let identifier = block.reminderExternalIdentifier else { throw RemindersSyncError.unsafeLink }
        let linkDigest = SHA256.hash(data: Data(identifier.utf8)).map { String(format: "%02x", $0) }.joined()
        func saveDeletion(listID: String, confirmed: Bool) throws {
            let retained = pending.filter { $0.blockID != block.id || $0.listID != listID }
            let retainUntil = max(Date(), block.plannedStart).addingTimeInterval(8 * 86_400)
            try writePendingDeletions(retained + [.init(blockID: block.id, listID: listID,
                linkDigest: linkDigest, removalConfirmed: confirmed, retainUntil: retainUntil)])
        }
        try real.mutateLinkedReminder(block: block, mutation: mutation, exportListID: selectedListID,
            wasDeletionConfirmed: { listID in
                pending.contains { $0.blockID == block.id && $0.listID == listID &&
                    $0.linkDigest == linkDigest && $0.removalConfirmed }
            }, reserveDeletion: { listID in
                // Save recovery intent before removing the exact reminder.
                // If the local block save fails, ordinary sync sees it still
                // exists and can recreate its app-owned reminder normally.
                try saveDeletion(listID: listID, confirmed: false)
            }, confirmDeletion: { listID in
                // A missing target only qualifies on retry when EventKit's
                // prior removal of that exact persisted link returned success.
                try saveDeletion(listID: listID, confirmed: true)
            })
    }

    /// Called when the toggle turns on: asks permission and loads lists. Returns false when Reminders access was denied.
    @discardableResult
    public func enable() async -> Bool {
        let resolved = resolvedService()
        guard let resolved else { status = "Reminders is unavailable on this device."; return false }
        do {
            guard try await resolved.store.requestAccess() else {
                status = "Anchor needs Reminders access. Enable it in System Settings."
                return false
            }
            availableLists = (try? await resolved.store.reminderLists()) ?? []
            status = nil
            return true
        } catch {
            status = "Reminders could not be reached."
            return false
        }
    }

    /// One reconcile pass over the current plan window. Applies link
    /// writebacks and external completions, then commits. Safe to call on
    /// every plan change — no-op blocks don't re-upsert.
    public func sync(context: ModelContext, blocks: [PlanBlock]) async {
        guard isEnabled, !isSyncing, !Self.exportInFlight else { return }
        isSyncing = true
        Self.exportInFlight = true
        defer { isSyncing = false; Self.exportInFlight = false }
        guard let resolved = resolvedService() else { return }

        if resolved.store is EventKitRemindersStore, EKEventStore.authorizationStatus(for: .reminder) != .fullAccess {
            status = "Allow Reminders access in System Settings."
            return
        }
        status = "Syncing reminders…"
        availableLists = (try? await resolved.store.reminderLists()) ?? []
        guard isEnabled else { status = nil; return }
        let records = blocks.map { $0.snapshot() }
        do {
            let report = try await resolved.service.sync(
                blocks: records,
                listID: selectedListID,
                exportDetails: defaults.bool(forKey: Self.exportDetailsKey)
            )
            do {
                try apply(report: report, to: blocks, context: context)
            } catch {
                status = "Reminders synced, but Anchor couldn’t save the changes on this device."
                return
            }
            defaults.set(report.syncedAt, forKey: Self.lastSyncKey)
            status = report.upserted + report.deleted == 0
                ? "Reminders are up to date."
                : "Synced \(report.upserted) block\(report.upserted == 1 ? "" : "s") to Reminders."
            if let real = resolved.store as? EventKitRemindersStore {
                do { try await recoverDeletedReminders(context: context, store: real) }
                catch { status = "An Anchor-owned reminder cleanup needs attention." }
            }
        } catch {
            status = "Couldn’t finish syncing. Check your Reminders list."
        }
    }

    private func apply(report: RemindersSyncReport, to blocks: [PlanBlock], context: ModelContext) throws {
        let byID = Dictionary(uniqueKeysWithValues: blocks.map { ($0.id, $0) })
        for writeback in report.writebacks {
            guard let block = byID[writeback.blockID] else { continue }
            block.reminderExternalIdentifier = writeback.externalID.isEmpty ? nil : writeback.externalID
            block.reminderLastSyncedAt = writeback.syncedAt
        }
        for blockID in report.externalCompletions {
            byID[blockID]?.complete(at: report.syncedAt)
        }
        if !report.writebacks.isEmpty || !report.externalCompletions.isEmpty { try context.save() }
    }

    private func recoveryFile() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            .appending(path: "AnchorRemoteReminderDeletes.json")
    }

    private func pendingDeletions() throws -> [PendingDeletion] {
        let file = try recoveryFile()
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([PendingDeletion].self, from: Data(contentsOf: file))
    }

    private func writePendingDeletions(_ entries: [PendingDeletion]) throws {
        let file = try recoveryFile()
        try JSONEncoder().encode(entries).write(to: file, options: .atomic)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    private func recoverDeletedReminders(context: ModelContext, store: EventKitRemindersStore) async throws {
        let pending = try pendingDeletions()
        guard !pending.isEmpty, isEnabled else { return }
        let listID = try store.currentExportListID(selectedListID)
        var deletedIDs = Set<UUID>()
        for entry in pending where entry.listID == listID && entry.removalConfirmed {
            let id = entry.blockID
            // A failed SwiftData save can leave the editing context's fetch
            // view stale after rollback. Only committed store absence can
            // authorize recovery of an externally recreated reminder.
            if try ModelContext(context.container).fetchCount(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.id == id })) == 0 {
                deletedIDs.insert(id)
            }
        }
        let recovery = try await store.removeOwnedOrphans(blockIDs: deletedIDs, exportListID: listID) { id in
            guard self.isEnabled, !Task.isCancelled,
                  try store.currentExportListID(self.selectedListID) == listID else { return false }
            return try ModelContext(context.container).fetchCount(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.id == id })) == 0
        }
        guard isEnabled, !Task.isCancelled, try store.currentExportListID(selectedListID) == listID else { return }
        // Give an expired intent one final list scan after an offline device
        // returns. A completed/ambiguous match stays untouched and cannot
        // block the expiry or cleanup of any other exact deleted block.
        // Different lists still require their own authorized scan.
        let retained = pending.filter { $0.listID != listID || $0.retainUntil > .now || recovery.retryBlockIDs.contains($0.blockID) }
        if retained.count != pending.count { try writePendingDeletions(retained) }
        if !recovery.clean { throw RemindersSyncError.unsafeLink }
    }

    private func resolvedService() -> (store: any RemindersStoreProtocol, service: RemindersSyncService)? {
        if let service, let store { return (store, service) }
        let newStore = EventKitRemindersStore()
        let newService = RemindersSyncService(store: newStore)
        store = newStore
        service = newService
        return (newStore, newService)
    }
}
#endif
