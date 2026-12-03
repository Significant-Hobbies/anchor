import Foundation
import SwiftData

/// A deliberately narrow migration aid for materializing SwiftData record types
/// in CloudKit Development before an additive schema deployment.
///
/// It is unavailable in release builds, uses a dedicated app-group store rather
/// than the owner's real database, and inserts only synthetic values.
public enum CloudKitSchemaSeed {
    public static var isRequested: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["ANCHOR_CLOUDKIT_SCHEMA_SEED"] == "1"
        #else
        false
        #endif
    }

    public static func storeURL(fileManager: FileManager = .default) -> URL? {
        guard isRequested,
              let group = fileManager.containerURL(
                  forSecurityApplicationGroupIdentifier: AnchorStore.appGroupIdentifier
              )
        else { return nil }

        return group.appending(path: "Anchor-CloudKitSchemaSeed.store")
    }

    /// Inserts or enriches one synthetic record for every model. Optional
    /// properties must be non-nil here because CloudKit's just-in-time schema
    /// generation only materializes fields present in an exported record.
    /// No user-authored content is copied into Development.
    @MainActor
    public static func seedIfNeeded(into context: ModelContext) throws {
        guard let url = storeURL(),
              url == context.container.configurations.first?.url else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try insertFixturesIfNeeded(into: context)
    }

    @MainActor
    static func insertFixturesIfNeeded(into context: ModelContext) throws {
        let marker = FetchDescriptor<AnchorContinuityRecord>(
            predicate: #Predicate { $0.domain == "schema-seed" && $0.key == "fixture" }
        )
        guard try context.fetchCount(marker) == 0 else { return }
        let timestamp = Date()

        let project = insert(into: context) {
            Project(name: "Schema seed")
        }
        project.archivedAt = timestamp

        let tag = insert(into: context) {
            SavedTag(name: "schema-seed")
        }
        tag.archivedAt = timestamp

        let goal = insert(into: context) {
            Goal(title: "Schema seed")
        }
        goal.archivedAt = timestamp
        goal.theme = .other

        let session = insert(into: context) {
            FocusSession(goal: goal, intent: "", project: project, plannedSeconds: 60)
        }
        session.goal = goal
        session.project = project
        session.state = .finished
        session.runningSince = timestamp
        session.pausedAt = timestamp
        session.endedAt = timestamp
        session.endReason = .completed

        let distraction = insert(into: context) {
            Distraction(note: "", session: session)
        }
        distraction.note = ""
        distraction.continuityContent = try AnchorContinuityRecords.encode(
            LocalDistractionNotes.Record(current: .init(note: "Synthetic private note", keywords: []))
        )
        distraction.session = session
        distraction.kind = .other
        distraction.handledAt = timestamp

        _ = insert(into: context) {
            MachineActivityDay(day: timestamp)
        }

        _ = insert(into: context) { AnchorPreferences() }

        _ = insert(into: context) {
            AnchorContinuityRecord(id: UUID(), domain: "schema-seed", key: "fixture",
                                   revision: 1, payload: Data("Synthetic CloudKit seed".utf8))
        }

        let profile = insert(into: context) {
            BehaviorProfile()
        }
        profile.selectedPatterns = [.socialFeeds]
        profile.desiredDirections = [.focus]

        let schedule = insert(into: context) {
            ScheduleTemplate(
                title: "Schema seed",
                startMinutesFromMidnight: 0,
                plannedSeconds: 60
            )
        }
        schedule.archivedAt = timestamp
        schedule.projectID = project.id
        schedule.behaviorPattern = .socialFeeds
        schedule.lifeDirection = .focus
        schedule.isBehaviorHabit = true
        schedule.graduatedAt = timestamp
        schedule.habitLevelStartedAt = timestamp
        schedule.lastProgressPromptedAt = timestamp

        let completion = insert(into: context) {
            HabitCompletion(habitID: schedule.id, day: timestamp)
        }
        completion.completedAt = timestamp

        let confirmation = insert(into: context) {
            DayPlanConfirmation(day: timestamp, decision: .adjusted)
        }
        confirmation.confirmedAt = timestamp
        confirmation.deferredAt = timestamp

        let block = insert(into: context) {
            PlanBlock(
                templateID: schedule.id,
                templateOccurrenceDay: timestamp,
                isTemplateOverride: true,
                projectID: project.id,
                title: "Schema seed",
                plannedStart: timestamp,
                plannedSeconds: 60,
                behaviorPattern: .socialFeeds,
                lifeDirection: .focus
            )
        }
        block.templateID = schedule.id
        block.projectID = project.id
        block.templateOccurrenceDay = timestamp
        block.isTemplateOverride = true
        block.sessionID = session.id
        block.actualStartedAt = timestamp
        block.actualEndedAt = timestamp
        block.behaviorPattern = .socialFeeds
        block.lifeDirection = .focus
        block.state = .completed
        block.isUnplannedTimeLog = true
        block.recordedNotes = "Synthetic logged time note"
        block.reminderExternalIdentifier = "schema-seed-reminder"
        block.reminderLastSyncedAt = timestamp
        block.externalEventKey = "schema-seed\u{1F}calendar\u{1F}event"

        let removal = insert(into: context) {
            RemovedCalendarOccurrence(eventKey: "schema-seed\u{1F}calendar\u{1F}removed-event")
        }
        removal.removedBlockIDs = [block.id.uuidString]

        let divergence = insert(into: context) {
            DivergenceEvent(
                blockID: block.id,
                sessionID: session.id,
                distractionID: distraction.id,
                kind: .unknown
            )
        }
        divergence.sessionID = session.id
        divergence.distractionID = distraction.id

        try context.save()
    }

    @MainActor
    private static func insert<Model: PersistentModel>(
        into context: ModelContext, make: () -> Model
    ) -> Model {
        let model = make()
        context.insert(model)
        return model
    }
}
