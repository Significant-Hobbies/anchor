#if !os(watchOS)
import Foundation
import SwiftData
import Testing
@testable import AnchorCore

@Suite("Hosted quarterly goals migration") @MainActor struct AnchorHostedQuarterGoalsTests {
    private func row(_ record: AnchorHostedRecord) -> AnchorHostedVersionedRecord {
        .init(
            kind: record.kind, id: record.id, payload: record.payload, version: UUID().uuidString.lowercased(),
            modifiedAt: record.sourceModifiedAt)
    }

    private func read(_ container: ModelContainer) throws -> QuarterGoals {
        try QuarterGoals(records: ModelContext(container).fetch(QuarterGoals.descriptor))
    }

    @Test func structuredGoalsMigrateWhilePrivateRulesAndTextAssignmentsStayEncrypted() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "source.store")
        let source = try AnchorStore.makeContainer(kind: .inMemory)
        let checklist = DailyChecklistStore(storeURL: url, container: source)
        let structured = try checklist.add("Structured item", kind: .checkbox).items.last!
        let privateItem = try checklist.add("PRIVATE_TEXT_TITLE", kind: .text).items.last!
        let goal = QuarterGoal(.learning, outcome: "Learn systems", commitment: "Practice", group: .personalFulfillment)
        try QuarterGoals.commit(goal, replacing: nil, in: source)
        try QuarterGoals.assign(.goal(.learning), to: structured.id, in: source)
        try QuarterGoals.assign(.goal(.learning), to: privateItem.id, in: source)
        try QuarterGoals.correct("PRIVATE_REMEMBERED_TITLE", to: .goal(.learning), in: source)
        try QuarterGoals.setAutomaticReview(false, in: source)

        let projection = AnchorHostedProjection(container: source, storeURL: url)
        try projection.validateMigrationSourceCoverage()
        let safe = try projection.snapshot()
        let wire = String(decoding: try JSONEncoder().encode(safe), as: UTF8.self)
        #expect(!wire.contains("PRIVATE_"))
        #expect(!wire.lowercased().contains(privateItem.id.uuidString.lowercased()))
        #expect(safe.filter { $0.kind == "quarterGoal" }.count == 1)
        #expect(safe.filter { $0.kind == "quarterGoalAssignment" }.map(\.id) == [structured.id.uuidString.lowercased()])
        #expect(safe.filter { $0.kind == "quarterGoalPreference" }.count == 1)
        let originalGeneration = try #require(read(source).generation(for: .learning))

        let captured = try AnchorPrivateAnnotations(container: source).capture(includeQuarterHistory: true)
        let revisions = captured.map {
            AnchorPrivateAnnotations.Revision(key: $0.key, id: UUID(), modifiedAt: .now, payload: $0.value)
        }
        let replica = try AnchorHostedReplicaApplier(replicaURL: root.appending(path: "replica.store"))
        try replica.apply(safe.map(row))
        let beforePrivate = try read(replica.container)
        #expect(beforePrivate[.learning].resolvedGroup == .personalFulfillment)
        #expect(beforePrivate.generation(for: .learning) == originalGeneration)
        #expect(beforePrivate.assignment(for: structured.id) == .goal(.learning))
        #expect(beforePrivate.assignment(for: privateItem.id) == nil)
        #expect(!beforePrivate.isManual("PRIVATE_REMEMBERED_TITLE"))
        #expect(!beforePrivate.automaticReview)

        let annotations = AnchorPrivateAnnotations(container: replica.container)
        try annotations.retain(revisions)
        try annotations.applyLatest()
        let afterPrivate = try read(replica.container)
        #expect(afterPrivate.assignment(for: privateItem.id) == .goal(.learning))
        #expect(afterPrivate.isManual("PRIVATE_REMEMBERED_TITLE"))
        #expect(afterPrivate.link("PRIVATE_REMEMBERED_TITLE") == .goal(.learning))
        #expect(try annotations.recoveryItems().contains { $0.title == "Private goal continuity" })
        let repeatSnapshot = try projection.snapshot()
        #expect(repeatSnapshot == safe)

        // Recreating the preset must not revive old safe links or private
        // title rules, including a delayed encrypted revision on another device.
        let goalRow = try #require(safe.first { $0.kind == "quarterGoal" })
        try replica.apply([
            .init(
                kind: goalRow.kind, id: goalRow.id, payload: nil, version: UUID().uuidString.lowercased(), modifiedAt: 1
            )
        ])
        let replacement = try AnchorHostedRecord(
            kind: "quarterGoal", id: goalRow.id,
            fields: [
                "quarter": "2027Q1", "pillarID": "learning", "name": NSNull(), "outcome": "Different outcome",
                "commitment": "", "generation": UUID().uuidString.lowercased(),
            ])
        try replica.apply([row(replacement)])
        try annotations.applyLatest()
        let recreated = try read(replica.container)
        #expect(recreated.assignment(for: structured.id) == nil)
        #expect(recreated.assignment(for: privateItem.id) == nil)
        #expect(!recreated.isManual("PRIVATE_REMEMBERED_TITLE"))
        #expect(recreated.generation(for: .learning) != originalGeneration)
    }

    @Test func legacyRuleBindingSurvivesReplicaWithoutChangingOriginalSource() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let goal = QuarterGoal(.pay, outcome: "Find meaningful work")
        let goalKey = QuarterGoals.key(.pay)
        let ruleID = UUID()
        let raw = try AnchorContinuityRecords.encode(QuarterGoals.Edit.rule("private_legacy_title", .goal(.pay)))
        context.insert(
            AnchorContinuityRecord(
                id: UUID(), domain: "quarterGoals", key: goalKey, generation: 2, revision: 4,
                payload: try AnchorContinuityRecords.encode(QuarterGoals.Edit.goal(goal))))
        context.insert(
            AnchorContinuityRecord(
                id: ruleID, domain: "quarterGoals", key: UUID().uuidString, generation: 0, revision: 1, payload: raw))
        try context.save()
        let privateRows = try AnchorHostedQuarterGoals.privateRows(
            context: ModelContext(container), includeHistory: true)
        let rule = try #require(privateRows.first { $0.id == ruleID })
        #expect(rule.originalPayload == raw)
        #expect(rule.effectivePayload != raw)
        #expect(try !read(container).isManual("PRIVATE_LEGACY_TITLE"))
        if let effective = rule.effectivePayload,
            case .rule(_, _, let generation) = try JSONDecoder().decode(QuarterGoals.Edit.self, from: effective)
        {
            #expect(generation != QuarterGoals.lineage(key: goalKey, generation: 2))
        } else { Issue.record("Expected a retained inactive legacy rule") }
        #expect(try read(container).generation(for: .pay) == QuarterGoals.lineage(key: goalKey, generation: 2))
        #expect(try ModelContext(container).fetch(QuarterGoals.descriptor).first { $0.id == ruleID }?.payload == raw)
    }

    @Test func sourceCoverageAndRoutineSuppressionFailClosed() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try AnchorStore.makeContainer(kind: .inMemory)
        let context = source.mainContext
        let template = UUID()
        let removed = UUID()
        context.insert(
            RemovedCalendarOccurrence(eventKey: "routine:\(template.uuidString):2027-1-5", blockIDs: [removed]))
        context.insert(RemovedCalendarOccurrence(eventKey: "PRIVATE_PROVIDER_EVENT", blockIDs: [UUID()]))
        try context.save()
        let suppression = try AnchorHostedOccurrenceExclusions.projection(context: ModelContext(source))
        let wire = String(decoding: try JSONEncoder().encode(suppression), as: UTF8.self)
        #expect(!wire.contains("PRIVATE_PROVIDER_EVENT"))
        let occurrence = try #require(suppression.first { $0.kind == "routineOccurrenceExclusion" })
        #expect(occurrence.id == template.uuidString.lowercased() + "/2027-01-05")
        let replica = try AnchorHostedReplicaApplier(replicaURL: root.appending(path: "replica.store"))
        try replica.apply(suppression.map(row))
        try replica.apply(suppression.map(row))
        let materialized = try ModelContext(replica.container).fetch(FetchDescriptor<RemovedCalendarOccurrence>())
        #expect(materialized.contains { $0.eventKey == "routine:\(template.uuidString):2027-1-5" })
        #expect(!materialized.contains { $0.eventKey == "PRIVATE_PROVIDER_EVENT" })
        let privateValues = try AnchorPrivateAnnotations(container: source).capture()
        let privateMarkers = privateValues.filter { $0.key.hasPrefix("calendarRemoval/") }
        #expect(privateMarkers.count == 1)
        let annotations = AnchorPrivateAnnotations(container: replica.container)
        try annotations.retain(privateMarkers.map {
            .init(key: $0.key, id: UUID(), modifiedAt: .now, payload: $0.value)
        })
        try annotations.applyLatest()
        let afterPrivate = try ModelContext(replica.container).fetch(FetchDescriptor<RemovedCalendarOccurrence>())
        #expect(afterPrivate.contains { $0.eventKey == "PRIVATE_PROVIDER_EVENT" })
        let revisionCount = try annotations.revisions().count
        _ = try annotations.captureEdits()
        #expect(try annotations.revisions().count == revisionCount)

        context.insert(
            AnchorContinuityRecord(
                id: UUID(), domain: "futureUnclassified", key: "private", revision: 1, payload: Data([1])))
        try context.save()
        let sourceProjection = AnchorHostedProjection(container: source, storeURL: root.appending(path: "source.store"))
        #expect(throws: AnchorHostedProjection.Error.invalidSource) {
            try sourceProjection.validateMigrationSourceCoverage()
        }
    }

    @Test func privateTextIdentityCollisionCannotBecomeHostedAssignment() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let url = root.appending(path: "source.store")
        let source = try AnchorStore.makeContainer(kind: .inMemory)
        let item = try DailyChecklistStore(storeURL: url, container: source).add("PRIVATE_TEXT_TITLE", kind: .text).items.last!
        let safe = try AnchorHostedRecord(kind: "threeThing", id: "2027-01-01/0",
            fields: ["day": "2027-01-01", "slot": 0, "thingID": item.id.uuidString.lowercased(), "title": "Safe", "isDone": false])
        #expect(throws: AnchorHostedProjection.Error.duplicateIdentity) {
            try AnchorHostedQuarterGoals.safeProjection(context: ModelContext(source), records: [safe])
        }
    }

    @Test func replayedLegacyRuleDoesNotPublishSyntheticPrivateRevision() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try AnchorStore.makeContainer(kind: .inMemory)
        let context = source.mainContext
        let goal = QuarterGoal(.pay, outcome: "Find meaningful work")
        context.insert(AnchorContinuityRecord(id: UUID(), domain: "quarterGoals", key: QuarterGoals.key(.pay),
            revision: 1, payload: try AnchorContinuityRecords.encode(QuarterGoals.Edit.goal(goal))))
        context.insert(AnchorContinuityRecord(id: UUID(), domain: "quarterGoals", key: UUID().uuidString,
            revision: 1, payload: try AnchorContinuityRecords.encode(QuarterGoals.Edit.rule("private_title", .goal(.pay)))))
        try context.save()
        let projected = try AnchorHostedQuarterGoals.safeProjection(context: ModelContext(source), records: [])
        let replica = try AnchorHostedReplicaApplier(replicaURL: root.appending(path: "replica.store"))
        try replica.apply(projected.map(row))
        let annotations = AnchorPrivateAnnotations(container: replica.container)
        let captured = try AnchorPrivateAnnotations(container: source).capture(includeQuarterHistory: true)
        try annotations.retain(captured.map { .init(key: $0.key, id: UUID(), modifiedAt: .now, payload: $0.value) })
        try annotations.applyLatest()
        #expect(try read(replica.container).isManual("PRIVATE_TITLE"))
        let count = try annotations.revisions().count
        _ = try annotations.captureEdits()
        #expect(try annotations.revisions().count == count)
    }

    @Test func automaticCueCannotReplaceCurrentUntaggedChoice() throws {
        let id = UUID().uuidString.lowercased()
        let basis = String(repeating: "a", count: 64)
        let source = AnchorHostedQuarterAttributions.Source(kind: "focusSession", id: id, recordID: id,
            version: id, title: "Gym", modifiedAt: 0)
        let fields = try #require(try AnchorHostedQuarterAttributions.mutation(source: source, basis: basis,
            link: .unrelated, goals: QuarterGoals(), prior: nil, expectedVersion: nil, date: .now))
        let record = AnchorHostedVersionedRecord(kind: "quarterActivityAttribution", id: source.key,
            payload: String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self),
            version: id, modifiedAt: 1)
        #expect(try AnchorHostedQuarterAttributions.mutation(source: source, basis: basis,
            link: .pillar(.health), goals: QuarterGoals(), prior: record, expectedVersion: id, date: .now) == nil)
    }

    @Test func twoDifferentDeviceInferencesDoNotRewriteCurrentAttribution() throws {
        let version = UUID().uuidString.lowercased(), id = UUID().uuidString.lowercased()
        let basis = String(repeating: "a", count: 64)
        let source = AnchorHostedQuarterAttributions.Source(kind: "focusSession", id: id, recordID: id,
            version: version, title: "Synthetic activity", modifiedAt: 0)
        let candidate = try AnchorHostedQuarterAttributions.mutation(source: source, basis: basis,
            link: .review, goals: QuarterGoals(), prior: nil, expectedVersion: nil, date: .now)
        var fields = try #require(candidate)
        fields.removeValue(forKey: "expectedVersion")
        let record = AnchorHostedVersionedRecord(kind: "quarterActivityAttribution", id: source.key,
            payload: String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self),
            version: UUID().uuidString.lowercased(), modifiedAt: 1)
        #expect(try AnchorHostedQuarterAttributions.isCurrent(source: source, basis: basis, prior: record))
        #expect(try AnchorHostedQuarterAttributions.mutation(source: source, basis: basis,
            link: .unrelated, goals: QuarterGoals(), prior: record, expectedVersion: record.version, date: .now) == nil)
        #expect(try AnchorHostedQuarterAttributions.mutation(source: source, basis: String(repeating: "b", count: 64),
            link: .unrelated, goals: QuarterGoals(), prior: record, expectedVersion: record.version, date: .now) != nil)
        let rule = AnchorContinuityRecord(id: UUID(), domain: "quarterGoals", key: UUID().uuidString,
            revision: 1, payload: try AnchorContinuityRecords.encode(QuarterGoals.Edit.rule("synthetic activity", .unrelated)))
        let manuallyCorrected = QuarterGoals(records: [rule])
        #expect(manuallyCorrected.isManual(source.title))
        let correction = try AnchorHostedQuarterAttributions.mutation(source: source, basis: basis,
            link: .review, goals: manuallyCorrected, prior: record, expectedVersion: record.version, date: .now)
        var correctedFields = try #require(correction)
        #expect(correctedFields["link"] as? String == "unrelated")
        correctedFields.removeValue(forKey: "expectedVersion")
        let corrected = AnchorHostedVersionedRecord(kind: record.kind, id: record.id,
            payload: String(decoding: try JSONSerialization.data(withJSONObject: correctedFields), as: UTF8.self),
            version: UUID().uuidString.lowercased(), modifiedAt: 2)
        #expect(try AnchorHostedQuarterAttributions.mutation(source: source, basis: basis,
            link: .review, goals: manuallyCorrected, prior: corrected, expectedVersion: corrected.version, date: .now) == nil)
    }

    @Test func exactAttributionBasisAndPayloadNeverTransmitTitle() throws {
        let version = UUID().uuidString.lowercased()
        let preference = AnchorHostedVersionedRecord(
            kind: "quarterGoalPreference", id: "automaticReview", payload: #"{"enabled":true}"#, version: version,
            modifiedAt: 0)
        let basis = AnchorHostedQuarterAttributions.basis([preference])
        #expect(basis == AnchorHostedProjection.digest(Data("quarterGoalPreference/automaticReview/\(version)".utf8)))
        let sourceID = UUID().uuidString.lowercased()
        let source = AnchorHostedQuarterAttributions.Source(
            kind: "focusSession", id: sourceID, recordID: sourceID, version: version, title: "PRIVATE_REMEMBERED_TITLE",
            modifiedAt: 0)
        let candidate = try AnchorHostedQuarterAttributions.mutation(
            source: source, basis: basis, link: .review, goals: QuarterGoals(), prior: nil, expectedVersion: nil,
            date: .now)
        let mutation = try #require(candidate)
        let wire = String(decoding: try JSONSerialization.data(withJSONObject: mutation), as: UTF8.self)
        #expect(!wire.contains("PRIVATE_REMEMBERED_TITLE"))
        #expect(mutation["sourceVersion"] as? String == version)
        #expect(mutation["basisVersion"] as? String == basis)
    }
}
#endif
