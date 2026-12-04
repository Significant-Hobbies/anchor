import CloudKit
import Foundation
import OSLog
import SQLite3
import SwiftData

/// An on-device recovery copy of committed data, independent of the store
/// that SwiftData may clear on iCloud sign-out. Recovery copies are never
/// opened for sync or used to seed a different account's library.
public final class AnchorRecoveryCheckpoint: Sendable {
    private static let logger = Logger(subsystem: "com.significanthobbies.anchor", category: "recovery")
    // NotificationCenter tokens are only read during teardown.
    nonisolated(unsafe) private let observers: [any NSObjectProtocol]

    /// Observe SwiftData's local saves, including autosave and fresh model
    /// contexts used by checklist and ledger writes.
    public init(container: ModelContainer, storeURL: URL) {
        let id = ObjectIdentifier(container)
        let location = storeURL
        let center = NotificationCenter.default
        // The callbacks share a single lock, and capture no model objects.
        let lock = NSLock()
        observers = [
            center.addObserver(forName: ModelContext.didSave, object: nil, queue: nil) { note in
                guard let context = note.object as? ModelContext, ObjectIdentifier(context.container) == id else { return }
                do { try lock.withLock { try Self.capture(storeURL: location) } }
                catch { Self.logger.error("Could not refresh the local recovery copy.") }
            },
            center.addObserver(forName: .CKAccountChanged, object: nil, queue: nil) { _ in
                do { try lock.withLock { try Self.preserveBeforeAccountChange(storeURL: location) } }
                catch { Self.logger.error("Could not preserve the recovery copy on iCloud account change.") }
            },
        ]
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    /// The app uses a fresh file for its initial checkpoint. Keep an earlier
    /// checkpoint across launch, since CloudKit may already have reset the
    /// main store on the previous run.
    static func bootstrap(storeURL: URL) throws {
        let working = directory(for: storeURL).appending(path: "Current.store")
        if !FileManager.default.fileExists(atPath: working.path) {
            try capture(storeURL: storeURL)
        }
    }

    /// Returns offline recovery candidates only. Prefer the pre-transition
    /// checkpoint after an account change. The files contain private data.
    public struct Copy: Sendable {
        public let url: URL
        public let savedAt: Date
        public let beforeAccountChange: Bool
    }

    public static func availableCopies(for storeURL: URL) -> [Copy] {
        copies(in: directory(for: storeURL)).compactMap { url in
            guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            else { return nil }
            return Copy(url: url, savedAt: date, beforeAccountChange: url.lastPathComponent.hasPrefix("iCloud-"))
        }
    }

    /// Read a recovery copy in isolation. A stale snapshot is never mixed with
    /// an active CloudKit store or uploaded on an account transition.
    @MainActor
    static func openCopy(at url: URL) throws -> ModelContainer {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let config = ModelConfiguration(schema: AnchorStore.schema, url: url, allowsSave: false,
                                        cloudKitDatabase: .none)
        return try ModelContainer(for: AnchorStore.schema, configurations: config)
    }

    private static func directory(for storeURL: URL) -> URL {
        storeURL.appendingPathExtension("device-recovery")
    }

    private static func copies(in directory: URL) -> [URL] {
        let sealed = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("iCloud-") && $0.pathExtension == "store" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        let rolling = ["Current.store", "Previous.store"].map { directory.appending(path: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        return sealed + rolling
    }

    static func capture(storeURL: URL) throws {
        let folder = directory(for: storeURL)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        var protectedFolder = folder
        var resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        try protectedFolder.setResourceValues(resources)

        let working = folder.appending(path: "Current.store")
        let previous = folder.appending(path: "Previous.store")
        let candidate = folder.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: candidate) }
        try makeSQLiteCopy(of: storeURL, at: candidate)
        if FileManager.default.fileExists(atPath: working.path) {
            try retain(from: working, at: previous)
        }
        try replace(candidate, at: working)
    }

    static func preserveBeforeAccountChange(storeURL: URL) throws {
        let folder = directory(for: storeURL)
        // Keep two pre-transition snapshots. The previous snapshot also
        // protects a save that races the account-change notification.
        for name in ["Current.store", "Previous.store"] {
            let snapshot = folder.appending(path: name)
            guard let changed = try? snapshot.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            else { continue }
            let stamp = String(format: "%020.6f", changed.timeIntervalSince1970)
            let sealed = folder.appending(path: "iCloud-\(stamp).store")
            if !FileManager.default.fileExists(atPath: sealed.path) {
                try retain(from: snapshot, at: sealed)
            }
        }
        // Bound the amount of sensitive historical data kept on this device.
        for old in copies(in: folder).filter({ $0.lastPathComponent.hasPrefix("iCloud-") }).dropFirst(6) {
            try FileManager.default.removeItem(at: old)
        }
    }

    private static func retain(from source: URL, at target: URL) throws {
        let candidate = target.deletingLastPathComponent().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: candidate) }
        // Checkpoints are immutable. Preserve a second link to the same
        // completed file without reading or rewriting the database.
        guard link(source.path, candidate.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try replace(candidate, at: target)
    }

    private static func replace(_ candidate: URL, at target: URL) throws {
        // Both paths are in the same directory. Rename keeps either the old
        // complete copy or the new complete copy after an interrupted write.
        guard rename(candidate.path, target.path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private static func makeSQLiteCopy(of source: URL, at target: URL) throws {
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        guard FileManager.default.createFile(atPath: target.path, contents: nil, attributes: attributes) else {
            throw CocoaError(.fileWriteUnknown)
        }

        var input: OpaquePointer?
        var output: OpaquePointer?
        defer {
            if let output { sqlite3_close(output) }
            if let input { sqlite3_close(input) }
        }
        guard sqlite3_open_v2(source.path, &input, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_open_v2(target.path, &output, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let input, let output,
              sqlite3_exec(output, "PRAGMA journal_mode=DELETE; PRAGMA synchronous=FULL;", nil, nil, nil) == SQLITE_OK,
              let backup = sqlite3_backup_init(output, "main", input, "main") else {
            throw CocoaError(.fileWriteUnknown)
        }

        // The SQLite online backup API copies the last committed snapshot,
        // including pages in the live store's write-ahead log.
        let copied = sqlite3_backup_step(backup, -1)
        let finished = sqlite3_backup_finish(backup)
        guard copied == SQLITE_DONE, finished == SQLITE_OK,
              sqlite3_exec(output, "PRAGMA journal_mode=DELETE;", nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
