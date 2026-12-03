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
        var isContinuityCopy: Bool?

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

    func preserveLegacy(_ content: Content, id: UUID) throws {
        var record = try read(id) ?? Record(current: content)
        record.preserve(content)
        try write(record, id: id)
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
        if let record = try? syncedNoteRecord() { return record.legacyAlternates.map(\.note) }
        guard let context = modelContext, let vault = context.localDistractionNotes,
              let record = try? vault.read(id) else { return [] }
        return record.legacyAlternates.map(\.note)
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
        guard let initial = existing?.current ?? local?.current ?? privateDraft ?? (hasLegacy ? legacy : nil) else { return }
        var record = existing ?? local ?? .init(current: initial)
        record.isContinuityCopy = nil
        if let local, local.isContinuityCopy != true, existing != nil {
            record.preserve(local.current)
            for alternate in local.legacyAlternates { record.preserve(alternate) }
        }
        if let draft = privateDraft { record.current = draft }
        if hasLegacy { record.preserve(legacy) }

        if existing != record {
            var recovery = record
            recovery.isContinuityCopy = true
            try vault.write(recovery, id: id)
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
