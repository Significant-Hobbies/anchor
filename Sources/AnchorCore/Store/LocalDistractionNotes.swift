import Foundation
import SwiftData

/// Recovery copies adjacent to the database. The app mirrors the encrypted
/// model field, rather than transferring these files.
struct LocalDistractionNotes {
    struct Content: Codable, Equatable {
        var note: String
        var keywords: [String]
    }
    struct Record: Codable, Equatable {
        var current: Content
        var legacyAlternates: [Content] = []
        var editionID: UUID?
        var priorEditionIDs: Set<UUID>?
        var isContinuityCopy: Bool?

        func includes(_ other: Record) -> Bool {
            guard let otherID = other.editionID else { return self == other }
            return editionID == otherID || priorEditionIDs?.contains(otherID) == true
        }

        mutating func advance(from parents: [Record]) {
            var lineage: Set<UUID> = []
            for parent in parents {
                if let id = parent.editionID { lineage.insert(id) }
                lineage.formUnion(parent.priorEditionIDs ?? [])
            }
            editionID = UUID()
            isContinuityCopy = nil
            priorEditionIDs = lineage
        }

        static func reconcile(synced: Record?, local: Record?) -> Record? {
            guard var synced else { return local }
            guard let local, !synced.includes(local) else { return synced }
            if local.includes(synced) { return local }
            if local.editionID == nil, local.isContinuityCopy == true { return synced }
            synced.preserve(local.current)
            for alternate in local.legacyAlternates { synced.preserve(alternate) }
            return synced
        }

        mutating func preserve(_ content: Content) {
            if current != content && !legacyAlternates.contains(content) {
                legacyAlternates.append(content)
            }
        }
    }
    let directory: URL

    init(storeURL: URL) {
        directory = storeURL.appendingPathExtension("private-notes")
    }

    func read(_ id: UUID) throws -> Record? {
        let url = directory.appendingPathComponent(id.uuidString + ".json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(Record.self, from: Data(contentsOf: url))
    }

    func write(_ record: Record, id: UUID) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        let url = directory.appendingPathComponent(id.uuidString + ".json")
        try JSONEncoder().encode(record).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
        guard try read(id) == record else { throw CocoaError(.fileWriteUnknown) }
    }

    func delete(_ id: UUID) throws {
        let url = directory.appendingPathComponent(id.uuidString + ".json")
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

}

extension ModelContext {
    var localDistractionNotes: LocalDistractionNotes? {
        guard let config = container.configurations.first, !config.isStoredInMemoryOnly else { return nil }
        return LocalDistractionNotes(storeURL: config.url)
    }
}

extension Distraction {
    @MainActor public func updatePrivateNote(_ text: String, in context: ModelContext) throws {
        let originalDraft = privateDraft
        privateNote = text
        do { try persistPrivateContent(in: context) }
        catch {
            privateDraft = originalDraft
            throw error
        }
    }

    func syncedNoteRecord() throws -> LocalDistractionNotes.Record? {
        try continuityContent.map { try JSONDecoder().decode(LocalDistractionNotes.Record.self, from: $0) }
    }

    public var retainedLegacyNotes: [String] {
        resolvedNoteRecord()?.legacyAlternates.map(\.note) ?? []
    }

    func resolvedNoteRecord() -> LocalDistractionNotes.Record? {
        let local = try? modelContext?.localDistractionNotes?.read(id)
        return .reconcile(synced: try? syncedNoteRecord(), local: local)
    }

    /// Preserve the pre-sync recovery copy before allowing an encrypted write.
    /// The old mirrored fields stay empty so older clients never expose the text.
    @MainActor public func persistPrivateContent(in context: ModelContext) throws {
        guard let vault = context.localDistractionNotes else {
            // In-memory preview/test stores never mirror or write to disk.
            if let privateDraft {
                note = privateDraft.note
                keywords = privateDraft.keywords
            }
            return
        }

        let existing = try syncedNoteRecord()
        let local = try vault.read(id)
        let legacy = LocalDistractionNotes.Content(note: note, keywords: keywords)
        let hasLegacy = !note.isEmpty || !keywords.isEmpty
        let starting = LocalDistractionNotes.Record.reconcile(synced: existing, local: local)
        guard let initial = starting?.current ?? privateDraft ?? (hasLegacy ? legacy : nil) else { return }
        var record = starting ?? .init(current: initial)
        if let draft = privateDraft { record.current = draft }
        if hasLegacy { record.preserve(legacy) }

        if record != existing {
            if record != local || record.editionID == nil {
                record.advance(from: [existing, local].compactMap { $0 })
            }
            try vault.write(record, id: id)
            continuityContent = try AnchorContinuityRecords.encode(record)
        }
        privateDraft = nil
        if hasLegacy {
            note = ""
            keywords = []
        }
    }

}

extension AnchorStore {
    @MainActor public static func deleteDistraction(_ distraction: Distraction, in context: ModelContext) throws {
        let id = distraction.id
        let vault = context.localDistractionNotes
        context.delete(distraction)
        try context.save()
        // Keep the note recoverable if metadata deletion fails. A local cleanup
        // error is reported rather than silently claiming complete deletion.
        try vault?.delete(id)
    }

    /// Caller must open a local-only container for this phase. Copy and verify
    /// first; a failed copy leaves the corresponding source fields untouched.
    @MainActor static func migratePrivateNotes(in context: ModelContext) throws {
        for distraction in try context.fetch(FetchDescriptor<Distraction>()) {
            try distraction.persistPrivateContent(in: context)
        }
        let logs = FetchDescriptor<PlanBlock>(
            predicate: #Predicate { $0.isUnplannedTimeLog && $0.details != "" }
        )
        for block in try context.fetch(logs) {
            block.migrateRecordedNotes()
        }
        // An empty save still commits a transaction, which CloudKit mirroring
        // reports back as a remote change — that would re-enter the migration
        // from FocusController's remote-change observer forever.
        guard context.hasChanges else { return }
        try context.save()
    }

    @MainActor public static func save(_ context: ModelContext) throws {
        for distraction in try context.fetch(FetchDescriptor<Distraction>()) {
            try distraction.persistPrivateContent(in: context)
        }
        guard context.hasChanges else { return }
        try context.save()
    }
}
