#if !os(watchOS)
import Foundation
import SwiftData

/// Only the editable, non-note fields from LogScreen are applied. The original
/// committed projection is re-read in this fresh context before every edit.
@MainActor
struct AnchorNativeMetadataEditor {
    let context: ModelContext

    func apply(_ command: AnchorDeviceCommand, now: Date) throws -> [UUID] {
        do {
            let args = command.args
            let affected: UUID?
            switch command.action {
            case .updateSessionMetadata:
                affected = try editSession(args)
            case .updateDistractionMetadata:
                affected = try editDistraction(args, now: now)
            default:
                throw AnchorCommandError.invalidArguments
            }
            if context.hasChanges { try context.save() }
            return affected.map { [$0] } ?? []
        } catch {
            if context.hasChanges { context.rollback() }
            throw error
        }
    }

    private func editSession(_ args: AnchorDeviceCommand.Arguments) throws -> UUID? {
        guard let id = args.sessionID else { throw AnchorCommandError.invalidArguments }
        var descriptor = FetchDescriptor<FocusSession>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 2
        let matches = try context.fetch(descriptor)
        guard matches.count == 1, let session = matches.first else { throw AnchorCommandError.reference }
        guard session.state == .finished else { throw AnchorCommandError.protected }
        guard try AnchorNativeRecords.row(session)["version"] as? String == args.expectedVersion else {
            throw AnchorCommandError.stale
        }
        let project = try resolveProject(args.projectID, previously: session.project?.id)
        let tags = try resolveTags(args.tagIDStrings!, previously: session.tagIDStrings)
        let intent = args.intent!.trimmingCharacters(in: .whitespacesAndNewlines)
        guard session.intent != intent || session.project?.id != project?.id || session.tagIDStrings != tags else { return nil }
        session.intent = intent
        session.project = project
        session.tagIDStrings = tags
        return id
    }

    private func editDistraction(_ args: AnchorDeviceCommand.Arguments, now: Date) throws -> UUID? {
        guard let id = args.distractionID else { throw AnchorCommandError.invalidArguments }
        var descriptor = FetchDescriptor<Distraction>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 2
        let matches = try context.fetch(descriptor)
        guard matches.count == 1, let distraction = matches.first else { throw AnchorCommandError.reference }
        guard distraction.session?.state == .finished else { throw AnchorCommandError.protected }
        guard try AnchorNativeRecords.row(distraction)["version"] as? String == args.expectedVersion else {
            throw AnchorCommandError.stale
        }
        let tags = try resolveTags(args.tagIDStrings!, previously: distraction.tagIDStrings)
        var changed = false
        if distraction.tagIDStrings != tags {
            distraction.tagIDStrings = tags
            changed = true
        }
        if let kind = args.distractionKind, distraction.kind != kind || !distraction.kindIsUserSet || distraction.kindConfidence != 1 {
            distraction.kind = kind
            distraction.kindIsUserSet = true
            distraction.kindConfidence = 1
            changed = true
        }
        if args.handled! != distraction.isHandled {
            distraction.handledAt = args.handled! ? now : nil
            changed = true
        }
        return changed ? id : nil
    }

    private func resolveProject(_ id: UUID?, previously: UUID?) throws -> Project? {
        guard let id else { return nil }
        var descriptor = FetchDescriptor<Project>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 2
        let matches = try context.fetch(descriptor)
        guard matches.count == 1, let project = matches.first, !project.isArchived || id == previously else {
            throw AnchorCommandError.reference
        }
        return project
    }

    private func resolveTags(_ values: [String], previously: [String]) throws -> [String] {
        let tags = SavedTag.normalizedStorageIDs(values)
        let previous = Set(SavedTag.normalizedStorageIDs(previously))
        for value in tags {
            // Preserve an archived or previously unknown reference already
            // assigned to this history record, as the native editor does.
            if previous.contains(value) { continue }
            guard let id = UUID(uuidString: value) else { throw AnchorCommandError.invalidArguments }
            var descriptor = FetchDescriptor<SavedTag>(predicate: #Predicate { $0.id == id })
            descriptor.fetchLimit = 2
            let matches = try context.fetch(descriptor)
            guard matches.count == 1, let tag = matches.first, !tag.isArchived else { throw AnchorCommandError.reference }
        }
        // Legacy non-UUID tag storage is not part of the exposed MCP schema.
        // Keep it in place rather than erasing data the remote caller could
        // never have observed or selected for removal.
        return tags + previously.filter { UUID(uuidString: $0) == nil }
    }
}
#endif
