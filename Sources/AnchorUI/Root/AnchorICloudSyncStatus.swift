#if !os(watchOS)
import AnchorCore
import CloudKit
import CoreData
import Foundation
import Observation

/// Reports Apple's observed sync activity without forcing a transfer or
/// interpreting a completed iCloud operation as a receipt from another device.
@MainActor
@Observable
final class AnchorICloudSyncStatus {
    private let container = CKContainer(identifier: AnchorStore.cloudKitIdentifier)
    private var account: CKAccountStatus?
    private var accountCheckFailed = false
    private var running: Set<UUID> = []
    private var lastTransfer: Date?
    private var failedOperations: Set<NSPersistentCloudKitContainer.EventType> = []
    @ObservationIgnored private var accountRequest = UUID()

    var message: String {
        switch account {
        case .noAccount:
            return "Sign in to iCloud in System Settings to sync. Changes are saved on this device."
        case .restricted:
            return "This device restricts access to iCloud. Changes are saved on this device."
        case .temporarilyUnavailable:
            return "iCloud is temporarily unavailable. Changes are saved on this device."
        case .couldNotDetermine, nil:
            return accountCheckFailed || account == .couldNotDetermine
                ? "iCloud status couldn’t be checked. Changes are saved on this device."
                : "Checking iCloud availability…"
        case .available:
            break
        @unknown default:
            return "iCloud status is unavailable. Changes are saved on this device."
        }

        if !running.isEmpty { return "iCloud sync is in progress…" }
        if !failedOperations.isEmpty { return "iCloud couldn’t finish syncing. Changes are saved on this device." }
        if let lastTransfer {
            return "Last iCloud transfer · " + lastTransfer.formatted(date: .abbreviated, time: .shortened)
        }
        return "iCloud is available. Waiting for the first sync in this session."
    }

    func refreshAccount(resetTransfers: Bool = false) async {
        if resetTransfers {
            account = nil
            accountCheckFailed = false
            running.removeAll()
            lastTransfer = nil
            failedOperations.removeAll()
        }
        let request = UUID()
        accountRequest = request
        let status = try? await container.accountStatus()
        guard accountRequest == request else { return }
        account = status
        accountCheckFailed = status == nil
    }

    func observe(_ notification: Notification) {
        guard let event = notification.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                as? NSPersistentCloudKitContainer.Event else { return }
        guard let end = event.endDate else {
            running.insert(event.identifier)
            return
        }
        running.remove(event.identifier)
        if event.succeeded {
            failedOperations.remove(event.type)
            if event.type == .import || event.type == .export {
                lastTransfer = max(lastTransfer ?? end, end)
            }
        } else {
            failedOperations.insert(event.type)
        }
    }
}
#endif
